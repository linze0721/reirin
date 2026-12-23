//! Unix daemon runtime state is per user and HOME, outside durable profiles.
//! The temporary-root directory is the profile anchor that every daemon claims,
//! so one daemon serves a HOME with or without XDG_RUNTIME_DIR. A private XDG
//! runtime directory adds a second, preferred socket.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const io_mod = @import("../shared/io.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const Allocator = std.mem.Allocator;
const socket_name = "daemon.sock";
const staging_socket_name = "daemon.new";
const lock_name = "daemon.lock";
const transport_hash_context = "reirin.terminal.transport.v3\x00";
const accept_poll_ms = 50;
const lock_attempts = 8;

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

pub const Listener = struct {
    alloc: Allocator,
    /// The primary endpoint, equal to path(); daemon.json lives beside it.
    endpoint_path: []const u8,
    /// The anchor could not be claimed because its directory is unsafe or
    /// foreign-owned, so clients without XDG_RUNTIME_DIR cannot reach us.
    shared_endpoint_unavailable: bool = false,
    anchor_path: []const u8,
    primary: Bound,
    /// Null when the primary endpoint is the anchor or the anchor is unavailable.
    anchor: ?Bound,
    accept_turn: usize = 0,

    pub fn init(alloc: Allocator) !Listener {
        if (comptime !supported()) return error.DaemonEndpointUnsupported;
        const endpoint_path = try path(alloc);
        errdefer alloc.free(endpoint_path);
        const anchor_path = try anchorPath(alloc);
        errdefer alloc.free(anchor_path);
        var shared_endpoint_unavailable = false;
        // Every daemon claims the anchor first, so daemons started with and
        // without XDG_RUNTIME_DIR contend for the same lock.
        const io = io_mod.getIo();
        var anchor: ?Bound = if (std.mem.eql(u8, endpoint_path, anchor_path)) null else Bound.init(anchor_path, io) catch |err| switch (err) {
            error.DaemonDirectoryUnsafe => blk: {
                telemetry.event(.warn, "daemon", "shared_endpoint_unavailable", .{}, "err={s}", .{@errorName(err)});
                shared_endpoint_unavailable = true;
                break :blk null;
            },
            else => return err,
        };
        errdefer if (anchor) |*bound| bound.close(anchor_path);
        const primary = try Bound.init(endpoint_path, io);
        return .{
            .alloc = alloc,
            .endpoint_path = endpoint_path,
            .shared_endpoint_unavailable = shared_endpoint_unavailable,
            .anchor_path = anchor_path,
            .primary = primary,
            .anchor = anchor,
        };
    }

    /// Returns WouldBlock after a short idle wait so the server can retire.
    /// There must be only one accept loop, joined before close().
    pub fn accept(self: *Listener) !Stream {
        var servers: [2]*std.Io.net.Server = undefined;
        var fds: [2]std.posix.pollfd = undefined;
        var count: usize = 0;
        for ([_]?*Bound{ &self.primary, if (self.anchor) |*bound| bound else null }) |candidate| {
            const bound = candidate orelse continue;
            servers[count] = &bound.native;
            fds[count] = .{ .fd = bound.native.socket.handle, .events = std.posix.POLL.IN, .revents = 0 };
            count += 1;
        }
        const ready = std.c.poll(&fds, @intCast(count), accept_poll_ms);
        if (ready == 0) return error.WouldBlock;
        if (ready < 0) return switch (std.c.errno(ready)) {
            .INTR => error.WouldBlock,
            .NOMEM => error.SystemResources,
            else => error.Unexpected,
        };
        // Rotate the first candidate so a busy socket cannot starve the other.
        for (0..count) |offset| {
            const index = (self.accept_turn + offset) % count;
            if (fds[index].revents & std.posix.POLL.IN == 0) continue;
            self.accept_turn = index + 1;
            const stream = try servers[index].accept(io_mod.getIo());
            errdefer stream.close(io_mod.getIo());
            try requirePeerUid(stream.socket.handle, std.c.geteuid());
            return .{ .native = stream };
        }
        return error.SocketNotListening;
    }

    pub fn close(self: *Listener) void {
        // Stop both sockets before any lock release, so a client never reaches
        // a retiring daemon through one socket after the other is gone.
        self.primary.stopListening();
        if (self.anchor) |*bound| bound.stopListening();
        // Release in reverse claim order: a replacement holding the anchor
        // finds the XDG lock free.
        self.primary.retire(self.endpoint_path);
        if (self.anchor) |*bound| bound.retire(self.anchor_path);
        self.alloc.free(self.endpoint_path);
        self.alloc.free(self.anchor_path);
        self.* = undefined;
    }
};

