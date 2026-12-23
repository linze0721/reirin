const std = @import("std");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const permission_request = @import("../permissions/permission_request.zig");
const localized = @import("../i18n/localized_text.zig");
const diff_mod = @import("../output/diff.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Kind = enum { permission, question, secret, confirm, form, choice, elicitation, visual };
pub const Purpose = enum {
    sign_in,
    update_offer,
    provider_credential,
    provider_addition,
    mcp_trust,
    mcp_confirm,
    mcp_resource,
    retro_scope,
    restore_confirm,
    admission_skip,
    plan,
    permission_rule,
    workspace_pairing,
};
pub const Scope = union(enum) { turn, app: Purpose };
pub const Origin = struct { kind: enum { root, background, child } = .root, label: ?[]const u8 = null };
pub const QuestionRoute = struct { root_turn_id: u64 = 0, origin: Origin = .{}, tool_call_id: ?[]const u8 = null, publish_resolution: bool = true };
pub const FormAction = struct {
    id: []const u8,
    label: localized.LocalizedText,
    role: enum { submit, back, other },
};
pub const ReviewRow = struct { label: localized.LocalizedText, value: localized.LocalizedText };

const PermissionPresentation = struct {
    version: u8 = 1,
    request_id: u64,
    label: []const u8,
    root_request: ?[]const u8,
    child_work: ?permission_request.ChildWork,
    explanation: ?[]const u8,
    tool_arguments_preview: ?[]const u8,
    command: ?[]const u8,
    file: ?struct {
        kind: @import("../tooling/file_mutation_contract.zig").Kind,
        intent: permission_request.FileApprovalIntent,
        preview: @import("../output/diff.zig").FileChangePreview,
        row_count: ?usize,
        scope: struct {
            kind: enum { workspace_files, external_tree },
            tail: ?[]const u8,
        },
    },
    desktop: ?permission_request.DesktopApprovalRequest,
    amendment_allowed: bool,
    confirmation_only: bool,

    fn fromRequest(request: permission_request.PermissionRequest, review: ?*const diff_mod.FileReview, request_id: u64) PermissionPresentation {
        return .{
            .request_id = request_id,
            .label = request.label,
            .root_request = request.root_request,
            .child_work = request.child_work,
            .explanation = request.explanation,
            .tool_arguments_preview = request.tool_arguments_preview,
            .command = request.command,
            .file = if (request.file) |file| .{
                .kind = file.kind,
                .intent = file.intent,
                .preview = file.preview,
                .row_count = if (review) |source| source.rowCount() else null,
                .scope = switch (file.scope) {
                    .workspace_files => .{ .kind = .workspace_files, .tail = null },
                    .external_tree => |tail| .{ .kind = .external_tree, .tail = tail },
                },
            } else null,
            .desktop = request.desktop,
            .amendment_allowed = request.amendment_allowed,
            .confirmation_only = request.confirmation_only,
        };
    }
};
pub const Request = struct {
    kind: Kind,
    scope: Scope = .turn,
    title: localized.LocalizedText,
    description: ?localized.LocalizedText = null,
    review_rows: ?[]const ReviewRow = null,
    turn_id: ?[]const u8 = null,
    origin: Origin = .{},
    payload: Value,
    /// Internal invocation identity, never part of the interaction payload.
    tool_call_id: ?[]const u8 = null,
    /// False keeps the answers out of the transcript's question resolution.
    publish_resolution: bool = true,
    /// Borrowed frozen preparation; the blocking owner outlives resolution.
    file_review: ?*const diff_mod.FileReview = null,
    /// An offer nothing waits on (the update offer): listed and answerable like
    /// any interaction, but never pending work. It keeps no session, daemon or
    /// turn admission busy and raises no attention.
    advisory: bool = false,
};
pub const ResolvedQuestion = struct {
    prompt: localized.LocalizedText,
    answers: ?[]const localized.LocalizedText = null,
    other_text: ?localized.LocalizedText = null,

    pub fn jsonStringify(self: ResolvedQuestion, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        try writer.objectField("prompt");
        try writer.write(self.prompt);
        if (self.answers) |answers| {
            try writer.objectField("answers");
            try writer.write(answers);
        }
        if (self.other_text) |text| {
            try writer.objectField("other_text");
            try writer.write(text);
        }
        try writer.endObject();
    }
};
pub const QuestionResolution = struct {
    interaction_id: []const u8,
    turn_id: []const u8,
    origin: Origin,
    questions: []const ResolvedQuestion,
    cancelled: bool,
    tool_call_id: ?[]const u8 = null,
};

pub const Resolution = enum { answered, cancelled, expired };
pub const Event = union(enum) {
    app_changed,
    opened: struct { interaction_id: []const u8, kind: Kind, title: localized.LocalizedText, json: []const u8, turn_id: ?[]const u8 = null },
    resolved: struct { interaction_id: []const u8, kind: Kind, turn_id: ?[]const u8, origin: Origin, resolution: Resolution, by_connection_id: ?u64 },
    attention: struct { interaction_id: []const u8, kind: Kind, title: localized.LocalizedText, turn_id: ?[]const u8 = null },
    attention_cleared: struct { interaction_id: []const u8 },
    question_resolution: QuestionResolution,
};
/// Raw responses and secrets never enter a sink. Root questions publish only
/// their public semantic resolution; secret/password values become a marker.
pub const Sink = struct {
    ctx: *anyopaque,
    /// Called under the broker mutex; only lock-free pendingCount may reenter it.
    event_fn: *const fn (*anyopaque, Event) void,
    /// Called outside the broker mutex, balanced across every wait exit.
    /// The cancellation flag identifies the owning foreground/background root.
    wait_fn: ?*const fn (*anyopaque, *const std.atomic.Value(bool), bool) void = null,
};
pub const Response = struct {
    value: std.json.Parsed(Value),
    pub fn deinit(self: *Response) void {
        wipe(self.value.value);
        self.value.deinit();
        self.* = undefined;
    }
};
/// A UI-independent handle for asynchronous command state machines.
pub const PendingInteraction = struct {
    broker: ?*Broker = null,
    id: ?[]const u8 = null,

    pub fn open(self: *PendingInteraction, broker: *Broker, request: Request) !void {
        if (self.id != null) return error.InteractionPending;
        const id = try broker.open(request);
        self.* = .{ .broker = broker, .id = id };
    }

    pub fn take(self: *PendingInteraction, alloc: Allocator) !?Response {
        const broker = self.broker orelse return null;
        const id = self.id orelse return null;
        const response = broker.take(alloc, id) catch |err| {
            if (err != error.OutOfMemory) self.* = .{};
            return err;
        };
        if (response != null) self.* = .{};
        return response;
    }

    pub fn cancel(self: *PendingInteraction) void {
        if (self.broker) |broker| if (self.id) |id| broker.discard(id);
        self.* = .{};
    }
};

const Entry = struct {
    id: []const u8,
    kind: Kind,
    scope: Scope,
    request: std.json.Parsed(Value),
    json: []const u8,
    file_review: ?*const diff_mod.FileReview = null,
    resolution_questions: []const ResolvedQuestion = &.{},
    tool_call_id: ?[]const u8 = null,
    advisory: bool = false,
    resolution: ?Resolution = null,
    answer: ?[]u8 = null,
    ready: std.Io.Event = .unset,
};

/// Session-owned arbitration. Connections do not own requests: detaching a client
/// cannot cancel an interaction. Random 128-bit IDs remain unique across reopen.
/// Lock order is broker.mutex -> SessionHost.mutex, because sink callbacks
/// publish host events while the broker lock is held. Never call a locking
/// broker operation while holding SessionHost.mutex; pendingCount is lock-free.
pub const Broker = struct {
    alloc: Allocator,
    session_id: []const u8,
    mutex: std.Io.Mutex = .init,
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,
    /// IDs outlive their entries: owners, waiters and wizards keep borrowing an
    /// id after the entry retires (a stale lookup is InteractionClosed). Only
    /// these 32-byte keys remain for the broker's lifetime. Guarded by mutex.
    ids: std.heap.ArenaAllocator,
    pending_count: std.atomic.Value(usize) = .init(0),
    turn_pending_count: std.atomic.Value(usize) = .init(0),
    next_permission_request_id: u64 = 1,
    sink: ?Sink = null,
    cooperative_pulse: ?@import("../agent/stream_provider.zig").CooperativePulse = null,

    pub fn init(alloc: Allocator, session_id: []const u8) Broker {
        return .{ .alloc = alloc, .session_id = session_id, .ids = .init(alloc) };
    }
    /// The owner must cancel and join turn workers before destroying the broker.
    pub fn deinit(self: *Broker) void {
        var it = self.entries.valueIterator();
        while (it.next()) |ptr| self.freeEntry(ptr.*);
        self.entries.deinit(self.alloc);
        self.ids.deinit();
        self.* = undefined;
    }
    fn freeEntry(self: *Broker, entry: *Entry) void {
        if (entry.answer) |answer| {
            std.crypto.secureZero(u8, answer);
            self.alloc.free(answer);
        }
        entry.request.deinit();
        self.alloc.free(entry.json);
        self.alloc.destroy(entry);
    }
    /// Caller holds the mutex. Only the owner's final take or discard retires
    /// an entry, after which nothing borrows it: a waiter reaches take only
    /// after its wait loop, and published events and transcript blocks own
    /// copies of everything they read from it.
    fn retire(self: *Broker, entry: *Entry) void {
        std.debug.assert(entry.resolution != null);
        _ = self.entries.remove(entry.id);
        self.freeEntry(entry);
    }
    pub fn setSink(self: *Broker, sink: Sink) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.sink = sink;
    }
    fn emit(self: *Broker, event: Event) void {
        if (self.sink) |sink| sink.event_fn(sink.ctx, event);
    }
    pub fn open(self: *Broker, request: Request) ![]const u8 {
        if (request.payload != .object) return error.InvalidRequest;
        if (request.scope == .app and request.turn_id != null) return error.InvalidRequest;
        // A secret is an input request, never a container for a credential.
        if (request.kind == .secret) {
            var fields = request.payload.object.iterator();
            while (fields.next()) |field| {
                if (!std.mem.eql(u8, field.key_ptr.*, "prompt") and !std.mem.eql(u8, field.key_ptr.*, "field_label")) return error.InvalidRequest;
            }
        }
        if (request.kind == .form) {
            if (request.payload.object.get("fields")) |fields| {
                if (fields != .array) return error.InvalidRequest;
                for (fields.array.items) |field| {
                    if (field != .object) return error.InvalidRequest;
                    if (string(field.object.get("type"))) |field_type| {
                        if (std.mem.eql(u8, field_type, "password") and field.object.contains("default")) return error.InvalidRequest;
                    }
                }
            }
        }
        var random: [16]u8 = undefined;
        io_mod.getIo().random(&random);
        const hex = std.fmt.bytesToHex(random, .lower);
        const id: []const u8 = &hex;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var object: std.json.ObjectMap = .empty;
        var it = request.payload.object.iterator();
        while (it.next()) |field| try object.put(a, field.key_ptr.*, field.value_ptr.*);
        try object.put(a, "interaction_id", .{ .string = id });
        try object.put(a, "kind", .{ .string = @tagName(request.kind) });
        try object.put(a, "scope", .{ .string = @tagName(request.scope) });
        _ = object.orderedRemove("purpose");
        if (request.scope == .app) try object.put(a, "purpose", .{ .string = @tagName(request.scope.app) });
        _ = object.orderedRemove("turn_id");
        try object.put(a, "title", try localized.semanticValue(a, request.title));
        if (request.description) |description| try object.put(a, "description", try localized.semanticValue(a, description));
        if (request.review_rows) |rows| {
            var values = std.json.Array.init(a);
            try values.ensureTotalCapacity(rows.len);
            for (rows) |row| {
                var fields: std.json.ObjectMap = .empty;
                try fields.put(a, "label", try localized.semanticValue(a, row.label));
                try fields.put(a, "value", try localized.semanticValue(a, row.value));
                values.appendAssumeCapacity(.{ .object = fields });
            }
            try object.put(a, "review_rows", .{ .array = values });
        }
        if (request.turn_id) |turn_id| try object.put(a, "turn_id", .{ .string = turn_id });
        var origin: std.json.ObjectMap = .empty;
        try origin.put(a, "kind", .{ .string = @tagName(request.origin.kind) });
        if (request.origin.label) |label| try origin.put(a, "label", .{ .string = label });
        try object.put(a, "origin", .{ .object = origin });
        try object.put(a, "created_at_ms", .{ .integer = io_mod.milliTimestamp() });
        const json = try std.json.Stringify.valueAlloc(self.alloc, Value{ .object = object }, .{});
        errdefer self.alloc.free(json);
        const parsed = try std.json.parseFromSlice(Value, self.alloc, json, .{ .allocate = .alloc_if_needed });
        errdefer parsed.deinit();
        const entry = try self.alloc.create(Entry);
        errdefer self.alloc.destroy(entry);
        entry.* = .{ .id = undefined, .kind = request.kind, .scope = request.scope, .request = parsed, .json = json, .file_review = request.file_review, .resolution_questions = if (request.scope == .turn and request.publish_resolution) try resolutionQuestions(parsed.arena.allocator(), request.kind, parsed.value) else &.{}, .tool_call_id = if (request.tool_call_id) |call_id| try parsed.arena.allocator().dupe(u8, call_id) else null, .advisory = request.advisory };
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.entries.ensureUnusedCapacity(self.alloc, 1);
        entry.id = try self.ids.allocator().dupe(u8, id);
        self.entries.putAssumeCapacityNoClobber(entry.id, entry);
        if (!request.advisory) _ = self.pending_count.fetchAdd(1, .release);
        if (request.scope == .app) {
            self.emit(.app_changed);
        } else {
            self.emit(.{ .opened = .{ .interaction_id = entry.id, .kind = request.kind, .title = request.title, .json = json, .turn_id = request.turn_id } });
            if (!request.advisory) {
                _ = self.turn_pending_count.fetchAdd(1, .release);
                self.emit(.{ .attention = .{ .interaction_id = entry.id, .kind = request.kind, .title = request.title, .turn_id = request.turn_id } });
            }
        }
        return entry.id;
    }
    /// Unresolved interactions that keep the session busy; advisory ones excluded.
    pub fn pendingCount(self: *const Broker) usize {
        return self.pending_count.load(.acquire);
    }

    pub fn turnPendingCount(self: *const Broker) usize {
        return self.turn_pending_count.load(.acquire);
    }

    /// Session admission waits only on its own modal decisions. A permission or
    /// question owned by another root must not block an independent foreground.
    /// Like pendingJson, this must not run while holding the host mutex.
    pub fn hasSessionDecision(self: *Broker) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var entries = self.entries.valueIterator();
        while (entries.next()) |entry| {
            if (entry.*.resolution == null and !entry.*.advisory and entry.*.request.value.object.get("turn_id") == null) return true;
        }
        return false;
    }
    /// Caller owns the returned JSON array. It contains no responses.
    pub fn pendingJson(self: *Broker, alloc: Allocator) ![]u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var value = try self.pendingValuesLocked(alloc, .{ .terminal = true });
        defer value.array.deinit();
        return std.json.Stringify.valueAlloc(alloc, value, .{});
    }
    /// The returned array owns only its storage; entries are borrowed under
    /// the caller-held broker mutex.
    pub fn pendingValuesLocked(self: *Broker, alloc: Allocator, projection: struct { app_only: bool = false, terminal: bool }) !Value {
        var values: std.json.Array = .init(alloc);
        errdefer values.deinit();
        var it = self.entries.valueIterator();
        while (it.next()) |entry| if (entry.*.resolution == null) {
            if (projection.app_only and entry.*.scope != .app) continue;
            if (!projection.terminal and entry.*.scope == .app and entry.*.scope.app == .update_offer) continue;
            try values.append(entry.*.request.value);
        };
        return .{ .array = values };
    }
    pub fn respond(self: *Broker, connection_id: u64, id: []const u8, value: Value) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const entry = self.entries.get(id) orelse return error.InteractionClosed;
        if (entry.resolution != null) return error.InteractionClosed;
        try validate(entry, value);
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const questions = try answeredResolutionQuestions(arena.allocator(), entry, value);
        const answer = try std.json.Stringify.valueAlloc(self.alloc, value, .{});
        entry.answer = answer;
        if (questions.len != 0) self.emit(.{ .question_resolution = resolutionEvent(entry, questions, false) });
        self.resolve(entry, .answered, connection_id);
    }
    /// Serializes only while pending, so the immutable preparation cannot be
    /// released during the read. Full rows never enter events or snapshots.
    pub fn writeFileReview(self: *Broker, alloc: Allocator, id: []const u8, writer: *std.Io.Writer) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const entry = self.entries.get(id) orelse return error.InteractionClosed;
        if (entry.resolution != null) return error.InteractionClosed;
        const review = entry.file_review orelse return error.InvalidParams;
        if (entry.kind != .permission) return error.InvalidParams;
        try writer.writeAll("{\"lines\":[");
        var row: usize = 0;
        while (row < review.rowCount()) {
            var page = try review.viewport(alloc, row, 128);
            defer page.deinit(alloc);
            for (page.lines) |line| {
                if (row != 0) try writer.writeByte(',');
                try std.json.Stringify.value(line, .{}, writer);
                row += 1;
            }
        }
        try writer.print("],\"additions\":{d},\"deletions\":{d}}}", .{ review.additions, review.deletions });
    }

    fn resolve(self: *Broker, entry: *Entry, resolution: Resolution, connection_id: ?u64) void {
        entry.resolution = resolution;
        entry.file_review = null;
        if (resolution != .answered and entry.resolution_questions.len != 0) self.emit(.{ .question_resolution = resolutionEvent(entry, entry.resolution_questions, true) });
        if (!entry.advisory) _ = self.pending_count.fetchSub(1, .release);
        if (entry.scope == .app) {
            self.emit(.app_changed);
        } else {
            self.emit(.{ .resolved = .{ .interaction_id = entry.id, .kind = entry.kind, .turn_id = string(entry.request.value.object.get("turn_id")), .origin = requestOrigin(entry.request.value), .resolution = resolution, .by_connection_id = connection_id } });
            if (!entry.advisory) {
                _ = self.turn_pending_count.fetchSub(1, .release);
                self.emit(.{ .attention_cleared = .{ .interaction_id = entry.id } });
            }
        }
        entry.ready.set(io_mod.getIo());
    }
    pub fn cancel(self: *Broker, connection_id: ?u64, id: []const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const entry = self.entries.get(id) orelse return error.InteractionClosed;
        if (entry.resolution != null) return error.InteractionClosed;
        self.resolve(entry, .cancelled, connection_id);
    }
    /// Retires an owner's handle, cancelling pending input or wiping an answer
    /// that won a race with owner cancellation. Never allocates or reopens it.
    pub fn discard(self: *Broker, id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const entry = self.entries.get(id) orelse return;
        if (entry.resolution == null) self.resolve(entry, .cancelled, null);
        self.retire(entry);
    }
    pub fn cancelAll(self: *Broker) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var it = self.entries.valueIterator();
        while (it.next()) |entry| if (entry.*.resolution == null) {
            self.resolve(entry.*, .cancelled, null);
        };
    }
    /// Host-side timeout or lifecycle end. Unlike `cancel`, an expiry never
    /// cancels the owning root.
    pub fn expire(self: *Broker, id: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const entry = self.entries.get(id) orelse return;
        if (entry.resolution == null) self.resolve(entry, .expired, null);
    }
    /// Nonblocking wizard poll. Null means pending; cancellation is error.Canceled.
    /// The successful response is consumed once, with the same ownership as wait.
    /// Reporting the outcome retires the entry; a later call is InteractionClosed.
    pub fn take(self: *Broker, alloc: Allocator, id: []const u8) !?Response {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const entry = self.entries.get(id) orelse return error.InteractionClosed;
        if (entry.resolution == null) return null;
        if (entry.resolution != .answered) {
            self.retire(entry);
            return error.Canceled;
        }
        const answer = entry.answer orelse {
            self.retire(entry);
            return error.InteractionClosed;
        };
        const parsed = try std.json.parseFromSlice(Value, alloc, answer, .{ .allocate = .alloc_always });
        self.retire(entry);
        return .{ .value = parsed };
    }
    pub fn wait(self: *Broker, alloc: Allocator, id: []const u8, cancel_flag: ?*const std.atomic.Value(bool)) !Response {
        self.mutex.lockUncancelable(io_mod.getIo());
        const entry = self.entries.get(id) orelse {
            self.mutex.unlock(io_mod.getIo());
            return error.InteractionClosed;
        };
        const sink = if (entry.scope == .turn) self.sink else null;
        self.mutex.unlock(io_mod.getIo());
        if (sink) |observer| if (observer.wait_fn) |notify| if (cancel_flag) |flag| notify(observer.ctx, flag, true);
        defer if (sink) |observer| if (observer.wait_fn) |notify| if (cancel_flag) |flag| notify(observer.ctx, flag, false);
        errdefer self.discard(id);
        while (!entry.ready.isSet()) {
            if (cancel_flag) |flag| if (flag.load(.acquire)) {
                self.cancel(null, id) catch |err| switch (err) {
                    error.InteractionClosed => {},
                };
            };
            if (self.cooperative_pulse) |pulse| {
                if (entry.ready.isSet()) continue;
                try pulse.pulse();
                if (!entry.ready.isSet()) try io_mod.sleep(10 * std.time.ns_per_ms);
                continue;
            }
            if (cancel_flag != null) {
                entry.ready.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => continue,
                    else => return err,
                };
            } else try entry.ready.wait(io_mod.getIo());
        }
        return (try self.take(alloc, id)) orelse error.InteractionClosed;
    }

    fn permissionDisplayId(self: *Broker, actual_id: u64) !u64 {
        if (actual_id != 0) return actual_id;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const id = self.next_permission_request_id;
        if (id == 0) return error.RequestIdExhausted;
        self.next_permission_request_id = std.math.add(u64, id, 1) catch 0;
        return id;
    }

    pub fn requestPermission(self: *Broker, alloc: Allocator, request: permission_request.PermissionRequest, call: types.ToolCall, review: ?*const diff_mod.FileReview, root_origin: Origin, cancel_flag: ?*const std.atomic.Value(bool)) !permission_request.OwnedPermissionResponse {
        const id = try self.openPermission(alloc, request, call, review, root_origin);
        var response = self.wait(alloc, id, cancel_flag) catch |err| switch (err) {
            error.Canceled => return permission_request.OwnedPermissionResponse.init(alloc, .deny, null),
            else => return err,
        };
        defer response.deinit();
        return permissionResponse(alloc, response);
    }

    /// Opens without waiting; the owner polls `take` and decodes the answer
    /// with `permissionResponse`. A call without a name (a relayed child
    /// request) omits the tool and argument detail.
    pub fn openPermission(self: *Broker, alloc: Allocator, request: permission_request.PermissionRequest, call: types.ToolCall, review: ?*const diff_mod.FileReview, root_origin: Origin) ![]const u8 {
        const title = if (request.desktop) |desktop|
            localized.text(.ui_approval, if (desktop.access == .observe) "question_desktop_observe" else "question_desktop_input")
        else if (request.command != null)
            localized.text(.ui_approval, "question_command")
        else if (request.file != null)
            localized.text(.ui_approval, "question_write_file")
        else
            localized.text(.ui_approval, "question_generic");
        const choices = [_]struct { id: []const u8, label: localized.LocalizedText, scope: []const u8 }{
            .{ .id = "once", .label = localized.text(.acp, "allow_once"), .scope = "once" },
            .{ .id = "always", .label = localized.text(.acp, "allow_session"), .scope = "always" },
            .{ .id = "deny", .label = localized.text(.acp, "reject"), .scope = "deny" },
        };
        const request_id = try self.permissionDisplayId(request.id);
        const json = try std.json.Stringify.valueAlloc(alloc, .{
            .action = .{ .tool = if (call.name.len == 0) null else call.name, .summary = request.label, .detail = request.command orelse request.tool_arguments_preview orelse if (request.file != null) request.label else if (call.arguments_json.len == 0) null else call.arguments_json, .targets = if (request.desktop) |desktop| &[_][]const u8{desktop.grant_target} else if (request.file) |file| &[_][]const u8{file.preview.path} else &[_][]const u8{} },
            .presentation = PermissionPresentation.fromRequest(request, review, request_id),
            .risk_markers = [_][]const u8{},
            .choices = if (request.confirmation_only) &[_]@TypeOf(choices[0]){ choices[0], choices[2] } else &choices,
        }, .{});
        defer alloc.free(json);
        var payload = try std.json.parseFromSlice(Value, alloc, json, .{});
        defer payload.deinit();
        const turn_id = if (request.root_turn_id != 0) try std.fmt.allocPrint(alloc, "t{d}", .{request.root_turn_id}) else null;
        defer if (turn_id) |turn| alloc.free(turn);
        return self.open(.{ .kind = .permission, .title = title, .turn_id = turn_id, .origin = switch (request.origin) {
            .active_session => root_origin,
            .subagent => |label| .{ .kind = .child, .label = label },
        }, .payload = payload.value, .file_review = review });
    }

    pub fn permissionResponse(alloc: Allocator, response: Response) !permission_request.OwnedPermissionResponse {
        const choice = string(response.value.value.object.get("choice_id")).?;
        const decision: types.ToolPermissionDecision = if (std.mem.eql(u8, choice, "once")) .once else if (std.mem.eql(u8, choice, "always")) .always else .deny;
        const feedback = if (string(response.value.value.object.get("feedback"))) |text| try alloc.dupe(u8, text) else null;
        return permission_request.OwnedPermissionResponse.init(alloc, decision, feedback);
    }

    pub fn requestQuestions(self: *Broker, alloc: Allocator, entries: []const types.QuestionBatchEntry, route: QuestionRoute, cancel_flag: ?*const std.atomic.Value(bool)) !?[][]u8 {
        if (entries.len == 0) return try alloc.alloc([]u8, 0);
        const id = try self.openQuestions(alloc, entries, route);
        var response = self.wait(alloc, id, cancel_flag) catch |err| switch (err) {
            error.Canceled => return null,
            else => return err,
        };
        defer response.deinit();
        return try questionAnswers(alloc, entries, response);
    }

    /// Opens a nonempty batch without waiting; the owner waits on the returned
    /// id and decodes the answer with `questionAnswers`.
    pub fn openQuestions(self: *Broker, alloc: Allocator, entries: []const types.QuestionBatchEntry, route: QuestionRoute) ![]const u8 {
        std.debug.assert(entries.len != 0);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var questions: std.json.Array = .init(a);
        for (entries, 0..) |entry, index| {
            // Masked submission prompts must never be projected as text questions.
            if (entry.masked) return error.SecretRequiresSecretInteraction;
            var options: std.json.Array = .init(a);
            for (entry.options, 0..) |option, option_index| {
                var object: std.json.ObjectMap = .empty;
                try object.put(a, "id", .{ .string = try std.fmt.allocPrint(a, "{d}", .{option_index}) });
                try object.put(a, "label", .{ .string = option.label });
                if (option.description) |description| try object.put(a, "description", .{ .string = description });
                try options.append(.{ .object = object });
            }
            var object: std.json.ObjectMap = .empty;
            try object.put(a, "id", .{ .string = try std.fmt.allocPrint(a, "{d}", .{index}) });
            try object.put(a, "prompt", .{ .string = entry.question });
            try object.put(a, "options", .{ .array = options });
            try object.put(a, "multi", .{ .bool = false });
            try object.put(a, "allow_other", .{ .bool = entry.submission != .choice });
            try questions.append(.{ .object = object });
        }
        var payload: std.json.ObjectMap = .empty;
        try payload.put(a, "questions", .{ .array = questions });
        const turn_id = if (route.root_turn_id != 0) try std.fmt.allocPrint(a, "t{d}", .{route.root_turn_id}) else null;
        return self.open(.{ .kind = .question, .title = .{ .literal = entries[0].question }, .turn_id = turn_id, .origin = route.origin, .payload = .{ .object = payload }, .tool_call_id = route.tool_call_id, .publish_resolution = route.publish_resolution });
    }

    /// Decodes an answered `openQuestions` batch into caller-owned answers.
    pub fn questionAnswers(alloc: Allocator, entries: []const types.QuestionBatchEntry, response: Response) ![][]u8 {
        const answers = response.value.value.object.get("answers").?.array.items;
        const result = try alloc.alloc([]u8, entries.len);
        errdefer alloc.free(result);
        var copied: usize = 0;
        errdefer for (result[0..copied]) |answer| alloc.free(answer);
        for (entries, 0..) |entry, index| {
            var key_buffer: [20]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buffer, "{d}", .{index}) catch unreachable;
            var found: ?Value = null;
            for (answers) |answer| if (std.mem.eql(u8, string(answer.object.get("id")).?, key)) {
                found = answer;
                break;
            };
            const answer = found orelse return error.InvalidResponse;
            const selected = answer.object.get("selected").?.array.items;
            const text = if (string(answer.object.get("other"))) |other| other else blk: {
                const option_index = try std.fmt.parseInt(usize, selected[0].string, 10);
                break :blk entry.options[option_index].label;
            };
            result[index] = if (entry.submission == .none) try alloc.dupe(u8, text) else if (string(answer.object.get("other"))) |_| try std.json.Stringify.valueAlloc(alloc, .{ .value = text }, .{}) else try std.json.Stringify.valueAlloc(alloc, .{ .option = try std.fmt.parseInt(usize, selected[0].string, 10) }, .{});
            copied += 1;
        }
        return result;
    }

    /// Opens a blocking visual workbench interaction (mode = "blocking") without waiting.
    /// Secret fields listed in `secret_fields` never enter resolution events.
    pub fn openVisual(
        self: *Broker,
        alloc: Allocator,
        visual_id: []const u8,
        state_rev: ?u64,
        block_id: ?[]const u8,
        title: []const u8,
        secret_fields: []const []const u8,
        route: QuestionRoute,
    ) ![]const u8 {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var payload: std.json.ObjectMap = .empty;
        try payload.put(a, "visual_id", .{ .string = visual_id });
        if (state_rev) |rev| try payload.put(a, "state_rev", .{ .integer = std.math.cast(i64, rev) orelse return error.InvalidRequest });
        if (block_id) |id| try payload.put(a, "block_id", .{ .string = id });
        if (secret_fields.len > 0) {
            var secrets: std.json.Array = .init(a);
            for (secret_fields) |name| try secrets.append(.{ .string = name });
            try payload.put(a, "secret_fields", .{ .array = secrets });
        }
        const turn_id = if (route.root_turn_id != 0) try std.fmt.allocPrint(a, "t{d}", .{route.root_turn_id}) else null;
        return self.open(.{
            .kind = .visual,
            .title = .{ .literal = title },
            .turn_id = turn_id,
            .origin = route.origin,
            .payload = .{ .object = payload },
            .tool_call_id = route.tool_call_id,
            .publish_resolution = secret_fields.len > 0 and route.publish_resolution,
        });
    }

    /// Opens a blocking visual interaction and waits for it. Returns owned JSON
    /// of the validated response (`{ action_id, label?, payload?, values? }`)
    /// with every `secret_fields` value replaced by a marker, or null if
    /// cancelled.
    pub fn requestVisual(
        self: *Broker,
        alloc: Allocator,
        visual_id: []const u8,
        state_rev: ?u64,
        block_id: ?[]const u8,
        title: []const u8,
        secret_fields: []const []const u8,
        route: QuestionRoute,
        cancel_flag: ?*const std.atomic.Value(bool),
    ) !?[]u8 {
        const id = try self.openVisual(alloc, visual_id, state_rev, block_id, title, secret_fields, route);
        var response = self.wait(alloc, id, cancel_flag) catch |err| switch (err) {
            error.Canceled => return null,
            else => return err,
        };
        defer response.deinit();
        return try visualResponse(alloc, &response, secret_fields);
    }

    /// Owned JSON of an answered visual interaction, every `secret_fields`
    /// value wiped and replaced by a marker.
    pub fn visualResponse(alloc: Allocator, response: *Response, secret_fields: []const []const u8) ![]u8 {
        // The marker is a literal, cleared again before the response's own wipe.
        const marker = "[secret provided]";
        const values = response.value.value.object.get("values");
        if (values) |object| if (object == .object) for (secret_fields) |name| {
            if (object.object.getPtr(name)) |slot| {
                wipe(slot.*);
                slot.* = .{ .string = marker };
            }
        };
        defer if (values) |object| if (object == .object) for (secret_fields) |name| {
            if (object.object.getPtr(name)) |slot| slot.* = .null;
        };
        return std.json.Stringify.valueAlloc(alloc, response.value.value, .{});
    }
};

