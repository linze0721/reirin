const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const endpoint = @import("endpoint.zig");
const io_mod = @import("../shared/io.zig");
const self_exe = @import("../shared/self_exe.zig");
const daemon_cli = @import("cli.zig");
const DebugOptions = @import("../app/debug_options.zig").DebugOptions;

const Allocator = std.mem.Allocator;
const launch_timeout_ms = 3_000;
const connect_interval_ms = 10;

// glibc added SETSID in 2.26, but closing the whole inherited descriptor
// range atomically in the spawn needs addclosefrom_np (2.34).
const has_unix_spawn = builtin.os.tag == .macos or
    (builtin.os.tag == .linux and builtin.target.isGnuLibC() and
        builtin.target.os.version_range.linux.glibc.order(.{ .major = 2, .minor = 34, .patch = 0 }) != .lt);
const glibc = if (builtin.os.tag == .linux and has_unix_spawn) @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("spawn.h");
}) else void;

/// Returns an owned connection. The caller closes it and performs initialize.
/// Every launcher may spawn, but only the server holding daemon.lock can listen.
pub fn ensureDaemon(alloc: Allocator, debug_options: DebugOptions) !endpoint.Stream {
    if (debug_options.bench) return error.DaemonLaunchDisabled;
    var convergence: Convergence = .{ .started_ms = monotonicMs() };
    var retiring = false;
    while (true) {
        if (monotonicMs() -| convergence.started_ms >= launch_timeout_ms) return error.DaemonConnectTimeout;
        if (endpoint.connect(alloc)) |connected| {
            if (convergence.launched) return connected;
            var stream = connected;
            const probe = probeExisting(alloc, &stream, !retiring, convergence.started_ms +| launch_timeout_ms) catch |err| {
                stream.close();
                return err;
            };
            stream.close();
            if (monotonicMs() -| convergence.started_ms >= launch_timeout_ms) return error.DaemonConnectTimeout;
            if (probe == .compatible) {
                // Never hand an already-initialized stream to a new client.
                if (endpoint.connect(alloc)) |fresh| return fresh else |err| {
                    if (!isUnavailable(err)) return err;
                }
            } else {
                retiring = true;
                const elapsed = monotonicMs() -| convergence.started_ms;
                if (elapsed >= launch_timeout_ms) return error.DaemonConnectTimeout;
                try io_mod.sleep(@as(u64, @intCast(@min(connect_interval_ms, launch_timeout_ms - elapsed))) * std.time.ns_per_ms);
                continue;
            }
        } else |err| {
            if (!isUnavailable(err)) return err;
        }
        // An old daemon must release its listener/lock before this one spawn;
        // otherwise the replacement could lose the lock and exit too early.
        retiring = false;
        switch (convergence.afterFailure(monotonicMs())) {
            .launch => try launchDetached(alloc, debug_options),
            .wait_ms => |delay| try io_mod.sleep(delay * std.time.ns_per_ms),
            .timeout => return error.DaemonConnectTimeout,
        }
    }
}

fn isUnavailable(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound,
        error.ConnectionRefused,
        error.WouldBlock,
        error.ConnectionResetByPeer,
        error.ConnectionAborted,
        error.PipeBusy,
        error.NotListening,
        => true,
        else => false,
    };
}

const monotonicMs = daemon_cli.monotonicMs;

fn probeExisting(alloc: Allocator, stream: *endpoint.Stream, stop_idle_mismatch: bool, deadline_ms: i64) !enum { compatible, retiring } {
    var deadline: daemon_cli.StreamDeadline = .{ .stream = stream, .deadline_ms = deadline_ms };
    try deadline.start();
    defer _ = deadline.stop();
    const result = daemon_cli.probeProtocol(alloc, stream, stop_idle_mismatch) catch |err| {
        if (deadline.stop()) return error.DaemonConnectTimeout;
        // A daemon retiring at idle closes its listener with this connection
        // still in the backlog; converge on its replacement within the deadline.
        if (daemon_cli.lostPeer(err)) return .retiring;
        return err;
    };
    if (deadline.stop()) return error.DaemonConnectTimeout;
    return if (result == .compatible) .compatible else .retiring;
}