/// One locked runtime directory and its listening socket.
const Bound = struct {
    dir: io_mod.VerifiedDir,
    lock: io_mod.TimedAdvisoryLock,
    native: std.Io.net.Server,

    fn init(endpoint_path: []const u8, io: std.Io) !Bound {
        var dir, var lock = try lockRuntime(endpoint_path);
        errdefer retireLocked(&dir, &lock, endpoint_path);
        try removeSocket(&dir, socket_name);
        try removeSocket(&dir, staging_socket_name);
        // bind() applies the process umask. Stage under a different name in
        // the verified private directory until the socket has mode 0600.
        comptime std.debug.assert(staging_socket_name.len <= socket_name.len);
        const prefix = endpoint_path[0 .. endpoint_path.len - socket_name.len];
        var staging_path: [std.Io.net.UnixAddress.max_len]u8 = undefined;
        @memcpy(staging_path[0..prefix.len], prefix);
        @memcpy(staging_path[prefix.len..][0..staging_socket_name.len], staging_socket_name);
        const address = try std.Io.net.UnixAddress.init(staging_path[0 .. prefix.len + staging_socket_name.len]);
        var native = try address.listen(io, .{});
        errdefer native.deinit(io);
        errdefer removeSocket(&dir, staging_socket_name) catch {};
        try dir.dir.setFilePermissions(io, staging_socket_name, .fromMode(0o600), .{
            .follow_symlinks = false,
        });
        try verifySocket(&dir, staging_socket_name);
        try dir.dir.rename(staging_socket_name, dir.dir, socket_name, io);
        return .{ .dir = dir, .lock = lock, .native = native };
    }

    fn stopListening(self: *Bound) void {
        self.native.deinit(io_mod.getIo());
        // Remove the socket while locked, so a replacement listener can never
        // have its endpoint unlinked by this instance's cleanup.
        removeSocket(&self.dir, socket_name) catch {};
    }

    fn retire(self: *Bound, endpoint_path: []const u8) void {
        retireLocked(&self.dir, &self.lock, endpoint_path);
        self.* = undefined;
    }

    fn close(self: *Bound, endpoint_path: []const u8) void {
        self.stopListening();
        self.retire(endpoint_path);
    }
};

/// Runtime directory invariant: only the holder of daemon.lock unlinks it, and
/// does so before releasing it; a directory is removed only when empty. A lock
/// taken on an unlinked file, or a create inside a just-removed directory, is
/// therefore stale, and the claim restarts from opening the directory.
fn lockRuntime(endpoint_path: []const u8) !struct { io_mod.VerifiedDir, io_mod.TimedAdvisoryLock } {
    var exhausted: error{ LockBusy, DurablePathUnsafe } = error.LockBusy;
    for (0..lock_attempts) |_| {
        var dir = openRuntime(endpoint_path, true) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        var lock = io_mod.acquireTimedAdvisoryLock(&dir, lock_name, 0) catch |err| switch (err) {
            // Darwin's beneath-only open of a lock a retiring holder just
            // unlinked can fail EINVAL instead of ENOENT; both mean retry.
            error.FileNotFound, error.BadPathName => {
                dir.close();
                continue;
            },
            // A lock file unlinked between open and verification has no links.
            error.DurablePathUnsafe => {
                dir.close();
                exhausted = error.DurablePathUnsafe;
                continue;
            },
            else => {
                dir.close();
                return err;
            },
        };
        if (lockIsCurrent(&dir, &lock) catch false) return .{ dir, lock };
        lock.release();
        dir.close();
    }
    return exhausted;
}

fn lockIsCurrent(dir: *io_mod.VerifiedDir, lock: *io_mod.TimedAdvisoryLock) !bool {
    const held = try lock.file.stat(io_mod.getIo());
    const current = dir.dir.statFile(io_mod.getIo(), lock_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return held.inode == current.inode;
}

/// Unlinks daemon.lock while still holding it, then removes the directory
/// only if it is still the one we verified and is empty.
fn retireLocked(dir: *io_mod.VerifiedDir, lock: *io_mod.TimedAdvisoryLock, endpoint_path: []const u8) void {
    const identity = dir.dir.stat(io_mod.getIo()) catch null;
    dir.dir.deleteFile(io_mod.getIo(), lock_name) catch {};
    lock.release();
    dir.close();
    const verified = identity orelse return;
    const root = std.fs.path.dirname(endpoint_path) orelse return;
    const parent = io_mod.openDirAbsoluteNoFollow(std.fs.path.dirname(root) orelse return, .{}) catch return;
    defer parent.close(io_mod.getIo());
    const name = std.fs.path.basename(root);
    const current = parent.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false }) catch return;
    if (current.kind != .directory or current.inode != verified.inode) return;
    parent.deleteDir(io_mod.getIo(), name) catch {};
}

