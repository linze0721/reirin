const std = @import("std");
const telemetry = @import("../core/telemetry/telemetry.zig");
const record_tape = @import("../core/workspace/record_tape.zig");
const ui_wake = @import("../core/shared/ui_wake.zig");
const shell_runtime = @import("shell_runtime.zig");

pub const EventLoopCallbacks = struct {
    ctx: *anyopaque,
    collect_facts: *const fn (*anyopaque) anyerror!void,
    next_collected_byte: *const fn (*anyopaque) ?u8,
    handle_byte: *const fn (*anyopaque, u8) anyerror!void,
    settle_delivery_epoch: *const fn (*anyopaque) anyerror!void,
    commit_frame: *const fn (*anyopaque) anyerror!void,
    /// Returns the poll timeout in milliseconds; negative blocks until input
    /// or a wake. Receives the loop's default timeout.
    poll_timeout_ms: ?*const fn (*anyopaque, i32) i32 = null,
    /// Cross-thread wake polled alongside terminal input and drained on every
    /// wake, so background publications end a blocking wait.
    wake: ?*ui_wake.WakeSignal = null,
};

/// Earliest moment the event loop must run fact collection again. Sources
/// report relative delays in their own clocks; the loop blocks indefinitely
/// when none is scheduled.
pub const WakeSchedule = struct {
    immediate: bool = false,
    due_in_ms: ?i64 = null,

    pub fn wakeNow(self: *WakeSchedule) void {
        self.immediate = true;
    }

    pub fn dueIn(self: *WakeSchedule, delay_ms: i64) void {
        const delay = @max(delay_ms, 0);
        self.due_in_ms = if (self.due_in_ms) |current| @min(current, delay) else delay;
    }

    pub fn dueAt(self: *WakeSchedule, deadline_ms: i64, now_ms: i64) void {
        self.dueIn(deadline_ms -| now_ms);
    }

    /// Rounds up so the loop never wakes just before an awake-clock deadline.
    pub fn dueAtAwake(
        self: *WakeSchedule,
        deadline: std.Io.Clock.Timestamp,
        now: std.Io.Clock.Timestamp,
    ) void {
        const remaining_ns = now.raw.durationTo(deadline.raw).toNanoseconds();
        if (remaining_ns <= 0) return self.dueIn(0);
        const delay_ms = std.math.divCeil(i96, remaining_ns, std.time.ns_per_ms) catch unreachable;
        self.dueIn(std.math.cast(i64, delay_ms) orelse std.math.maxInt(i64));
    }

    pub fn timeoutMs(self: WakeSchedule) i32 {
        if (self.immediate) return 0;
        const delay = self.due_in_ms orelse return -1;
        return std.math.cast(i32, delay) orelse std.math.maxInt(i32);
    }
};

fn waitForInput(terminal: anytype, timeout_ms: i32, wake: ?*ui_wake.WakeSignal) !shell_runtime.PollResult {
    const T = @TypeOf(terminal);
    const Terminal = switch (@typeInfo(T)) {
        .pointer => |pointer| pointer.child,
        else => T,
    };
    if (comptime @hasDecl(Terminal, "waitInput")) {
        if (wake) |signal| return terminal.waitInput(timeout_ms, signal);
    }
    return terminal.pollInput(timeout_ms);
}

const max_input_reads_per_fact_collection = 32;

fn attemptFinalFrameCommit(callbacks: EventLoopCallbacks, reason: []const u8) void {
    callbacks.commit_frame(callbacks.ctx) catch |err| telemetry.log(
        .err,
        "event_loop",
        .{},
        "final_frame_commit_failed reason={s} err={s}",
        .{ reason, @errorName(err) },
    );
}

pub const ExitCause = enum {
    requested_exit,
    input_closed,
};

pub fn pump_ready_input(terminal: anytype, should_exit: *bool, callbacks: EventLoopCallbacks) !?ExitCause {
    var buf: [128]u8 = undefined;
    var handled_input = false;

    while (callbacks.next_collected_byte(callbacks.ctx)) |byte| {
        handled_input = true;
        try callbacks.handle_byte(callbacks.ctx, byte);
        if (should_exit.*) return .requested_exit;
    }

    var poll_result = try terminal.pollInput(0);
    var input_reads: usize = 0;

    while (poll_result.readable and input_reads < max_input_reads_per_fact_collection) : (input_reads += 1) {
        const read_len = try terminal.read(&buf);
        if (read_len == 0) {
            if (input_reads > 0) attemptFinalFrameCommit(callbacks, "eof");
            return .input_closed;
        }

        handled_input = true;
        record_tape.recordStdin(buf[0..read_len]);
        for (buf[0..read_len]) |byte| {
            try callbacks.handle_byte(callbacks.ctx, byte);
            if (should_exit.*) return .requested_exit;
        }
        poll_result = try terminal.pollInput(0);
    }

    if (poll_result.readable) {
        try callbacks.commit_frame(callbacks.ctx);
        return null;
    }
    if (poll_result.closed()) {
        if (input_reads > 0) attemptFinalFrameCommit(callbacks, "hangup");
        return .input_closed;
    }

    if (handled_input) {
        try callbacks.settle_delivery_epoch(callbacks.ctx);
        try callbacks.commit_frame(callbacks.ctx);
    }
    return null;
}