fn requestOrigin(request: Value) Origin {
    const origin = request.object.get("origin").?.object;
    const kind = string(origin.get("kind")).?;
    return .{ .kind = if (std.mem.eql(u8, kind, "child")) .child else if (std.mem.eql(u8, kind, "background")) .background else .root, .label = string(origin.get("label")) };
}

fn resolutionEvent(entry: *const Entry, questions: []const ResolvedQuestion, cancelled: bool) QuestionResolution {
    return .{ .interaction_id = entry.id, .turn_id = string(entry.request.value.object.get("turn_id")).?, .origin = requestOrigin(entry.request.value), .questions = questions, .cancelled = cancelled, .tool_call_id = entry.tool_call_id };
}

fn resolutionQuestions(alloc: Allocator, kind: Kind, request: Value) ![]const ResolvedQuestion {
    if (string(request.object.get("turn_id")) == null) return &.{};
    switch (kind) {
        .question => {
            const source = request.object.get("questions") orelse return error.InvalidRequest;
            if (source != .array) return error.InvalidRequest;
            const questions = try alloc.alloc(ResolvedQuestion, source.array.items.len);
            for (source.array.items, questions) |question, *result| {
                result.* = .{ .prompt = try localized.LocalizedText.jsonParseFromValue(alloc, question.object.get("prompt") orelse return error.InvalidRequest, .{}) };
            }
            return questions;
        },
        .secret => {
            const questions = try alloc.alloc(ResolvedQuestion, 1);
            questions[0] = .{ .prompt = try localized.LocalizedText.jsonParseFromValue(alloc, request.object.get("prompt") orelse request.object.get("title").?, .{}) };
            return questions;
        },
        .form => {
            const fields = request.object.get("fields") orelse return &.{};
            var count: usize = 0;
            for (fields.array.items) |field| if (std.mem.eql(u8, string(field.object.get("type")) orelse "", "password")) {
                count += 1;
            };
            const questions = try alloc.alloc(ResolvedQuestion, count);
            var index: usize = 0;
            for (fields.array.items) |field| {
                if (!std.mem.eql(u8, string(field.object.get("type")) orelse "", "password")) continue;
                questions[index] = .{ .prompt = try localized.LocalizedText.jsonParseFromValue(alloc, field.object.get("label") orelse return error.InvalidRequest, .{}) };
                index += 1;
            }
            return questions;
        },
        .visual => {
            const secrets = request.object.get("secret_fields") orelse return &.{};
            if (secrets != .array or secrets.array.items.len == 0) return &.{};
            const questions = try alloc.alloc(ResolvedQuestion, secrets.array.items.len);
            for (secrets.array.items, questions) |field_name, *result| {
                result.* = .{ .prompt = .{ .literal = string(field_name) orelse return error.InvalidRequest } };
            }
            return questions;
        },
        else => return &.{},
    }
}

