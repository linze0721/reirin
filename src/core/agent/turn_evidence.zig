const std = @import("std");
const types = @import("../shared/types.zig");
const execution_memory = @import("execution_memory.zig");

pub const CommandRun = struct {
    command: []const u8,
    exit: union(enum) { code: i32, signal, timeout, unknown },
    after_last_edit: bool,
};

pub const Card = struct {
    commands: []const CommandRun = &.{},
    files_changed: []const []const u8 = &.{},

    pub fn isEmpty(self: Card) bool {
        return self.commands.len == 0 and self.files_changed.len == 0;
    }

    /// Optional with an arena allocator; otherwise frees all owned card data.
    pub fn deinit(self: Card, alloc: std.mem.Allocator) void {
        for (self.commands) |command| alloc.free(command.command);
        alloc.free(self.commands);
        for (self.files_changed) |path| alloc.free(path);
        alloc.free(self.files_changed);
    }
};

const Arguments = struct {
    action: ?[]const u8 = null,
    command: ?[]const u8 = null,
    path: ?[]const u8 = null,
};

/// Regenerates objective host evidence (commands run and files changed)
/// from one root turn's paired calls/results only.
/// All returned strings and slices are owned by alloc; use an arena or Card.deinit.
pub fn build(alloc: std.mem.Allocator, memory: *const types.ExecutionMemory, workspace_root: []const u8) !Card {
    var scratch_arena: std.heap.ArenaAllocator = .init(alloc);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();
    var card: Card = .{};
    errdefer card.deinit(alloc);
    var commands: std.ArrayList(CommandRun) = .empty;
    defer commands.deinit(alloc);
    errdefer for (commands.items) |command| alloc.free(command.command);
    var command_ordinals: std.ArrayList(usize) = .empty;
    defer command_ordinals.deinit(scratch);
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(alloc);
    errdefer for (files.items) |path| alloc.free(path);
    var ordinal: usize = 0;
    var last_edit: ?usize = null;
    for (memory.tool_steps) |step| {
        for (step.tool_calls) |call| {
            const index = ordinal;
            ordinal += 1;
            if (call.provenance != .reirin_local) continue;
            const result = matchingResult(step, call) orelse continue;
            if (result.review_feedback or types.isDeferredToolResult(result)) continue;
            const action = execution_memory.fileEvidenceActionForTool(call.name);
            const edited = result.status == .success and (action == .write or action == .edit);
            if (edited) last_edit = index;
            if (!edited and !std.mem.eql(u8, call.name, "shell")) continue;
            const args = (try parseArguments(scratch, call.arguments_json)) orelse continue;
            if (edited) {
                // Presentation paths are terminal-encoded display text, not file identities.
                const raw_path = args.path orelse continue;
                if (raw_path.len == 0) continue;
                const absolute = try std.fs.path.resolve(scratch, &.{ workspace_root, raw_path });
                const path = try std.fs.path.relative(scratch, "/", null, workspace_root, absolute);
                if (!contains(files.items, path)) {
                    const owned = try alloc.dupe(u8, path);
                    errdefer alloc.free(owned);
                    try files.append(alloc, owned);
                }
            }
            if (!std.mem.eql(u8, call.name, "shell")) continue;
            const command = shellRunCommand(args, result) orelse continue;
            const owned = try alloc.dupe(u8, command);
            errdefer alloc.free(owned);
            try command_ordinals.append(scratch, index);
            try commands.append(alloc, .{ .command = owned, .exit = exitFor(result), .after_last_edit = false });
        }
    }
    for (commands.items, command_ordinals.items) |*command, index| command.after_last_edit = last_edit == null or index > last_edit.?;
    card.commands = try commands.toOwnedSlice(alloc);
    card.files_changed = try files.toOwnedSlice(alloc);
    return card;
}

/// Most recent completed root turn, even if interrupted turns follow it.
/// Empty latest completed evidence is null, never an older turn's card.
pub fn latestRootCard(alloc: std.mem.Allocator, history: []const types.HistoryTurn, workspace_root: []const u8) !?Card {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        switch (history[index]) {
            .assistant => |entry| {
                const card = try build(alloc, &entry.execution, workspace_root);
                if (card.isEmpty()) {
                    card.deinit(alloc);
                    return null;
                }
                return card;
            },
            .compacted_summary, .interrupted => {},
        }
    }
    return null;
}

fn parseArguments(scratch: std.mem.Allocator, json: []const u8) error{OutOfMemory}!?Arguments {
    return std.json.parseFromSliceLeaky(Arguments, scratch, json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// Command text of an executed `shell` run, borrowed from `args`.
fn shellRunCommand(args: Arguments, result: types.PersistedToolResult) ?[]const u8 {
    if (!commandExecuted(result)) return null;
    if (args.action) |action| {
        if (!std.mem.eql(u8, action, "run")) return null;
    }
    const command = args.command orelse return null;
    if (std.mem.trim(u8, command, " \t\r\n").len == 0) return null;
    return command;
}

fn contains(items: []const []const u8, value: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, value)) return true;
    return false;
}

fn matchingResult(step: types.ToolExecutionStep, call: types.ToolCall) ?types.PersistedToolResult {
    for (step.tool_results) |result| if (std.mem.eql(u8, result.tool_call_id, call.id) and std.mem.eql(u8, result.tool_name, call.name)) return result;
    return null;
}

fn commandExecuted(result: types.PersistedToolResult) bool {
    if (result.terminal_action_presentation) |presentation| return presentation == .returned;
    return result.status == .success or result.command_process_presentation != null;
}

