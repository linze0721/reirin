//! Private local Unix domain socket server for `reirin-computer serve-local`.
//! Binds a `0o600` socket inside a verified `0o700` user-owned directory,
//! enforces peer UID == `geteuid()`, discovers protected PIDs per session, and
//! feeds NDJSON frames with a 15-second idle watchdog into `server.serveTransport`.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const protocol = @import("computer_protocol");
const server = @import("server.zig");
const Backend = @import("backend.zig").Backend;
const protected_pids = @import("protected_pids.zig");
const paths = @import("paths.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const socket_name = "computer.sock";
const lock_name = "computer.lock";
const transport_hash_context = "reirin.computer.local.v1\x00";
pub const default_idle_timeout_ms: u32 = 120_000;
pub const default_receive_timeout_ms: i32 = 15_000;
const default_send_timeout_ms: i32 = 15_000;
const accept_poll_ms: c_int = 250;
const lock_attempts: usize = 8;

pub fn supported() bool {
    return builtin.os.tag == .linux or builtin.os.tag == .macos;
}

pub const Options = struct {
    socket_path: ?[]const u8 = null,
    journal_path: ?[]const u8 = null,
    idle_timeout_ms: u32 = default_idle_timeout_ms,
};

/// Deterministic socket path computation matching `src/core/computer/local_endpoint.zig`.
pub fn resolvePath(alloc: Allocator, target: std.Target.Os.Tag, home: []const u8, uid: u32, runtime_dir: ?[]const u8) ![]u8 {
    const limit: usize = switch (target) {
        .linux => 108,
        .macos => 104,
        else => return error.UnsupportedPlatform,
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

pub fn defaultSocketPath(alloc: Allocator, io: Io, env_map: *const std.process.Environ.Map) ![]u8 {
    if (comptime !supported()) return error.UnsupportedPlatform;
    return unix.defaultSocketPath(alloc, io, env_map);
}

pub fn serve(alloc: Allocator, io: Io, environ: std.process.Environ, env_map: *const std.process.Environ.Map, options: Options) !void {
    if (comptime !supported()) return error.UnsupportedPlatform;
    return unix.serve(alloc, io, environ, env_map, options);
}

pub const unix = if (supported()) struct {
    const sys = if (builtin.os.tag == .linux) struct {
        const linux = std.os.linux;
        pub const fd_t = i32;
        pub const uid_t = linux.uid_t;
        pub const pollfd = linux.pollfd;
        pub const POLL_IN = linux.POLL.IN;
        pub const POLL_OUT = linux.POLL.OUT;
        pub const POLL_ERR = linux.POLL.ERR;
        pub const POLL_HUP = linux.POLL.HUP;
        pub const POLL_NVAL = linux.POLL.NVAL;

        pub fn geteuid() uid_t {
            return linux.geteuid();
        }
        pub fn isDir(mode: u32) bool {
            return (mode & linux.S.IFMT) == linux.S.IFDIR;
        }
        pub fn close(fd: fd_t) void {
            _ = linux.close(fd);
        }
        pub fn shutdownRdwr(fd: fd_t) void {
            _ = linux.shutdown(fd, linux.SHUT.RDWR);
        }
        pub fn pipeCloexecNonblock() ![2]fd_t {
            var fds: [2]fd_t = undefined;
            const flags: linux.O = .{ .CLOEXEC = true, .NONBLOCK = true };
            if (linux.errno(linux.pipe2(&fds, flags)) != .SUCCESS) return error.PipeFailed;
            return fds;
        }
        pub fn configureAcceptedFd(fd: fd_t) !void {
            if (linux.errno(linux.fcntl(fd, linux.F.SETFD, linux.FD_CLOEXEC)) != .SUCCESS) return error.Unexpected;
            const nonblocking: u32 = @bitCast(linux.O{ .NONBLOCK = true });
            if (linux.errno(linux.fcntl(fd, linux.F.SETFL, nonblocking)) != .SUCCESS) return error.Unexpected;
        }
        pub fn setNonblock(fd: fd_t) void {
            const nonblocking: u32 = @bitCast(linux.O{ .NONBLOCK = true });
            _ = linux.fcntl(fd, linux.F.SETFL, nonblocking);
        }
        pub fn requirePeerUid(handle: Io.net.Socket.Handle, expected_uid: uid_t) !void {
            const Credentials = extern struct { pid: linux.pid_t, uid: linux.uid_t, gid: linux.gid_t };
            var credentials: Credentials = undefined;
            var len: linux.socklen_t = @sizeOf(Credentials);
            if (linux.errno(linux.getsockopt(handle, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&credentials), &len)) != .SUCCESS or
                len != @sizeOf(Credentials) or credentials.uid != expected_uid) return error.PermissionDenied;
        }
        pub const PollResult = union(enum) { ready: usize, intr, nomem, err };
        pub fn poll(fds: []pollfd, timeout_ms: i32) PollResult {
            const rc = linux.poll(fds.ptr, fds.len, timeout_ms);
            return switch (linux.errno(rc)) {
                .SUCCESS => .{ .ready = rc },
                .INTR => .intr,
                .NOMEM => .nomem,
                else => .err,
            };
        }
        pub const ReadResult = union(enum) { bytes: usize, intr_or_again, eof_reset, err };
        pub fn read(fd: fd_t, buf: []u8) ReadResult {
            const rc = linux.read(fd, buf.ptr, buf.len);
            return switch (linux.errno(rc)) {
                .SUCCESS => .{ .bytes = rc },
                .INTR, .AGAIN => .intr_or_again,
                .CONNRESET, .PIPE => .eof_reset,
                else => .err,
            };
        }
        pub fn writeByte(fd: fd_t, byte: u8) void {
            const b: [1]u8 = .{byte};
            _ = linux.write(fd, &b, 1);
        }
        pub const SendResult = union(enum) { bytes: usize, intr_or_again, err };
        pub fn send(fd: fd_t, bytes: []const u8) SendResult {
            const rc = linux.sendto(fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
            return switch (linux.errno(rc)) {
                .SUCCESS => .{ .bytes = rc },
                .INTR, .AGAIN => .intr_or_again,
                else => .err,
            };
        }
        pub fn socketpair() ![2]fd_t {
            var pair: [2]fd_t = undefined;
            if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &pair)) != .SUCCESS) return error.SocketPairFailed;
            return pair;
        }
    } else struct {
        pub const fd_t = std.c.fd_t;
        pub const uid_t = std.c.uid_t;
        pub const pollfd = std.posix.pollfd;
        pub const POLL_IN = std.posix.POLL.IN;
        pub const POLL_OUT = std.posix.POLL.OUT;
        pub const POLL_ERR = std.posix.POLL.ERR;
        pub const POLL_HUP = std.posix.POLL.HUP;
        pub const POLL_NVAL = std.posix.POLL.NVAL;

        pub fn geteuid() uid_t {
            return std.c.geteuid();
        }
        pub fn isDir(mode: u32) bool {
            return std.c.S.ISDIR(@intCast(mode));
        }
        pub fn close(fd: fd_t) void {
            _ = std.c.close(fd);
        }
        pub fn shutdownRdwr(fd: fd_t) void {
            _ = std.c.shutdown(fd, std.c.SHUT.RDWR);
        }
        pub fn pipeCloexecNonblock() ![2]fd_t {
            var fds: [2]fd_t = undefined;
            if (std.c.pipe(&fds) != 0) return error.PipeFailed;
            errdefer {
                _ = std.c.close(fds[0]);
                _ = std.c.close(fds[1]);
            }
            const nonblocking: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
            for (fds) |pipe_fd| {
                if (std.c.fcntl(pipe_fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) != 0) return error.Unexpected;
                if (std.c.fcntl(pipe_fd, std.c.F.SETFL, nonblocking) != 0) return error.Unexpected;
            }
            return fds;
        }
        pub fn configureAcceptedFd(fd: fd_t) !void {
            if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) != 0) return error.Unexpected;
            const nonblocking: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
            if (std.c.fcntl(fd, std.c.F.SETFL, nonblocking) != 0) return error.Unexpected;
            if (comptime @hasDecl(std.c.SO, "NOSIGPIPE")) {
                var one: c_int = 1;
                _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
            }
        }
        pub fn setNonblock(fd: fd_t) void {
            const nonblocking: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
            _ = std.c.fcntl(fd, std.c.F.SETFL, nonblocking);
        }
        pub fn requirePeerUid(handle: Io.net.Socket.Handle, expected_uid: uid_t) !void {
            const Peer = struct {
                extern "c" fn getpeereid(std.c.fd_t, *std.c.uid_t, *std.c.gid_t) c_int;
            };
            var peer_uid: std.c.uid_t = undefined;
            var peer_gid: std.c.gid_t = undefined;
            if (Peer.getpeereid(handle, &peer_uid, &peer_gid) != 0 or peer_uid != expected_uid) return error.PermissionDenied;
        }
        pub const PollResult = union(enum) { ready: usize, intr, nomem, err };
        pub fn poll(fds: []pollfd, timeout_ms: i32) PollResult {
            const rc = std.c.poll(fds.ptr, @intCast(fds.len), timeout_ms);
            if (rc >= 0) return .{ .ready = @intCast(rc) };
            return switch (std.c.errno(rc)) {
                .INTR => .intr,
                .NOMEM => .nomem,
                else => .err,
            };
        }
        pub const ReadResult = union(enum) { bytes: usize, intr_or_again, eof_reset, err };
        pub fn read(fd: fd_t, buf: []u8) ReadResult {
            const rc = std.c.read(fd, buf.ptr, buf.len);
            if (rc >= 0) return .{ .bytes = @intCast(rc) };
            return switch (std.c.errno(rc)) {
                .INTR, .AGAIN => .intr_or_again,
                .CONNRESET, .PIPE => .eof_reset,
                else => .err,
            };
        }
        pub fn writeByte(fd: fd_t, byte: u8) void {
            const b: [1]u8 = .{byte};
            _ = std.c.write(fd, &b, 1);
        }
        pub const SendResult = union(enum) { bytes: usize, intr_or_again, err };
        pub fn send(fd: fd_t, bytes: []const u8) SendResult {
            const flags = if (comptime @hasDecl(std.c.MSG, "NOSIGNAL")) std.c.MSG.NOSIGNAL else 0;
            const rc = std.c.send(fd, bytes.ptr, bytes.len, flags);
            if (rc >= 0) return .{ .bytes = @intCast(rc) };
            return switch (std.c.errno(rc)) {
                .INTR, .AGAIN => .intr_or_again,
                else => .err,
            };
        }
        pub fn socketpair() ![2]fd_t {
            var pair: [2]fd_t = undefined;
            if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair) != 0) return error.SocketPairFailed;
            return pair;
        }
    };

    fn monotonicMs(io: Io) i64 {
        return Io.Timestamp.now(io, .awake).toMilliseconds();
    }

    fn defaultSocketPath(alloc: Allocator, io: Io, env_map: *const std.process.Environ.Map) ![]u8 {
        const candidate = env_map.get("XDG_RUNTIME_DIR");
        const runtime_dir = if (candidate) |value| if (validRuntimeDir(io, value)) value else null else null;
        const home = env_map.get("HOME") orelse return error.HomeNotSet;
        if (home.len == 0 or !std.fs.path.isAbsolute(home)) return error.InvalidHome;
        return resolvePath(alloc, builtin.os.tag, home, @intCast(sys.geteuid()), runtime_dir);
    }

    fn validRuntimeDir(io: Io, path_value: []const u8) bool {
        if (!std.fs.path.isAbsolute(path_value)) return false;
        const dir = openDirAbsoluteNoFollow(io, std.mem.trimEnd(u8, path_value, "/"), .{ .iterate = true }) catch return false;
        defer dir.close(io);
        const stat = statDirectory(dir) catch return false;
        return sys.isDir(stat.mode) and (stat.mode & 0o777) == 0o700 and stat.uid == sys.geteuid();
    }

    fn openDirAbsoluteNoFollow(io: Io, path: []const u8, options: Io.Dir.OpenOptions) !Io.Dir {
        if (!std.fs.path.isAbsolute(path)) return error.InvalidPath;
        var components = std.fs.path.componentIterator(path);
        const root = components.root() orelse return error.InvalidPath;
        var component = components.next() orelse {
            var root_options = options;
            root_options.follow_symlinks = false;
            return Io.Dir.openDirAbsolute(io, root, root_options);
        };
        var dir = try Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
        errdefer dir.close(io);
        while (components.next()) |next_component| {
            if (std.mem.eql(u8, component.name, ".") or std.mem.eql(u8, component.name, "..")) return error.InvalidPath;
            const next_dir = try dir.openDir(io, component.name, .{ .follow_symlinks = false });
            dir.close(io);
            dir = next_dir;
            component = next_component;
        }
        if (std.mem.eql(u8, component.name, ".") or std.mem.eql(u8, component.name, "..")) return error.InvalidPath;
        var final_options = options;
        final_options.follow_symlinks = false;
        const result = try dir.openDir(io, component.name, final_options);
        dir.close(io);
        return result;
    }

    const DirectoryStat = struct { mode: u32, uid: sys.uid_t };

    fn statDirectory(dir: Io.Dir) !DirectoryStat {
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
            else => return error.UnsupportedPlatform,
        }
    }

    fn openPrivateDir(io: Io, endpoint_path: []const u8) !Io.Dir {
        if (!std.fs.path.isAbsolute(endpoint_path)) return error.LocalEndpointUnsafe;
        const root = std.fs.path.dirname(endpoint_path) orelse return error.LocalEndpointUnsafe;
        const parent_path = std.fs.path.dirname(root) orelse return error.LocalEndpointUnsafe;
        const name = std.fs.path.basename(root);
        if (name.len == 0) return error.LocalEndpointUnsafe;
        const parent = openDirAbsoluteNoFollow(io, parent_path, .{ .iterate = true }) catch |err| switch (err) {
            error.SymLinkLoop, error.NotDir, error.AccessDenied, error.PermissionDenied, error.InvalidPath => return error.LocalEndpointUnsafe,
            else => return err,
        };
        defer parent.close(io);
        const dir = parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                parent.createDir(io, name, .fromMode(0o700)) catch |create_err| switch (create_err) {
                    error.PathAlreadyExists => {},
                    else => return create_err,
                };
                break :blk try parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
            },
            error.SymLinkLoop, error.NotDir, error.AccessDenied, error.PermissionDenied => return error.LocalEndpointUnsafe,
            else => return err,
        };
        errdefer dir.close(io);
        const stat = try statDirectory(dir);
        if (!sys.isDir(stat.mode) or stat.uid != sys.geteuid()) return error.LocalEndpointUnsafe;
        if ((stat.mode & 0o777) != 0o700) {
            dir.setPermissions(io, .fromMode(0o700)) catch return error.LocalEndpointUnsafe;
            if (((try statDirectory(dir)).mode & 0o777) != 0o700) return error.LocalEndpointUnsafe;
        }
        return dir;
    }

    pub const RuntimeLock = struct {
        dir: Io.Dir,
        lock: Io.File,
        endpoint_path: []const u8,

        pub fn acquire(io: Io, endpoint_path: []const u8) !RuntimeLock {
            if (!std.fs.path.isAbsolute(endpoint_path)) return error.LocalEndpointUnsafe;
            if (endpoint_path.len >= Io.net.UnixAddress.max_len) return error.NameTooLong;
            if (std.fs.path.basename(endpoint_path).len == 0) return error.LocalEndpointUnsafe;
            for (0..lock_attempts) |_| {
                const dir = openPrivateDir(io, endpoint_path) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                const lock = dir.createFile(io, lock_name, .{
                    .read = true,
                    .truncate = false,
                    .permissions = .fromMode(0o600),
                    .lock = .exclusive,
                    .lock_nonblocking = true,
                    .resolve_beneath = true,
                }) catch |err| switch (err) {
                    error.WouldBlock => {
                        dir.close(io);
                        return error.LockBusy;
                    },
                    error.FileNotFound, error.BadPathName => {
                        dir.close(io);
                        continue;
                    },
                    else => {
                        dir.close(io);
                        return err;
                    },
                };
                const held = lock.stat(io) catch {
                    lock.close(io);
                    dir.close(io);
                    continue;
                };
                if (held.kind != .file or held.nlink != 1) {
                    lock.close(io);
                    dir.close(io);
                    continue;
                }
                if ((held.permissions.toMode() & 0o777) != 0o600) {
                    lock.setPermissions(io, .fromMode(0o600)) catch {
                        lock.close(io);
                        dir.close(io);
                        return error.LocalEndpointUnsafe;
                    };
                }
                const current = dir.statFile(io, lock_name, .{ .follow_symlinks = false }) catch {
                    lock.close(io);
                    dir.close(io);
                    continue;
                };
                if (held.inode == current.inode) {
                    return .{ .dir = dir, .lock = lock, .endpoint_path = endpoint_path };
                }
                lock.close(io);
                dir.close(io);
            }
            return error.LockBusy;
        }

        pub fn release(self: *RuntimeLock, io: Io) void {
            const identity = self.dir.stat(io) catch null;
            self.dir.deleteFile(io, lock_name) catch {};
            self.lock.close(io);
            self.dir.close(io);
            const verified = identity orelse {
                self.* = undefined;
                return;
            };
            const root = std.fs.path.dirname(self.endpoint_path) orelse {
                self.* = undefined;
                return;
            };
            const parent_path = std.fs.path.dirname(root) orelse {
                self.* = undefined;
                return;
            };
            const parent = openDirAbsoluteNoFollow(io, parent_path, .{}) catch {
                self.* = undefined;
                return;
            };
            defer parent.close(io);
            const name = std.fs.path.basename(root);
            const current = parent.statFile(io, name, .{ .follow_symlinks = false }) catch {
                self.* = undefined;
                return;
            };
            if (current.kind == .directory and current.inode == verified.inode) {
                parent.deleteDir(io, name) catch {};
            }
            self.* = undefined;
        }
    };

    fn removeSocket(io: Io, dir: Io.Dir, name: []const u8) !void {
        const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        if (stat.kind != .unix_domain_socket) return error.LocalEndpointUnsafe;
        try dir.deleteFile(io, name);
    }

    fn verifySocket(io: Io, dir: Io.Dir, name: []const u8) !void {
        const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
        if (stat.kind != .unix_domain_socket or (stat.permissions.toMode() & 0o777) != 0o600) {
            return error.LocalEndpointUnsafe;
        }
    }

    pub fn requirePeerUid(handle: Io.net.Socket.Handle, expected_uid: sys.uid_t) !void {
        return sys.requirePeerUid(handle, expected_uid);
    }

    fn configureAcceptedFd(fd: sys.fd_t) !void {
        return sys.configureAcceptedFd(fd);
    }

    pub const Listener = struct {
        io: Io,
        runtime_lock: RuntimeLock,
        native: Io.net.Server,
        socket_base: []const u8,

        /// Takes ownership of `runtime_lock` on success. On error, caller still owns it.
        pub fn bind(io: Io, runtime_lock: RuntimeLock) !Listener {
            const endpoint_path = runtime_lock.endpoint_path;
            const root = std.fs.path.dirname(endpoint_path) orelse return error.LocalEndpointUnsafe;
            const socket_base = std.fs.path.basename(endpoint_path);
            const staging_name = if (root.len + 1 + ".c.new".len < Io.net.UnixAddress.max_len) ".c.new" else ".n";
            if (root.len + 1 + staging_name.len >= Io.net.UnixAddress.max_len) return error.NameTooLong;

            try removeSocket(io, runtime_lock.dir, socket_base);
            try removeSocket(io, runtime_lock.dir, staging_name);

            var staging_buf: [Io.net.UnixAddress.max_len]u8 = undefined;
            const staging_path = try std.fmt.bufPrint(&staging_buf, "{s}/{s}", .{ root, staging_name });
            const address = try Io.net.UnixAddress.init(staging_path);
            var native = try address.listen(io, .{});
            errdefer native.deinit(io);
            errdefer removeSocket(io, runtime_lock.dir, staging_name) catch {};
            try runtime_lock.dir.setFilePermissions(io, staging_name, .fromMode(0o600), .{ .follow_symlinks = false });
            try verifySocket(io, runtime_lock.dir, staging_name);
            try runtime_lock.dir.rename(staging_name, runtime_lock.dir, socket_base, io);
            return .{
                .io = io,
                .runtime_lock = runtime_lock,
                .native = native,
                .socket_base = socket_base,
            };
        }

        pub fn accept(self: *Listener, poll_ms: i32) !Io.net.Stream {
            var fds = [_]sys.pollfd{.{
                .fd = self.native.socket.handle,
                .events = sys.POLL_IN,
                .revents = 0,
            }};
            switch (sys.poll(&fds, poll_ms)) {
                .ready => |ready| if (ready == 0) return error.WouldBlock,
                .intr => return error.WouldBlock,
                .nomem => return error.SystemResources,
                .err => return error.Unexpected,
            }
            if (fds[0].revents & sys.POLL_IN == 0) return error.SocketNotListening;
            const stream = try self.native.accept(self.io);
            errdefer stream.close(self.io);
            try requirePeerUid(stream.socket.handle, sys.geteuid());
            try configureAcceptedFd(stream.socket.handle);
            return stream;
        }

        pub fn close(self: *Listener) void {
            self.native.deinit(self.io);
            removeSocket(self.io, self.runtime_lock.dir, self.socket_base) catch {};
            self.runtime_lock.release(self.io);
            self.* = undefined;
        }
    };

    /// NDJSON frame transport over a connected local Unix socket with a bounded
    /// idle receive timeout and self-pipe cancellation wakeup.
    pub const NdjsonTransport = struct {
        io: Io,
        fd: sys.fd_t,
        wake_pipe: [2]sys.fd_t,
        idle_timeout_ms: i32,
        send_timeout_ms: i32 = default_send_timeout_ms,
        canceled: std.atomic.Value(bool) = .init(false),
        read_buf: [8192]u8 = undefined,
        read_pos: usize = 0,
        read_len: usize = 0,

        pub fn init(io: Io, fd: sys.fd_t, idle_timeout_ms: i32) !NdjsonTransport {
            const fds = try sys.pipeCloexecNonblock();
            return .{
                .io = io,
                .fd = fd,
                .wake_pipe = fds,
                .idle_timeout_ms = idle_timeout_ms,
            };
        }

        pub fn deinit(self: *NdjsonTransport) void {
            sys.close(self.wake_pipe[0]);
            sys.close(self.wake_pipe[1]);
            self.* = undefined;
        }

        pub fn transport(self: *NdjsonTransport) server.Transport {
            return .{
                .ctx = self,
                .receive = receive,
                .send = send,
                .cancel_receive = cancelReceive,
            };
        }

        fn receive(ctx: *anyopaque, alloc: Allocator) anyerror!?[]u8 {
            const self: *NdjsonTransport = @ptrCast(@alignCast(ctx));
            var line: std.ArrayList(u8) = .empty;
            defer line.deinit(alloc);
            const deadline_ms = monotonicMs(self.io) +| self.idle_timeout_ms;
            while (true) {
                if (self.canceled.load(.acquire)) return null;
                if (self.read_pos < self.read_len) {
                    const chunk = self.read_buf[self.read_pos..self.read_len];
                    if (std.mem.findScalar(u8, chunk, '\n')) |nl| {
                        if (line.items.len + nl > protocol.max_frame_bytes) return error.FrameTooLarge;
                        try line.appendSlice(alloc, chunk[0..nl]);
                        self.read_pos += nl + 1;
                        return try line.toOwnedSlice(alloc);
                    }
                    if (line.items.len + chunk.len > protocol.max_frame_bytes) return error.FrameTooLarge;
                    try line.appendSlice(alloc, chunk);
                    self.read_pos = self.read_len;
                }
                const remaining = deadline_ms - monotonicMs(self.io);
                if (remaining <= 0) return error.Timeout;
                var fds = [_]sys.pollfd{
                    .{ .fd = self.fd, .events = sys.POLL_IN, .revents = 0 },
                    .{ .fd = self.wake_pipe[0], .events = sys.POLL_IN, .revents = 0 },
                };
                switch (sys.poll(&fds, @intCast(@min(remaining, std.math.maxInt(i32))))) {
                    .ready => |ready| if (ready == 0) return error.Timeout,
                    .intr => continue,
                    .nomem, .err => return error.ReadFailed,
                }
                if (fds[1].revents != 0 or self.canceled.load(.acquire)) return null;
                if (fds[0].revents & (sys.POLL_ERR | sys.POLL_NVAL) != 0) return error.ReadFailed;
                switch (sys.read(self.fd, &self.read_buf)) {
                    .bytes => |n| {
                        if (n == 0) {
                            if (line.items.len != 0) return error.IncompleteFrame;
                            return null;
                        }
                        self.read_pos = 0;
                        self.read_len = n;
                    },
                    .intr_or_again => continue,
                    .eof_reset => return if (line.items.len != 0) error.IncompleteFrame else null,
                    .err => return error.ReadFailed,
                }
            }
        }

        fn send(ctx: *anyopaque, frame: []const u8) anyerror!void {
            const self: *NdjsonTransport = @ptrCast(@alignCast(ctx));
            const deadline_ms = monotonicMs(self.io) +| self.send_timeout_ms;
            try self.writeAllBounded(frame, deadline_ms);
            try self.writeAllBounded("\n", deadline_ms);
        }

        fn writeAllBounded(self: *NdjsonTransport, bytes: []const u8, deadline_ms: i64) !void {
            var sent: usize = 0;
            while (sent < bytes.len) {
                if (self.canceled.load(.acquire)) return error.Cancelled;
                const remaining = deadline_ms - monotonicMs(self.io);
                if (remaining <= 0) return error.Timeout;
                var fds = [_]sys.pollfd{
                    .{ .fd = self.fd, .events = sys.POLL_OUT, .revents = 0 },
                    .{ .fd = self.wake_pipe[0], .events = sys.POLL_IN, .revents = 0 },
                };
                switch (sys.poll(&fds, @intCast(@min(remaining, std.math.maxInt(i32))))) {
                    .ready => |ready| if (ready == 0) return error.Timeout,
                    .intr => continue,
                    .nomem, .err => return error.WriteFailed,
                }
                if (fds[1].revents != 0 or self.canceled.load(.acquire)) return error.Cancelled;
                if (fds[0].revents & (sys.POLL_ERR | sys.POLL_HUP | sys.POLL_NVAL) != 0) return error.WriteFailed;
                switch (sys.send(self.fd, bytes[sent..])) {
                    .bytes => |written| {
                        if (written == 0) return error.WriteFailed;
                        sent += written;
                    },
                    .intr_or_again => continue,
                    .err => return error.WriteFailed,
                }
            }
        }

        fn cancelReceive(ctx: *anyopaque) void {
            const self: *NdjsonTransport = @ptrCast(@alignCast(ctx));
            self.canceled.store(true, .release);
            sys.writeByte(self.wake_pipe[1], 1);
            sys.shutdownRdwr(self.fd);
        }
    };

    fn ensurePrivateStateDir(io: Io, state_dir: []const u8) !void {
        const dir = Io.Dir.cwd().openDir(io, state_dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                _ = try Io.Dir.cwd().createDirPathStatus(io, state_dir, .fromMode(0o700));
                const created = try Io.Dir.cwd().openDir(io, state_dir, .{ .follow_symlinks = false });
                errdefer created.close(io);
                try created.setPermissions(io, .fromMode(0o700));
                break :blk created;
            },
            else => return err,
        };
        dir.close(io);
    }

    fn serve(alloc: Allocator, io: Io, environ: std.process.Environ, env_map: *const std.process.Environ.Map, options: Options) !void {
        const owned_socket: ?[]u8 = if (options.socket_path == null) try @This().defaultSocketPath(alloc, io, env_map) else null;
        defer if (owned_socket) |value| alloc.free(value);
        const socket_path = options.socket_path orelse owned_socket.?;

        var runtime_lock = RuntimeLock.acquire(io, socket_path) catch |err| switch (err) {
            error.LockBusy => return,
            else => return err,
        };
        var lock_owned = true;
        errdefer if (lock_owned) runtime_lock.release(io);

        const owned_journal: ?[]const u8 = if (options.journal_path == null) blk: {
            const state_dir = try paths.defaultDir(alloc, env_map);
            defer alloc.free(state_dir);
            try ensurePrivateStateDir(io, state_dir);
            break :blk try paths.journalPath(alloc, state_dir);
        } else null;
        defer if (owned_journal) |value| alloc.free(value);
        const journal_path = options.journal_path orelse owned_journal.?;

        var backend = try Backend.init(alloc, io, environ, journal_path);
        defer backend.deinit();

        var listener = try Listener.bind(io, runtime_lock);
        lock_owned = false;
        defer listener.close();

        var last_activity_ms = monotonicMs(io);
        while (true) {
            const now_ms = monotonicMs(io);
            if (now_ms -| last_activity_ms >= options.idle_timeout_ms) break;
            const remaining_ms = options.idle_timeout_ms - @as(u32, @intCast(now_ms -| last_activity_ms));
            const poll_slice: c_int = @intCast(@min(@as(u32, @intCast(accept_poll_ms)), remaining_ms));
            const stream = listener.accept(poll_slice) catch continue;
            defer stream.close(io);
            const pids = protected_pids.discover(alloc, io) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer alloc.free(pids);
            var transport = NdjsonTransport.init(io, stream.socket.handle, default_receive_timeout_ms) catch continue;
            defer transport.deinit();
            server.serveTransport(alloc, io, &backend, transport.transport(), pids, null) catch |err| {
                backend.releaseAll() catch {};
                if (err == error.OutOfMemory) return err;
            };
            last_activity_ms = monotonicMs(io);
        }
    }
} else struct {};