const Convergence = struct {
    started_ms: i64,
    launched: bool = false,

    const Action = union(enum) { launch, wait_ms: u64, timeout };

    fn afterFailure(self: *Convergence, now_ms: i64) Action {
        const elapsed = now_ms -| self.started_ms;
        if (elapsed >= launch_timeout_ms) return .timeout;
        if (!self.launched) {
            self.launched = true;
            return .launch;
        }
        return .{ .wait_ms = @intCast(@min(connect_interval_ms, launch_timeout_ms - elapsed)) };
    }
};

fn launchDetached(alloc: Allocator, debug_options: DebugOptions) !void {
    const executable = try self_exe.pathForPeerReexec(alloc);
    defer alloc.free(executable);
    if (!std.fs.path.isAbsolute(executable)) return error.InvalidDaemonExecutable;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    var argv: [3 + DebugOptions.max_args][]const u8 = undefined;
    argv[0..3].* = .{ executable, "daemon", "run" };
    const flags = try debug_options.argv(scratch.allocator(), argv[3..]);
    const args = argv[0 .. 3 + flags.len];
    switch (builtin.os.tag) {
        .linux, .macos => try launchUnix(alloc, args),
        .windows => try launchWindows(alloc, args),
        else => return error.DaemonUnsupported,
    }
}

fn launchUnix(alloc: Allocator, args: []const []const u8) !void {
    var argv: [4 + DebugOptions.max_args:null]?[*:0]const u8 = undefined;
    var owned: usize = 0;
    defer for (argv[0..owned]) |arg| alloc.free(std.mem.span(arg.?));
    for (args) |arg| {
        argv[owned] = (try alloc.dupeZ(u8, arg)).ptr;
        owned += 1;
    }
    argv[owned] = null;
    var environment = try io_mod.cloneEnvironMap(alloc);
    defer environment.deinit();
    const envp = try environment.createPosixBlock(alloc, .{ .zig_progress_fd = -1 });
    defer envp.deinit(alloc);

    if (comptime has_unix_spawn) {
        _ = try SpawnReaper.launch(argv[0..owned :null].ptr, envp.slice.ptr, null);
    } else {
        try launchLegacyLinux(argv[0..owned :null].ptr, envp.slice.ptr);
    }
}

const SpawnReaper = struct {
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    result: ?(error{DaemonLaunchFailed}!std.c.pid_t) = null,
    /// Set once the child is reaped; owned by the caller and outlives the child.
    reaped: ?*std.Io.Event,
    mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
    ready: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,

    fn launch(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8, reaped: ?*std.Io.Event) !std.c.pid_t {
        var handoff: SpawnReaper = .{ .argv = argv, .envp = envp, .reaped = reaped };
        defer _ = std.c.pthread_mutex_destroy(&handoff.mutex);
        defer _ = std.c.pthread_cond_destroy(&handoff.ready);
        _ = std.c.pthread_mutex_lock(&handoff.mutex);
        defer _ = std.c.pthread_mutex_unlock(&handoff.mutex);

        // Reserve the reaper before spawning, so thread creation failure can't
        // strand a child or force us to kill a daemon another client may use.
        const thread = std.Thread.spawn(.{}, run, .{&handoff}) catch return error.DaemonLaunchFailed;
        thread.detach();
        while (handoff.result == null) _ = std.c.pthread_cond_wait(&handoff.ready, &handoff.mutex);
        return handoff.result.?;
    }

    fn run(handoff: *SpawnReaper) void {
        const result = spawnUnix(handoff.argv, handoff.envp);
        const reaped = handoff.reaped;
        _ = std.c.pthread_mutex_lock(&handoff.mutex);
        handoff.result = result;
        _ = std.c.pthread_cond_signal(&handoff.ready);
        _ = std.c.pthread_mutex_unlock(&handoff.mutex);

        // The caller can now free argv/envp and continue endpoint convergence.
        // Wait only for our own child; if the client exits first, init adopts it.
        const pid = result catch return;
        while (std.c.waitpid(pid, null, 0) < 0 and std.c.errno(-1) == .INTR) {}
        if (reaped) |event| event.set(io_mod.getIo());
    }
};

