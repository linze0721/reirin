//! Client-local, unsent UI intents. This queue owns immutable input, not turns:
//! only the daemon admits work. An ambiguous admitted mutation is never replayed.
const std = @import("std");
const input_mod = @import("../../ui/daemon_input.zig");
const surfaces_mod = @import("../../ui/daemon_surfaces.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const SubmitMode = enum { prompt, background, steer, follow_up };
const Submission = struct {
    id: u64,
    mode: SubmitMode,
    draft: std.json.Parsed(Value),
    edit_generation: u64,
    revision: ?u64 = null,
};
const Intent = union(enum) {
    command: []u8,
    submission: Submission,
    /// A visual's structured submit: it rides `_reirin/turn/submit` at the
    /// current draft revision and never consumes or restores the composer.
    visual_action: VisualSubmission,

    fn deinit(self: *Intent, alloc: Allocator) void {
        switch (self.*) {
            .command => |line| alloc.free(line),
            .submission => |*submission| submission.draft.deinit(),
            .visual_action => |*visual| visual.action.deinit(),
        }
    }
};
const VisualSubmission = struct {
    mode: SubmitMode,
    action: std.json.Parsed(Value),
};
const Phase = enum { command, draft_update, submit, visual_submit };
const Active = struct { request_id: u64, phase: Phase };

pub const State = struct {
    queue: std.ArrayList(Intent) = .empty,
    head: usize = 0,
    active: ?Active = null,
    failed: bool = false,
    next_submission: u64 = 1,
    awaiting_auth: ?Submission = null,
    auth_retry_seq: u64 = 0,
    auth_retry_requested: bool = false,

    pub fn deinit(self: *State, alloc: Allocator) void {
        for (self.queue.items[self.head..]) |*intent| intent.deinit(alloc);
        if (self.awaiting_auth) |*submission| submission.draft.deinit();
        self.queue.deinit(alloc);
        self.* = .{};
    }

    fn reserve(self: *State, alloc: Allocator) !void {
        if (self.head > 0 and self.queue.items.len == self.queue.capacity) {
            const count = self.queue.items.len - self.head;
            std.mem.copyForwards(Intent, self.queue.items[0..count], self.queue.items[self.head..]);
            self.queue.items.len = count;
            self.head = 0;
        }
        try self.queue.ensureUnusedCapacity(alloc, 1);
    }

    fn take(self: *State) Intent {
        const intent = self.queue.items[self.head];
        self.head += 1;
        if (self.head == self.queue.items.len) {
            self.queue.clearRetainingCapacity();
            self.head = 0;
        }
        return intent;
    }

    /// Main kept only the latest pending skills action: `/skills` followed
    /// by `/skills show x` before the menu appeared opened only the focused
    /// menu. A skills surface outcome with another `/skills` command still
    /// unsent is dropped, so the open surface never holds the newer command.
    fn superseded_skills_open(self: *const State, line: []const u8, result: Value) bool {
        if (!std.mem.eql(u8, string(field(result, "kind")) orelse "", "open")) return false;
        if (self.head == self.queue.items.len) return false;
        const next = switch (self.queue.items[self.head]) {
            .command => |queued| queued,
            .submission, .visual_action => return false,
        };
        return std.mem.eql(u8, command_word(line), "/skills") and std.mem.eql(u8, command_word(next), "/skills");
    }
};

pub fn Runtime(comptime App: type) type {
    const Input = input_mod.Runtime(App);
    const Surfaces = surfaces_mod.Runtime(App);
    return struct {
        pub fn busy(app: *const App) bool {
            return app.intents.awaiting_auth != null or app.intents.head < app.intents.queue.items.len;
        }

        pub fn retry_after_auth(app: *App, seq: ?u64) void {
            const state = &app.intents;
            if (state.awaiting_auth == null) return;
            if (seq) |revision| {
                if (revision <= state.auth_retry_seq) return;
                state.auth_retry_seq = revision;
            }
            state.auth_retry_requested = true;
            app.shell.render_requests.request(.footer);
        }

        pub fn cancel_awaiting_auth(app: *App) !bool {
            const state = &app.intents;
            var submission = state.awaiting_auth orelse return false;
            state.awaiting_auth = null;
            state.auth_retry_requested = false;
            Input.submission_admitted(app, submission.id);
            submission.draft.deinit();
            try app.draft_changed();
            app.shell.render_requests.request(.transcript);
            app.shell.render_requests.request(.footer);
            return true;
        }

        pub fn enqueue_command(app: *App, line: []const u8) !void {
            const owned = try app.alloc.dupe(u8, line);
            errdefer app.alloc.free(owned);
            try app.intents.reserve(app.alloc);
            if (app.intents.awaiting_auth != null) {
                const index = app.intents.head + @intFromBool(app.intents.active != null);
                try app.intents.queue.insert(app.alloc, index, .{ .command = owned });
            } else app.intents.queue.appendAssumeCapacity(.{ .command = owned });
            app.intent_queued();
        }

        /// Input has already frozen and cleared the original composer. Cloning
        /// here cannot capture or erase text typed after that explicit keypress.
        pub fn enqueue_submission(app: *App, mode: SubmitMode, draft: Value) !u64 {
            if (app.intents.awaiting_auth != null) return error.SubmissionAwaitingAuth;
            _ = string(field(draft, "text")) orelse return error.InvalidDraft;
            const attachments = field(draft, "attachments") orelse return error.InvalidDraft;
            const skills = field(draft, "skills") orelse return error.InvalidDraft;
            if (attachments != .array or skills != .array) return error.InvalidDraft;
            const id = app.intents.next_submission;
            const next_id = try std.math.add(u64, id, 1);
            var owned: std.json.Parsed(Value) = .{
                .arena = try app.alloc.create(std.heap.ArenaAllocator),
                .value = undefined,
            };
            owned.arena.* = std.heap.ArenaAllocator.init(app.alloc);
            errdefer owned.deinit();
            // Value.jsonParseFromValue returns its source unchanged, even with
            // alloc_always. The input's projected draft dies after this call.
            owned.value = try clone_in_arena(owned.arena.allocator(), draft);
            // A peer can consume this shared draft before the first pending
            // frame lets us send. Submit the captured revision in that case,
            // rather than uploading the frozen text over the peer's clear.
            const revision: ?u64 = if (!busy(app) and app.draft_inflight == null) matching_revision(app, draft) else null;
            try app.intents.reserve(app.alloc);
            app.intents.queue.appendAssumeCapacity(.{ .submission = .{ .id = id, .mode = mode, .draft = owned, .edit_generation = app.edit_generation, .revision = revision } });
            app.intents.next_submission = next_id;
            app.intent_queued();
            return id;
        }

        /// Queues a visual action turn submit; the composer draft is left
        /// exactly as typed.
        pub fn enqueue_visual_action(app: *App, mode: SubmitMode, action: Value) !void {
            var owned: std.json.Parsed(Value) = .{
                .arena = try app.alloc.create(std.heap.ArenaAllocator),
                .value = undefined,
            };
            owned.arena.* = std.heap.ArenaAllocator.init(app.alloc);
            errdefer owned.deinit();
            owned.value = try clone_in_arena(owned.arena.allocator(), action);
            try app.intents.reserve(app.alloc);
            app.intents.queue.appendAssumeCapacity(.{ .visual_action = .{ .mode = mode, .action = owned } });
            app.intent_queued();
        }

        pub fn poll(app: *App) !void {
            const state = &app.intents;
            if (state.active != null) return;
            if (state.failed or app.should_exit) {
                if (try restore_unsent(app)) try app.draft_changed();
                return;
            }
            if (!app.attached or app.connection_state != .connected or app.draft_inflight != null or Surfaces.active(app)) return;
            if (state.auth_retry_requested) {
                if (state.awaiting_auth) |submission| {
                    try state.queue.insert(app.alloc, state.head, .{ .submission = submission });
                    state.awaiting_auth = null;
                }
                state.auth_retry_requested = false;
            }
            if (state.head == state.queue.items.len) return;
            const intent = &state.queue.items[state.head];
            if (state.awaiting_auth != null and intent.* != .command) return;
            switch (intent.*) {
                .command => |line| {
                    var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
                    const is_trace = if (builtin_commands.slash_registry.matchExact(words.next() orelse "")) |matched| matched.command.kind == .trace else false;
                    const id = if (is_trace) id: {
                        const sections = try Input.trace_client_sections(app, app.alloc);
                        defer app.alloc.free(sections);
                        break :id app.send("_reirin/command/execute", .{ .session_id = app.session_id(), .line = line, .client_sections = sections });
                    } else app.send("_reirin/command/execute", .{ .session_id = app.session_id(), .line = line });
                    state.active = .{ .request_id = id catch |err| return admission_error(err), .phase = .command };
                },
                .submission => |*submission| {
                    // The first terminal frame must show this exact frozen
                    // intent before a mutation can start prompt admission.
                    if (app.terminal_started and (submission.mode == .prompt or submission.mode == .background) and !app.running() and app.render.pending_submission_frame_id != submission.id) {
                        app.shell.render_requests.request(.footer);
                        return;
                    }
                    if (submission.revision) |revision| {
                        if (revision != app.draft_revision) submission.revision = null;
                    }
                    if (submission.revision == null) submission.revision = matching_revision(app, submission.draft.value);
                    if (submission.revision) |revision| {
                        const id = app.send("_reirin/turn/submit", .{ .session_id = app.session_id(), .draft_revision = revision, .mode = @tagName(submission.mode) }) catch |err| return admission_error(err);
                        app.submit_inflight = id;
                        state.active = .{ .request_id = id, .phase = .submit };
                    } else {
                        const draft = submission.draft.value;
                        const id = app.send("_reirin/draft/update", .{
                            .session_id = app.session_id(),
                            .base_revision = app.draft_revision,
                            .text = string(field(draft, "text")).?,
                            .attachments = field(draft, "attachments").?,
                            .skills = field(draft, "skills").?,
                            .skill_tokens = field(draft, "skill_tokens") orelse .null,
                            .skill_paths = field(draft, "skill_paths") orelse .null,
                        }) catch |err| return admission_error(err);
                        app.draft_inflight = id;
                        state.active = .{ .request_id = id, .phase = .draft_update };
                    }
                },
                .visual_action => |*visual| {
                    const id = app.send("_reirin/turn/submit", .{
                        .session_id = app.session_id(),
                        .draft_revision = app.draft_revision,
                        .mode = @tagName(visual.mode),
                        .visual_action = visual.action.value,
                    }) catch |err| return admission_error(err);
                    state.active = .{ .request_id = id, .phase = .visual_submit };
                },
            }
        }

        fn matching_revision(app: *App, draft: Value) ?u64 {
            const remote = field(app.snapshot() orelse return null, "draft") orelse return null;
            return if (unsigned(field(remote, "revision")) == app.draft_revision and same_draft(draft, remote)) app.draft_revision else null;
        }

        pub fn on_response(app: *App, id: u64, result: Value) !bool {
            const active = app.intents.active orelse return false;
            if (active.request_id != id) return false;
            clear_active(app, active.phase);
            switch (active.phase) {
                .command => {
                    var intent = app.intents.take();
                    defer intent.deinit(app.alloc);
                    if (!app.intents.superseded_skills_open(intent.command, result)) try app.command_result(intent.command, result);
                },
                .draft_update => {
                    const revision = unsigned(field(result, "revision")) orelse return error.InvalidDraftResponse;
                    app.draft_revision = @max(app.draft_revision, revision);
                    const submission = &app.intents.queue.items[app.intents.head].submission;
                    submission.revision = revision;
                    try app.set_draft_base(string(field(submission.draft.value, "text")) orelse "");
                },
                .submit => {
                    var intent = app.intents.take();
                    defer intent.deinit(app.alloc);
                    const revision = intent.submission.revision orelse return error.InvalidSubmissionState;
                    app.draft_revision = @max(app.draft_revision, revision +| 1);
                    // Consumption publishes an empty draft at the next revision.
                    try app.set_draft_base("");
                    Input.submission_admitted(app, intent.submission.id);
                },
                .visual_submit => {
                    var intent = app.intents.take();
                    intent.deinit(app.alloc);
                },
            }
            return true;
        }

        pub fn on_error(app: *App, id: u64, failure: Value) !bool {
            const active = app.intents.active orelse return false;
            if (active.request_id != id) return false;
            clear_active(app, active.phase);
            if (active.phase == .visual_submit) {
                var intent = app.intents.take();
                intent.deinit(app.alloc);
                try app.report_intent_failure(string(field(failure, "message")), false);
                return true;
            }
            const data = field(failure, "data") orelse .null;
            if (active.phase == .submit and std.mem.eql(u8, string(field(data, "code")) orelse "", "submission_superseded")) {
                const draft = field(data, "draft");
                var intent = app.intents.take();
                defer intent.deinit(app.alloc);
                if (draft) |restored| try app.install_superseded_draft(restored, intent.submission.edit_generation != app.edit_generation);
                Input.submission_admitted(app, intent.submission.id);
                if (draft != null) {
                    try app.report_intent_failure(string(field(failure, "message")), false);
                } else {
                    // A consumed revision was superseded without restoration.
                    // Its clear event is authoritative, just like a success reply.
                    const revision = intent.submission.revision orelse return error.InvalidSubmissionState;
                    app.draft_revision = @max(app.draft_revision, revision +| 1);
                    try app.set_draft_base("");
                    try app.report_already_submitted();
                }
                return true;
            }
            if (active.phase != .command and !app.should_exit and std.mem.eql(u8, string(field(data, "code")) orelse "", "draft_conflict")) {
                if (field(data, "draft")) |draft| {
                    if (unsigned(field(draft, "revision"))) |revision| {
                        app.draft_revision = revision;
                        const submitted = if (field(data, "submitted")) |value| value == .bool and value.bool else false;
                        if (active.phase == .submit and submitted) {
                            // Another client sent this exact revision first:
                            // it is not this client's unsent prompt to restore.
                            var intent = app.intents.take();
                            defer intent.deinit(app.alloc);
                            Input.submission_admitted(app, intent.submission.id);
                            try app.report_already_submitted();
                            return true;
                        }
                        app.intents.queue.items[app.intents.head].submission.revision = null;
                        return true;
                    }
                }
            }
            // Only an exact materialized host notice owns error presentation.
            // The missing-credential RPC is terminal, but its unsent intent and
            // frozen composer remain pending until auth changes or cancellation.
            const published_notice = if (active.phase == .submit)
                if (string(field(data, "notice_block_id"))) |block_id| app.has_published_notice(block_id) else false
            else
                false;
            if (active.phase == .submit and !app.should_exit and std.mem.eql(u8, string(field(data, "code")) orelse "", "provider_credential_unavailable")) {
                const intent = app.intents.take();
                app.intents.awaiting_auth = intent.submission;
                app.intents.auth_retry_seq = unsigned(field(app.snapshot() orelse .null, "seq")) orelse 0;
                app.intents.auth_retry_requested = false;
                if (!published_notice) try app.report_intent_failure(string(field(failure, "message")), false);
                app.shell.render_requests.request(.footer);
                return true;
            }
            app.intents.failed = true;
            // Like main's failed finalization, a prompt the host accepted and
            // then failed to admit reports its error and is not restored: the
            // composer and shared draft keep only edits made after the press.
            const discarded = active.phase == .submit and std.mem.eql(u8, string(field(data, "code")) orelse "", "internal_error");
            if (discarded) {
                var intent = app.intents.take();
                defer intent.deinit(app.alloc);
                Input.submission_admitted(app, intent.submission.id);
            }
            if (try restore_unsent(app) or discarded) try app.draft_changed();
            if (!published_notice) try app.report_intent_failure(string(field(failure, "message")), false);
            return true;
        }

        pub fn request_failed(app: *App, id: u64, _: anyerror) !bool {
            const active = app.intents.active orelse return false;
            if (active.request_id != id) return false;
            clear_active(app, active.phase);
            if (active.phase == .visual_submit) {
                var intent = app.intents.take();
                intent.deinit(app.alloc);
                try app.report_intent_failure(null, true);
                return true;
            }
            app.intents.failed = true;
            if (try restore_unsent(app)) try app.draft_changed();
            try app.report_intent_failure(null, true);
            return true;
        }

        fn clear_active(app: *App, phase: Phase) void {
            switch (phase) {
                .draft_update => app.draft_inflight = null,
                .submit => app.submit_inflight = null,
                .command, .visual_submit => {},
            }
            app.intents.active = null;
        }

        fn restore_unsent(app: *App) !bool {
            if (Surfaces.composer_owned(app)) return false;
            var restored = false;
            // Prepending in reverse preserves the original intent order and all
            // newer text/image/skill edits. Input owns image-token remapping.
            while (app.intents.queue.items.len > app.intents.head) {
                const index = app.intents.queue.items.len - 1;
                const intent = &app.intents.queue.items[index];
                switch (intent.*) {
                    .submission => |submission| {
                        if (!try Input.restore_submitted(app, submission.id)) try Input.restore_submission(app, submission.draft.value);
                    },
                    .command => |line| {
                        var out = std.Io.Writer.Allocating.init(app.alloc);
                        defer out.deinit();
                        try std.json.Stringify.value(.{ .text = line, .attachments = [_]Value{}, .skills = [_][]const u8{} }, .{}, &out.writer);
                        var draft = try std.json.parseFromSlice(Value, app.alloc, out.written(), .{});
                        defer draft.deinit();
                        try Input.restore_submission(app, draft.value);
                    },
                    // A visual action never came from the composer.
                    .visual_action => {},
                }
                intent.deinit(app.alloc);
                app.intents.queue.items.len = index;
                restored = true;
            }
            app.intents.queue.clearRetainingCapacity();
            app.intents.head = 0;
            app.intents.failed = false;
            return restored;
        }
    };
}

fn admission_error(err: anyerror) !void {
    return switch (err) {
        error.ClientDisconnected, error.OutboundQueueFull, error.TooManyRequests => {},
        else => err,
    };
}
fn command_word(line: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    return trimmed[0 .. std.mem.findAny(u8, trimmed, " \t") orelse trimmed.len];
}
fn field(value: Value, name: []const u8) ?Value {
    return if (value == .object) value.object.get(name) else null;
}
fn string(value: ?Value) ?[]const u8 {
    const present = value orelse return null;
    return if (present == .string) present.string else null;
}
fn unsigned(value: ?Value) ?u64 {
    const present = value orelse return null;
    return switch (present) {
        .integer => |n| std.math.cast(u64, n),
        .number_string => |n| std.fmt.parseInt(u64, n, 10) catch null,
        else => null,
    };
}
fn same_draft(left: Value, right: Value) bool {
    if (!std.mem.eql(u8, string(field(left, "text")) orelse return false, string(field(right, "text")) orelse return false)) return false;
    inline for (.{ "attachments", "skills" }) |name| {
        const a = field(left, name) orelse return false;
        const b = field(right, name) orelse return false;
        if (a != .array or b != .array or a.array.items.len != b.array.items.len) return false;
        for (a.array.items, b.array.items) |one, two| {
            if (comptime std.mem.eql(u8, name, "skills")) {
                if (!std.mem.eql(u8, string(one) orelse return false, string(two) orelse return false)) return false;
            } else {
                inline for (.{ "blob_id", "mime_type" }) |key| {
                    if (!std.mem.eql(u8, string(field(one, key)) orelse return false, string(field(two, key)) orelse return false)) return false;
                }
                if (unsigned(field(one, "size")) != unsigned(field(two, "size"))) return false;
                const first_span = field(one, "span") orelse return false;
                const second_span = field(two, "span") orelse return false;
                inline for (.{ "start", "end" }) |key| {
                    const offset = unsigned(field(first_span, key)) orelse return false;
                    if (offset != (unsigned(field(second_span, key)) orelse return false)) return false;
                }
                const first = string(field(one, "name"));
                const second = string(field(two, "name"));
                if (first) |text| {
                    if (!std.mem.eql(u8, text, second orelse return false)) return false;
                } else if (second != null) return false;
            }
        }
    }
    const first_tokens = field(left, "skill_tokens") orelse .null;
    const second_tokens = field(right, "skill_tokens") orelse .null;
    const first_items: []const Value = if (first_tokens == .array) first_tokens.array.items else if (first_tokens == .null) &.{} else return false;
    const second_items: []const Value = if (second_tokens == .array) second_tokens.array.items else if (second_tokens == .null) &.{} else return false;
    if (first_items.len != second_items.len) return false;
    for (first_items, second_items) |one, two| {
        inline for (.{ "start", "end" }) |key| {
            const offset = unsigned(field(one, key)) orelse return false;
            if (offset != (unsigned(field(two, key)) orelse return false)) return false;
        }
        inline for (.{ "name", "path" }) |key| {
            if (!std.mem.eql(u8, string(field(one, key)) orelse return false, string(field(two, key)) orelse return false)) return false;
        }
        const source = string(field(one, "display_source"));
        const other_source = string(field(two, "display_source"));
        if (source) |name| {
            if (!std.mem.eql(u8, name, other_source orelse return false)) return false;
        } else if (other_source != null) return false;
        const owns = field(one, "owns_trailing_separator") orelse return false;
        const other_owns = field(two, "owns_trailing_separator") orelse return false;
        if (owns != .bool or other_owns != .bool or owns.bool != other_owns.bool) return false;
    }
    // Like draft_matches: an omitted, null, or empty binding list selects no
    // explicit paths, and the composer projection always emits a list.
    const first_paths = field(left, "skill_paths") orelse .null;
    const second_paths = field(right, "skill_paths") orelse .null;
    const first_bindings: []const Value = if (first_paths == .array) first_paths.array.items else if (first_paths == .null) &.{} else return false;
    const second_bindings: []const Value = if (second_paths == .array) second_paths.array.items else if (second_paths == .null) &.{} else return false;
    if (first_bindings.len != second_bindings.len) return false;
    for (first_bindings, second_bindings) |one, two| {
        inline for (.{ "name", "path" }) |key| {
            if (!std.mem.eql(u8, string(field(one, key)) orelse return false, string(field(two, key)) orelse return false)) return false;
        }
    }
    return true;
}

fn clone_in_arena(alloc: Allocator, value: Value) Allocator.Error!Value {
    return switch (value) {
        .string => |text| .{ .string = try alloc.dupe(u8, text) },
        .number_string => |text| .{ .number_string = try alloc.dupe(u8, text) },
        .array => |array| blk: {
            var copy = std.json.Array.init(alloc);
            try copy.ensureTotalCapacity(array.items.len);
            for (array.items) |item| copy.appendAssumeCapacity(try clone_in_arena(alloc, item));
            break :blk .{ .array = copy };
        },
        .object => |object| blk: {
            var copy: std.json.ObjectMap = .empty;
            try copy.ensureTotalCapacity(alloc, object.count());
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const key = try alloc.dupe(u8, entry.key_ptr.*);
                const item = try clone_in_arena(alloc, entry.value_ptr.*);
                copy.putAssumeCapacity(key, item);
            }
            break :blk .{ .object = copy };
        },
        else => value,
    };
}

