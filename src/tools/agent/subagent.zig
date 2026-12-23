const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const model_contract = @import("../../core/subagent/model_contract.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const telemetry = @import("../../core/telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;

pub const Input = struct {
    request: model_contract.Request,

    pub fn deinit(self: *Input, alloc: Allocator) void {
        self.request.deinit(alloc);
        self.* = undefined;
    }
};

const DecodeError = error{
    OutOfMemory,
    InvalidFieldType,
    MissingField,
    UnknownField,
    InvalidEnum,
    InvalidLimit,
};

pub fn decode(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, arena, args_json, .{}) catch {
        return decodeFailure(ctx, "invalid_json", null) catch return error.OutOfMemory;
    };
    defer parsed.deinit();

    var unknown_field: ?[]const u8 = null;
    const request_input = parseRoot(parsed.value, &unknown_field) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        telemetry.log(.warn, "subagent", ctx.telemetry_ctx, "request decode rejected code={s}", .{decodeErrorCode(err)});
        const detail = if (unknown_field) |field|
            std.fmt.allocPrint(arena, "unknown field \"{s}\"", .{field[0..@min(field.len, 64)]}) catch return error.OutOfMemory
        else
            null;
        return decodeFailure(ctx, decodeErrorCode(err), detail) catch return error.OutOfMemory;
    };
    const request = model_contract.validateRequest(ctx.allocator, request_input) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        telemetry.log(.warn, "subagent", ctx.telemetry_ctx, "request validation rejected code={s}", .{validationErrorCode(err)});
        return decodeFailure(ctx, validationErrorCode(err), null) catch return error.OutOfMemory;
    };
    errdefer {
        var owned = request;
        owned.deinit(ctx.allocator);
    }

    const input = try ctx.allocator.create(Input);
    input.* = .{ .request = request };
    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

fn decodeFailure(
    ctx: tool_dispatch.DispatchContext,
    code: []const u8,
    detail: ?[]const u8,
) !tool_dispatch.DecodeResult {
    return .{ .failure = try model_contract.encodeResultAlloc(ctx.allocator, .{
        .ok = false,
        .result = detail,
        .error_code = code,
    }) };
}

fn decodeErrorCode(err: DecodeError) []const u8 {
    return switch (err) {
        error.OutOfMemory => unreachable,
        error.InvalidFieldType => "invalid_field_type",
        error.MissingField => "missing_field",
        error.UnknownField => "unknown_field",
        error.InvalidEnum => "invalid_enum",
        error.InvalidLimit => "invalid_limit",
    };
}

fn validationErrorCode(err: model_contract.ValidationError) []const u8 {
    return switch (err) {
        error.OutOfMemory => unreachable,
        error.InvalidTask => "invalid_task",
        error.InvalidAgent => "invalid_agent",
        error.InvalidInstructions => "invalid_instructions",
        error.InvalidMessage => "invalid_message",
        error.InvalidModel => "invalid_model",
        error.InvalidEffort => "invalid_effort",
        error.InvalidSnapshot => "invalid_snapshot",
        error.InvalidAsset => "invalid_asset",
        error.InvalidVersion => "invalid_version",
        error.InvalidLabel => "invalid_label",
        error.InvalidDescription => "invalid_description",
        error.InvalidAfter => "invalid_after",
        error.InvalidCursor => "invalid_cursor",
        error.InvalidLimit => "invalid_limit",
        error.InvalidMemorial => "invalid_memorial",
    };
}

fn parseRoot(value: std.json.Value, unknown_field: *?[]const u8) DecodeError!model_contract.RequestInput {
    const root = try objectValue(value);
    const request = if (root.get("request")) |request_value| blk: {
        try rejectUnknown(root, &.{"request"}, unknown_field);
        break :blk try objectValue(request_value);
    } else root;
    const action = try requiredString(request, "action");

    if (std.mem.eql(u8, action, "run")) {
        try rejectUnknown(request, &.{ "action", "task", "model", "effort" }, unknown_field);
        return .{ .run = .{
            .task = try requiredString(request, "task"),
            .model = try optionalString(request, "model"),
            .effort = try optionalString(request, "effort"),
        } };
    }
    if (std.mem.eql(u8, action, "message")) {
        try rejectUnknown(request, &.{ "action", "agent", "instructions", "message", "model", "effort" }, unknown_field);
        return .{ .message = .{
            .agent = try requiredString(request, "agent"),
            .instructions = try optionalString(request, "instructions"),
            .message = try requiredString(request, "message"),
            .model = try optionalString(request, "model"),
            .effort = try optionalString(request, "effort"),
        } };
    }
    inline for (std.meta.fields(model_contract.RequestInput)) |field| {
        if (comptime !std.mem.eql(u8, field.name, "run") and !std.mem.eql(u8, field.name, "message")) {
            if (std.mem.eql(u8, action, field.name)) {
                return @unionInit(model_contract.RequestInput, field.name, try parseResourceInput(field.type, request, unknown_field));
            }
        }
    }
    return error.InvalidEnum;
}

