const std = @import("std");

/// Shared with the TUI's structured command-output retention budget.
pub const max_bytes: usize = 1024 * 1024;

/// Appends borrowed, non-aliasing UTF-8 source, retaining its newest bounded
/// suffix. Returns the exact number of bytes removed from the joined prefix.
pub fn append(alloc: std.mem.Allocator, buffer: *std.ArrayList(u8), delta: []const u8) !usize {
    const total = std.math.add(usize, buffer.items.len, delta.len) catch return error.OutOfMemory;
    if (delta.len >= max_bytes) {
        const start = tailStart(delta, max_bytes);
        const removed = buffer.items.len + start;
        try buffer.ensureTotalCapacityPrecise(alloc, delta.len - start);
        buffer.clearRetainingCapacity();
        buffer.appendSliceAssumeCapacity(delta[start..]);
        return removed;
    }
    var removed = total -| max_bytes;
    while (removed < buffer.items.len and continuation(buffer.items[removed])) removed += 1;
    const retained = buffer.items.len - removed;
    try buffer.ensureTotalCapacityPrecise(alloc, retained + delta.len);
    if (removed > 0) std.mem.copyForwards(u8, buffer.items[0..retained], buffer.items[removed..]);
    buffer.items.len = retained;
    buffer.appendSliceAssumeCapacity(delta);
    return removed;
}

/// Removes at least the requested prefix, advancing to the next UTF-8 boundary.
/// The existing allocation stays owned by the buffer for subsequent appends.
pub fn discardPrefix(buffer: *std.ArrayList(u8), minimum: usize) usize {
    const removed = tailStart(buffer.items, buffer.items.len -| minimum);
    const retained = buffer.items.len - removed;
    if (removed > 0) std.mem.copyForwards(u8, buffer.items[0..retained], buffer.items[removed..]);
    buffer.items.len = retained;
    return removed;
}

fn tailStart(bytes: []const u8, limit: usize) usize {
    var start = bytes.len -| limit;
    while (start < bytes.len and continuation(bytes[start])) start += 1;
    return start;
}

fn continuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}
