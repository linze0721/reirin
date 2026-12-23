const std = @import("std");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const turn_capture = @import("../../core/agent/runtime/turn_capture.zig");

const invalid_arguments = "finish: provide status (done, abandoned, or handover) and a nonempty summary; to and brief are strings required only for handover";
const ending = "The turn is ending after the current tool step completes. No further model request will be made.";

const Input = struct {
    parsed: std.json.Parsed(std.json.Value),
    finish: turn_capture.Finish,

    pub fn deinit(self: *Input, _: std.mem.Allocator) void {
        self.parsed.deinit();
    }
};

test "finish rejects invalid status summary and handover fields" {
    const cases = [_][]const u8{
        "{",
        "[]",
        "{\"status\":\"unknown\",\"summary\":\"work\"}",
        "{\"status\":\"done\"}",
        "{\"status\":\"done\",\"summary\":1}",
        "{\"status\":\"done\",\"summary\":\" \\t\\n\"}",
        "{\"status\":\"done\",\"summary\":\"work\",\"to\":\"peer\"}",
        "{\"status\":\"abandoned\",\"summary\":\"work\",\"brief\":\"next\"}",
        "{\"status\":\"handover\",\"summary\":\"work\"}",
        "{\"status\":\"handover\",\"summary\":\"work\",\"to\":\"peer\"}",
        "{\"status\":\"handover\",\"summary\":\"work\",\"to\":1,\"brief\":\"next\"}",
        "{\"status\":\"done\",\"summary\":\"work\",\"extra\":true}",
    };
    for (cases) |args| try tool_dispatch.expectDecodeFailure(decode, args, invalid_arguments);
}

test "finish accepts each status once without decoding consuming or replacing the finish slot" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { json: []const u8, status: @FieldType(turn_capture.Finish, "status"), to: ?[]const u8 = null }{
        .{ .json = "{\"status\":\"done\",\"summary\":\"work\"}", .status = .done },
        .{ .json = "{\"status\":\"abandoned\",\"summary\":\"work\"}", .status = .abandoned },
        .{ .json = "{\"status\":\"handover\",\"summary\":\"work\",\"to\":\"peer\",\"brief\":\"next\"}", .status = .handover, .to = "peer" },
    };
    for (cases) |case| {
        var capture = turn_capture.TurnCapture.init(alloc);
        defer capture.deinit();
        const ctx: tool_dispatch.DispatchContext = .{ .allocator = alloc, .turn_capture = &capture };
        const decoded = try decode(ctx, case.json);
        const input = decoded.input;
        defer input.deinit(alloc);
        try std.testing.expect(!capture.hasFinish());
        const first = try call(ctx, input);
        defer first.deinit(alloc);
        try std.testing.expectEqualStrings(ending, first.success);
        const loser = try decode(ctx, "{\"status\":\"done\",\"summary\":\"must not win\"}");
        defer loser.input.deinit(alloc);
        const second = try call(ctx, loser.input);
        defer second.deinit(alloc);
        try std.testing.expect(second == .failure);
        try std.testing.expectEqual(case.status, capture.finish.?.status);
        try std.testing.expectEqualStrings("work", capture.finish.?.summary);
        if (case.to) |to| {
            try std.testing.expectEqualStrings(to, capture.finish.?.to.?);
            try std.testing.expectEqualStrings("next", capture.finish.?.brief.?);
        } else {
            try std.testing.expect(capture.finish.?.to == null);
            try std.testing.expect(capture.finish.?.brief == null);
        }
        const disabled = try call(.{ .allocator = alloc }, input);
        defer disabled.deinit(alloc);
        try std.testing.expect(disabled == .failure);
    }
}

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try ctx.allocator.dupe(u8, invalid_arguments) },
    };
    var transferred = false;
    defer if (!transferred) parsed.deinit();
    const finish = parseFinish(parsed.value) orelse return .{ .failure = try ctx.allocator.dupe(u8, invalid_arguments) };
    const input = try ctx.allocator.create(Input);
    input.* = .{ .parsed = parsed, .finish = finish };
    transferred = true;
    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

fn parseFinish(value: std.json.Value) ?turn_capture.Finish {
    if (value != .object) return null;
    const object = value.object;
    for (object.keys()) |key| {
        if (!std.mem.eql(u8, key, "status") and !std.mem.eql(u8, key, "summary") and
            !std.mem.eql(u8, key, "to") and !std.mem.eql(u8, key, "brief")) return null;
    }
    const status_value = object.get("status") orelse return null;
    if (status_value != .string) return null;
    const status = std.meta.stringToEnum(@FieldType(turn_capture.Finish, "status"), status_value.string) orelse return null;
    const summary = object.get("summary") orelse return null;
    if (summary != .string or std.mem.trim(u8, summary.string, " \t\r\n").len == 0) return null;
    if (status != .handover) {
        if (object.contains("to") or object.contains("brief")) return null;
        return .{ .status = status, .summary = summary.string };
    }
    const to = object.get("to") orelse return null;
    const brief = object.get("brief") orelse return null;
    if (to != .string or brief != .string) return null;
    return .{ .status = status, .summary = summary.string, .to = to.string, .brief = brief.string };
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const capture = ctx.turn_capture orelse return .{ .failure = try ctx.allocator.dupe(u8, "finish is available only for negotiated orchestration turns") };
    // Prepare the result before committing the finish, so OOM cannot accept a
    // finish whose call failed to produce its ordinary success result.
    const output = try ctx.allocator.dupe(u8, ending);
    errdefer ctx.allocator.free(output);
    if (!try capture.submitFinish(erased.as(Input).finish)) {
        const failure = try ctx.allocator.dupe(u8, "finish: a valid finish has already been accepted in this step");
        ctx.allocator.free(output);
        return .{ .failure = failure };
    }
    return .{ .success = output };
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}
