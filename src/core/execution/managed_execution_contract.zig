const std = @import("std");
const command_contract = @import("command_contract.zig");

/// Retention policy for managed executions. Only executions whose process is
/// still running (state not terminal) hold one of `max_live_entries` slots;
/// admission fails with `ExecutionCapacityExceeded` only when that many are
/// genuinely running. A published execution that finished before its final
/// output was read keeps its output, replay handle, and delivery reservation
/// semantics as an unread result, but holds no live slot. At most
/// `max_unread_results` unread results are kept: when a new execution is
/// admitted, the results that finished earliest are evicted first, so the
/// newest unread results stay readable and admission never waits on unread
/// output. Reading an evicted id reports `ExecutionOutputExpired` for the
/// last `max_expired_ids` evictions. Fully delivered results remain as
/// authority-free tombstones, at most `max_tombstones`, oldest evicted first.
pub const max_live_entries: usize = 64;
pub const max_unread_results: usize = 64;
pub const max_tombstones: usize = 32;
pub const max_expired_ids: usize = 256;
pub const default_yield_time_ms: u32 = 30_000;
pub const max_yield_time_ms: u32 = 300_000;
pub const default_wait_ceiling_ms: u32 = 5_000;
pub const max_wait_ceiling_ms: u32 = 300_000;
pub const max_wait_for_text_bytes: usize = 256;
pub const max_wait_for_quiet_ms: u32 = max_wait_ceiling_ms;

pub const WaitCondition = struct {
    wait_for_text: ?[]const u8 = null,
    wait_for_quiet_ms: ?u32 = null,

    pub fn validate(self: WaitCondition) error{InvalidWaitCondition}!void {
        if (self.wait_for_text) |needle| {
            if (needle.len == 0 or needle.len > max_wait_for_text_bytes) {
                return error.InvalidWaitCondition;
            }
        }
        if (self.wait_for_quiet_ms) |quiet_ms| {
            if (quiet_ms == 0 or quiet_ms > max_wait_for_quiet_ms) {
                return error.InvalidWaitCondition;
            }
        }
    }

    pub fn isEmpty(self: WaitCondition) bool {
        return self.wait_for_text == null and self.wait_for_quiet_ms == null;
    }
};

pub const Backend = enum {
    captured,
    tty,
};

pub const Persistence = enum {
    process,
    session,
};

pub const TerminalState = enum {
    completed,
    stopped,
    lost,
};

pub const State = union(enum) {
    starting,
    running,
    stopping,
    completed: command_contract.CommandStatus,
    stopped: ?command_contract.CommandStatus,
    lost,

    pub fn isTerminal(self: State) bool {
        return switch (self) {
            .completed, .stopped, .lost => true,
            .starting, .running, .stopping => false,
        };
    }
};

pub const Event = union(enum) {
    child_started,
    stop_requested,
    process_terminated: command_contract.CommandStatus,
    output_drained,
    backend_lost,
};

pub const CompletionBarrier = struct {
    status: ?command_contract.CommandStatus = null,
    output_drained: bool = false,

    pub fn observe(self: CompletionBarrier, event: Event) CompletionBarrier {
        var next = self;
        switch (event) {
            .process_terminated => |status| next.status = status,
            .output_drained => next.output_drained = true,
            .child_started, .stop_requested, .backend_lost => {},
        }
        return next;
    }

    pub fn completedStatus(self: CompletionBarrier) ?command_contract.CommandStatus {
        if (!self.output_drained) return null;
        return self.status;
    }
};

pub const Transition = struct {
    state: State,
    barrier: CompletionBarrier,
};

pub fn transition(
    state: State,
    barrier: CompletionBarrier,
    event: Event,
) Transition {
    if (state.isTerminal()) return .{ .state = state, .barrier = barrier };

    const next_barrier = barrier.observe(event);
    if (next_barrier.completedStatus()) |status| {
        return .{
            .state = switch (state) {
                .stopping => .{ .stopped = status },
                .starting, .running => .{ .completed = status },
                .completed, .stopped, .lost => unreachable,
            },
            .barrier = next_barrier,
        };
    }

    return .{
        .state = switch (event) {
            .child_started => switch (state) {
                .starting => .running,
                .running, .stopping => state,
                .completed, .stopped, .lost => unreachable,
            },
            .stop_requested => switch (state) {
                .starting, .running => .stopping,
                .stopping => .stopping,
                .completed, .stopped, .lost => unreachable,
            },
            .backend_lost => .lost,
            .process_terminated, .output_drained => state,
        },
        .barrier = next_barrier,
    };
}

pub const Admission = enum {
    admit,
    capacity_exhausted,
};

pub fn decideAdmission(live_count: usize) Admission {
    return if (live_count < max_live_entries) .admit else .capacity_exhausted;
}

pub const OutputRange = struct {
    start: u64,
    end: u64,
};

pub const Reservation = struct {
    waiter_id: u64,
    range: OutputRange,
};

