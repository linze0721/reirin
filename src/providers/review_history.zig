//! Protocol-neutral history checks shared by configured adapters' permission
//! reviewers: validate tool-call/result pairing and close a pending assistant
//! tool step with synthetic "pending review" results.
const std = @import("std");
const mem_utils = @import("../core/shared/mem_utils.zig");
const io_mod = @import("../core/shared/io.zig");
const types = @import("../core/shared/types.zig");

const ChatMessage = types.ChatMessage;
const ToolCall = types.ToolCall;

pub const pending_tool_review_result_text = "Tool call has not executed; it is pending permission review.";

pub const BuildBudget = struct {
    deadline: ?std.Io.Clock.Timestamp = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    now: *const fn () std.Io.Clock.Timestamp = currentTimestamp,

    pub fn check(self: BuildBudget) error{ Cancelled, TimedOut }!void {
        if (self.cancel_flag) |flag| {
            if (flag.load(.seq_cst)) return error.Cancelled;
        }
        if (self.deadline) |deadline| {
            const now = self.now();
            if (now.raw.nanoseconds >= deadline.raw.nanoseconds) return error.TimedOut;
        }
    }
};

fn currentTimestamp() std.Io.Clock.Timestamp {
    return std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
}

/// Returns an owned message slice that closes the pending tool call. Message
/// contents remain borrowed from `messages`.
pub fn expandPendingToolReviewMessages(
    alloc: std.mem.Allocator,
    messages: []const ChatMessage,
    target_call_id: []const u8,
    budget: BuildBudget,
) ![]ChatMessage {
    try budget.check();
    try validatePendingToolReviewMessages(alloc, messages, target_call_id, budget);
    try budget.check();

    const pending = messages[messages.len - 1];
    const expanded_len = try std.math.add(usize, messages.len, pending.tool_calls.len);
    const expanded = try alloc.alloc(ChatMessage, expanded_len);
    errdefer mem_utils.free(alloc, expanded);

    @memcpy(expanded[0..messages.len], messages);
    for (pending.tool_calls, 0..) |call, i| {
        try budget.check();
        expanded[messages.len + i] = .{
            .role = .tool,
            .content = pending_tool_review_result_text,
            .tool_call_id = call.id,
            .tool_name = call.name,
        };
    }
    try budget.check();
    return expanded;
}

fn validatePendingToolReviewMessages(
    alloc: std.mem.Allocator,
    messages: []const ChatMessage,
    target_call_id: []const u8,
    budget: BuildBudget,
) !void {
    try budget.check();
    if (messages.len < 1 or target_call_id.len == 0) return error.InvalidProviderHistory;
    const pending = messages[messages.len - 1];
    if (pending.role != .assistant or pending.tool_calls.len == 0) return error.InvalidProviderHistory;
    try validateToolMessageHistory(alloc, messages[0 .. messages.len - 1]);
    try budget.check();
    try validateAssistantToolCalls(alloc, pending.tool_calls);
    try budget.check();

    var target_matches: usize = 0;
    for (pending.tool_calls) |call| {
        try budget.check();
        if (std.mem.eql(u8, call.id, target_call_id)) target_matches += 1;
    }
    if (target_matches != 1) return error.InvalidProviderHistory;
}

pub fn validateToolMessageHistory(alloc: std.mem.Allocator, messages: []const ChatMessage) !void {
    var i: usize = 0;
    while (i < messages.len) {
        const msg = messages[i];
        if (msg.role == .tool) return error.InvalidProviderHistory;
        if (msg.role != .assistant or msg.tool_calls.len == 0) {
            i += 1;
            continue;
        }

        try validateAssistantToolCalls(alloc, msg.tool_calls);
        const seen = try alloc.alloc(bool, msg.tool_calls.len);
        defer mem_utils.free(alloc, seen);

        i = try validateAssistantToolResultBlock(messages, i + 1, msg.tool_calls, seen);
    }
}

fn validateAssistantToolResultBlock(
    messages: []const ChatMessage,
    start_index: usize,
    calls: []const ToolCall,
    seen: []bool,
) !usize {
    @memset(seen, false);

    var result_count: usize = 0;
    var j = start_index;
    while (result_count < calls.len) : (j += 1) {
        if (j >= messages.len) return error.InvalidProviderHistory;
        const result = messages[j];
        if (result.role != .tool) return error.InvalidProviderHistory;
        const tool_call_id = result.tool_call_id orelse return error.InvalidProviderHistory;
        const tool_name = result.tool_name orelse return error.InvalidProviderHistory;
        if (result.content == null) return error.InvalidProviderHistory;

        const matched_index = findToolCallIndex(calls, tool_call_id) orelse return error.InvalidProviderHistory;
        if (seen[matched_index]) return error.InvalidProviderHistory;
        if (!std.mem.eql(u8, calls[matched_index].name, tool_name)) return error.InvalidProviderHistory;
        seen[matched_index] = true;
        result_count += 1;
    }
    return j;
}