fn answeredResolutionQuestions(alloc: Allocator, entry: *const Entry, response: Value) ![]const ResolvedQuestion {
    if (entry.resolution_questions.len == 0) return &.{};
    const result = try alloc.dupe(ResolvedQuestion, entry.resolution_questions);
    const provided = localized.text(.ui_transcript, "question_provided");
    switch (entry.kind) {
        .question => {
            const questions = entry.request.value.object.get("questions").?.array.items;
            for (questions, result) |question, *resolved| {
                const id = string(question.object.get("id")).?;
                const answer = found: {
                    for (response.object.get("answers").?.array.items) |answer| if (std.mem.eql(u8, id, string(answer.object.get("id")).?)) break :found answer;
                    return error.InvalidResponse;
                };
                const selected = answer.object.get("selected").?.array.items;
                if (selected.len != 0) {
                    const labels = try alloc.alloc(localized.LocalizedText, selected.len);
                    for (selected, labels) |selection, *label| {
                        const option_label = found: {
                            for (question.object.get("options").?.array.items) |option| if (std.mem.eql(u8, selection.string, string(option.object.get("id")).?)) break :found option.object.get("label").?;
                            return error.InvalidResponse;
                        };
                        label.* = try localized.LocalizedText.jsonParseFromValue(alloc, option_label, .{});
                    }
                    resolved.answers = labels;
                }
                if (string(answer.object.get("other"))) |text| resolved.other_text = .{ .literal = text };
            }
        },
        .secret => result[0].other_text = provided,
        .form => {
            var index: usize = 0;
            for (entry.request.value.object.get("fields").?.array.items) |field| {
                if (!std.mem.eql(u8, string(field.object.get("type")) orelse "", "password")) continue;
                if (response.object.get("values").?.object.contains(string(field.object.get("id")).?)) result[index].other_text = provided;
                index += 1;
            }
        },
        .visual => {
            if (entry.request.value.object.get("secret_fields")) |secrets| {
                if (secrets == .array) {
                    const values = response.object.get("values");
                    for (secrets.array.items, result) |field_name, *resolved| {
                        if (values) |vals| {
                            if (vals == .object and vals.object.contains(string(field_name) orelse "")) {
                                resolved.other_text = provided;
                            }
                        }
                    }
                }
            }
        },
        else => unreachable,
    }
    return result;
}