pub fn run(terminal: anytype, should_exit: *bool, poll_timeout_ms: i32, callbacks: EventLoopCallbacks) !ExitCause {
    var buf: [128]u8 = undefined;

    while (!should_exit.*) {
        // Drain before collecting: a publication racing with collection keeps
        // the descriptor readable, so the next wait returns immediately.
        if (callbacks.wake) |wake| wake.drain();
        try callbacks.collect_facts(callbacks.ctx);
        if (should_exit.*) return .requested_exit;

        while (callbacks.next_collected_byte(callbacks.ctx)) |byte| {
            try callbacks.handle_byte(callbacks.ctx, byte);
            if (should_exit.*) return .requested_exit;
        }

        const timeout_ms = if (callbacks.poll_timeout_ms) |resolve|
            resolve(callbacks.ctx, poll_timeout_ms)
        else
            poll_timeout_ms;
        var poll_result = try waitForInput(terminal, timeout_ms, callbacks.wake);
        var input_reads: usize = 0;
        while (poll_result.readable and input_reads < max_input_reads_per_fact_collection) : (input_reads += 1) {
            const read_len = try terminal.read(&buf);
            if (read_len == 0) {
                if (input_reads > 0) attemptFinalFrameCommit(callbacks, "eof");
                return .input_closed;
            }

            record_tape.recordStdin(buf[0..read_len]);
            for (buf[0..read_len]) |byte| {
                try callbacks.handle_byte(callbacks.ctx, byte);
                if (should_exit.*) return .requested_exit;
            }
            poll_result = try terminal.pollInput(0);
        }

        if (poll_result.readable) {
            try callbacks.commit_frame(callbacks.ctx);
            continue;
        }
        if (poll_result.closed()) {
            if (input_reads > 0) attemptFinalFrameCommit(callbacks, "hangup");
            return .input_closed;
        }

        try callbacks.settle_delivery_epoch(callbacks.ctx);
        try callbacks.commit_frame(callbacks.ctx);
    }
    return .requested_exit;
}

test "event loop commits a frame before sustained readable input can starve it" {
    const Terminal = struct {
        fn pollInput(_: @This(), _: i32) !shell_runtime.PollResult {
            return .{ .readable = true };
        }

        fn read(_: @This(), buf: []u8) !usize {
            buf[0] = 'x';
            return 1;
        }
    };
    const Trace = struct {
        handled: usize = 0,
        should_exit: *bool,

        fn collect(_: *anyopaque) !void {}
        fn next(_: *anyopaque) ?u8 {
            return null;
        }
        fn handle(ctx: *anyopaque, _: u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.handled += 1;
        }
        fn settle(_: *anyopaque) !void {
            return error.UnexpectedSettlement;
        }
        fn commit(ctx: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.should_exit.* = true;
        }
    };

    var should_exit = false;
    var trace = Trace{ .should_exit = &should_exit };
    const exit_cause = try run(Terminal{}, &should_exit, 8, .{
        .ctx = &trace,
        .collect_facts = Trace.collect,
        .next_collected_byte = Trace.next,
        .handle_byte = Trace.handle,
        .settle_delivery_epoch = Trace.settle,
        .commit_frame = Trace.commit,
    });
    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    try std.testing.expectEqual(max_input_reads_per_fact_collection, trace.handled);
}

test "wake schedule rounds awake deadlines up to whole milliseconds" {
    const at = struct {
        fn ns(value: i96) std.Io.Clock.Timestamp {
            return .{ .clock = .awake, .raw = .fromNanoseconds(value) };
        }
    }.ns;
    var schedule: WakeSchedule = .{};
    schedule.dueAtAwake(at(10 * std.time.ns_per_ms + 1), at(0));
    try std.testing.expectEqual(@as(i32, 11), schedule.timeoutMs());
    schedule.dueAtAwake(at(5), at(7));
    try std.testing.expectEqual(@as(i32, 0), schedule.timeoutMs());
}

