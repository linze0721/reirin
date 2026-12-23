const std = @import("std");
const jsonrpc = @import("../../shared/jsonrpc.zig");
const turn_capture = @import("../../agent/runtime/turn_capture.zig");

pub const version: u32 = 1;

pub const Limits = struct {
    max_steps: ?usize = null,
    deadline_ms: ?u64 = null,
};

pub const Outcome = enum {
    finished,
    deadline,
    cancelled,
    step_limit,
    @"error",
    no_finish,
};

const OutcomeSignals = struct {
    finished: bool = false,
    deadline: bool = false,
    cancelled: bool = false,
    step_limit: bool = false,
    failed: bool = false,
};

/// Borrows turn-owned text and caller-sorted, deduplicated workspace-relative file paths.
pub const Result = struct {
    session_id: []const u8,
    outcome: Outcome,
    finish: ?turn_capture.Finish = null,
    final_text: []const u8 = "",
    steps: usize = 0,
    tool_calls: usize = 0,
    changed_files: []const []const u8 = &.{},
};

/// Reads the full initialize params without rejecting unsupported or malformed capabilities.
pub fn negotiate(params: std.json.Value) bool {
    const capabilities = objectField(params, "clientCapabilities") orelse return false;
    const libreirin = objectField(capabilities, "libreirin") orelse return false;
    const orchestration = objectField(libreirin, "orchestration") orelse return false;
    const requested_version = objectField(orchestration, "version") orelse return false;
    return requested_version == .integer and requested_version.integer == version;
}

/// Reads only this extension's prompt limits; unrelated metadata remains opaque.
pub fn parsePromptLimits(params: std.json.Value, negotiated: bool) error{InvalidParams}!Limits {
    if (!negotiated) return .{};
    const meta = objectField(params, "_meta") orelse return .{};
    const reirin = objectField(meta, "reirin") orelse return .{};
    const orchestration = objectField(reirin, "orchestration") orelse return .{};
    if (orchestration != .object) return error.InvalidParams;
    return .{
        .max_steps = if (orchestration.object.get("maxSteps")) |value|
            try positiveInteger(usize, value)
        else
            null,
        .deadline_ms = if (orchestration.object.get("deadlineMs")) |value|
            try positiveInteger(u64, value)
        else
            null,
    };
}

pub fn resolveOutcome(signals: OutcomeSignals) Outcome {
    if (signals.finished) return .finished;
    if (signals.deadline) return .deadline;
    if (signals.cancelled) return .cancelled;
    if (signals.step_limit) return .step_limit;
    if (signals.failed) return .@"error";
    return .no_finish;
}

pub fn writeResult(w: *std.Io.Writer, result: Result) !void {
    const finish: ?turn_capture.Finish = if (result.outcome == .finished)
        result.finish orelse return error.InvalidFinish
    else
        null;
    if (finish) |value| {
        if (value.status == .handover and (value.to == null or value.brief == null))
            return error.InvalidFinish;
    }

    try w.writeAll("{\"sessionId\":");
    try jsonrpc.writeJsonStr(result.session_id, w);
    try w.writeAll(",\"outcome\":");
    try jsonrpc.writeJsonStr(@tagName(result.outcome), w);
    if (finish) |value| {
        try w.writeAll(",\"finish\":{\"status\":");
        try jsonrpc.writeJsonStr(@tagName(value.status), w);
        try w.writeAll(",\"summary\":");
        try jsonrpc.writeJsonStr(value.summary, w);
        if (value.status == .handover) {
            try w.writeAll(",\"to\":");
            try jsonrpc.writeJsonStr(value.to.?, w);
            try w.writeAll(",\"brief\":");
            try jsonrpc.writeJsonStr(value.brief.?, w);
        }
        try w.writeByte('}');
    }
    try w.writeAll(",\"finalText\":");
    try jsonrpc.writeJsonStr(result.final_text, w);
    try w.print(",\"steps\":{d},\"toolCalls\":{d},\"changedFiles\":[", .{ result.steps, result.tool_calls });
    for (result.changed_files, 0..) |path, index| {
        if (index != 0) try w.writeByte(',');
        try jsonrpc.writeJsonStr(path, w);
    }
    try w.writeAll("]}");
}

