//! Prompt completer: on demand (Ctrl+R), predicts the message the user is
//! typing and offers the rest of it as ghost text after the draft.
//!
//! One lazily started background thread runs one tool-free side call at a time.
//! A result carries the draft it answers, and the UI shows it only while the
//! composer still holds exactly that draft, so a late answer can never
//! complete different text. Completely decoupled from the async progress
//! tracker and the turn-continuation stop path.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const otel = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const side_agent = @import("../agent/side_agent.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

const request_timeout_ms: i64 = 20_000;
const max_prompt_bytes: usize = 16 * 1024;
const max_request_bytes: usize = 4 * 1024;
const max_prose_bytes: usize = 3 * 1024;
const max_response_bytes: usize = 8 * 1024;
const max_next_prompt_chars: usize = 200;

/// Longer drafts are not predicted; the request bounds its sections.
pub const max_draft_bytes: usize = 4 * 1024;

const next_prompt_rule = "a string with the request the user will most likely send next, written as the user would type it, in the language of the user request, at most 200 characters. Use an empty string only when the user has no plausible follow-up.";

pub const next_prompt_instructions = "You predict the next message the user sends to a coding agent. Reply with only one JSON object and no other text: {\"next_prompt\": ...}.";

/// Borrowed session facts for an on-demand next-prompt prediction.
pub const NextPromptContext = struct {
    /// The latest user request; empty before the first turn.
    request: []const u8 = "",
    checklist: ?types.TurnChecklist = null,
    /// The latest assistant reply; empty when none.
    notes: []const u8 = "",
    /// What the user has typed so far; the prediction must start with it.
    draft: []const u8 = "",
};

/// Builds the on-demand next-prompt request. Caller owns the bounded, masked result.
pub fn buildNextPromptRequest(alloc: Allocator, context: NextPromptContext) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;

    try w.writeAll("User request:\n");
    try writeBlock(arena, w, text_utils.utf8PrefixByBytes(context.request, max_request_bytes));
    if (context.checklist) |checklist| {
        try w.print("\nPrevious checklist (goal: {s}):\n", .{checklist.goal});
        for (checklist.steps) |step| {
            try w.print("- [{s}] {s}: {s}\n", .{ @tagName(step.state), step.key, step.label });
        }
    }
    const notes = try stripCodeActions(arena, context.notes);
    const tail = notes[text_utils.utf8ForwardBoundary(notes, notes.len -| max_prose_bytes)..];
    if (std.mem.trim(u8, tail, " \t\r\n").len > 0) {
        try w.writeAll("\nRecent agent notes:\n");
        try writeBlock(arena, w, tail);
    }
    try w.writeAll("\nThe field \"next_prompt\" is " ++ next_prompt_rule ++ "\n");
    if (context.draft.len > 0) {
        try w.writeAll("The user has already typed the start of it; next_prompt must begin with exactly this text and complete it:\n");
        try writeBlock(arena, w, context.draft);
    }

    const masked = try text_utils.maskSecrets(arena, out.written());
    return mem_utils.dupe(alloc, text_utils.utf8PrefixByBytes(masked, max_prompt_bytes));
}

/// Extracts `next_prompt` with bounded validation. Caller owns the result;
/// null when absent, malformed, or empty.
pub fn parseNextPrompt(alloc: Allocator, raw: []const u8) !?[]u8 {
    if (raw.len > max_response_bytes) return null;
    const start = std.mem.findScalar(u8, raw, '{') orelse return null;
    const end = std.mem.findScalarLast(u8, raw, '}') orelse return null;
    if (end < start) return null;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, raw[start .. end + 1], .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (root != .object) return null;
    const value = root.object.get("next_prompt") orelse return null;
    if (value != .string) return null;
    const text = try cleanText(arena, value.string, max_next_prompt_chars) orelse return null;
    return try mem_utils.dupe(alloc, text);
}

