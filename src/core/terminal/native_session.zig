const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const contracts = @import("contracts.zig");
const terminal_engine = @import("engine.zig");
const shell_resolver = @import("shell_resolver.zig");
const terminal_store = @import("store.zig");
const tmux_session = @import("tmux_session.zig");
const host_capabilities = @import("../hosts/host.zig");
const session_layout = @import("../session/session_layout.zig");
const process_identity = @import("../execution/process_identity.zig");
const managed_execution_contract = @import("../execution/managed_execution_contract.zig");
const process_provider_mod = @import(
    "../execution/process_provider.zig",
);
const process_tree = @import("../execution/process_tree.zig");
const command_runner = @import("../execution/command_runner.zig");
const io_mod = @import("../shared/io.zig");
const test_config = @import("../config/test_config.zig");
const workspace_coordination = @import("../workspace/workspace_coordination.zig");
const self_exe = @import("../shared/self_exe.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

const launcher_mode = "--reirin-internal-terminal-launcher";
const control_mode = "--reirin-internal-terminal-control";

const max_sessions = managed_execution_contract.max_live_entries;

const max_read_bytes: usize = 64 * 1024;
const launcher_config_bytes: usize = contracts.max_host_frame_bytes + contracts.max_command_bytes * 6 +
    contracts.max_authority_text_bytes * 2 +
    contracts.max_shell_path_bytes * 2 +
    4096;
const wait_poll_ns: u64 = 5 * std.time.ns_per_ms;
const graceful_close_ms: i64 = 800;
const control_poll_ms: i32 = 50;
const marker_frame_timeout_ms: i64 = 5_000;
const marker_ack_timeout_ms: i64 = tmux_session.marker_acknowledgement_timeout_ms;
const command_release_byte: u8 = 2;
const control_nonce_len: usize = 32;
const marker_frame_len: usize = control_nonce_len + 1;
const private_file_permissions = std.Io.File.Permissions.fromMode(0o600);
const default_dimensions: contracts.Dimensions = .{
    .rows = 24,
    .columns = 80,
};
const ioctl_set_controlling_terminal: c_int = switch (builtin.os.tag) {
    .macos => 0x20007461,
    .linux => @intCast(std.os.linux.T.IOCSCTTY),
    else => 0,
};
const ioctl_set_window_size: c_int = switch (builtin.os.tag) {
    .macos => @bitCast(@as(u32, 0x80087467)),
    .linux => @intCast(std.os.linux.T.IOCSWINSZ),
    else => 0,
};

const control_frame_len: usize = 5;
const ControlKind = enum(u8) {
    prepared = 1,
    shell_ready = 2,
    command_started = 3,
    command_exited = 4,
    command_signal = 5,
    startup_failed = 6,
    invalid_term = 7,
};

const StartupFailure = enum(u32) {
    shell_unavailable = 1,
    profile_failed = 2,
    control_failed = 3,
};

const MarkerKind = enum(u8) {
    shell_ready = 1,
    command_started = 2,
};

const LauncherConfig = struct {
    argv: []const []const u8,
    cwd: []const u8,
    workspace_root: []const u8,
    dimensions: contracts.Dimensions,
    control_path: []const u8,
    control_nonce: []const u8,
    bootstrap_path: []const u8,
    bootstrap: []const u8,
    command_path: ?[]const u8,
    command: ?[]const u8,
    environment: ?[]const contracts.EnvironmentVariable = null,
};

const LauncherWatchdog = struct {
    child_pid: std.posix.pid_t,
    done: std.atomic.Value(bool) = .init(false),
    command_released: std.atomic.Value(bool) = .init(false),
    host_closed: std.atomic.Value(bool) = .init(false),

    fn run(self: *LauncherWatchdog) void {
        var poll_fds = [_]std.posix.pollfd{.{
            .fd = std.posix.STDIN_FILENO,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        while (!self.done.load(.acquire)) {
            poll_fds[0].revents = 0;
            _ = std.posix.poll(&poll_fds, control_poll_ms) catch |err| {
                telemetry.log(.err, "terminal_host", .{}, "launcher watchdog poll failed pid={d} err={s}", .{ self.child_pid, @errorName(err) });
                self.host_closed.store(true, .release);
                _ = std.c.kill(-self.child_pid, std.c.SIG.KILL);
                return;
            };
            if (poll_fds[0].revents == 0) continue;
            var byte: [1]u8 = undefined;
            const count = std.posix.read(std.posix.STDIN_FILENO, &byte) catch |err| blk: {
                telemetry.log(.err, "terminal_host", .{}, "launcher watchdog read failed pid={d} err={s}", .{ self.child_pid, @errorName(err) });
                break :blk 0;
            };
            if (count != 0) {
                if (byte[0] == command_release_byte) {
                    self.command_released.store(true, .release);
                }
                continue;
            }
            self.host_closed.store(true, .release);
            if (!self.done.load(.acquire)) {
                _ = std.c.kill(-self.child_pid, std.c.SIG.KILL);
            }
            return;
        }
    }
};

const ControlPhase = enum {
    awaiting_shell,
    shell_ready,
    command_started,
};

const LauncherControl = struct {
    server: *std.Io.net.Server,
    control_path: []const u8,
    bootstrap_path: []const u8,
    nonce: []const u8,
    command_path: ?[]const u8,
    child_pid: std.posix.pid_t,
    watchdog: *LauncherWatchdog,
    done: std.atomic.Value(bool) = .init(false),
    phase: ControlPhase = .awaiting_shell,
    failed: bool = false,

    fn run(self: *LauncherControl) void {
        self.runInner() catch |err| {
            telemetry.log(.err, "terminal_host", .{}, "launcher control failed pid={d} err={s}", .{ self.child_pid, @errorName(err) });
            self.failed = true;
        };
    }

    fn runInner(self: *LauncherControl) !void {
        var poll_fds = [_]std.posix.pollfd{.{
            .fd = self.server.socket.handle,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        while (!self.done.load(.acquire)) {
            poll_fds[0].revents = 0;
            _ = try std.posix.poll(&poll_fds, control_poll_ms);
            if (poll_fds[0].revents == 0) continue;

            var stream = self.server.accept(io_mod.getIo()) catch |err| switch (err) {
                error.ConnectionAborted, error.WouldBlock => continue,
                else => return err,
            };
            defer stream.close(io_mod.getIo());
            var bytes: [marker_frame_len]u8 = undefined;
            receiveSocketExact(
                stream.socket,
                &bytes,
                marker_frame_timeout_ms,
            ) catch continue;
            if (!std.mem.eql(
                u8,
                self.nonce,
                bytes[0..control_nonce_len],
            )) continue;
            const kind: MarkerKind = switch (bytes[control_nonce_len]) {
                1 => .shell_ready,
                2 => .command_started,
                else => continue,
            };
            if (!try self.acceptMarker(kind)) continue;
            const finished = self.phase == .command_started or
                (self.phase == .shell_ready and self.command_path == null);
            if (finished) {
                std.Io.Dir.deleteFileAbsolute(
                    io_mod.getIo(),
                    self.control_path,
                ) catch {};
            }
            try writeAllFd(stream.socket.handle, &.{1}, false);
            if (finished) {
                return;
            }
        }
    }

    fn acceptMarker(
        self: *LauncherControl,
        kind: MarkerKind,
    ) !bool {
        switch (kind) {
            .shell_ready => {
                if (self.phase != .awaiting_shell) return false;
                setEcho(std.posix.STDOUT_FILENO, true) catch |err| {
                    telemetry.log(.warn, "terminal_host", .{}, "terminal echo restore failed err={s}", .{@errorName(err)});
                };
                std.Io.Dir.deleteFileAbsolute(
                    io_mod.getIo(),
                    self.bootstrap_path,
                ) catch {};
                try writeControlFd(
                    std.posix.STDERR_FILENO,
                    .shell_ready,
                    @intCast(self.child_pid),
                );
                self.phase = .shell_ready;
            },
            .command_started => {
                if (self.phase != .shell_ready or
                    self.command_path == null) return false;
                std.Io.Dir.deleteFileAbsolute(
                    io_mod.getIo(),
                    self.command_path.?,
                ) catch {};
                try writeControlFd(
                    std.posix.STDERR_FILENO,
                    .command_started,
                    @intCast(self.child_pid),
                );
                while (!self.watchdog.command_released.load(.acquire)) {
                    if (self.watchdog.host_closed.load(.acquire)) {
                        return error.LauncherHostClosed;
                    }
                    try io_mod.sleep(wait_poll_ns);
                }
                self.phase = .command_started;
            },
        }
        return true;
    }
};

const WorkTracker = struct {
    context: ?*anyopaque,
    update_fn: *const fn (?*anyopaque, bool) void,

    fn update(self: WorkTracker, live: bool) void {
        self.update_fn(self.context, live);
    }
};

fn isSupported() bool {
    return host_capabilities.terminalSupportForOs(builtin.os.tag).isSupported();
}

pub fn isLauncherModeRaw(raw_args: []const [*:0]const u8) bool {
    return raw_args.len == 2 and
        std.mem.eql(u8, std.mem.sliceTo(raw_args[1], 0), launcher_mode);
}

pub fn isControlModeRaw(raw_args: []const [*:0]const u8) bool {
    return raw_args.len == 5 and
        std.mem.eql(u8, std.mem.sliceTo(raw_args[1], 0), control_mode);
}

pub fn runControlMarker(raw_args: []const [*:0]const u8) !void {
    if (comptime !isSupported()) return error.TerminalHostUnsupported;
    if (!isControlModeRaw(raw_args)) return error.InvalidControlMarker;
    const control_path = std.mem.sliceTo(raw_args[2], 0);
    const nonce = std.mem.sliceTo(raw_args[3], 0);
    const event = std.mem.sliceTo(raw_args[4], 0);
    if (nonce.len != control_nonce_len) return error.InvalidControlMarker;
    const kind: MarkerKind =
        if (std.mem.eql(u8, event, "shell-ready"))
            .shell_ready
        else if (std.mem.eql(u8, event, "command-started"))
            .command_started
        else
            return error.InvalidControlMarker;

    const tmux_failure = if (std.mem.startsWith(
        u8,
        control_path,
        "/tmp/reirin-tmux-marker-",
    ))
        test_config.get().terminal_test_tmux_marker_failure
    else
        null;
    if (tmux_failure) |failure| {
        if (std.mem.eql(u8, failure, "child-exit")) {
            return error.InjectedTmuxMarkerChildExit;
        }
        if (std.mem.eql(u8, failure, "no-peer")) {
            while (true) try io_mod.sleep(wait_poll_ns);
        }
    }

    var bytes: [marker_frame_len]u8 = @splat(0);
    @memcpy(bytes[0..control_nonce_len], nonce);
    bytes[control_nonce_len] = @intFromEnum(kind);
    const address = try std.Io.net.UnixAddress.init(control_path);
    var stream = try address.connect(io_mod.getIo());
    defer stream.close(io_mod.getIo());
    if (tmux_failure) |failure| {
        if (std.mem.eql(u8, failure, "silent-peer")) {
            while (true) try io_mod.sleep(wait_poll_ns);
        }
        if (std.mem.eql(u8, failure, "partial-marker")) {
            try writeAllFd(
                stream.socket.handle,
                bytes[0 .. bytes.len / 2],
                false,
            );
            while (true) try io_mod.sleep(wait_poll_ns);
        }
        if (std.mem.eql(u8, failure, "invalid-nonce")) {
            bytes[0] ^= 1;
            try writeAllFd(stream.socket.handle, &bytes, false);
            while (true) try io_mod.sleep(wait_poll_ns);
        }
    }
    try writeAllFd(stream.socket.handle, &bytes, false);
    var ack: [1]u8 = undefined;
    try receiveSocketExact(stream.socket, &ack, marker_ack_timeout_ms);
    if (ack[0] != 1) return error.ControlMarkerRejected;
}

fn writePrivateLauncherFile(path: []const u8, bytes: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(
        io_mod.getIo(),
        path,
        .{
            .exclusive = true,
            .permissions = private_file_permissions,
        },
    );
    errdefer std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch {};
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), bytes);
}

pub fn runLauncher(alloc: Allocator) !void {
    if (comptime !isSupported()) return error.TerminalHostUnsupported;

    var length_bytes: [4]u8 = undefined;
    try readExactFd(std.posix.STDIN_FILENO, &length_bytes);
    const config_len = std.mem.readInt(u32, &length_bytes, .little);
    if (config_len == 0 or config_len > launcher_config_bytes) {
        return error.InvalidLauncherConfig;
    }
    const config_bytes = try alloc.alloc(u8, config_len);
    defer mem_utils.free(alloc, config_bytes);
    try readExactFd(std.posix.STDIN_FILENO, config_bytes);
    var parsed = try std.json.parseFromSlice(
        LauncherConfig,
        alloc,
        config_bytes,
        .{ .allocate = .alloc_always },
    );
    defer parsed.deinit();
    if (parsed.value.argv.len == 0) return error.InvalidLauncherConfig;
    if (!std.fs.path.isAbsolute(parsed.value.cwd) or
        !std.fs.path.isAbsolute(parsed.value.workspace_root) or
        !std.fs.path.isAbsolute(parsed.value.control_path) or
        !std.fs.path.isAbsolute(parsed.value.bootstrap_path) or
        parsed.value.control_nonce.len != control_nonce_len or
        (parsed.value.command == null) != (parsed.value.command_path == null))
    {
        return error.InvalidLauncherConfig;
    }
    if (parsed.value.command_path) |path| {
        if (!std.fs.path.isAbsolute(path)) return error.InvalidLauncherConfig;
    }
    try parsed.value.dimensions.validate();
    var command_environment: ?std.process.Environ.Map = if (parsed.value.environment) |entries| try contracts.environmentMap(alloc, entries) else null;
    defer if (command_environment) |*map| map.deinit();
    // The launcher outlives the requesting app/turn. Admit before even shell
    // startup files can run, and retain through the shell's actual lifetime.
    var writer_lease = try workspace_coordination.acquire_writer(alloc, parsed.value.workspace_root);
    defer writer_lease.release();

    var bootstrap_created = false;
    defer if (bootstrap_created) {
        std.Io.Dir.deleteFileAbsolute(
            io_mod.getIo(),
            parsed.value.bootstrap_path,
        ) catch {};
    };
    try writePrivateLauncherFile(
        parsed.value.bootstrap_path,
        parsed.value.bootstrap,
    );
    bootstrap_created = true;
    var command_created = false;
    defer if (command_created) {
        std.Io.Dir.deleteFileAbsolute(
            io_mod.getIo(),
            parsed.value.command_path.?,
        ) catch {};
    };
    if (parsed.value.command) |command| {
        try writePrivateLauncherFile(parsed.value.command_path.?, command);
        command_created = true;
    }
    std.Io.Dir.deleteFileAbsolute(
        io_mod.getIo(),
        parsed.value.control_path,
    ) catch {};
    const address = try std.Io.net.UnixAddress.init(parsed.value.control_path);
    var server = try address.listen(io_mod.getIo(), .{});
    defer server.deinit(io_mod.getIo());
    defer std.Io.Dir.deleteFileAbsolute(
        io_mod.getIo(),
        parsed.value.control_path,
    ) catch {};
    try std.Io.Dir.cwd().setFilePermissions(
        io_mod.getIo(),
        parsed.value.control_path,
        private_file_permissions,
        .{ .follow_symlinks = false },
    );

    if (std.c.setsid() < 0) return error.SessionCreationFailed;
    if (std.c.ioctl(
        std.posix.STDOUT_FILENO,
        ioctl_set_controlling_terminal,
        @as(c_int, 0),
    ) < 0) return error.ControllingTerminalFailed;
    try resizeFd(std.posix.STDOUT_FILENO, parsed.value.dimensions);
    try writeControlFd(std.posix.STDERR_FILENO, .prepared, 0);

    var release: [1]u8 = undefined;
    try readExactFd(std.posix.STDIN_FILENO, &release);
    if (release[0] != 1) return error.InvalidLauncherRelease;

    const terminal_file = std.Io.File{
        .handle = std.posix.STDOUT_FILENO,
        .flags = .{ .nonblocking = false },
    };
    var child = std.process.spawn(io_mod.getIo(), .{
        .argv = parsed.value.argv,
        .stdin = .{ .file = terminal_file },
        .stdout = .{ .file = terminal_file },
        .stderr = .{ .file = terminal_file },
        .cwd = .{ .path = parsed.value.cwd },
        .environ_map = if (command_environment) |*map| map else null,
        .pgid = 0,
    }) catch |err| {
        telemetry.log(.err, "terminal_host", .{}, "shell spawn failed err={s}", .{@errorName(err)});
        try writeControlFd(
            std.posix.STDERR_FILENO,
            .startup_failed,
            @intFromEnum(StartupFailure.shell_unavailable),
        );
        return;
    };
    var child_running = true;
    errdefer if (child_running) child.kill(io_mod.getIo());
    const child_pid = child.id orelse return error.ChildIdentityMissing;
    if (tcsetpgrp(std.posix.STDOUT_FILENO, child_pid) != 0) {
        return error.ForegroundProcessGroupFailed;
    }
    var watchdog = LauncherWatchdog{ .child_pid = child_pid };
    var control = LauncherControl{
        .server = &server,
        .control_path = parsed.value.control_path,
        .bootstrap_path = parsed.value.bootstrap_path,
        .nonce = parsed.value.control_nonce,
        .command_path = parsed.value.command_path,
        .child_pid = child_pid,
        .watchdog = &watchdog,
    };
    var control_thread = try io_mod.spawnThread(
        .{},
        LauncherControl.run,
        .{&control},
    );
    var watchdog_thread = io_mod.spawnThread(
        .{},
        LauncherWatchdog.run,
        .{&watchdog},
    ) catch |err| {
        control.done.store(true, .release);
        child.kill(io_mod.getIo());
        child_running = false;
        control_thread.join();
        return err;
    };
    const term = waitLauncherChild(&child) catch |err| {
        watchdog.done.store(true, .release);
        control.done.store(true, .release);
        child.kill(io_mod.getIo());
        child_running = false;
        watchdog_thread.join();
        control_thread.join();
        return err;
    };
    child_running = false;
    watchdog.done.store(true, .release);
    control.done.store(true, .release);
    watchdog_thread.join();
    control_thread.join();
    closeFd(std.posix.STDOUT_FILENO);
    if (control.failed) {
        try writeControlFd(
            std.posix.STDERR_FILENO,
            .startup_failed,
            @intFromEnum(StartupFailure.control_failed),
        );
        return;
    }
    const trusted_term = control.phase == .command_started or
        (control.phase == .shell_ready and parsed.value.command == null);
    if (!trusted_term) {
        try writeControlFd(
            std.posix.STDERR_FILENO,
            .startup_failed,
            @intFromEnum(StartupFailure.profile_failed),
        );
        return;
    }
    switch (term) {
        .exited => |code| try writeControlFd(
            std.posix.STDERR_FILENO,
            .command_exited,
            code,
        ),
        .signal => |signal| try writeControlFd(
            std.posix.STDERR_FILENO,
            .command_signal,
            @intFromEnum(signal),
        ),
        .stopped, .unknown => try writeControlFd(
            std.posix.STDERR_FILENO,
            .invalid_term,
            0,
        ),
    }
}

fn waitLauncherChild(child: *std.process.Child) !std.process.Child.Term {
    const pid = child.id orelse return error.ChildIdentityMissing;
    var observe_stops = true;
    while (true) {
        var status: c_int = undefined;
        const flags: c_int = if (observe_stops) std.c.W.UNTRACED else 0;
        const waited = std.c.waitpid(pid, &status, flags);
        switch (std.c.errno(waited)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.ChildWaitFailed,
        }
        if (waited != pid) return error.ChildWaitFailed;

        const raw_status: u32 = @bitCast(status);
        const term = tmux_session.launcherStatusToTerm(raw_status);
        switch (term) {
            .stopped => |signal| {
                if (signal == std.c.SIG.TTIN or signal == std.c.SIG.TTOU) {
                    try tmux_session.signalLauncherProcessGroup(pid, std.c.SIG.CONT);
                    telemetry.log(
                        .warn,
                        "terminal_host",
                        .{},
                        "resumed terminal child after foreground race pid={d}",
                        .{pid},
                    );
                } else {
                    observe_stops = false;
                }
                continue;
            },
            .exited, .signal, .unknown => {},
        }

        std.debug.assert(child.stdin == null);
        std.debug.assert(child.stdout == null);
        std.debug.assert(child.stderr == null);
        child.id = null;
        return term;
    }
}

pub const Registry = if (isSupported()) SupportedRegistry else UnsupportedRegistry;

const UnsupportedRegistry = struct {
    alloc: Allocator,

    pub fn init(
        alloc: Allocator,
        _: WorkTracker,
        _: *terminal_store.ProfileStore,
        _: []const u8,
        _: []const u8,
        _: []const u8,
    ) !UnsupportedRegistry {
        return .{ .alloc = alloc };
    }

    pub fn shutdownSessionsOnly(_: *UnsupportedRegistry) void {}

    pub fn deinit(self: *UnsupportedRegistry) void {
        self.* = undefined;
    }

    pub fn executeAuthorized(
        self: *UnsupportedRegistry,
        request: contracts.ActionRequest,
        _: *const std.atomic.Value(bool),
    ) Allocator.Error!contracts.OwnedResult {
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .failure = .{
                .action = request.action(),
                .code = .unsupported_host,
            } },
        ) catch return error.OutOfMemory;
    }

    pub fn cancelAuthorized(
        _: *UnsupportedRegistry,
        _: []const u8,
        _: contracts.AuthorityClaim,
    ) !void {}
};

const SupportedRegistry = struct {
    alloc: Allocator,
    tracker: WorkTracker,
    profile: *terminal_store.ProfileStore,
    host_identity: []const u8,
    durable_root: []const u8,
    transport_root: []const u8,
    mutex: std.Io.Mutex = .init,
    sessions: [max_sessions]?*Session = @splat(null),
    references: [max_sessions]usize = @splat(0),
    recycle_cursor: usize = 0,
    recovery: ?terminal_store.RecoveredList = null,

    pub fn init(
        alloc: Allocator,
        tracker: WorkTracker,
        profile: *terminal_store.ProfileStore,
        host_identity: []const u8,
        durable_root: []const u8,
        transport_root: []const u8,
    ) !SupportedRegistry {
        var registry = SupportedRegistry{
            .alloc = alloc,
            .tracker = tracker,
            .profile = profile,
            .host_identity = host_identity,
            .durable_root = durable_root,
            .transport_root = transport_root,
        };
        errdefer registry.deinitRecoveryAttempt();
        var recovered = try profile.recover(host_identity, profile.clock_ms());
        var recovered_owned = true;
        errdefer if (recovered_owned) recovered.deinit();
        for (recovered.sessions.items) |*durable| {
            if (!(try durable.close_cleanup_pending())) continue;
            try finalizeRecoveredCloseBackend(
                alloc,
                profile.process_provider,
                durable_root,
                transport_root,
                durable.record,
            );
            try durable.finish_close(profile.clock_ms());
        }
        while (recovered.sessions.pop()) |recovered_session| {
            var durable = recovered_session;
            var durable_owned = true;
            defer if (durable_owned) durable.deinit();
            if (durable.record.backend == .tmux and
                (durable.record.lifecycle == .starting or
                    durable.record.lifecycle == .running))
            {
                durable_owned = false;
                try registry.recoverTmux(durable);
                continue;
            }
            if (durable.record.backend == .tmux) {
                tmux_session.cleanupOwnedNamespace(
                    alloc,
                    profile.process_provider,
                    durable_root,
                    transport_root,
                    durable.record.backend_identity,
                );
            }
        }
        registry.recovery = recovered;
        recovered_owned = false;
        return registry;
    }

    fn recoverTmux(
        self: *SupportedRegistry,
        durable: terminal_store.DurableSession,
    ) !void {
        const session = try self.alloc.create(Session);
        var initialized = false;
        defer if (!initialized) self.alloc.destroy(session);
        session.* = try Session.initRecovered(
            self.alloc,
            self.tracker,
            durable,
        );
        initialized = true;
        var session_owned = true;
        defer if (session_owned) {
            session.deinitRecoveryAttempt();
            self.alloc.destroy(session);
        };
        try self.profile.register_resident(&session.durable);
        const slot = self.reserve(session) orelse return error.CapacityExceeded;
        std.debug.assert(slot.evicted == null);
        var reserved = true;
        defer if (reserved) self.removeOwned(slot.index, session);
        session.markLive();
        const remains_live = session.recoverTmux(
            self.durable_root,
            self.transport_root,
        ) catch |err| {
            telemetry.log(
                .warn,
                "terminal_host",
                .{},
                "tmux recovery deferred id={s} err={s}",
                .{ session.id, @errorName(err) },
            );
            session.markNotLive();
            if (!definitiveTmuxRecoveryLoss(err)) return err;
            session.cleanupDefinitiveTmuxRecoveryAttempt() catch |cleanup_err| {
                telemetry.log(
                    .warn,
                    "terminal_host",
                    .{},
                    "tmux definitive recovery cleanup deferred id={s} err={s}",
                    .{ session.id, @errorName(cleanup_err) },
                );
                return cleanup_err;
            };
            session.markLost();
            return;
        };
        if (!remains_live) {
            session.markNotLive();
            return;
        }
        self.releaseReference(slot.index, session);
        reserved = false;
        session_owned = false;
    }

    /// Kills every live session's process without freeing any session state.
    ///
    /// For a host that must exit while client threads are still running: those
    /// threads may hold session pointers, so nothing here may be destroyed, but
    /// the child processes still have to be signalled or they outlive the host
    /// that owns them. `deinit` does both; this does only the half that is safe
    /// while other threads are reading.
    pub fn shutdownSessionsOnly(self: *SupportedRegistry) void {
        const zio = io_mod.getIo();
        // Take a reference on every live session before releasing the lock.
        // A bare pointer copy would not stop a client that still holds the
        // registry from recycling a reference-free slot and destroying the
        // session this loop is about to signal, which is the use-after-free
        // this drain exists to prevent. Recycling skips a referenced slot.
        var pinned: [max_sessions]?*Session = @splat(null);
        self.mutex.lockUncancelable(zio);
        for (&self.sessions, 0..) |*entry, index| {
            const session = entry.* orelse continue;
            self.references[index] += 1;
            pinned[index] = session;
        }
        self.mutex.unlock(zio);

        for (&pinned, 0..) |maybe_session, index| {
            const session = maybe_session orelse continue;
            session.shutdown();
            self.releaseReference(index, session);
        }
    }

    pub fn deinit(self: *SupportedRegistry) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        var sessions = self.sessions;
        self.sessions = @splat(null);
        self.mutex.unlock(zio);

        for (&sessions) |*entry| {
            const session = entry.* orelse continue;
            session.shutdown();
        }
        for (&sessions) |*entry| {
            const session = entry.* orelse continue;
            session.deinit();
            self.alloc.destroy(session);
        }
        if (self.recovery) |*recovered| recovered.deinit();
        self.* = undefined;
    }

    fn deinitRecoveryAttempt(self: *SupportedRegistry) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        var sessions = self.sessions;
        self.sessions = @splat(null);
        self.mutex.unlock(zio);

        for (&sessions) |*entry| {
            const session = entry.* orelse continue;
            session.deinitRecoveredRegistryAttempt();
            self.alloc.destroy(session);
        }
        if (self.recovery) |*recovered| recovered.deinit();
        self.* = undefined;
    }

    pub fn executeAuthorized(
        self: *SupportedRegistry,
        request: contracts.ActionRequest,
        cancelled: *const std.atomic.Value(bool),
    ) Allocator.Error!contracts.OwnedResult {
        return switch (request) {
            .start => |value| self.start(value, cancelled),
            .read => |value| self.read(value),
            .screen => |value| self.screen(value),
            .write => |value| self.write(value, cancelled),
            .wait => |value| self.wait(value, cancelled),
            .inspect => |value| self.inspect(value),
            .list => |value| self.list(value),
            .resize => |value| self.withSession(
                .resize,
                value.session_id,
                resizeAction,
                .{value},
            ),
            .signal => |value| self.withSession(
                .signal,
                value.session_id,
                signalAction,
                .{value},
            ),
            .close => |value| self.close(value),
        };
    }

    pub fn cancelAuthorized(
        self: *SupportedRegistry,
        session_id: []const u8,
        claim: contracts.AuthorityClaim,
    ) !void {
        if (self.find(session_id)) |reference| {
            defer self.releaseReference(reference.index, reference.session);
            try reference.session.durable.cancel_claim(
                claim,
                self.profile.clock_ms(),
            );
            return;
        }

        if (test_config.get().terminal_test_fail_cancellation_open orelse false) {
            return error.InjectedCancellationOpenFailure;
        }
        const durable = try self.profile.open_terminal(session_id);
        defer self.profile.release_terminal(durable);
        try durable.cancel_claim(claim, self.profile.clock_ms());
    }

    fn read(
        self: *SupportedRegistry,
        request: contracts.ReadRequest,
    ) Allocator.Error!contracts.OwnedResult {
        if (self.find(request.session_id)) |reference| {
            defer self.releaseReference(reference.index, reference.session);
            return readAction(reference.session, request) catch |err|
                self.actionError(.read, request.session_id, err);
        }
        const durable = self.profile.open_terminal(request.session_id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.read, .session_not_found, request.session_id);
        };
        defer self.profile.release_terminal(durable);
        const authorization = durable.authorize(
            request.authority.?,
            .read,
        ) catch |err| return self.actionError(.read, request.session_id, err);
        var page = durable.read(self.alloc, request.cursor, max_read_bytes) catch |err| {
            return self.actionError(.read, request.session_id, err);
        };
        defer page.deinit(self.alloc);
        const facts = projectedFacts(durable.facts(), authorization);
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .read = .{
                .session = facts,
                .output = page.output,
                .raw_range = page.range,
            } } },
        ) catch return error.OutOfMemory;
    }

    fn inspect(
        self: *SupportedRegistry,
        request: contracts.SessionRequest,
    ) Allocator.Error!contracts.OwnedResult {
        if (self.find(request.session_id)) |reference| {
            defer self.releaseReference(reference.index, reference.session);
            return inspectAction(reference.session, request) catch |err|
                self.actionError(.inspect, request.session_id, err);
        }
        const durable = self.profile.open_terminal(request.session_id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.inspect, .session_not_found, request.session_id);
        };
        defer self.profile.release_terminal(durable);
        const authorization = durable.authorize(
            request.authority.?,
            .inspect,
        ) catch |err| return self.actionError(.inspect, request.session_id, err);
        const facts = projectedFacts(durable.facts(), authorization);
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .inspect = .{
                .session = facts,
                .shell = durable.record.shell,
                .cwd = durable.record.cwd,
                .command = durable.record.command,
            } } },
        ) catch return error.OutOfMemory;
    }

    fn screen(
        self: *SupportedRegistry,
        request: contracts.SessionRequest,
    ) Allocator.Error!contracts.OwnedResult {
        if (self.find(request.session_id)) |reference| {
            defer self.releaseReference(reference.index, reference.session);
            return screenAction(reference.session, request) catch |err|
                self.actionError(.screen, request.session_id, err);
        }
        const durable = self.profile.open_terminal(request.session_id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.screen, .session_not_found, request.session_id);
        };
        defer self.profile.release_terminal(durable);
        const authorization = durable.authorize(
            request.authority.?,
            .screen,
        ) catch |err| return self.actionError(.screen, request.session_id, err);
        return screenDurable(self.alloc, durable, authorization) catch |err|
            self.actionError(.screen, request.session_id, err);
    }

    fn close(
        self: *SupportedRegistry,
        request: contracts.CloseRequest,
    ) Allocator.Error!contracts.OwnedResult {
        if (self.find(request.session_id)) |reference| {
            defer self.releaseReference(reference.index, reference.session);
            return closeAction(reference.session, request) catch |err|
                self.actionError(.close, request.session_id, err);
        }
        const durable = self.profile.open_terminal(request.session_id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.close, .session_not_found, request.session_id);
        };
        defer self.profile.release_terminal(durable);
        const now_ms = self.profile.clock_ms();
        requireCloseCandidate(
            request.session_id,
            durable.begin_close(request.authority.?, now_ms),
        ) catch |err| return self.actionError(.close, request.session_id, err);
        durable.finish_close(now_ms) catch |err| {
            return self.actionError(.close, request.session_id, err);
        };
        var facts = durable.facts();
        facts.next_actions = .{};
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .close = .{
                .session = facts,
                .policy = request.policy,
            } } },
        ) catch return error.OutOfMemory;
    }

    fn start(
        self: *SupportedRegistry,
        request: contracts.StartRequest,
        cancelled: *const std.atomic.Value(bool),
    ) Allocator.Error!contracts.OwnedResult {
        const persistence = request.persistence orelse
            return self.failure(.start, .authority_denied, null);

        const session_id = try session_layout.generateTerminalSessionId(self.alloc);
        var session_id_owned = true;
        defer if (session_id_owned) mem_utils.free(self.alloc, session_id);
        const session = try self.alloc.create(Session);
        var session_owned = true;
        defer if (session_owned) self.alloc.destroy(session);
        session.* = Session.init(
            self.alloc,
            self.tracker,
            self.profile,
            self.host_identity,
            session_id,
            request,
            persistence,
            self.profile.clock_ms(),
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            telemetry.log(
                .err,
                "terminal_host",
                .{},
                "durable session start rejected err={s}",
                .{@errorName(err)},
            );
            return self.failure(
                .start,
                switch (err) {
                    error.CapacityExceeded => .capacity_exceeded,
                    error.MissingLoginShell => .shell_unavailable,
                    error.RelativeShellPath,
                    error.UnsupportedShell,
                    => .invalid_request,
                    else => .authority_denied,
                },
                null,
            );
        };
        session_id_owned = false;
        self.profile.register_resident(&session.durable) catch {
            session.deinitUnlaunched();
            return error.OutOfMemory;
        };

        const slot = self.reserve(session) orelse {
            session.deinitUnlaunched();
            return self.failure(.start, .capacity_exceeded, null);
        };
        defer self.releaseReference(slot.index, session);
        if (slot.evicted) |evicted| {
            evicted.deinit();
            self.alloc.destroy(evicted);
        }
        session_owned = false;

        session.markLive();
        session.launch(
            request,
            self.durable_root,
            self.transport_root,
        ) catch |err| {
            telemetry.log(
                .err,
                "terminal_host",
                .{},
                "session launch failed id={s} err={s}",
                .{ session.id, @errorName(err) },
            );
            self.removeOwned(slot.index, session);
            if (!session.child_released) {
                session.durable.rollback_unreleased_start() catch |rollback_err| {
                    telemetry.log(
                        .err,
                        "terminal_host",
                        .{},
                        "unreleased start rollback failed id={s} err={s}",
                        .{ session.id, @errorName(rollback_err) },
                    );
                };
            }
            session.deinit();
            self.alloc.destroy(session);
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.start, launchFailureCode(err), null);
        };

        const condition = request.return_when orelse .started;
        const ceiling = request.wait_ceiling_ms orelse 5_000;
        const outcome = session.waitFor(condition, ceiling, cancelled) catch |err| {
            telemetry.log(.err, "terminal_host", .{}, "session start wait failed id={s} err={s}", .{ session.id, @errorName(err) });
            const code = session.startFailureCode();
            session.finalizeBackend();
            return self.failure(.start, code, session.id);
        };
        if (returnOutcomeIsTerminal(outcome)) session.finalizeBackend();
        return session.startResult(outcome, .{
            .actor = persistence.grant.actor,
            .controls = persistence.grant.controls,
        });
    }

    fn write(
        self: *SupportedRegistry,
        request: contracts.WriteRequest,
        cancelled: *const std.atomic.Value(bool),
    ) Allocator.Error!contracts.OwnedResult {
        if (self.find(request.session_id)) |reference| {
            defer self.releaseReference(reference.index, reference.session);
            return writeAction(reference.session, request, cancelled) catch |err| {
                return self.actionError(.write, request.session_id, err);
            };
        }
        if (request.lease != .release) {
            return self.failure(.write, .session_not_found, request.session_id);
        }
        if (cancelled.load(.acquire)) {
            return self.failure(.write, .cancelled, request.session_id);
        }
        const durable = self.profile.open_terminal(request.session_id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.failure(.write, .session_not_found, request.session_id);
        };
        defer self.profile.release_terminal(durable);
        const authorization = durable.release_write_lease(
            request.authority.?,
            self.profile.clock_ms(),
        ) catch |err| return self.actionError(.write, request.session_id, err);
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .write = .{
                .session = projectedFacts(durable.facts(), authorization),
                .accepted_bytes = 0,
            } } },
        ) catch return error.OutOfMemory;
    }

    fn wait(
        self: *SupportedRegistry,
        request: contracts.WaitRequest,
        cancelled: *const std.atomic.Value(bool),
    ) Allocator.Error!contracts.OwnedResult {
        const reference = self.find(request.session_id) orelse {
            if (request.return_when != .exit) {
                return self.failure(.wait, .session_not_found, request.session_id);
            }
            const durable = self.profile.open_terminal(request.session_id) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return self.failure(.wait, .session_not_found, request.session_id);
            };
            defer self.profile.release_terminal(durable);
            const authorization = durable.authorize(
                request.authority.?,
                .wait,
            ) catch |err| return self.actionError(.wait, request.session_id, err);
            const outcome = durable.termination_outcome() orelse
                return self.failure(.wait, .session_not_found, request.session_id);
            return contracts.OwnedResult.init(
                self.alloc,
                .{ .success = .{ .wait = .{
                    .session = projectedFacts(durable.facts(), authorization),
                    .outcome = outcome,
                } } },
            ) catch return error.OutOfMemory;
        };
        defer self.releaseReference(reference.index, reference.session);
        const authorization = reference.session.durable.begin_wait(
            request.authority.?,
            self.profile.clock_ms(),
        ) catch |err| return self.actionError(.wait, request.session_id, err);
        const outcome = reference.session.waitFor(
            request.return_when,
            request.safety_ceiling_ms,
            cancelled,
        ) catch |err| {
            telemetry.log(.err, "terminal_host", .{}, "session wait failed id={s} err={s}", .{ request.session_id, @errorName(err) });
            reference.session.durable.finish_wait(
                authorization.actor,
                false,
                self.profile.clock_ms(),
            ) catch |persist_err| {
                telemetry.log(.err, "terminal_host", .{}, "failed wait persistence failed id={s} err={s}", .{ request.session_id, @errorName(persist_err) });
            };
            reference.session.finalizeBackend();
            return self.failure(
                .wait,
                .session_lost,
                request.session_id,
            );
        };
        if (returnOutcomeIsTerminal(outcome)) {
            reference.session.finalizeBackend();
        }
        reference.session.durable.finish_wait(
            authorization.actor,
            outcome == .cancelled,
            self.profile.clock_ms(),
        ) catch |err| return self.actionError(.wait, request.session_id, err);
        return reference.session.waitResult(outcome, authorization);
    }

    fn withSession(
        self: *SupportedRegistry,
        comptime action: contracts.Action,
        session_id: []const u8,
        comptime operation: anytype,
        args: anytype,
    ) Allocator.Error!contracts.OwnedResult {
        const reference = self.find(session_id) orelse
            return self.failure(action, .session_not_found, session_id);
        defer self.releaseReference(reference.index, reference.session);
        return @call(.auto, operation, .{reference.session} ++ args) catch |err| {
            return self.actionError(action, session_id, err);
        };
    }

    fn actionError(
        self: *SupportedRegistry,
        action: contracts.Action,
        session_id: []const u8,
        err: anyerror,
    ) Allocator.Error!contracts.OwnedResult {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        telemetry.log(
            .err,
            "terminal_host",
            .{},
            "session action failed action={s} id={s} err={s}",
            .{ @tagName(action), session_id, @errorName(err) },
        );
        return self.failure(
            action,
            switch (err) {
                error.InvalidCursor,
                error.MissingJournalSegment,
                error.CorruptJournalSegment,
                => .cursor_gap,
                error.CapacityExceeded => .capacity_exceeded,
                error.ScreenMissing,
                error.ScreenCorrupt,
                error.ScreenUnsupported,
                error.ScreenRetentionEvicted,
                error.ScreenRawGap,
                error.ScreenResizeUncheckpointed,
                => .screen_unavailable,
                error.InvalidLifecycle, error.ProcessIdentityUnavailable => .invalid_lifecycle,
                error.AuthorityRevoked,
                error.ControlDenied,
                error.ActorRoleMismatch,
                error.PrincipalMismatch,
                error.StaleAuthorityGeneration,
                error.InvalidHolderProof,
                error.InvalidAuthorityClaim,
                error.OwnerCatalogAuthorityNotFound,
                error.OwnerCatalogProofNotFound,
                error.InvalidAuthorityRecord,
                error.ProbeAuthorityDenied,
                error.ProbeCwdChanged,
                => .authority_denied,
                error.TerminalAuthorityRetired => .authority_retired,
                error.LeaseConflict => .lease_conflict,
                error.Cancelled => .cancelled,
                else => .invalid_request,
            },
            session_id,
        );
    }

    fn list(
        self: *SupportedRegistry,
        filters: contracts.ListFilters,
    ) Allocator.Error!contracts.OwnedResult {
        const owner_authority = filters.owner_authority.?;
        var catalog = self.profile.ownerCatalog(owner_authority) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return self.actionError(
                .list,
                owner_authority.principal.durable_session_id,
                err,
            );
        };
        defer catalog.deinit();
        var facts: std.ArrayList(contracts.SessionFacts) = .empty;
        defer facts.deinit(self.alloc);
        for (catalog.entries.items) |entry| {
            if (filters.task_id) |task_id| {
                if (!std.mem.eql(
                    u8,
                    task_id,
                    owner_authority.principal.durable_session_id,
                )) continue;
            }
            if (filters.workspace_root) |root| {
                if (!std.mem.eql(u8, root, entry.workspace_root)) continue;
            }
            if (filters.lifecycle) |lifecycle| {
                if (lifecycle != entry.facts.lifecycle) continue;
            }
            if (filters.backend) |backend| {
                if (backend != entry.facts.backend) continue;
            }
            facts.append(
                self.alloc,
                projectedFacts(entry.facts, entry.authorization),
            ) catch return error.OutOfMemory;
        }
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .list = .{ .sessions = facts.items } } },
        ) catch return error.OutOfMemory;
    }

    const Reservation = struct {
        index: usize,
        evicted: ?*Session,
    };

    const SessionReference = struct {
        index: usize,
        session: *Session,
    };

    fn reserve(
        self: *SupportedRegistry,
        session: *Session,
    ) ?Reservation {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        for (&self.sessions, 0..) |*entry, index| {
            if (entry.* != null) continue;
            entry.* = session;
            self.references[index] = 1;
            return .{ .index = index, .evicted = null };
        }
        for (0..max_sessions) |offset| {
            const index = (self.recycle_cursor + offset) % max_sessions;
            if (self.references[index] != 0) continue;
            const candidate = self.sessions[index].?;
            if (!candidate.isRecyclable()) continue;
            self.sessions[index] = session;
            self.references[index] = 1;
            self.recycle_cursor = (index + 1) % max_sessions;
            return .{ .index = index, .evicted = candidate };
        }
        return null;
    }

    fn removeOwned(
        self: *SupportedRegistry,
        index: usize,
        session: *Session,
    ) void {
        const zio = io_mod.getIo();
        const previous = zio.swapCancelProtection(.blocked);
        defer _ = zio.swapCancelProtection(previous);
        while (true) {
            self.mutex.lockUncancelable(zio);
            if (self.sessions[index] == session and
                self.references[index] == 1)
            {
                self.sessions[index] = null;
                self.references[index] = 0;
                self.mutex.unlock(zio);
                return;
            }
            self.mutex.unlock(zio);
            io_mod.sleep(wait_poll_ns) catch unreachable;
        }
    }

    fn find(
        self: *SupportedRegistry,
        session_id: []const u8,
    ) ?SessionReference {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        for (self.sessions, 0..) |entry, index| {
            const session = entry orelse continue;
            if (std.mem.eql(u8, session.id, session_id)) {
                self.references[index] += 1;
                return .{ .index = index, .session = session };
            }
        }
        return null;
    }

    fn releaseReference(
        self: *SupportedRegistry,
        index: usize,
        session: *Session,
    ) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.sessions[index] != session) return;
        std.debug.assert(self.references[index] > 0);
        self.references[index] -= 1;
    }

    fn failure(
        self: *SupportedRegistry,
        action: contracts.Action,
        code: contracts.StructuredErrorCode,
        session_id: ?[]const u8,
    ) Allocator.Error!contracts.OwnedResult {
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .failure = .{
                .action = action,
                .code = code,
                .session_id = session_id,
            } },
        ) catch return error.OutOfMemory;
    }
};