/// Tries the primary endpoint, then the profile anchor when the primary is
/// unavailable. A failed fallback reports the primary error, so a client with
/// XDG_RUNTIME_DIR still launches its own daemon.
pub fn connect(alloc: Allocator) !Stream {
    if (comptime !supported()) return error.DaemonEndpointUnsupported;
    const endpoint_path = try path(alloc);
    defer alloc.free(endpoint_path);
    const anchor_path = try anchorPath(alloc);
    defer alloc.free(anchor_path);
    return connectPath(endpoint_path) catch |err| {
        if (std.mem.eql(u8, endpoint_path, anchor_path)) return err;
        switch (err) {
            error.FileNotFound, error.ConnectionRefused, error.WouldBlock => {},
            else => return err,
        }
        return connectPath(anchor_path) catch err;
    };
}

fn connectPath(endpoint_path: []const u8) !Stream {
    var dir = try openRuntime(endpoint_path, false);
    defer dir.close();
    try verifySocket(&dir, socket_name);
    const stream = try connectSocket(endpoint_path);
    errdefer stream.close(io_mod.getIo());
    try requirePeerUid(stream.socket.handle, std.c.geteuid());
    return .{ .native = stream };
}

fn connectSocket(endpoint_path: []const u8) !std.Io.net.Stream {
    if (endpoint_path.len >= @sizeOf(@FieldType(std.c.sockaddr.un, "path"))) return error.NameTooLong;
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (fd < 0) return error.SystemResources;
    errdefer _ = std.c.close(fd);
    if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) != 0) return error.Unexpected;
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
            // Local Unix connects normally complete immediately. On systems
            // reporting an in-progress connection, never wait for a backlog.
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
    // std.Io's stream backend owns blocking reads/writes and cancellation.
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

/// Caller owns the returned UTF-8 path. This does not create directories.
pub fn path(alloc: Allocator) ![]u8 {
    if (comptime !supported()) return error.DaemonEndpointUnsupported;
    const candidate = io_mod.getenv("XDG_RUNTIME_DIR");
    const runtime_dir = if (candidate) |value| if (validRuntimeDir(value)) value else null else null;
    return resolvePath(alloc, builtin.os.tag, try homePath(), std.c.geteuid(), runtime_dir);
}

/// The temporary-root endpoint every daemon for this HOME claims.
fn anchorPath(alloc: Allocator) ![]u8 {
    return resolvePath(alloc, builtin.os.tag, try homePath(), std.c.geteuid(), null);
}

/// Caller owns the returned anchor runtime directory path.
pub fn anchorDir(alloc: Allocator) ![]u8 {
    if (comptime !supported()) return error.DaemonEndpointUnsupported;
    const anchor = try anchorPath(alloc);
    defer alloc.free(anchor);
    return alloc.dupe(u8, std.fs.path.dirname(anchor).?);
}

fn homePath() ![]const u8 {
    const value = io_mod.getenv("HOME") orelse return error.HomeNotSet;
    if (value.len == 0) return error.HomeNotSet;
    if (!std.fs.path.isAbsolute(value)) return error.InvalidHome;
    return value;
}

fn supported() bool {
    return builtin.os.tag == .linux or builtin.os.tag == .macos;
}

fn resolvePath(alloc: Allocator, target: std.Target.Os.Tag, home: []const u8, uid: std.c.uid_t, runtime_dir: ?[]const u8) ![]u8 {
    const limit: usize = switch (target) {
        .linux => 108,
        .macos => 104,
        else => return error.DaemonEndpointUnsupported,
    };
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(transport_hash_context);
    hasher.update(home);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest[0..16].*, .lower);
    if (runtime_dir) |value| {
        const root = std.mem.trimEnd(u8, value, "/");
        if (root.len + "/reirin-daemon-".len + hex.len + "/".len + socket_name.len < limit) {
            return std.fmt.allocPrint(alloc, "{s}/reirin-daemon-{s}/{s}", .{ root, hex, socket_name });
        }
    }
    return std.fmt.allocPrint(alloc, "{s}/reirin-daemon-{d}-{s}/{s}", .{
        if (target == .macos) "/private/tmp" else "/tmp", uid, hex, socket_name,
    });
}

