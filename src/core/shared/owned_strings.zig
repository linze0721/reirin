const std = @import("std");
const mem_utils = @import("mem_utils.zig");

/// Frees each owned string and then the slice itself; empty slices are not freed.
pub fn freeStringSlice(alloc: std.mem.Allocator, values: [][]u8) void {
    for (values) |value| mem_utils.free(alloc, value);
    mem_utils.free(alloc, values);
}
