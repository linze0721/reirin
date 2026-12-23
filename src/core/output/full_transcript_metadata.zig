const std = @import("std");
const io_mod = @import("../shared/io.zig");

pub const Date = struct {
    year: u16,
    yday: u16,
};

const Time = struct {
    bytes: []const u8,
    date: Date,
};

/// Formats provenance, never the current clock. Unknown and unsupported times
/// stay absent. The first time has no date; only a date change adds one.
pub fn formatTime(buf: []u8, timestamp_ms: ?i64, previous_date: ?Date) ?Time {
    const timestamp = timestamp_ms orelse return null;
    if (timestamp <= 0) return null;
    const local = io_mod.localClock(timestamp) orelse return null;
    const date = Date{ .year = local.year, .yday = local.yday };
    const second: u8 = @intCast(@mod(@divFloor(timestamp, 1000), 60));
    const changed = if (previous_date) |previous|
        previous.year != date.year or previous.yday != date.yday
    else
        false;
    const bytes = if (changed) blk: {
        const leap = local.year % 4 == 0 and (local.year % 100 != 0 or local.year % 400 == 0);
        const month_lengths = [_]u16{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        var day = local.yday;
        var month: usize = 0;
        while (month < month_lengths.len - 1 and day >= month_lengths[month]) : (month += 1) day -= month_lengths[month];
        break :blk std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{ local.year, month + 1, day + 1, local.minutes / 60, local.minutes % 60, second }) catch return null;
    } else std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ local.minutes / 60, local.minutes % 60, second }) catch return null;
    return .{ .bytes = bytes, .date = date };
}
