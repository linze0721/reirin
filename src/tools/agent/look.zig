const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const look_contracts = @import("../../core/agent/runtime/look_contracts.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");

pub const Input = look_contracts.LookRequest;

pub fn decode(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const request = look_contracts.parse_look_request(ctx.allocator, args_json) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try std.fmt.allocPrint(
            ctx.allocator,
            "vision arguments are invalid: {s}",
            .{@errorName(err)},
        ) },
    };
    errdefer request.deinit(ctx.allocator);

    const input = try ctx.allocator.create(Input);
    input.* = request;
    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

pub fn call(
    ctx: tool_dispatch.DispatchContext,
    input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const provider = ctx.look_provider orelse {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "look is unavailable in this runtime.") };
    };
    return provider.execute(ctx, input);
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}