fn string(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}
fn hasId(options: Value, id: []const u8) bool {
    if (options != .array) return false;
    for (options.array.items) |option| {
        if (option == .object) if (string(option.object.get("id"))) |candidate| if (std.mem.eql(u8, candidate, id)) return true;
    }
    return false;
}
fn validate(entry: *const Entry, value: Value) !void {
    if (value != .object) return error.InvalidResponse;
    const request = entry.request.value.object;
    switch (entry.kind) {
        .permission => {
            const id = string(value.object.get("choice_id")) orelse return error.InvalidResponse;
            if (!hasId(request.get("choices") orelse return error.InvalidResponse, id)) return error.InvalidResponse;
            if (value.object.get("feedback")) |feedback| if (feedback != .string) return error.InvalidResponse;
        },
        .secret => {
            if (string(value.object.get("secret")) == null) return error.InvalidResponse;
        },
        .confirm => {
            const confirmed = value.object.get("confirmed") orelse return error.InvalidResponse;
            if (confirmed != .bool) return error.InvalidResponse;
            if (confirmed.bool) if (string(request.get("typed_confirmation"))) |expected| {
                const typed = string(value.object.get("typed")) orelse return error.InvalidResponse;
                if (!std.mem.eql(u8, expected, typed)) return error.InvalidResponse;
            };
        },
        .choice => {
            try validateSelected(value.object.get("selected"), request.get("options"), request.get("multi"));
            if (value.object.get("selected").?.array.items.len == 0) return error.InvalidResponse;
        },
        .question => {
            const answers = value.object.get("answers") orelse return error.InvalidResponse;
            const questions = request.get("questions") orelse return error.InvalidResponse;
            if (answers != .array or questions != .array or answers.array.items.len != questions.array.items.len) return error.InvalidResponse;
            for (questions.array.items) |question| {
                const id = string(question.object.get("id")) orelse return error.InvalidResponse;
                var found = false;
                for (answers.array.items) |answer| {
                    if (answer != .object) return error.InvalidResponse;
                    if (!std.mem.eql(u8, string(answer.object.get("id")) orelse return error.InvalidResponse, id)) continue;
                    if (found) return error.InvalidResponse;
                    found = true;
                    const other = answer.object.get("other");
                    if (other) |text| {
                        if (text != .string) return error.InvalidResponse;
                        const allowed = question.object.get("allow_other") orelse return error.InvalidResponse;
                        if (allowed != .bool or !allowed.bool) return error.InvalidResponse;
                    }
                    try validateSelected(answer.object.get("selected"), question.object.get("options"), question.object.get("multi"));
                    const selected = answer.object.get("selected").?.array;
                    if (selected.items.len == 0 and other == null) return error.InvalidResponse;
                    if (other != null and selected.items.len > 0 and !question.object.get("multi").?.bool) return error.InvalidResponse;
                }
                if (!found) return error.InvalidResponse;
            }
        },
        .form => {
            const values = value.object.get("values") orelse return error.InvalidResponse;
            const fields = request.get("fields") orelse return error.InvalidResponse;
            if (values != .object or fields != .array) return error.InvalidResponse;
            var require_fields = true;
            if (request.get("actions")) |actions| {
                if (actions != .null) {
                    if (actions != .array) return error.InvalidResponse;
                    const action_id = string(value.object.get("action")) orelse return error.InvalidResponse;
                    const action = found: {
                        for (actions.array.items) |candidate| {
                            if (candidate != .object) return error.InvalidResponse;
                            if (std.mem.eql(u8, action_id, string(candidate.object.get("id")) orelse return error.InvalidResponse)) break :found candidate;
                        }
                        return error.InvalidResponse;
                    };
                    require_fields = std.mem.eql(u8, string(action.object.get("role")) orelse return error.InvalidResponse, "submit");
                } else if (string(value.object.get("action")) != null) return error.InvalidResponse;
            } else if (string(value.object.get("action")) != null) return error.InvalidResponse;
            for (fields.array.items) |field| {
                const object = field.object;
                const id = string(object.get("id")) orelse return error.InvalidResponse;
                const v = values.object.get(id) orelse {
                    const required = object.get("required") orelse return error.InvalidResponse;
                    if (require_fields and required == .bool and required.bool) return error.InvalidResponse;
                    continue;
                };
                const field_type = string(object.get("type")) orelse return error.InvalidResponse;
                if (std.mem.eql(u8, field_type, "bool")) {
                    if (v != .bool) return error.InvalidResponse;
                } else if (std.mem.eql(u8, field_type, "number")) {
                    if (v != .integer and v != .float and v != .number_string) return error.InvalidResponse;
                } else {
                    if (v != .string) return error.InvalidResponse;
                    if (std.mem.eql(u8, field_type, "select")) if (!hasId(object.get("options") orelse return error.InvalidResponse, v.string)) return error.InvalidResponse;
                    if (require_fields) if (object.get("required")) |required| if (required == .bool and required.bool and v.string.len == 0) return error.InvalidResponse;
                }
            }
        },
        .elicitation => {
            const action = string(value.object.get("action")) orelse return error.InvalidResponse;
            if (!std.mem.eql(u8, action, "accept") and !std.mem.eql(u8, action, "decline") and !std.mem.eql(u8, action, "cancel")) return error.InvalidResponse;
        },
        .visual => {
            const action_id = string(value.object.get("action_id")) orelse return error.InvalidResponse;
            if (action_id.len == 0) return error.InvalidResponse;
            if (value.object.get("label")) |label| if (label != .string) return error.InvalidResponse;
            if (value.object.get("values")) |values| if (values != .object) return error.InvalidResponse;
        },
    }
}
fn validateSelected(selected_value: ?Value, options_value: ?Value, multi_value: ?Value) !void {
    const selected = selected_value orelse return error.InvalidResponse;
    const options = options_value orelse return error.InvalidResponse;
    if (selected != .array) return error.InvalidResponse;
    const multi = multi_value orelse return error.InvalidResponse;
    if (multi != .bool or (!multi.bool and selected.array.items.len > 1)) return error.InvalidResponse;
    for (selected.array.items, 0..) |item, index| {
        if (item != .string or !hasId(options, item.string)) return error.InvalidResponse;
        for (selected.array.items[0..index]) |prior| if (std.mem.eql(u8, prior.string, item.string)) return error.InvalidResponse;
    }
}
fn wipe(value: Value) void {
    switch (value) {
        .string => |text| std.crypto.secureZero(u8, @constCast(text)),
        .array => |array| for (array.items) |item| {
            wipe(item);
        },
        .object => |object| {
            for (object.values()) |item| wipe(item);
        },
        else => {},
    }
}

test "interaction broker first response wins and pending survives disconnect" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "session");
    defer broker.deinit();
    var payload = try std.json.parseFromSlice(Value, alloc, "{\"action\":{\"tool\":\"write_file\",\"summary\":\"write\",\"detail\":\"file\",\"targets\":[]},\"risk_markers\":[],\"choices\":[{\"id\":\"once\",\"label\":\"Allow once\",\"scope\":\"once\"}]}", .{});
    defer payload.deinit();
    const Recorder = struct {
        opened: usize = 0,
        attention: usize = 0,
        resolved: usize = 0,
        fn emit(ctx: *anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .opened => self.opened += 1,
                .attention => self.attention += 1,
                .resolved => self.resolved += 1,
                else => {},
            }
        }
    };
    var recorder: Recorder = .{};
    broker.setSink(.{ .ctx = &recorder, .event_fn = Recorder.emit });
    const id = try broker.open(.{ .kind = .permission, .title = .{ .literal = "Write file" }, .payload = payload.value });
    try std.testing.expectEqual(@as(usize, 1), recorder.opened);
    try std.testing.expectEqual(@as(usize, 1), broker.pendingCount());
    // There is deliberately no disconnect cancellation API: the session owns pending decisions.
    const pending = try broker.pendingJson(alloc);
    defer alloc.free(pending);
    try std.testing.expect(std.mem.indexOf(u8, pending, id) != null);
    var answer = try std.json.parseFromSlice(Value, alloc, "{\"choice_id\":\"once\"}", .{});
    defer answer.deinit();
    try broker.respond(1, id, answer.value);
    try std.testing.expectError(error.InteractionClosed, broker.respond(2, id, answer.value));
    try std.testing.expectEqual(@as(usize, 1), recorder.resolved);
    var response = try broker.wait(alloc, id, null);
    defer response.deinit();
    try std.testing.expectEqualStrings("once", string(response.value.value.object.get("choice_id")).?);
}

