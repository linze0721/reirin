const std = @import("std");

const ctrl_c_exit_window_ms: i64 = 3000;
const escape_clear_window_ms: i64 = 500;
pub const escape_interrupt_window_ms: i64 = 1000;

pub const State = struct {
    ctrl_c_exit_armed_ms: ?i64 = null,
    escape_clear_armed_ms: ?i64 = null,
    escape_interrupt_armed_ms: ?i64 = null,

    pub fn ctrlCExitArmed(self: State) bool {
        return self.ctrl_c_exit_armed_ms != null;
    }

    pub fn escapeClearArmed(self: State) bool {
        return self.escape_clear_armed_ms != null;
    }

    pub fn escapeInterruptArmed(self: State) bool {
        return self.escape_interrupt_armed_ms != null;
    }
};

const PressResult = enum {
    armed,
    activated,
};

const PressTransition = struct {
    next: State,
    result: PressResult,
};

const ClearTransition = struct {
    next: State,
    cleared: bool,
};

const ResetTransition = struct {
    next: State,
    cleared_ctrl_c_exit: bool,
    cleared_escape_clear: bool,
    cleared_escape_interrupt: bool,

    pub fn clearedAny(self: ResetTransition) bool {
        return self.cleared_ctrl_c_exit or
            self.cleared_escape_clear or
            self.cleared_escape_interrupt;
    }
};

pub fn pressCtrlCExit(current: State, now_ms: i64) PressTransition {
    if (current.ctrl_c_exit_armed_ms) |armed_ms| {
        if (now_ms - armed_ms < ctrl_c_exit_window_ms) {
            return .{ .next = current, .result = .activated };
        }
    }

    var next = current;
    next.ctrl_c_exit_armed_ms = now_ms;
    return .{ .next = next, .result = .armed };
}

pub fn pressEscapeClear(current: State, now_ms: i64) PressTransition {
    if (current.escape_clear_armed_ms) |armed_ms| {
        if (now_ms - armed_ms <= escape_clear_window_ms) {
            var next = current;
            next.escape_clear_armed_ms = null;
            return .{ .next = next, .result = .activated };
        }
    }

    var next = current;
    next.escape_clear_armed_ms = now_ms;
    return .{ .next = next, .result = .armed };
}

pub fn pressEscapeInterrupt(current: State, now_ms: i64) PressTransition {
    if (current.escape_interrupt_armed_ms) |armed_ms| {
        if (now_ms - armed_ms <= escape_interrupt_window_ms) {
            var next = current;
            next.escape_interrupt_armed_ms = null;
            return .{ .next = next, .result = .activated };
        }
    }

    var next = current;
    next.escape_interrupt_armed_ms = now_ms;
    return .{ .next = next, .result = .armed };
}

pub fn disarmCtrlCExit(current: State) ClearTransition {
    var next = current;
    next.ctrl_c_exit_armed_ms = null;
    return .{ .next = next, .cleared = current.ctrl_c_exit_armed_ms != null };
}

pub fn disarmEscapeClear(current: State) ClearTransition {
    var next = current;
    next.escape_clear_armed_ms = null;
    return .{ .next = next, .cleared = current.escape_clear_armed_ms != null };
}

pub fn disarmEscapeInterrupt(current: State) ClearTransition {
    var next = current;
    next.escape_interrupt_armed_ms = null;
    return .{ .next = next, .cleared = current.escape_interrupt_armed_ms != null };
}

pub fn expireCtrlCExit(current: State, now_ms: i64) ClearTransition {
    const armed_ms = current.ctrl_c_exit_armed_ms orelse return .{
        .next = current,
        .cleared = false,
    };
    if (now_ms - armed_ms < ctrl_c_exit_window_ms) {
        return .{ .next = current, .cleared = false };
    }
    return disarmCtrlCExit(current);
}

pub fn expireEscapeClear(current: State, now_ms: i64) ClearTransition {
    const armed_ms = current.escape_clear_armed_ms orelse return .{
        .next = current,
        .cleared = false,
    };
    if (now_ms - armed_ms <= escape_clear_window_ms) {
        return .{ .next = current, .cleared = false };
    }
    return disarmEscapeClear(current);
}

pub fn expireEscapeInterrupt(current: State, now_ms: i64) ClearTransition {
    const armed_ms = current.escape_interrupt_armed_ms orelse return .{
        .next = current,
        .cleared = false,
    };
    if (now_ms - armed_ms <= escape_interrupt_window_ms) {
        return .{ .next = current, .cleared = false };
    }
    return disarmEscapeInterrupt(current);
}

/// Earliest `now_ms` at which one of the `expire*` functions clears an arm;
/// null when nothing is armed.
pub fn nextExpiryMs(current: State) ?i64 {
    var deadline: ?i64 = null;
    const candidates = [_]?i64{
        if (current.ctrl_c_exit_armed_ms) |armed| armed +| ctrl_c_exit_window_ms else null,
        if (current.escape_clear_armed_ms) |armed| armed +| (escape_clear_window_ms + 1) else null,
        if (current.escape_interrupt_armed_ms) |armed| armed +| (escape_interrupt_window_ms + 1) else null,
    };
    for (candidates) |candidate| {
        const value = candidate orelse continue;
        deadline = if (deadline) |existing| @min(existing, value) else value;
    }
    return deadline;
}

test "gesture expiry deadline is the first instant an expire call clears" {
    try std.testing.expectEqual(@as(?i64, null), nextExpiryMs(.{}));
    const state = State{ .ctrl_c_exit_armed_ms = 100, .escape_clear_armed_ms = 2_000 };
    try std.testing.expectEqual(@as(?i64, 2_501), nextExpiryMs(state));
    try std.testing.expect(!expireEscapeClear(state, 2_500).cleared);
    try std.testing.expect(expireEscapeClear(state, 2_501).cleared);
    try std.testing.expectEqual(@as(?i64, 3_100), nextExpiryMs(.{ .ctrl_c_exit_armed_ms = 100 }));
    try std.testing.expect(expireCtrlCExit(.{ .ctrl_c_exit_armed_ms = 100 }, 3_100).cleared);
}

pub fn reset(current: State) ResetTransition {
    return .{
        .next = .{},
        .cleared_ctrl_c_exit = current.ctrl_c_exit_armed_ms != null,
        .cleared_escape_clear = current.escape_clear_armed_ms != null,
        .cleared_escape_interrupt = current.escape_interrupt_armed_ms != null,
    };
}