fn objectField(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn positiveInteger(comptime T: type, value: std.json.Value) error{InvalidParams}!T {
    if (value != .integer or value.integer < 1) return error.InvalidParams;
    return std.math.cast(T, value.integer) orelse error.InvalidParams;
}

test "orchestration negotiation accepts only version one integer capability" {
    const cases = [_]struct { json: []const u8, expected: bool }{
        .{ .json = "{}", .expected = false },
        .{ .json = "null", .expected = false },
        .{ .json = "{\"clientCapabilities\":null}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{}}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":false}}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":{}}}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":{\"orchestration\":null}}}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":{\"orchestration\":[]}}}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":{\"orchestration\":{}}}}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":{\"orchestration\":{\"version\":null}}}}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":{\"orchestration\":{\"version\":\"1\"}}}}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":{\"orchestration\":{\"version\":true}}}}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":{\"orchestration\":{\"version\":1.0}}}}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":{\"orchestration\":{\"version\":0}}}}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":{\"orchestration\":{\"version\":2}}}}", .expected = false },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":{\"orchestration\":{\"version\":1}}}}", .expected = true },
        .{ .json = "{\"clientCapabilities\":{\"libreirin\":{\"tools\":[],\"orchestration\":{\"version\":1,\"future\":true}}}}", .expected = true },
    };
    for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.json, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(case.expected, negotiate(parsed.value));
    }
}

test "orchestration prompt limits default independently and preserve neighboring metadata" {
    const cases = [_]struct { json: []const u8, expected: Limits }{
        .{ .json = "{}", .expected = .{} },
        .{ .json = "{\"_meta\":{\"reirin\":{\"continueRecovery\":true}}}", .expected = .{} },
        .{ .json = "{\"_meta\":{\"reirin\":{\"orchestration\":{}}}}", .expected = .{} },
        .{ .json = "{\"_meta\":{\"reirin\":{\"orchestration\":{\"maxSteps\":1}}}}", .expected = .{ .max_steps = 1 } },
        .{ .json = "{\"_meta\":{\"reirin\":{\"orchestration\":{\"deadlineMs\":1}}}}", .expected = .{ .deadline_ms = 1 } },
        .{ .json = "{\"_meta\":{\"reirin\":{\"continueRecovery\":true,\"orchestration\":{\"maxSteps\":7,\"deadlineMs\":2000,\"future\":null}}}}", .expected = .{ .max_steps = 7, .deadline_ms = 2000 } },
    };
    for (cases) |case| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.json, .{});
        defer parsed.deinit();
        try std.testing.expectEqualDeep(case.expected, try parsePromptLimits(parsed.value, true));
        try std.testing.expectEqualDeep(Limits{}, try parsePromptLimits(parsed.value, false));
    }
}

test "orchestration prompt limits reject malformed negotiated values only" {
    const invalid_values = [_][]const u8{ "null", "false", "\"1\"", "[]", "{}", "0", "-1", "1.0", "1.5", "1e100" };
    for ([_][]const u8{ "maxSteps", "deadlineMs" }) |field| {
        for (invalid_values) |value| {
            const json = try std.fmt.allocPrint(std.testing.allocator, "{{\"_meta\":{{\"reirin\":{{\"orchestration\":{{\"{s}\":{s}}}}}}}}}", .{ field, value });
            defer std.testing.allocator.free(json);
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
            defer parsed.deinit();
            try std.testing.expectError(error.InvalidParams, parsePromptLimits(parsed.value, true));
            try std.testing.expectEqualDeep(Limits{}, try parsePromptLimits(parsed.value, false));
        }
    }
    for ([_][]const u8{ "null", "false", "\"limits\"", "[]", "1" }) |value| {
        const json = try std.fmt.allocPrint(std.testing.allocator, "{{\"_meta\":{{\"reirin\":{{\"orchestration\":{s}}}}}}}", .{value});
        defer std.testing.allocator.free(json);
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidParams, parsePromptLimits(parsed.value, true));
        try std.testing.expectEqualDeep(Limits{}, try parsePromptLimits(parsed.value, false));
    }
}

test "orchestration outcomes preserve contract precedence for every signal combination" {
    const precedence = [_]Outcome{ .finished, .deadline, .cancelled, .step_limit, .@"error" };
    for (0..32) |mask| {
        const signals: OutcomeSignals = .{
            .finished = mask & 1 != 0,
            .deadline = mask & 2 != 0,
            .cancelled = mask & 4 != 0,
            .step_limit = mask & 8 != 0,
            .failed = mask & 16 != 0,
        };
        var expected: Outcome = .no_finish;
        for (precedence, 0..) |outcome, index| {
            if (mask & (@as(usize, 1) << @intCast(index)) != 0) {
                expected = outcome;
                break;
            }
        }
        try std.testing.expectEqual(expected, resolveOutcome(signals));
    }
}

test "orchestration result serializes a handover without duplicating usage" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeResult(&out.writer, .{
        .session_id = "session-1",
        .outcome = .finished,
        .finish = .{ .status = .handover, .summary = "Pass \"review\"", .to = "reviewer", .brief = "Review\nchanges" },
        .final_text = "last\\text",
        .steps = 3,
        .tool_calls = 5,
        .changed_files = &.{ "a.zig", "dir/b.zig" },
    });
    try std.testing.expectEqualStrings(
        "{\"sessionId\":\"session-1\",\"outcome\":\"finished\",\"finish\":{\"status\":\"handover\",\"summary\":\"Pass \\\"review\\\"\",\"to\":\"reviewer\",\"brief\":\"Review\\nchanges\"},\"finalText\":\"last\\\\text\",\"steps\":3,\"toolCalls\":5,\"changedFiles\":[\"a.zig\",\"dir/b.zig\"]}",
        out.writer.buffered(),
    );
}

test "orchestration result omits handover fields for other finish statuses" {
    for ([_]@FieldType(turn_capture.Finish, "status"){ .done, .abandoned }) |status| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try writeResult(&out.writer, .{
            .session_id = "session-1",
            .outcome = .finished,
            .finish = .{ .status = status, .summary = "summary", .to = "unused", .brief = "unused" },
        });
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.writer.buffered(), .{});
        defer parsed.deinit();
        const finish = parsed.value.object.get("finish").?;
        try std.testing.expectEqualStrings(@tagName(status), finish.object.get("status").?.string);
        try std.testing.expectEqualStrings("summary", finish.object.get("summary").?.string);
        try std.testing.expect(!finish.object.contains("to"));
        try std.testing.expect(!finish.object.contains("brief"));
    }
}