test "intent draft equality requires exact authoritative attachment spans" {
    const alloc = std.testing.allocator;
    var local = try std.json.parseFromSlice(Value, alloc,
        \\{"text":"[Image #1] [Image #1]","attachments":[{"blob_id":"image","mime_type":"image/png","size":1,"span":{"start":0,"end":10}}],"skills":[]}
    , .{});
    defer local.deinit();
    var moved = try std.json.parseFromSlice(Value, alloc,
        \\{"text":"[Image #1] [Image #1]","attachments":[{"blob_id":"image","mime_type":"image/png","size":1,"span":{"start":11,"end":21}}],"skills":[]}
    , .{});
    defer moved.deinit();
    var legacy = try std.json.parseFromSlice(Value, alloc,
        \\{"text":"[Image #1] [Image #1]","attachments":[{"blob_id":"image","mime_type":"image/png","size":1}],"skills":[]}
    , .{});
    defer legacy.deinit();
    try std.testing.expect(same_draft(local.value, local.value));
    try std.testing.expect(!same_draft(local.value, moved.value));
    try std.testing.expect(!same_draft(local.value, legacy.value));
}

test "intent skills surface outcome yields to a newer queued skills command" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    var open = try std.json.parseFromSlice(Value, alloc, "{\"kind\":\"open\",\"open\":\"skills\"}", .{});
    defer open.deinit();
    var text = try std.json.parseFromSlice(Value, alloc, "{\"kind\":\"text\",\"text\":\"Skill 'x' not found.\"}", .{});
    defer text.deinit();
    try std.testing.expect(!state.superseded_skills_open("/skills", open.value));
    try state.reserve(alloc);
    state.queue.appendAssumeCapacity(.{ .command = try alloc.dupe(u8, "/skills show review") });
    try std.testing.expect(state.superseded_skills_open("/skills", open.value));
    try std.testing.expect(state.superseded_skills_open("  /skills list ", open.value));
    try std.testing.expect(!state.superseded_skills_open("/skills show missing", text.value));
    try std.testing.expect(!state.superseded_skills_open("/mcp", open.value));
    var queued = state.take();
    queued.deinit(alloc);
    try state.reserve(alloc);
    state.queue.appendAssumeCapacity(.{ .command = try alloc.dupe(u8, "/mcp") });
    try std.testing.expect(!state.superseded_skills_open("/skills", open.value));
}