fn finalizeRecoveredCloseBackend(
    alloc: Allocator,
    process_provider: process_provider_mod.Provider,
    durable_root: []const u8,
    transport_root: []const u8,
    record: terminal_store.Record,
) !void {
    switch (record.backend) {
        .native => try finalizeRecoveredNativeClose(
            alloc,
            process_provider,
            record,
        ),
        .tmux => try tmux_session.cleanupOwnedNamespaceChecked(
            alloc,
            process_provider,
            durable_root,
            transport_root,
            record.backend_identity,
            if (record.pid) |pid|
                if (record.process_token) |process_token|
                    .{ .pid = pid, .process_token = process_token }
                else
                    null
            else
                null,
        ),
    }
}

fn finalizeRecoveredNativeClose(
    alloc: Allocator,
    process_provider: process_provider_mod.Provider,
    record: terminal_store.Record,
) !void {
    const pid = record.pid orelse return;
    const token_text = record.process_token orelse return;
    const token = process_identity.ProcessInstanceToken.parse(token_text) catch
        return error.ProcessIdentityUnavailable;
    switch (process_provider.matchToken(alloc, pid, token)) {
        .missing, .mismatched => return,
        .unavailable => return error.ProcessIdentityUnavailable,
        .matched => {},
    }
    process_provider.signalProcess(alloc, pid, token) catch |err| switch (err) {
        error.ProcessIdentityMismatch, error.ProcessNotFound => return,
        error.ProcessIdentityIndeterminate => return error.ProcessIdentityUnavailable,
        else => return err,
    };
}