fn stripCodeActions(arena: Allocator, text: []const u8) ![]const u8 {
    const open = "<reirin_code>";
    const close = "</reirin_code>";
    if (std.mem.find(u8, text, open) == null and std.mem.find(u8, text, close) == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    if (std.mem.find(u8, rest, close)) |end| {
        if (std.mem.find(u8, rest[0..end], open) == null) rest = rest[end + close.len ..];
    }
    while (std.mem.find(u8, rest, open)) |start| {
        try out.appendSlice(arena, rest[0..start]);
        try out.appendSlice(arena, "[code action]");
        const end = std.mem.find(u8, rest[start..], close) orelse {
            rest = "";
            break;
        };
        rest = rest[start + end + close.len ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

fn writeBlock(arena: Allocator, w: *std.Io.Writer, text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const encoded = try text_utils.encodeTerminalSafe(arena, std.mem.trimEnd(u8, line, "\r"), std.math.maxInt(usize));
        try w.writeAll(encoded.bytes);
        try w.writeAll("\n");
    }
}

fn cleanText(arena: Allocator, raw: []const u8, max_chars: usize) error{OutOfMemory}!?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    const chars = std.unicode.utf8CountCodepoints(trimmed) catch return null;
    if (chars > max_chars) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, trimmed.len);
    var pending_space = false;
    for (trimmed) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            pending_space = true;
            continue;
        }
        if (byte < 0x20 or byte == 0x7f) return null;
        if (pending_space) out.appendAssumeCapacity(' ');
        pending_space = false;
        out.appendAssumeCapacity(byte);
    }
    return out.items;
}

/// UI-thread borrowed inputs for one request; `request` copies what it keeps.
const Request = struct {
    context: NextPromptContext,
    route: side_agent.RouteSpec,
};

/// `.{}` is a valid idle completer: nothing starts until the first request.
pub const Completer = struct {
    alloc: ?Allocator = null,
    /// Thread-safe UI wake called after a result is published.
    wake: ?*const fn () void = null,
    shared: ?*Shared = null,

    // UI thread only.
    requested_draft: std.ArrayList(u8) = .empty,
    in_flight: bool = false,
    display_draft: std.ArrayList(u8) = .empty,
    display_suffix: std.ArrayList(u8) = .empty,
    seen_seq: u64 = 0,

    pub fn init(alloc: Allocator, wake: ?*const fn () void) Completer {
        return .{ .alloc = alloc, .wake = wake };
    }

    pub fn deinit(self: *Completer) void {
        if (self.shared) |shared| {
            shared.mutex.lockUncancelable(io_mod.getIo());
            shared.stop = true;
            shared.mutex.unlock(io_mod.getIo());
            shared.cancel.store(true, .release);
            shared.signal();
            shared.thread.?.join();
            shared.deinit();
            shared.alloc.destroy(shared);
            self.shared = null;
        }
        if (self.alloc) |alloc| {
            self.requested_draft.deinit(alloc);
            self.display_draft.deinit(alloc);
            self.display_suffix.deinit(alloc);
        }
    }

    /// UI thread: asks for a prediction of `request.context.draft`, replacing
    /// any queued request and cancelling the one in flight. Failure to start
    /// leaves the composer unaffected.
    pub fn request(self: *Completer, req: Request) void {
        const alloc = self.alloc orelse return;
        self.requested_draft.clearRetainingCapacity();
        self.requested_draft.appendSlice(alloc, req.context.draft) catch |err| {
            otel.log(.err, "prompt_completion", .{}, "draft capture failed err={s}", .{@errorName(err)});
            return;
        };
        const shared = self.ensureShared() catch |err| {
            otel.event(.err, "prompt_completion", "start_failed", .{}, "err={s}", .{@errorName(err)});
            return;
        };
        const job = Job.init(shared.alloc, req) catch |err| {
            otel.log(.err, "prompt_completion", .{}, "job preparation failed err={s}", .{@errorName(err)});
            return;
        };
        shared.mutex.lockUncancelable(io_mod.getIo());
        if (shared.pending) |*old| old.deinit(shared.alloc);
        shared.pending = job;
        shared.cancel.store(true, .release);
        shared.mutex.unlock(io_mod.getIo());
        shared.signal();
        self.in_flight = true;
    }

    /// UI thread: an edit after the request makes its answer useless, so the
    /// call in flight is cancelled instead of spending the full deadline.
    pub fn noteDraft(self: *Completer, draft: []const u8) void {
        if (!self.in_flight or std.mem.eql(u8, draft, self.requested_draft.items)) return;
        self.in_flight = false;
        if (self.shared) |shared| shared.cancel.store(true, .release);
    }

    /// UI thread: identical draft bytes cannot reuse another root's context.
    pub fn foregroundChanged(self: *Completer) void {
        self.in_flight = false;
        self.requested_draft.clearRetainingCapacity();
        self.display_draft.clearRetainingCapacity();
        self.display_suffix.clearRetainingCapacity();
        if (self.shared) |shared| {
            shared.mutex.lockUncancelable(io_mod.getIo());
            defer shared.mutex.unlock(io_mod.getIo());
            shared.cancel.store(true, .release);
            if (shared.pending) |*job| job.deinit(shared.alloc);
            shared.pending = null;
            shared.result_draft.clearRetainingCapacity();
            shared.result_suffix.clearRetainingCapacity();
            shared.result_seq += 1;
            self.seen_seq = shared.result_seq;
        }
    }

    /// UI thread: adopts a newly published result; true when the visible
    /// completion may have changed.
    pub fn sync(self: *Completer) !bool {
        const shared = self.shared orelse return false;
        const alloc = self.alloc.?;
        shared.mutex.lockUncancelable(io_mod.getIo());
        defer shared.mutex.unlock(io_mod.getIo());
        if (shared.result_seq == self.seen_seq) return false;
        self.seen_seq = shared.result_seq;
        if (std.mem.eql(u8, shared.result_draft.items, self.requested_draft.items)) self.in_flight = false;
        self.display_draft.clearRetainingCapacity();
        self.display_suffix.clearRetainingCapacity();
        try self.display_draft.appendSlice(alloc, shared.result_draft.items);
        try self.display_suffix.appendSlice(alloc, shared.result_suffix.items);
        return true;
    }

    /// The predicted rest of `draft`, only while it is exactly the draft the
    /// prediction was made for.
    pub fn visibleSuffix(self: *const Completer, draft: []const u8) ?[]const u8 {
        if (self.display_suffix.items.len == 0) return null;
        if (!std.mem.eql(u8, draft, self.display_draft.items)) return null;
        return self.display_suffix.items;
    }

    fn ensureShared(self: *Completer) !*Shared {
        if (self.shared) |shared| return shared;
        const alloc = self.alloc.?;
        const shared = try alloc.create(Shared);
        errdefer alloc.destroy(shared);
        shared.* = .{ .alloc = alloc, .wake = self.wake };
        shared.thread = try io_mod.spawnThread(.{}, Shared.run, .{shared});
        self.shared = shared;
        return shared;
    }
};