fn spawnUnix(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) error{DaemonLaunchFailed}!std.c.pid_t {
    const rdwr: c_int = @bitCast(std.c.O{ .ACCMODE = .RDWR });
    const api = if (builtin.os.tag == .macos) std.c else glibc;
    var attr: api.posix_spawnattr_t = undefined;
    if (api.posix_spawnattr_init(&attr) != 0) return error.DaemonLaunchFailed;
    defer _ = api.posix_spawnattr_destroy(&attr);
    const flags = if (builtin.os.tag == .macos)
        std.c.POSIX_SPAWN{ .SETSID = true, .CLOEXEC_DEFAULT = true }
    else
        glibc.POSIX_SPAWN_SETSID;
    if (api.posix_spawnattr_setflags(&attr, flags) != 0) return error.DaemonLaunchFailed;

    var actions: api.posix_spawn_file_actions_t = undefined;
    if (api.posix_spawn_file_actions_init(&actions) != 0) return error.DaemonLaunchFailed;
    defer _ = api.posix_spawn_file_actions_destroy(&actions);
    if (api.posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", rdwr, 0) != 0 or
        api.posix_spawn_file_actions_adddup2(&actions, 0, 1) != 0 or
        api.posix_spawn_file_actions_adddup2(&actions, 0, 2) != 0)
        return error.DaemonLaunchFailed;
    if (builtin.os.tag == .linux and glibc.posix_spawn_file_actions_addclosefrom_np(&actions, 3) != 0)
        return error.DaemonLaunchFailed;

    var pid: std.c.pid_t = undefined;
    // Darwin spawns in the kernel, without running libSystem's fork handlers
    // in a copy of the multithreaded client. Both libcs report exec errors here.
    const rc = if (builtin.os.tag == .macos)
        std.c.posix_spawn(&pid, argv[0].?, &actions, &attr, argv, envp)
    else
        glibc.posix_spawn(&pid, argv[0].?, &actions, &attr, @ptrCast(@constCast(argv)), @ptrCast(@constCast(envp)));
    if (rc != 0) return error.DaemonLaunchFailed;
    return pid;
}

