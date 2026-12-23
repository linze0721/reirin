const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");

const Allocator = std.mem.Allocator;

pub const Input = struct {
    /// Borrowed canonical arguments, valid until synchronous dispatch returns.
    args_json: []const u8,
};

pub fn decode(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    const input = try ctx.allocator.create(Input);
    input.* = .{ .args_json = args_json };
    return .{ .input = .{ .ptr = input, .deinit_fn = deinitInput } };
}

fn deinitInput(ptr: *anyopaque, alloc: Allocator) void {
    alloc.destroy(@as(*Input, @ptrCast(@alignCast(ptr))));
}

pub fn call(
    ctx: tool_dispatch.DispatchContext,
    input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (ctx.tool_call_mode != .code) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "ask_model is available only in code tool-call mode.") };
    }
    const provider = ctx.ask_model_provider orelse {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "ask_model is unavailable in this runtime.") };
    };
    return provider.execute(ctx, input);
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}
