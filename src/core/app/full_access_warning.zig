//! Client-local warning visibility clock; persistence belongs to the host.
const std = @import("std");
const io_mod = @import("../shared/io.zig");

pub const visible_ms: i64 = 4000;

pub fn monotonicMillis() i64 {
    const timestamp = std.Io.Clock.awake.now(io_mod.getIo());
    return @intCast(@divFloor(timestamp.nanoseconds, 1_000_000));
}

pub const Warning = struct {
    active: bool = false,
    remaining_visible_ms: i64 = visible_ms,
    visible_since_ms: ?i64 = null,

    pub fn arm(self: *Warning) void {
        self.* = .{ .active = true };
    }

    pub fn clear(self: *Warning) void {
        self.* = .{};
    }

    pub fn frameCommitted(self: *Warning, now_ms: i64, included: bool) void {
        if (!self.active) return;
        if (included) {
            if (self.visible_since_ms == null) self.visible_since_ms = now_ms;
            return;
        }
        self.pause(now_ms);
    }

    pub fn tick(self: *Warning, now_ms: i64) bool {
        if (!self.active) return false;
        const started = self.visible_since_ms orelse return false;
        const elapsed = @max(@as(i64, 0), now_ms - started);
        if (elapsed < self.remaining_visible_ms) return false;
        self.active = false;
        self.remaining_visible_ms = 0;
        self.visible_since_ms = null;
        return true;
    }

    /// Monotonic ms at which `tick` expires the warning; null while it is
    /// inactive or not yet counted as visible.
    pub fn expiryDeadlineMs(self: Warning) ?i64 {
        if (!self.active) return null;
        const started = self.visible_since_ms orelse return null;
        return started + self.remaining_visible_ms;
    }

    fn pause(self: *Warning, now_ms: i64) void {
        const started = self.visible_since_ms orelse return;
        const elapsed = @max(@as(i64, 0), now_ms - started);
        self.remaining_visible_ms = @max(@as(i64, 0), self.remaining_visible_ms - elapsed);
        self.visible_since_ms = null;
        if (self.remaining_visible_ms == 0) self.active = false;
    }
};
test "full access warning counts only committed visible intervals" {
    var warning = Warning{};
    try std.testing.expectEqual(@as(?i64, null), warning.expiryDeadlineMs());
    warning.arm();
    try std.testing.expectEqual(@as(?i64, null), warning.expiryDeadlineMs());

    warning.frameCommitted(100, true);
    try std.testing.expectEqual(@as(?i64, 4100), warning.expiryDeadlineMs());
    warning.frameCommitted(1100, false);
    try std.testing.expectEqual(@as(i64, 3000), warning.remaining_visible_ms);
    try std.testing.expectEqual(@as(?i64, null), warning.expiryDeadlineMs());
    try std.testing.expect(!warning.tick(10_000));

    warning.frameCommitted(12_000, true);
    try std.testing.expectEqual(@as(?i64, 15_000), warning.expiryDeadlineMs());
    try std.testing.expect(!warning.tick(14_999));
    try std.testing.expect(warning.tick(15_000));
    try std.testing.expectEqual(@as(?i64, null), warning.expiryDeadlineMs());
}