fn exitFor(result: types.PersistedToolResult) @FieldType(CommandRun, "exit") {
    const presentation = result.command_process_presentation orelse return .unknown;
    return switch (presentation) {
        .exit_code => |code| if (std.math.cast(i32, code)) |value| .{ .code = value } else .unknown,
        .signal => .signal,
        .timed_out => .timeout,
        .output_capture_failed => .unknown,
    };
}

/// Stable wire shape shared by ask JSON, ACP and Review.
pub fn writeJson(card: Card, w: *std.Io.Writer) !void {
    try w.writeAll("{\"done\":null,\"commands\":[");
    for (card.commands, 0..) |command, index| {
        if (index > 0) try w.writeByte(',');
        try w.writeAll("{\"command\":");
        try std.json.Stringify.value(command.command, .{}, w);
        try w.writeAll(",\"exit\":{\"kind\":");
        try std.json.Stringify.value(@tagName(command.exit), .{}, w);
        if (command.exit == .code) try w.print(",\"code\":{d}", .{command.exit.code});
        try w.print("}},\"after_last_edit\":{s}}}", .{if (command.after_last_edit) "true" else "false"});
    }
    try w.writeAll("],\"files_changed\":");
    try std.json.Stringify.value(card.files_changed, .{}, w);
    try w.writeAll(",\"decisions\":[]}");
}

const TestCall = struct {
    name: []const u8,
    args: []const u8,
    status: types.PersistedToolStatus = .success,
    exit: ?i64 = null,
    presentation: ?types.CommandProcessPresentation = null,
    terminal_presentation: ?types.TerminalActionPresentation = null,
    review_feedback: bool = false,
};

fn testBuild(calls: []const TestCall) !Card {
    const alloc = std.testing.allocator;
    var tool_calls = try alloc.alloc(types.ToolCall, calls.len);
    defer alloc.free(tool_calls);
    var results = try alloc.alloc(types.PersistedToolResult, calls.len);
    defer alloc.free(results);
    var ids = try alloc.alloc([16]u8, calls.len);
    defer alloc.free(ids);
    for (calls, 0..) |call, index| {
        const id = try std.fmt.bufPrint(&ids[index], "c{d}", .{index});
        tool_calls[index] = .{ .id = id, .name = call.name, .arguments_json = call.args };
        results[index] = .{
            .tool_call_id = id,
            .tool_name = @constCast(call.name),
            .status = call.status,
            .output = @constCast("ok"),
            .output_bytes = 2,
            .stored_output_bytes = 2,
            .review_feedback = call.review_feedback,
            .command_process_presentation = call.presentation orelse if (call.exit) |code| .{ .exit_code = code } else null,
            .terminal_action_presentation = call.terminal_presentation,
        };
    }
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = tool_calls, .tool_results = results }};
    return build(alloc, &.{ .tool_steps = &steps }, "/workspace");
}

test "turn evidence records objective commands and files changed after last edit" {
    const alloc = std.testing.allocator;
    const card = try testBuild(&.{
        .{ .name = "shell", .args = "{\"action\":\"run\",\"command\":\"zig build test\"}", .exit = 0 },
        .{ .name = "edit_file", .args = "{\"path\":\"/workspace/src/main.zig\"}" },
        .{ .name = "shell", .args = "{\"action\":\"run\",\"command\":\"zig build test\"}", .exit = 0 },
    });
    defer card.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), card.commands.len);
    try std.testing.expect(!card.commands[0].after_last_edit);
    try std.testing.expect(card.commands[1].after_last_edit);
    try std.testing.expectEqual(@as(usize, 1), card.files_changed.len);
    try std.testing.expectEqualStrings("src/main.zig", card.files_changed[0]);
}

test "turn evidence excludes review feedback and failed edits" {
    const alloc = std.testing.allocator;
    const card = try testBuild(&.{
        .{ .name = "edit_file", .args = "{\"path\":\"src/blocked.zig\"}", .status = .failure },
        .{ .name = "shell", .args = "{\"action\":\"run\",\"command\":\"rm -rf /\"}", .review_feedback = true, .exit = 0 },
    });
    defer card.deinit(alloc);
    try std.testing.expect(card.isEmpty());
}

test "turn evidence records flat shell calls without explicit action and excludes interact" {
    const alloc = std.testing.allocator;
    const card = try testBuild(&.{
        .{ .name = "shell", .args = "{\"command\":\"pytest -q\"}", .exit = 0 },
        .{ .name = "shell", .args = "{\"action\":\"interact\",\"session_id\":\"s1\",\"command\":\"ignored\"}", .exit = 0 },
        .{ .name = "edit_file", .args = "{\"path\":\"/workspace/app.py\"}" },
        .{ .name = "shell", .args = "{\"command\":\"pytest -q tests/test_app.py\"}", .exit = 1 },
    });
    defer card.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), card.commands.len);
    try std.testing.expectEqualStrings("pytest -q", card.commands[0].command);
    try std.testing.expect(!card.commands[0].after_last_edit);
    try std.testing.expectEqualStrings("pytest -q tests/test_app.py", card.commands[1].command);
    try std.testing.expect(card.commands[1].after_last_edit);
    try std.testing.expectEqual(@as(i32, 1), card.commands[1].exit.code);
}

test "turn evidence writeJson serializes canonical wire shape" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeJson(.{
        .commands = &.{.{ .command = "zig test", .exit = .{ .code = 0 }, .after_last_edit = true }},
        .files_changed = &.{"src/a.zig"},
    }, &out.writer);
    try std.testing.expectEqualStrings(
        "{\"done\":null,\"commands\":[{\"command\":\"zig test\",\"exit\":{\"kind\":\"code\",\"code\":0},\"after_last_edit\":true}],\"files_changed\":[\"src/a.zig\"],\"decisions\":[]}",
        out.written(),
    );
}