fn validRuntimeDir(path_value: []const u8) bool {
    if (!std.fs.path.isAbsolute(path_value)) return false;
    const dir = io_mod.openDirAbsoluteNoFollow(std.mem.trimEnd(u8, path_value, "/"), .{ .iterate = true }) catch return false;
    defer dir.close(io_mod.getIo());
    const stat = statDirectory(dir) catch return false;
    return std.c.S.ISDIR(stat.mode) and stat.mode & 0o777 == 0o700 and stat.uid == std.c.geteuid();
}

fn openRuntime(endpoint_path: []const u8, create: bool) !io_mod.VerifiedDir {
    const root = std.fs.path.dirname(endpoint_path) orelse return error.DaemonDirectoryUnsafe;
    const parent_path = std.fs.path.dirname(root) orelse return error.DaemonDirectoryUnsafe;
    const temporary_base = if (builtin.os.tag == .macos) "/private/tmp" else "/tmp";
    if (!std.mem.eql(u8, parent_path, temporary_base) and !validRuntimeDir(parent_path)) return error.DaemonDirectoryUnsafe;
    const parent = try io_mod.openDirAbsoluteNoFollow(parent_path, .{ .iterate = true });
    defer parent.close(io_mod.getIo());
    return openPrivate(parent, std.fs.path.basename(root), create);
}

fn openPrivate(parent: std.Io.Dir, name: []const u8, create: bool) !io_mod.VerifiedDir {
    const io = io_mod.getIo();
    const dir = parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            if (!create) return err;
            parent.createDir(io, name, .fromMode(0o700)) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => {},
                else => return create_err,
            };
            break :blk try parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
        },
        // A foreign directory we cannot even open is equally not ours.
        error.SymLinkLoop, error.NotDir, error.AccessDenied, error.PermissionDenied => return error.DaemonDirectoryUnsafe,
        else => return err,
    };
    errdefer dir.close(io);
    const stat = try statDirectory(dir);
    if (!std.c.S.ISDIR(stat.mode)) return error.DaemonDirectoryUnsafe;
    if (stat.uid != std.c.geteuid()) return error.DaemonDirectoryUnsafe;
    // Runtime state is disposable, but only its owner may tighten permissions.
    // Reads never repair an unsafe directory, and symlinks are never followed.
    if (stat.mode & 0o777 != 0o700) {
        if (!create) return error.DaemonDirectoryUnsafe;
        dir.setPermissions(io, io_mod.private_dir_permissions) catch return error.DaemonDirectoryUnsafe;
        if ((try statDirectory(dir)).mode & 0o777 != 0o700) return error.DaemonDirectoryUnsafe;
    }
    return .{ .dir = dir };
}

const DirectoryStat = struct { mode: u32, uid: std.c.uid_t };

/// Stats an open directory. Darwin's fstat fails ENOENT once a racing claimant
/// has removed the directory; that is the stale directory lockRuntime retries.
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
        else => return error.DaemonEndpointUnsupported,
    }
}

fn verifySocket(dir: *io_mod.VerifiedDir, name: []const u8) !void {
    const stat = try dir.dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false });
    if (stat.kind != .unix_domain_socket or stat.permissions.toMode() & 0o777 != 0o600) return error.DaemonEndpointUnsafe;
}

fn removeSocket(dir: *io_mod.VerifiedDir, name: []const u8) !void {
    const stat = dir.dir.statFile(io_mod.getIo(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind != .unix_domain_socket) return error.DaemonEndpointUnsafe;
    try dir.dir.deleteFile(io_mod.getIo(), name);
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
    return error.DaemonEndpointUnsupported;
}

test "Unix daemon endpoint rejects foreign UID and missing peer credentials" {
    try test_tier.requireSlow();
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "Unix peer credentials require Linux or macOS");
    var handles: [2]std.c.fd_t = undefined;
    if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &handles) != 0) return error.SocketPairFailed;
    defer _ = std.c.close(handles[0]);
    defer _ = std.c.close(handles[1]);
    const uid = std.c.geteuid();
    try requirePeerUid(handles[0], uid);
    try std.testing.expectError(error.PermissionDenied, requirePeerUid(handles[0], uid ^ 1));
    try std.testing.expectError(error.PermissionDenied, requirePeerUid(-1, uid));
}