const WakeLoopTerminal = struct {
    state: shell_runtime.TerminalState,
    wait_entered: *std.Io.Semaphore,

    fn pollInput(self: WakeLoopTerminal, timeout_ms: i32) !shell_runtime.PollResult {
        return self.state.pollInput(timeout_ms);
    }

    fn waitInput(self: WakeLoopTerminal, timeout_ms: i32, wake: *ui_wake.WakeSignal) !shell_runtime.PollResult {
        self.wait_entered.post(std.testing.io);
        return self.state.waitInput(timeout_ms, wake);
    }

    fn read(_: WakeLoopTerminal, _: []u8) !usize {
        return error.UnexpectedRead;
    }
};

const WakeLoopTrace = struct {
    wake: *ui_wake.WakeSignal,
    queued: std.atomic.Value(bool) = .init(false),
    should_exit: *bool,
    collections: usize = 0,
    commits: usize = 0,
    wake_readable_at_collect: bool = false,

    fn collect(ctx: *anyopaque) !void {
        const self: *WakeLoopTrace = @ptrCast(@alignCast(ctx));
        self.collections += 1;
        if (fdReadable(self.wake.pollFd().?)) self.wake_readable_at_collect = true;
        if (self.queued.load(.acquire)) self.should_exit.* = true;
    }
    fn next(_: *anyopaque) ?u8 {
        return null;
    }
    fn handle(_: *anyopaque, _: u8) !void {
        return error.UnexpectedByte;
    }
    fn settle(_: *anyopaque) !void {}
    fn commit(ctx: *anyopaque) !void {
        const self: *WakeLoopTrace = @ptrCast(@alignCast(ctx));
        self.commits += 1;
    }

    fn fdReadable(fd: std.posix.fd_t) bool {
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        _ = std.posix.poll(&fds, 0) catch return false;
        return fds[0].revents & std.posix.POLL.IN != 0;
    }
};

const WakeLoopProducer = struct {
    trace: *WakeLoopTrace,
    wait_entered: *std.Io.Semaphore,

    fn run(self: *WakeLoopProducer) void {
        self.wait_entered.waitUncancelable(std.testing.io);
        self.trace.queued.store(true, .release);
        self.trace.wake.notify();
    }
};

test "a worker wake ends an untimed loop wait and is drained each iteration" {
    if (comptime @import("builtin").os.tag == .wasi or @import("builtin").os.tag == .windows)
        return @import("test_tier").skip(.platform_unsupported, "POSIX wake pipe requires a native POSIX platform");
    var stdin_pipe: [2]std.posix.fd_t = undefined;
    try std.testing.expect(std.posix.errno(std.c.pipe(&stdin_pipe)) == .SUCCESS);
    defer for (stdin_pipe) |fd| {
        _ = std.posix.system.close(fd);
    };

    var wake: ui_wake.WakeSignal = .{};
    try wake.init();
    defer wake.deinit();
    // A stale wake from before the loop starts is consumed by the first
    // iteration instead of turning every later wait into a spin.
    wake.notify();

    var should_exit = false;
    var trace = WakeLoopTrace{ .wake = &wake, .should_exit = &should_exit };
    var wait_entered: std.Io.Semaphore = .{ .permits = 0 };
    var producer = WakeLoopProducer{ .trace = &trace, .wait_entered = &wait_entered };
    const thread = try std.Thread.spawn(.{}, WakeLoopProducer.run, .{&producer});
    defer thread.join();

    const exit_cause = try run(
        WakeLoopTerminal{ .state = .{ .stdin_fd = stdin_pipe[0] }, .wait_entered = &wait_entered },
        &should_exit,
        -1,
        .{
            .ctx = &trace,
            .collect_facts = WakeLoopTrace.collect,
            .next_collected_byte = WakeLoopTrace.next,
            .handle_byte = WakeLoopTrace.handle,
            .settle_delivery_epoch = WakeLoopTrace.settle,
            .commit_frame = WakeLoopTrace.commit,
            .wake = &wake,
        },
    );

    try std.testing.expectEqual(ExitCause.requested_exit, exit_cause);
    // One blocking wait (no timeout) ended by the wake, then the collecting
    // iteration that observed the queued event.
    try std.testing.expectEqual(@as(usize, 2), trace.collections);
    try std.testing.expectEqual(@as(usize, 1), trace.commits);
    try std.testing.expect(!trace.wake_readable_at_collect);
}
