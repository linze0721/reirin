//! Shared contract for the full-transcript subagent detail: the parent call's
//! child identity, its state and answer, and the child's tool calls. Pure
//! parsing and formatting only; the app resolves child activity and the UI
//! renders the parts.
const std = @import("std");
const i18n = @import("../i18n/i18n.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_args = @import("../tooling/tool_args.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");
const child_state = @import("child_state.zig");

const Allocator = std.mem.Allocator;
const State = tool_presentation.SubagentRowState;
const Outcome = tool_presentation.SubagentOutcome;

/// State of one child work item from the registry: running, or its recorded
/// outcome once settled (done when the outcome was replaced).
pub fn childState(running: bool, outcome: ?child_state.Outcome) State {
    if (running) return .running;
    return switch (outcome orelse return .done) {
        .completed => .done,
        .failed => .failed,
        .cancelled, .interrupted => .cancelled,
    };
}

pub const CallState = enum { running, completed, failed };

/// One child tool call as a compact row label, e.g. `Read auth.txt`.
pub const CallRow = struct {
    label: []u8,
    state: CallState,
    locale: i18n.Locale = .en,
};

/// What the host knows about the child admitted by one parent call.
pub const ChildActivity = struct {
    running: bool,
    calls: []CallRow = &.{},
    /// Earlier calls no longer retained by the live record.
    omitted_calls: usize = 0,
    /// How the child's work for this call ended, known before the parent
    /// call's result arrives (parallel calls settle as one batch).
    settled: ?State = null,
    user_cancelled: bool = false,
    /// The child's final answer for this call once it settled.
    answer: ?[]u8 = null,

    pub fn deinit(self: *ChildActivity, alloc: Allocator) void {
        for (self.calls) |row| mem_utils.free(alloc, row.label);
        if (self.calls.len > 0) alloc.free(self.calls);
        if (self.answer) |text| mem_utils.free(alloc, text);
        self.* = undefined;
    }
};

/// Per-call state captured with a full-transcript page: the anonymous run
/// ordinal used for `agent N` and the child's activity when the host knows it.
pub const Snapshot = struct {
    anonymous_ordinal: u32 = 0,
    /// The entry the full-transcript selection points at.
    selected: bool = false,
    /// True only where Enter/x act on this call: the main full-transcript
    /// page. Detail views render the same block without key hints.
    actionable: bool = false,
    activity: ?ChildActivity = null,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        if (self.activity) |*activity| activity.deinit(alloc);
        self.* = undefined;
    }
};

/// Resolves child activity for parent subagent call `call_id`. `agent` names a
/// persistent child. Returns null when the child is unknown. Caller owns the result.
pub const ActivityResolver = struct {
    context: *anyopaque,
    resolve_fn: *const fn (context: *anyopaque, alloc: Allocator, root_turn_id: u64, call_id: []const u8, agent: ?[]const u8, receipt: ?[]const u8) anyerror!?ChildActivity,

    pub fn resolve(self: ActivityResolver, alloc: Allocator, root_turn_id: u64, call_id: []const u8, agent: ?[]const u8, receipt: ?[]const u8) anyerror!?ChildActivity {
        return self.resolve_fn(self.context, alloc, root_turn_id, call_id, agent, receipt);
    }
};

/// Child identity from the parent call arguments. Slices borrow `arena`.
pub const Request = struct {
    /// Persistent child name; null for an anonymous `run`.
    agent: ?[]const u8,
    /// One-line terminal-safe task or message preview.
    preview: []const u8,
};

