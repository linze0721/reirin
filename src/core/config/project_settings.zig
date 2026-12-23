const std = @import("std");
const io_mod = @import("../shared/io.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const writeFixtureFile = @import("../shared/test_fixtures.zig").writeFixtureFile;

const Allocator = std.mem.Allocator;
const file_name = ".reirin.json";
const max_settings_bytes: usize = 64 * 1024;

/// Saved project defaults, before profile and process overrides. No owned memory.
pub const Values = struct {
    max_agent_steps: ?usize = null,
    max_tool_result_bytes: ?usize = null,
    context: ?bool = null,
};

/// A null payload removes the selected key instead of writing JSON null.
pub const Patch = union(enum) {
    max_agent_steps: ?usize,
    max_tool_result_bytes: ?usize,
    context: ?bool,
};

/// Updates only the selected project default. Unknown keys and nested values
/// are preserved. Malformed JSON and non-object roots are never overwritten.
/// ProjectSettingsCommitIndeterminate means rename succeeded but directory
/// durability could not be confirmed; the saved value must be reloaded.
pub fn write(allocator: Allocator, workspace_root: []const u8, patch: Patch) !void {
    switch (patch) {
        .max_agent_steps => |selection| if (selection) |value| {
            _ = std.math.cast(i64, value) orelse return error.InvalidMaxAgentStepsValue;
        },
        .max_tool_result_bytes => |selection| if (selection) |value| {
            if (value < tool_result_limits.min_configured_tool_result_bytes) return error.InvalidMaxToolResultBytesValue;
            _ = std.math.cast(i64, value) orelse return error.InvalidMaxToolResultBytesValue;
        },
        .context => {},
    }

    const io = io_mod.getIo();
    const workspace = try std.Io.Dir.cwd().openDir(io, workspace_root, .{ .iterate = true });
    defer workspace.close(io);
    const existing = try readOptional(allocator, workspace);
    defer if (existing) |bytes| allocator.free(bytes);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = if (existing) |bytes|
        std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return error.InvalidProjectSettingsFormat,
        }
    else
        std.json.Value{ .object = .empty };
    if (root != .object) return error.InvalidProjectSettingsFormat;

    switch (patch) {
        .max_agent_steps => |selection| {
            if (selection) |value| {
                try root.object.put(arena, "max_agent_steps", .{ .integer = @intCast(value) });
            } else {
                _ = root.object.orderedRemove("max_agent_steps");
            }
        },
        .max_tool_result_bytes => |selection| {
            if (selection) |value| {
                try root.object.put(arena, "max_tool_result_bytes", .{ .integer = @intCast(value) });
            } else {
                _ = root.object.orderedRemove("max_tool_result_bytes");
            }
        },
        .context => |selection| {
            if (selection) |value| {
                try root.object.put(arena, "context", .{ .bool = value });
            } else {
                _ = root.object.orderedRemove("context");
            }
        },
    }

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try std.json.Stringify.value(root, .{}, &output.writer);
    try output.writer.writeByte('\n');
    if (output.written().len > max_settings_bytes) return error.ProjectSettingsTooLarge;

    const absolute_root = try io_mod.dirRealpathAlloc(allocator, workspace, ".");
    defer allocator.free(absolute_root);
    const path = try std.fs.path.join(allocator, &.{ absolute_root, file_name });
    defer allocator.free(path);
    io_mod.writeFileAtomic(allocator, path, output.written()) catch |err| switch (err) {
        error.OutOfMemory, error.AccessDenied => return err,
        else => return error.ProjectSettingsCommitFailed,
    };
    io_mod.syncVerifiedDir(workspace) catch return error.ProjectSettingsCommitIndeterminate;
}

fn readOptional(allocator: Allocator, workspace: std.Io.Dir) !?[]u8 {
    var file = io_mod.openExistingRegularFile(workspace, file_name, .read_only) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    const stat = try file.stat(io_mod.getIo());
    if (stat.size > max_settings_bytes) return error.ProjectSettingsTooLarge;
    const bytes = io_mod.readFileToEnd(allocator, &file, max_settings_bytes + 1) catch |err| switch (err) {
        error.StreamTooLong => return error.ProjectSettingsTooLarge,
        else => return err,
    };
    errdefer allocator.free(bytes);
    if (bytes.len > max_settings_bytes) return error.ProjectSettingsTooLarge;
    return bytes;
}

test "project settings writer creates missing file with explicit zero false and minimum bytes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(allocator, tmp.dir, ".");
    defer allocator.free(root);

    try write(allocator, root, .{ .max_agent_steps = 0 });
    try write(allocator, root, .{ .max_tool_result_bytes = tool_result_limits.min_configured_tool_result_bytes });
    try write(allocator, root, .{ .context = false });

    const bytes = (try readOptional(allocator, tmp.dir)).?;
    defer allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("max_agent_steps").?.integer);
    try std.testing.expectEqual(@as(i64, @intCast(tool_result_limits.min_configured_tool_result_bytes)), parsed.value.object.get("max_tool_result_bytes").?.integer);
    try std.testing.expect(!parsed.value.object.get("context").?.bool);
}