test "local server path calculation matches local endpoint convention" {
    const alloc = std.testing.allocator;
    const linux_tmp = try resolvePath(alloc, .linux, "/home/alice", 1000, null);
    defer alloc.free(linux_tmp);
    try std.testing.expect(std.mem.startsWith(u8, linux_tmp, "/tmp/reirin-computer-1000-"));
    try std.testing.expect(std.mem.endsWith(u8, linux_tmp, "/computer.sock"));

    const linux_xdg = try resolvePath(alloc, .linux, "/home/alice", 1000, "/run/user/1000");
    defer alloc.free(linux_xdg);
    try std.testing.expect(std.mem.startsWith(u8, linux_xdg, "/run/user/1000/reirin-computer-"));
    try std.testing.expect(std.mem.endsWith(u8, linux_xdg, "/computer.sock"));

    try std.testing.expectError(error.UnsupportedPlatform, resolvePath(alloc, .windows, "C:\\Users\\alice", 0, null));
}

test "local server listener binds 0600 socket in 0700 dir and enforces exclusive lock and peer UID" {
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "local Unix server requires Linux or macOS");
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const socket_path = try std.fs.path.join(alloc, &.{ root, "p", "c.sock" });
    defer alloc.free(socket_path);
    if (socket_path.len >= Io.net.UnixAddress.max_len) return;

    const lock = try unix.RuntimeLock.acquire(io, socket_path);
    var listener = try unix.Listener.bind(io, lock);
    defer listener.close();

    // Directory is 0700 and socket is 0600.
    const dir_stat = try listener.runtime_lock.dir.stat(io);
    try std.testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast(dir_stat.permissions.toMode() & 0o777)));
    const sock_stat = try listener.runtime_lock.dir.statFile(io, "c.sock", .{ .follow_symlinks = false });
    try std.testing.expect(sock_stat.kind == .unix_domain_socket);
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(sock_stat.permissions.toMode() & 0o777)));

    // Second server contending for the same socket must get LockBusy.
    try std.testing.expectError(error.LockBusy, unix.RuntimeLock.acquire(io, socket_path));

    // Peer UID verification accepts own UID and rejects foreign UID.
    const pair = try unix.sys.socketpair();
    defer unix.sys.close(pair[0]);
    defer unix.sys.close(pair[1]);
    const uid = unix.sys.geteuid();
    try unix.requirePeerUid(pair[0], uid);
    try std.testing.expectError(error.PermissionDenied, unix.requirePeerUid(pair[0], uid ^ 1));
    try std.testing.expectError(error.PermissionDenied, unix.requirePeerUid(-1, uid));
}