fn requireCloseCandidate(
    session_id: []const u8,
    outcome: terminal_store.CloseCommitOutcome,
) !void {
    switch (outcome) {
        .previous => |err| return err,
        .candidate => |deferred| if (deferred) |err| {
            telemetry.log(
                .warn,
                "terminal_store",
                .{},
                "committed close reconciliation deferred id={s} err={s}",
                .{ session_id, @errorName(err) },
            );
        },
        .indeterminate => |err| {
            telemetry.log(
                .err,
                "terminal_store",
                .{},
                "close intent indeterminate id={s} err={s}",
                .{ session_id, @errorName(err) },
            );
            return err;
        },
    }
}

fn definitiveTmuxRecoveryLoss(err: anyerror) bool {
    return switch (err) {
        error.TmuxRecoveryMissing,
        error.TmuxRecoveryReplaced,
        error.TmuxCompletionUnavailable,
        error.MalformedTmuxLifecycle,
        error.MalformedTmuxShellIdentity,
        error.MalformedTmuxManifest,
        error.MalformedTmuxPane,
        error.TmuxRecoveryManifestMissing,
        error.TmuxRecoveryShellIdentityMissing,
        => true,
        else => false,
    };
}

const SignalTarget = struct {
    pid: std.posix.pid_t,
    token: process_identity.ProcessInstanceToken,
};

const ProcessGroupDelivery = enum {
    delivered,
    missing,
    failed,
};

fn shouldPauseRecoveredTmuxProcess(
    lifecycle: contracts.Lifecycle,
    terminal_present: bool,
    child_pid_present: bool,
) bool {
    return lifecycle == .starting and !terminal_present and child_pid_present;
}