fn suffixAfterDraft(prediction: []const u8, draft: []const u8) []const u8 {
    if (prediction.len <= draft.len or !std.mem.startsWith(u8, prediction, draft)) return "";
    return prediction[draft.len..];
}

const Job = struct {
    route: side_agent.Route,
    draft: []u8,
    prompt: []u8,

    fn init(alloc: Allocator, req: Request) !Job {
        var route = try side_agent.Route.init(alloc, req.route);
        errdefer route.deinit(alloc);
        const draft = try mem_utils.dupe(alloc, req.context.draft);
        errdefer mem_utils.free(alloc, draft);
        const prompt = try buildNextPromptRequest(alloc, req.context);
        return .{ .route = route, .draft = draft, .prompt = prompt };
    }

    fn deinit(self: *Job, alloc: Allocator) void {
        self.route.deinit(alloc);
        mem_utils.free(alloc, self.draft);
        mem_utils.free(alloc, self.prompt);
    }
};

const Shared = struct {
    alloc: Allocator,
    wake: ?*const fn () void,
    thread: ?std.Thread = null,
    mutex: std.Io.Mutex = .init,
    epoch: std.atomic.Value(u32) = .init(0),
    stop: bool = false,
    cancel: std.atomic.Value(bool) = .init(false),
    pending: ?Job = null,
    result_draft: std.ArrayList(u8) = .empty,
    result_suffix: std.ArrayList(u8) = .empty,
    result_seq: u64 = 0,

    fn deinit(self: *Shared) void {
        if (self.pending) |*job| job.deinit(self.alloc);
        self.result_draft.deinit(self.alloc);
        self.result_suffix.deinit(self.alloc);
    }

    fn signal(self: *Shared) void {
        _ = self.epoch.fetchAdd(1, .release);
        io_mod.getIo().futexWake(u32, &self.epoch.raw, 1);
    }

    fn run(self: *Shared) void {
        const io = io_mod.getIo();
        while (true) {
            const seen = self.epoch.load(.acquire);
            self.mutex.lockUncancelable(io);
            if (self.stop) {
                self.mutex.unlock(io);
                return;
            }
            var job = self.pending orelse {
                self.mutex.unlock(io);
                io.futexWaitUncancelable(u32, &self.epoch.raw, seen);
                continue;
            };
            self.pending = null;
            self.cancel.store(false, .release);
            self.mutex.unlock(io);
            defer job.deinit(self.alloc);

            const messages = [_]types.ChatMessage{.{ .role = .user, .content = job.prompt }};
            const content = side_agent.complete(self.alloc, &job.route, &messages, .{
                .instructions = next_prompt_instructions,
                .cancel_flag = &self.cancel,
                .timeout_ms = request_timeout_ms,
                .ledger = null,
                .origin = .general,
            }) catch |err| blk: {
                otel.log(.err, "prompt_completion", .{}, "prediction request failed err={s}", .{@errorName(err)});
                break :blk null;
            };
            defer if (content) |text| mem_utils.free(self.alloc, text);
            if (self.cancel.load(.acquire)) continue;
            const prediction = if (content) |text| parseNextPrompt(self.alloc, text) catch |err| blk: {
                otel.log(.err, "prompt_completion", .{}, "prediction decode failed err={s}", .{@errorName(err)});
                break :blk null;
            } else null;
            defer if (prediction) |text| mem_utils.free(self.alloc, text);
            const suffix = if (prediction) |text| suffixAfterDraft(text, job.draft) else "";
            otel.event(.debug, "prompt_completion", "completed", .{}, "draft_bytes={d} suffix_bytes={d} answered={}", .{ job.draft.len, suffix.len, prediction != null });

            self.mutex.lockUncancelable(io);
            const publish = self.pending == null and !self.cancel.load(.acquire);
            if (publish) {
                self.result_draft.clearRetainingCapacity();
                self.result_suffix.clearRetainingCapacity();
                self.result_draft.appendSlice(self.alloc, job.draft) catch |err| {
                    otel.log(.err, "prompt_completion", .{}, "result draft publication failed err={s}", .{@errorName(err)});
                };
                self.result_suffix.appendSlice(self.alloc, suffix) catch |err| {
                    otel.log(.err, "prompt_completion", .{}, "result suffix publication failed err={s}", .{@errorName(err)});
                };
                self.result_seq += 1;
            }
            self.mutex.unlock(io);
            if (publish) if (self.wake) |wake| wake();
        }
    }
};