fn launchLegacyLinux(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) !void {
    const null_fd = std.c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    if (null_fd < 0) return error.DaemonLaunchFailed;
    defer _ = std.c.close(null_fd);
    var descriptor_limit: std.c.rlimit = undefined;
    if (std.c.getrlimit(.NOFILE, &descriptor_limit) != 0) return error.DaemonLaunchFailed;
    const close_limit: std.c.fd_t = @intCast(@min(descriptor_limit.cur, std.math.maxInt(std.c.fd_t)));

    const child = std.c.fork();
    if (child < 0) return error.DaemonLaunchFailed;
    if (child == 0) {
        // Only async-signal-safe libc calls after fork: the calling client may
        // already have I/O or UI threads. The intermediate child is reaped here;
        // the detached grandchild belongs to init, not a client reaper thread.
        if (std.c.setsid() < 0) std.c._exit(127);
        const daemon = std.c.fork();
        if (daemon < 0) std.c._exit(127);
        if (daemon > 0) std.c._exit(0);
        if (std.c.dup2(null_fd, 0) < 0 or std.c.dup2(null_fd, 1) < 0 or std.c.dup2(null_fd, 2) < 0) std.c._exit(127);
        if (null_fd <= 2 and std.c.fcntl(null_fd, std.c.F.SETFD, @as(c_int, 0)) < 0) std.c._exit(127);
        // Do not inherit a client's session locks, pipes, or GUI descriptors.
        if (std.os.linux.errno(std.os.linux.close_range(3, std.math.maxInt(std.c.fd_t), .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) {
            var fd: std.c.fd_t = 3;
            while (fd < close_limit) : (fd += 1) _ = std.c.close(fd);
        }
        _ = std.c.execve(argv[0].?, argv, envp);
        std.c._exit(127);
    }
    var status: c_int = 0;
    while (std.c.waitpid(child, &status, 0) < 0) {
        if (std.c.errno(-1) != .INTR) return error.DaemonLaunchFailed;
    }
    if (status != 0) return error.DaemonLaunchFailed;
}

fn launchWindows(alloc: Allocator, args: []const []const u8) !void {
    const windows = std.os.windows;
    const executable = args[0];
    const executable_w = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, executable);
    defer alloc.free(executable_w);
    // An executable path cannot contain a quote. It cannot end in a separator,
    // so quoting argv[0] needs no trailing-backslash doubling.
    if (std.mem.findScalar(u8, executable, '"') != null) return error.InvalidDaemonExecutable;
    var command: std.Io.Writer.Allocating = .init(alloc);
    defer command.deinit();
    for (args, 0..) |arg, i| {
        if (i != 0) try command.writer.writeByte(' ');
        try appendWindowsArg(&command.writer, arg);
    }
    const command_w = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, command.written());
    defer alloc.free(command_w);
    var environment = try io_mod.cloneEnvironMap(alloc);
    defer environment.deinit();
    const block = try environment.createWindowsBlock(alloc, .{ .zig_progress_handle = windows.INVALID_HANDLE_VALUE });
    defer block.deinit(alloc);
    var startup = std.mem.zeroes(windows.STARTUPINFOW);
    startup.cb = @sizeOf(windows.STARTUPINFOW);
    var process: windows.PROCESS.INFORMATION = undefined;
    if (!windows.kernel32.CreateProcessW(executable_w.ptr, command_w.ptr, null, null, .FALSE, .{
        .detached_process = true,
        .create_new_process_group = true,
        .create_breakaway_from_job = true,
        .create_unicode_environment = true,
    }, block.slice.ptr, null, &startup, &process).toBool()) return error.DaemonLaunchFailed;
    windows.CloseHandle(process.hThread);
    windows.CloseHandle(process.hProcess);
}

fn appendWindowsArg(writer: *std.Io.Writer, arg: []const u8) !void {
    try writer.writeByte('"');
    var backslashes: usize = 0;
    for (arg) |byte| {
        if (byte == '\\') {
            backslashes += 1;
            continue;
        }
        try writer.splatByteAll('\\', if (byte == '"') backslashes * 2 + 1 else backslashes);
        backslashes = 0;
        try writer.writeByte(byte);
    }
    try writer.splatByteAll('\\', backslashes * 2);
    try writer.writeByte('"');
}