const Session = struct {
    alloc: Allocator,
    tracker: WorkTracker,
    id: []u8,
    shell: []u8,
    cwd: []u8,
    command: ?[]u8,
    startup_match: ?[]u8,
    startup_match_seen: bool = false,
    dimensions: contracts.Dimensions,
    mutex: std.Io.Mutex = .init,
    write_mutex: std.Io.Mutex = .init,
    lifecycle: contracts.Lifecycle = .starting,
    last_output_ms: i64,
    child_pid: ?std.posix.pid_t = null,
    child_token: ?process_identity.ProcessInstanceToken = null,
    recovered_start_identity: bool = false,
    term: ?std.process.Child.Term = null,
    shell_ready_seen: bool = false,
    start_failure: ?contracts.StructuredErrorCode = null,
    master_fd: ?std.posix.fd_t = null,
    tmux_backend: ?tmux_session.Backend = null,
    tmux_capture: ?std.Io.net.Stream = null,
    tmux_lifecycle_index: usize = 0,
    launcher: ?std.process.Child = null,
    control_file: ?std.Io.File = null,
    liveness_file: ?std.Io.File = null,
    output_thread: ?std.Thread = null,
    control_thread: ?std.Thread = null,
    timeout_thread: ?std.Thread = null,
    timeout_done: std.Io.Event = .unset,
    timeout_at_ms: ?i64 = null,
    output_done: std.Io.Event = .unset,
    output_active: std.atomic.Value(bool) = .init(false),
    command_boundary_requested: std.atomic.Value(bool) = .init(false),
    command_boundary_done: std.Io.Event = .unset,
    command_start_cursor: ?contracts.RawCursor = null,
    backend_done: std.Io.Event = .unset,
    backend_join_mutex: std.Io.Mutex = .init,
    backend_started: bool = false,
    backend_detaching: std.atomic.Value(bool) = .init(false),
    live_counted: bool = false,
    input_quiesced: bool = false,
    close_committed: bool = false,
    engine: terminal_engine.Grid,
    screen_available: bool = true,
    durable: terminal_store.DurableSession,
    workspace_root: []u8,
    writer_lease: ?workspace_coordination.Lease = null,
    child_released: bool = false,

    fn init(
        alloc: Allocator,
        tracker: WorkTracker,
        profile: *terminal_store.ProfileStore,
        host_identity: []const u8,
        id: []u8,
        request: contracts.StartRequest,
        persistence: contracts.StartPersistence,
        now_ms: i64,
    ) !Session {
        var login_shell_buffer: [4096]u8 = undefined;
        const configured = shell_resolver.configuredLoginShellInto(&login_shell_buffer);
        const invocation = try shell_resolver.resolve(configured, request.shell);
        const shell = try mem_utils.dupe(alloc, invocation.path);
        errdefer mem_utils.free(alloc, shell);
        const cwd = try mem_utils.dupe(alloc, request.cwd);
        errdefer mem_utils.free(alloc, cwd);
        const workspace_root = try alloc.dupe(
            u8,
            persistence.grant.principal.workspace_root,
        );
        errdefer mem_utils.free(alloc, workspace_root);
        const command = if (request.command) |value|
            try mem_utils.dupe(alloc, value)
        else
            null;
        errdefer if (command) |value| mem_utils.free(alloc, value);
        const startup_match = if (request.return_when) |condition|
            switch (condition) {
                .match => |pattern| try mem_utils.dupe(alloc, pattern),
                .started, .exit, .quiet => null,
            }
        else
            null;
        errdefer if (startup_match) |value| mem_utils.free(alloc, value);
        const dimensions = request.dimensions orelse default_dimensions;
        var engine = try terminal_engine.Grid.init(
            alloc,
            dimensions.columns,
            dimensions.rows,
        );
        errdefer engine.deinit();
        const durable = try terminal_store.DurableSession.create(profile, .{
            .session_id = id,
            .host_identity = host_identity,
            .shell = shell,
            .cwd = cwd,
            .command = command,
            .timeout_ms = request.timeout_ms,
            .backend = request.backend,
            .dimensions = dimensions,
            .persistence = persistence,
            .now_ms = now_ms,
        });
        return .{
            .alloc = alloc,
            .tracker = tracker,
            .id = id,
            .shell = shell,
            .cwd = cwd,
            .command = command,
            .startup_match = startup_match,
            .dimensions = dimensions,
            .last_output_ms = now_ms,
            .engine = engine,
            .durable = durable,
            .workspace_root = workspace_root,
        };
    }

    fn initRecovered(
        alloc: Allocator,
        tracker: WorkTracker,
        durable_value: terminal_store.DurableSession,
    ) !Session {
        var durable = durable_value;
        errdefer durable.deinit();
        if (comptime !isSupported()) return error.TerminalHostUnsupported;
        const id = try mem_utils.dupe(alloc, durable.record.session_id);
        errdefer mem_utils.free(alloc, id);
        const shell = try mem_utils.dupe(alloc, durable.record.shell);
        errdefer mem_utils.free(alloc, shell);
        const cwd = try mem_utils.dupe(alloc, durable.record.cwd);
        errdefer mem_utils.free(alloc, cwd);
        var execution_scope = try durable.load_recovery_execution_scope(alloc);
        errdefer execution_scope.deinit(alloc);
        const command = if (durable.record.command) |value|
            try mem_utils.dupe(alloc, value)
        else
            null;
        errdefer if (command) |value| mem_utils.free(alloc, value);
        var screen_available = true;
        const engine = reconstructEngine(alloc, &durable) catch |err| switch (err) {
            error.ScreenMissing,
            error.ScreenCorrupt,
            error.ScreenUnsupported,
            error.ScreenRetentionEvicted,
            error.ScreenRawGap,
            error.ScreenResizeUncheckpointed,
            => blk: {
                screen_available = false;
                break :blk try terminal_engine.Grid.init(
                    alloc,
                    durable.record.dimensions.columns,
                    durable.record.dimensions.rows,
                );
            },
            else => return err,
        };
        const child_pid = if (durable.record.pid) |value|
            std.fmt.parseInt(std.posix.pid_t, value, 10) catch null
        else
            null;
        const child_token = if (durable.record.process_token) |value|
            process_identity.ProcessInstanceToken.parse(value) catch null
        else
            null;
        return .{
            .alloc = alloc,
            .tracker = tracker,
            .id = id,
            .shell = shell,
            .cwd = cwd,
            .command = command,
            .startup_match = null,
            .dimensions = durable.record.dimensions,
            .lifecycle = durable.record.lifecycle,
            .last_output_ms = durable.record.updated_at_ms,
            .timeout_at_ms = durable.record.timeout_at_ms,
            .child_pid = child_pid,
            .child_token = child_token,
            .term = if (durable.record.termination) |termination| switch (termination) {
                .exited => |code| .{ .exited = @intCast(code) },
                .signal => |signal| if (signalFromInt(signal)) |value|
                    .{ .signal = value }
                else
                    null,
            } else null,
            .shell_ready_seen = durable.record.lifecycle == .running,
            .engine = engine,
            .screen_available = screen_available,
            .durable = durable,
            .workspace_root = execution_scope.workspace_root,
        };
    }

    fn deinitUnlaunched(self: *Session) void {
        if (self.writer_lease) |*lease| lease.release();
        self.engine.deinit();
        self.durable.deinit();
        if (self.startup_match) |pattern| mem_utils.free(self.alloc, pattern);
        if (self.command) |command| mem_utils.free(self.alloc, command);
        mem_utils.free(self.alloc, self.cwd);
        mem_utils.free(self.alloc, self.workspace_root);
        mem_utils.free(self.alloc, self.shell);
        mem_utils.free(self.alloc, self.id);
        self.* = undefined;
    }

    fn launch(
        self: *Session,
        request: contracts.StartRequest,
        durable_root: []const u8,
        transport_root: []const u8,
    ) !void {
        // The host protects the launch handoff and cleanup; the independently
        // leased launcher protects work when this host exits or is recovering.
        self.writer_lease = try workspace_coordination.acquire_writer(self.alloc, self.workspace_root);
        try switch (request.backend) {
            .native => self.launchNative(request),
            .tmux => self.launchTmux(request, durable_root, transport_root),
        };
    }

    fn startTimeoutWatcher(self: *Session) !void {
        if (self.timeout_thread != null or self.timeout_at_ms == null or
            self.timeout_done.isSet()) return;
        self.timeout_thread = try io_mod.spawnThread(.{}, timeoutMain, .{self});
    }

    fn stopTimeoutWatcher(self: *Session) void {
        self.timeout_done.set(io_mod.getIo());
        if (self.timeout_thread) |thread| {
            thread.join();
            self.timeout_thread = null;
        }
    }

    fn timeoutMain(self: *Session) void {
        const deadline_ms = self.timeout_at_ms orelse return;
        while (!self.timeout_done.isSet()) {
            const now_ms = io_mod.milliTimestamp();
            if (now_ms >= deadline_ms) break;
            const remaining_ms = deadline_ms - now_ms;
            self.timeout_done.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(remaining_ms),
            } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return,
            };
        }
        if (self.timeout_done.isSet()) return;

        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.lifecycle != .starting and self.lifecycle != .running) {
            self.mutex.unlock(zio);
            return;
        }
        self.mutex.unlock(zio);
        self.durable.mark_timed_out(io_mod.milliTimestamp()) catch |err| {
            telemetry.log(
                .err,
                "terminal_host",
                .{},
                "terminal timeout persistence failed id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
        };
        if (!self.signalProcess(.kill)) self.markLost();
    }

    fn launchTmux(
        self: *Session,
        request: contracts.StartRequest,
        durable_root: []const u8,
        transport_root: []const u8,
    ) !void {
        var invocation = try shell_resolver.resolve(
            null,
            pinnedShell(request.shell, self.shell),
        );

        const executable = try self_exe.pathForPeerReexec(self.alloc);
        defer mem_utils.free(self.alloc, executable);
        var paths = try tmux_session.Paths.init(
            self.alloc,
            durable_root,
            transport_root,
            self.durable.record.backend_identity,
        );
        defer paths.deinit(self.alloc);
        var nonce_bytes: [16]u8 = undefined;
        io_mod.getIo().random(&nonce_bytes);
        const nonce = std.fmt.bytesToHex(nonce_bytes, .lower);
        const command_path = if (request.command != null) paths.command else null;
        const bootstrap = try shell_resolver.buildBootstrap(
            self.alloc,
            executable,
            paths.marker_socket,
            &nonce,
            command_path,
        );
        defer mem_utils.free(self.alloc, bootstrap);
        const source_command = try shell_resolver.buildSourceCommand(
            self.alloc,
            paths.bootstrap,
        );
        defer mem_utils.free(self.alloc, source_command);
        if (request.command != null) invocation.setCommand(source_command);

        var backend = try tmux_session.Backend.start(
            self.alloc,
            self.durable.profile.process_provider,
            durable_root,
            transport_root,
            self.durable.record.backend_identity,
            executable,
            self.dimensions,
            .{
                .argv = invocation.argv(),
                .cwd = request.cwd,
                .workspace_root = self.workspace_root,
                .control_path = paths.marker_socket,
                .control_nonce = &nonce,
                .bootstrap_path = paths.bootstrap,
                .bootstrap = bootstrap,
                .command_path = command_path,
                .command = request.command,
                .environment = request.environment,
                .interactive_source = if (request.command == null)
                    source_command
                else
                    null,
                .tmux_socket = paths.socket,
                .tmux_target = paths.target,
                .lifecycle_path = paths.lifecycle,
                .shell_identity_path = paths.shell_identity,
                .manifest_ready_path = paths.manifest_ready,
                .release_path = paths.release,
                .command_release_path = paths.command_release,
            },
        );
        var backend_owned = true;
        errdefer if (backend_owned) {
            backend.killSession();
            backend.deinit();
        };
        try backend.beginCapture();
        var capture = try backend.acceptCapture();
        var capture_owned = true;
        errdefer if (capture_owned) capture.close(io_mod.getIo());

        self.tmux_backend = backend;
        backend_owned = false;
        self.tmux_capture = capture;
        capture_owned = false;
        self.output_active.store(true, .release);
        self.output_thread = io_mod.spawnThread(.{}, outputMain, .{self}) catch |err| {
            self.output_active.store(false, .release);
            self.tmux_capture.?.close(io_mod.getIo());
            self.tmux_capture = null;
            self.tmux_backend.?.killSession();
            self.tmux_backend.?.deinit();
            self.tmux_backend = null;
            return err;
        };
        self.backend_started = true;
        self.control_thread = io_mod.spawnThread(.{}, tmuxControlMain, .{self}) catch |err| {
            self.backend_started = false;
            self.tmux_backend.?.stopCapture();
            self.tmux_capture.?.close(io_mod.getIo());
            self.tmux_capture = null;
            self.output_thread.?.join();
            self.output_thread = null;
            self.tmux_backend.?.killSession();
            self.tmux_backend.?.deinit();
            self.tmux_backend = null;
            return err;
        };
        maybeDelayForTest(test_config.get().terminal_test_tmux_prepared_release_delay_ms) catch |err| {
            self.tmux_backend.?.killSession();
            return err;
        };
        self.tmux_backend.?.release() catch |err| {
            self.tmux_backend.?.killSession();
            return err;
        };
        self.child_released = true;
    }

    fn recoverTmux(
        self: *Session,
        durable_root: []const u8,
        transport_root: []const u8,
    ) !bool {
        const executable = try self_exe.pathForPeerReexec(self.alloc);
        defer mem_utils.free(self.alloc, executable);
        const backend = tmux_session.Backend.recover(
            self.alloc,
            self.durable.profile.process_provider,
            durable_root,
            transport_root,
            self.durable.record.backend_identity,
            executable,
        ) catch |err| {
            telemetry.log(
                .err,
                "terminal_host",
                .{},
                "tmux recovery stage=backend id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
            return err;
        };
        self.tmux_backend = backend;
        const recovered = &self.tmux_backend.?;
        if (tmuxRecoveryFailure(self.id, "after-backend")) return error.InjectedFailure;

        const frames = recovered.lifecycle() catch |err| {
            telemetry.log(.err, "terminal_host", .{}, "tmux recovery stage=lifecycle id={s} err={s}", .{ self.id, @errorName(err) });
            return err;
        };
        defer mem_utils.free(self.alloc, frames);
        if (tmuxRecoveryFailure(self.id, "lifecycle") or
            tmuxRecoveryFailure(self.id, "allocation") or
            tmuxRecoveryFailure(self.id, "storage")) return error.InjectedFailure;
        const terminal_present = tmuxTerminalFrame(frames) != null;
        if (recovered.paneIsDead() and !terminal_present) {
            return error.TmuxCompletionUnavailable;
        }
        if (self.lifecycle == .starting) {
            if (tmuxShellPid(frames)) |raw_pid| {
                const identity = try recovered.shellIdentity();
                if (std.math.cast(u32, identity.pid) != raw_pid) {
                    return error.TmuxRecoveryReplaced;
                }
                if (!terminal_present) {
                    var pid_buffer: [32]u8 = undefined;
                    const pid_text = try std.fmt.bufPrint(
                        &pid_buffer,
                        "{d}",
                        .{identity.pid},
                    );
                    switch (self.durable.profile.process_provider.matchToken(
                        self.alloc,
                        pid_text,
                        identity.process_token,
                    )) {
                        .matched => {},
                        .missing, .mismatched => return error.TmuxRecoveryReplaced,
                        .unavailable => return error.TmuxRecoveryIdentityUnavailable,
                    }
                }
                self.child_pid = identity.pid;
                self.child_token = identity.process_token;
                self.recovered_start_identity = true;
            }
        }
        if (tmuxRecoveryFailure(self.id, "identity")) return error.InjectedFailure;
        const process_paused = shouldPauseRecoveredTmuxProcess(
            self.lifecycle,
            terminal_present,
            self.child_pid != null,
        );
        if (process_paused and !self.signalNative(std.c.SIG.STOP)) {
            return error.TmuxChildIdentityUnavailable;
        }
        defer if (process_paused) {
            if (!self.signalNative(std.c.SIG.CONT)) {
                telemetry.log(
                    .err,
                    "terminal_host",
                    .{},
                    "tmux recovery resume failed id={s}",
                    .{self.id},
                );
            }
        };

        if (tmuxRecoveryFailure(self.id, "capture")) return error.InjectedFailure;
        const dimensions = recovered.screenDimensions() catch |err| {
            telemetry.log(.err, "terminal_host", .{}, "tmux recovery stage=screen-capture id={s} err={s}", .{ self.id, @errorName(err) });
            return err;
        };
        if (tmuxRecoveryFailure(self.id, "screen-capture")) return error.InjectedFailure;
        self.reanchorTmuxScreen(dimensions) catch |err| {
            telemetry.log(.err, "terminal_host", .{}, "tmux recovery stage=screen-reanchor id={s} err={s}", .{ self.id, @errorName(err) });
            return err;
        };
        if (tmuxRecoveryFailure(self.id, "screen-reanchor")) return error.InjectedFailure;
        self.child_released = true;

        if (terminal_present) {
            try self.applyRecoveredTmuxFrames(frames);
            try recovered.cleanupChecked(
                self.durable.profile.process_provider,
            );
            recovered.deinit();
            self.tmux_backend = null;
            return false;
        }

        if (self.lifecycle == .running) {
            self.tmux_lifecycle_index = tmuxStartupFrameCount(frames);
        }
        recovered.beginCapture() catch |err| {
            telemetry.log(.err, "terminal_host", .{}, "tmux recovery stage=begin-capture id={s} err={s}", .{ self.id, @errorName(err) });
            return err;
        };
        if (tmuxRecoveryFailure(self.id, "begin-capture")) return error.InjectedFailure;
        const stream = recovered.acceptCapture() catch |err| {
            telemetry.log(.err, "terminal_host", .{}, "tmux recovery stage=accept-capture id={s} err={s}", .{ self.id, @errorName(err) });
            return err;
        };
        self.tmux_capture = stream;
        if (tmuxRecoveryFailure(self.id, "accept-capture")) return error.InjectedFailure;
        self.output_active.store(true, .release);
        self.output_thread = io_mod.spawnThread(.{}, outputMain, .{self}) catch |err| {
            self.output_active.store(false, .release);
            return err;
        };
        if (tmuxRecoveryFailure(self.id, "output-thread")) return error.InjectedFailure;
        if (self.lifecycle == .starting and self.child_pid == null) {
            self.tmux_backend.?.release() catch |err| {
                telemetry.log(.err, "terminal_host", .{}, "tmux recovery stage=release-prepared id={s} err={s}", .{ self.id, @errorName(err) });
                return err;
            };
            self.child_released = true;
            if (tmuxRecoveryFailure(self.id, "release")) return error.InjectedFailure;
        }
        if (tmuxRecoveryFailure(self.id, "control-thread")) return error.InjectedFailure;
        self.control_thread = try io_mod.spawnThread(.{}, tmuxControlMain, .{self});
        self.backend_started = true;
        try self.startTimeoutWatcher();
        return true;
    }

    fn reanchorTmuxScreen(
        self: *Session,
        dimensions: contracts.Dimensions,
    ) !void {
        const now_ms = io_mod.milliTimestamp();
        if (self.durable.record.raw_gap == null) {
            _ = try self.durable.begin_raw_gap(now_ms);
        }
        if (tmuxRecoveryFailure(self.id, "after-gap")) return error.InjectedFailure;
        if (dimensions.rows != self.dimensions.rows or
            dimensions.columns != self.dimensions.columns)
        {
            try self.durable.check_resize_capacity(dimensions);
            try self.durable.resize(dimensions, now_ms);
            try self.engine.resize(
                dimensions.columns,
                dimensions.rows,
            );
        }
        self.dimensions = dimensions;
        self.screen_available = false;
        telemetry.log(
            .warn,
            "terminal_host",
            .{},
            "tmux screen reanchor unavailable id={s} reason=unobservable_modes",
            .{self.id},
        );
    }

    fn applyRecoveredTmuxFrames(
        self: *Session,
        frames: []const tmux_session.LifecycleFrame,
    ) !void {
        if (frames.len == 0 or frames[0].kind != .prepared) {
            return error.InvalidTmuxLifecycle;
        }
        for (frames[1..]) |frame| {
            if (self.lifecycle == .running and !tmuxLifecycleTerminal(frame.kind)) {
                continue;
            }
            switch (frame.kind) {
                .prepared => return error.InvalidTmuxLifecycle,
                .shell_ready => if (self.command == null) {
                    self.publishStarted(frame.value);
                } else {
                    self.shell_ready_seen = true;
                },
                .command_started => {
                    if (self.command == null or !self.shell_ready_seen) {
                        return error.InvalidTmuxLifecycle;
                    }
                    self.command_start_cursor = self.durable.output_cursor();
                    self.publishStarted(frame.value);
                },
                .command_exited => self.setTerm(.{ .exited = @intCast(frame.value) }),
                .command_signal => {
                    const signal = signalFromInt(frame.value) orelse
                        return error.InvalidTmuxLifecycle;
                    self.setTerm(.{ .signal = signal });
                },
                .startup_failed => self.handleControl(.{
                    .kind = .startup_failed,
                    .value = frame.value,
                }),
                .invalid_term => self.markLost(),
            }
        }
    }

    fn launchNative(self: *Session, request: contracts.StartRequest) !void {
        var invocation = try shell_resolver.resolve(
            null,
            pinnedShell(request.shell, self.shell),
        );

        var nonce_bytes: [16]u8 = undefined;
        io_mod.getIo().random(&nonce_bytes);
        const nonce = std.fmt.bytesToHex(nonce_bytes, .lower);
        var path_bytes: [16]u8 = undefined;
        io_mod.getIo().random(&path_bytes);
        const path_suffix = std.fmt.bytesToHex(path_bytes, .lower);
        const control_path = try std.fmt.allocPrint(
            self.alloc,
            "/tmp/reirin-terminal-{s}.sock",
            .{path_suffix},
        );
        defer mem_utils.free(self.alloc, control_path);
        const bootstrap_path = try std.fmt.allocPrint(
            self.alloc,
            "/tmp/reirin-terminal-{s}.bootstrap",
            .{path_suffix},
        );
        defer mem_utils.free(self.alloc, bootstrap_path);
        const command_path = if (request.command != null)
            try std.fmt.allocPrint(
                self.alloc,
                "/tmp/reirin-terminal-{s}.command",
                .{path_suffix},
            )
        else
            null;
        defer if (command_path) |path| mem_utils.free(self.alloc, path);

        const executable = try self_exe.pathForPeerReexec(self.alloc);
        defer mem_utils.free(self.alloc, executable);
        const bootstrap = try shell_resolver.buildBootstrap(
            self.alloc,
            executable,
            control_path,
            &nonce,
            command_path,
        );
        defer mem_utils.free(self.alloc, bootstrap);
        const source_command = try shell_resolver.buildSourceCommand(
            self.alloc,
            bootstrap_path,
        );
        defer mem_utils.free(self.alloc, source_command);
        if (request.command != null) invocation.setCommand(source_command);

        const pty = try openPty();
        var master_open = true;
        errdefer if (master_open) closeFd(pty.master);
        var slave_open = true;
        defer if (slave_open) closeFd(pty.slave);
        try resizeFd(pty.slave, self.dimensions);
        if (request.command == null) try setEcho(pty.slave, false);

        const helper_argv = [_][]const u8{ executable, launcher_mode };
        const slave_file = std.Io.File{
            .handle = pty.slave,
            .flags = .{ .nonblocking = false },
        };
        var child = try std.process.spawn(io_mod.getIo(), .{
            .argv = &helper_argv,
            .stdin = .pipe,
            .stdout = .{ .file = slave_file },
            .stderr = .pipe,
            .environ_map = if (builtin.is_test) io_mod.environMap() else null,
        });
        var child_owned = true;
        errdefer if (child_owned) child.kill(io_mod.getIo());
        closeFd(pty.slave);
        slave_open = false;

        var config_output: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&config_output);
        try std.json.Stringify.value(LauncherConfig{
            .argv = invocation.argv(),
            .cwd = request.cwd,
            .workspace_root = self.workspace_root,
            .dimensions = self.dimensions,
            .control_path = control_path,
            .control_nonce = &nonce,
            .bootstrap_path = bootstrap_path,
            .bootstrap = bootstrap,
            .command_path = command_path,
            .command = request.command,
            .environment = request.environment,
        }, .{}, &config_output.writer);
        if (config_output.written().len > launcher_config_bytes) {
            return error.LauncherConfigTooLarge;
        }
        var length_bytes: [4]u8 = undefined;
        std.mem.writeInt(
            u32,
            &length_bytes,
            @intCast(config_output.written().len),
            .little,
        );

        var input = child.stdin orelse return error.LauncherInputMissing;
        child.stdin = null;
        var input_open = true;
        errdefer if (input_open) input.close(io_mod.getIo());
        try input.writeStreamingAll(io_mod.getIo(), &length_bytes);
        try input.writeStreamingAll(io_mod.getIo(), config_output.written());

        var control = child.stderr orelse return error.LauncherControlMissing;
        child.stderr = null;
        var control_open = true;
        errdefer if (control_open) control.close(io_mod.getIo());
        const prepared = readControlFile(control) catch
            return error.LauncherNotPrepared;
        if (prepared.kind != .prepared) return error.LauncherNotPrepared;

        self.master_fd = pty.master;
        master_open = false;
        self.launcher = child;
        child_owned = false;
        self.control_file = control;
        control_open = false;
        self.output_active.store(true, .release);
        self.output_thread = io_mod.spawnThread(.{}, outputMain, .{self}) catch |err| {
            self.output_active.store(false, .release);
            return err;
        };
        self.backend_started = true;
        self.control_thread = io_mod.spawnThread(.{}, controlMain, .{self}) catch |err| {
            self.backend_started = false;
            closeFd(self.master_fd.?);
            self.master_fd = null;
            self.output_thread.?.join();
            self.output_thread = null;
            return err;
        };
        if (request.command == null) {
            try writeAllFd(self.master_fd.?, source_command, true);
        }
        self.liveness_file = input;
        input_open = false;
        try input.writeStreamingAll(io_mod.getIo(), &.{1});
        self.child_released = true;
    }

    fn deinit(self: *Session) void {
        self.shutdown();
        self.stopTimeoutWatcher();
        if (self.backend_started) {
            self.finalizeBackend();
        } else {
            if (self.output_thread) |thread| thread.join();
            if (self.master_fd) |fd| closeFd(fd);
            if (self.tmux_capture) |stream| stream.close(io_mod.getIo());
            if (self.control_file) |file| file.close(io_mod.getIo());
            if (self.liveness_file) |file| file.close(io_mod.getIo());
            if (self.launcher) |*child| {
                if (child.id != null) child.kill(io_mod.getIo());
            }
        }
        if (self.tmux_backend) |*backend| {
            if (!self.close_committed) backend.killSession();
            backend.deinit();
            self.tmux_backend = null;
        }
        self.markNotLive();
        self.deinitUnlaunched();
    }

    fn deinitRecoveryAttempt(self: *Session) void {
        std.debug.assert(!self.backend_started);
        self.stopTmuxRecoveryHandles();
        if (self.tmux_backend) |*backend| {
            backend.deinitRetainingOwnedNamespace();
            self.tmux_backend = null;
        }
        self.markNotLive();
        self.deinitUnlaunched();
    }

    fn deinitRecoveredRegistryAttempt(self: *Session) void {
        if (!self.backend_started) {
            self.deinitRecoveryAttempt();
            return;
        }
        self.backend_detaching.store(true, .release);
        if (self.tmux_backend) |*backend| backend.stopCapture();
        if (self.tmux_capture) |stream| {
            stream.close(io_mod.getIo());
            self.tmux_capture = null;
        }
        self.backend_done.waitUncancelable(io_mod.getIo());
        if (self.control_thread) |thread| {
            thread.join();
            self.control_thread = null;
        }
        self.backend_started = false;
        if (self.tmux_backend) |*backend| {
            backend.deinitRetainingOwnedNamespace();
            self.tmux_backend = null;
        }
        self.markNotLive();
        self.deinitUnlaunched();
    }

    fn cleanupDefinitiveTmuxRecoveryAttempt(self: *Session) !void {
        std.debug.assert(!self.backend_started);
        self.stopTmuxRecoveryHandles();
        const backend = if (self.tmux_backend) |*value| value else return;
        backend.cleanupChecked(
            self.durable.profile.process_provider,
        ) catch |err| {
            backend.deinitRetainingOwnedNamespace();
            self.tmux_backend = null;
            return err;
        };
        backend.deinit();
        self.tmux_backend = null;
    }

    fn stopTmuxRecoveryHandles(self: *Session) void {
        if (self.tmux_backend) |*backend| backend.stopCapture();
        if (self.tmux_capture) |stream| {
            stream.close(io_mod.getIo());
            self.tmux_capture = null;
        }
        if (self.output_thread) |thread| {
            thread.join();
            self.output_thread = null;
        }
        self.output_active.store(false, .release);
    }

    fn shutdown(self: *Session) void {
        self.timeout_done.set(io_mod.getIo());
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        const running = self.lifecycle == .starting or self.lifecycle == .running;
        self.mutex.unlock(zio);
        if (running) _ = self.signalProcess(.kill);
        self.closeLiveness();
    }

    fn finalizeBackend(self: *Session) void {
        const zio = io_mod.getIo();
        self.backend_join_mutex.lockUncancelable(zio);
        defer self.backend_join_mutex.unlock(zio);
        if (!self.backend_started) return;
        self.backend_done.waitUncancelable(zio);
        self.stopTimeoutWatcher();
        if (self.control_thread) |thread| {
            thread.join();
            self.control_thread = null;
        }
        self.backend_started = false;
        self.durable.release_completed_handles();
        if (self.writer_lease) |*lease| lease.release();
        self.writer_lease = null;
    }

    fn markLive(self: *Session) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (!self.live_counted) {
            self.live_counted = true;
            self.tracker.update(true);
        }
        self.mutex.unlock(zio);
    }

    fn markNotLive(self: *Session) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.live_counted) {
            self.live_counted = false;
            self.tracker.update(false);
        }
        self.mutex.unlock(zio);
    }

    fn waitFor(
        self: *Session,
        condition: contracts.ReturnCondition,
        ceiling_ms: u64,
        cancelled: *const std.atomic.Value(bool),
    ) !contracts.ReturnOutcome {
        const start_ms = io_mod.milliTimestamp();
        const ceiling_i64: i64 = @intCast(@min(
            ceiling_ms,
            @as(u64, @intCast(std.math.maxInt(i64))),
        ));
        while (true) {
            if (cancelled.load(.acquire)) return .cancelled;
            const now = io_mod.milliTimestamp();
            const zio = io_mod.getIo();
            self.mutex.lockUncancelable(zio);
            const outcome = self.matchConditionLocked(condition, now);
            const lost = self.lifecycle == .lost;
            self.mutex.unlock(zio);
            if (outcome) |value| return value;
            if (lost) return error.SessionLost;
            if (now - start_ms >= ceiling_i64) return .safety_ceiling;
            try io_mod.sleep(wait_poll_ns);
        }
    }

    fn startFailureCode(self: *Session) contracts.StructuredErrorCode {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return self.start_failure orelse .session_lost;
    }

    fn isRecyclable(self: *Session) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return (self.lifecycle == .exited or
            self.lifecycle == .lost or
            self.lifecycle == .closed) and !self.live_counted;
    }

    fn matchConditionLocked(
        self: *Session,
        condition: contracts.ReturnCondition,
        now_ms: i64,
    ) ?contracts.ReturnOutcome {
        if (self.term) |term| return outcomeFromTerm(term);
        return switch (condition) {
            .started => if (self.lifecycle == .running) .started else null,
            .exit => null,
            .quiet => |quiet_ms| blk: {
                if (self.lifecycle != .running) break :blk null;
                const quiet_i64: i64 = @intCast(@min(
                    quiet_ms,
                    @as(u64, @intCast(std.math.maxInt(i64))),
                ));
                break :blk if (now_ms - self.last_output_ms >= quiet_i64)
                    .condition_met
                else
                    null;
            },
            .match => |pattern| blk: {
                if (self.lifecycle != .running) break :blk null;
                if (self.command != null and self.startup_match != null and
                    std.mem.eql(u8, self.startup_match.?, pattern))
                {
                    break :blk if (self.startup_match_seen)
                        .condition_met
                    else
                        null;
                }
                break :blk if (self.durable.contains(
                    pattern,
                    self.durable.available_cursor(),
                ) catch false)
                    .condition_met
                else
                    null;
            },
        };
    }

    fn startResult(
        self: *Session,
        outcome: contracts.ReturnOutcome,
        authorization: terminal_store.Authorization,
    ) Allocator.Error!contracts.OwnedResult {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .start = .{
                .session = self.factsLocked(authorization),
                .outcome = outcome,
            } } },
        ) catch return error.OutOfMemory;
    }

    fn waitResult(
        self: *Session,
        outcome: contracts.ReturnOutcome,
        authorization: terminal_store.Authorization,
    ) Allocator.Error!contracts.OwnedResult {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        return contracts.OwnedResult.init(
            self.alloc,
            .{ .success = .{ .wait = .{
                .session = self.factsLocked(authorization),
                .outcome = outcome,
            } } },
        ) catch return error.OutOfMemory;
    }

    fn factsLocked(
        self: *const Session,
        authorization: terminal_store.Authorization,
    ) contracts.SessionFacts {
        return projectedFacts(self.durable.facts(), authorization);
    }

    fn signalProcess(self: *Session, signal: contracts.Signal) bool {
        return self.signalNative(signalValue(signal));
    }

    fn signalTarget(self: *Session) ?SignalTarget {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (!contracts.lifecycle_controls(self.lifecycle).signal) return null;
        return .{
            .pid = self.child_pid orelse return null,
            .token = self.child_token orelse return null,
        };
    }

    fn matchesSignalTarget(self: *Session, target: SignalTarget) bool {
        var pid_buffer: [32]u8 = undefined;
        const pid_text = std.fmt.bufPrint(
            &pid_buffer,
            "{d}",
            .{target.pid},
        ) catch return false;
        return self.durable.profile.process_provider.matchToken(
            self.alloc,
            pid_text,
            target.token,
        ) == .matched;
    }

    fn signalTerminalProcesses(
        self: *Session,
        signal: contracts.Signal,
    ) !?bool {
        const target = self.signalTarget() orelse return null;
        if (!self.matchesSignalTarget(target)) return false;
        if (failSignalStageForTest("refresh")) {
            return error.ProcessIdentityUnavailable;
        }

        var descendants = try process_tree.Tracker.init(self.alloc);
        defer descendants.deinit();
        descendants.refresh(target.pid) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ProcessIdentityUnavailable,
        };
        if (!self.matchesSignalTarget(target)) return false;

        const shell_group_delivery = if (failSignalStageForTest("shell_group"))
            ProcessGroupDelivery.failed
        else
            self.signalVerifiedProcessGroup(target, signal);
        var descendants_delivery = descendants.signalOutsideProcessGroupChecked(
            signalValue(signal),
            target.pid,
        );
        if (failSignalStageForTest("outside_group")) {
            descendants_delivery.incomplete = true;
        }
        telemetry.log(
            .warn,
            "terminal_host",
            .{},
            "session signal reached outside-group descendants id={s} count={d} incomplete={any}",
            .{ self.id, descendants_delivery.delivered, descendants_delivery.incomplete },
        );
        return terminalSignalCompleted(
            descendants_delivery,
            shell_group_delivery,
        );
    }

    fn signalVerifiedProcessGroup(
        self: *Session,
        target: SignalTarget,
        signal: contracts.Signal,
    ) ProcessGroupDelivery {
        if (!self.matchesSignalTarget(target)) {
            return if (processGroupMissing(target.pid)) .missing else .failed;
        }
        while (true) switch (std.c.errno(std.c.kill(
            -target.pid,
            signalValue(signal),
        ))) {
            .SUCCESS => return .delivered,
            .INTR => continue,
            .SRCH => return .missing,
            else => return .failed,
        };
    }

    fn signalNative(self: *Session, signal: std.c.SIG) bool {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        const pid = self.child_pid;
        const token = self.child_token;
        const running = self.lifecycle == .starting or self.lifecycle == .running;
        self.mutex.unlock(zio);
        if (!running or pid == null or token == null) return false;
        var pid_buffer: [32]u8 = undefined;
        const pid_text = std.fmt.bufPrint(&pid_buffer, "{d}", .{pid.?}) catch
            return false;
        if (self.durable.profile.process_provider.matchToken(
            self.alloc,
            pid_text,
            token.?,
        ) != .matched) return false;
        return std.c.kill(-pid.?, signal) == 0;
    }

    fn appendOutput(self: *Session, bytes: []const u8) void {
        self.appendOutputAt(bytes, self.durable.profile.clock_ms());
    }

    fn appendOutputAt(self: *Session, bytes: []const u8, now_ms: i64) void {
        const zio = io_mod.getIo();
        self.write_mutex.lockUncancelable(zio);
        defer self.write_mutex.unlock(zio);
        var feed_result: ?terminal_engine.FeedResult = null;
        var checkpoint_cursor: ?contracts.RawCursor = null;
        self.mutex.lockUncancelable(zio);
        self.durable.append(bytes, now_ms) catch |err| {
            const cursor = self.durable.record.output_cursor;
            telemetry.log(
                .err,
                "terminal_host",
                .{},
                "journal append failed id={s} cursor={d}:{d} raw_gap={any} err={s}",
                .{
                    self.id,
                    cursor.segment,
                    cursor.offset,
                    self.durable.record.raw_gap != null,
                    @errorName(err),
                },
            );
            self.persistLostLocked(now_ms);
            self.mutex.unlock(zio);
            return;
        };
        if (self.screen_available) {
            const feed_mode: terminal_engine.FeedMode = if (self.durable.record.backend == .tmux) .tmux_live else .native_live;
            feed_result = self.engine.feedMode(bytes, feed_mode) catch |err| blk: {
                self.screen_available = false;
                telemetry.log(
                    .warn,
                    "terminal_host",
                    .{},
                    "screen feed unavailable id={s} err={s}",
                    .{ self.id, @errorName(err) },
                );
                break :blk null;
            };
            if (feed_result != null) {
                checkpoint_cursor = self.durable.checkpoint_due_cursor();
            }
        }
        self.last_output_ms = now_ms;
        if (!self.startup_match_seen and self.startup_match != null) {
            const eligible = self.command == null or
                self.command_start_cursor != null;
            if (eligible) {
                const anchor = self.command_start_cursor orelse
                    self.durable.available_cursor();
                self.startup_match_seen = self.durable.contains(
                    self.startup_match.?,
                    anchor,
                ) catch false;
            }
        }
        const master_fd = if (self.input_quiesced) null else self.master_fd;
        self.mutex.unlock(zio);

        if (feed_result) |*result| {
            defer result.deinit(self.alloc);
            if (self.durable.record.backend == .tmux) {
                std.debug.assert(result.replies.items.len == 0);
            } else {
                const fd = master_fd orelse return;
                for (result.replies.items) |reply| {
                    writeAllFd(fd, reply.bytes, true) catch |err| {
                        telemetry.log(
                            .err,
                            "terminal_host",
                            .{},
                            "terminal protocol reply failed id={s} err={s}",
                            .{ self.id, @errorName(err) },
                        );
                        return;
                    };
                }
            }
        }

        if (checkpoint_cursor) |cursor| {
            self.mutex.lockUncancelable(zio);
            defer self.mutex.unlock(zio);
            if (!self.screen_available) return;
            self.checkpointLocked(cursor, now_ms) catch |err| {
                telemetry.log(
                    .err,
                    "terminal_host",
                    .{},
                    "screen checkpoint failed id={s} err={s}",
                    .{ self.id, @errorName(err) },
                );
            };
        }
    }

    fn checkpointLocked(
        self: *Session,
        applied_cursor: contracts.RawCursor,
        now_ms: i64,
    ) !void {
        if (contracts.compare_raw_cursors(
            applied_cursor,
            self.durable.output_cursor(),
        ) != .eq) return error.InvalidCheckpoint;
        const payload = try self.engine.checkpointPayload(self.alloc);
        defer mem_utils.free(self.alloc, payload);
        const payload_len = std.math.cast(u32, payload.len) orelse
            return error.CheckpointTooLarge;
        const envelope = contracts.CheckpointEnvelope{
            .engine_schema_revision = terminal_engine.checkpoint_schema_revision,
            .applied_cursor = applied_cursor,
            .payload_len = payload_len,
            .checksum = contracts.checkpoint_checksum(payload),
        };
        try self.durable.store_checkpoint(envelope, payload, now_ms);
    }

    fn handleControl(self: *Session, frame: ControlFrame) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        const closing = self.close_committed;
        self.mutex.unlock(zio);
        if (closing and frame.kind != .command_exited and
            frame.kind != .command_signal)
        {
            return;
        }
        switch (frame.kind) {
            .prepared => {},
            .shell_ready => {
                if (self.command == null) {
                    if (self.tmux_backend == null and
                        !self.establishStartupBoundary())
                    {
                        telemetry.log(
                            .err,
                            "terminal_host",
                            .{},
                            "terminal shell boundary unavailable id={s}",
                            .{self.id},
                        );
                        self.failClosed(.session_lost);
                        return;
                    }
                    self.publishStarted(frame.value);
                } else {
                    self.mutex.lockUncancelable(zio);
                    if (self.lifecycle != .starting or self.shell_ready_seen) {
                        telemetry.log(
                            .err,
                            "terminal_host",
                            .{},
                            "tmux shell-ready rejected id={s} lifecycle={s} seen={any}",
                            .{ self.id, @tagName(self.lifecycle), self.shell_ready_seen },
                        );
                        self.lifecycle = .lost;
                        self.start_failure = .session_lost;
                    } else {
                        self.shell_ready_seen = true;
                    }
                    self.mutex.unlock(zio);
                }
            },
            .command_started => {
                self.mutex.lockUncancelable(zio);
                const valid = self.command != null and
                    self.lifecycle == .starting and
                    self.shell_ready_seen;
                self.mutex.unlock(zio);
                if (!valid) {
                    telemetry.log(
                        .err,
                        "terminal_host",
                        .{},
                        "tmux recovered command boundary invalid id={s}",
                        .{self.id},
                    );
                    self.failClosed(.session_lost);
                    return;
                }
                if (!self.establishStartupBoundary()) {
                    telemetry.log(
                        .err,
                        "terminal_host",
                        .{},
                        "terminal command boundary unavailable id={s}",
                        .{self.id},
                    );
                    self.failClosed(.session_lost);
                    return;
                }
                self.publishStarted(frame.value);
                if (!self.releaseCommandEvaluation()) {
                    telemetry.log(
                        .err,
                        "terminal_host",
                        .{},
                        "tmux recovered command release unavailable id={s}",
                        .{self.id},
                    );
                    self.failClosed(.session_lost);
                }
            },
            .command_exited => self.setTerm(.{ .exited = @intCast(frame.value) }),
            .command_signal => {
                const signal = signalFromInt(frame.value) orelse {
                    self.markLost();
                    return;
                };
                self.setTerm(.{ .signal = signal });
            },
            .startup_failed => {
                telemetry.log(
                    .err,
                    "terminal_host",
                    .{},
                    "tmux startup failed id={s} code={d}",
                    .{ self.id, frame.value },
                );
                const failure: StartupFailure = switch (frame.value) {
                    1 => .shell_unavailable,
                    2 => .profile_failed,
                    3 => .control_failed,
                    else => {
                        self.markLost();
                        return;
                    },
                };
                self.failClosed(switch (failure) {
                    .shell_unavailable => .shell_unavailable,
                    .profile_failed, .control_failed => .startup_failed,
                });
            },
            .invalid_term => {
                telemetry.log(
                    .err,
                    "terminal_host",
                    .{},
                    "tmux launcher reported invalid term id={s}",
                    .{self.id},
                );
                self.markLost();
            },
        }
    }

    fn publishStarted(self: *Session, raw_pid: u32) void {
        const pid = std.math.cast(std.posix.pid_t, raw_pid) orelse {
            self.failClosed(.session_lost);
            return;
        };
        var pid_buffer: [32]u8 = undefined;
        const pid_text = std.fmt.bufPrint(&pid_buffer, "{d}", .{pid}) catch {
            self.failClosed(.session_lost);
            return;
        };
        const recovered_token = if (self.recovered_start_identity and
            self.child_pid == pid)
            self.child_token
        else
            null;
        const token: ?process_identity.ProcessInstanceToken =
            if (recovered_token) |value|
                value
            else
                self.durable.profile.process_provider.captureToken(
                    self.alloc,
                    pid_text,
                ) catch null;
        if (token == null) {
            telemetry.log(
                .err,
                "terminal_host",
                .{},
                "tmux recovered child identity unavailable id={s} pid={d}",
                .{ self.id, pid },
            );
            self.failClosed(.process_identity_unavailable);
            return;
        }
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.lifecycle != .starting or
            (self.child_pid != null and !self.recovered_start_identity))
        {
            telemetry.log(
                .err,
                "terminal_host",
                .{},
                "terminal child start rejected id={s} lifecycle={s} pending={any}",
                .{ self.id, @tagName(self.lifecycle), self.recovered_start_identity },
            );
            self.persistLostLocked(io_mod.milliTimestamp());
        } else {
            self.durable.mark_started(
                pid_text,
                token.?,
                io_mod.milliTimestamp(),
            ) catch |err| {
                telemetry.log(
                    .err,
                    "terminal_host",
                    .{},
                    "starting record update failed id={s} err={s}",
                    .{ self.id, @errorName(err) },
                );
                self.persistLostLocked(io_mod.milliTimestamp());
                self.mutex.unlock(zio);
                self.closeLiveness();
                return;
            };
            self.child_pid = pid;
            self.child_token = token;
            self.timeout_at_ms = self.durable.record.timeout_at_ms;
            self.recovered_start_identity = false;
            self.lifecycle = contracts.transition_lifecycle(
                self.lifecycle,
                .child_started,
            ) catch unreachable;
        }
        const failed = self.lifecycle == .lost;
        self.mutex.unlock(zio);
        if (failed) {
            self.closeLiveness();
            return;
        }
        self.startTimeoutWatcher() catch |err| {
            telemetry.log(
                .err,
                "terminal_host",
                .{},
                "terminal timeout watcher failed id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
            self.markLost();
        };
    }

    fn setTerm(self: *Session, term: std.process.Child.Term) void {
        const zio = io_mod.getIo();
        self.timeout_done.set(zio);
        self.write_mutex.lockUncancelable(zio);
        self.mutex.lockUncancelable(zio);
        const final_checkpoint = self.lifecycle == .running and self.screen_available;
        if (final_checkpoint) {
            self.checkpointLocked(
                self.durable.output_cursor(),
                self.durable.profile.clock_ms(),
            ) catch |err| {
                telemetry.log(
                    .err,
                    "terminal_host",
                    .{},
                    "final screen checkpoint failed id={s} err={s}",
                    .{ self.id, @errorName(err) },
                );
            };
        }
        self.mutex.unlock(zio);
        self.write_mutex.unlock(zio);
        self.mutex.lockUncancelable(zio);
        if (self.close_committed) {
            self.term = term;
            self.lifecycle = .closed;
            self.mutex.unlock(zio);
            self.closeLiveness();
            return;
        }
        if (self.lifecycle != .running) {
            if (self.lifecycle == .starting) {
                telemetry.log(
                    .err,
                    "terminal_host",
                    .{},
                    "terminal exited before start publication id={s}",
                    .{self.id},
                );
                self.persistLostLocked(self.durable.profile.clock_ms());
                self.start_failure = .startup_failed;
            }
            self.mutex.unlock(zio);
            self.closeLiveness();
            return;
        }
        const persisted: terminal_store.PersistedTermination = switch (term) {
            .exited => |code| .{ .exited = code },
            .signal => |signal| .{ .signal = @intFromEnum(signal) },
            .stopped, .unknown => {
                self.persistLostLocked(self.durable.profile.clock_ms());
                self.mutex.unlock(zio);
                self.closeLiveness();
                return;
            },
        };
        const now_ms = self.durable.profile.clock_ms();
        self.durable.persist_termination(
            persisted,
            now_ms,
        ) catch |err| {
            telemetry.log(
                .err,
                "terminal_host",
                .{},
                "termination persistence failed id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
            self.persistLostLocked(self.durable.profile.clock_ms());
            self.mutex.unlock(zio);
            self.closeLiveness();
            return;
        };
        self.term = term;
        self.lifecycle = contracts.transition_lifecycle(
            self.lifecycle,
            .child_exited,
        ) catch unreachable;
        self.mutex.unlock(zio);
    }

    fn failClosed(
        self: *Session,
        code: contracts.StructuredErrorCode,
    ) void {
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.lifecycle == .starting or self.lifecycle == .running) {
            self.persistLostLocked(io_mod.milliTimestamp());
            self.start_failure = code;
        }
        self.mutex.unlock(zio);
        self.closeLiveness();
    }

    fn closeLiveness(self: *Session) void {
        const zio = io_mod.getIo();
        self.write_mutex.lockUncancelable(zio);
        defer self.write_mutex.unlock(zio);
        self.mutex.lockUncancelable(zio);
        const file = self.liveness_file;
        self.liveness_file = null;
        self.mutex.unlock(zio);
        if (file) |value| value.close(zio);
    }

    fn markLost(self: *Session) void {
        telemetry.log(
            .err,
            "terminal_host",
            .{},
            "terminal marked lost id={s}",
            .{self.id},
        );
        const zio = io_mod.getIo();
        self.timeout_done.set(zio);
        self.mutex.lockUncancelable(zio);
        if (self.lifecycle == .starting or self.lifecycle == .running) {
            self.persistLostLocked(io_mod.milliTimestamp());
            if (self.start_failure == null) self.start_failure = .session_lost;
        }
        self.mutex.unlock(zio);
        self.closeLiveness();
    }

    fn persistLostLocked(self: *Session, now_ms: i64) void {
        if (self.close_committed) {
            self.lifecycle = .lost;
            if (self.start_failure == null) self.start_failure = .session_lost;
            return;
        }
        self.durable.persist_lost(now_ms) catch |err| {
            telemetry.log(
                .err,
                "terminal_host",
                .{},
                "lost record update failed id={s} err={s}",
                .{ self.id, @errorName(err) },
            );
        };
        self.lifecycle = .lost;
        if (self.start_failure == null) self.start_failure = .session_lost;
    }

    fn establishStartupBoundary(self: *Session) bool {
        self.command_boundary_done.reset();
        self.command_boundary_requested.store(true, .release);
        if (!self.output_active.load(.acquire)) {
            self.command_boundary_requested.store(false, .release);
            return false;
        }
        self.command_boundary_done.waitUncancelable(io_mod.getIo());
        return self.output_active.load(.acquire);
    }

    fn commitStartupBoundary(self: *Session) std.Io.Cancelable!void {
        if (self.command != null) {
            try maybeDelayForTest(test_config.get().terminal_test_command_boundary_delay_ms);
        }
        const zio = io_mod.getIo();
        self.mutex.lockUncancelable(zio);
        if (self.command != null) {
            self.command_start_cursor = self.durable.output_cursor();
            self.startup_match_seen = false;
        }
        self.last_output_ms = io_mod.milliTimestamp();
        self.mutex.unlock(zio);
    }

    fn releaseCommandEvaluation(self: *Session) bool {
        const zio = io_mod.getIo();
        self.write_mutex.lockUncancelable(zio);
        defer self.write_mutex.unlock(zio);
        self.mutex.lockUncancelable(zio);
        const file = self.liveness_file;
        const tmux = if (self.tmux_backend) |*backend| backend else null;
        const running = self.lifecycle == .running;
        self.mutex.unlock(zio);
        if (!running) return false;
        if (tmux) |backend| {
            backend.releaseCommand() catch |err| {
                telemetry.log(.err, "terminal_host", .{}, "tmux command release failed id={s} err={s}", .{ self.id, @errorName(err) });
                return false;
            };
            return true;
        }
        if (file == null) return false;
        file.?.writeStreamingAll(
            zio,
            &.{command_release_byte},
        ) catch |err| {
            telemetry.log(.err, "terminal_host", .{}, "command release write failed id={s} err={s}", .{ self.id, @errorName(err) });
            return false;
        };
        return true;
    }
};

