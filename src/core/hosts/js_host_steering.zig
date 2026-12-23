const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");

const Allocator = std.mem.Allocator;
const max_message_bytes: usize = 64 * 1024;
const max_messages: usize = 64;

extern "reirin" fn reirin_steering_take(output_ptr: [*]u8, output_cap: usize) i32;
extern "reirin" fn reirin_steering_close() void;

pub fn close() void {
    reirin_steering_close();
}

/// Drains host-owned libreirin steering text into allocator-owned messages.
pub fn takeAll(alloc: Allocator) ![][]u8 {
    const scratch = try alloc.alloc(u8, max_message_bytes);
    defer mem_utils.free(alloc, scratch);
    var messages: std.ArrayList([]u8) = .empty;
    errdefer {
        for (messages.items) |text| mem_utils.free(alloc, text);
        messages.deinit(alloc);
    }

    for (0..max_messages) |_| {
        const raw = reirin_steering_take(scratch.ptr, scratch.len);
        if (raw == 0) break;
        if (raw < 0) return error.HostSteeringFailed;
        const len: usize = @intCast(raw);
        if (len > scratch.len) return error.HostSteeringFailed;
        const owned = try mem_utils.dupe(alloc, scratch[0..len]);
        errdefer mem_utils.free(alloc, owned);
        try messages.append(alloc, owned);
    }
    if (messages.items.len == 0) {
        messages.deinit(alloc);
        return &.{};
    }
    return messages.toOwnedSlice(alloc);
}