fn parseResourceInput(comptime T: type, object: std.json.ObjectMap, unknown_field: *?[]const u8) DecodeError!T {
    const fields = std.meta.fields(T);
    const allowed = comptime blk: {
        var names: [fields.len + 1][]const u8 = undefined;
        names[0] = "action";
        for (fields, 1..) |field, index| names[index] = field.name;
        break :blk names;
    };
    try rejectUnknown(object, &allowed, unknown_field);
    var input: T = undefined;
    inline for (fields) |field| {
        if (field.type == []const u8) {
            @field(input, field.name) = try requiredString(object, field.name);
        } else if (field.type == ?[]const u8) {
            @field(input, field.name) = try optionalString(object, field.name);
        } else if (field.type == u32) {
            const value = object.get(field.name);
            @field(input, field.name) = if (value) |limit| blk: {
                if (limit != .integer) return error.InvalidFieldType;
                if (limit.integer < 1 or limit.integer > model_contract.max_list_limit) return error.InvalidLimit;
                break :blk @intCast(limit.integer);
            } else model_contract.default_list_limit;
        } else @compileError("Unsupported subagent resource input field type: " ++ field.name);
    }
    return input;
}

fn objectValue(value: std.json.Value) DecodeError!std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidFieldType;
}

fn stringValue(value: std.json.Value) DecodeError![]const u8 {
    return if (value == .string) value.string else error.InvalidFieldType;
}

fn requiredString(
    object: std.json.ObjectMap,
    key: []const u8,
) DecodeError![]const u8 {
    const value = object.get(key) orelse return error.MissingField;
    return stringValue(value);
}

fn optionalString(
    object: std.json.ObjectMap,
    key: []const u8,
) DecodeError!?[]const u8 {
    const value = object.get(key) orelse return null;
    return try stringValue(value);
}

fn rejectUnknown(
    object: std.json.ObjectMap,
    allowed: []const []const u8,
    unknown_field: *?[]const u8,
) DecodeError!void {
    var fields = object.iterator();
    while (fields.next()) |entry| {
        for (allowed) |name| {
            if (std.mem.eql(u8, entry.key_ptr.*, name)) break;
        } else {
            unknown_field.* = entry.key_ptr.*;
            return error.UnknownField;
        }
    }
}

pub fn call(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const provider = ctx.subagent_provider orelse {
        const body = model_contract.encodeResultAlloc(ctx.allocator, .{
            .ok = false,
            .error_code = "host_unavailable",
        }) catch return error.OutOfMemory;
        return .{ .failure = body };
    };
    const request = &erased.as(Input).request;
    telemetry.log(
        .info,
        "subagent",
        ctx.telemetry_ctx,
        "request accepted action={s} agent={s} model_override={s} effort_override={s}",
        .{
            @tagName(request.action()),
            request.agentName() orelse "none",
            request.override().model orelse "none",
            if (request.override().effort) |effort| effort.label() else "none",
        },
    );
    const result = try provider.execute(
        ctx.allocator,
        request,
        ctx.tool_call_id,
        ctx.telemetry_ctx,
    );
    return switch (result.status) {
        .success => .{ .success = result.body },
        .failure => .{ .failure = result.body },
    };
}