fn pinnedShell(
    requested: contracts.ShellSpec,
    resolved_path: []const u8,
) contracts.ShellSpec {
    return .{ .executable = .{
        .path = resolved_path,
        .clean_start = switch (requested) {
            .user_login => false,
            .executable => |value| value.clean_start,
        },
    } };
}

fn screenAction(
    session: *Session,
    request: contracts.SessionRequest,
) !contracts.OwnedResult {
    const authorization = try session.durable.authorize(
        request.authority.?,
        .screen,
    );
    const zio = io_mod.getIo();
    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    var recovered: ?terminal_engine.Grid = null;
    defer if (recovered) |*grid| grid.deinit();
    const grid = if (session.screen_available)
        &session.engine
    else blk: {
        recovered = try reconstructEngine(session.alloc, &session.durable);
        break :blk &recovered.?;
    };
    var snapshot = try grid.renderSnapshot(session.alloc);
    defer snapshot.deinit(session.alloc);
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .screen = .{
            .session = session.factsLocked(authorization),
            .snapshot = snapshot.view(),
        } } },
    ) catch return error.OutOfMemory;
}

fn screenDurable(
    alloc: Allocator,
    durable: *terminal_store.DurableSession,
    authorization: terminal_store.Authorization,
) !contracts.OwnedResult {
    var grid = try reconstructEngine(alloc, durable);
    defer grid.deinit();
    var snapshot = try grid.renderSnapshot(alloc);
    defer snapshot.deinit(alloc);
    const facts = projectedFacts(durable.facts(), authorization);
    return contracts.OwnedResult.init(
        alloc,
        .{ .success = .{ .screen = .{
            .session = facts,
            .snapshot = snapshot.view(),
        } } },
    ) catch return error.OutOfMemory;
}

inline fn failReconstructedGrid(err: anytype) @TypeOf(err)!terminal_engine.Grid {
    return @errorCast(failReconstructedGridDynamic(err));
}

noinline fn failReconstructedGridDynamic(err: anyerror) anyerror!terminal_engine.Grid {
    return err;
}

fn reconstructEngine(
    alloc: Allocator,
    durable: *terminal_store.DurableSession,
) !terminal_engine.Grid {
    const initial = contracts.RawCursor{ .segment = 1, .offset = 0 };
    const available = durable.available_cursor();
    const output = durable.output_cursor();
    const checkpoint_reason: contracts.ScreenUnavailableReason = switch (durable.record.screen_recovery) {
        .available => .corrupt,
        .unavailable => |reason| reason,
    };

    var checkpoint = durable.load_checkpoint(alloc) catch |err| {
        const reason = terminal_store.checkpoint_load_unavailable_reason(err) orelse
            return err;
        return replayFromStart(
            alloc,
            durable,
            initial,
            available,
            output,
            reason,
        );
    } orelse return replayFromStart(
        alloc,
        durable,
        initial,
        available,
        output,
        checkpoint_reason,
    );
    defer checkpoint.deinit(alloc);
    if (checkpoint.envelope.engine_schema_revision !=
        terminal_engine.checkpoint_schema_revision)
    {
        return replayFromStart(
            alloc,
            durable,
            initial,
            available,
            output,
            .unsupported_schema,
        );
    }
    if (!terminal_store.contiguous_after_checkpoint(
        checkpoint.envelope,
        available,
        output,
    )) {
        try durable.mark_screen_unavailable(.raw_gap, io_mod.milliTimestamp());
        return failReconstructedGrid(error.ScreenRawGap);
    }

    var grid = terminal_engine.Grid.restoreCheckpoint(
        alloc,
        checkpoint.payload,
    ) catch |err| {
        const reason = engine_checkpoint_unavailable_reason(err) orelse
            return err;
        return replayFromStart(
            alloc,
            durable,
            initial,
            available,
            output,
            reason,
        );
    };
    errdefer grid.deinit();
    if (grid.rows != durable.record.dimensions.rows or
        grid.cols != durable.record.dimensions.columns)
    {
        return replayFromStart(
            alloc,
            durable,
            initial,
            available,
            output,
            .corrupt,
        );
    }
    replayEngine(
        alloc,
        durable,
        &grid,
        checkpoint.envelope.applied_cursor,
        output,
    ) catch |err| switch (err) {
        error.OutOfMemory => return failReconstructedGrid(error.OutOfMemory),
        error.ScreenRawGap, error.MissingJournalSegment => {
            try durable.mark_screen_unavailable(.raw_gap, io_mod.milliTimestamp());
            return failReconstructedGrid(error.ScreenRawGap);
        },
        error.ScreenCorrupt, error.CorruptJournalSegment => {
            try durable.mark_screen_unavailable(.corrupt, io_mod.milliTimestamp());
            return failReconstructedGrid(error.ScreenCorrupt);
        },
        else => return err,
    };
    return grid;
}

fn engine_checkpoint_unavailable_reason(
    err: anyerror,
) ?contracts.ScreenUnavailableReason {
    return switch (err) {
        error.UnsupportedEngineRevision => .unsupported_schema,
        error.CheckpointTooLarge,
        error.InvalidEngineCheckpoint,
        error.InvalidGridSize,
        => .corrupt,
        else => null,
    };
}

fn replayFromStart(
    alloc: Allocator,
    durable: *terminal_store.DurableSession,
    initial: contracts.RawCursor,
    available: contracts.RawCursor,
    output: contracts.RawCursor,
    reason: contracts.ScreenUnavailableReason,
) !terminal_engine.Grid {
    const unavailable_reason: contracts.ScreenUnavailableReason = if (!durable.record.raw_replay_exact and
        reason == .missing)
        .resize_uncheckpointed
    else
        reason;
    if (!durable.record.raw_replay_exact) {
        try durable.mark_screen_unavailable(
            unavailable_reason,
            io_mod.milliTimestamp(),
        );
        return screenUnavailable(unavailable_reason);
    }
    if (contracts.compare_raw_cursors(available, initial) != .eq) {
        const gap_reason: contracts.ScreenUnavailableReason = if (reason == .retention_evicted)
            .retention_evicted
        else
            .raw_gap;
        try durable.mark_screen_unavailable(gap_reason, io_mod.milliTimestamp());
        return screenUnavailable(gap_reason);
    }
    var grid = try terminal_engine.Grid.init(
        alloc,
        durable.record.dimensions.columns,
        durable.record.dimensions.rows,
    );
    errdefer grid.deinit();
    replayEngine(alloc, durable, &grid, initial, output) catch |err| switch (err) {
        error.ScreenRawGap, error.MissingJournalSegment => {
            try durable.mark_screen_unavailable(.raw_gap, io_mod.milliTimestamp());
            return failReconstructedGrid(error.ScreenRawGap);
        },
        error.ScreenCorrupt, error.CorruptJournalSegment => {
            try durable.mark_screen_unavailable(.corrupt, io_mod.milliTimestamp());
            return failReconstructedGrid(error.ScreenCorrupt);
        },
        else => return err,
    };
    try durable.mark_screen_unavailable(
        unavailable_reason,
        io_mod.milliTimestamp(),
    );
    return grid;
}

fn replayEngine(
    alloc: Allocator,
    durable: *terminal_store.DurableSession,
    grid: *terminal_engine.Grid,
    start: contracts.RawCursor,
    output: contracts.RawCursor,
) !void {
    var cursor = start;
    while (contracts.compare_raw_cursors(cursor, output) == .lt) {
        var page = try durable.read(alloc, cursor, max_read_bytes);
        defer page.deinit(alloc);
        if (page.gap != null) return error.ScreenRawGap;
        const range = page.range orelse return error.ScreenCorrupt;
        if (contracts.compare_raw_cursors(range.start, cursor) != .eq or
            contracts.compare_raw_cursors(range.end, cursor) != .gt or
            contracts.compare_raw_cursors(range.end, output) == .gt)
        {
            return error.ScreenCorrupt;
        }
        var result = grid.feedMode(page.output, .journal_replay) catch |err| {
            if (replay_feed_error_is_corrupt(err)) return error.ScreenCorrupt;
            return err;
        };
        defer result.deinit(alloc);
        if (result.replies.items.len != 0) return error.ScreenCorrupt;
        cursor = range.end;
    }
    if (contracts.compare_raw_cursors(cursor, output) != .eq) {
        return error.ScreenRawGap;
    }
}

fn replay_feed_error_is_corrupt(err: anyerror) bool {
    return switch (err) {
        error.CombiningPoolCapacityExceeded,
        error.ControlStringTooLarge,
        error.HyperlinkPoolCapacityExceeded,
        error.InvalidFeedMode,
        error.InvalidParserState,
        error.ReplyEffectCapacityExceeded,
        error.SynchronizedUpdateTooLarge,
        error.TooManyCsiIntermediates,
        error.TooManyCsiParameters,
        => true,
        else => false,
    };
}

fn screenUnavailable(reason: contracts.ScreenUnavailableReason) anyerror {
    return switch (reason) {
        .missing => error.ScreenMissing,
        .corrupt => error.ScreenCorrupt,
        .unsupported_schema => error.ScreenUnsupported,
        .retention_evicted => error.ScreenRetentionEvicted,
        .raw_gap => error.ScreenRawGap,
        .resize_uncheckpointed => error.ScreenResizeUncheckpointed,
    };
}

fn readAction(
    session: *Session,
    request: contracts.ReadRequest,
) !contracts.OwnedResult {
    const authorization = try session.durable.authorize(
        request.authority.?,
        .read,
    );
    const zio = io_mod.getIo();
    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    defer session.durable.release_completed_handles();
    var page = try session.durable.read(
        session.alloc,
        request.cursor,
        max_read_bytes,
    );
    defer page.deinit(session.alloc);
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .read = .{
            .session = session.factsLocked(authorization),
            .output = page.output,
            .raw_range = page.range,
        } } },
    ) catch return error.OutOfMemory;
}

