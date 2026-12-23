const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_result_errors = @import("tool_result_errors.zig");
const telemetry = @import("../telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;

const SelectInput = struct {
    name: []u8,

    fn deinit(self: *SelectInput, alloc: Allocator) void {
        mem_utils.free(alloc, self.name);
    }
};

pub fn decodeSelect(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "Invalid mcp_select_tool arguments.") };
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "Invalid mcp_select_tool arguments.") };
    }
    const name_value = parsed.value.object.get("name") orelse {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "mcp_select_tool requires an exact dynamic tool name.") };
    };
    if (name_value != .string) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "mcp_select_tool requires an exact dynamic tool name.") };
    }

    const name = try mem_utils.dupe(ctx.allocator, name_value.string);
    errdefer mem_utils.free(ctx.allocator, name);
    const input = try ctx.allocator.create(SelectInput);
    input.* = .{ .name = name };
    return .{ .input = .{ .ptr = input, .deinit_fn = selectInputDeinit } };
}

pub fn callSelect(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(SelectInput);
    return selectByName(ctx, input.name);
}

pub fn selectByName(
    ctx: tool_dispatch.DispatchContext,
    name: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const runtime_context = ctx.mcp_ctx orelse return semanticFailure(
        ctx,
        "No MCP runtime is available.",
    );
    const tool_schema = ctx.mcp_tool_schema orelse return semanticFailure(
        ctx,
        "No MCP runtime is available.",
    );
    const schema_result = (tool_schema(
        runtime_context,
        ctx.allocator,
        name,
        ctx.mcp_permission_rules,
        ctx.context_limits,
        ctx.mcp_access,
        ctx.cancel_flag,
        ctx.telemetry_ctx,
    ) catch |err| {
        telemetry.log(.err, "mcp", ctx.telemetry_ctx, "MCP tool selection failed err={s}", .{@errorName(err)});
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Cancelled) return error.Cancelled;
        return .{ .failure = try tool_result_errors.formatToolExecutionErrorJson(
            ctx.allocator,
            "find_tool",
            err,
        ) };
    }) orelse {
        return .{ .failure = try std.fmt.allocPrint(
            ctx.allocator,
            "Dynamic MCP tool not found or not allowed: {s}",
            .{name},
        ) };
    };
    switch (schema_result) {
        .rejected => |payload| {
            if (payload.notice) |notice| {
                defer mem_utils.free(ctx.allocator, notice);
                try tool_dispatch.reportContextNotice(ctx, notice);
            }
            return .{ .failure = payload.model_output };
        },
        .selected => |payload| {
            defer mem_utils.free(ctx.allocator, payload.model_output);
            defer if (payload.notice) |notice| mem_utils.free(ctx.allocator, notice);
            if (payload.notice) |notice| try tool_dispatch.reportContextNotice(ctx, notice);
            try tool_dispatch.reportSelectedDynamicTool(ctx, name, payload.model_output, payload.mcp_binding);
        },
    }
    var success: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer mem_utils.deinitWriter(&success);
    success.writer.writeAll("Selected dynamic MCP tool `") catch return error.OutOfMemory;
    model_context_encoding.writeScalar(&success.writer, name) catch return error.OutOfMemory;
    success.writer.writeAll("`. Its executable schema will be available on the next model step; call `") catch return error.OutOfMemory;
    model_context_encoding.writeScalar(&success.writer, name) catch return error.OutOfMemory;
    success.writer.writeAll("` with arguments matching the selected schema.") catch return error.OutOfMemory;
    return .{ .success = success.toOwnedSlice() catch return error.OutOfMemory };
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return true;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn selectInputDeinit(ptr: *anyopaque, alloc: Allocator) void {
    const input: *SelectInput = @ptrCast(@alignCast(ptr));
    input.deinit(alloc);
    alloc.destroy(input);
}

fn semanticFailure(
    ctx: tool_dispatch.DispatchContext,
    message: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return .{ .failure = try mem_utils.dupe(ctx.allocator, message) };
}