test "interaction broker secret never enters events or snapshots" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "session");
    defer broker.deinit();
    const Recorder = struct {
        leaked: bool = false,
        fn emit(ctx: *anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (event == .opened) self.leaked = std.mem.indexOf(u8, event.opened.json, "test-private-secret") != null;
        }
    };
    var recorder: Recorder = .{};
    broker.setSink(.{ .ctx = &recorder, .event_fn = Recorder.emit });
    var payload = try std.json.parseFromSlice(Value, alloc, "{\"prompt\":\"Sign in\",\"field_label\":\"API key\"}", .{});
    defer payload.deinit();
    const id = try broker.open(.{ .kind = .secret, .title = .{ .literal = "API key" }, .payload = payload.value });
    var answer = try std.json.parseFromSlice(Value, alloc, "{\"secret\":\"test-private-secret\"}", .{});
    defer answer.deinit();
    try broker.respond(1, id, answer.value);
    const pending = try broker.pendingJson(alloc);
    defer alloc.free(pending);
    try std.testing.expect(!recorder.leaked);
    try std.testing.expect(std.mem.indexOf(u8, pending, "test-private-secret") == null);
    var response = try broker.wait(alloc, id, null);
    defer response.deinit();
    try std.testing.expectEqualStrings("test-private-secret", string(response.value.value.object.get("secret")).?);
}

test "interaction broker validates every response kind without closing invalid input" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "session");
    defer broker.deinit();
    const cases = [_]struct { kind: Kind, request: []const u8, invalid: []const u8, valid: []const u8 }{
        .{ .kind = .permission, .request = "{\"choices\":[{\"id\":\"once\"}]}", .invalid = "{\"choice_id\":\"always\"}", .valid = "{\"choice_id\":\"once\"}" },
        .{ .kind = .question, .request = "{\"questions\":[{\"id\":\"q\",\"options\":[{\"id\":\"a\"}],\"multi\":false,\"allow_other\":false}]}", .invalid = "{\"answers\":[{\"id\":\"q\",\"selected\":[\"a\"],\"other\":\"unsafe\"}]}", .valid = "{\"answers\":[{\"id\":\"q\",\"selected\":[\"a\"]}]}" },
        .{ .kind = .question, .request = "{\"questions\":[{\"id\":\"q\",\"options\":[{\"id\":\"a\"}],\"multi\":false,\"allow_other\":true}]}", .invalid = "{\"answers\":[{\"id\":\"q\",\"selected\":[\"a\"],\"other\":\"other\"}]}", .valid = "{\"answers\":[{\"id\":\"q\",\"selected\":[],\"other\":\"other\"}]}" },
        .{ .kind = .secret, .request = "{\"prompt\":\"Key\",\"field_label\":\"Key\"}", .invalid = "{\"secret\":7}", .valid = "{\"secret\":\"private\"}" },
        .{ .kind = .confirm, .request = "{\"typed_confirmation\":\"RESTORE\"}", .invalid = "{\"confirmed\":true,\"typed\":\"restore\"}", .valid = "{\"confirmed\":true,\"typed\":\"RESTORE\"}" },
        .{ .kind = .form, .request = "{\"fields\":[{\"id\":\"token\",\"type\":\"password\",\"required\":true}]}", .invalid = "{\"values\":{\"token\":\"\"}}", .valid = "{\"values\":{\"token\":\"private\"}}" },
        .{ .kind = .choice, .request = "{\"options\":[{\"id\":\"apply\"}],\"multi\":false}", .invalid = "{\"selected\":[\"apply\",\"apply\"]}", .valid = "{\"selected\":[\"apply\"]}" },
        .{ .kind = .choice, .request = "{\"options\":[{\"id\":\"apply\"}],\"multi\":false}", .invalid = "{\"selected\":[]}", .valid = "{\"selected\":[\"apply\"]}" },
        .{ .kind = .elicitation, .request = "{\"mode\":\"form\",\"message\":\"Details\"}", .invalid = "{\"action\":\"unknown\"}", .valid = "{\"action\":\"decline\"}" },
    };
    for (cases) |case| {
        var request = try std.json.parseFromSlice(Value, alloc, case.request, .{});
        defer request.deinit();
        const id = try broker.open(.{ .kind = case.kind, .title = .{ .literal = "Decision" }, .payload = request.value });
        var invalid = try std.json.parseFromSlice(Value, alloc, case.invalid, .{});
        defer invalid.deinit();
        try std.testing.expectError(error.InvalidResponse, broker.respond(1, id, invalid.value));
        try std.testing.expectEqual(@as(usize, 1), broker.pendingCount());
        var valid = try std.json.parseFromSlice(Value, alloc, case.valid, .{});
        defer valid.deinit();
        try broker.respond(2, id, valid.value);
        var response = (try broker.take(alloc, id)).?;
        response.deinit();
    }
}

test "interaction broker cancellation wakes blocked host and preserves secret defaults boundary" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "session");
    defer broker.deinit();
    var payload = try std.json.parseFromSlice(Value, alloc, "{\"prompt\":\"Key\",\"field_label\":\"Key\",\"secret\":\"must not emit\"}", .{});
    defer payload.deinit();
    try std.testing.expectError(error.InvalidRequest, broker.open(.{ .kind = .secret, .title = .{ .literal = "Key" }, .payload = payload.value }));
    var form = try std.json.parseFromSlice(Value, alloc, "{\"fields\":[{\"id\":\"key\",\"type\":\"password\",\"default\":\"must not emit\"}]}", .{});
    defer form.deinit();
    try std.testing.expectError(error.InvalidRequest, broker.open(.{ .kind = .form, .title = .{ .literal = "Key" }, .payload = form.value }));
    var confirm = try std.json.parseFromSlice(Value, alloc, "{\"prompt\":\"Cancel?\"}", .{});
    defer confirm.deinit();
    const id = try broker.open(.{ .kind = .confirm, .title = .{ .literal = "Cancel" }, .payload = confirm.value });
    try std.testing.expect((try broker.take(alloc, id)) == null);
    var flag = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Canceled, broker.wait(alloc, id, &flag));
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
}

test "interaction broker question resumes blocking host with caller owned answers" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "session");
    defer broker.deinit();
    const Fixture = struct {
        broker: *Broker,
        opened: std.Io.Event = .unset,
        id: ?[]const u8 = null,
        answers: ?[][]u8 = null,
        failure: ?anyerror = null,
        call_id: [13]u8 = "question-call".*,
        resolution_call_matches: bool = false,
        fn event(ctx: *anyopaque, value: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (value == .opened) {
                self.id = value.opened.interaction_id;
                self.opened.set(io_mod.getIo());
            }
            if (value == .question_resolution) {
                self.resolution_call_matches = std.mem.eql(u8, value.question_resolution.tool_call_id orelse "", "question-call");
            }
        }
        fn run(self: *@This()) void {
            self.answers = self.broker.requestQuestions(std.testing.allocator, &.{.{ .question = "What next?", .options = &.{ .{ .label = "Inspect" }, .{ .label = "Test" } } }}, .{ .root_turn_id = 19, .origin = .{ .kind = .background }, .tool_call_id = &self.call_id }, null) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    var fixture: Fixture = .{ .broker = &broker };
    broker.setSink(.{ .ctx = &fixture, .event_fn = Fixture.event });
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    var joined = false;
    defer if (!joined) {
        broker.cancelAll();
        thread.join();
    };
    try fixture.opened.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromSeconds(3), .clock = .awake } });
    const pending_json = try broker.pendingJson(alloc);
    defer alloc.free(pending_json);
    var pending = try std.json.parseFromSlice(Value, alloc, pending_json, .{});
    defer pending.deinit();
    const question = pending.value.array.items[0].object;
    try std.testing.expectEqualStrings("t19", question.get("turn_id").?.string);
    try std.testing.expectEqualStrings("background", question.get("origin").?.object.get("kind").?.string);
    try std.testing.expect(question.get("tool_call_id") == null);
    fixture.call_id[0] = 'x';
    var response = try std.json.parseFromSlice(Value, alloc, "{\"answers\":[{\"id\":\"0\",\"selected\":[\"1\"]}]}", .{});
    defer response.deinit();
    try broker.respond(7, fixture.id.?, response.value);
    thread.join();
    joined = true;
    if (fixture.failure) |failure| return failure;
    const answers = fixture.answers orelse return error.TestUnexpectedResult;
    defer {
        for (answers) |answer| alloc.free(answer);
        alloc.free(answers);
    }
    try std.testing.expectEqual(@as(usize, 1), answers.len);
    try std.testing.expectEqualStrings("Test", answers[0]);
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
    try std.testing.expect(fixture.resolution_call_matches);
}

test "interaction broker typed permission adapter denies cancellation" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "session");
    defer broker.deinit();
    var cancelled = std.atomic.Value(bool).init(true);
    var response = try broker.requestPermission(alloc, .{
        .label = "desktop(input)",
        .root_turn_id = 7,
        .desktop = .{ .access = .input, .grant_target = "machine/app" },
    }, .{ .id = "permission", .name = "desktop", .arguments_json = "{\"action\":\"click\"}" }, null, .{}, &cancelled);
    defer response.deinit();
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, response.decision);
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
    var confirmation = try broker.requestPermission(alloc, .{ .label = "Remember rule", .confirmation_only = true }, .{ .id = "remember", .name = "shell", .arguments_json = "{}" }, null, .{}, &cancelled);
    defer confirmation.deinit();
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, confirmation.decision);
}

fn permissionInteractionForTest(request: permission_request.PermissionRequest, origin: Origin) !std.json.Parsed(Value) {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "presentation-session");
    defer broker.deinit();
    const Capture = struct {
        json: ?[]u8 = null,
        failure: ?anyerror = null,

        fn event(raw: *anyopaque, value: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (value == .opened) self.json = std.testing.allocator.dupe(u8, value.opened.json) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    var capture: Capture = .{};
    defer if (capture.json) |json| alloc.free(json);
    broker.setSink(.{ .ctx = &capture, .event_fn = Capture.event });
    var cancelled = std.atomic.Value(bool).init(true);
    var response = try broker.requestPermission(alloc, request, .{
        .id = "presentation-call",
        .name = "opaque_tool",
        .arguments_json = "{\"original\":true}",
    }, null, origin, &cancelled);
    defer response.deinit();
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, response.decision);
    if (capture.failure) |err| return err;
    return std.json.parseFromSlice(Value, alloc, capture.json orelse return error.TestUnexpectedResult, .{ .allocate = .alloc_always });
}