fn writeAction(
    session: *Session,
    request: contracts.WriteRequest,
    cancelled: *const std.atomic.Value(bool),
) !contracts.OwnedResult {
    const zio = io_mod.getIo();
    session.write_mutex.lockUncancelable(zio);
    defer session.write_mutex.unlock(zio);
    if (cancelled.load(.acquire)) return error.Cancelled;
    if (request.lease == .use) {
        const hooks = test_config.get();
        signalTestBarrier(hooks.terminal_test_write_barrier_path);
        try maybeDelayForTest(hooks.terminal_test_write_delay_ms);
    }

    const authorization = switch (request.lease) {
        .acquire => try session.durable.acquire_write_lease(
            request.authority.?,
            io_mod.milliTimestamp(),
        ),
        .release => try session.durable.release_write_lease(
            request.authority.?,
            io_mod.milliTimestamp(),
        ),
        .use => try session.durable.authorize_write(request.authority.?),
        .revoke => blk: {
            const claim = request.authority.?;
            const auth = try session.durable.authorize(claim, .close);
            try session.durable.revoke_claim(
                claim,
                io_mod.milliTimestamp(),
            );
            session.mutex.lockUncancelable(zio);
            session.input_quiesced = true;
            session.mutex.unlock(zio);
            break :blk auth;
        },
    };

    if (request.lease == .acquire or
        request.lease == .release or
        request.lease == .revoke)
    {
        session.mutex.lockUncancelable(zio);
        defer session.mutex.unlock(zio);
        var facts = session.durable.facts();
        facts.next_actions = if (request.lease == .revoke)
            .{}
        else
            contracts.project_next_actions(
                session.lifecycle,
                authorization.controls,
                authorization.actor,
                facts.attention,
            );
        return contracts.OwnedResult.init(
            session.alloc,
            .{ .success = .{ .write = .{
                .session = facts,
                .accepted_bytes = 0,
            } } },
        ) catch return error.OutOfMemory;
    }

    var encoded = try encodeWritePayload(session.alloc, request.payload.?);
    defer encoded.deinit(session.alloc);
    session.mutex.lockUncancelable(zio);
    const running = session.lifecycle == .running;
    const master_fd = if (session.input_quiesced) null else session.master_fd;
    const tmux_ready = !session.input_quiesced and session.tmux_backend != null;
    session.mutex.unlock(zio);
    if (!running or (master_fd == null and !tmux_ready)) {
        return error.InvalidLifecycle;
    }

    if (session.tmux_backend) |*backend| {
        const paste = switch (request.payload.?) {
            .paste => true,
            .text, .keys, .controls => false,
        };
        try backend.write(encoded.items, paste);
    } else {
        try writeAllFd(master_fd.?, encoded.items, true);
    }

    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .write = .{
            .session = session.factsLocked(authorization),
            .accepted_bytes = @intCast(encoded.items.len),
        } } },
    ) catch return error.OutOfMemory;
}

fn inspectAction(
    session: *Session,
    request: contracts.SessionRequest,
) !contracts.OwnedResult {
    const authorization = try session.durable.authorize(
        request.authority.?,
        .inspect,
    );
    const zio = io_mod.getIo();
    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .inspect = .{
            .session = session.factsLocked(authorization),
            .shell = session.shell,
            .cwd = session.cwd,
            .command = session.command,
        } } },
    ) catch return error.OutOfMemory;
}

fn resizeAction(
    session: *Session,
    request: contracts.ResizeRequest,
) !contracts.OwnedResult {
    const zio = io_mod.getIo();
    session.write_mutex.lockUncancelable(zio);
    defer session.write_mutex.unlock(zio);
    const authorization = try session.durable.authorize(
        request.authority.?,
        .resize,
    );
    session.mutex.lockUncancelable(zio);
    const fd = session.master_fd;
    const tmux_ready = session.tmux_backend != null;
    const valid = session.lifecycle == .starting or session.lifecycle == .running;
    if (!valid or (fd == null and !tmux_ready)) {
        session.mutex.unlock(zio);
        return error.InvalidLifecycle;
    }
    if (!session.screen_available) {
        session.mutex.unlock(zio);
        return error.ScreenCorrupt;
    }
    const previous_dimensions = session.dimensions;
    const now_ms = io_mod.milliTimestamp();
    session.durable.check_resize_capacity(request.dimensions) catch |err| {
        session.mutex.unlock(zio);
        return err;
    };
    const previous_payload = session.engine.checkpointPayload(session.alloc) catch |err| {
        session.mutex.unlock(zio);
        return err;
    };
    defer session.alloc.free(previous_payload);
    var resized_engine = terminal_engine.Grid.restoreCheckpoint(
        session.alloc,
        previous_payload,
    ) catch |err| {
        session.mutex.unlock(zio);
        return err;
    };
    var resized_engine_owned = true;
    defer if (resized_engine_owned) resized_engine.deinit();
    resized_engine.resize(
        request.dimensions.columns,
        request.dimensions.rows,
    ) catch |err| {
        session.mutex.unlock(zio);
        return err;
    };
    session.durable.resize(request.dimensions, now_ms) catch |err| {
        session.mutex.unlock(zio);
        return err;
    };
    session.engine.deinit();
    session.engine = resized_engine;
    resized_engine_owned = false;
    session.dimensions = request.dimensions;
    session.mutex.unlock(zio);
    if (session.tmux_backend) |*backend| {
        backend.resize(request.dimensions) catch |err| {
            rollbackTmuxResize(
                session,
                previous_dimensions,
                previous_payload,
            );
            return err;
        };
    } else {
        resizeFd(fd.?, request.dimensions) catch |err| {
            rollbackDurableResize(
                session,
                fd.?,
                previous_dimensions,
                previous_payload,
            );
            return err;
        };
        if (!session.signalNative(std.c.SIG.WINCH)) {
            rollbackDurableResize(
                session,
                fd.?,
                previous_dimensions,
                previous_payload,
            );
            return error.ProcessIdentityUnavailable;
        }
    }
    if (session.tmux_backend != null and tmuxResizeCheckpointFailure()) {
        rollbackTmuxResize(
            session,
            previous_dimensions,
            previous_payload,
        );
        return error.InjectedFailure;
    }
    session.mutex.lockUncancelable(zio);
    session.checkpointLocked(session.durable.output_cursor(), now_ms) catch |err| {
        session.mutex.unlock(zio);
        if (session.tmux_backend != null) {
            rollbackTmuxResize(
                session,
                previous_dimensions,
                previous_payload,
            );
        } else {
            rollbackDurableResize(
                session,
                fd.?,
                previous_dimensions,
                previous_payload,
            );
        }
        return err;
    };
    session.mutex.unlock(zio);
    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .resize = .{
            .session = session.factsLocked(authorization),
            .dimensions = request.dimensions,
        } } },
    ) catch return error.OutOfMemory;
}

fn tmuxResizeCheckpointFailure() bool {
    const value = test_config.get().terminal_test_tmux_resize_checkpoint_failure orelse return false;
    return std.mem.eql(u8, value, "allocation") or
        std.mem.eql(u8, value, "storage") or
        std.mem.eql(u8, value, "checkpoint");
}

fn tmuxRecoveryFailure(session_id: []const u8, point: []const u8) bool {
    const hooks = test_config.get();
    const value = hooks.terminal_test_tmux_recovery_failure orelse return false;
    if (!std.mem.eql(u8, value, point)) return false;
    const selected_session = hooks.terminal_test_tmux_recovery_session_id orelse return true;
    return std.mem.eql(u8, selected_session, session_id);
}

fn rollbackDurableResize(
    session: *Session,
    fd: std.posix.fd_t,
    dimensions: contracts.Dimensions,
    checkpoint_payload: []const u8,
) void {
    resizeFd(fd, dimensions) catch |err| {
        const zio = io_mod.getIo();
        session.mutex.lockUncancelable(zio);
        session.screen_available = false;
        session.mutex.unlock(zio);
        telemetry.log(
            .err,
            "terminal_host",
            .{},
            "terminal resize rollback failed id={s} err={s}",
            .{ session.id, @errorName(err) },
        );
        return;
    };
    if (!session.signalNative(std.c.SIG.WINCH)) {
        const zio = io_mod.getIo();
        session.mutex.lockUncancelable(zio);
        session.screen_available = false;
        session.mutex.unlock(zio);
        telemetry.log(
            .err,
            "terminal_host",
            .{},
            "terminal resize rollback signal failed id={s}",
            .{session.id},
        );
        return;
    }
    restoreDurableResize(session, dimensions, checkpoint_payload);
}

fn rollbackTmuxResize(
    session: *Session,
    dimensions: contracts.Dimensions,
    checkpoint_payload: []const u8,
) void {
    const backend = if (session.tmux_backend) |*value| value else return;
    backend.resize(dimensions) catch |err| {
        const zio = io_mod.getIo();
        session.mutex.lockUncancelable(zio);
        session.screen_available = false;
        session.mutex.unlock(zio);
        telemetry.log(
            .err,
            "terminal_host",
            .{},
            "tmux resize rollback failed id={s} err={s}",
            .{ session.id, @errorName(err) },
        );
        return;
    };
    restoreDurableResize(session, dimensions, checkpoint_payload);
}

fn restoreDurableResize(
    session: *Session,
    dimensions: contracts.Dimensions,
    checkpoint_payload: []const u8,
) void {
    var restored = terminal_engine.Grid.restoreCheckpoint(
        session.alloc,
        checkpoint_payload,
    ) catch |err| {
        const zio = io_mod.getIo();
        session.mutex.lockUncancelable(zio);
        session.screen_available = false;
        session.mutex.unlock(zio);
        telemetry.log(
            .err,
            "terminal_host",
            .{},
            "screen resize rollback failed id={s} err={s}",
            .{ session.id, @errorName(err) },
        );
        return;
    };
    var restored_owned = true;
    defer if (restored_owned) restored.deinit();
    const zio = io_mod.getIo();
    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    session.durable.resize(dimensions, io_mod.milliTimestamp()) catch |err| {
        session.screen_available = false;
        telemetry.log(
            .err,
            "terminal_host",
            .{},
            "durable resize rollback failed id={s} err={s}",
            .{ session.id, @errorName(err) },
        );
        return;
    };
    session.engine.deinit();
    session.engine = restored;
    restored_owned = false;
    session.dimensions = dimensions;
    session.screen_available = true;
    session.checkpointLocked(
        session.durable.output_cursor(),
        io_mod.milliTimestamp(),
    ) catch |err| telemetry.log(
        .err,
        "terminal_host",
        .{},
        "screen resize rollback checkpoint failed id={s} err={s}",
        .{ session.id, @errorName(err) },
    );
}

fn signalAction(
    session: *Session,
    request: contracts.SignalRequest,
) !contracts.OwnedResult {
    const zio = io_mod.getIo();
    session.write_mutex.lockUncancelable(zio);
    defer session.write_mutex.unlock(zio);
    const authorization = try session.durable.authorize(
        request.authority.?,
        .signal,
    );
    if (!(try session.signalTerminalProcesses(request.signal) orelse false)) {
        return error.ProcessIdentityUnavailable;
    }
    session.mutex.lockUncancelable(zio);
    defer session.mutex.unlock(zio);
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .signal = .{
            .session = session.factsLocked(authorization),
            .signal = request.signal,
        } } },
    ) catch return error.OutOfMemory;
}

fn terminalSignalCompleted(
    descendants: process_tree.DeliverySummary,
    shell_group: ProcessGroupDelivery,
) bool {
    return !descendants.incomplete and shell_group != .failed;
}

fn processGroupMissing(pid: std.posix.pid_t) bool {
    while (true) switch (std.c.errno(std.c.kill(
        -pid,
        @enumFromInt(0),
    ))) {
        .SUCCESS, .PERM => return false,
        .INTR => continue,
        .SRCH => return true,
        else => return false,
    };
}

test "running tmux recovery does not pause the published process group" {
    try std.testing.expect(!shouldPauseRecoveredTmuxProcess(
        .running,
        false,
        true,
    ));
    try std.testing.expect(shouldPauseRecoveredTmuxProcess(
        .starting,
        false,
        true,
    ));
}

fn failSignalStageForTest(stage: []const u8) bool {
    const requested = test_config.get().terminal_test_fail_signal_stage orelse return false;
    return std.mem.eql(u8, requested, stage);
}

fn forceCloseSignalIncomplete(tree_complete: ?bool) bool {
    return tree_complete == null or !tree_complete.?;
}

fn closeAction(
    session: *Session,
    request: contracts.CloseRequest,
) !contracts.OwnedResult {
    const zio = io_mod.getIo();
    session.write_mutex.lockUncancelable(zio);
    const close_started_at = io_mod.milliTimestamp();
    requireCloseCandidate(
        session.id,
        session.durable.begin_close(request.authority.?, close_started_at),
    ) catch |err| {
        session.write_mutex.unlock(zio);
        return err;
    };
    if (session.durable.record.backend == .tmux and
        (test_config.get().terminal_test_interrupt_close_after_commit orelse false))
    {
        session.write_mutex.unlock(zio);
        return error.InjectedTmuxCloseInterruption;
    }
    session.mutex.lockUncancelable(zio);
    session.input_quiesced = true;
    session.close_committed = true;
    session.mutex.unlock(zio);
    session.write_mutex.unlock(zio);
    const previous = zio.swapCancelProtection(.blocked);
    defer _ = zio.swapCancelProtection(previous);

    session.mutex.lockUncancelable(zio);
    var still_live = session.lifecycle == .starting or
        session.lifecycle == .running;
    session.mutex.unlock(zio);
    var force_signal_attempted = false;
    var force_tree_complete: ?bool = null;
    if (still_live) {
        const delivered = if (request.policy == .force) blk: {
            const tree_complete = session.signalTerminalProcesses(.kill) catch |err| {
                force_signal_attempted = true;
                telemetry.log(
                    .warn,
                    "terminal_host",
                    .{},
                    "force close tree signal failed id={s} err={s}; falling back to shell group",
                    .{ session.id, @errorName(err) },
                );
                break :blk session.signalProcess(.kill);
            };
            if (tree_complete) |complete| {
                force_signal_attempted = true;
                force_tree_complete = complete;
                break :blk complete;
            }
            break :blk false;
        } else session.signalProcess(.terminate);
        if (!delivered) session.markLost();
    }
    if (request.policy == .graceful and still_live) {
        const started = io_mod.milliTimestamp();
        while (io_mod.milliTimestamp() - started < graceful_close_ms) {
            session.mutex.lockUncancelable(zio);
            const done = session.lifecycle != .starting and
                session.lifecycle != .running;
            session.mutex.unlock(zio);
            if (done) break;
            io_mod.sleep(wait_poll_ns) catch unreachable;
        }
        session.mutex.lockUncancelable(zio);
        still_live = session.lifecycle == .starting or
            session.lifecycle == .running;
        session.mutex.unlock(zio);
        if (still_live and !session.signalProcess(.kill)) session.markLost();
    }

    if (still_live) {
        const started = io_mod.milliTimestamp();
        while (io_mod.milliTimestamp() - started < graceful_close_ms) {
            session.mutex.lockUncancelable(zio);
            still_live = session.lifecycle == .starting or
                session.lifecycle == .running;
            session.mutex.unlock(zio);
            if (!still_live) break;
            io_mod.sleep(wait_poll_ns) catch unreachable;
        }
        if (still_live) session.markLost();
    }

    session.mutex.lockUncancelable(zio);
    session.lifecycle = .closed;
    session.mutex.unlock(zio);
    session.finalizeBackend();
    if (session.tmux_backend) |*backend| {
        try backend.cleanupChecked(session.durable.profile.process_provider);
    }
    try session.durable.finish_close(io_mod.milliTimestamp());
    if (force_signal_attempted and forceCloseSignalIncomplete(force_tree_complete)) {
        return contracts.OwnedResult.init(
            session.alloc,
            .{ .failure = .{
                .action = .close,
                .code = .session_lost,
                .session_id = session.id,
            } },
        ) catch return error.OutOfMemory;
    }
    var facts = session.durable.facts();
    facts.next_actions = .{};
    return contracts.OwnedResult.init(
        session.alloc,
        .{ .success = .{ .close = .{
            .session = facts,
            .policy = request.policy,
        } } },
    ) catch return error.OutOfMemory;
}

const Pty = struct {
    master: std.posix.fd_t,
    slave: std.posix.fd_t,
};

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
extern "c" fn tcsetpgrp(fd: c_int, pgrp: std.c.pid_t) c_int;

fn openPty() !Pty {
    const master_flags = std.posix.O{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
        .NONBLOCK = true,
    };
    const master = posix_openpt(@bitCast(master_flags));
    if (master < 0) return error.PtyUnavailable;
    errdefer closeFd(master);
    if (grantpt(master) != 0 or unlockpt(master) != 0) {
        return error.PtyUnavailable;
    }
    const slave_name = ptsname(master) orelse return error.PtyUnavailable;
    const slave = try std.posix.openatZ(
        std.posix.AT.FDCWD,
        slave_name,
        .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
        },
        0,
    );
    return .{ .master = master, .slave = slave };
}

test "PTY output drains use a nonblocking master" {
    if (comptime !isSupported()) return test_tier.skip(.platform_unsupported, "PTYs are unavailable");
    const pty = try openPty();
    defer closeFd(pty.master);
    defer closeFd(pty.slave);

    const result = std.posix.system.fcntl(
        pty.master,
        std.posix.F.GETFL,
        @as(usize, 0),
    );
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(result));
    const flags: usize = @intCast(result);
    const nonblocking = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    try std.testing.expect(flags & nonblocking != 0);
}

fn resizeFd(fd: std.posix.fd_t, dimensions: contracts.Dimensions) !void {
    var size = std.posix.winsize{
        .row = dimensions.rows,
        .col = dimensions.columns,
        .xpixel = 0,
        .ypixel = 0,
    };
    if (std.c.ioctl(
        fd,
        ioctl_set_window_size,
        &size,
    ) < 0) return error.ResizeFailed;
}

fn setEcho(fd: std.posix.fd_t, enabled: bool) !void {
    var termios = try std.posix.tcgetattr(fd);
    termios.lflag.ECHO = enabled;
    try std.posix.tcsetattr(fd, .NOW, termios);
}

fn closeFd(fd: std.posix.fd_t) void {
    (std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = false },
    }).close(io_mod.getIo());
}

fn readExactFd(fd: std.posix.fd_t, destination: []u8) !void {
    var offset: usize = 0;
    while (offset < destination.len) {
        const count = try std.posix.read(fd, destination[offset..]);
        if (count == 0) return error.EndOfStream;
        offset += count;
    }
}

fn receiveSocketExact(
    socket: std.Io.net.Socket,
    destination: []u8,
    timeout_ms: i64,
) !void {
    var offset: usize = 0;
    while (offset < destination.len) {
        const incoming = try socket.receiveTimeout(
            io_mod.getIo(),
            destination[offset..],
            .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(timeout_ms),
            } },
        );
        if (incoming.data.len == 0) return error.EndOfStream;
        offset += incoming.data.len;
    }
}

fn writeAllFd(
    fd: std.posix.fd_t,
    bytes: []const u8,
    nonblocking: bool,
) !void {
    const file = std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = nonblocking },
    };
    try file.writeStreamingAll(io_mod.getIo(), bytes);
}

const ControlFrame = struct {
    kind: ControlKind,
    value: u32,
};

fn tmuxLifecycleTerminal(kind: tmux_session.LifecycleKind) bool {
    return switch (kind) {
        .command_exited,
        .command_signal,
        .startup_failed,
        .invalid_term,
        => true,
        .prepared, .shell_ready, .command_started => false,
    };
}

fn tmuxTerminalFrame(
    frames: []const tmux_session.LifecycleFrame,
) ?tmux_session.LifecycleFrame {
    for (frames) |frame| if (tmuxLifecycleTerminal(frame.kind)) return frame;
    return null;
}

fn tmuxShellPid(
    frames: []const tmux_session.LifecycleFrame,
) ?u32 {
    for (frames) |frame| switch (frame.kind) {
        .shell_ready => return frame.value,
        .prepared,
        .command_started,
        .command_exited,
        .command_signal,
        .startup_failed,
        .invalid_term,
        => {},
    };
    return null;
}

fn tmuxStartupFrameCount(frames: []const tmux_session.LifecycleFrame) usize {
    for (frames, 0..) |frame, index| {
        if (tmuxLifecycleTerminal(frame.kind)) return index;
    }
    return frames.len;
}

fn writeControlFd(fd: std.posix.fd_t, kind: ControlKind, value: u32) !void {
    var bytes: [control_frame_len]u8 = undefined;
    bytes[0] = @intFromEnum(kind);
    std.mem.writeInt(u32, bytes[1..5], value, .little);
    try writeAllFd(fd, &bytes, false);
}

fn readControlFile(file: std.Io.File) !ControlFrame {
    var bytes: [control_frame_len]u8 = undefined;
    try readExactFd(file.handle, &bytes);
    return .{
        .kind = switch (bytes[0]) {
            1 => .prepared,
            2 => .shell_ready,
            3 => .command_started,
            4 => .command_exited,
            5 => .command_signal,
            6 => .startup_failed,
            7 => .invalid_term,
            else => return error.InvalidControlFrame,
        },
        .value = std.mem.readInt(u32, bytes[1..5], .little),
    };
}

fn outputMain(session: *Session) void {
    defer {
        session.output_active.store(false, .release);
        if (session.command_boundary_requested.swap(false, .acq_rel)) {
            session.command_boundary_done.set(io_mod.getIo());
        }
        session.output_done.set(io_mod.getIo());
    }
    var buffer: [256 * 1024]u8 = undefined;
    const fd = session.master_fd orelse if (session.tmux_capture) |stream|
        stream.socket.handle
    else
        return;
    while (true) {
        if (session.command_boundary_requested.load(.acquire)) {
            while (readOutputChunk(session, fd, &buffer, 0) catch return) {}
            session.commitStartupBoundary() catch |err| {
                telemetry.log(.err, "terminal_host", .{}, "startup boundary cancelled id={s} err={s}", .{ session.id, @errorName(err) });
                session.markLost();
                return;
            };
            session.command_boundary_requested.store(false, .release);
            session.command_boundary_done.set(io_mod.getIo());
            continue;
        }
        _ = readOutputChunk(
            session,
            fd,
            &buffer,
            control_poll_ms,
        ) catch break;
    }
}

