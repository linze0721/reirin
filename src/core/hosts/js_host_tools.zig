const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const tool_content = @import("../tooling/tool_content.zig");
const image_data = @import("../images/image_data.zig");

const Allocator = std.mem.Allocator;
const bridge_max_result_bytes: usize = 64 * 1024;

extern "reirin" fn reirin_host_tool_call(
    name_ptr: [*]const u8,
    name_len: usize,
    arguments_ptr: [*]const u8,
    arguments_len: usize,
    output_ptr: [*]u8,
    output_cap: usize,
    status_ptr: *u8,
) i32;

extern "reirin" fn reirin_host_tool_result_read(offset: usize, ptr: [*]u8, cap: usize) i32;
extern "reirin" fn reirin_host_tool_result_release() void;

var provider_context: u8 = 0;

pub fn provider() tool_dispatch.HostToolProvider {
    return .{
        .context = @ptrCast(&provider_context),
        .call_fn = call,
    };
}

fn call(
    _: *anyopaque,
    alloc: Allocator,
    name: []const u8,
    arguments_json: []const u8,
    max_result_bytes: usize,
    cancel_flag: ?*std.atomic.Value(bool),
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
    const cap = @min(max_result_bytes, bridge_max_result_bytes);
    if (cap == 0) return .{ .failure = try mem_utils.dupe(alloc, "Host tool result limit is zero") };
    const output = try alloc.alloc(u8, cap);
    defer mem_utils.free(alloc, output);
    var status: u8 = 0;
    const raw = reirin_host_tool_call(
        name.ptr,
        name.len,
        arguments_json.ptr,
        arguments_json.len,
        output.ptr,
        output.len,
        &status,
    );
    if (raw == -2) {
        if (cancel_flag) |flag| flag.store(true, .seq_cst);
        return error.Cancelled;
    }
    if (raw < 0) {
        return .{ .failure = try mem_utils.dupe(alloc, switch (raw) {
            -3 => "Host tool result exceeded the configured limit",
            else => "Host tool failed",
        }) };
    }
    defer reirin_host_tool_result_release();
    const len: usize = @intCast(raw);
    if (status == 2 or status == 3) {
        if (len > image_data.max_result_frame_bytes) return .{ .failure = try mem_utils.dupe(alloc, "Host image result exceeded its frame limit") };
        const encoded = if (len <= output.len) output[0..len] else read: {
            const collected = try alloc.alloc(u8, len);
            errdefer mem_utils.free(alloc, collected);
            var offset: usize = 0;
            while (offset < len) {
                if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
                const count = reirin_host_tool_result_read(offset, collected[offset..].ptr, @min(64 * 1024, len - offset));
                if (count <= 0 or @as(usize, @intCast(count)) > len - offset) {
                    const failure = try mem_utils.dupe(alloc, "Host image result transfer failed");
                    mem_utils.free(alloc, collected);
                    return .{ .failure = failure };
                }
                offset += @intCast(count);
            }
            break :read collected;
        };
        defer if (len > output.len) mem_utils.free(alloc, encoded);
        return tool_content.parseRichResult(alloc, encoded, max_result_bytes, status == 3);
    }
    if (len > output.len or status > 1) {
        return .{ .failure = try mem_utils.dupe(alloc, "Host tool returned an invalid result") };
    }
    const owned = try mem_utils.dupe(alloc, output[0..len]);
    return if (status == 1) .{ .failure = owned } else .{ .success = owned };
}