test "interaction file review preserves every frozen row and closes with its permission" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "review-session");
    defer broker.deinit();
    var review = try diff_mod.FileReview.init(alloc, "", "immutable row\n" ** 20);
    defer review.deinit(alloc);
    const Fixture = struct {
        broker: *Broker,
        review: *const diff_mod.FileReview,
        id: ?[]const u8 = null,

        fn pulse(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const a = std.testing.allocator;
            const pending_json = try self.broker.pendingJson(a);
            defer a.free(pending_json);
            var pending = try std.json.parseFromSlice(Value, a, pending_json, .{});
            defer pending.deinit();
            const request = pending.value.array.items[0].object;
            self.id = try a.dupe(u8, request.get("interaction_id").?.string);
            try std.testing.expectEqualStrings("write_file frozen.txt", request.get("action").?.object.get("detail").?.string);
            try std.testing.expect(std.mem.indexOf(u8, pending_json, "PRIVATE_RAW_ARGUMENTS") == null);
            const file = request.get("presentation").?.object.get("file").?.object;
            try std.testing.expectEqual(@as(i64, @intCast(self.review.rowCount())), file.get("row_count").?.integer);
            try std.testing.expectEqual(@as(usize, 1), file.get("preview").?.object.get("lines").?.array.items.len);
            var output: std.Io.Writer.Allocating = .init(a);
            defer output.deinit();
            try self.broker.writeFileReview(a, self.id.?, &output.writer);
            var document = try std.json.parseFromSlice(Value, a, output.written(), .{});
            defer document.deinit();
            try std.testing.expectEqual(self.review.rowCount(), document.value.object.get("lines").?.array.items.len);
            try std.testing.expect(self.review.rowCount() > diff_mod.max_preview_lines);
            try std.testing.expectEqual(@as(i64, 20), document.value.object.get("additions").?.integer);
            try std.testing.expectEqual(@as(i64, 0), document.value.object.get("deletions").?.integer);
            var answer = try std.json.parseFromSlice(Value, a, "{\"choice_id\":\"once\"}", .{});
            defer answer.deinit();
            try self.broker.respond(3, self.id.?, answer.value);
        }
    };
    var fixture: Fixture = .{ .broker = &broker, .review = &review };
    defer if (fixture.id) |id| alloc.free(id);
    broker.cooperative_pulse = .{ .ctx = &fixture, .run = Fixture.pulse };
    var response = try broker.requestPermission(alloc, .{
        .label = "write_file frozen.txt",
        .file = .{
            .kind = .write,
            .intent = .mutation,
            .preview = .{ .path = "frozen.txt", .lines = &.{.{ .op = .addition, .new_line = 1, .text = "immutable row" }}, .additions = 20, .deletions = 0, .truncated = true },
            .scope = .workspace_files,
        },
    }, .{ .id = "review-call", .name = "write_file", .arguments_json = "{\"content\":\"PRIVATE_RAW_ARGUMENTS\"}" }, &review, .{}, null);
    defer response.deinit();
    try std.testing.expectEqual(types.ToolPermissionDecision.once, response.decision);
    var output: std.Io.Writer.Allocating = .init(alloc);
    defer output.deinit();
    try std.testing.expectError(error.InteractionClosed, broker.writeFileReview(alloc, fixture.id.?, &output.writer));
    try std.testing.expectError(error.InteractionClosed, broker.writeFileReview(alloc, "unknown", &output.writer));
}

test "form actions require known ids and validate required fields only for submit" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "form-actions");
    defer broker.deinit();
    var payload = try std.json.parseFromSlice(Value, alloc, "{\"fields\":[{\"id\":\"name\",\"label\":\"Name\",\"type\":\"text\",\"required\":true},{\"id\":\"attempts\",\"label\":\"Attempts\",\"type\":\"number\",\"required\":true}],\"actions\":[{\"id\":\"next\",\"label\":\"Submit\",\"role\":\"submit\"},{\"id\":\"back\",\"label\":\"Back\",\"role\":\"back\"},{\"id\":\"inspect\",\"label\":\"Inspect\",\"role\":\"other\"}]}", .{});
    defer payload.deinit();
    const id = try broker.open(.{ .kind = .form, .title = .{ .literal = "Form" }, .payload = payload.value });
    for ([_][]const u8{
        "{\"values\":{\"name\":\"A\",\"attempts\":2}}",
        "{\"values\":{\"name\":\"A\",\"attempts\":2,\"action\":\"next\"}}",
        "{\"values\":{\"name\":\"A\",\"attempts\":2},\"action\":\"unknown\"}",
        "{\"values\":{},\"action\":\"next\"}",
        "{\"values\":{\"name\":\"\",\"attempts\":2},\"action\":\"next\"}",
        "{\"values\":{\"attempts\":\"wrong type\"},\"action\":\"back\"}",
    }) |json| {
        var invalid = try std.json.parseFromSlice(Value, alloc, json, .{});
        defer invalid.deinit();
        try std.testing.expectError(error.InvalidResponse, broker.respond(1, id, invalid.value));
        try std.testing.expectEqual(@as(usize, 1), broker.pendingCount());
    }
    var back = try std.json.parseFromSlice(Value, alloc, "{\"values\":{\"name\":\"\"},\"action\":\"back\"}", .{});
    defer back.deinit();
    try broker.respond(2, id, back.value);
    var taken = (try broker.take(alloc, id)).?;
    taken.deinit();
    const submitted = try broker.open(.{ .kind = .form, .title = .{ .literal = "Form" }, .payload = payload.value });
    var next = try std.json.parseFromSlice(Value, alloc, "{\"values\":{\"name\":\"A\",\"attempts\":2},\"action\":\"next\"}", .{});
    defer next.deinit();
    try broker.respond(3, submitted, next.value);
    var submitted_response = (try broker.take(alloc, submitted)).?;
    submitted_response.deinit();
    const inspected = try broker.open(.{ .kind = .form, .title = .{ .literal = "Form" }, .payload = payload.value });
    var other = try std.json.parseFromSlice(Value, alloc, "{\"values\":{},\"action\":\"inspect\"}", .{});
    defer other.deinit();
    try broker.respond(4, inspected, other.value);
    var other_response = (try broker.take(alloc, inspected)).?;
    other_response.deinit();
}

const TestResolutionSink = struct {
    expects_resolution: bool,
    json: ?[]u8 = null,
    failure: ?anyerror = null,
    closed: usize = 0,
    wrong_order: bool = false,

    fn event(raw: *anyopaque, value: Event) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        switch (value) {
            .question_resolution => |resolution| {
                if (self.closed != 0 or self.json != null) self.wrong_order = true;
                self.json = std.json.Stringify.valueAlloc(std.testing.allocator, resolution, .{}) catch |err| {
                    self.failure = err;
                    return;
                };
            },
            .resolved => {
                if (self.expects_resolution and self.json == null) self.wrong_order = true;
                self.closed += 1;
            },
            else => {},
        }
    }
};

test "root question resolution publishes selected labels other text and redacted submissions before closing" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { kind: Kind, root: bool = true, request: []const u8, response: []const u8, resolution: bool = true, provided: bool = false }{
        .{ .kind = .question, .request = "{\"questions\":[{\"id\":\"q\",\"prompt\":\"Which tools?\",\"options\":[{\"id\":\"option-a\",\"label\":\"Inspect\"},{\"id\":\"option-b\",\"label\":\"Test\"}],\"multi\":true,\"allow_other\":true}]}", .response = "{\"answers\":[{\"id\":\"q\",\"selected\":[\"option-b\",\"option-a\"],\"other\":\"Custom plan\"}]}" },
        .{ .kind = .secret, .request = "{\"prompt\":\"API key\",\"field_label\":\"Key\"}", .response = "{\"secret\":\"ROOT_SECRET_SENTINEL\"}", .provided = true },
        .{ .kind = .form, .request = "{\"fields\":[{\"id\":\"key\",\"label\":\"Password\",\"type\":\"password\",\"required\":true},{\"id\":\"name\",\"label\":\"Name\",\"type\":\"text\",\"required\":true}]}", .response = "{\"values\":{\"key\":\"ROOT_SECRET_SENTINEL\",\"name\":\"ORDINARY_FORM_SENTINEL\"}}", .provided = true },
        .{ .kind = .secret, .root = false, .request = "{\"prompt\":\"Wizard key\",\"field_label\":\"Key\"}", .response = "{\"secret\":\"ROOT_SECRET_SENTINEL\"}", .resolution = false },
        .{ .kind = .form, .request = "{\"fields\":[{\"id\":\"name\",\"label\":\"Name\",\"type\":\"text\",\"required\":true}]}", .response = "{\"values\":{\"name\":\"ORDINARY_FORM_SENTINEL\"}}", .resolution = false },
    };
    for (cases) |case| {
        var broker = Broker.init(alloc, "resolution-session");
        defer broker.deinit();
        var sink: TestResolutionSink = .{ .expects_resolution = case.resolution };
        defer if (sink.json) |json| alloc.free(json);
        broker.setSink(.{ .ctx = &sink, .event_fn = TestResolutionSink.event });
        var payload = try std.json.parseFromSlice(Value, alloc, case.request, .{});
        defer payload.deinit();
        const id = try broker.open(.{ .kind = case.kind, .title = .{ .literal = "Decision" }, .turn_id = if (case.root) "t42" else null, .payload = payload.value });
        var answer = try std.json.parseFromSlice(Value, alloc, case.response, .{});
        defer answer.deinit();
        try broker.respond(3, id, answer.value);
        if (sink.failure) |err| return err;
        try std.testing.expect(!sink.wrong_order);
        try std.testing.expectEqual(@as(usize, 1), sink.closed);
        if (!case.resolution) {
            try std.testing.expect(sink.json == null);
            continue;
        }
        const json = sink.json orelse return error.TestExpectedQuestionResolution;
        try std.testing.expect(std.mem.indexOf(u8, json, "ROOT_SECRET_SENTINEL") == null);
        try std.testing.expect(std.mem.indexOf(u8, json, "ORDINARY_FORM_SENTINEL") == null);
        var resolution = try std.json.parseFromSlice(Value, alloc, json, .{});
        defer resolution.deinit();
        try std.testing.expectEqualStrings("t42", resolution.value.object.get("turn_id").?.string);
        try std.testing.expect(!resolution.value.object.get("cancelled").?.bool);
        const questions = resolution.value.object.get("questions").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), questions.len);
        if (case.provided) {
            const marker = questions[0].object.get("other_text").?.object.get("_reirin_localized").?.object;
            try std.testing.expectEqualStrings("question_provided", marker.get("id").?.string);
        } else {
            const labels = questions[0].object.get("answers").?.array.items;
            try std.testing.expectEqualStrings("Test", labels[0].string);
            try std.testing.expectEqualStrings("Inspect", labels[1].string);
            try std.testing.expectEqualStrings("Custom plan", questions[0].object.get("other_text").?.string);
            try std.testing.expect(std.mem.indexOf(u8, json, "option-a") == null);
            try std.testing.expect(std.mem.indexOf(u8, json, "option-b") == null);
        }
    }
}

