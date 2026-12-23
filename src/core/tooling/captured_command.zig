const std = @import("std");

const Allocator = std.mem.Allocator;

/// Classifies command-shaped tool calls that use captured execution rather
/// than a durable terminal session.
pub fn isToolCall(
    alloc: Allocator,
    tool_name: []const u8,
    arguments_json: []const u8,
) Allocator.Error!bool {
    if (!std.mem.eql(u8, tool_name, "shell")) return false;

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const is_run = if (parsed.value.object.get("action")) |action|
        (action == .string and std.mem.eql(u8, action.string, "run"))
    else
        (parsed.value.object.get("command") != null and parsed.value.object.get("session_id") == null);
    if (!is_run) return false;
    const tty = parsed.value.object.get("tty") orelse return true;
    return tty == .null or (tty == .bool and !tty.bool);
}

test "captured command classification accepts only non-tty shell run" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { name: []const u8, args: []const u8, expected: bool }{
        .{ .name = "shell", .args = "{\"action\":\"run\",\"command\":\"printf ok\"}", .expected = true },
        .{ .name = "shell", .args = "{\"action\":\"run\",\"command\":\"printf ok\",\"tty\":true}", .expected = false },
        .{ .name = "shell", .args = "{\"action\":\"wait\",\"session_id\":\"shell-1\"}", .expected = false },
        .{ .name = "shell", .args = "not-json", .expected = false },
        .{ .name = "read_file", .args = "{}", .expected = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, try isToolCall(alloc, case.name, case.args));
    }
}
