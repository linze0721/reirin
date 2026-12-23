const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");

const continuation_prefix = "Continue the turn. reirin hook context:\n";

pub fn buildContinuationMessage(
    alloc: std.mem.Allocator,
    context: []const u8,
) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "{s}{s}",
        .{ continuation_prefix, context },
    );
}

pub fn joinVisibleSegments(
    alloc: std.mem.Allocator,
    first: ?[]const u8,
    second: ?[]const u8,
) std.mem.Allocator.Error![]u8 {
    const earlier = first orelse "";
    const later = second orelse "";
    if (earlier.len == 0) return mem_utils.dupe(alloc, later);
    if (later.len == 0) return mem_utils.dupe(alloc, earlier);
    return std.fmt.allocPrint(alloc, "{s}\n{s}", .{ earlier, later });
}