test "Unix daemon runtime paths share fixed HOME uid and XDG fixtures with desktop" {
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    const cases = [_]struct { target: std.Target.Os.Tag, home: []const u8 = "/home/alice", uid: std.c.uid_t = 1000, runtime: ?[]const u8 = null, expected: []const u8 }{
        .{ .target = .linux, .expected = "/tmp/reirin-daemon-1000-02fbce8797cb14656cf1d37194704ff5/daemon.sock" },
        .{ .target = .macos, .expected = "/private/tmp/reirin-daemon-1000-02fbce8797cb14656cf1d37194704ff5/daemon.sock" },
        .{ .target = .linux, .runtime = "/run/user/1000", .expected = "/run/user/1000/reirin-daemon-02fbce8797cb14656cf1d37194704ff5/daemon.sock" },
        .{ .target = .linux, .runtime = "/" ++ "r" ** 120, .expected = "/tmp/reirin-daemon-1000-02fbce8797cb14656cf1d37194704ff5/daemon.sock" },
    };
    for (cases) |case| {
        const actual = try resolvePath(alloc, case.target, case.home, case.uid, case.runtime);
        defer alloc.free(actual);
        try std.testing.expectEqualStrings(case.expected, actual);
    }
}

test "Unix daemon XDG selection rejects nonprivate and symlinked runtime roots without changing them" {
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "runtime", .fromMode(0o700));
    const runtime = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "runtime");
    defer alloc.free(runtime);
    try std.testing.expect(validRuntimeDir(runtime));
    var dir = try tmp.dir.openDir(std.testing.io, "runtime", .{ .iterate = true });
    defer dir.close(std.testing.io);
    try dir.setPermissions(std.testing.io, .fromMode(0o755));
    try std.testing.expect(!validRuntimeDir(runtime));
    try std.testing.expectEqual(@as(u32, 0o755), @as(u32, @intCast((try dir.stat(std.testing.io)).permissions.toMode() & 0o777)));
    try dir.setPermissions(std.testing.io, .fromMode(0o700));
    try tmp.dir.symLink(std.testing.io, "runtime", "link", .{ .is_directory = true });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const link = try std.fs.path.join(alloc, &.{ root, "link" });
    defer alloc.free(link);
    try std.testing.expect(!validRuntimeDir(link));
    try std.testing.expect(!validRuntimeDir("relative"));
}

test "Unix daemon socket is not published before its permissions are private" {
    try test_tier.requireSlow();
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const Check = struct {
        fn beforeChmod(userdata: ?*anyopaque, dir: std.Io.Dir, name: []const u8, perms: std.Io.File.Permissions, opts: std.Io.Dir.SetFilePermissionsOptions) std.Io.Dir.SetFilePermissionsError!void {
            // Pause real initialization at chmod. A racing client must get
            // FileNotFound, not observe a socket with its initial bind mode.
            const io = std.testing.io;
            std.testing.expectError(error.FileNotFound, dir.statFile(io, socket_name, .{ .follow_symlinks = false })) catch return error.Unexpected;
            return io.vtable.dirSetFilePermissions(userdata, dir, name, perms, opts);
        }
    };
    var profile: TestProfile = undefined;
    const alloc = std.testing.allocator;
    try profile.init(alloc);
    defer profile.deinit();
    var scope = io_mod.bindEnvironment(&profile.plain);
    defer scope.deinit();
    const endpoint_path = try path(alloc);
    defer alloc.free(endpoint_path);

    const io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.dirSetFilePermissions = Check.beforeChmod;
    var bound = try Bound.init(endpoint_path, .{ .userdata = io.userdata, .vtable = &vtable });
    defer bound.close(endpoint_path);
    var client = try connect(alloc);
    defer client.close();
    var stream = try bound.native.accept(io);
    defer stream.close(io);
}