test "project settings writer preserves unknown nested values and number precision" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(allocator, tmp.dir, ".");
    defer allocator.free(root);
    const original = "{\"sandbox\":\"none\",\"max_agent_steps\":17,\"context\":true,\"future\":{\"values\":[null,false,\"text\",{\"n\":123456789012345678901234567890,\"fraction\":0.300000000000000000000000000001}]},\"mcpServers\":{\"test\":{\"command\":\"fixture\"}}}";
    try writeFixtureFile(tmp.dir, file_name, original);

    try write(allocator, root, .{ .max_agent_steps = 23 });

    const bytes = (try readOptional(allocator, tmp.dir)).?;
    defer allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{ .parse_numbers = false });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("23", parsed.value.object.get("max_agent_steps").?.number_string);
    try std.testing.expect(parsed.value.object.get("context").?.bool);
    try std.testing.expectEqualStrings("none", parsed.value.object.get("sandbox").?.string);
    try std.testing.expectEqualStrings("fixture", parsed.value.object.get("mcpServers").?.object.get("test").?.object.get("command").?.string);
    const values = parsed.value.object.get("future").?.object.get("values").?.array.items;
    try std.testing.expect(values[0] == .null);
    try std.testing.expect(!values[1].bool);
    try std.testing.expectEqualStrings("text", values[2].string);
    try std.testing.expectEqualStrings("123456789012345678901234567890", values[3].object.get("n").?.number_string);
    try std.testing.expectEqualStrings("0.300000000000000000000000000001", values[3].object.get("fraction").?.number_string);
}

test "project settings writer refuses malformed and nonobject input without changing bytes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(allocator, tmp.dir, ".");
    defer allocator.free(root);
    const patches = [_]Patch{
        .{ .max_agent_steps = 12 },
        .{ .max_tool_result_bytes = 2048 },
        .{ .context = false },
        .{ .max_agent_steps = null },
        .{ .max_tool_result_bytes = null },
        .{ .context = null },
    };
    for ([_][]const u8{ "", "{broken", "[]", "null", "true", "42", "\"text\"" }) |original| {
        for (patches) |patch| {
            try writeFixtureFile(tmp.dir, file_name, original);
            try std.testing.expectError(error.InvalidProjectSettingsFormat, write(allocator, root, patch));
            const after = (try readOptional(allocator, tmp.dir)).?;
            defer allocator.free(after);
            try std.testing.expectEqualStrings(original, after);
        }
    }
}

test "project settings writer deletes selected keys instead of writing null" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(allocator, tmp.dir, ".");
    defer allocator.free(root);
    const original = "{\"max_agent_steps\":0,\"max_tool_result_bytes\":2048,\"context\":false,\"future\":{\"keep\":true}}";
    try writeFixtureFile(tmp.dir, file_name, original);
    const patches = [_]Patch{
        .{ .max_agent_steps = null },
        .{ .max_tool_result_bytes = null },
        .{ .context = null },
    };
    for (patches) |patch| {
        try write(allocator, root, patch);
        const bytes = (try readOptional(allocator, tmp.dir)).?;
        defer allocator.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
        defer parsed.deinit();
        try std.testing.expect(!parsed.value.object.contains(@tagName(std.meta.activeTag(patch))));
        try std.testing.expect(parsed.value.object.get("future").?.object.get("keep").?.bool);
    }
    const bytes = (try readOptional(allocator, tmp.dir)).?;
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("{\"future\":{\"keep\":true}}\n", bytes);
}

test "project settings writer rejects invalid numeric values without changing bytes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(allocator, tmp.dir, ".");
    defer allocator.free(root);
    const original = "{\"max_agent_steps\":17,\"max_tool_result_bytes\":2048}";
    try writeFixtureFile(tmp.dir, file_name, original);
    for ([_]usize{ 0, tool_result_limits.min_configured_tool_result_bytes - 1 }) |value| {
        try std.testing.expectError(error.InvalidMaxToolResultBytesValue, write(allocator, root, .{ .max_tool_result_bytes = value }));
    }
    if (comptime @bitSizeOf(usize) >= 64) {
        try std.testing.expectError(error.InvalidMaxAgentStepsValue, write(allocator, root, .{ .max_agent_steps = std.math.maxInt(usize) }));
        try std.testing.expectError(error.InvalidMaxToolResultBytesValue, write(allocator, root, .{ .max_tool_result_bytes = std.math.maxInt(usize) }));
    }
    const after = (try readOptional(allocator, tmp.dir)).?;
    defer allocator.free(after);
    try std.testing.expectEqualStrings(original, after);
}

test "project settings writer refuses oversized input without changing bytes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(allocator, tmp.dir, ".");
    defer allocator.free(root);
    const original = " " ** (max_settings_bytes + 1);
    try writeFixtureFile(tmp.dir, file_name, original);
    try std.testing.expectError(error.ProjectSettingsTooLarge, write(allocator, root, .{ .context = true }));
    var file = try io_mod.openExistingRegularFile(tmp.dir, file_name, .read_only);
    defer file.close(io_mod.getIo());
    const after = try io_mod.readFileToEnd(allocator, &file, original.len + 1);
    defer allocator.free(after);
    try std.testing.expectEqualStrings(original, after);
}
