//! Windows CommandLineToArgvW-compatible argument quoting.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Appends one argument, including its quotes.
pub fn append(alloc: Allocator, out: *std.ArrayList(u8), arg: []const u8) !void {
    try out.append(alloc, '"');
    var slashes: usize = 0;
    for (arg) |c| {
        if (c == '\\') {
            slashes += 1;
            continue;
        }
        try out.appendNTimes(alloc, '\\', slashes * (if (c == '"') @as(usize, 2) else 1) + @intFromBool(c == '"'));
        slashes = 0;
        try out.append(alloc, c);
    }
    try out.appendNTimes(alloc, '\\', slashes * 2);
    try out.append(alloc, '"');
}