test "Unix daemon listener owns its lock socket and duplex streams" {
    try test_tier.requireSlow();
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    const endpoint_path = try path(alloc);
    defer alloc.free(endpoint_path);
    defer std.Io.Dir.cwd().deleteTree(io, std.fs.path.dirname(endpoint_path).?) catch {};
    var listener = try Listener.init(alloc);
    var listener_open = true;
    defer if (listener_open) listener.close();
    try std.testing.expectEqualStrings(endpoint_path, listener.endpoint_path);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".reirin", .{}));
    try std.testing.expectError(error.LockBusy, Listener.init(alloc));
    try std.testing.expectError(error.WouldBlock, listener.accept());
    var client = try connect(alloc);
    defer client.close();
    var server = try listener.accept();
    defer server.close();
    try client.writeAll("abc");
    var received: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try server.read(received[0..1]));
    var count: usize = 1;
    while (count < received.len) {
        const n = try server.read(received[count..]);
        try std.testing.expect(n != 0);
        count += n;
    }
    try std.testing.expectEqualStrings("abc", &received);
    try server.writeAll("z");
    try std.testing.expectEqual(@as(usize, 1), try client.read(received[0..1]));
    try std.testing.expectEqual(@as(u8, 'z'), received[0]);
    client.interrupt();
    try std.testing.expectEqual(@as(usize, 0), try server.read(&received));
    listener.close();
    listener_open = false;
    // Retirement removes the socket, the lock and the then-empty directory.
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, std.fs.path.dirname(endpoint_path).?, .{}));
    var replacement = try Listener.init(alloc);
    defer replacement.close();
    try std.testing.expectError(error.LockBusy, Listener.init(alloc));
}

/// A HOME with a private, short XDG runtime root under /tmp, plus environments
/// with and without XDG_RUNTIME_DIR. Removes every runtime directory it names.
const TestProfile = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    home: []u8,
    xdg: []u8,
    with_xdg: std.process.Environ.Map,
    plain: std.process.Environ.Map,

    fn init(self: *TestProfile, alloc: Allocator) !void {
        const io = io_mod.getIo();
        self.alloc = alloc;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        var random: [8]u8 = undefined;
        io.random(&random);
        // The worktree's tmpDir is too deep for an XDG socket path, and the
        // root must leave the socket under macOS's 104-byte limit. macOS /tmp
        // is a symlink, which a runtime directory never follows.
        self.xdg = try std.fmt.allocPrint(alloc, "{s}/rx-{s}", .{ if (builtin.os.tag == .macos) "/private/tmp" else "/tmp", std.fmt.bytesToHex(random, .lower) });
        errdefer alloc.free(self.xdg);
        try std.Io.Dir.createDirAbsolute(io, self.xdg, .fromMode(0o700));
        errdefer std.Io.Dir.cwd().deleteTree(io, self.xdg) catch {};
        self.with_xdg = .init(alloc);
        errdefer self.with_xdg.deinit();
        try self.with_xdg.put("HOME", self.home);
        try self.with_xdg.put("XDG_RUNTIME_DIR", self.xdg);
        self.plain = .init(alloc);
        errdefer self.plain.deinit();
        try self.plain.put("HOME", self.home);
    }

    /// The anchor directory, which outlives the XDG root and the temporary HOME.
    fn anchorRoot(self: *TestProfile) ![]u8 {
        var scope = io_mod.bindEnvironment(&self.plain);
        defer scope.deinit();
        return anchorDir(self.alloc);
    }

    fn deinit(self: *TestProfile) void {
        const io = io_mod.getIo();
        if (self.anchorRoot()) |root| {
            std.Io.Dir.cwd().deleteTree(io, root) catch {};
            self.alloc.free(root);
        } else |_| {}
        std.Io.Dir.cwd().deleteTree(io, self.xdg) catch {};
        self.plain.deinit();
        self.with_xdg.deinit();
        self.alloc.free(self.xdg);
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }
};

fn expectRoundTrip(client: *Stream, listener: *Listener) !void {
    var server = while (true) break listener.accept() catch |err| switch (err) {
        error.WouldBlock => continue,
        else => return err,
    };
    defer server.close();
    try client.writeAll("q");
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try server.read(&byte));
    try server.writeAll(&byte);
    try std.testing.expectEqual(@as(usize, 1), try client.read(&byte));
    try std.testing.expectEqual(@as(u8, 'q'), byte[0]);
}

