//! Native computer batches follow one provider response's block order, not the
//! longer root user turn. This module examines host-recorded result status only.
const std = @import("std");
const types = @import("../shared/types.zig");

pub const halt_text = "Not executed: an earlier computer action in this turn failed.";

pub const State = struct {
    halted: bool = false,
    changed: bool = false,
    last: bool = true,
};

pub fn inspect(alloc: std.mem.Allocator, messages: []const types.ChatMessage, call: types.ToolCall) !State {
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        const message = messages[index];
        if (message.role != .assistant) continue;
        const current = for (message.tool_calls, 0..) |candidate, ordinal| {
            if (candidate.native != null and std.mem.eql(u8, candidate.id, call.id)) break ordinal;
        } else continue;
        var state: State = .{};
        for (message.tool_calls[current + 1 ..]) |later| if (later.native != null) {
            state.last = false;
            break;
        };
        for (message.tool_calls[0..current]) |earlier| {
            if (earlier.native == null) continue;
            const result: ?types.ChatMessage = for (messages[index + 1 ..]) |candidate| {
                if (candidate.role == .assistant) break null;
                if (candidate.role == .tool and std.mem.eql(u8, candidate.tool_call_id orelse "", earlier.id)) break candidate;
            } else null;
            if (result == null or result.?.tool_result_status != .success) {
                state.halted = true;
            } else if (try changesState(alloc, earlier)) state.changed = true;
        }
        return state;
    }
    return .{};
}

fn changesState(alloc: std.mem.Allocator, call: types.ToolCall) !bool {
    if (call.native.?.kind == .anthropic_toolset) return !observationName(call.name);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, call.arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    return valueChangesState(parsed.value);
}

fn observationName(name: []const u8) bool {
    return std.mem.eql(u8, name, "screenshot") or std.mem.eql(u8, name, "cursor_position");
}

fn valueChangesState(value: std.json.Value) bool {
    if (value != .object) return false;
    if (value.object.get("actions")) |actions| {
        if (actions != .array) return false;
        for (actions.array.items) |action| if (valueChangesState(action)) return true;
        return false;
    }
    if (value.object.get("action")) |action| {
        if (action == .object) return valueChangesState(action);
        if (action == .string) return !observationName(action.string);
    }
    if (value.object.get("type")) |kind| if (kind == .string) return !observationName(kind.string);
    return false;
}

fn nativeCall(id: []const u8, name: []const u8) types.ToolCall {
    return .{ .id = id, .name = name, .arguments_json = "{}", .native = .{ .kind = .anthropic_toolset, .raw_json = "{}" } };
}

test "native turn halts only later native blocks in the same provider response" {
    const calls = [_]types.ToolCall{ nativeCall("first", "left_click"), .{ .id = "ordinary", .name = "read_file", .arguments_json = "{}" }, nativeCall("later", "type"), nativeCall("last", "screenshot") };
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "first", .tool_result_status = .failure, .content = "no_snapshot" },
        .{ .role = .tool, .tool_call_id = "ordinary", .tool_result_status = .success, .content = "contents" },
    };
    try std.testing.expectEqualDeep(State{ .last = false }, try inspect(std.testing.allocator, &messages, calls[0]));
    try std.testing.expectEqualDeep(State{ .halted = true, .last = false }, try inspect(std.testing.allocator, &messages, calls[2]));
    const next = nativeCall("new-response", "screenshot");
    const next_messages = [_]types.ChatMessage{ messages[0], messages[1], messages[2], .{ .role = .assistant, .tool_calls = &.{next} } };
    try std.testing.expectEqualDeep(State{}, try inspect(std.testing.allocator, &next_messages, next));
}

test "native turn preserves successful mutation before a later failure" {
    const calls = [_]types.ToolCall{ nativeCall("changed", "type"), nativeCall("failed", "left_click"), nativeCall("skipped", "screenshot") };
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "changed", .tool_result_status = .success, .content = "OK" },
        .{ .role = .tool, .tool_call_id = "failed", .tool_result_status = .failure, .content = "permission denied" },
    };
    try std.testing.expectEqualDeep(State{ .halted = true, .changed = true }, try inspect(std.testing.allocator, &messages, calls[2]));
}