test "root question cancellation publishes prompt only without allocating in the broker" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "cancel-resolution");
    defer broker.deinit();
    var sink: TestResolutionSink = .{ .expects_resolution = true };
    defer if (sink.json) |json| alloc.free(json);
    broker.setSink(.{ .ctx = &sink, .event_fn = TestResolutionSink.event });
    var payload = try std.json.parseFromSlice(Value, alloc, "{\"questions\":[{\"id\":\"q\",\"prompt\":\"Continue?\",\"options\":[{\"id\":\"yes\",\"label\":\"Yes\"}],\"multi\":false,\"allow_other\":false}]}", .{});
    defer payload.deinit();
    const id = try broker.open(.{ .kind = .question, .title = .{ .literal = "Continue?" }, .turn_id = "t9", .payload = payload.value });
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    broker.alloc = failing.allocator();
    defer broker.alloc = alloc;
    try broker.cancel(4, id);
    if (sink.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 0), failing.alloc_index);
    try std.testing.expect(!sink.wrong_order);
    var resolution = try std.json.parseFromSlice(Value, alloc, sink.json orelse return error.TestExpectedQuestionResolution, .{});
    defer resolution.deinit();
    try std.testing.expect(resolution.value.object.get("cancelled").?.bool);
    const question = resolution.value.object.get("questions").?.array.items[0].object;
    try std.testing.expectEqualStrings("Continue?", question.get("prompt").?.string);
    try std.testing.expect(question.get("answers") == null);
    try std.testing.expect(question.get("other_text") == null);
}

test "permission display ids use actual request ids or monotonic broker ordinals" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "display-ids");
    defer broker.deinit();
    const Capture = struct {
        ids: [4]u64 = undefined,
        count: usize = 0,
        failure: ?anyerror = null,

        fn event(raw: *anyopaque, value: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (value != .opened) return;
            var parsed = std.json.parseFromSlice(Value, std.testing.allocator, value.opened.json, .{}) catch |err| {
                self.failure = err;
                return;
            };
            defer parsed.deinit();
            self.ids[self.count] = @intCast(parsed.value.object.get("presentation").?.object.get("request_id").?.integer);
            self.count += 1;
        }
    };
    var capture: Capture = .{};
    broker.setSink(.{ .ctx = &capture, .event_fn = Capture.event });
    var cancelled = std.atomic.Value(bool).init(true);
    for ([_]u64{ 0, 0, 72, 0 }) |request_id| {
        var response = try broker.requestPermission(alloc, .{ .id = request_id, .label = "Action" }, .{ .id = "display", .name = "tool", .arguments_json = "{}" }, null, .{}, &cancelled);
        response.deinit();
    }
    if (capture.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 4), capture.count);
    try std.testing.expectEqualSlices(u64, &.{ 1, 2, 72, 3 }, &capture.ids);
}

test "permission interaction preserves command presentation and background root ownership" {
    var interaction = try permissionInteractionForTest(.{
        .id = 73,
        .label = "shell.run touch background-marker.txt",
        .root_turn_id = 42,
        .root_request = "Create the background marker",
        .explanation = "The exact command needs your approval",
        .tool_arguments_preview = "{\"command\":\"touch background-marker.txt\"}",
        .command = "touch background-marker.txt",
        .amendment_allowed = true,
    }, .{ .kind = .background });
    defer interaction.deinit();
    const object = interaction.value.object;
    try std.testing.expectEqualStrings("t42", object.get("turn_id").?.string);
    try std.testing.expectEqualStrings("background", object.get("origin").?.object.get("kind").?.string);
    const action = object.get("action").?.object;
    try std.testing.expectEqualStrings("opaque_tool", action.get("tool").?.string);
    try std.testing.expectEqualStrings("shell.run touch background-marker.txt", action.get("summary").?.string);
    try std.testing.expectEqualStrings("touch background-marker.txt", action.get("detail").?.string);
    const presentation = object.get("presentation").?.object;
    try std.testing.expectEqual(@as(i64, 1), presentation.get("version").?.integer);
    try std.testing.expectEqual(@as(i64, 73), presentation.get("request_id").?.integer);
    try std.testing.expectEqualStrings(action.get("summary").?.string, presentation.get("label").?.string);
    try std.testing.expectEqualStrings("Create the background marker", presentation.get("root_request").?.string);
    try std.testing.expectEqualStrings("The exact command needs your approval", presentation.get("explanation").?.string);
    try std.testing.expectEqualStrings("{\"command\":\"touch background-marker.txt\"}", presentation.get("tool_arguments_preview").?.string);
    try std.testing.expectEqualStrings("touch background-marker.txt", presentation.get("command").?.string);
    try std.testing.expect(presentation.get("amendment_allowed").?.bool);
    try std.testing.expect(!presentation.get("confirmation_only").?.bool);
    try std.testing.expectEqual(@as(usize, 3), object.get("choices").?.array.items.len);
}

test "permission interaction preserves file preview scopes intents and child route" {
    const diff = @import("../output/diff.zig");
    const lines = [_]diff.PreviewLine{
        .{ .op = .context, .old_line = 1, .new_line = 1, .text = "unchanged" },
        .{ .op = .deletion, .old_line = 2, .text = "before" },
        .{ .op = .addition, .new_line = 2, .text = "after" },
        .{ .op = .elision, .text = "more lines" },
        .{ .op = .notice, .text = "trailing newline added" },
    };
    const cases = [_]struct {
        kind: @import("../tooling/file_mutation_contract.zig").Kind,
        intent: permission_request.FileApprovalIntent,
        scope: permission_request.FileApprovalScope,
        scope_kind: []const u8,
    }{
        .{ .kind = .write, .intent = .mutation, .scope = .workspace_files, .scope_kind = "workspace_files" },
        .{ .kind = .edit, .intent = .equality_disclosure, .scope = .{ .external_tree = "/shared/tree" }, .scope_kind = "external_tree" },
    };
    for (cases) |case| {
        var interaction = try permissionInteractionForTest(.{
            .label = "file mutation marker.txt",
            .root_turn_id = 8,
            .root_request = "Update the child marker",
            .origin = .{ .subagent = "reviewer" },
            .child_work = .{ .request_id = "approval-9", .child_id = "child-2", .work_id = "work-3" },
            .file = .{
                .kind = case.kind,
                .intent = case.intent,
                .preview = .{ .path = "dir/marker.txt", .path_basename_start = 4, .path_source_truncated = true, .lines = &lines, .additions = 7, .deletions = 5, .truncated = true },
                .scope = case.scope,
            },
        }, .{});
        defer interaction.deinit();
        const object = interaction.value.object;
        try std.testing.expectEqualStrings("t8", object.get("turn_id").?.string);
        try std.testing.expectEqualStrings("child", object.get("origin").?.object.get("kind").?.string);
        try std.testing.expectEqualStrings("reviewer", object.get("origin").?.object.get("label").?.string);
        const presentation = object.get("presentation").?.object;
        const child = presentation.get("child_work").?.object;
        try std.testing.expectEqualStrings("approval-9", child.get("request_id").?.string);
        try std.testing.expectEqualStrings("child-2", child.get("child_id").?.string);
        try std.testing.expectEqualStrings("work-3", child.get("work_id").?.string);
        const file = presentation.get("file").?.object;
        try std.testing.expectEqualStrings(@tagName(case.kind), file.get("kind").?.string);
        try std.testing.expectEqualStrings(@tagName(case.intent), file.get("intent").?.string);
        const preview = file.get("preview").?.object;
        try std.testing.expectEqualStrings("dir/marker.txt", preview.get("path").?.string);
        try std.testing.expectEqual(@as(i64, 4), preview.get("path_basename_start").?.integer);
        try std.testing.expect(preview.get("path_source_truncated").?.bool);
        try std.testing.expectEqual(@as(i64, 7), preview.get("additions").?.integer);
        try std.testing.expectEqual(@as(i64, 5), preview.get("deletions").?.integer);
        try std.testing.expect(preview.get("truncated").?.bool);
        const projected_lines = preview.get("lines").?.array.items;
        try std.testing.expectEqual(lines.len, projected_lines.len);
        for (lines, projected_lines) |line, projected| {
            try std.testing.expectEqualStrings(@tagName(line.op), projected.object.get("op").?.string);
            try std.testing.expectEqualStrings(line.text, projected.object.get("text").?.string);
            if (line.old_line) |number| try std.testing.expectEqual(@as(i64, number), projected.object.get("old_line").?.integer) else try std.testing.expect(projected.object.get("old_line").? == .null);
            if (line.new_line) |number| try std.testing.expectEqual(@as(i64, number), projected.object.get("new_line").?.integer) else try std.testing.expect(projected.object.get("new_line").? == .null);
        }
        const scope = file.get("scope").?.object;
        try std.testing.expectEqualStrings(case.scope_kind, scope.get("kind").?.string);
        if (case.scope == .external_tree) try std.testing.expectEqualStrings(case.scope.external_tree, scope.get("tail").?.string) else try std.testing.expect(scope.get("tail").? == .null);
        try std.testing.expectEqualStrings("dir/marker.txt", object.get("action").?.object.get("targets").?.array.items[0].string);
    }
}

test "permission interaction preserves desktop access confirmation and amendment constraints" {
    for ([_]permission_request.DesktopApprovalAccess{ .observe, .input }) |access| {
        var interaction = try permissionInteractionForTest(.{
            .label = "desktop machine/app",
            .desktop = .{ .access = access, .grant_target = "machine/app" },
            .confirmation_only = true,
            .amendment_allowed = false,
        }, .{});
        defer interaction.deinit();
        const object = interaction.value.object;
        try std.testing.expect(object.get("turn_id") == null);
        try std.testing.expectEqualStrings("root", object.get("origin").?.object.get("kind").?.string);
        const presentation = object.get("presentation").?.object;
        try std.testing.expect(presentation.get("confirmation_only").?.bool);
        try std.testing.expect(!presentation.get("amendment_allowed").?.bool);
        try std.testing.expect(presentation.get("root_request").? == .null);
        try std.testing.expect(presentation.get("file").? == .null);
        try std.testing.expect(presentation.get("command").? == .null);
        const desktop = presentation.get("desktop").?.object;
        try std.testing.expectEqualStrings(@tagName(access), desktop.get("access").?.string);
        try std.testing.expectEqualStrings("machine/app", desktop.get("grant_target").?.string);
        const choices = object.get("choices").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), choices.len);
        try std.testing.expectEqualStrings("once", choices[0].object.get("id").?.string);
        try std.testing.expectEqualStrings("deny", choices[1].object.get("id").?.string);
    }
}

test "interaction broker admits exactly one concurrent connection response" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "session");
    defer broker.deinit();
    var request = try std.json.parseFromSlice(Value, alloc, "{\"prompt\":\"Continue?\",\"confirm_label\":\"Continue\",\"danger\":false}", .{});
    defer request.deinit();
    const id = try broker.open(.{ .kind = .confirm, .title = .{ .literal = "Continue" }, .payload = request.value });
    var response = try std.json.parseFromSlice(Value, alloc, "{\"confirmed\":true}", .{});
    defer response.deinit();
    const Fixture = struct {
        broker: *Broker,
        id: []const u8,
        value: Value,
        connection_id: u64,
        start: *std.Io.Event,
        accepted: bool = false,
        failure: ?anyerror = null,
        fn run(self: *@This()) void {
            self.start.waitUncancelable(io_mod.getIo());
            self.broker.respond(self.connection_id, self.id, self.value) catch |err| {
                self.failure = err;
                return;
            };
            self.accepted = true;
        }
    };
    var start: std.Io.Event = .unset;
    var first: Fixture = .{ .broker = &broker, .id = id, .value = response.value, .connection_id = 1, .start = &start };
    var second: Fixture = .{ .broker = &broker, .id = id, .value = response.value, .connection_id = 2, .start = &start };
    const thread_one = try std.Thread.spawn(.{}, Fixture.run, .{&first});
    const thread_two = std.Thread.spawn(.{}, Fixture.run, .{&second}) catch |err| {
        start.set(io_mod.getIo());
        thread_one.join();
        return err;
    };
    start.set(io_mod.getIo());
    thread_one.join();
    thread_two.join();
    try std.testing.expect(first.accepted != second.accepted);
    const loser = if (first.accepted) second else first;
    try std.testing.expect(loser.failure != null);
    try std.testing.expect(loser.failure.? == error.InteractionClosed);
    var answer = try broker.wait(alloc, id, null);
    defer answer.deinit();
    try std.testing.expect(answer.value.value.object.get("confirmed").?.bool);
}

