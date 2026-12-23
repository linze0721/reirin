const std = @import("std");
const io_mod = @import("../shared/io.zig");
const test_env = @import("../shared/test_env.zig");
const streamable_http = @import("streamable_http.zig");

const operation_poll_ns: u64 = std.time.ns_per_ms;

pub fn rwSharedUntil(
    lock: *std.Io.RwLock,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: ?*std.atomic.Value(bool),
) !void {
    return lockControlled(.rw_shared, lock, OperationControl.init(deadline, cancel_flag));
}

pub fn rwUntil(
    lock: *std.Io.RwLock,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: ?*std.atomic.Value(bool),
) !void {
    return lockControlled(.rw_exclusive, lock, OperationControl.init(deadline, cancel_flag));
}

pub fn mutexUntil(
    mutex: *std.Io.Mutex,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: ?*std.atomic.Value(bool),
) !void {
    return lockControlled(.mutex, mutex, OperationControl.init(deadline, cancel_flag));
}

pub fn rwSharedWithControl(lock: *std.Io.RwLock, control: streamable_http.Control) !void {
    return lockControlled(.rw_shared, lock, TransportControl{ .value = control });
}

pub fn mutexWithControl(mutex: *std.Io.Mutex, control: streamable_http.Control) !void {
    return lockControlled(.mutex, mutex, TransportControl{ .value = control });
}

pub fn checkOperation(
    io: std.Io,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: ?*std.atomic.Value(bool),
) !void {
    return (OperationControl{ .io = io, .deadline = deadline, .cancel_flag = cancel_flag }).check();
}

const LockKind = enum { rw_shared, rw_exclusive, mutex };

const OperationControl = struct {
    io: std.Io,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: ?*std.atomic.Value(bool),

    fn init(
        deadline: std.Io.Clock.Timestamp,
        cancel_flag: ?*std.atomic.Value(bool),
    ) OperationControl {
        return .{ .io = io_mod.getIo(), .deadline = deadline, .cancel_flag = cancel_flag };
    }

    fn check(self: OperationControl) !void {
        if (self.cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Cancelled;
        }
        const now = std.Io.Clock.Timestamp.now(self.io, .awake);
        if (!std.Io.Clock.Timestamp.compare(now, .lt, self.deadline)) {
            return error.McpRequestTimedOut;
        }
    }
};

const TransportControl = struct {
    value: streamable_http.Control,

    fn check(self: TransportControl) !void {
        if (self.value.cancellation().cancelled()) return error.Cancelled;
        const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
        if (!std.Io.Clock.Timestamp.compare(now, .lt, self.value.deadline)) {
            return error.McpRequestTimedOut;
        }
    }
};

fn lockControlled(comptime kind: LockKind, lock: anytype, control: anytype) !void {
    const io = io_mod.getIo();
    while (!tryLock(kind, lock, io)) {
        try control.check();
        try io_mod.sleep(operation_poll_ns);
    }
    control.check() catch |err| {
        unlock(kind, lock, io);
        return err;
    };
}

fn tryLock(comptime kind: LockKind, lock: anytype, io: std.Io) bool {
    if (kind == .rw_shared) return lock.tryLockShared(io);
    if (kind == .rw_exclusive) return lock.tryLock(io);
    return lock.tryLock();
}

fn unlock(comptime kind: LockKind, lock: anytype, io: std.Io) void {
    if (kind == .rw_shared) return lock.unlockShared(io);
    return lock.unlock(io);
}

test "controlled locks preserve ownership when cancellation or expiry rejects admission" {
    const deadline = test_env.awakeTimestamp(-1);
    inline for ([_]LockKind{ .mutex, .rw_shared, .rw_exclusive }) |kind| {
        for ([_]bool{ false, true }) |contended| {
            for ([_]bool{ false, true }) |is_cancelled| {
                var lock: if (kind == .mutex) std.Io.Mutex else std.Io.RwLock = .init;
                if (contended) lock.lockUncancelable(std.testing.io);
                var cancelled = std.atomic.Value(bool).init(is_cancelled);
                const result = if (kind == .mutex)
                    mutexUntil(&lock, deadline, &cancelled)
                else if (kind == .rw_shared)
                    rwSharedUntil(&lock, deadline, &cancelled)
                else
                    rwUntil(&lock, deadline, &cancelled);
                try std.testing.expectError(
                    if (is_cancelled) error.Cancelled else error.McpRequestTimedOut,
                    result,
                );
                if (contended) lock.unlock(std.testing.io);
                const acquired = if (kind == .mutex) lock.tryLock() else lock.tryLock(std.testing.io);
                try std.testing.expect(acquired);
                lock.unlock(std.testing.io);
            }
        }
    }
}

test "controlled transport locks honor lifecycle cancellation without changing caller cancellation" {
    var caller_cancelled = std.atomic.Value(bool).init(false);
    var runtime_retired = std.atomic.Value(bool).init(true);
    const control = streamable_http.Control{
        .deadline = test_env.awakeTimestamp(-1),
        .cancel_flag = &caller_cancelled,
        .lifecycle_cancel_flag = &runtime_retired,
    };
    var mutex: std.Io.Mutex = .init;
    try std.testing.expectError(error.Cancelled, mutexWithControl(&mutex, control));
    try std.testing.expect(mutex.tryLock());
    mutex.unlock(std.testing.io);

    var lock: std.Io.RwLock = .init;
    try std.testing.expectError(error.Cancelled, rwSharedWithControl(&lock, control));
    try std.testing.expect(lock.tryLock(std.testing.io));
    lock.unlock(std.testing.io);
    try std.testing.expect(!caller_cancelled.load(.acquire));
}
