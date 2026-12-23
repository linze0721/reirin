const std = @import("std");
const mem_utils = @import("mem_utils.zig");

pub fn freeStringList(alloc: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |item| mem_utils.free(alloc, item);
    list.deinit(alloc);
}

/// Reports whether `needle` equals any entry of `items`.
pub fn containsString(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}
