//! Cross-thread wake for the interactive event loop.
//!
//! Background threads call `notify` after publishing anything the UI thread
//! consumes; the event loop includes `pollFd` in its blocking wait so it can
//! sleep without a periodic timeout. Linux uses an eventfd; other POSIX hosts
//! use a nonblocking self-pipe. On POSIX, `notify` is async-signal-safe, so
//! signal handlers (SIGWINCH) may call it too. Windows uses an auto-reset
//! event HANDLE: a successful native wait consumes the pending wake. Drain
//! before collecting published facts, never between collection and waiting,
//! so notifications racing with collection still end the next wait. WASI
//! has no descriptors: every call is a no-op and the loop keeps its timer path.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");

const supported = builtin.os.tag != .wasi;
const use_eventfd = builtin.os.tag == .linux;
const StoredFd = if (builtin.os.tag == .windows) ?std.os.windows.HANDLE else i32;
const invalid_fd: StoredFd = if (builtin.os.tag == .windows) null else -1;

pub const WakeSignal = struct {
    read_fd: std.atomic.Value(StoredFd) = .init(invalid_fd),
    write_fd: std.atomic.Value(StoredFd) = .init(invalid_fd),

    pub const InitError = error{WakeSignalUnavailable};

    /// Idempotent; the process-wide signal stays open for the process
    /// lifetime so a racing `notify` never writes to a recycled descriptor.
    pub fn init(self: *WakeSignal) InitError!void {
        if (comptime !supported) return;
        if (self.read_fd.load(.acquire) != invalid_fd) return;
        if (comptime builtin.os.tag == .windows) {
            const windows = std.os.windows;
            var event: windows.HANDLE = undefined;
            if (windows.ntdll.NtCreateEvent(
                &event,
                .{
                    .STANDARD = .{ .SYNCHRONIZE = true },
                    .SPECIFIC = .{ .EVENT = .{ .MODIFY_STATE = true } },
                },
                null,
                .Synchronization,
                .FALSE,
            ) != .SUCCESS) return error.WakeSignalUnavailable;
            self.write_fd.store(event, .release);
            self.read_fd.store(event, .release);
            return;
        }
        if (comptime use_eventfd) {
            const linux = std.os.linux;
            const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
            if (linux.errno(rc) != .SUCCESS) return error.WakeSignalUnavailable;
            const fd: i32 = @intCast(rc);
            self.write_fd.store(fd, .release);
            self.read_fd.store(fd, .release);
            return;
        }
        var fds: [2]std.posix.fd_t = undefined;
        if (std.posix.errno(std.c.pipe(&fds)) != .SUCCESS) return error.WakeSignalUnavailable;
        errdefer closeFd(fds[0]);
        errdefer closeFd(fds[1]);
        for (fds) |fd| {
            if (std.posix.errno(std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(usize, std.posix.FD_CLOEXEC))) != .SUCCESS)
                return error.WakeSignalUnavailable;
            const status_flags: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
            if (std.posix.errno(std.posix.system.fcntl(fd, std.posix.F.SETFL, status_flags)) != .SUCCESS)
                return error.WakeSignalUnavailable;
        }
        self.write_fd.store(fds[1], .release);
        self.read_fd.store(fds[0], .release);
    }

    /// Call only after all producers and waiters have stopped using the signal.
    pub fn deinit(self: *WakeSignal) void {
        if (comptime !supported) return;
        const read_fd = self.read_fd.swap(invalid_fd, .acq_rel);
        const write_fd = self.write_fd.swap(invalid_fd, .acq_rel);
        if (comptime builtin.os.tag == .windows) {
            if (read_fd) |event| std.os.windows.CloseHandle(event);
            return;
        }
        if (read_fd != invalid_fd) closeFd(read_fd);
        if (write_fd != invalid_fd and write_fd != read_fd) closeFd(write_fd);
    }

    /// Waitable descriptor (event HANDLE on Windows); null when inactive.
    /// A successful Windows wait consumes the wake, unlike POSIX polling.
    pub fn pollFd(self: *const WakeSignal) ?std.posix.fd_t {
        if (comptime !supported) return null;
        if (comptime builtin.os.tag == .windows) return self.read_fd.load(.acquire);
        const fd = self.read_fd.load(.acquire);
        return if (fd == invalid_fd) null else fd;
    }

    /// Thread-safe; also async-signal-safe on POSIX. A full pipe/counter or
    /// signaled Windows event already guarantees a pending wake. Linux uses
    /// the raw syscall so a signal handler never clobbers the interrupted
    /// thread's libc errno; other POSIX hosts save and restore it.
    pub fn notify(self: *WakeSignal) void {
        if (comptime !supported) return;
        const fd = self.write_fd.load(.acquire);
        if (fd == invalid_fd) return;
        if (comptime builtin.os.tag == .windows) {
            _ = std.os.windows.ntdll.NtSetEvent(fd.?, null);
            return;
        }
        if (comptime use_eventfd) {
            const one: u64 = 1;
            _ = std.os.linux.write(fd, std.mem.asBytes(&one), @sizeOf(u64));
        } else {
            const saved_errno = std.c._errno().*;
            defer std.c._errno().* = saved_errno;
            const byte: u8 = 1;
            _ = std.c.write(fd, @ptrCast(&byte), 1);
        }
    }

    /// Consumes pending notifications before collecting published facts.
    /// Windows waits also consume the auto-reset event, so an idle drain
    /// must return immediately without waiting for another notification.
    pub fn drain(self: *WakeSignal) void {
        if (comptime !supported) return;
        const fd = self.read_fd.load(.acquire);
        if (fd == invalid_fd) return;
        if (comptime builtin.os.tag == .windows) {
            const zero_timeout: std.os.windows.LARGE_INTEGER = 0;
            _ = std.os.windows.ntdll.NtWaitForSingleObject(fd.?, .FALSE, &zero_timeout);
            return;
        }
        var buf: [64]u8 = undefined;
        while (true) {
            const rc = std.posix.system.read(fd, &buf, if (use_eventfd) @sizeOf(u64) else buf.len);
            switch (std.posix.errno(rc)) {
                .SUCCESS => if (use_eventfd or rc < buf.len) return,
                .INTR => {},
                else => return,
            }
        }
    }
};

