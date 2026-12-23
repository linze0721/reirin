//! Private local Unix domain socket endpoint and on-demand launcher for
//! `reirin-computer serve-local`. Only Linux and macOS support local Unix
//! socket transport; non-POSIX targets compile cleanly and report unsupported.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const io_mod = @import("../shared/io.zig");
const self_exe = @import("../shared/self_exe.zig");
const Allocator = std.mem.Allocator;

pub const socket_name = "computer.sock";
const transport_hash_context = "reirin.computer.local.v1\x00";
const helper_exe_name = "reirin-computer";
pub const default_launch_timeout_ms: u32 = 5_000;
const connect_interval_ms: u64 = 20;

pub fn supported() bool {
    return builtin.os.tag == .linux or builtin.os.tag == .macos;
}

pub const Stream = struct {
    native: std.Io.net.Stream,

    pub fn read(self: *Stream, buffer: []u8) !usize {
        if (buffer.len == 0) return 0;
        var reader = self.native.reader(io_mod.getIo(), &.{});
        var buffers = [_][]u8{buffer};
        return reader.interface.readVec(&buffers) catch |err| switch (err) {
            error.EndOfStream => 0,
            error.ReadFailed => return reader.err orelse error.ReadFailed,
        };
    }

    pub fn writeAll(self: *Stream, bytes: []const u8) !void {
        var writer = self.native.writer(io_mod.getIo(), &.{});
        writer.interface.writeAll(bytes) catch return writer.err orelse error.WriteFailed;
    }

    /// Unblocks concurrent reads/writes without releasing the owned descriptor.
    /// Join those users before close().
    pub fn interrupt(self: *Stream) void {
        self.native.shutdown(io_mod.getIo(), .both) catch {};
    }

    pub fn close(self: *Stream) void {
        self.native.close(io_mod.getIo());
        self.* = undefined;
    }
};

pub const ConnectOptions = struct {
    socket_path: ?[]const u8 = null,
    helper_exe: ?[]const u8 = null,
    auto_launch: bool = true,
    timeout_ms: u32 = default_launch_timeout_ms,
    cancel: ?*const std.atomic.Value(bool) = null,
    external_cancel: ?*const std.atomic.Value(bool) = null,
};

/// Caller owns the returned UTF-8 socket path. Does not create directories.
pub fn defaultSocketPath(alloc: Allocator) ![]u8 {
    if (comptime !supported()) return error.LocalComputerUnsupported;
    return unix.defaultSocketPath(alloc);
}

/// Deterministic socket path computation shared with `reirin-computer serve-local`.
pub fn resolvePath(alloc: Allocator, target: std.Target.Os.Tag, home: []const u8, uid: u32, runtime_dir: ?[]const u8) ![]u8 {
    const limit: usize = switch (target) {
        .linux => 108,
        .macos => 104,
        else => return error.LocalComputerUnsupported,
    };
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(transport_hash_context);
    hasher.update(home);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest[0..16].*, .lower);
    if (runtime_dir) |value| {
        const root = std.mem.trimEnd(u8, value, "/");
        if (root.len + "/reirin-computer-".len + hex.len + "/".len + socket_name.len < limit) {
            return std.fmt.allocPrint(alloc, "{s}/reirin-computer-{s}/{s}", .{ root, hex, socket_name });
        }
    }
    return std.fmt.allocPrint(alloc, "{s}/reirin-computer-{d}-{s}/{s}", .{
        if (target == .macos) "/private/tmp" else "/tmp", uid, hex, socket_name,
    });
}

/// Resolves `reirin-computer` beside the current executable. Caller owns result.
pub fn resolveSiblingExecutable(alloc: Allocator) ![]u8 {
    if (comptime !supported()) return error.LocalComputerUnsupported;
    const exe_path = try self_exe.pathForPeerReexec(alloc);
    defer alloc.free(exe_path);
    const dir = std.fs.path.dirname(exe_path) orelse return error.HelperExecutableNotFound;
    const sibling = try std.fs.path.join(alloc, &.{ dir, helper_exe_name });
    errdefer alloc.free(sibling);
    if (!std.fs.path.isAbsolute(sibling)) return error.HelperExecutableNotFound;
    return sibling;
}

/// Connects to an already-running local helper socket after verifying `0o700`
/// parent directory permissions, `0o600` socket permissions, and peer UID.
pub fn connect(socket_path: []const u8) !Stream {
    if (comptime !supported()) return error.LocalComputerUnsupported;
    return unix.connectPath(socket_path);
}