fn tmuxControlMain(session: *Session) void {
    defer {
        session.backend_done.set(io_mod.getIo());
        session.markNotLive();
    }
    var terminal_seen = false;
    while (!terminal_seen and !session.backend_detaching.load(.acquire)) {
        const backend = if (session.tmux_backend) |*value| value else {
            session.markLost();
            break;
        };
        const frames = backend.lifecycle() catch |err| {
            telemetry.log(
                .warn,
                "terminal_host",
                .{},
                "tmux lifecycle read deferred id={s} err={s}",
                .{ session.id, @errorName(err) },
            );
            io_mod.sleep(wait_poll_ns) catch |sleep_err| {
                telemetry.log(.err, "terminal_host", .{}, "tmux lifecycle cancelled id={s} err={s}", .{ session.id, @errorName(sleep_err) });
                session.markLost();
                break;
            };
            continue;
        };
        defer session.alloc.free(frames);
        if (session.tmux_lifecycle_index > frames.len) {
            session.markLost();
            break;
        }
        while (session.tmux_lifecycle_index < frames.len) {
            const frame = frames[session.tmux_lifecycle_index];
            session.tmux_lifecycle_index += 1;
            const control = ControlFrame{
                .kind = switch (frame.kind) {
                    .prepared => .prepared,
                    .shell_ready => .shell_ready,
                    .command_started => .command_started,
                    .command_exited => .command_exited,
                    .command_signal => .command_signal,
                    .startup_failed => .startup_failed,
                    .invalid_term => .invalid_term,
                },
                .value = frame.value,
            };
            terminal_seen = switch (control.kind) {
                .command_exited,
                .command_signal,
                .startup_failed,
                .invalid_term,
                => true,
                .prepared, .shell_ready, .command_started => false,
            };
            if (terminal_seen) {
                backend.stopCapture();
                if (session.tmux_capture) |stream| {
                    stream.close(io_mod.getIo());
                    session.tmux_capture = null;
                }
                session.output_done.waitUncancelable(io_mod.getIo());
            }
            if (control.kind == .shell_ready) {
                maybeDelayForTest(
                    test_config.get().terminal_test_tmux_shell_ready_host_delay_ms,
                ) catch |err| {
                    telemetry.log(.err, "terminal_host", .{}, "tmux lifecycle cancelled id={s} err={s}", .{ session.id, @errorName(err) });
                    session.markLost();
                    terminal_seen = true;
                    break;
                };
            }
            session.handleControl(control);
            if (terminal_seen) break;
        }
        if (!terminal_seen) io_mod.sleep(wait_poll_ns) catch |err| {
            telemetry.log(.err, "terminal_host", .{}, "tmux lifecycle cancelled id={s} err={s}", .{ session.id, @errorName(err) });
            session.markLost();
            break;
        };
    }

    if (session.tmux_backend) |*backend| backend.stopCapture();
    session.output_done.waitUncancelable(io_mod.getIo());
    if (session.output_thread) |thread| {
        thread.join();
        session.output_thread = null;
    }
    maybeDelayForTest(test_config.get().terminal_test_backend_cleanup_delay_ms) catch |err| telemetry.log(.err, "terminal_host", .{}, "cleanup delay cancelled id={s} err={s}", .{ session.id, @errorName(err) });
    const zio = io_mod.getIo();
    session.write_mutex.lockUncancelable(zio);
    if (session.tmux_capture) |stream| stream.close(zio);
    session.tmux_capture = null;
    session.mutex.lockUncancelable(zio);
    const close_committed = session.close_committed;
    session.mutex.unlock(zio);
    if (!close_committed and !session.backend_detaching.load(.acquire)) {
        if (session.tmux_backend) |*backend| backend.killSession();
    }
    session.write_mutex.unlock(zio);
}

fn controlMain(session: *Session) void {
    defer {
        session.backend_done.set(io_mod.getIo());
        session.markNotLive();
    }
    const control = session.control_file orelse return;
    while (true) {
        const frame = readControlFile(control) catch |err| {
            const zio = io_mod.getIo();
            session.mutex.lockUncancelable(zio);
            const reported = session.term != null or
                session.start_failure != null;
            session.mutex.unlock(zio);
            if (!reported) {
                telemetry.log(.err, "terminal_host", .{}, "launcher control read failed id={s} err={s}", .{ session.id, @errorName(err) });
                session.markLost();
            }
            break;
        };
        switch (frame.kind) {
            .command_exited,
            .command_signal,
            .startup_failed,
            .invalid_term,
            => {
                session.output_done.waitUncancelable(io_mod.getIo());
            },
            .prepared, .shell_ready, .command_started => {},
        }
        session.handleControl(frame);
    }
    if (session.launcher) |*child| {
        const term = child.wait(io_mod.getIo()) catch |err| blk: {
            telemetry.log(.err, "terminal_host", .{}, "launcher wait failed id={s} err={s}", .{ session.id, @errorName(err) });
            session.markLost();
            break :blk null;
        };
        const zio = io_mod.getIo();
        session.mutex.lockUncancelable(zio);
        const reported = session.term != null or session.lifecycle == .lost;
        session.mutex.unlock(zio);
        if (!reported and term != null) {
            switch (term.?) {
                .exited => |code| if (code != 0) session.markLost(),
                .signal, .stopped, .unknown => session.markLost(),
            }
        }
    }

    session.output_done.waitUncancelable(io_mod.getIo());
    if (session.output_thread) |thread| {
        thread.join();
        session.output_thread = null;
    }

    maybeDelayForTest(test_config.get().terminal_test_backend_cleanup_delay_ms) catch |err| telemetry.log(.err, "terminal_host", .{}, "cleanup delay cancelled id={s} err={s}", .{ session.id, @errorName(err) });

    const zio = io_mod.getIo();
    session.write_mutex.lockUncancelable(zio);
    session.mutex.lockUncancelable(zio);
    const master_fd = session.master_fd;
    const control_file = session.control_file;
    const liveness_file = session.liveness_file;
    session.master_fd = null;
    session.control_file = null;
    session.liveness_file = null;
    session.launcher = null;
    session.mutex.unlock(zio);
    if (master_fd) |fd| closeFd(fd);
    if (control_file) |file| file.close(zio);
    if (liveness_file) |file| file.close(zio);
    session.write_mutex.unlock(zio);
}

fn readOutputChunk(
    session: *Session,
    fd: std.posix.fd_t,
    buffer: []u8,
    timeout_ms: i32,
) !bool {
    const total = try readAvailableFd(fd, buffer, timeout_ms);
    if (total == 0) return false;
    session.appendOutput(buffer[0..total]);
    return true;
}

fn readAvailableFd(
    fd: std.posix.fd_t,
    buffer: []u8,
    timeout_ms: i32,
) !usize {
    var total: usize = 0;
    var poll_timeout = timeout_ms;
    while (total < buffer.len) {
        var poll_fds = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        _ = try std.posix.poll(&poll_fds, poll_timeout);
        const revents = poll_fds[0].revents;
        if (revents == 0) break;
        if (revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR) == 0) {
            if (total == 0) return error.EndOfStream;
            break;
        }
        const count = std.posix.read(fd, buffer[total..]) catch |err| {
            if (err == error.WouldBlock) {
                if (total == 0 and
                    revents & (std.posix.POLL.HUP | std.posix.POLL.ERR) != 0)
                {
                    return error.EndOfStream;
                }
                break;
            }
            if (total != 0) break;
            return err;
        };
        if (count == 0) {
            if (total == 0) return error.EndOfStream;
            break;
        }
        total += count;
        poll_timeout = 1;
    }
    return total;
}

test "terminal output drain reads final bytes after peer close" {
    try test_tier.requireSlow();
    if (comptime !isSupported()) return test_tier.skip(.platform_unsupported, "native terminal host is unavailable");
    var handles: [2]std.posix.fd_t = undefined;
    if (std.c.socketpair(
        std.c.AF.UNIX,
        std.c.SOCK.STREAM,
        0,
        &handles,
    ) != 0) return error.SocketPairFailed;
    defer closeFd(handles[0]);
    const sentinel = "FINAL_OUTPUT_SENTINEL";
    try (std.Io.File{
        .handle = handles[1],
        .flags = .{ .nonblocking = false },
    }).writeStreamingAll(io_mod.getIo(), sentinel);
    closeFd(handles[1]);

    var buffer: [128]u8 = undefined;
    const count = try readAvailableFd(handles[0], &buffer, 1000);
    try std.testing.expectEqualStrings(sentinel, buffer[0..count]);
    try std.testing.expectError(
        error.EndOfStream,
        readAvailableFd(handles[0], &buffer, 0),
    );
}

fn maybeDelayForTest(override_ms: ?u64) std.Io.Cancelable!void {
    const delay_ms = override_ms orelse return;
    const bounded_ms: u64 = @min(delay_ms, 5_000);
    try io_mod.sleep(bounded_ms * std.time.ns_per_ms);
}

fn signalTestBarrier(override_path: ?[]const u8) void {
    const path = override_path orelse return;
    var file = std.Io.Dir.createFileAbsolute(
        io_mod.getIo(),
        path,
        .{ .truncate = true },
    ) catch return;
    file.close(io_mod.getIo());
}

fn outcomeFromTerm(term: std.process.Child.Term) ?contracts.ReturnOutcome {
    return switch (term) {
        .exited => |code| .{ .exited = code },
        .signal => |signal| .{ .signal = @intFromEnum(signal) },
        .stopped, .unknown => null,
    };
}

fn returnOutcomeIsTerminal(outcome: contracts.ReturnOutcome) bool {
    return switch (outcome) {
        .exited, .signal => true,
        .started,
        .condition_met,
        .safety_ceiling,
        .cancelled,
        => false,
    };
}

fn launchFailureCode(err: anyerror) contracts.StructuredErrorCode {
    return switch (err) {
        error.MissingLoginShell => .shell_unavailable,
        error.PtyUnavailable,
        error.ResizeFailed,
        error.TerminalHostUnsupported,
        error.LauncherNotPrepared,
        error.TmuxUnavailable,
        => .pty_unavailable,
        error.TmuxIncompatible => .protocol_incompatible,
        error.RelativeShellPath,
        error.UnsupportedShell,
        error.LauncherConfigTooLarge,
        => .invalid_request,
        else => .startup_failed,
    };
}

fn signalValue(signal: contracts.Signal) std.c.SIG {
    return switch (signal) {
        .hangup => std.c.SIG.HUP,
        .interrupt => std.c.SIG.INT,
        .quit => std.c.SIG.QUIT,
        .terminate => std.c.SIG.TERM,
        .kill => std.c.SIG.KILL,
    };
}

fn signalFromInt(value: u32) ?std.posix.SIG {
    if (value == 0 or value > 255) return null;
    return @enumFromInt(value);
}

fn projectedFacts(
    facts: contracts.SessionFacts,
    authorization: terminal_store.Authorization,
) contracts.SessionFacts {
    var projected = facts;
    projected.next_actions = contracts.project_next_actions(
        facts.lifecycle,
        authorization.controls,
        authorization.actor,
        facts.attention,
    );
    return projected;
}

fn encodeWritePayload(
    alloc: Allocator,
    payload: contracts.WritePayload,
) Allocator.Error!std.ArrayList(u8) {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(alloc);
    switch (payload) {
        .text, .paste => |bytes| try result.appendSlice(alloc, bytes),
        .keys => |keys| for (keys) |key| {
            try result.appendSlice(alloc, keySequence(key));
        },
        .controls => |controls| for (controls) |control| {
            const byte = if (control.character == '?')
                @as(u8, 0x7f)
            else
                std.ascii.toUpper(control.character) & 0x1f;
            try result.append(alloc, byte);
        },
    }
    return result;
}

fn keySequence(key: contracts.NamedKey) []const u8 {
    return switch (key) {
        .enter => "\r",
        .tab => "\t",
        .escape => "\x1b",
        .backspace => "\x7f",
        .delete => "\x1b[3~",
        .insert => "\x1b[2~",
        .arrow_up => "\x1b[A",
        .arrow_down => "\x1b[B",
        .arrow_left => "\x1b[D",
        .arrow_right => "\x1b[C",
        .home => "\x1b[H",
        .end => "\x1b[F",
        .page_up => "\x1b[5~",
        .page_down => "\x1b[6~",
    };
}

test "write payload encoding preserves text paste keys and controls" {
    const alloc = std.testing.allocator;
    var text = try encodeWritePayload(alloc, .{ .text = "a\x00b" });
    defer text.deinit(alloc);
    try std.testing.expectEqualSlices(u8, "a\x00b", text.items);

    var paste = try encodeWritePayload(alloc, .{ .paste = "\xff\n" });
    defer paste.deinit(alloc);
    try std.testing.expectEqualSlices(u8, "\xff\n", paste.items);

    var keys = try encodeWritePayload(
        alloc,
        .{ .keys = &.{
            .enter,
            .tab,
            .escape,
            .backspace,
            .delete,
            .insert,
            .arrow_up,
            .arrow_down,
            .arrow_left,
            .arrow_right,
            .home,
            .end,
            .page_up,
            .page_down,
        } },
    );
    defer keys.deinit(alloc);
    try std.testing.expectEqualSlices(
        u8,
        "\r\t\x1b\x7f\x1b[3~\x1b[2~\x1b[A\x1b[B\x1b[D\x1b[C\x1b[H\x1b[F\x1b[5~\x1b[6~",
        keys.items,
    );

    var controls = try encodeWritePayload(
        alloc,
        .{ .controls = &.{
            .{ .character = 'c' },
            .{ .character = '?' },
        } },
    );
    defer controls.deinit(alloc);
    try std.testing.expectEqualSlices(u8, &.{ 3, 0x7f }, controls.items);
}

test "terminal outcomes preserve exact exit and signal status" {
    try std.testing.expectEqual(
        contracts.ReturnOutcome{ .exited = 23 },
        outcomeFromTerm(.{ .exited = 23 }).?,
    );
    try std.testing.expectEqual(
        contracts.ReturnOutcome{ .signal = @intFromEnum(std.posix.SIG.TERM) },
        outcomeFromTerm(.{ .signal = .TERM }).?,
    );
    try std.testing.expect(outcomeFromTerm(.{ .unknown = 1 }) == null);
    try std.testing.expect(outcomeFromTerm(.{ .stopped = .STOP }) == null);
    try std.testing.expectEqual(
        std.posix.SIG.SEGV,
        signalFromInt(@intFromEnum(std.posix.SIG.SEGV)).?,
    );
    try std.testing.expect(signalFromInt(0) == null);
    try std.testing.expect(signalFromInt(256) == null);
}

test "terminal signal completion requires checked descendants and shell group" {
    try std.testing.expect(terminalSignalCompleted(.{}, .delivered));
    try std.testing.expect(!terminalSignalCompleted(.{
        .delivered = 1,
        .incomplete = true,
    }, .delivered));
    try std.testing.expect(terminalSignalCompleted(.{ .delivered = 1 }, .missing));
    try std.testing.expect(!terminalSignalCompleted(.{ .delivered = 1, .incomplete = true }, .missing));
    try std.testing.expect(!terminalSignalCompleted(.{}, .failed));
}

fn ignoreWorkUpdate(_: ?*anyopaque, _: bool) void {}

const WorkProbe = struct {
    live: isize = 0,
    updates: usize = 0,

    fn update(raw: ?*anyopaque, added: bool) void {
        const self: *WorkProbe = @ptrCast(@alignCast(raw.?));
        self.live += if (added) 1 else -1;
        self.updates += 1;
    }
};

fn test_timestamp() i64 {
    return 100;
}

const TestDurableFixture = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    home: []u8,
    profile: terminal_store.ProfileStore,

    fn init(alloc: Allocator) !TestDurableFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        errdefer mem_utils.free(alloc, home);
        var root = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(
            std.testing.io,
            ".",
            .{ .iterate = true, .follow_symlinks = false },
        ) };
        defer root.close();
        var reirin = try io_mod.openOrCreateVerifiedPrivateDir(&root, ".reirin");
        defer reirin.close();
        var sessions = try io_mod.openOrCreateVerifiedPrivateDir(&reirin, "sessions");
        defer sessions.close();
        var owner = try io_mod.openOrCreateVerifiedPrivateDir(
            &sessions,
            "terminal-test-owner",
        );
        owner.close();
        return .{
            .alloc = alloc,
            .tmp = tmp,
            .home = home,
            .profile = blk: {
                var profile = try terminal_store.ProfileStore.init(
                    alloc,
                    home,
                    process_provider_mod.process_identity_test_provider,
                );
                profile.clock_ms = test_timestamp;
                break :blk profile;
            },
        };
    }

    fn deinit(self: *TestDurableFixture) void {
        self.profile.deinit();
        mem_utils.free(self.alloc, self.home);
        self.tmp.cleanup();
        self.* = undefined;
    }
};

fn testPersistence(cwd: []const u8) contracts.StartPersistence {
    return .{
        .grant = .{
            .principal = .{
                .profile_user = "terminal-test",
                .durable_session_id = "terminal-test-owner",
                .workspace_root = cwd,
                .cwd = cwd,
                .transport_role = .interactive,
                .backend = .native,
            },
            .actor = .agent,
            .controls = .full(),
            .generation = .{ .value = 1 },
        },
        .proof = .{ .bytes = @splat(7) },
    };
}

test "native terminal commands receive session environments after supervisor setup" {
    try test_tier.requireSlow();
    if (comptime !isSupported()) return test_tier.skip(.platform_unsupported, "requires native PTYs");
    std.Io.Dir.accessAbsolute(io_mod.getIo(), "/bin/bash", .{}) catch
        return test_tier.skip(.missing_tool, "/bin/bash is unavailable");
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    fixture.profile.process_provider = @import("../../tools/shell/process_provider.zig").provider;
    var supervisor: std.process.Environ.Map = .init(alloc);
    defer supervisor.deinit();
    try supervisor.put("HOME", fixture.home);
    try supervisor.put("PATH", "/usr/bin:/bin");
    try supervisor.put("SUPERVISOR_ONLY", "must-not-leak");
    var scope = io_mod.bindEnvironment(&supervisor);
    defer scope.deinit();
    var registry = try Registry.init(alloc, .{ .context = null, .update_fn = ignoreWorkUpdate }, &fixture.profile, "test-host", fixture.home, fixture.home);
    defer registry.deinit();
    var cancelled: std.atomic.Value(bool) = .init(false);
    for ([_]struct { value: []const u8, output: []const u8 }{
        .{ .value = "session-a", .output = "env-a" },
        .{ .value = "session-b", .output = "env-b" },
    }) |case| {
        const command = try std.fmt.allocPrint(alloc, "printf '%s/%s' \"$REIRIN_SESSION_TTY_TEST\" \"${{SUPERVISOR_ONLY-unset}}\" > {s}", .{case.output});
        defer alloc.free(command);
        const environment = [_]contracts.EnvironmentVariable{
            .{ .name = "HOME", .value = fixture.home },
            .{ .name = "PATH", .value = "/usr/bin:/bin" },
            .{ .name = "REIRIN_SESSION_TTY_TEST", .value = case.value },
        };
        var result = try registry.executeAuthorized(.{ .start = .{
            .cwd = fixture.home,
            .command = command,
            .shell = .{ .executable = .{ .path = "/bin/bash", .clean_start = true } },
            .return_when = .exit,
            .wait_ceiling_ms = 5_000,
            .timeout_ms = 5_000,
            .persistence = testPersistence(fixture.home),
            .environment = &environment,
        } }, &cancelled);
        defer result.deinit(alloc);
        if (result == .failure) {
            std.debug.print("native terminal environment start failed: {s}\n", .{@tagName(result.failure.code)});
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqual(contracts.ReturnOutcome{ .exited = 0 }, result.view().success.start.outcome);
        var output_file = try fixture.tmp.dir.openFile(io_mod.getIo(), case.output, .{});
        defer output_file.close(io_mod.getIo());
        const contents = try io_mod.readFileToEnd(alloc, &output_file, 1024);
        defer alloc.free(contents);
        const expected = try std.fmt.allocPrint(alloc, "{s}/unset", .{case.value});
        defer alloc.free(expected);
        try std.testing.expectEqualStrings(expected, contents);
    }
    try std.testing.expectEqualStrings("must-not-leak", supervisor.get("SUPERVISOR_ONLY").?);
    try std.testing.expect(supervisor.get("REIRIN_SESSION_TTY_TEST") == null);
}

fn checkSessionInitAllocationFailures(alloc: Allocator) !void {
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try mem_utils.dupe(alloc, "terminal-allocation");
    var id_owned = true;
    errdefer if (id_owned) mem_utils.free(alloc, id);
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .command = "printf ready",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .return_when = .{ .match = "ready" },
        },
        testPersistence("/workspace"),
        1,
    );
    id_owned = false;
    defer session.deinitUnlaunched();
}

test "session initialization owns durable resources" {
    try test_tier.requireSlow();
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkSessionInitAllocationFailures,
        .{},
    );
}

test "recovered session preserves workspace scope or rejects unsupported hosts" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    var persistence = testPersistence("/saved-workspace/cwd");
    persistence.grant.principal.workspace_root = "/saved-workspace";
    persistence.grant.principal.backend = .tmux;
    const durable = try terminal_store.DurableSession.create(&fixture.profile, .{
        .session_id = "terminal-recovered-scope",
        .host_identity = "test-host",
        .shell = "/bin/zsh",
        .cwd = "/saved-workspace/cwd",
        .command = "printf ready",
        .backend = .tmux,
        .dimensions = .{ .rows = 24, .columns = 80 },
        .persistence = persistence,
        .now_ms = 1,
    });
    var session = Session.initRecovered(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        durable,
    ) catch |err| {
        if (comptime !isSupported()) {
            try std.testing.expectEqual(error.TerminalHostUnsupported, err);
            return;
        }
        return err;
    };
    defer session.deinitUnlaunched();
    try std.testing.expect(isSupported());

    try std.testing.expectEqualStrings("/saved-workspace", session.workspace_root);
    try std.testing.expectEqualStrings("/saved-workspace/cwd", session.cwd);
}

test "terminal state does not release live work before backend cleanup" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-live-cleanup");
    var probe: WorkProbe = .{};
    var session = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
        1,
    );
    defer session.deinitUnlaunched();

    session.markLive();
    session.lifecycle = .running;
    session.setTerm(.{ .exited = 0 });
    try std.testing.expectEqual(@as(isize, 1), probe.live);
    try std.testing.expect(!session.isRecyclable());

    session.markNotLive();
    try std.testing.expectEqual(@as(isize, 0), probe.live);
    try std.testing.expect(session.isRecyclable());
    session.markNotLive();
    try std.testing.expectEqual(@as(usize, 2), probe.updates);
}