test "Unix daemon serves one profile through XDG and anchor endpoints" {
    try test_tier.requireSlow();
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var profile: TestProfile = undefined;
    try profile.init(alloc);
    defer profile.deinit();
    const anchor_root = try profile.anchorRoot();
    defer alloc.free(anchor_root);
    {
        var xdg_scope = io_mod.bindEnvironment(&profile.with_xdg);
        defer xdg_scope.deinit();
        var listener = try Listener.init(alloc);
        defer listener.close();
        try std.testing.expect(std.mem.startsWith(u8, listener.endpoint_path, profile.xdg));
        try std.testing.expect(!listener.shared_endpoint_unavailable);
        try std.testing.expect(listener.anchor != null);
        try std.testing.expectError(error.LockBusy, Listener.init(alloc));
        {
            var plain_scope = io_mod.bindEnvironment(&profile.plain);
            defer plain_scope.deinit();
            try std.testing.expectError(error.LockBusy, Listener.init(alloc));
            var client = try connect(alloc);
            defer client.close();
            try expectRoundTrip(&client, &listener);
        }
        var client = try connect(alloc);
        defer client.close();
        try expectRoundTrip(&client, &listener);
    }
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, anchor_root, .{}));
    {
        var xdg_root = try std.Io.Dir.openDirAbsolute(io, profile.xdg, .{ .iterate = true });
        defer xdg_root.close(io);
        var entries = xdg_root.iterate();
        try std.testing.expect(try entries.next(io) == null);
    }
    var plain_scope = io_mod.bindEnvironment(&profile.plain);
    defer plain_scope.deinit();
    var listener = try Listener.init(alloc);
    defer listener.close();
    try std.testing.expect(listener.anchor == null);
    var xdg_scope = io_mod.bindEnvironment(&profile.with_xdg);
    defer xdg_scope.deinit();
    try std.testing.expectError(error.LockBusy, Listener.init(alloc));
    // No XDG socket exists, so the XDG client reaches the anchor daemon.
    var client = try connect(alloc);
    defer client.close();
    try expectRoundTrip(&client, &listener);
}

test "Unix daemon serves XDG clients when the profile anchor is unsafe or foreign" {
    try test_tier.requireSlow();
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var profile: TestProfile = undefined;
    try profile.init(alloc);
    defer profile.deinit();
    const anchor_root = try profile.anchorRoot();
    defer alloc.free(anchor_root);
    try profile.tmp.dir.createDir(io, "elsewhere", .fromMode(0o700));
    const elsewhere = try io_mod.dirRealpathAlloc(alloc, profile.tmp.dir, "elsewhere");
    defer alloc.free(elsewhere);
    const Squatter = enum { symlink, foreign_owner };
    for ([_]Squatter{ .symlink, .foreign_owner }) |squatter| {
        switch (squatter) {
            .symlink => try std.Io.Dir.cwd().symLink(io, elsewhere, anchor_root, .{ .is_directory = true }),
            .foreign_owner => {
                // Only root can hand a directory to another user.
                if (std.c.geteuid() != 0) continue;
                try std.Io.Dir.createDirAbsolute(io, anchor_root, .fromMode(0o700));
                var squatted = try std.Io.Dir.openDirAbsolute(io, anchor_root, .{ .iterate = true });
                defer squatted.close(io);
                try squatted.setOwner(io, 65534, 65534);
            },
        }
        defer std.Io.Dir.cwd().deleteTree(io, anchor_root) catch {};
        {
            var plain_scope = io_mod.bindEnvironment(&profile.plain);
            defer plain_scope.deinit();
            try std.testing.expectError(error.DaemonDirectoryUnsafe, connect(alloc));
            try std.testing.expectError(error.DaemonDirectoryUnsafe, Listener.init(alloc));
        }
        var xdg_scope = io_mod.bindEnvironment(&profile.with_xdg);
        defer xdg_scope.deinit();
        // A no-XDG fallback failure keeps the primary error, so clients launch.
        try std.testing.expectError(error.FileNotFound, connect(alloc));
        {
            var listener = try Listener.init(alloc);
            defer listener.close();
            try std.testing.expect(listener.shared_endpoint_unavailable);
            try std.testing.expect(listener.anchor == null);
            var client = try connect(alloc);
            defer client.close();
            try expectRoundTrip(&client, &listener);
        }
        const kind = (try std.Io.Dir.cwd().statFile(io, anchor_root, .{ .follow_symlinks = false })).kind;
        try std.testing.expectEqual(@as(std.Io.File.Kind, if (squatter == .symlink) .sym_link else .directory), kind);
        var target = try std.Io.Dir.openDirAbsolute(io, elsewhere, .{ .iterate = true });
        defer target.close(io);
        var entries = target.iterate();
        try std.testing.expect(try entries.next(io) == null);
    }
}

