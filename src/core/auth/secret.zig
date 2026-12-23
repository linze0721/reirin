const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");

/// Overwrite an owned secret before returning its allocation to the allocator.
pub noinline fn zeroAndFree(alloc: std.mem.Allocator, value: []u8) void {
    if (value.len == 0) return;
    std.crypto.secureZero(u8, @volatileCast(value));
    mem_utils.free(alloc, value);
}