test "orchestration result omits finish for every unfinished outcome" {
    for ([_]Outcome{ .deadline, .cancelled, .step_limit, .@"error", .no_finish }) |outcome| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try writeResult(&out.writer, .{
            .session_id = "session-1",
            .outcome = outcome,
            .finish = .{ .status = .done, .summary = "not part of this outcome" },
        });
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.writer.buffered(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(@tagName(outcome), parsed.value.object.get("outcome").?.string);
        try std.testing.expect(!parsed.value.object.contains("finish"));
        try std.testing.expectEqualStrings("", parsed.value.object.get("finalText").?.string);
        try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("steps").?.integer);
        try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("toolCalls").?.integer);
        try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("changedFiles").?.array.items.len);
        try std.testing.expect(!parsed.value.object.contains("usage"));
    }
}

test "orchestration result rejects incomplete finished records before writing" {
    const invalid_results = [_]Result{
        .{ .session_id = "session-1", .outcome = .finished },
        .{ .session_id = "session-1", .outcome = .finished, .finish = .{ .status = .handover, .summary = "handover", .brief = "brief" } },
        .{ .session_id = "session-1", .outcome = .finished, .finish = .{ .status = .handover, .summary = "handover", .to = "agent" } },
    };
    for (invalid_results) |result| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try std.testing.expectError(error.InvalidFinish, writeResult(&out.writer, result));
        try std.testing.expectEqual(@as(usize, 0), out.writer.buffered().len);
    }
}
