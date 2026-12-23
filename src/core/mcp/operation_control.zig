const std = @import("std");
const atomic_value = @import("atomic_value.zig");
const io_mod = @import("../shared/io.zig");

pub fn monotonicMillis(io: std.Io) u64 {
    const now = std.Io.Clock.Timestamp.now(io, .awake);
    if (now.raw.nanoseconds <= 0) return 0;
    const milliseconds = @divFloor(now.raw.nanoseconds, std.time.ns_per_ms);
    return std.math.cast(u64, milliseconds) orelse std.math.maxInt(u64);
}

const CancellationState = enum {
    active,
    caller_cancelled,
    runtime_retired,
    caller_cancelled_and_runtime_retired,

    pub fn cancelled(self: CancellationState) bool {
        return self != .active;
    }
};

fn cancellationState(
    caller_cancelled: bool,
    runtime_retired: bool,
) CancellationState {
    if (caller_cancelled and runtime_retired) {
        return .caller_cancelled_and_runtime_retired;
    }
    if (caller_cancelled) return .caller_cancelled;
    if (runtime_retired) return .runtime_retired;
    return .active;
}

pub const CancellationSources = struct {
    caller: ?*const std.atomic.Value(bool) = null,
    runtime: ?*const std.atomic.Value(bool) = null,

    pub fn state(self: CancellationSources) CancellationState {
        return cancellationState(
            if (self.caller) |flag| flag.load(.acquire) else false,
            if (self.runtime) |flag| flag.load(.acquire) else false,
        );
    }

    pub fn cancelled(self: CancellationSources) bool {
        return self.state().cancelled();
    }
};

pub fn waitForCancellation(cancellation: CancellationSources) anyerror!void {
    while (!cancellation.cancelled()) {
        try io_mod.getIo().sleep(.fromMilliseconds(5), .awake);
    }
}

pub fn waitForDeadline(deadline: std.Io.Clock.Timestamp) anyerror!void {
    try deadline.wait(io_mod.getIo());
}

pub fn deadlineExpired(io: std.Io, deadline: std.Io.Clock.Timestamp) bool {
    const now = std.Io.Clock.Timestamp.now(io, .awake);
    return !std.Io.Clock.Timestamp.compare(now, .lt, deadline);
}

pub const DeadlineGate = struct {
    deadline_ms: atomic_value.Value(i64),

    pub fn init(deadline_ms: i64) DeadlineGate {
        return .{ .deadline_ms = .init(deadline_ms) };
    }

    pub fn pauseUntil(self: *DeadlineGate, deadline_ms: i64) void {
        self.deadline_ms.store(deadline_ms, .release);
    }

    pub fn resumeAt(self: *DeadlineGate, now_ms: i64, timeout_ms: u32) void {
        self.deadline_ms.store(resumedDeadlineMs(now_ms, timeout_ms), .release);
    }

    pub fn expired(self: *const DeadlineGate, now_ms: i64) bool {
        return now_ms >= self.deadline_ms.load(.acquire);
    }

    pub fn currentDeadlineMs(self: *const DeadlineGate) i64 {
        return self.deadline_ms.load(.acquire);
    }
};

fn resumedDeadlineMs(now_ms: i64, timeout_ms: u32) i64 {
    return std.math.add(i64, now_ms, timeout_ms) catch std.math.maxInt(i64);
}

pub fn timestampMillis(timestamp: std.Io.Clock.Timestamp) i64 {
    const milliseconds = @divFloor(timestamp.raw.nanoseconds, std.time.ns_per_ms);
    return std.math.cast(i64, milliseconds) orelse if (milliseconds < 0) std.math.minInt(i64) else std.math.maxInt(i64);
}

pub fn awakeMillis(io: std.Io) i64 {
    return timestampMillis(std.Io.Clock.Timestamp.now(io, .awake));
}

pub fn elicitationDeadline(io: std.Io) std.Io.Clock.Timestamp {
    return std.Io.Clock.Timestamp.fromNow(io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(@import("mcp_contract.zig").default_elicitation_timeout_ms),
    });
}