test "local server NDJSON transport frames messages, enforces idle timeout, and wakes on cancel" {
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "local Unix NDJSON transport requires Linux or macOS");
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // 1. Multi-frame framing + send/receive round trip over socketpair.
    {
        const pair = try unix.sys.socketpair();
        defer unix.sys.close(pair[0]);
        defer unix.sys.close(pair[1]);
        unix.sys.setNonblock(pair[0]);
        unix.sys.setNonblock(pair[1]);
        var server_tx = try unix.NdjsonTransport.init(io, pair[0], 1_000);
        defer server_tx.deinit();
        var client_tx = try unix.NdjsonTransport.init(io, pair[1], 1_000);
        defer client_tx.deinit();

        const st = server_tx.transport();
        const ct = client_tx.transport();
        try ct.send(ct.ctx, "{\"id\":1}");
        try ct.send(ct.ctx, "{\"id\":2}");

        const f1 = (try st.receive(st.ctx, alloc)).?;
        defer alloc.free(f1);
        const f2 = (try st.receive(st.ctx, alloc)).?;
        defer alloc.free(f2);
        try std.testing.expectEqualStrings("{\"id\":1}", f1);
        try std.testing.expectEqualStrings("{\"id\":2}", f2);

        try st.send(st.ctx, "{\"id\":1,\"result\":{\"done\":{}}}");
        const reply = (try ct.receive(ct.ctx, alloc)).?;
        defer alloc.free(reply);
        try std.testing.expectEqualStrings("{\"id\":1,\"result\":{\"done\":{}}}", reply);
    }

    // 2. Idle timeout fires error.Timeout promptly when peer is silent.
    {
        const pair = try unix.sys.socketpair();
        defer unix.sys.close(pair[0]);
        defer unix.sys.close(pair[1]);
        unix.sys.setNonblock(pair[0]);
        var server_tx = try unix.NdjsonTransport.init(io, pair[0], 50);
        defer server_tx.deinit();
        const st = server_tx.transport();
        try std.testing.expectError(error.Timeout, st.receive(st.ctx, alloc));
    }

    // 3. cancel_receive immediately wakes a blocked receive thread.
    {
        const pair = try unix.sys.socketpair();
        defer unix.sys.close(pair[0]);
        defer unix.sys.close(pair[1]);
        unix.sys.setNonblock(pair[0]);
        var server_tx = try unix.NdjsonTransport.init(io, pair[0], 15_000);
        defer server_tx.deinit();
        const st = server_tx.transport();

        const Ctx = struct {
            transport: server.Transport,
            result: anyerror!?[]u8 = null,
            fn run(self: *@This()) void {
                self.result = self.transport.receive(self.transport.ctx, std.testing.allocator);
            }
        };
        var ctx = Ctx{ .transport = st };
        const thread = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});
        try Io.sleep(io, .fromMilliseconds(20), .awake);
        st.cancel_receive.?(st.ctx);
        thread.join();
        const received = try ctx.result;
        try std.testing.expect(received == null);
    }
}