pub const DeliveryState = struct {
    committed: u64 = 0,
    reservation: ?Reservation = null,

    pub fn prepare(
        self: DeliveryState,
        waiter_id: u64,
        observed_end: u64,
    ) error{ ExecutionBusy, InvalidOutputRange }!DeliveryState {
        if (self.reservation != null) return error.ExecutionBusy;
        if (observed_end < self.committed) return error.InvalidOutputRange;
        var next = self;
        next.reservation = .{
            .waiter_id = waiter_id,
            .range = .{ .start = self.committed, .end = observed_end },
        };
        return next;
    }

    pub fn commit(
        self: DeliveryState,
        waiter_id: u64,
    ) error{UnknownReservation}!DeliveryState {
        const reservation = self.reservation orelse return error.UnknownReservation;
        if (reservation.waiter_id != waiter_id) return error.UnknownReservation;
        return .{ .committed = reservation.range.end };
    }

    pub fn cancel(
        self: DeliveryState,
        waiter_id: u64,
    ) error{UnknownReservation}!DeliveryState {
        const reservation = self.reservation orelse return error.UnknownReservation;
        if (reservation.waiter_id != waiter_id) return error.UnknownReservation;
        return .{ .committed = self.committed };
    }
};

pub const Tombstone = struct {
    terminal_state: TerminalState,
    status: ?command_contract.CommandStatus,
    delivered_output_end: u64,
};

pub fn toTombstone(
    state: State,
    delivery: DeliveryState,
) error{ NotTerminal, DeliveryPending }!Tombstone {
    if (delivery.reservation != null) return error.DeliveryPending;
    return switch (state) {
        .completed => |status| .{
            .terminal_state = .completed,
            .status = status,
            .delivered_output_end = delivery.committed,
        },
        .stopped => |status| .{
            .terminal_state = .stopped,
            .status = status,
            .delivered_output_end = delivery.committed,
        },
        .lost => .{
            .terminal_state = .lost,
            .status = null,
            .delivered_output_end = delivery.committed,
        },
        .starting, .running, .stopping => error.NotTerminal,
    };
}

test "completion requires process status and output drain in either order" {
    const status = command_contract.CommandStatus{ .exit_code = 0 };
    var first = transition(.running, .{}, .{ .process_terminated = status });
    try std.testing.expect(!first.state.isTerminal());
    first = transition(first.state, first.barrier, .output_drained);
    try std.testing.expect(first.state.isTerminal());

    var second = transition(.running, .{}, .output_drained);
    try std.testing.expect(!second.state.isTerminal());
    second = transition(second.state, second.barrier, .{ .process_terminated = status });
    try std.testing.expect(second.state.isTerminal());
}

test "stop is idempotent and terminal states absorb later effects" {
    var current = transition(.running, .{}, .stop_requested);
    try std.testing.expectEqual(State.stopping, current.state);
    current = transition(current.state, current.barrier, .stop_requested);
    try std.testing.expectEqual(State.stopping, current.state);
    current = transition(
        current.state,
        current.barrier,
        .{ .process_terminated = .{ .signal = 15 } },
    );
    try std.testing.expect(!current.state.isTerminal());
    current = transition(current.state, current.barrier, .output_drained);
    try std.testing.expect(current.state.isTerminal());
    const absorbed = transition(current.state, current.barrier, .backend_lost);
    try std.testing.expectEqual(current.state, absorbed.state);
}

test "delivery reservation prevents duplicate output and cancellation does not commit" {
    const initial = DeliveryState{ .committed = 3 };
    const reserved = try initial.prepare(11, 9);
    try std.testing.expectError(error.ExecutionBusy, reserved.prepare(12, 9));
    const cancelled = try reserved.cancel(11);
    try std.testing.expectEqual(@as(u64, 3), cancelled.committed);
    const replayed = try cancelled.prepare(12, 9);
    try std.testing.expectEqual(OutputRange{ .start = 3, .end = 9 }, replayed.reservation.?.range);
    const committed = try replayed.commit(12);
    try std.testing.expectEqual(@as(u64, 9), committed.committed);
}

test "tombstones contain terminal facts without authority" {
    const tombstone = try toTombstone(
        .{ .completed = .{ .exit_code = 0 } },
        .{ .committed = 17 },
    );
    try std.testing.expectEqual(TerminalState.completed, tombstone.terminal_state);
    try std.testing.expectEqual(@as(u64, 17), tombstone.delivered_output_end);
    try std.testing.expectError(
        error.DeliveryPending,
        toTombstone(
            .{ .completed = .{ .exit_code = 0 } },
            .{ .reservation = .{
                .waiter_id = 1,
                .range = .{ .start = 0, .end = 1 },
            } },
        ),
    );
}

test "wait condition validates bounded non-empty text and quiet window" {
    try (WaitCondition{}).validate();
    try std.testing.expect((WaitCondition{}).isEmpty());
    try (WaitCondition{ .wait_for_text = "READY" }).validate();
    try std.testing.expect(!(WaitCondition{ .wait_for_text = "READY" }).isEmpty());
    try (WaitCondition{ .wait_for_quiet_ms = 1 }).validate();
    try (WaitCondition{ .wait_for_quiet_ms = max_wait_for_quiet_ms }).validate();
    try (WaitCondition{ .wait_for_text = "READY", .wait_for_quiet_ms = 250 }).validate();

    try std.testing.expectError(error.InvalidWaitCondition, (WaitCondition{ .wait_for_text = "" }).validate());
    const too_long = [_]u8{'x'} ** (max_wait_for_text_bytes + 1);
    try std.testing.expectError(error.InvalidWaitCondition, (WaitCondition{ .wait_for_text = &too_long }).validate());
    try std.testing.expectError(error.InvalidWaitCondition, (WaitCondition{ .wait_for_quiet_ms = 0 }).validate());
    try std.testing.expectError(error.InvalidWaitCondition, (WaitCondition{ .wait_for_quiet_ms = max_wait_for_quiet_ms + 1 }).validate());
}