fn closeFd(fd: std.posix.fd_t) void {
    _ = std.posix.system.close(fd);
}

/// Process-wide wake for the interactive UI thread. Inactive (all no-ops)
/// until the interactive app calls `global.init()`.
pub var global: WakeSignal = .{};

/// Wake the UI event loop if one is blocked in poll.
pub fn notify() void {
    global.notify();
}

fn fdReadable(fd: std.posix.fd_t, timeout_ms: i32) !bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    _ = try std.posix.poll(&fds, timeout_ms);
    return fds[0].revents & std.posix.POLL.IN != 0;
}

test "wake signal becomes readable on notify and drains back to idle" {
    if (comptime !supported or builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX wake descriptors require a supported POSIX host");
    var wake = WakeSignal{};
    try wake.init();
    defer wake.deinit();
    const fd = wake.pollFd().?;

    try std.testing.expect(!try fdReadable(fd, 0));
    wake.notify();
    wake.notify();
    try std.testing.expect(try fdReadable(fd, 0));
    wake.drain();
    try std.testing.expect(!try fdReadable(fd, 0));
}

test "Windows wake notifications coalesce until consumed by a native wait or drain" {
    if (comptime builtin.os.tag != .windows) return test_tier.skip(.platform_unsupported, "Windows wake events require Windows");
    const windows = std.os.windows;
    for ([_]bool{ false, true }) |consume_with_drain| {
        var wake = WakeSignal{};
        try wake.init();
        defer wake.deinit();
        const handle = wake.pollFd().?;
        const zero_timeout: windows.LARGE_INTEGER = 0;

        try std.testing.expectEqual(windows.NTSTATUS.TIMEOUT, windows.ntdll.NtWaitForSingleObject(handle, .FALSE, &zero_timeout));
        wake.notify();
        wake.notify();
        if (consume_with_drain) {
            wake.drain();
        } else {
            try std.testing.expectEqual(windows.NTSTATUS.WAIT_0, windows.ntdll.NtWaitForSingleObject(handle, .FALSE, &zero_timeout));
        }
        try std.testing.expectEqual(windows.NTSTATUS.TIMEOUT, windows.ntdll.NtWaitForSingleObject(handle, .FALSE, &zero_timeout));
        wake.drain();
        wake.drain();
        wake.notify();
        try std.testing.expectEqual(windows.NTSTATUS.WAIT_0, windows.ntdll.NtWaitForSingleObject(handle, .FALSE, &zero_timeout));
    }
}

test "Windows wake accepts a notification from a background thread" {
    if (comptime builtin.os.tag != .windows) return test_tier.skip(.platform_unsupported, "Windows wake events require Windows");
    const windows = std.os.windows;
    var wake = WakeSignal{};
    try wake.init();
    defer wake.deinit();

    const producer = try std.Thread.spawn(.{}, WakeSignal.notify, .{&wake});
    defer producer.join();
    const timeout: windows.LARGE_INTEGER = -10_000_000;
    try std.testing.expectEqual(windows.NTSTATUS.WAIT_0, windows.ntdll.NtWaitForSingleObject(wake.pollFd().?, .FALSE, &timeout));
}

test "wake initialization is idempotent and deinitialization leaves it inactive" {
    if (comptime !supported) return test_tier.skip(.platform_unsupported, "wake descriptors are unavailable on WASI");
    var wake = WakeSignal{};
    try wake.init();
    defer wake.deinit();
    const fd = wake.pollFd().?;
    try wake.init();
    try std.testing.expectEqual(fd, wake.pollFd().?);

    wake.deinit();
    wake.deinit();
    wake.notify();
    wake.drain();
    try std.testing.expectEqual(@as(?std.posix.fd_t, null), wake.pollFd());

    try wake.init();
    try std.testing.expect(wake.pollFd() != null);
}