test "interaction broker discards secret answers racing wizard cancellation" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "session");
    defer broker.deinit();
    var request = try std.json.parseFromSlice(Value, alloc, "{\"prompt\":\"Password\",\"field_label\":\"Password\"}", .{});
    defer request.deinit();
    var pending: PendingInteraction = .{};
    try pending.open(&broker, .{ .kind = .secret, .title = .{ .literal = "Sign in" }, .payload = request.value });
    const id = pending.id.?;
    var response = try std.json.parseFromSlice(Value, alloc, "{\"secret\":\"private\"}", .{});
    defer response.deinit();
    try broker.respond(1, id, response.value);
    pending.cancel();
    try std.testing.expect(pending.id == null);
    // The wiped answer is released with its retired entry.
    try std.testing.expect(broker.entries.get(id) == null);
    try std.testing.expectError(error.InteractionClosed, broker.take(alloc, id));
}

test "interaction broker retires completed entries once their owner consumes the outcome" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "session");
    defer broker.deinit();
    var request = try std.json.parseFromSlice(Value, alloc, "{\"prompt\":\"Continue?\",\"options\":[{\"id\":\"yes\",\"label\":\"Yes\"}],\"multi\":false}", .{});
    defer request.deinit();
    var answer = try std.json.parseFromSlice(Value, alloc, "{\"selected\":[\"yes\"]}", .{});
    defer answer.deinit();
    for (0..3) |_| {
        var answered: PendingInteraction = .{};
        try answered.open(&broker, .{ .kind = .choice, .title = .{ .literal = "Continue?" }, .payload = request.value });
        const answered_id = answered.id.?;
        try broker.respond(1, answered_id, answer.value);
        // Resolution alone keeps the outcome for the owner's next poll.
        try std.testing.expectEqual(@as(u32, 1), broker.entries.count());
        var response = (try answered.take(alloc)).?;
        response.deinit();
        // The owner still holds the borrowed id; a stale lookup is closed.
        try std.testing.expectError(error.InteractionClosed, broker.take(alloc, answered_id));

        var cancelled: PendingInteraction = .{};
        try cancelled.open(&broker, .{ .kind = .choice, .title = .{ .literal = "Continue?" }, .payload = request.value });
        try broker.cancel(1, cancelled.id.?);
        try std.testing.expectError(error.Canceled, cancelled.take(alloc));

        var abandoned: PendingInteraction = .{};
        try abandoned.open(&broker, .{ .kind = .choice, .title = .{ .literal = "Continue?" }, .payload = request.value });
        abandoned.cancel();
        try std.testing.expectEqual(@as(u32, 0), broker.entries.count());
        try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
    }
}

test "cooperative broker wait accepts a pulse response without a worker" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "cooperative-session");
    defer broker.deinit();
    var payload = try std.json.parseFromSlice(Value, alloc, "{}", .{});
    defer payload.deinit();
    const id = try broker.open(.{ .kind = .confirm, .title = .{ .literal = "Continue" }, .payload = payload.value });
    var answer = try std.json.parseFromSlice(Value, alloc, "{\"confirmed\":true}", .{});
    defer answer.deinit();
    const Pulse = struct {
        broker: *Broker,
        id: []const u8,
        answer: Value,
        calls: usize = 0,
        fn run(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            try self.broker.respond(7, self.id, self.answer);
        }
    };
    var pulse = Pulse{ .broker = &broker, .id = id, .answer = answer.value };
    broker.cooperative_pulse = .{ .ctx = &pulse, .run = Pulse.run };
    var response = try broker.wait(alloc, id, null);
    defer response.deinit();
    try std.testing.expectEqual(@as(usize, 1), pulse.calls);
    try std.testing.expect(response.value.value.object.get("confirmed").?.bool);
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
}

test "cooperative broker cancellation wins before invoking its pulse" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "cooperative-session");
    defer broker.deinit();
    var payload = try std.json.parseFromSlice(Value, alloc, "{}", .{});
    defer payload.deinit();
    const id = try broker.open(.{ .kind = .confirm, .title = .{ .literal = "Continue" }, .payload = payload.value });
    const Pulse = struct {
        calls: usize = 0,
        fn run(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
        }
    };
    var pulse: Pulse = .{};
    broker.cooperative_pulse = .{ .ctx = &pulse, .run = Pulse.run };
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Canceled, broker.wait(alloc, id, &cancel));
    try std.testing.expectEqual(@as(usize, 0), pulse.calls);
}

test "interaction broker pending count remains readable while resolution waits for the host lock" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "lock-order-session");
    defer broker.deinit();
    var payload = try std.json.parseFromSlice(Value, alloc, "{}", .{});
    defer payload.deinit();
    const id = try broker.open(.{ .kind = .confirm, .title = .{ .literal = "Continue" }, .payload = payload.value });
    const Resolve = struct {
        broker: *Broker,
        id: []const u8,
        host_mutex: std.Io.Mutex = .init,
        entered: std.Io.Event = .unset,
        observed: ?usize = null,
        failure: ?anyerror = null,

        fn event(raw: *anyopaque, value: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (value != .resolved) return;
            self.entered.set(io_mod.getIo());
            self.host_mutex.lockUncancelable(io_mod.getIo());
            defer self.host_mutex.unlock(io_mod.getIo());
            self.observed = self.broker.pendingCount();
        }

        fn run(self: *@This()) void {
            self.broker.cancel(7, self.id) catch |err| {
                self.failure = err;
            };
        }
    };
    var resolve: Resolve = .{ .broker = &broker, .id = id };
    broker.setSink(.{ .ctx = &resolve, .event_fn = Resolve.event });
    resolve.host_mutex.lockUncancelable(io_mod.getIo());
    var held = true;
    const thread = try std.Thread.spawn(.{}, Resolve.run, .{&resolve});
    var joined = false;
    defer if (!joined) thread.join();
    defer if (held) resolve.host_mutex.unlock(io_mod.getIo());
    try resolve.entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } });
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
    resolve.host_mutex.unlock(io_mod.getIo());
    held = false;
    thread.join();
    joined = true;
    try std.testing.expect(resolve.failure == null);
    try std.testing.expectEqual(@as(?usize, 0), resolve.observed);
}

test "interaction broker session decisions exclude root background and child waits" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "admission-session");
    defer broker.deinit();
    var payload = try std.json.parseFromSlice(Value, alloc, "{\"prompt\":\"Continue?\",\"confirm_label\":\"Continue\",\"danger\":false}", .{});
    defer payload.deinit();
    for ([_]Origin{ .{}, .{ .kind = .background }, .{ .kind = .child } }) |origin| {
        _ = try broker.open(.{ .kind = .confirm, .title = .{ .literal = "Root decision" }, .turn_id = "t7", .origin = origin, .payload = payload.value });
    }
    try std.testing.expectEqual(@as(usize, 3), broker.pendingCount());
    try std.testing.expect(!broker.hasSessionDecision());
    const session_decision = try broker.open(.{ .kind = .confirm, .title = .{ .literal = "Session decision" }, .payload = payload.value });
    try std.testing.expect(broker.hasSessionDecision());
    try broker.cancel(1, session_decision);
    try std.testing.expect(!broker.hasSessionDecision());
    try std.testing.expectEqual(@as(usize, 3), broker.pendingCount());
}

test "interaction broker typed adapters preserve canonical root identity through cancellation" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        opened: usize = 0,
        resolved: usize = 0,
        question_resolutions: usize = 0,
        wrong_identity: bool = false,

        fn check(self: *@This(), turn_id: ?[]const u8) void {
            if (turn_id) |id| {
                if (!std.mem.eql(u8, "t42", id)) self.wrong_identity = true;
            } else self.wrong_identity = true;
        }

        fn event(raw: *anyopaque, value: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (value) {
                .opened => |opened| {
                    self.check(opened.turn_id);
                    self.opened += 1;
                },
                .resolved => |resolved| {
                    self.check(resolved.turn_id);
                    self.resolved += 1;
                },
                .question_resolution => |resolution| {
                    self.check(resolution.turn_id);
                    self.question_resolutions += 1;
                },
                else => {},
            }
        }
    };
    for ([_]Origin{ .{}, .{ .kind = .background }, .{ .kind = .child } }) |origin| {
        var broker = Broker.init(alloc, "root-identity");
        defer broker.deinit();
        var capture: Capture = .{};
        broker.setSink(.{ .ctx = &capture, .event_fn = Capture.event });
        var cancelled = std.atomic.Value(bool).init(true);
        var permission = try broker.requestPermission(alloc, .{ .label = "Run exact action", .root_turn_id = 42 }, .{ .id = "root-action", .name = "shell", .arguments_json = "{}" }, null, origin, &cancelled);
        defer permission.deinit();
        try std.testing.expectEqual(types.ToolPermissionDecision.deny, permission.decision);
        const answers = try broker.requestQuestions(alloc, &.{.{ .question = "Continue?", .options = &.{.{ .label = "Yes" }} }}, .{ .root_turn_id = 42, .origin = origin }, &cancelled);
        try std.testing.expect(answers == null);
        try std.testing.expectEqual(@as(usize, 2), capture.opened);
        try std.testing.expectEqual(@as(usize, 2), capture.resolved);
        try std.testing.expectEqual(@as(usize, 1), capture.question_resolutions);
        try std.testing.expect(!capture.wrong_identity);
        try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
    }
}

test "advisory interactions stay answerable without pending work or attention" {
    const alloc = std.testing.allocator;
    var broker = Broker.init(alloc, "advisory-session");
    defer broker.deinit();
    const Recorder = struct {
        opened: usize = 0,
        resolved: usize = 0,
        attention: usize = 0,
        fn emit(ctx: *anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .opened => self.opened += 1,
                .resolved => self.resolved += 1,
                .attention, .attention_cleared => self.attention += 1,
                else => {},
            }
        }
    };
    var recorder: Recorder = .{};
    broker.setSink(.{ .ctx = &recorder, .event_fn = Recorder.emit });
    var payload = try std.json.parseFromSlice(Value, alloc, "{\"prompt\":\"Update?\",\"options\":[{\"id\":\"later\",\"label\":\"Later\"}],\"multi\":false}", .{});
    defer payload.deinit();
    const id = try broker.open(.{ .kind = .choice, .title = .{ .literal = "Update?" }, .payload = payload.value, .advisory = true });
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
    try std.testing.expect(!broker.hasSessionDecision());
    const pending = try broker.pendingJson(alloc);
    defer alloc.free(pending);
    try std.testing.expect(std.mem.indexOf(u8, pending, id) != null);
    var answer = try std.json.parseFromSlice(Value, alloc, "{\"selected\":[\"later\"]}", .{});
    defer answer.deinit();
    try broker.respond(3, id, answer.value);
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
    var response = (try broker.take(alloc, id)).?;
    response.deinit();
    try std.testing.expectEqual(@as(usize, 1), recorder.opened);
    try std.testing.expectEqual(@as(usize, 1), recorder.resolved);
    try std.testing.expectEqual(@as(usize, 0), recorder.attention);
}