test "Unix daemon lock taken on a retired lock file is never current" {
    try test_tier.requireSlow();
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var profile: TestProfile = undefined;
    try profile.init(alloc);
    defer profile.deinit();
    var scope = io_mod.bindEnvironment(&profile.plain);
    defer scope.deinit();
    var listener = try Listener.init(alloc);
    var listener_open = true;
    defer if (listener_open) listener.close();
    // A contender that opened daemon.lock just before the holder retired.
    var dir = try openRuntime(listener.endpoint_path, false);
    defer dir.close();
    var stale: io_mod.TimedAdvisoryLock = .{ .file = try dir.dir.openFile(io, lock_name, .{ .mode = .read_write }) };
    // A stray entry keeps the directory, so a replacement reuses it.
    try dir.dir.writeFile(io, .{ .sub_path = "stray", .data = "" });
    listener.close();
    listener_open = false;
    try std.testing.expect(try stale.file.tryLock(io, .exclusive));
    defer stale.release();
    try std.testing.expect(!try lockIsCurrent(&dir, &stale));
    var replacement = try Listener.init(alloc);
    defer replacement.close();
    try std.testing.expect(!try lockIsCurrent(&dir, &stale));
    try std.testing.expectError(error.LockBusy, Listener.init(alloc));
}

test "Unix daemon listeners racing init and close never overlap" {
    try test_tier.requireSlow();
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    var profile: TestProfile = undefined;
    try profile.init(alloc);
    defer profile.deinit();
    var scope = io_mod.bindEnvironment(&profile.with_xdg);
    defer scope.deinit();
    const Race = struct {
        holders: std.atomic.Value(usize) = .init(0),
        overlaps: std.atomic.Value(usize) = .init(0),
        acquired: std.atomic.Value(usize) = .init(0),

        fn run(self: *@This(), failure: *?anyerror) void {
            for (0..40) |_| {
                var listener = Listener.init(std.testing.allocator) catch |err| {
                    if (err != error.LockBusy) failure.* = err;
                    continue;
                };
                if (self.holders.fetchAdd(1, .acq_rel) != 0) _ = self.overlaps.fetchAdd(1, .acq_rel);
                _ = self.acquired.fetchAdd(1, .acq_rel);
                _ = self.holders.fetchSub(1, .acq_rel);
                listener.close();
            }
        }
    };
    var race: Race = .{};
    var failures: [4]?anyerror = @splat(null);
    var threads: [4]std.Thread = undefined;
    for (&threads, &failures) |*thread, *failure| thread.* = try io_mod.spawnThread(.{}, Race.run, .{ &race, failure });
    for (threads) |thread| thread.join();
    for (failures) |failure| if (failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 0), race.overlaps.load(.acquire));
    try std.testing.expect(race.acquired.load(.acquire) > 0);
    var listener = try Listener.init(alloc);
    defer listener.close();
    try std.testing.expectError(error.LockBusy, Listener.init(alloc));
}

test "Unix daemon listener protects runtime state without touching an owned 0755 profile" {
    try test_tier.requireSlow();
    if (comptime !supported()) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "home", .fromMode(0o755));
    try tmp.dir.createDir(io, "home/.reirin", .fromMode(0o755));
    try tmp.dir.createDir(io, "elsewhere", .fromMode(0o700));
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const elsewhere = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "elsewhere");
    defer alloc.free(elsewhere);
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    const endpoint_path = try path(alloc);
    defer alloc.free(endpoint_path);
    const runtime_root = std.fs.path.dirname(endpoint_path).?;
    defer std.Io.Dir.cwd().deleteTree(io, runtime_root) catch {};
    try std.Io.Dir.cwd().createDir(io, runtime_root, .fromMode(0o755));
    {
        var listener = try Listener.init(alloc);
        defer listener.close();
        try std.testing.expectEqual(@as(u32, 0o700), @as(u32, @intCast((try listener.primary.dir.dir.stat(io)).permissions.toMode() & 0o777)));
    }
    const profile = try tmp.dir.statFile(io, "home/.reirin", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o755), @as(u32, @intCast(profile.permissions.toMode() & 0o777)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "home/.reirin/daemon", .{}));
    try std.Io.Dir.cwd().deleteTree(io, runtime_root);
    try std.Io.Dir.cwd().symLink(io, elsewhere, runtime_root, .{ .is_directory = true });
    try std.testing.expectError(error.DaemonDirectoryUnsafe, Listener.init(alloc));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "elsewhere/daemon.sock", .{}));
}