test "concurrent launchers converge through the real daemon lock and endpoint" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon launch fixtures require Linux or macOS");
    const alloc = std.testing.allocator;
    const worker_count = 4;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    const socket_path = try endpoint.path(alloc);
    defer alloc.free(socket_path);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), std.fs.path.dirname(socket_path).?) catch {};

    const Shared = struct {
        alloc: Allocator,
        failures_seen: std.atomic.Value(usize) = .init(0),
        candidates_attempted: std.atomic.Value(usize) = .init(0),
        winners: std.atomic.Value(usize) = .init(0),
        losers: std.atomic.Value(usize) = .init(0),
        all_failed: std.Io.Event = .unset,
        all_attempted: std.Io.Event = .unset,
        workers_finished: std.atomic.Value(usize) = .init(0),
        all_finished: std.Io.Event = .unset,
        stopping: std.atomic.Value(bool) = .init(false),

        fn attempted(self: *@This()) void {
            if (self.candidates_attempted.fetchAdd(1, .acq_rel) + 1 == worker_count) self.all_attempted.set(io_mod.getIo());
        }
    };
    const Candidate = struct {
        shared: *Shared,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
                self.shared.stopping.store(true, .release);
                self.shared.all_failed.set(io_mod.getIo());
                self.shared.all_attempted.set(io_mod.getIo());
            };
        }

        fn serve(self: *@This()) !void {
            var listener = endpoint.Listener.init(self.shared.alloc) catch |err| {
                self.shared.attempted();
                if (err == error.LockBusy) {
                    _ = self.shared.losers.fetchAdd(1, .acq_rel);
                    return;
                }
                return err;
            };
            defer listener.close();
            _ = self.shared.winners.fetchAdd(1, .acq_rel);
            self.shared.attempted();
            // The winner retains the actual lock until every competitor has
            // attempted startup, so a later winner cannot mask a broken race.
            self.shared.all_attempted.waitUncancelable(io_mod.getIo());
            var pid: [4]u8 = undefined;
            std.mem.writeInt(u32, &pid, @intCast(std.c.getpid()), .little);
            var accepted: usize = 0;
            while (accepted < worker_count and !self.shared.stopping.load(.acquire)) {
                var stream = listener.accept() catch |err| {
                    if (err == error.WouldBlock) continue;
                    return err;
                };
                defer stream.close();
                try stream.writeAll(&pid);
                accepted += 1;
            }
        }
    };
    const Worker = struct {
        shared: *Shared,
        candidate: Candidate,
        failure: ?anyerror = null,
        pid: ?u32 = null,

        fn run(self: *@This()) void {
            defer if (self.shared.workers_finished.fetchAdd(1, .acq_rel) + 1 == worker_count) self.shared.all_finished.set(io_mod.getIo());
            self.exercise() catch |err| {
                self.failure = err;
                self.shared.stopping.store(true, .release);
                self.shared.all_failed.set(io_mod.getIo());
                self.shared.all_attempted.set(io_mod.getIo());
            };
        }

        fn exercise(self: *@This()) !void {
            var state: Convergence = .{ .started_ms = 100 };
            if (endpoint.connect(self.shared.alloc)) |connected| {
                var stream = connected;
                stream.close();
                return error.TestUnexpectedResult;
            } else |err| if (!isUnavailable(err)) return err;
            try std.testing.expect(state.afterFailure(100) == .launch);
            if (self.shared.failures_seen.fetchAdd(1, .acq_rel) + 1 == worker_count) self.shared.all_failed.set(io_mod.getIo());
            self.shared.all_failed.waitUncancelable(io_mod.getIo());
            const candidate_thread = try io_mod.spawnThread(.{}, Candidate.run, .{&self.candidate});
            // A client does not observe the lifetime of its own candidate:
            // losing candidates exit while that client connects to the winner.
            defer candidate_thread.join();
            errdefer self.shared.stopping.store(true, .release);
            // Inject retry time, then use listener readiness to order the
            // real connection instead of polling the clock or sleeping.
            try std.testing.expectEqual(@as(u64, connect_interval_ms), state.afterFailure(101).wait_ms);
            self.shared.all_attempted.waitUncancelable(io_mod.getIo());
            if (self.shared.stopping.load(.acquire)) return error.DaemonConnectTimeout;
            var stream = try endpoint.connect(self.shared.alloc);
            defer stream.close();
            var pid_bytes: [4]u8 = undefined;
            var count: usize = 0;
            while (count < pid_bytes.len) {
                const read_count = try stream.read(pid_bytes[count..]);
                if (read_count == 0) return error.DaemonDisconnected;
                count += read_count;
            }
            self.pid = std.mem.readInt(u32, &pid_bytes, .little);
        }
    };

    var shared: Shared = .{ .alloc = alloc };
    var workers: [worker_count]Worker = undefined;
    var threads: [worker_count]?std.Thread = @splat(null);
    defer {
        shared.stopping.store(true, .release);
        shared.all_failed.set(io_mod.getIo());
        shared.all_attempted.set(io_mod.getIo());
        for (threads) |thread| if (thread) |running| running.join();
    }
    for (&workers, &threads) |*worker, *thread| {
        worker.* = .{ .shared = &shared, .candidate = .{ .shared = &shared } };
        thread.* = try io_mod.spawnThread(.{}, Worker.run, .{worker});
    }
    // Retain the real convergence deadline without reading the real clock.
    try shared.all_finished.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .clock = .awake,
        .raw = .fromMilliseconds(launch_timeout_ms),
    } });
    for (&threads) |*thread| {
        thread.*.?.join();
        thread.* = null;
    }
    for (workers) |worker| {
        if (worker.failure) |err| return err;
        if (worker.candidate.failure) |err| return err;
        try std.testing.expectEqual(@as(?u32, @as(u32, @intCast(std.c.getpid()))), worker.pid);
    }
    try std.testing.expectEqual(@as(usize, 1), shared.winners.load(.acquire));
    try std.testing.expectEqual(@as(usize, worker_count - 1), shared.losers.load(.acquire));
}

