const std = @import("std");

const default_grace_ms: i64 = 60_000;

/// A positive test override is bounded to the minimum supported grace.
pub fn idleGraceWithTestOverride(override_ms: ?i64) i64 {
    const milliseconds = override_ms orelse return default_grace_ms;
    return if (milliseconds > 0) @max(100, milliseconds) else default_grace_ms;
}

pub const Conditions = struct {
    connections: usize = 0,
    turns: usize = 0,
    background: usize = 0,
    interactions: usize = 0,
    retained_work: bool = false,
    remote_reachability: bool = false,
    autostart: bool = false,
};

/// A daemon retires only after a continuously unoccupied grace interval. The
/// caller supplies the clock and keep-alive conditions; no I/O is hidden.
pub const IdleRetirement = struct {
    idle_since_ms: ?i64 = null,
    grace_ms: i64 = default_grace_ms,

    pub fn observe(self: *IdleRetirement, now_ms: i64, conditions: Conditions) bool {
        if (conditions.connections != 0 or conditions.turns != 0 or
            conditions.background != 0 or conditions.interactions != 0 or
            conditions.retained_work or conditions.remote_reachability or conditions.autostart)
        {
            self.idle_since_ms = null;
            return false;
        }
        const since = self.idle_since_ms orelse {
            self.idle_since_ms = now_ms;
            return false;
        };
        if (now_ms < since) {
            self.idle_since_ms = now_ms;
            return false;
        }
        return now_ms -| since >= self.grace_ms;
    }
};

test "idle retirement requires a complete quiet minute" {
    var retirement: IdleRetirement = .{};
    try std.testing.expect(!retirement.observe(1_000, .{}));
    try std.testing.expect(!retirement.observe(60_999, .{}));
    try std.testing.expect(retirement.observe(61_000, .{}));
    try std.testing.expect(retirement.observe(61_001, .{}));
}

test "every daemon keep-alive restarts the quiet interval" {
    const blockers = [_]Conditions{
        .{ .connections = 1 },
        .{ .turns = 1 },
        .{ .background = 1 },
        .{ .interactions = 1 },
        .{ .retained_work = true },
        .{ .remote_reachability = true },
        .{ .autostart = true },
    };
    for (blockers) |conditions| {
        var retirement: IdleRetirement = .{};
        try std.testing.expect(!retirement.observe(0, .{}));
        try std.testing.expect(!retirement.observe(59_999, conditions));
        try std.testing.expect(!retirement.observe(120_000, conditions));
        try std.testing.expect(!retirement.observe(180_000, .{}));
        try std.testing.expect(!retirement.observe(239_999, .{}));
        try std.testing.expect(retirement.observe(240_000, .{}));
        try std.testing.expect(!retirement.observe(240_001, conditions));
        try std.testing.expect(!retirement.observe(300_001, .{}));
    }
}

test "idle retirement restarts on clock rollback without overflow" {
    var retirement: IdleRetirement = .{};
    try std.testing.expect(!retirement.observe(100_000, .{}));
    try std.testing.expect(!retirement.observe(90_000, .{}));
    try std.testing.expect(!retirement.observe(149_999, .{}));
    try std.testing.expect(retirement.observe(150_000, .{}));

    retirement = .{};
    try std.testing.expect(!retirement.observe(std.math.minInt(i64), .{}));
    try std.testing.expect(retirement.observe(std.math.maxInt(i64), .{}));
}

test "idle grace defaults for absent and nonpositive test overrides" {
    for ([_]?i64{ null, 0, -1 }) |override_ms| {
        try std.testing.expectEqual(@as(i64, 60_000), idleGraceWithTestOverride(override_ms));
    }
}

test "idle grace test override clamps only the minimum" {
    try std.testing.expectEqual(@as(i64, 100), idleGraceWithTestOverride(1));
    try std.testing.expectEqual(@as(i64, 101), idleGraceWithTestOverride(101));
    try std.testing.expectEqual(std.math.maxInt(i64), idleGraceWithTestOverride(std.math.maxInt(i64)));
}

test "idle retirement honors a startup grace override and still resets for activity" {
    var retirement: IdleRetirement = .{ .grace_ms = idleGraceWithTestOverride(250) };
    try std.testing.expect(!retirement.observe(1_000, .{}));
    try std.testing.expect(!retirement.observe(1_249, .{}));
    try std.testing.expect(retirement.observe(1_250, .{}));
    try std.testing.expect(!retirement.observe(1_251, .{ .turns = 1 }));
    try std.testing.expect(!retirement.observe(1_500, .{}));
    try std.testing.expect(!retirement.observe(1_749, .{}));
    try std.testing.expect(retirement.observe(1_750, .{}));
}