/// Connects to the local helper, spawning `reirin-computer serve-local` on demand
/// if the socket is absent or refuses connection, waiting up to `timeout_ms`.
pub fn connectOrLaunch(alloc: Allocator, options: ConnectOptions) !Stream {
    if (comptime !supported()) return error.LocalComputerUnsupported;
    return unix.connectOrLaunch(alloc, options);
}

pub fn requirePeerUid(handle: std.Io.net.Socket.Handle, expected_uid: u32) !void {
    if (comptime !supported()) return error.LocalComputerUnsupported;
    return unix.requirePeerUid(handle, @intCast(expected_uid));
}

const unix = if (supported()) struct {
    // glibc added SETSID in 2.26, but closing the whole inherited descriptor
    // range atomically in the spawn needs addclosefrom_np (2.34).
    const has_unix_spawn = builtin.os.tag == .macos or
        (builtin.os.tag == .linux and builtin.target.isGnuLibC() and
            builtin.target.os.version_range.linux.glibc.order(.{ .major = 2, .minor = 34, .patch = 0 }) != .lt);
    const glibc = if (builtin.os.tag == .linux and has_unix_spawn) @cImport({
        @cDefine("_GNU_SOURCE", "1");
        @cInclude("spawn.h");
    }) else void;

    fn defaultSocketPath(alloc: Allocator) ![]u8 {
        const candidate = io_mod.getenv("XDG_RUNTIME_DIR");
        const runtime_dir = if (candidate) |value| if (validRuntimeDir(value)) value else null else null;
        return resolvePath(alloc, builtin.os.tag, try homePath(), @intCast(std.c.geteuid()), runtime_dir);
    }

    fn homePath() ![]const u8 {
        const value = io_mod.getenv("HOME") orelse return error.HomeNotSet;
        if (value.len == 0) return error.HomeNotSet;
        if (!std.fs.path.isAbsolute(value)) return error.InvalidHome;
        return value;
    }

    fn validRuntimeDir(path_value: []const u8) bool {
        if (!std.fs.path.isAbsolute(path_value)) return false;
        const dir = io_mod.openDirAbsoluteNoFollow(std.mem.trimEnd(u8, path_value, "/"), .{ .iterate = true }) catch return false;
        defer dir.close(io_mod.getIo());
        const stat = statDirectory(dir) catch return false;
        return std.c.S.ISDIR(stat.mode) and stat.mode & 0o777 == 0o700 and stat.uid == std.c.geteuid();
    }

    const DirectoryStat = struct { mode: u32, uid: std.c.uid_t };

    fn statDirectory(dir: std.Io.Dir) !DirectoryStat {
        switch (builtin.os.tag) {
            .linux => {
                const linux = std.os.linux;
                while (true) {
                    var stat = std.mem.zeroes(linux.Statx);
                    switch (linux.errno(linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .UID = true }, &stat))) {
                        .SUCCESS => {
                            if (!stat.mask.TYPE or !stat.mask.MODE or !stat.mask.UID) return error.DirectoryOwnershipUnavailable;
                            return .{ .mode = stat.mode, .uid = stat.uid };
                        },
                        .INTR => continue,
                        .NOENT => return error.FileNotFound,
                        else => return error.DirectoryOwnershipUnavailable,
                    }
                }
            },
            .macos => {
                while (true) {
                    var stat: std.c.Stat = undefined;
                    switch (std.c.errno(std.c.fstat(dir.handle, &stat))) {
                        .SUCCESS => return .{ .mode = stat.mode, .uid = stat.uid },
                        .INTR => continue,
                        .NOENT => return error.FileNotFound,
                        else => return error.DirectoryOwnershipUnavailable,
                    }
                }
            },
            else => return error.LocalComputerUnsupported,
        }
    }

    fn connectPath(endpoint_path: []const u8) !Stream {
        if (!std.fs.path.isAbsolute(endpoint_path)) return error.LocalEndpointUnsafe;
        const root = std.fs.path.dirname(endpoint_path) orelse return error.LocalEndpointUnsafe;
        const base = std.fs.path.basename(endpoint_path);
        if (base.len == 0) return error.LocalEndpointUnsafe;
        const io = io_mod.getIo();
        const dir = io_mod.openDirAbsoluteNoFollow(root, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return error.FileNotFound,
            error.SymLinkLoop, error.NotDir, error.AccessDenied, error.PermissionDenied, error.InvalidPath => return error.LocalEndpointUnsafe,
            else => return err,
        };
        defer dir.close(io);
        const dir_stat = try statDirectory(dir);
        if (!std.c.S.ISDIR(dir_stat.mode) or dir_stat.uid != std.c.geteuid() or (dir_stat.mode & 0o777) != 0o700) {
            return error.LocalEndpointUnsafe;
        }
        const sock_stat = dir.statFile(io, base, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.FileNotFound,
            error.SymLinkLoop, error.NotDir, error.AccessDenied => return error.LocalEndpointUnsafe,
            else => return err,
        };
        if (sock_stat.kind != .unix_domain_socket or (sock_stat.permissions.toMode() & 0o777) != 0o600) {
            return error.LocalEndpointUnsafe;
        }
        const stream = try connectSocket(endpoint_path);
        errdefer stream.close(io);
        try @This().requirePeerUid(stream.socket.handle, std.c.geteuid());
        return .{ .native = stream };
    }

    fn connectSocket(endpoint_path: []const u8) !std.Io.net.Stream {
        if (endpoint_path.len >= @sizeOf(@FieldType(std.c.sockaddr.un, "path"))) return error.NameTooLong;
        const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
        if (fd < 0) return error.SystemResources;
        errdefer _ = std.c.close(fd);
        if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) != 0) return error.Unexpected;
        if (comptime builtin.os.tag == .macos and @hasDecl(std.c.SO, "NOSIGPIPE")) {
            var one: c_int = 1;
            _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
        }
        const nonblocking: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
        if (std.c.fcntl(fd, std.c.F.SETFL, nonblocking) != 0) return error.Unexpected;
        var address = std.c.sockaddr.un{ .family = std.c.AF.UNIX, .path = @splat(0) };
        @memcpy(address.path[0..endpoint_path.len], endpoint_path);
        const len: std.c.socklen_t = @intCast(@offsetOf(std.c.sockaddr.un, "path") + endpoint_path.len + 1);
        if (@hasField(std.c.sockaddr.un, "len")) address.len = @intCast(len);
        const result = std.c.connect(fd, @ptrCast(&address), len);
        switch (std.c.errno(result)) {
            .SUCCESS => {},
            .INPROGRESS => {
                var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                if (try std.posix.poll(&fds, 0) == 0) return error.WouldBlock;
                var socket_error: c_int = 0;
                var option_len: std.c.socklen_t = @sizeOf(c_int);
                if (std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.ERROR, &socket_error, &option_len) != 0 or
                    option_len != @sizeOf(c_int)) return error.Unexpected;
                if (socket_error != 0) return connectError(@enumFromInt(@as(u16, @intCast(socket_error))));
            },
            else => |err| return connectError(err),
        }
        if (std.c.fcntl(fd, std.c.F.SETFL, @as(c_int, 0)) != 0) return error.Unexpected;
        return .{ .socket = .{ .handle = fd, .address = .{ .ip4 = .loopback(0) } } };
    }

    fn connectError(err: std.c.E) error{ FileNotFound, ConnectionRefused, WouldBlock, PermissionDenied, SystemResources, Unexpected } {
        return switch (err) {
            .NOENT => error.FileNotFound,
            .CONNREFUSED => error.ConnectionRefused,
            .AGAIN, .INPROGRESS, .ALREADY, .INTR => error.WouldBlock,
            .ACCES, .PERM => error.PermissionDenied,
            .NOBUFS, .NOMEM => error.SystemResources,
            else => error.Unexpected,
        };
    }

    fn requirePeerUid(handle: std.Io.net.Socket.Handle, uid: std.c.uid_t) !void {
        if (comptime builtin.os.tag == .macos) {
            const Peer = struct {
                extern "c" fn getpeereid(std.c.fd_t, *std.c.uid_t, *std.c.gid_t) c_int;
            };
            var peer_uid: std.c.uid_t = undefined;
            var peer_gid: std.c.gid_t = undefined;
            if (Peer.getpeereid(handle, &peer_uid, &peer_gid) != 0 or peer_uid != uid) return error.PermissionDenied;
            return;
        }
        if (comptime builtin.os.tag == .linux) {
            const Credentials = extern struct { pid: std.c.pid_t, uid: std.c.uid_t, gid: std.c.gid_t };
            var credentials: Credentials = undefined;
            var len: std.c.socklen_t = @sizeOf(Credentials);
            if (std.c.getsockopt(handle, std.c.SOL.SOCKET, std.c.SO.PEERCRED, &credentials, &len) != 0 or
                len != @sizeOf(Credentials) or credentials.uid != uid) return error.PermissionDenied;
            return;
        }
        return error.LocalComputerUnsupported;
    }

    fn isCancelled(options: ConnectOptions) bool {
        if (options.cancel) |flag| if (flag.load(.acquire)) return true;
        if (options.external_cancel) |flag| if (flag.load(.acquire)) return true;
        return false;
    }

    fn isUnavailable(err: anyerror) bool {
        return switch (err) {
            error.FileNotFound,
            error.ConnectionRefused,
            error.WouldBlock,
            error.ConnectionResetByPeer,
            error.ConnectionAborted,
            => true,
            else => false,
        };
    }

    fn monotonicMs() i64 {
        return std.Io.Timestamp.now(io_mod.getIo(), .awake).toMilliseconds();
    }

    fn connectOrLaunch(alloc: Allocator, options: ConnectOptions) !Stream {
        const owned_path: ?[]u8 = if (options.socket_path == null) try @This().defaultSocketPath(alloc) else null;
        defer if (owned_path) |value| alloc.free(value);
        const target_path = options.socket_path orelse owned_path.?;

        const started_ms = monotonicMs();
        var launched = false;
        while (true) {
            if (isCancelled(options)) return error.Cancelled;
            if (connectPath(target_path)) |stream| {
                return stream;
            } else |err| {
                if (!isUnavailable(err)) return err;
                if (!options.auto_launch) return err;
            }
            const elapsed = monotonicMs() -| started_ms;
            if (elapsed >= options.timeout_ms) return error.LocalComputerConnectTimeout;
            if (!launched) {
                launched = true;
                const owned_exe: ?[]u8 = if (options.helper_exe == null) try resolveSiblingExecutable(alloc) else null;
                defer if (owned_exe) |value| alloc.free(value);
                const exe = options.helper_exe orelse owned_exe.?;
                try launchDetached(alloc, exe, target_path);
            }
            const remaining: u64 = @intCast(@max(@as(i64, 1), @as(i64, options.timeout_ms) - elapsed));
            const wait_ms: u64 = @min(@as(u64, connect_interval_ms), remaining);
            io_mod.sleep(wait_ms * std.time.ns_per_ms) catch return error.Cancelled;
        }
    }

    fn launchDetached(alloc: Allocator, executable: []const u8, socket_path: []const u8) !void {
        if (!std.fs.path.isAbsolute(executable)) return error.HelperExecutableNotFound;
        var probe = std.Io.Dir.cwd().openFile(io_mod.getIo(), executable, .{}) catch |err| switch (err) {
            error.FileNotFound => return error.HelperExecutableNotFound,
            else => return err,
        };
        probe.close(io_mod.getIo());

        const args = [_][]const u8{ executable, "serve-local", "--socket", socket_path };
        var argv: [args.len + 1:null]?[*:0]const u8 = undefined;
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
            _ = try SpawnReaper.launch(argv[0..owned :null].ptr, envp.slice.ptr);
        } else {
            try launchLegacyLinux(argv[0..owned :null].ptr, envp.slice.ptr);
        }
    }

    const SpawnReaper = struct {
        argv: [*:null]const ?[*:0]const u8,
        envp: [*:null]const ?[*:0]const u8,
        result: ?(error{HelperLaunchFailed}!std.c.pid_t) = null,
        mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER,
        ready: std.c.pthread_cond_t = std.c.PTHREAD_COND_INITIALIZER,

        fn launch(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) !std.c.pid_t {
            var handoff: SpawnReaper = .{ .argv = argv, .envp = envp };
            defer _ = std.c.pthread_mutex_destroy(&handoff.mutex);
            defer _ = std.c.pthread_cond_destroy(&handoff.ready);
            _ = std.c.pthread_mutex_lock(&handoff.mutex);
            defer _ = std.c.pthread_mutex_unlock(&handoff.mutex);

            const thread = std.Thread.spawn(.{}, run, .{&handoff}) catch return error.HelperLaunchFailed;
            thread.detach();
            while (handoff.result == null) _ = std.c.pthread_cond_wait(&handoff.ready, &handoff.mutex);
            return handoff.result.?;
        }

        fn run(handoff: *SpawnReaper) void {
            const result = spawnUnix(handoff.argv, handoff.envp);
            _ = std.c.pthread_mutex_lock(&handoff.mutex);
            handoff.result = result;
            _ = std.c.pthread_cond_signal(&handoff.ready);
            _ = std.c.pthread_mutex_unlock(&handoff.mutex);

            const pid = result catch return;
            while (std.c.waitpid(pid, null, 0) < 0 and std.c.errno(-1) == .INTR) {}
        }
    };

    fn spawnUnix(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) error{HelperLaunchFailed}!std.c.pid_t {
        const rdwr: c_int = @bitCast(std.c.O{ .ACCMODE = .RDWR });
        const api = if (builtin.os.tag == .macos) std.c else glibc;
        var attr: api.posix_spawnattr_t = undefined;
        if (api.posix_spawnattr_init(&attr) != 0) return error.HelperLaunchFailed;
        defer _ = api.posix_spawnattr_destroy(&attr);
        const flags = if (builtin.os.tag == .macos)
            std.c.POSIX_SPAWN{ .SETSID = true, .CLOEXEC_DEFAULT = true }
        else
            glibc.POSIX_SPAWN_SETSID;
        if (api.posix_spawnattr_setflags(&attr, flags) != 0) return error.HelperLaunchFailed;

        var actions: api.posix_spawn_file_actions_t = undefined;
        if (api.posix_spawn_file_actions_init(&actions) != 0) return error.HelperLaunchFailed;
        defer _ = api.posix_spawn_file_actions_destroy(&actions);
        if (api.posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", rdwr, 0) != 0 or
            api.posix_spawn_file_actions_adddup2(&actions, 0, 1) != 0 or
            api.posix_spawn_file_actions_adddup2(&actions, 0, 2) != 0)
            return error.HelperLaunchFailed;
        if (builtin.os.tag == .linux and glibc.posix_spawn_file_actions_addclosefrom_np(&actions, 3) != 0)
            return error.HelperLaunchFailed;

        var pid: std.c.pid_t = undefined;
        const rc = if (builtin.os.tag == .macos)
            std.c.posix_spawn(&pid, argv[0].?, &actions, &attr, argv, envp)
        else
            glibc.posix_spawn(&pid, argv[0].?, &actions, &attr, @ptrCast(@constCast(argv)), @ptrCast(@constCast(envp)));
        if (rc != 0) return error.HelperLaunchFailed;
        return pid;
    }

    fn launchLegacyLinux(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) !void {
        const null_fd = std.c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
        if (null_fd < 0) return error.HelperLaunchFailed;
        defer _ = std.c.close(null_fd);
        var descriptor_limit: std.c.rlimit = undefined;
        if (std.c.getrlimit(.NOFILE, &descriptor_limit) != 0) return error.HelperLaunchFailed;
        const close_limit: std.c.fd_t = @intCast(@min(descriptor_limit.cur, std.math.maxInt(std.c.fd_t)));

        const child = std.c.fork();
        if (child < 0) return error.HelperLaunchFailed;
        if (child == 0) {
            if (std.c.setsid() < 0) std.c._exit(127);
            const helper = std.c.fork();
            if (helper < 0) std.c._exit(127);
            if (helper > 0) std.c._exit(0);
            if (std.c.dup2(null_fd, 0) < 0 or std.c.dup2(null_fd, 1) < 0 or std.c.dup2(null_fd, 2) < 0) std.c._exit(127);
            if (null_fd <= 2 and std.c.fcntl(null_fd, std.c.F.SETFD, @as(c_int, 0)) < 0) std.c._exit(127);
            if (std.os.linux.errno(std.os.linux.close_range(3, std.math.maxInt(std.c.fd_t), .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) {
                var fd: std.c.fd_t = 3;
                while (fd < close_limit) : (fd += 1) _ = std.c.close(fd);
            }
            _ = std.c.execve(argv[0].?, argv, envp);
            std.c._exit(127);
        }
        var status: c_int = 0;
        while (std.c.waitpid(child, &status, 0) < 0) {
            if (std.c.errno(-1) != .INTR) return error.HelperLaunchFailed;
        }
        if (status != 0) return error.HelperLaunchFailed;
    }
} else struct {};

test "local computer endpoint resolves deterministic XDG and tmp paths" {
    const alloc = std.testing.allocator;
    const linux_tmp = try resolvePath(alloc, .linux, "/home/alice", 1000, null);
    defer alloc.free(linux_tmp);
    try std.testing.expect(std.mem.startsWith(u8, linux_tmp, "/tmp/reirin-computer-1000-"));
    try std.testing.expect(std.mem.endsWith(u8, linux_tmp, "/computer.sock"));

    const mac_tmp = try resolvePath(alloc, .macos, "/Users/alice", 501, null);
    defer alloc.free(mac_tmp);
    try std.testing.expect(std.mem.startsWith(u8, mac_tmp, "/private/tmp/reirin-computer-501-"));
    try std.testing.expect(std.mem.endsWith(u8, mac_tmp, "/computer.sock"));

    const linux_xdg = try resolvePath(alloc, .linux, "/home/alice", 1000, "/run/user/1000");
    defer alloc.free(linux_xdg);
    try std.testing.expect(std.mem.startsWith(u8, linux_xdg, "/run/user/1000/reirin-computer-"));
    try std.testing.expect(std.mem.endsWith(u8, linux_xdg, "/computer.sock"));

    const long_xdg = try resolvePath(alloc, .linux, "/home/alice", 1000, "/" ++ "r" ** 120);
    defer alloc.free(long_xdg);
    try std.testing.expectEqualStrings(linux_tmp, long_xdg);

    try std.testing.expectError(error.LocalComputerUnsupported, resolvePath(alloc, .windows, "C:\\Users\\alice", 0, null));
}

test "local computer endpoint validates peer UID and rejects insecure permissions" {
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "local computer endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    var handles: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &handles) != 0) return error.SocketPairFailed;
    defer _ = std.c.close(handles[0]);
    defer _ = std.c.close(handles[1]);
    const uid: u32 = @intCast(std.c.geteuid());
    try requirePeerUid(handles[0], uid);
    try std.testing.expectError(error.PermissionDenied, requirePeerUid(handles[0], uid ^ 1));
    try std.testing.expectError(error.PermissionDenied, requirePeerUid(-1, uid));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "priv", .fromMode(0o700));
    var priv_dir = try tmp.dir.openDir(io_mod.getIo(), "priv", .{ .iterate = true });
    defer priv_dir.close(io_mod.getIo());
    try priv_dir.setPermissions(io_mod.getIo(), .fromMode(0o700));
    const priv_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "priv");
    defer alloc.free(priv_path);
    const sock_path = try std.fs.path.join(alloc, &.{ priv_path, "c.sock" });
    defer alloc.free(sock_path);
    if (sock_path.len >= std.Io.net.UnixAddress.max_len) return;

    const address = try std.Io.net.UnixAddress.init(sock_path);
    var listener = try address.listen(io_mod.getIo(), .{});
    defer listener.deinit(io_mod.getIo());

    // World/group accessible socket must be refused.
    try priv_dir.setFilePermissions(io_mod.getIo(), "c.sock", .fromMode(0o644), .{ .follow_symlinks = false });
    try std.testing.expectError(error.LocalEndpointUnsafe, connect(sock_path));

    // Tighten socket to 0600, loosen directory to 0755 -> must be refused.
    try priv_dir.setFilePermissions(io_mod.getIo(), "c.sock", .fromMode(0o600), .{ .follow_symlinks = false });
    try priv_dir.setPermissions(io_mod.getIo(), .fromMode(0o755));
    try std.testing.expectError(error.LocalEndpointUnsafe, connect(sock_path));

    // Restore 0700 dir + 0600 socket -> connection succeeds with peer UID check.
    try priv_dir.setPermissions(io_mod.getIo(), .fromMode(0o700));
    var client_stream = try connect(sock_path);
    defer client_stream.close();
    const server_stream = try listener.accept(io_mod.getIo());
    defer server_stream.close(io_mod.getIo());
    try requirePeerUid(server_stream.socket.handle, uid);
}

test "local computer endpoint resolves sibling reirin-computer executable" {
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "local computer endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    const sibling = try resolveSiblingExecutable(alloc);
    defer alloc.free(sibling);
    try std.testing.expect(std.fs.path.isAbsolute(sibling));
    try std.testing.expectEqualStrings(helper_exe_name, std.fs.path.basename(sibling));
}
