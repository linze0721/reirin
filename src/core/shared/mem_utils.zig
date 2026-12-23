const std = @import("std");

// Centralize generic free paths that Zig would otherwise duplicate at each
// error exit, reducing generated code to one call per cleanup site.

/// Drop-in replacement for `alloc.free(slice)`.
pub fn free(alloc: std.mem.Allocator, memory: anytype) void {
    const info = @typeInfo(@TypeOf(memory)).pointer;
    comptime std.debug.assert(info.size == .slice);
    const bytes: []u8 = @ptrCast(@constCast(std.mem.absorbSentinel(memory)));
    freeErased(
        alloc,
        bytes.ptr,
        bytes.len,
        .fromByteUnits(info.alignment orelse @alignOf(info.child)),
        @returnAddress(),
    );
}

/// Drop-in replacement for `list.deinit(alloc)` on an unmanaged array list.
pub fn deinitList(alloc: std.mem.Allocator, list: anytype) void {
    free(alloc, list.allocatedSlice());
    list.* = undefined;
}

/// Drop-in replacement for `alloc.dupe(u8, bytes)`, emitted once instead of
/// inlining the allocation and copy at every call site.
pub noinline fn dupe(alloc: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error![]u8 {
    return alloc.dupe(u8, bytes);
}

pub fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// Drop-in replacement for `arena.deinit()` at cleanup-heavy call sites.
pub noinline fn deinit_arena(arena: std.heap.ArenaAllocator) void {
    arena.deinit();
}

/// Drop-in replacement for `writer.deinit()` on an allocating writer.
pub noinline fn deinitWriter(writer: *std.Io.Writer.Allocating) void {
    writer.deinit();
}

noinline fn freeErased(
    alloc: std.mem.Allocator,
    ptr: [*]u8,
    len: usize,
    alignment: std.mem.Alignment,
    ret_addr: usize,
) void {
    if (len == 0) return;
    const bytes = ptr[0..len];
    @memset(bytes, undefined);
    alloc.rawFree(bytes, alignment, ret_addr);
}