test "durable journal preserves startup matches" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-retention");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .command = "printf ready",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .return_when = .{ .match = "ready" },
        },
        testPersistence("/workspace"),
        1,
    );
    defer session.deinitUnlaunched();

    session.command_start_cursor = .{ .segment = 1, .offset = 0 };
    session.lifecycle = .running;
    session.appendOutputAt("ready", 2);
    const noise: [64]u8 = @splat('x');
    session.appendOutputAt(&noise, 3);
    try std.testing.expectEqual(@as(u64, 1), session.durable.record.output_cursor.segment);
    try std.testing.expect(session.startup_match_seen);
    try std.testing.expectEqual(
        contracts.ReturnOutcome.condition_met,
        session.matchConditionLocked(.{ .match = "ready" }, 10).?,
    );
}

test "command start match ignores profile output before its cursor" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-command-boundary");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .command = "printf boundary-match",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .return_when = .{ .match = "boundary-match" },
        },
        testPersistence("/workspace"),
        1,
    );
    defer session.deinitUnlaunched();

    session.appendOutputAt("profile boundary-match\n", 2);
    try std.testing.expect(!session.startup_match_seen);
    try std.testing.expect(session.matchConditionLocked(
        .{ .match = "boundary-match" },
        10,
    ) == null);

    session.command_start_cursor = session.durable.record.output_cursor;
    session.last_output_ms = 10;
    session.lifecycle = .running;
    session.appendOutputAt("target boundary-match\n", 11);
    try std.testing.expect(session.startup_match_seen);
    try std.testing.expectEqual(
        contracts.ReturnOutcome.condition_met,
        session.matchConditionLocked(
            .{ .match = "boundary-match" },
            11,
        ).?,
    );
    try std.testing.expect(session.matchConditionLocked(.{ .quiet = 100 }, 110) == null);
    try std.testing.expectEqual(
        contracts.ReturnOutcome.condition_met,
        session.matchConditionLocked(.{ .quiet = 100 }, 111).?,
    );
    session.lifecycle = .starting;
    try std.testing.expect(session.matchConditionLocked(.{ .quiet = 100 }, 111) == null);
    session.term = .{ .exited = 17 };
    try std.testing.expectEqual(
        contracts.ReturnOutcome{ .exited = 17 },
        session.matchConditionLocked(.{ .quiet = 100 }, 111).?,
    );
}

test "split partial bytes remain opaque and ordered" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-partial-bytes");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
        1,
    );
    defer session.deinitUnlaunched();

    session.appendOutputAt(&.{ 0xf0, 0x9f }, 2);
    session.appendOutputAt(&.{0x92}, 3);
    session.appendOutputAt(&.{ 0xa9, 0x00, 0xff }, 4);
    var page = try session.durable.read(
        alloc,
        .{ .segment = 1, .offset = 0 },
        16,
    );
    defer page.deinit(alloc);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0xf0, 0x9f, 0x92, 0xa9, 0x00, 0xff },
        page.output,
    );
    try std.testing.expectEqual(
        contracts.RawCursor{ .segment = 1, .offset = 6 },
        session.durable.record.output_cursor,
    );
}

test "checkpoint plus contiguous observational replay equals live screen" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-screen-replay");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .dimensions = .{ .rows = 4, .columns = 12 },
        },
        testPersistence("/workspace"),
        1,
    );
    defer session.deinitUnlaunched();

    session.appendOutputAt("hello\x1b[2;", 2);
    const checkpoint_cursor = session.durable.record.output_cursor;
    try session.checkpointLocked(checkpoint_cursor, 10);
    try session.durable.append("3H\xe7\x95\x8c\x1b[6n", 11);
    var live_result = try session.engine.feedMode(
        "3H\xe7\x95\x8c\x1b[6n",
        .native_live,
    );
    defer live_result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), live_result.replies.items.len);
    try std.testing.expectEqual(
        checkpoint_cursor,
        switch (session.durable.record.screen_recovery) {
            .available => |envelope| envelope.applied_cursor,
            .unavailable => return error.TestUnexpectedResult,
        },
    );

    var recovered = try reconstructEngine(alloc, &session.durable);
    defer recovered.deinit();
    const live_payload = try session.engine.checkpointPayload(alloc);
    defer alloc.free(live_payload);
    const recovered_payload = try recovered.checkpointPayload(alloc);
    defer alloc.free(recovered_payload);
    try std.testing.expectEqualSlices(u8, live_payload, recovered_payload);

    const unavailable_from = contracts.RawCursor{
        .segment = checkpoint_cursor.segment,
        .offset = checkpoint_cursor.offset + 1,
    };
    session.durable.record.available_from = unavailable_from;
    session.durable.record.raw_gap = .{
        .missing_from = checkpoint_cursor,
        .available_from = unavailable_from,
    };
    session.durable.record.journal_files[0].range.start = unavailable_from;
    session.durable.record.journal_files[0].payload_bytes =
        session.durable.record.output_cursor.offset - unavailable_from.offset;
    session.durable.record.journal_payload_bytes =
        session.durable.record.journal_files[0].payload_bytes;
    try std.testing.expectError(
        error.ScreenRawGap,
        reconstructEngine(alloc, &session.durable),
    );
    try std.testing.expectEqual(
        contracts.ScreenRecovery{ .unavailable = .raw_gap },
        session.durable.facts().screen_recovery,
    );
}

test "many small output chunks checkpoint only at store boundaries" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    fixture.profile.options.segment_bytes = 8;
    const id = try alloc.dupe(u8, "terminal-checkpoint-boundary");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .dimensions = .{ .rows = 2, .columns = 8 },
        },
        testPersistence("/workspace"),
        1,
    );
    defer session.deinitUnlaunched();
    var sink = try std.Io.Dir.openFileAbsolute(
        std.testing.io,
        "/dev/null",
        .{ .mode = .write_only },
    );
    defer sink.close(std.testing.io);
    session.master_fd = sink.handle;

    for (0..2) |_| session.appendOutputAt("x", 2);
    try std.testing.expectEqual(
        @as(u64, 0),
        session.durable.record.checkpoint_generation,
    );

    const block: [3]u8 = @splat('y');
    for (0..2) |_| session.appendOutputAt(&block, 3);
    try std.testing.expectEqual(
        @as(u64, 1),
        session.durable.record.checkpoint_generation,
    );
    try std.testing.expectEqual(
        session.durable.record.output_cursor,
        switch (session.durable.record.screen_recovery) {
            .available => |checkpoint| checkpoint.applied_cursor,
            .unavailable => return error.TestUnexpectedResult,
        },
    );

    for (0..2) |_| session.appendOutputAt("z", 4);
    try std.testing.expectEqual(
        @as(u64, 1),
        session.durable.record.checkpoint_generation,
    );
}

test "resize recovery never reflows raw output at final dimensions" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-resize-recovery");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .dimensions = .{ .rows = 2, .columns = 4 },
        },
        testPersistence("/workspace"),
        1,
    );
    var session_owned = true;
    defer if (session_owned) session.deinitUnlaunched();

    try session.durable.append("abcdef", 2);
    var feed = try session.engine.feedMode("abcdef", .native_live);
    feed.deinit(alloc);
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try session.engine.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("abcd", row.items);
    row.clearRetainingCapacity();
    try session.engine.rowTextTrimmed(2, &row);
    try std.testing.expectEqualStrings("ef", row.items);

    const resized = contracts.Dimensions{ .rows = 2, .columns = 6 };
    try session.engine.resize(resized.columns, resized.rows);
    try session.durable.resize(resized, 3);
    session.dimensions = resized;
    try session.checkpointLocked(session.durable.output_cursor(), 4);

    var recovered = try reconstructEngine(alloc, &session.durable);
    defer recovered.deinit();
    const live_payload = try session.engine.checkpointPayload(alloc);
    defer alloc.free(live_payload);
    const recovered_payload = try recovered.checkpointPayload(alloc);
    defer alloc.free(recovered_payload);
    try std.testing.expectEqualSlices(u8, live_payload, recovered_payload);

    var raw_at_final_size = try terminal_engine.Grid.init(
        alloc,
        resized.columns,
        resized.rows,
    );
    defer raw_at_final_size.deinit();
    var raw_feed = try raw_at_final_size.feedMode("abcdef", .journal_replay);
    raw_feed.deinit(alloc);
    row.clearRetainingCapacity();
    try raw_at_final_size.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("abcdef", row.items);
    row.clearRetainingCapacity();
    try session.engine.rowTextTrimmed(1, &row);
    try std.testing.expectEqualStrings("abcd", row.items);

    try session.durable.store_checkpoint(.{
        .engine_schema_revision = terminal_engine.checkpoint_schema_revision + 1,
        .applied_cursor = session.durable.output_cursor(),
        .payload_len = @intCast(live_payload.len),
        .checksum = contracts.checkpoint_checksum(live_payload),
    }, live_payload, 5);
    try std.testing.expect(!session.durable.record.raw_replay_exact);
    try std.testing.expectError(
        error.ScreenUnsupported,
        reconstructEngine(alloc, &session.durable),
    );
    try std.testing.expectEqual(
        contracts.ScreenRecovery{ .unavailable = .unsupported_schema },
        session.durable.facts().screen_recovery,
    );

    session.deinitUnlaunched();
    session_owned = false;
    const reopened = try fixture.profile.open_terminal(
        "terminal-resize-recovery",
    );
    defer fixture.profile.release_terminal(reopened);
    try std.testing.expectEqual(resized, reopened.record.dimensions);
    try std.testing.expect(!reopened.record.raw_replay_exact);
    try std.testing.expectEqual(
        contracts.ScreenRecovery{ .unavailable = .unsupported_schema },
        reopened.facts().screen_recovery,
    );
}

test "missing corrupt and unsupported checkpoints fall back only with full raw continuity" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-screen-fallback");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .dimensions = .{ .rows = 3, .columns = 10 },
        },
        testPersistence("/workspace"),
        1,
    );
    defer session.deinitUnlaunched();
    session.appendOutputAt("fallback", 2);

    const original_recovery = session.durable.record.screen_recovery;
    inline for (.{
        contracts.ScreenUnavailableReason.missing,
        .corrupt,
        .unsupported_schema,
    }) |reason| {
        session.durable.record.screen_recovery = .{ .unavailable = reason };
        var recovered = try reconstructEngine(alloc, &session.durable);
        defer recovered.deinit();
        try std.testing.expectEqual(@as(u21, 'f'), recovered.cellAt(1, 1).?.codepoint);
        try std.testing.expectEqual(
            contracts.ScreenRecovery{ .unavailable = reason },
            session.durable.facts().screen_recovery,
        );
    }

    session.durable.record.screen_recovery = .{ .unavailable = .corrupt };
    session.durable.record.available_from.offset = 1;
    session.durable.record.raw_gap = .{
        .missing_from = .{ .segment = 1, .offset = 0 },
        .available_from = .{ .segment = 1, .offset = 1 },
    };
    session.durable.record.journal_files[0].range.start.offset = 1;
    session.durable.record.journal_files[0].payload_bytes -= 1;
    session.durable.record.journal_payload_bytes -= 1;
    try std.testing.expectError(
        error.ScreenRawGap,
        reconstructEngine(alloc, &session.durable),
    );
    session.durable.record.available_from.offset = 0;
    session.durable.record.raw_gap = null;
    session.durable.record.journal_files[0].range.start.offset = 0;
    session.durable.record.journal_files[0].payload_bytes += 1;
    session.durable.record.journal_payload_bytes += 1;
    session.durable.record.screen_recovery = original_recovery;
}

test "checkpoint load allocation failure preserves durable recovery facts" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-checkpoint-load-oom");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .dimensions = .{ .rows = 2, .columns = 8 },
        },
        testPersistence("/workspace"),
        1,
    );
    defer session.deinitUnlaunched();

    session.appendOutputAt("checkpoint", 2);
    try session.checkpointLocked(
        session.durable.output_cursor(),
        10,
    );
    const recovery = session.durable.record.screen_recovery;
    const generation = session.durable.record.checkpoint_generation;
    const checkpoint_bytes = session.durable.record.checkpoint_payload_bytes;
    const cleanup_generation = session.durable.record.checkpoint_cleanup_generation;

    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        reconstructEngine(failing.allocator(), &session.durable),
    );
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(recovery, session.durable.record.screen_recovery);
    try std.testing.expectEqual(generation, session.durable.record.checkpoint_generation);
    try std.testing.expectEqual(
        checkpoint_bytes,
        session.durable.record.checkpoint_payload_bytes,
    );
    try std.testing.expectEqual(
        cleanup_generation,
        session.durable.record.checkpoint_cleanup_generation,
    );

    var retained = (try session.durable.load_checkpoint(alloc)).?;
    defer retained.deinit(alloc);
    try std.testing.expectEqual(generation, session.durable.record.checkpoint_generation);
}

test "journal engine feed allocation failure preserves durable recovery facts" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-replay-feed-oom");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .dimensions = .{ .rows = 2, .columns = 8 },
        },
        testPersistence("/workspace"),
        1,
    );
    defer session.deinitUnlaunched();

    session.appendOutputAt("base", 2);
    try session.checkpointLocked(
        session.durable.output_cursor(),
        10,
    );
    try session.durable.append(
        "\x1b]8;;https://example.com\x1b\\X\x1b]8;;\x1b\\",
        11,
    );
    const recovery = session.durable.record.screen_recovery;
    const generation = session.durable.record.checkpoint_generation;
    const checkpoint_bytes = session.durable.record.checkpoint_payload_bytes;
    const cleanup_generation = session.durable.record.checkpoint_cleanup_generation;

    var probe = std.testing.FailingAllocator.init(alloc, .{});
    var recovered = try reconstructEngine(probe.allocator(), &session.durable);
    recovered.deinit();
    try std.testing.expect(probe.alloc_index > 0);
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = probe.alloc_index - 1 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        reconstructEngine(failing.allocator(), &session.durable),
    );
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try std.testing.expectEqual(recovery, session.durable.record.screen_recovery);
    try std.testing.expectEqual(generation, session.durable.record.checkpoint_generation);
    try std.testing.expectEqual(
        checkpoint_bytes,
        session.durable.record.checkpoint_payload_bytes,
    );
    try std.testing.expectEqual(
        cleanup_generation,
        session.durable.record.checkpoint_cleanup_generation,
    );
}

test "malformed raw fallback durably replaces an invalid checkpoint with corrupt" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-malformed-raw-recovery");
    var session = try Session.init(
        alloc,
        .{ .context = null, .update_fn = ignoreWorkUpdate },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
            .dimensions = .{ .rows = 2, .columns = 8 },
        },
        testPersistence("/workspace"),
        1,
    );
    var session_owned = true;
    defer if (session_owned) session.deinitUnlaunched();

    const malformed = "\x1b[1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1;1H";
    try session.durable.append(malformed, 10);
    const invalid_payload = "invalid-engine-checkpoint";
    try session.durable.store_checkpoint(.{
        .engine_schema_revision = terminal_engine.checkpoint_schema_revision,
        .applied_cursor = session.durable.output_cursor(),
        .payload_len = invalid_payload.len,
        .checksum = contracts.checkpoint_checksum(invalid_payload),
    }, invalid_payload, 11);

    try std.testing.expectError(
        error.ScreenCorrupt,
        reconstructEngine(alloc, &session.durable),
    );
    try std.testing.expectEqual(
        contracts.ScreenRecovery{ .unavailable = .corrupt },
        session.durable.facts().screen_recovery,
    );
    try std.testing.expectEqual(
        @as(u64, 0),
        session.durable.record.checkpoint_generation,
    );
    try std.testing.expectEqual(
        @as(u64, 0),
        session.durable.record.checkpoint_payload_bytes,
    );
    try std.testing.expect(
        session.durable.record.checkpoint_cleanup_generation == null,
    );

    session.deinitUnlaunched();
    session_owned = false;
    const reopened = try fixture.profile.open_terminal(
        "terminal-malformed-raw-recovery",
    );
    defer fixture.profile.release_terminal(reopened);
    try std.testing.expectEqual(
        contracts.ScreenRecovery{ .unavailable = .corrupt },
        reopened.facts().screen_recovery,
    );
}

test "shutdownSessionsOnly signals live sessions and leaves them allocated" {
    try test_tier.requireSlow();
    if (!isSupported()) return test_tier.skip(.platform_unsupported, "native terminal host is unavailable");
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-shutdown-only");
    var probe: WorkProbe = .{};
    var session = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
        1,
    );
    defer session.deinitUnlaunched();

    session.markLive();
    session.lifecycle = .running;
    // A real handle, so releasing it is observable rather than vacuous.
    session.liveness_file = try std.Io.Dir.createFileAbsolute(
        io_mod.getIo(),
        "/dev/null",
        .{ .truncate = false },
    );

    var registry = SupportedRegistry{
        .alloc = alloc,
        .tracker = .{ .context = &probe, .update_fn = WorkProbe.update },
        .profile = &fixture.profile,
        .host_identity = "test-host",
        .durable_root = "/workspace",
        .transport_root = "/workspace",
    };
    registry.sessions[0] = &session;

    // A slot with no outstanding reference is exactly the slot a client may
    // recycle, so this is the case the pin has to cover.
    try std.testing.expectEqual(@as(usize, 0), registry.references[0]);

    registry.shutdownSessionsOnly();

    // Every reference taken to pin the session for shutdown is given back, so
    // the drain cannot wedge a later removeOwned that waits for the count.
    try std.testing.expectEqual(@as(usize, 0), registry.references[0]);

    // The liveness handle is released, so the session was actually shut down.
    try std.testing.expect(session.liveness_file == null);
    // And the session is still allocated: the registry slot still points at it
    // and the object is readable, which is what makes this safe to call while
    // client threads still hold session pointers.
    try std.testing.expect(registry.sessions[0] == &session);
    try std.testing.expectEqual(contracts.Lifecycle.running, session.lifecycle);
}

test "durable release and exit wait survive resident session removal" {
    try test_tier.requireSlow();
    if (!isSupported()) return test_tier.skip(.platform_unsupported, "native terminal host is unavailable");
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const persistence = testPersistence("/workspace");
    const authority = contracts.AuthorityClaim{
        .principal = persistence.grant.principal,
        .actor = persistence.grant.actor,
        .generation = persistence.grant.generation,
        .proof = persistence.proof,
    };
    var durable = try terminal_store.DurableSession.create(&fixture.profile, .{
        .session_id = "terminal-durable-fallback",
        .host_identity = "test-host",
        .shell = "/bin/zsh",
        .cwd = "/workspace",
        .command = null,
        .backend = .native,
        .dimensions = .{ .rows = 24, .columns = 80 },
        .persistence = persistence,
        .now_ms = 1,
    });
    var durable_owned = true;
    defer if (durable_owned) durable.deinit();
    try durable.persist_termination(.{ .exited = 17 }, 2);
    _ = try durable.acquire_write_lease(authority, 3);
    durable.deinit();
    durable_owned = false;

    var probe: WorkProbe = .{};
    var registry = SupportedRegistry{
        .alloc = alloc,
        .tracker = .{ .context = &probe, .update_fn = WorkProbe.update },
        .profile = &fixture.profile,
        .host_identity = "test-host",
        .durable_root = "/workspace",
        .transport_root = "/workspace",
    };
    var cancelled = std.atomic.Value(bool).init(false);
    var released = try registry.write(.{
        .session_id = "terminal-durable-fallback",
        .lease = .release,
        .authority = authority,
    }, &cancelled);
    defer released.deinit(alloc);
    switch (released.view()) {
        .success => |success| switch (success) {
            .write => |write| {
                try std.testing.expectEqual(@as(u32, 0), write.accepted_bytes);
                try std.testing.expectEqual(
                    contracts.WriteLease.none,
                    write.session.attention.write_lease,
                );
                try std.testing.expectEqual(
                    contracts.Lifecycle.exited,
                    write.session.lifecycle,
                );
            },
            else => return error.TestUnexpectedResult,
        },
        .failure => return error.TestUnexpectedResult,
    }

    var waited = try registry.wait(.{
        .session_id = "terminal-durable-fallback",
        .return_when = .exit,
        .safety_ceiling_ms = 1_000,
        .authority = authority,
    }, &cancelled);
    defer waited.deinit(alloc);
    switch (waited.view()) {
        .success => |success| switch (success) {
            .wait => |wait| try std.testing.expectEqual(
                contracts.ReturnOutcome{ .exited = 17 },
                wait.outcome,
            ),
            else => return error.TestUnexpectedResult,
        },
        .failure => return error.TestUnexpectedResult,
    }
}

test "a referenced slot is never recycled out from under its holder" {
    try test_tier.requireSlow();
    if (!isSupported()) return test_tier.skip(.platform_unsupported, "native terminal host is unavailable");
    const alloc = std.testing.allocator;
    var fixture = try TestDurableFixture.init(alloc);
    defer fixture.deinit();
    const id = try alloc.dupe(u8, "terminal-recycle-guard");
    var probe: WorkProbe = .{};
    var resident = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
        1,
    );
    defer resident.deinitUnlaunched();
    resident.lifecycle = .exited;
    try std.testing.expect(resident.isRecyclable());

    const incoming_id = try alloc.dupe(u8, "terminal-recycle-incoming");
    var incoming = try Session.init(
        alloc,
        .{ .context = &probe, .update_fn = WorkProbe.update },
        &fixture.profile,
        "test-host",
        incoming_id,
        .{
            .cwd = "/workspace",
            .shell = .{ .executable = .{ .path = "/bin/zsh" } },
        },
        testPersistence("/workspace"),
        1,
    );
    defer incoming.deinitUnlaunched();

    var registry = SupportedRegistry{
        .alloc = alloc,
        .tracker = .{ .context = &probe, .update_fn = WorkProbe.update },
        .profile = &fixture.profile,
        .host_identity = "test-host",
        .durable_root = "/workspace",
        .transport_root = "/workspace",
        .sessions = @splat(&resident),
        .references = @splat(1),
    };

    // Every slot holds a recyclable session, so only the reference keeps them.
    // This is what makes it safe to signal a session after releasing the lock.
    try std.testing.expect(registry.reserve(&incoming) == null);

    // Drop the references and the same slots become recyclable again, so the
    // check above is about the reference and not about some other refusal.
    registry.references = @splat(0);
    const reservation = registry.reserve(&incoming) orelse
        return error.TestExpectedRecycle;
    try std.testing.expectEqual(@as(?*Session, &resident), reservation.evicted);
}