test "launcher deadline is absolute and bounds the final retry sleep" {
    var state: Convergence = .{ .started_ms = 100 };
    try std.testing.expect(state.afterFailure(100) == .launch);
    try std.testing.expectEqual(@as(u64, 3), state.afterFailure(3_097).wait_ms);
    try std.testing.expect(state.afterFailure(3_100) == .timeout);
    try std.testing.expect(state.afterFailure(4_000) == .timeout);
}

test "launcher reports an exec failure before waiting for the endpoint" {
    if (comptime !has_unix_spawn) return test_tier.skip(.platform_unsupported, "spawn with descriptor isolation requires macOS or glibc 2.34+");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const missing = try std.fs.path.join(alloc, &.{ dir, "no-daemon-here" });
    defer alloc.free(missing);
    try std.testing.expectError(error.DaemonLaunchFailed, launchUnix(alloc, &.{missing}));
}

test "launcher isolates inherited descriptors and reaps an exited child" {
    if (comptime !has_unix_spawn) return test_tier.skip(.platform_unsupported, "spawn with descriptor isolation requires macOS or glibc 2.34+");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    const result_path = try std.fmt.allocPrintSentinel(alloc, "{s}/result", .{dir}, 0);
    defer alloc.free(result_path);
    const fd = std.c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    try std.testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    // Give the child a real non-CLOEXEC descriptor it must not inherit.
    const inherited_fd = std.c.fcntl(fd, std.c.F.DUPFD, @as(c_int, 32));
    try std.testing.expect(inherited_fd >= 32);
    defer _ = std.c.close(inherited_fd);
    const fd_path = try std.fmt.allocPrintSentinel(alloc, "/dev/fd/{d}", .{inherited_fd}, 0);
    defer alloc.free(fd_path);
    const argv = [_:null]?[*:0]const u8{
        "/bin/sh", "-c",
        "test /dev/null -ef /dev/fd/0 && test /dev/null -ef /dev/fd/1 && " ++
            "test /dev/null -ef /dev/fd/2 && test ! -e \"$2\" && " ++
            "printf '%s\\n' \"$LAUNCHER_TEST\" > \"$1\"",
        "sh",      result_path,
        fd_path,
    };
    const envp = [_:null]?[*:0]const u8{"LAUNCHER_TEST=spawned"};
    var reaped: std.Io.Event = .unset;
    const pid = try SpawnReaper.launch(&argv, &envp, &reaped);
    reaped.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .clock = .awake,
        .raw = .fromMilliseconds(launch_timeout_ms),
    } }) catch return error.DaemonChildNotReaped;
    try std.testing.expect(std.c.kill(pid, @enumFromInt(0)) != 0);
    try std.testing.expectEqual(std.c.E.SRCH, std.c.errno(-1));
    const result = try tmp.dir.readFileAlloc(io_mod.getIo(), "result", alloc, .limited(32));
    defer alloc.free(result);
    try std.testing.expectEqualStrings("spawned\n", result);
}

test "probe of a daemon that retires with the connection still queued retries convergence" {
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint fixtures require Linux or macOS");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    const socket_path = try endpoint.path(alloc);
    defer alloc.free(socket_path);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), std.fs.path.dirname(socket_path).?) catch {};
    // The idle server closes its listener without accepting the queued client.
    var listener = try endpoint.Listener.init(alloc);
    var stream = try endpoint.connect(alloc);
    defer stream.close();
    listener.close();
    try std.testing.expect(try probeExisting(alloc, &stream, true, monotonicMs() +| launch_timeout_ms) == .retiring);
}

test "benchmark invocations cannot launch or even resolve a daemon endpoint" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.DaemonLaunchDisabled, ensureDaemon(alloc, .{ .bench = true }));
}
