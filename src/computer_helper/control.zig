const std = @import("std");

/// Request-local cancellation and monotonic deadline, shared with the backend.
pub const Control = struct {
    io: std.Io,
    cancel: *std.atomic.Value(bool),
    deadline: std.Io.Timestamp,
    /// Stop observation work before the wire deadline, leaving time to filter,
    /// encode and deliver a partial response. Cancellation remains shared.
    pub fn observation(self: *const Control, budget_ms: u32) Control {
        const now = std.Io.Timestamp.now(self.io, .awake);
        const remaining = @max(0, self.deadline.nanoseconds - now.nanoseconds);
        const reserve = @min(@divTrunc(remaining, 4), 2 * std.time.ns_per_s);
        return .{
            .io = self.io,
            .cancel = self.cancel,
            .deadline = .{ .nanoseconds = @min(self.deadline.nanoseconds - reserve, now.nanoseconds + @as(i96, budget_ms) * std.time.ns_per_ms) },
        };
    }

    pub fn check(self: *const Control) error{ Cancelled, Timeout }!void {
        if (self.cancel.load(.acquire)) return error.Cancelled;
        if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= self.deadline.nanoseconds)
            return error.Timeout;
    }

    pub fn sleep(self: *const Control, ms: u32) !void {
        const until = std.Io.Timestamp.now(self.io, .awake).addDuration(.fromMilliseconds(ms));
        while (true) {
            try self.check();
            const now = std.Io.Timestamp.now(self.io, .awake);
            if (now.nanoseconds >= until.nanoseconds) return;
            const remaining = until.nanoseconds - now.nanoseconds;
            try std.Io.sleep(self.io, .{ .nanoseconds = @min(remaining, 10 * std.time.ns_per_ms) }, .awake);
        }
    }
};

const TestClock = struct {
    fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
        return .fromNanoseconds(10 * std.time.ns_per_s);
    }
};

test "computer helper control cancellation and deadline" {
    var vtable = std.testing.io.vtable.*;
    vtable.now = TestClock.now;
    var cancel: std.atomic.Value(bool) = .init(true);
    var control: Control = .{
        .io = .{ .userdata = null, .vtable = &vtable },
        .cancel = &cancel,
        .deadline = TestClock.now(null, .awake).addDuration(.fromSeconds(1)),
    };
    try std.testing.expectError(error.Cancelled, control.check());
    cancel.store(false, .release);
    control.deadline = .{ .nanoseconds = 0 };
    try std.testing.expectError(error.Timeout, control.check());
}

test "computer observation work reserves response margin within the request deadline" {
    var vtable = std.testing.io.vtable.*;
    vtable.now = TestClock.now;
    var cancel: std.atomic.Value(bool) = .init(false);
    const now = TestClock.now(null, .awake);
    const cases = [_]struct { remaining_ms: i64, budget_ms: u32, work_ms: i64 }{
        .{ .remaining_ms = 30_000, .budget_ms = 8_000, .work_ms = 8_000 },
        .{ .remaining_ms = 1_000, .budget_ms = 8_000, .work_ms = 750 },
        .{ .remaining_ms = 4, .budget_ms = 100, .work_ms = 3 },
        .{ .remaining_ms = 1_000, .budget_ms = 1, .work_ms = 1 },
        .{ .remaining_ms = 0, .budget_ms = 100, .work_ms = 0 },
        .{ .remaining_ms = -1, .budget_ms = 100, .work_ms = -1 },
    };
    for (cases) |case| {
        const control: Control = .{
            .io = .{ .userdata = null, .vtable = &vtable },
            .cancel = &cancel,
            .deadline = now.addDuration(.fromMilliseconds(case.remaining_ms)),
        };
        const bounded = control.observation(case.budget_ms);
        try std.testing.expectEqual(now.addDuration(.fromMilliseconds(case.work_ms)), bounded.deadline);
        if (case.work_ms <= 0) try std.testing.expectError(error.Timeout, bounded.check());
        cancel.store(true, .release);
        try std.testing.expectError(error.Cancelled, bounded.check());
        cancel.store(false, .release);
    }
}
