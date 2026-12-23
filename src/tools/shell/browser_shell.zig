const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const js_host_workspace = @import("../../core/hosts/js_host_workspace.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");

const Allocator = std.mem.Allocator;

const Input = struct {
    command: []u8,

    fn deinit(self: *Input, alloc: Allocator) void {
        mem_utils.free(alloc, self.command);
        alloc.destroy(self);
    }
};

pub fn decode(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failure(ctx.allocator, "browser shell arguments must be valid JSON"),
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return failure(ctx.allocator, "browser shell arguments must be an object");
    }
    const action = parsed.value.object.get("action") orelse {
        return failure(ctx.allocator, "browser shell requires string field action");
    };
    if (action != .string or !std.mem.eql(u8, action.string, "run")) {
        return failure(ctx.allocator, "browser shell action must be run");
    }
    const command = parsed.value.object.get("command") orelse {
        return failure(ctx.allocator, "browser shell requires string field command");
    };
    if (command != .string) {
        return failure(ctx.allocator, "browser shell field command must be a string");
    }
    if (parsed.value.object.count() != 2) {
        return failure(ctx.allocator, "browser shell accepts only action and command");
    }
    if (command.string.len > js_host_workspace.max_command_bytes) {
        return failure(ctx.allocator, "browser shell field command exceeds 65536 bytes");
    }
    const input = try ctx.allocator.create(Input);
    errdefer ctx.allocator.destroy(input);
    input.* = .{ .command = try mem_utils.dupe(ctx.allocator, command.string) };
    return .{ .input = .{
        .ptr = input,
        .deinit_fn = inputDeinit,
    } };
}

fn inputDeinit(raw: *anyopaque, alloc: Allocator) void {
    const input: *Input = @ptrCast(@alignCast(raw));
    input.deinit(alloc);
}

pub fn call(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const backend = ctx.run_command_backend orelse return .{
        .failure = try mem_utils.dupe(ctx.allocator, "browser shell backend is unavailable"),
    };
    return backend.execute(ctx, .{
        .command = erased.as(Input).command,
        .resolved_cwd = ctx.workspace_root,
        .environment = .workspace_clean,
        .timeout_ms = js_host_workspace.max_timeout_ms,
    });
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    return false;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn failure(alloc: Allocator, message: []const u8) Allocator.Error!tool_dispatch.DecodeResult {
    return .{ .failure = try mem_utils.dupe(alloc, message) };
}

test "browser shell accepts only run input within the command byte limit" {
    const alloc = std.testing.allocator;
    const ctx = tool_dispatch.DispatchContext{ .allocator = alloc };
    const accepted = try decode(ctx, "{\"action\":\"run\",\"command\":\"pwd\"}");
    switch (accepted) {
        .failure => |body| {
            defer alloc.free(body);
            return error.TestUnexpectedResult;
        },
        .input => |input| {
            defer input.deinit(alloc);
            try std.testing.expectEqualStrings("pwd", input.as(Input).command);
        },
    }
    const rejected = try decode(ctx, "{\"action\":\"wait\",\"session_id\":\"x\"}");
    switch (rejected) {
        .failure => |body| alloc.free(body),
        .input => |input| {
            input.deinit(alloc);
            return error.TestUnexpectedResult;
        },
    }

    const command = try alloc.alloc(u8, js_host_workspace.max_command_bytes + 1);
    defer alloc.free(command);
    @memset(command, 'x');
    for ([_]usize{ js_host_workspace.max_command_bytes, js_host_workspace.max_command_bytes + 1 }) |length| {
        const args = try std.json.Stringify.valueAlloc(alloc, .{
            .action = "run",
            .command = command[0..length],
        }, .{});
        defer alloc.free(args);
        const decoded = try decode(ctx, args);
        if (length == js_host_workspace.max_command_bytes) {
            const input = switch (decoded) {
                .input => |input| input,
                .failure => |body| {
                    alloc.free(body);
                    return error.TestUnexpectedResult;
                },
            };
            defer input.deinit(alloc);
            try std.testing.expectEqualStrings(command[0..length], input.as(Input).command);
        } else {
            switch (decoded) {
                .input => |input| {
                    input.deinit(alloc);
                    return error.TestUnexpectedResult;
                },
                .failure => |body| alloc.free(body),
            }
        }
    }
}