pub fn parseRequest(arena: Allocator, arguments_json: []const u8) Allocator.Error!?Request {
    const outer = tool_args.parseToolArgsObject(arena, arguments_json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    const args = if (outer.get("request")) |request| switch (request) {
        .object => |object| object,
        else => return null,
    } else outer;
    const action = tool_args.optionalStringArg(args, "action") orelse return null;
    const named = std.mem.eql(u8, action, "message");
    if (!named and !std.mem.eql(u8, action, "run")) return null;
    const agent = if (named) tool_args.optionalStringArg(args, "agent") orelse return null else null;
    const raw = tool_args.optionalStringArg(args, if (named) "message" else "task") orelse "";
    return .{
        .agent = if (agent) |name| (try text_utils.encodeTerminalSafe(arena, name, 64)).bytes else null,
        .preview = try oneLine(arena, raw, 160),
    };
}

/// Final state of the parent call from its tool result; running while it has
/// none. `success` is the call's recorded status. Slices borrow `arena`.
pub fn parseOutcome(arena: Allocator, locale: i18n.Locale, result: ?[]const u8, success: bool) Allocator.Error!Outcome {
    return tool_presentation.subagentOutcome(arena, locale, result orelse return .{ .state = .running }, success);
}

/// `<glyph> <name>  <task>`
pub fn writeHeader(writer: *std.Io.Writer, state: State, name: []const u8, task: []const u8) std.Io.Writer.Error!void {
    try writer.print("{s} {s}", .{ state.glyph(), name });
    if (task.len > 0) try writer.print("  {s}", .{task});
}

/// `▸ <label>` with a trailing outcome word unless the call completed.
pub fn writeCallRow(writer: *std.Io.Writer, row: CallRow) std.Io.Writer.Error!void {
    try writer.print("▸ {s}", .{row.label});
    switch (row.state) {
        .completed => {},
        .running => try writer.writeAll(i18n.subagent.text(row.locale, .call_running)),
        .failed => try writer.writeAll(i18n.subagent.text(row.locale, .call_failed)),
    }
}

/// `<reason> (<error_code>)`, or the reason alone without a code.
pub fn writeReason(writer: *std.Io.Writer, outcome: Outcome) std.Io.Writer.Error!void {
    try writer.writeAll(outcome.reason);
    if (outcome.error_code.len > 0) try writer.print(" ({s})", .{outcome.error_code});
}

/// Collapses whitespace, keeps terminal-safe text, and bounds the bytes.
fn oneLine(arena: Allocator, raw: []const u8, max_bytes: usize) Allocator.Error![]const u8 {
    var collapsed: std.ArrayList(u8) = .empty;
    const source = raw[0..text_utils.utf8BackwardBoundary(raw, @min(raw.len, 16 * 1024))];
    var pending_space = false;
    for (source) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            pending_space = collapsed.items.len > 0;
            continue;
        }
        if (pending_space) try collapsed.append(arena, ' ');
        pending_space = false;
        try collapsed.append(arena, byte);
        if (collapsed.items.len >= max_bytes * 2) break;
    }
    return (try text_utils.encodeTerminalSafe(arena, collapsed.items, max_bytes)).bytes;
}

test "subagent request identity covers runs, named messages, and wrapped requests" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const run = (try parseRequest(arena, "{\"request\":{\"action\":\"run\",\"task\":\"Survey  the\\nauth module\"}}")).?;
    try std.testing.expect(run.agent == null);
    try std.testing.expectEqualStrings("Survey the auth module", run.preview);
    const named = (try parseRequest(arena, "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check keys\"}")).?;
    try std.testing.expectEqualStrings("reviewer", named.agent.?);
    try std.testing.expectEqualStrings("Check keys", named.preview);
    try std.testing.expect(try parseRequest(arena, "{\"action\":\"message\",\"message\":\"x\"}") == null);
    try std.testing.expect(try parseRequest(arena, "not json") == null);
}

test "subagent resource controls do not select child conversation rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "snapshot", "snapshots", "fork", "publish", "assets", "use", "comment", "comments", "memorial", "asset_comment", "asset_comments" }) |action| {
        const request = try std.fmt.allocPrint(arena, "{{\"request\":{{\"action\":\"{s}\",\"agent\":\"reviewer\"}}}}", .{action});
        try std.testing.expect(try parseRequest(arena, request) == null);
    }
}