pub fn readsOnly(input: tool_dispatch.ToolInput) bool {
    return switch (input.as(Input).request.action()) {
        .snapshots, .assets, .comments, .asset_comments => true,
        else => false,
    };
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn expectDecodeFailure(args_json: []const u8, code: []const u8) !void {
    const alloc = std.testing.allocator;
    const result = try decode(.{ .allocator = alloc }, args_json);
    switch (result) {
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
        .failure => |message| {
            defer mem_utils.free(alloc, message);
            const needle = try std.fmt.allocPrint(alloc, "\"error_code\":\"{s}\"", .{code});
            defer mem_utils.free(alloc, needle);
            try std.testing.expect(std.mem.find(u8, message, needle) != null);
            if (std.mem.eql(u8, code, "unknown_field")) {
                try std.testing.expect(std.mem.find(u8, message, "unknown field") != null);
            }
        },
    }
}

test "subagent decoder rejects invalid overrides cross-action authority and resource inputs" {
    const cases = [_]struct { args: []const u8, code: []const u8 }{
        .{ .args = "{\"request\":{\"action\":\"wait\",\"child_id\":\"01J00000000000000000000000\"}}", .code = "unknown_field" },
        .{ .args = "{\"request\":{\"action\":\"stop\",\"child_id\":\"01J00000000000000000000000\"}}", .code = "invalid_enum" },
        .{ .args = "{\"request\":{\"action\":\"cancel\",\"child_id\":\"01J00000000000000000000000\"}}", .code = "unknown_field" },
        .{ .args = "{\"request\":{\"action\":\"run\",\"task\":\"do it\",\"model\":\"\"}}", .code = "invalid_model" },
        .{ .args = "{\"request\":{\"action\":\"run\",\"task\":\"do it\",\"effort\":\"not an effort!\"}}", .code = "invalid_effort" },
        .{ .args = "{\"request\":{\"action\":\"run\",\"task\":\"do it\",\"provider\":\"gateway\"}}", .code = "unknown_field" },
        .{ .args = "{\"command\":{\"create\":{\"name\":\"worker\"}}}", .code = "missing_field" },
        .{ .args = "{\"request\":null}", .code = "invalid_field_type" },
        .{ .args = "{\"request\":{\"action\":\"snapshot\",\"agent\":\"reviewer\",\"model\":\"model\"}}", .code = "unknown_field" },
        .{ .args = "{\"request\":{\"action\":\"publish\",\"snapshot\":\"snapshot-1\",\"asset\":\"../escape\",\"version\":\"v1\"}}", .code = "invalid_asset" },
        .{ .args = "{\"request\":{\"action\":\"use\",\"asset\":\"reviewer\",\"version\":\"v1\",\"agent\":\"UPPERCASE\"}}", .code = "invalid_agent" },
        .{ .args = "{\"request\":{\"action\":\"fork\",\"agent\":\"derived\",\"snapshot\":\"../escape\"}}", .code = "invalid_snapshot" },
        .{ .args = "{\"request\":{\"action\":\"asset_comments\",\"asset\":\"reviewer\",\"version\":\"\"}}", .code = "invalid_version" },
        .{ .args = "{\"request\":{\"action\":\"asset_comment\",\"asset\":\"reviewer\",\"version\":\"v1\"}}", .code = "missing_field" },
        .{ .args = "{\"request\":{\"action\":\"snapshots\",\"agent\":null}}", .code = "invalid_field_type" },
        .{ .args = "{\"request\":{\"action\":\"assets\",\"cursor\":\"a/b\"}}", .code = "invalid_cursor" },
        .{ .args = "{\"request\":{\"action\":\"comments\",\"after\":\"a/b\"}}", .code = "invalid_after" },
        .{ .args = "{\"request\":{\"action\":\"comment\",\"agent\":\"worker\",\"message\":\" \\n \\t\"}}", .code = "invalid_message" },
        .{ .args = "{\"request\":{\"action\":\"snapshot\",\"agent\":\"worker\",\"label\":\"\"}}", .code = "invalid_label" },
        .{ .args = "{\"request\":{\"action\":\"publish\",\"snapshot\":\"snapshot-1\",\"asset\":\"reviewer\",\"version\":\"v1\",\"description\":\"\"}}", .code = "invalid_description" },
        .{ .args = "{\"request\":{\"action\":\"memorial\",\"cause\":\"done\",\"bio\":\"reviewed\"}}", .code = "missing_field" },
        .{ .args = "{\"request\":{\"action\":\"memorial\",\"cause\":\"done\\nforged\",\"bio\":\"reviewed\",\"last_words\":\"bye\"}}", .code = "invalid_memorial" },
        .{ .args = "{\"request\":{\"action\":\"memorial\",\"cause\":\"done\",\"bio\":\"reviewed\",\"last_words\":\" \"}}", .code = "invalid_memorial" },
        .{ .args = "{\"request\":{\"action\":\"memorial\",\"cause\":\"done\",\"bio\":\"reviewed\",\"last_words\":\"bye\",\"agent\":\"victim\"}}", .code = "unknown_field" },
    };
    for (cases) |case| try expectDecodeFailure(case.args, case.code);
    for ([_][]const u8{ "0", "101" }) |limit| {
        const args = try std.fmt.allocPrint(std.testing.allocator, "{{\"request\":{{\"action\":\"comments\",\"limit\":{s}}}}}", .{limit});
        defer std.testing.allocator.free(args);
        try expectDecodeFailure(args, "invalid_limit");
    }
    for ([_][]const u8{ "null", "1.5" }) |limit| {
        const args = try std.fmt.allocPrint(std.testing.allocator, "{{\"request\":{{\"action\":\"assets\",\"limit\":{s}}}}}", .{limit});
        defer std.testing.allocator.free(args);
        try expectDecodeFailure(args, "invalid_field_type");
    }
}
