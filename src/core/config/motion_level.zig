const std = @import("std");
const choice_enum = @import("choice_enum.zig");

/// How much the live terminal UI animates; profile-owned and `full` when unset.
pub const MotionLevel = enum {
    off,
    subtle,
    full,

    const choice = choice_enum.Choice(MotionLevel);
    pub const names = choice.names;
    pub const parse = choice.parse;
    pub const id = choice.id;

    /// Accepts only the canonical ids as JSON strings.
    pub fn fromJson(value: std.json.Value) ?MotionLevel {
        return switch (value) {
            .string => |raw| parse(raw),
            else => null,
        };
    }

    /// Settings cycle order: off → subtle → full → off.
    pub fn next(self: MotionLevel) MotionLevel {
        return @enumFromInt((@as(usize, @intFromEnum(self)) + 1) % names.len);
    }
};

/// Live level: the saved setting, or `full` when unset.
pub fn effective(setting: ?MotionLevel) MotionLevel {
    return setting orelse .full;
}

test "motion level json accepts canonical ids only" {
    try std.testing.expectEqual(MotionLevel.off, MotionLevel.fromJson(.{ .string = "off" }).?);
    try std.testing.expectEqual(MotionLevel.subtle, MotionLevel.fromJson(.{ .string = "subtle" }).?);
    try std.testing.expectEqual(MotionLevel.full, MotionLevel.fromJson(.{ .string = "full" }).?);
    try std.testing.expect(MotionLevel.fromJson(.{ .bool = true }) == null);
    try std.testing.expect(MotionLevel.fromJson(.{ .bool = false }) == null);
    try std.testing.expect(MotionLevel.fromJson(.{ .string = "fast" }) == null);
    try std.testing.expect(MotionLevel.fromJson(.{ .string = "Full" }) == null);
    try std.testing.expect(MotionLevel.fromJson(.{ .integer = 1 }) == null);
    try std.testing.expect(MotionLevel.fromJson(.null) == null);
}

test "the saved motion level is effective and unset means full" {
    try std.testing.expectEqual(MotionLevel.full, effective(null));
    for (std.enums.values(MotionLevel)) |level| {
        try std.testing.expectEqual(level, effective(level));
    }
}