fn validateAssistantToolCalls(alloc: std.mem.Allocator, calls: []const ToolCall) !void {
    for (calls, 0..) |call, i| {
        if (call.id.len == 0 or call.name.len == 0 or call.arguments_json.len == 0) return error.InvalidProviderHistory;
        const integrity = if (call.provenance == .provider_executed)
            try types.ToolArgumentIntegrity.classifySerialized(alloc, call.arguments_json)
        else
            try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, call.arguments_json);
        if (integrity != .valid) return error.InvalidProviderHistory;
        for (calls[i + 1 ..]) |other| {
            if (std.mem.eql(u8, call.id, other.id)) return error.InvalidProviderHistory;
        }
    }
}

fn findToolCallIndex(calls: []const ToolCall, id: []const u8) ?usize {
    for (calls, 0..) |call, i| {
        if (std.mem.eql(u8, call.id, id)) return i;
    }
    return null;
}

test "pending tool review closes the exact assistant step with synthetic pending results" {
    var cancel = std.atomic.Value(bool).init(false);
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "Install dependencies." },
        .{ .role = .assistant, .tool_calls = &.{
            .{ .id = "install", .name = "run_command", .arguments_json = "{\"command\":\"pnpm install\"}" },
            .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"package.json\"}" },
        } },
    };
    const expanded = try expandPendingToolReviewMessages(std.testing.allocator, &messages, "install", .{ .cancel_flag = &cancel });
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqual(@as(usize, 4), expanded.len);
    try std.testing.expectEqualStrings("install", expanded[2].tool_call_id.?);
    try std.testing.expectEqualStrings("read", expanded[3].tool_call_id.?);
    try std.testing.expectEqualStrings(pending_tool_review_result_text, expanded[3].content.?);
}

test "pending tool review rejects missing or duplicate target ids and orphan results" {
    var cancel = std.atomic.Value(bool).init(false);
    const duplicate = [_]ChatMessage{
        .{ .role = .user, .content = "Run this." },
        .{ .role = .assistant, .tool_calls = &.{
            .{ .id = "duplicate", .name = "run_command", .arguments_json = "{}" },
            .{ .id = "duplicate", .name = "read_file", .arguments_json = "{}" },
        } },
    };
    const pending = [_]ChatMessage{.{ .role = .assistant, .tool_calls = duplicate[1].tool_calls[0..1] }};
    for ([_]struct { messages: []const ChatMessage, target: []const u8 }{
        .{ .messages = &duplicate, .target = "duplicate" },
        .{ .messages = &pending, .target = "missing" },
        .{ .messages = &pending, .target = "" },
        .{ .messages = &.{}, .target = "duplicate" },
    }) |case| {
        try std.testing.expectError(error.InvalidProviderHistory, expandPendingToolReviewMessages(std.testing.allocator, case.messages, case.target, .{ .cancel_flag = &cancel }));
    }
    const orphan = [_]ChatMessage{
        .{ .role = .user, .content = "question" },
        .{ .role = .tool, .content = "orphan", .tool_call_id = "call_1", .tool_name = "read_file" },
    };
    try std.testing.expectError(error.InvalidProviderHistory, validateToolMessageHistory(std.testing.allocator, &orphan));
    cancel.store(true, .seq_cst);
    try std.testing.expectError(error.Cancelled, expandPendingToolReviewMessages(std.testing.allocator, &duplicate, "duplicate", .{ .cancel_flag = &cancel }));
}

test "pending tool review enforces deadline and cancellation before allocating" {
    const test_env = @import("../core/shared/test_env.zig");
    const Clock = struct {
        fn now() std.Io.Clock.Timestamp {
            return test_env.awakeTimestamp(10);
        }
    };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var cancel = std.atomic.Value(bool).init(false);
    const messages = [_]ChatMessage{.{ .role = .assistant, .tool_calls = &.{.{ .id = "call", .name = "read_file", .arguments_json = "{}" }} }};
    for ([_]i64{ 9, 10 }) |deadline_ms| {
        try std.testing.expectError(error.TimedOut, expandPendingToolReviewMessages(failing.allocator(), &messages, "call", .{
            .deadline = test_env.awakeTimestamp(deadline_ms),
            .cancel_flag = &cancel,
            .now = Clock.now,
        }));
    }
    cancel.store(true, .seq_cst);
    try std.testing.expectError(error.Cancelled, expandPendingToolReviewMessages(failing.allocator(), &messages, "call", .{
        .deadline = test_env.awakeTimestamp(10),
        .cancel_flag = &cancel,
        .now = Clock.now,
    }));
    cancel.store(false, .seq_cst);
    const expanded = try expandPendingToolReviewMessages(std.testing.allocator, &messages, "call", .{
        .deadline = test_env.awakeTimestamp(11),
        .cancel_flag = &cancel,
        .now = Clock.now,
    });
    defer std.testing.allocator.free(expanded);
    try std.testing.expectEqualStrings("call", expanded[1].tool_call_id.?);
}