const testing = std.testing;

test "prompt completer foreground handoff discards a result even for the same draft" {
    const stream_provider = @import("../agent/stream_provider.zig");
    const Fake = struct {
        calls: std.atomic.Value(u32) = .init(0),
        entered: std.Io.Event = .unset,
        release_old: std.Io.Event = .unset,
        old_cancelled: std.atomic.Value(bool) = .init(false),
        var published: std.Io.Event = .unset;
        var publications: std.atomic.Value(u32) = .init(0);

        fn stream(raw: ?*anyopaque, _: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            if (self.calls.fetchAdd(1, .acq_rel) != 0) return .{ .completed = .{ .completion = .{ .content = "{\"next_prompt\":\"fix the new task\"}", .finish_reason = .stop }, .ownership = .borrowed } };
            self.entered.set(testing.io);
            self.release_old.waitUncancelable(testing.io);
            self.old_cancelled.store(request.cancel_flag.load(.acquire), .release);
            return .{ .completed = .{ .completion = .{ .content = "{\"next_prompt\":\"fix the old task\"}", .finish_reason = .stop }, .ownership = .borrowed } };
        }

        fn wake() void {
            _ = publications.fetchAdd(1, .acq_rel);
            published.set(testing.io);
        }
    };
    var fake: Fake = .{};
    Fake.published = .unset;
    Fake.publications.store(0, .release);
    var completer = Completer.init(testing.allocator, Fake.wake);
    defer {
        fake.release_old.set(testing.io);
        completer.deinit();
    }
    completer.request(.{
        .context = .{ .request = "Old task", .notes = "", .draft = "fix" },
        .route = .{ .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream }, .model = "side/model" },
    });
    try fake.entered.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try completer.display_draft.appendSlice(testing.allocator, "fix");
    try completer.display_suffix.appendSlice(testing.allocator, " the old task");
    completer.foregroundChanged();
    try testing.expect(!try completer.sync());
    try testing.expect(completer.visibleSuffix("fix") == null);
    try testing.expect(!completer.in_flight);
    completer.request(.{
        .context = .{ .request = "New task", .notes = "", .draft = "fix" },
        .route = .{ .stream_provider = .{ .context = &fake, .stream_fn = Fake.stream }, .model = "side/model" },
    });
    fake.release_old.set(testing.io);
    try Fake.published.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try testing.expect(try completer.sync());
    try testing.expect(fake.old_cancelled.load(.acquire));
    try testing.expectEqual(@as(u32, 2), fake.calls.load(.acquire));
    try testing.expectEqual(@as(u32, 1), Fake.publications.load(.acquire));
    try testing.expectEqualStrings(" the new task", completer.visibleSuffix("fix").?);
}
