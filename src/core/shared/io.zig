const std = @import("std");
const mem_utils = @import("mem_utils.zig");
const builtin = @import("builtin");
const darwin_process_spawn = @import("darwin_process_spawn.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const test_tier = @import("test_tier");

const supports_local_clock = builtin.os.tag != .windows and builtin.cpu.arch != .wasm32 and builtin.cpu.arch != .wasm64;
const local_time = if (supports_local_clock) @cImport({
    @cInclude("time.h");
}) else struct {};

const windows_durability = struct {
    const w = std.os.windows;
    extern "kernel32" fn ReOpenFile(handle: w.HANDLE, access: w.DWORD, share: w.DWORD, flags: w.DWORD) callconv(.winapi) w.HANDLE;
    extern "kernel32" fn FlushFileBuffers(handle: w.HANDLE) callconv(.winapi) w.BOOL;
    extern "kernel32" fn MoveFileExW(source: [*:0]const u16, destination: [*:0]const u16, flags: w.DWORD) callconv(.winapi) w.BOOL;

    fn rename(source_dir: std.Io.Dir, source: []const u8, destination_dir: std.Io.Dir, destination: []const u8) !void {
        var source_w = try std.Io.Threaded.sliceToPrefixedFileW(source_dir.handle, source, .{ .allow_relative = false });
        var destination_w = try std.Io.Threaded.sliceToPrefixedFileW(destination_dir.handle, destination, .{ .allow_relative = false });
        // std produces NT paths; MoveFileExW takes the equivalent Win32 prefix.
        source_w.data[1] = '\\';
        destination_w.data[1] = '\\';
        // Microsoft MoveFileEx: replace the destination and wait for the move
        // to reach disk (MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH).
        if (!MoveFileExW(source_w.span().ptr, destination_w.span().ptr, 0x1 | 0x8).toBool()) {
            return switch (w.GetLastError()) {
                .ACCESS_DENIED => error.AccessDenied,
                .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
                .DISK_FULL => error.NoSpaceLeft,
                .SHARING_VIOLATION => error.FileBusy,
                .WRITE_PROTECT => error.ReadOnlyFileSystem,
                .NOT_SAME_DEVICE => error.CrossDevice,
                else => |err| w.unexpectedError(err),
            };
        }
    }
};

/// Rename across directory handles without copying. Windows uses MoveFileExW
/// instead of std's source open with GENERIC_WRITE, which cannot open a mapped
/// running executable. Other platforms retain the configured std.Io boundary.
pub fn renameNative(source_dir: std.Io.Dir, source: []const u8, destination_dir: std.Io.Dir, destination: []const u8) !void {
    if (comptime builtin.os.tag == .windows) {
        return windows_durability.rename(source_dir, source, destination_dir, destination);
    }
    return source_dir.rename(source, destination_dir, destination, getIo());
}

pub const RawEnviron = [*:null]const ?[*:0]const u8;

// Process globals are installed before threads start and remain read-only.
var real_io: ?std.Io = null;

// Fallback used by non-test code only when setIo was not called. The real
// application installs `real_io` from main before spawning threads.
var fallback_threaded: std.Io.Threaded = .init_single_threaded;

var global_environ: ?*const std.process.Environ.Map = null;
var global_raw_environ: ?RawEnviron = null;

threadlocal var scoped_environ: ?*const std.process.Environ.Map = null;
threadlocal var scoped_log_path: ?[]const u8 = null;

/// A stack-scoped binding, confined to its creating thread. The map and log path
/// are borrowed and must remain immutable and alive until inherited workers have
/// joined and pooled callbacks have been awaited or cancelled and drained.
pub const EnvironmentScope = struct {
    previous: ?*const std.process.Environ.Map,
    previous_log_path: ?[]const u8,

    pub fn deinit(self: *EnvironmentScope) void {
        scoped_environ = self.previous;
        scoped_log_path = self.previous_log_path;
        self.* = undefined;
    }
};

/// Replaces the complete environment, including absent keys, until deinit.
/// The independent diagnostic destination is preserved for nested adapters.
/// This never changes libc's environment or the process startup environment.
pub fn bindEnvironment(map: *const std.process.Environ.Map) EnvironmentScope {
    return bindEnvironmentWithLogPath(map, scoped_log_path);
}

/// Session entry replaces both bindings; null or empty clears a prior log path.
/// The diagnostic destination is independent of the captured environment and
/// is not included by cloneEnvironMap.
pub fn bindEnvironmentWithLogPath(map: *const std.process.Environ.Map, log_path: ?[]const u8) EnvironmentScope {
    const scope: EnvironmentScope = .{ .previous = scoped_environ, .previous_log_path = scoped_log_path };
    scoped_environ = map;
    scoped_log_path = if (log_path) |path| if (path.len == 0) null else path else null;
    return scope;
}

/// Borrows the current connection/session's explicit diagnostic destination.
pub fn scopedLogPath() ?[]const u8 {
    return scoped_log_path;
}

/// Starts a worker with the caller's session environment. Descendant workers
/// must use this entry point too; plain std.Thread.spawn does not inherit TLS.
pub fn spawnThread(
    options: std.Thread.SpawnConfig,
    comptime function: anytype,
    args: anytype,
) std.Thread.SpawnError!std.Thread {
    const Entry = EnvironmentTask(function, @TypeOf(args));
    return std.Thread.spawn(options, Entry.run, .{ scoped_environ, scoped_log_path, args });
}

/// Starts a select task with the caller's environment and diagnostic destination,
/// restoring both bindings before the pool thread executes another task. Await
/// or cancel and drain the select before releasing either borrowed input.
pub fn selectConcurrent(
    select: anytype,
    comptime field: anytype,
    comptime function: anytype,
    args: anytype,
) std.Io.ConcurrentError!void {
    const Entry = EnvironmentTask(function, @TypeOf(args));
    return select.concurrent(field, Entry.run, .{ scoped_environ, scoped_log_path, args });
}

fn EnvironmentTask(comptime function: anytype, comptime Args: type) type {
    return struct {
        fn run(map: ?*const std.process.Environ.Map, log_path: ?[]const u8, forwarded: Args) @TypeOf(@call(.auto, function, @as(Args, undefined))) {
            var scope: EnvironmentScope = .{ .previous = scoped_environ, .previous_log_path = scoped_log_path };
            scoped_environ = map;
            scoped_log_path = log_path;
            defer scope.deinit();
            return @call(.auto, function, forwarded);
        }
    };
}

pub fn setIo(zio: std.Io) void {
    real_io = process_io_for(builtin.os.tag, zio);
}

fn process_io_for(comptime os_tag: std.Target.Os.Tag, zio: std.Io) std.Io {
    return if (os_tag == .macos) darwin_process_spawn.wrap(zio) else zio;
}

// Out of line: inlined at thousands of call sites, the optional check and
// fallback selection cost far more bytes than the call does time.
pub noinline fn getIo() std.Io {
    if (real_io) |zio| return zio;
    if (comptime builtin.is_test) return process_io_for(builtin.os.tag, std.testing.io);
    return process_io_for(builtin.os.tag, fallback_threaded.io());
}

/// Works around Zig 0.16 std marking Windows no-follow asynchronous handles as blocking.
pub fn openFileNoFollow(
    dir: std.Io.Dir,
    sub_path: []const u8,
    options: std.Io.Dir.OpenFileOptions,
) std.Io.File.OpenError!std.Io.File {
    var file = try dir.openFile(getIo(), sub_path, options);
    if (comptime builtin.os.tag == .windows) {
        if (!options.follow_symlinks) file.flags.nonblocking = true;
    }
    return file;
}

/// Opens an absolute directory path without following any path component.
/// The caller owns the returned directory handle.
pub fn openDirAbsoluteNoFollow(path: []const u8, options: std.Io.Dir.OpenOptions) !std.Io.Dir {
    if (!std.fs.path.isAbsolute(path)) return error.InvalidPath;
    var components = std.fs.path.componentIterator(path);
    const root = components.root() orelse return error.InvalidPath;
    var component = components.next() orelse {
        var root_options = options;
        root_options.follow_symlinks = false;
        return std.Io.Dir.openDirAbsolute(getIo(), root, root_options);
    };

    var dir = try std.Io.Dir.openDirAbsolute(getIo(), root, .{ .follow_symlinks = false });
    errdefer dir.close(getIo());
    while (components.next()) |next_component| {
        if (std.mem.eql(u8, component.name, ".") or std.mem.eql(u8, component.name, "..")) {
            return error.InvalidPath;
        }
        const next_dir = try dir.openDir(getIo(), component.name, .{ .follow_symlinks = false });
        dir.close(getIo());
        dir = next_dir;
        component = next_component;
    }
    if (std.mem.eql(u8, component.name, ".") or std.mem.eql(u8, component.name, "..")) {
        return error.InvalidPath;
    }
    var final_options = options;
    final_options.follow_symlinks = false;
    const result = try dir.openDir(getIo(), component.name, final_options);
    dir.close(getIo());
    return result;
}

test "getIo Darwin test fallback runs a child through the selected backend" {
    try test_tier.requireSlow();
    if (builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Darwin fallback requires macOS");

    const previous = real_io;
    real_io = null;
    defer real_io = previous;

    const alloc = std.testing.allocator;
    const io = getIo();
    const result = try std.process.run(alloc, io, .{
        .argv = &.{ "/usr/bin/printf", "get-io-spawn-ok" },
    });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);

    switch (result.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.UnexpectedTermination,
    }
    try std.testing.expectEqualStrings("get-io-spawn-ok", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
}

test "openDirAbsoluteNoFollow rejects unsafe path components" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(getIo(), "real/child");
    try writeTempFile(tmp.dir, "plain-file", "not a directory");
    tmp.dir.symLink(std.testing.io, "real", "linked", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied or err == error.FileSystem) return test_tier.skip(.platform_unsupported, "filesystem does not permit symlinks");
        return err;
    };

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const linked_child = try std.fs.path.join(alloc, &.{ root, "linked/child" });
    defer alloc.free(linked_child);
    const missing = try std.fs.path.join(alloc, &.{ root, "missing" });
    defer alloc.free(missing);
    const wrong_kind = try std.fs.path.join(alloc, &.{ root, "plain-file" });
    defer alloc.free(wrong_kind);

    if (openDirAbsoluteNoFollow(linked_child, .{})) |dir| {
        dir.close(getIo());
        return error.TestExpectedError;
    } else |err| switch (err) {
        error.NotDir, error.SymLinkLoop => {},
        else => return err,
    }
    try std.testing.expectError(error.FileNotFound, openDirAbsoluteNoFollow(missing, .{}));
    try std.testing.expectError(error.NotDir, openDirAbsoluteNoFollow(wrong_kind, .{}));
}

test "openFileNoFollow supports streaming and positional I/O" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target", .data = "old" });

    var file = try openFileNoFollow(tmp.dir, "target", .{ .mode = .read_write, .follow_symlinks = false });
    defer file.close(getIo());
    var buffer: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, buffer.len), try file.readStreaming(getIo(), &.{&buffer}));
    try std.testing.expectEqualStrings("old", &buffer);
    try file.writeStreamingAll(getIo(), "end");
    try file.writePositionalAll(getIo(), "new", 0);
    var contents: [6]u8 = undefined;
    try std.testing.expectEqual(@as(usize, contents.len), try file.readPositionalAll(getIo(), &contents, 0));
    try std.testing.expectEqualStrings("newend", &contents);
}

/// Opens an existing regular file without following the final symlink and
/// without waiting on a special file that races the initial metadata check.
/// The caller owns the returned file.
pub fn openExistingRegularFile(
    dir: std.Io.Dir,
    sub_path: []const u8,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) !std.Io.File {
    return openExistingRegularFileWithPolicy(dir, sub_path, .{
        .mode = mode,
        .final_symlink = .no_follow,
        .hardlinks = .reject,
    });
}

/// Opens an existing read-only regular file according to `final_symlink`.
/// Hardlinks are accepted. Following a link does not authorize its target;
/// the caller owns that policy and the returned file.
pub fn openExistingReadOnlyRegularFile(
    dir: std.Io.Dir,
    sub_path: []const u8,
    final_symlink: FinalSymlinkPolicy,
) !std.Io.File {
    return openExistingRegularFileWithPolicy(dir, sub_path, .{
        .mode = .read_only,
        .final_symlink = final_symlink,
        .hardlinks = .allow,
    });
}

pub const FinalSymlinkPolicy = enum {
    no_follow,
    follow,
};

const HardlinkPolicy = enum {
    reject,
    allow,
};

const RegularFileOpenPolicy = struct {
    mode: std.Io.Dir.OpenFileOptions.Mode,
    final_symlink: FinalSymlinkPolicy,
    hardlinks: HardlinkPolicy,
};

const OpenRegularFileError = std.Io.Dir.StatFileError || std.posix.OpenError || error{ DurablePathUnsafe, FileControlFailed };

fn openExistingRegularFileWithPolicy(
    dir: std.Io.Dir,
    sub_path: []const u8,
    policy: RegularFileOpenPolicy,
) OpenRegularFileError!std.Io.File {
    const initial = try dir.statFile(getIo(), sub_path, .{
        .follow_symlinks = policy.final_symlink == .follow,
    });
    if (initial.kind != .file or (policy.hardlinks == .reject and initial.nlink != 1)) {
        return error.DurablePathUnsafe;
    }

    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        var file = try openFileNoFollow(dir, sub_path, .{
            .mode = policy.mode,
            .allow_directory = false,
            .follow_symlinks = policy.final_symlink == .follow,
        });
        errdefer file.close(getIo());
        const stat = try file.stat(getIo());
        try verifyOpenedRegularFileWithPolicy(stat, policy);
        return file;
    }

    var flags: std.posix.O = .{
        .ACCMODE = switch (policy.mode) {
            .read_only => .RDONLY,
            .write_only => .WRONLY,
            .read_write => .RDWR,
        },
        .NOFOLLOW = policy.final_symlink == .no_follow,
        .NONBLOCK = true,
    };
    if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;

    const fd = std.posix.openat(dir.handle, sub_path, flags, 0) catch |err| switch (err) {
        error.NoDevice, error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    var file = std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = true },
    };
    errdefer file.close(getIo());
    const stat = try file.stat(getIo());
    try verifyOpenedRegularFileWithPolicy(stat, policy);
    try makeFileBlocking(&file);
    return file;
}

pub fn verifyOpenedRegularFile(
    stat: std.Io.File.Stat,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) !void {
    return verifyOpenedRegularFileWithPolicy(stat, .{
        .mode = mode,
        .final_symlink = .no_follow,
        .hardlinks = .reject,
    });
}

fn verifyOpenedRegularFileWithPolicy(stat: std.Io.File.Stat, policy: RegularFileOpenPolicy) !void {
    if (stat.kind != .file) {
        return error.DurablePathUnsafe;
    }
    if (policy.hardlinks == .reject and stat.nlink > 1) {
        return error.DurablePathUnsafe;
    }
    if (policy.hardlinks == .reject and policy.mode != .read_only and stat.nlink != 1) {
        return error.DurablePathUnsafe;
    }
}

pub fn makeFileBlocking(file: *std.Io.File) !void {
    const current = while (true) {
        const rc = std.posix.system.fcntl(
            file.handle,
            std.posix.F.GETFL,
            @as(usize, 0),
        );
        switch (std.posix.errno(rc)) {
            .SUCCESS => break @as(usize, @intCast(rc)),
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    };
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    while (true) {
        const rc = std.posix.system.fcntl(
            file.handle,
            std.posix.F.SETFL,
            current & ~nonblock,
        );
        switch (std.posix.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    }
    file.flags.nonblocking = false;
}

test "read-only regular files remain valid when atomic replacement unlinks the descriptor" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        return test_tier.skip(.platform_unsupported, "unlinking open files requires POSIX");
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target", .data = "old" });

    var file = try openExistingRegularFile(tmp.dir, "target", .read_only);
    defer file.close(getIo());
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "replacement", .data = "new" });
    try tmp.dir.rename("replacement", tmp.dir, "target", getIo());

    const stat = try file.stat(getIo());
    try std.testing.expectEqual(@as(u64, 0), stat.nlink);
    try verifyOpenedRegularFile(stat, .read_only);
    try std.testing.expectError(
        error.DurablePathUnsafe,
        verifyOpenedRegularFile(stat, .read_write),
    );
    const bytes = try readFileToEnd(alloc, &file, 16);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("old", bytes);
}

test "read-only regular file policy accepts hardlinks while durable policy rejects" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target", .data = "metadata" });
    try std.testing.expectEqual(
        @as(c_int, 0),
        std.c.linkat(tmp.dir.handle, "target", tmp.dir.handle, "alias", 0),
    );

    try std.testing.expectError(
        error.DurablePathUnsafe,
        openExistingRegularFile(tmp.dir, "target", .read_only),
    );
    var file = try openExistingReadOnlyRegularFile(tmp.dir, "target", .no_follow);
    defer file.close(getIo());
    const bytes = try readFileToEnd(alloc, &file, 64);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("metadata", bytes);
}

test "opened file path evidence rejects a deleted handle" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(getIo(), .{ .sub_path = "target", .data = "metadata" });

    var file = try openExistingReadOnlyRegularFile(tmp.dir, "target", .no_follow);
    defer file.close(getIo());
    try tmp.dir.deleteFile(getIo(), "target");
    try std.testing.expectError(error.HandlePathUnavailable, openedFilePathAlloc(alloc, file));
}

pub fn setEnvironMap(m: *const std.process.Environ.Map) void {
    global_environ = m;
    global_raw_environ = null;
}

pub fn setRawEnviron(raw: RawEnviron) void {
    global_environ = null;
    global_raw_environ = raw;
}

pub fn getenv(key: []const u8) ?[]const u8 {
    if (scoped_environ) |map| return map.get(key);
    return getenvProcess(key);
}

/// Looks up the process environment without inheriting a session's overrides.
pub fn getenvProcess(key: []const u8) ?[]const u8 {
    if (global_environ) |m| return m.get(key);
    if (global_raw_environ) |raw| return getenvFromLibc(key) orelse getenvFromRaw(raw, key);
    return null;
}

pub fn e2eFailIfDurableMutationAttempted() void {
    if (!(@import("../config/test_config.zig").get().fail_on_durable_mutation orelse false)) return;
    std.process.exit(86);
}

pub fn environMap() ?*const std.process.Environ.Map {
    return scoped_environ orelse global_environ;
}

pub const CloneEnvironMapError = std.process.Environ.CreateMapError ||
    error{EnvironmentUnavailable};

pub fn cloneEnvironMap(
    alloc: std.mem.Allocator,
) CloneEnvironMapError!std.process.Environ.Map {
    if (environMap()) |map| return map.clone(alloc);
    if (global_raw_environ) |raw| {
        var len: usize = 0;
        while (raw[len] != null) : (len += 1) {}
        const entries: []const [*:0]const u8 = @ptrCast(raw[0..len]);
        var map = std.process.Environ.Map.init(alloc);
        errdefer map.deinit();
        try map.putPosixBlock(.{ .slice = entries });
        return map;
    }
    if (comptime builtin.is_test) return std.testing.environ.createMap(alloc);
    return error.EnvironmentUnavailable;
}

fn getenvFromRaw(raw: RawEnviron, key: []const u8) ?[]const u8 {
    @setRuntimeSafety(false);
    var i: usize = 0;
    while (raw[i]) |entry_z| : (i += 1) {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn getenvFromLibc(key: []const u8) ?[]const u8 {
    if (comptime !builtin.link_libc) return null;
    if (key.len >= 128) return null;

    var key_buf: [128]u8 = undefined;
    @memcpy(key_buf[0..key.len], key);
    key_buf[key.len] = 0;
    const value_z = std.c.getenv(key_buf[0..key.len :0].ptr) orelse return null;
    return std.mem.sliceTo(value_z, 0);
}

pub fn readFileToEnd(alloc: std.mem.Allocator, file: *std.Io.File, max_bytes: usize) ![]u8 {
    const zio = getIo();
    var read_buf: [8192]u8 = undefined;
    var r = file.reader(zio, &read_buf);
    return r.interface.allocRemaining(alloc, std.Io.Limit.limited(max_bytes));
}

pub noinline fn milliTimestamp() i64 {
    const ts = std.Io.Timestamp.now(getIo(), .real);
    return @intCast(@divFloor(ts.nanoseconds, 1_000_000));
}

/// Local calendar fields used by deterministic, wall-clock-driven presentation.
pub const LocalClock = struct {
    minutes: u16, // 0..1439, since local midnight
    year: u16,
    yday: u16, // 0..365, since January 1
    month: u8, // 1..12
};

/// Converts Unix milliseconds with the process timezone; never samples a clock.
/// Unsupported platforms, libc failures, and unrepresentable years return null.
pub fn localClock(wall_ms: i64) ?LocalClock {
    if (comptime !supports_local_clock) return null;
    const seconds = std.math.cast(local_time.time_t, @divFloor(wall_ms, 1000)) orelse return null;
    var calendar: local_time.struct_tm = undefined;
    if (local_time.localtime_r(&seconds, &calendar) == null) return null;
    const year = std.math.cast(u16, @as(i64, calendar.tm_year) + 1900) orelse return null;
    return .{
        .minutes = @intCast(calendar.tm_hour * 60 + calendar.tm_min),
        .year = year,
        .yday = @intCast(calendar.tm_yday),
        .month = @intCast(calendar.tm_mon + 1),
    };
}

pub noinline fn nanoTimestamp() i128 {
    const ts = std.Io.Timestamp.now(getIo(), .real);
    return @intCast(ts.nanoseconds);
}

pub noinline fn awakeMillis() i64 {
    const now = std.Io.Clock.Timestamp.now(getIo(), .awake);
    const milliseconds = @divFloor(now.raw.nanoseconds, std.time.ns_per_ms);
    return std.math.cast(i64, milliseconds) orelse if (milliseconds < 0)
        std.math.minInt(i64)
    else
        std.math.maxInt(i64);
}

/// Returns the awake-clock deadline `timeout_ms` from now.
pub fn awakeDeadlineAfterMs(timeout_ms: u32) std.Io.Clock.Timestamp {
    return std.Io.Clock.Timestamp.fromNow(getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(timeout_ms),
    });
}

pub fn writeFileAtomic(alloc: std.mem.Allocator, path: []const u8, text: []const u8) !void {
    e2eFailIfDurableMutationAttempted();
    const maybe_existing_permissions = try existingFilePermissions(path);
    if (maybe_existing_permissions) |existing_permissions| {
        if (filePermissionsReadOnly(existing_permissions)) return error.AccessDenied;
    }
    const permissions = maybe_existing_permissions orelse .default_file;
    const temp_path = try std.fmt.allocPrint(alloc, "{s}.tmp.{d}", .{ path, nanoTimestamp() });
    defer mem_utils.free(alloc, temp_path);

    var cleanup_temp = true;
    defer if (cleanup_temp) std.Io.Dir.deleteFileAbsolute(getIo(), temp_path) catch {};

    {
        var file = try std.Io.Dir.createFileAbsolute(getIo(), temp_path, .{ .truncate = true, .permissions = permissions });
        defer file.close(getIo());
        try file.writeStreamingAll(getIo(), text);
        try syncFile(file);
    }

    try renameNative(.cwd(), temp_path, .cwd(), path);
    cleanup_temp = false;
}

// Windows private state inherits the user profile ACL rather than POSIX mode bits.
pub const private_dir_permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
pub const private_file_permissions: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);

pub fn filePermissionsReadOnly(permissions: std.Io.File.Permissions) bool {
    // Zig 0.16's Windows readOnly references the removed FILE_ATTRIBUTE_READONLY.
    if (comptime builtin.os.tag == .windows) return permissions.toAttributes().READONLY;
    return permissions.readOnly();
}

pub const VerifiedDir = struct {
    dir: std.Io.Dir,

    pub fn close(self: *VerifiedDir) void {
        self.dir.close(getIo());
        self.* = undefined;
    }
};

var durable_sync_suppressed = std.atomic.Value(bool).init(false);

/// Test-only: suppresses durable sync for fixtures that do not test durability.
/// Ignored outside builtin.is_test. Callers must `defer guard.restore();`.
pub const DurableSyncGuard = struct {
    previous: bool,

    pub fn restore(self: DurableSyncGuard) void {
        if (comptime builtin.is_test) durable_sync_suppressed.store(self.previous, .release);
    }
};

pub fn suppressDurableSyncForTest() DurableSyncGuard {
    return .{ .previous = if (comptime builtin.is_test) durable_sync_suppressed.swap(true, .acq_rel) else false };
}

/// The fast tier never pays for real fsync: its tests prove behavior, and a
/// loaded host turns fsync latency into TestTooSlow flakes. Durability tests
/// inject sync faults, and the full tier keeps real sync.
fn durableSyncSkipped() bool {
    if (comptime !builtin.is_test) return false;
    return durable_sync_suppressed.load(.acquire) or test_tier.isFast();
}

pub fn syncFile(file: std.Io.File) std.Io.File.SyncError!void {
    if (durableSyncSkipped()) return;
    try file.sync(getIo());
}

test "durable sync suppression restores nested guard state" {
    const original = durable_sync_suppressed.load(.acquire);
    {
        const outer = suppressDurableSyncForTest();
        defer outer.restore();
        try std.testing.expect(durable_sync_suppressed.load(.acquire));
        {
            const inner = suppressDurableSyncForTest();
            defer inner.restore();
            try std.testing.expect(inner.previous);
        }
        try std.testing.expect(durable_sync_suppressed.load(.acquire));
    }
    try std.testing.expectEqual(original, durable_sync_suppressed.load(.acquire));
}

fn defaultSyncFile(_: ?*anyopaque, file: std.Io.File) anyerror!void {
    try syncFile(file);
}

fn defaultSyncDir(_: ?*anyopaque, dir: std.Io.Dir) anyerror!void {
    try syncVerifiedDir(dir);
}

pub const DurableOps = struct {
    ctx: ?*anyopaque = null,
    sync_file: *const fn (?*anyopaque, std.Io.File) anyerror!void = defaultSyncFile,
    sync_dir: *const fn (?*anyopaque, std.Io.Dir) anyerror!void = defaultSyncDir,
};

fn defaultTryLock(_: ?*anyopaque, file: std.Io.File) anyerror!bool {
    return file.tryLock(getIo(), .exclusive);
}

fn defaultLockNow(_: ?*anyopaque) i64 {
    return milliTimestamp();
}

fn defaultLockSleep(_: ?*anyopaque, millis: u64) std.Io.Cancelable!void {
    try sleep(millis * std.time.ns_per_ms);
}

pub const LockOps = struct {
    ctx: ?*anyopaque = null,
    try_lock: *const fn (?*anyopaque, std.Io.File) anyerror!bool = defaultTryLock,
    now_ms: *const fn (?*anyopaque) i64 = defaultLockNow,
    sleep_ms: *const fn (?*anyopaque, u64) std.Io.Cancelable!void = defaultLockSleep,
};

pub const TimedAdvisoryLock = struct {
    file: std.Io.File,

    pub fn release(self: *TimedAdvisoryLock) void {
        self.file.unlock(getIo());
        self.file.close(getIo());
        self.* = undefined;
    }
};

fn validateRelativeLeaf(name: []const u8) !void {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return error.DurablePathUnsafe;
    }
    if (std.mem.indexOfAny(u8, name, "/\\") != null) return error.DurablePathUnsafe;
}

const VerifyPrivateError = std.Io.File.StatError || error{ DurablePathUnsafe, PrivateStatePermissionsUnsupported };

fn verifyPrivateRegularFile(file: std.Io.File) VerifyPrivateError!void {
    const stat = try file.stat(getIo());
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if (comptime builtin.os.tag != .windows) {
        if (stat.permissions.toMode() & 0o777 != 0o600) return error.PrivateStatePermissionsUnsupported;
    }
}

fn verifyPrivateDirectory(dir: std.Io.Dir) VerifyPrivateError!void {
    const stat = try dir.stat(getIo());
    if (stat.kind != .directory) return error.DurablePathUnsafe;
    if (comptime builtin.os.tag != .windows) {
        if (stat.permissions.toMode() & 0o777 != 0o700) return error.PrivateStatePermissionsUnsupported;
    }
}

/// The handle must come from an `openDir` that requested iteration. Linux returns an
/// `O_PATH` descriptor otherwise, and `fsync` rejects those with `EBADF`.
pub fn syncVerifiedDir(dir: std.Io.Dir) error{ OperationUnsupported, NoSpaceLeft, DiskQuota, ReadOnlyFileSystem, DirectorySyncFailed }!void {
    if (durableSyncSkipped()) return;
    if (comptime builtin.os.tag == .windows) {
        // Microsoft FlushFileBuffers requires GENERIC_WRITE. ReOpenFile keeps
        // the verified directory identity while requesting that access and
        // FILE_FLAG_BACKUP_SEMANTICS; std's directory handles are read-only.
        const handle = windows_durability.ReOpenFile(dir.handle, 0x40000000, 0x7, 0x02000000);
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.DirectorySyncFailed;
        defer std.Io.Dir.close(.{ .handle = handle }, getIo());
        if (!windows_durability.FlushFileBuffers(handle).toBool()) return error.DirectorySyncFailed;
        return;
    }
    while (true) {
        const rc = std.c.fsync(dir.handle);
        if (rc == 0) return;
        switch (std.c.errno(rc)) {
            .INTR => continue,
            .INVAL, .OPNOTSUPP => return error.OperationUnsupported,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .ROFS => return error.ReadOnlyFileSystem,
            else => return error.DirectorySyncFailed,
        }
    }
}

fn openOrCreateVerifiedPrivateChild(parent: std.Io.Dir, name: []const u8) !VerifiedDir {
    e2eFailIfDurableMutationAttempted();
    try validateRelativeLeaf(name);
    const zio = getIo();

    var created = false;
    var dir = parent.openDir(zio, name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            parent.createDir(zio, name, private_dir_permissions) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => {},
                else => return create_err,
            };
            created = true;
            break :blk try parent.openDir(zio, name, .{
                .iterate = true,
                .follow_symlinks = false,
            });
        },
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer dir.close(zio);

    if (comptime builtin.os.tag != .windows) {
        dir.setPermissions(zio, private_dir_permissions) catch return error.PrivateStatePermissionsUnsupported;
    }
    try verifyPrivateDirectory(dir);
    if (created) try syncVerifiedDir(parent);
    return .{ .dir = dir };
}

pub fn openOrCreateVerifiedPrivateDir(parent: *VerifiedDir, name: []const u8) !VerifiedDir {
    return openOrCreateVerifiedPrivateChild(parent.dir, name);
}

pub fn openOrCreateVerifiedPrivateDirFromDir(parent: std.Io.Dir, name: []const u8) !VerifiedDir {
    return openOrCreateVerifiedPrivateChild(parent, name);
}

/// Opens an existing private directory without creating it or changing modes.
/// Callers receive the same verified-directory contract as durable writers.
pub fn openExistingVerifiedPrivateDirFromDir(parent: std.Io.Dir, name: []const u8) !VerifiedDir {
    try validateRelativeLeaf(name);
    var dir = parent.openDir(getIo(), name, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer dir.close(getIo());
    try verifyPrivateDirectory(dir);
    return .{ .dir = dir };
}

test "existing private directory open never creates or repairs permissions" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX directory modes are unavailable on Windows");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.expectError(error.FileNotFound, openExistingVerifiedPrivateDirFromDir(tmp.dir, "state"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(getIo(), "state", .{}));
    try tmp.dir.createDir(getIo(), "state", private_dir_permissions);
    var state = try tmp.dir.openDir(getIo(), "state", .{ .iterate = true });
    defer state.close(getIo());
    try state.setPermissions(getIo(), .fromMode(0o755));
    try std.testing.expectError(error.PrivateStatePermissionsUnsupported, openExistingVerifiedPrivateDirFromDir(tmp.dir, "state"));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), (try state.stat(getIo())).permissions.toMode() & 0o777);
    try state.setPermissions(getIo(), private_dir_permissions);
    var opened = try openExistingVerifiedPrivateDirFromDir(tmp.dir, "state");
    defer opened.close();
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), (try opened.dir.stat(getIo())).permissions.toMode() & 0o777);
}

fn validateReplaceTarget(dir: std.Io.Dir, name: []const u8) !void {
    const stat = dir.statFile(getIo(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if (filePermissionsReadOnly(stat.permissions)) return error.AccessDenied;
}

fn cleanupVerifiedTemp(dir: std.Io.Dir, name: []const u8) void {
    const stat = dir.statFile(getIo(), name, .{ .follow_symlinks = false }) catch return;
    if (stat.kind != .file or stat.nlink != 1) return;
    dir.deleteFile(getIo(), name) catch {};
}

pub fn durableReplaceVerified(
    alloc: std.mem.Allocator,
    dir: *VerifiedDir,
    name: []const u8,
    bytes: []const u8,
) !void {
    return durableReplaceVerifiedWithOps(alloc, dir, name, bytes, .{});
}

pub fn durableReplaceVerifiedWithOps(
    alloc: std.mem.Allocator,
    dir: *VerifiedDir,
    name: []const u8,
    bytes: []const u8,
    ops: DurableOps,
) !void {
    var staged = try stageDurableReplaceVerifiedWithOps(alloc, dir, name, bytes, ops);
    defer staged.deinit();
    const published = try staged.publish();
    if (published.persistence_error) |err| return err;
}

/// Rename is the irreversible commit point. A returned value always means the
/// replacement was published, even if its final verification or sync failed.
pub const PublishedDurableReplace = struct {
    persistence_error: ?error{DurableReplacePostRenameFailed} = null,
};

/// Owns an unpublished, synced temporary file. The directory and target name
/// are borrowed until deinit; discard leaves the target byte-for-byte intact.
pub const StagedDurableReplace = struct {
    alloc: std.mem.Allocator,
    dir: *VerifiedDir,
    name: []const u8,
    temp_name: []u8,
    ops: DurableOps,
    temp_exists: bool = true,

    pub fn deinit(self: *StagedDurableReplace) void {
        if (self.temp_exists) cleanupVerifiedTemp(self.dir.dir, self.temp_name);
        self.alloc.free(self.temp_name);
        self.* = undefined;
    }

    /// No allocation. An error means rename did not commit; after rename all
    /// failures travel with commit authority instead of masquerading as aborts.
    pub fn publish(self: *StagedDurableReplace) !PublishedDurableReplace {
        std.debug.assert(self.temp_exists);
        validateReplaceTarget(self.dir.dir, self.name) catch |err| switch (err) {
            error.DurablePathUnsafe, error.AccessDenied => return err,
            else => return durableReplaceFailed(self.name, "validate_target", err, error.DurableReplacePreRenameFailed),
        };
        renameNative(self.dir.dir, self.temp_name, self.dir.dir, self.name) catch |err| return durableReplaceFailed(self.name, "rename", err, error.DurableReplacePreRenameFailed);
        self.temp_exists = false;

        const final_stat = self.dir.dir.statFile(getIo(), self.name, .{ .follow_symlinks = false }) catch |err| {
            return .{ .persistence_error = durableReplaceFailed(self.name, "stat_target", err, error.DurableReplacePostRenameFailed) };
        };
        if (final_stat.kind != .file or final_stat.nlink != 1 or
            (builtin.os.tag != .windows and final_stat.permissions.toMode() & 0o777 != 0o600))
        {
            return .{ .persistence_error = durableReplaceFailed(self.name, "verify_target", error.DurablePathUnsafe, error.DurableReplacePostRenameFailed) };
        }
        self.ops.sync_dir(self.ops.ctx, self.dir.dir) catch |err| {
            return .{ .persistence_error = durableReplaceFailed(self.name, "sync_dir", err, error.DurableReplacePostRenameFailed) };
        };
        return .{};
    }
};

pub fn stageDurableReplaceVerified(
    alloc: std.mem.Allocator,
    dir: *VerifiedDir,
    name: []const u8,
    bytes: []const u8,
) !StagedDurableReplace {
    return stageDurableReplaceVerifiedWithOps(alloc, dir, name, bytes, .{});
}

pub fn stageDurableReplaceVerifiedWithOps(
    alloc: std.mem.Allocator,
    dir: *VerifiedDir,
    name: []const u8,
    bytes: []const u8,
    ops: DurableOps,
) !StagedDurableReplace {
    e2eFailIfDurableMutationAttempted();
    try validateRelativeLeaf(name);
    validateReplaceTarget(dir.dir, name) catch |err| switch (err) {
        error.DurablePathUnsafe, error.AccessDenied => return err,
        else => return durableReplaceFailed(name, "validate_target", err, error.DurableReplacePreRenameFailed),
    };

    var random_bytes: [16]u8 = undefined;
    getIo().random(&random_bytes);
    const suffix = std.fmt.bytesToHex(random_bytes, .lower);
    const temp_name = try std.fmt.allocPrint(alloc, ".{s}.tmp.{s}", .{ name, suffix });
    errdefer alloc.free(temp_name);
    var temp_exists = false;
    errdefer if (temp_exists) cleanupVerifiedTemp(dir.dir, temp_name);

    var file = dir.dir.createFile(getIo(), temp_name, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .permissions = private_file_permissions,
        .resolve_beneath = true,
    }) catch |err| return durableReplaceFailed(name, "create_temp", err, error.DurableReplacePreRenameFailed);
    temp_exists = true;
    defer file.close(getIo());

    if (comptime builtin.os.tag != .windows) {
        file.setPermissions(getIo(), private_file_permissions) catch return error.PrivateStatePermissionsUnsupported;
    }
    verifyPrivateRegularFile(file) catch |err| switch (err) {
        error.DurablePathUnsafe, error.PrivateStatePermissionsUnsupported => return err,
        else => return durableReplaceFailed(name, "verify_temp", err, error.DurableReplacePreRenameFailed),
    };
    file.writeStreamingAll(getIo(), bytes) catch |err| return durableReplaceFailed(name, "write_temp", err, error.DurableReplacePreRenameFailed);
    ops.sync_file(ops.ctx, file) catch |err| return durableReplaceFailed(name, "sync_temp", err, error.DurableReplacePreRenameFailed);
    return .{ .alloc = alloc, .dir = dir, .name = name, .temp_name = temp_name, .ops = ops };
}

/// The public error deliberately collapses causes; the trace keeps the
/// failing stage and the original error so a field report can be diagnosed.
fn durableReplaceFailed(
    name: []const u8,
    stage: []const u8,
    cause: anyerror,
    comptime reported: anytype,
) @TypeOf(reported) {
    telemetry.event(.err, "durable", "replace_failed", .{}, "target_bytes={d} stage={s} err={s} reported={s}", .{ name.len, stage, @errorName(cause), @errorName(reported) });
    return reported;
}

fn openOrCreatePrivateLockFile(dir: *VerifiedDir, name: []const u8) !std.Io.File {
    try validateRelativeLeaf(name);
    const zio = getIo();

    var file = openFileNoFollow(dir.dir, name, .{
        .mode = .read_write,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            const created = dir.dir.createFile(zio, name, .{
                .read = true,
                .truncate = false,
                .exclusive = true,
                .permissions = private_file_permissions,
                .resolve_beneath = true,
            }) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => break :blk try openFileNoFollow(dir.dir, name, .{
                    .mode = .read_write,
                    .allow_directory = false,
                    .follow_symlinks = false,
                    .resolve_beneath = true,
                }),
                else => return create_err,
            };
            if (comptime builtin.os.tag != .windows) {
                created.setPermissions(zio, private_file_permissions) catch {
                    created.close(zio);
                    return error.PrivateStatePermissionsUnsupported;
                };
            }
            syncVerifiedDir(dir.dir) catch {
                created.close(zio);
                return error.DirectorySyncFailed;
            };
            break :blk created;
        },
        error.SymLinkLoop, error.IsDir, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer file.close(zio);
    try verifyPrivateRegularFile(file);
    return file;
}

pub fn acquireTimedAdvisoryLock(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(dir, name, deadline_ms, null, .{});
}

pub fn acquireTimedAdvisoryLockWithOps(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    ops: LockOps,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(dir, name, deadline_ms, null, ops);
}

pub fn acquireTimedAdvisoryLockCancellable(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: *const std.atomic.Value(bool),
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(
        dir,
        name,
        deadline_ms,
        cancel_flag,
        .{},
    );
}

pub fn acquireTimedAdvisoryLockCancellableWithOps(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: *const std.atomic.Value(bool),
    ops: LockOps,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(
        dir,
        name,
        deadline_ms,
        cancel_flag,
        ops,
    );
}

fn acquireTimedAdvisoryLockControlled(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: ?*const std.atomic.Value(bool),
    ops: LockOps,
) !TimedAdvisoryLock {
    const file = try openOrCreatePrivateLockFile(dir, name);
    errdefer file.close(getIo());

    const started = ops.now_ms(ops.ctx);
    const deadline: i64 = started + @as(i64, @intCast(deadline_ms));
    while (true) {
        if (cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Cancelled;
        }
        const locked = ops.try_lock(ops.ctx, file) catch |err| switch (err) {
            error.FileLocksUnsupported => return error.LockUnsupported,
            else => return err,
        };
        if (locked) return .{ .file = file };
        if (ops.now_ms(ops.ctx) >= deadline) return error.LockBusy;
        try ops.sleep_ms(ops.ctx, @min(@as(u64, 10), deadline_ms));
    }
}

pub fn copyFileAtomic(alloc: std.mem.Allocator, source_path: []const u8, dest_path: []const u8) !void {
    const zio = getIo();
    var source = try std.Io.Dir.openFileAbsolute(zio, source_path, .{});
    defer source.close(zio);

    const stat = try source.stat(zio);
    if (stat.kind != .file) return error.NotRegularFile;
    if (try existingFilePermissions(dest_path)) |existing_permissions| {
        if (filePermissionsReadOnly(existing_permissions)) return error.AccessDenied;
    }

    const temp_path = try std.fmt.allocPrint(alloc, "{s}.tmp.{d}", .{ dest_path, nanoTimestamp() });
    defer mem_utils.free(alloc, temp_path);

    var cleanup_temp = true;
    defer if (cleanup_temp) std.Io.Dir.deleteFileAbsolute(zio, temp_path) catch {};

    {
        var dest = try std.Io.Dir.createFileAbsolute(zio, temp_path, .{ .truncate = true, .permissions = stat.permissions });
        defer dest.close(zio);

        var read_buf: [8192]u8 = undefined;
        var reader = source.readerStreaming(zio, &read_buf);
        var transfer_buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = try reader.interface.readSliceShort(&transfer_buf);
            if (n == 0) break;
            try dest.writeStreamingAll(zio, transfer_buf[0..n]);
        }
        try syncFile(dest);
    }

    try renameNative(.cwd(), temp_path, .cwd(), dest_path);
    cleanup_temp = false;
}

fn existingFilePermissions(path: []const u8) !?std.Io.File.Permissions {
    const stat = std.Io.Dir.cwd().statFile(getIo(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .file) return null;
    return stat.permissions;
}

pub fn sleep(ns: u64) std.Io.Cancelable!void {
    try getIo().sleep(.{ .nanoseconds = @intCast(ns) }, .real);
}

pub fn makeDirRecursive(path: []const u8) !void {
    const zio = getIo();
    if (std.fs.path.isAbsolute(path)) {
        std.Io.Dir.createDirAbsolute(zio, path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                if (std.fs.path.dirname(path)) |parent| try makeDirRecursive(parent);
                try std.Io.Dir.createDirAbsolute(zio, path, .default_dir);
            },
        };
    } else {
        std.Io.Dir.cwd().createDirPath(zio, path) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
}

pub fn realpathAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    if (comptime builtin.os.tag == .windows) {
        return dirRealpathAlloc(alloc, .cwd(), path);
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return error.NameTooLong;
    var result_buf: [std.fs.max_path_bytes]u8 = undefined;
    const ptr = std.c.realpath(path_z, &result_buf) orelse {
        return switch (std.posix.errno(-1)) {
            .NOENT => error.FileNotFound,
            .NOTDIR => error.NotDir,
            .LOOP => error.SymLinkLoop,
            .ACCES => error.AccessDenied,
            .PERM => error.PermissionDenied,
            .NAMETOOLONG => error.NameTooLong,
            .INVAL => error.BadPathName,
            .IO => error.InputOutput,
            .NOMEM => error.OutOfMemory,
            else => |err| std.posix.unexpectedErrno(err),
        };
    };
    const resolved = std.mem.sliceTo(ptr, 0);
    return mem_utils.dupe(alloc, resolved);
}

fn handlePathAlloc(alloc: std.mem.Allocator, handle: std.Io.File.Handle) ![]u8 {
    if (comptime builtin.os.tag == .windows) {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const file: std.Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
        const len = try file.realPath(getIo(), &buffer);
        return mem_utils.dupe(alloc, buffer[0..len]);
    }
    if (comptime builtin.os.tag == .macos or builtin.os.tag == .ios) {
        // F_GETPATH (macOS fcntl command 50): resolve filesystem path for an fd.
        var path_buf: [std.fs.max_path_bytes:0]u8 = undefined;
        const rc = std.c.fcntl(handle, @as(c_int, 50), @intFromPtr(&path_buf));
        if (rc == -1) return error.HandlePathUnavailable;
        return mem_utils.dupe(alloc, std.mem.sliceTo(&path_buf, 0));
    } else if (comptime builtin.os.tag == .linux) {
        var fd_path_buf: [64:0]u8 = undefined;
        _ = std.fmt.bufPrintZ(&fd_path_buf, "/proc/self/fd/{d}", .{handle}) catch unreachable;
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        const rc = std.c.readlink(&fd_path_buf, &link_buf, link_buf.len);
        if (rc < 0) return error.HandlePathUnavailable;
        return mem_utils.dupe(alloc, link_buf[0..@intCast(rc)]);
    } else {
        return error.HandlePathUnavailable;
    }
}

/// Returns absolute path evidence reported by an already-open regular file
/// handle. The caller owns the returned path. Deleted or otherwise
/// unresolvable handles fail closed.
pub fn openedFilePathAlloc(alloc: std.mem.Allocator, file: std.Io.File) ![]u8 {
    const stat = try file.stat(getIo());
    if (stat.kind != .file or stat.nlink == 0) return error.HandlePathUnavailable;
    const path = try handlePathAlloc(alloc, file.handle);
    errdefer mem_utils.free(alloc, path);
    if (!std.fs.path.isAbsolute(path)) return error.HandlePathUnavailable;
    if (comptime builtin.os.tag == .linux) {
        if (std.mem.endsWith(u8, path, " (deleted)")) return error.HandlePathUnavailable;
    }
    return path;
}

pub fn dirRealpathAlloc(alloc: std.mem.Allocator, dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    if (comptime builtin.os.tag == .windows) {
        if (sub_path.len == 0) return handlePathAlloc(alloc, dir.handle);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try dir.realPathFile(getIo(), sub_path, &buffer);
        return mem_utils.dupe(alloc, buffer[0..len]);
    }
    if (comptime builtin.os.tag == .macos or builtin.os.tag == .ios) {
        const dir_path = handlePathAlloc(alloc, dir.handle) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FileNotFound,
        };
        if (sub_path.len == 0) return dir_path;
        defer mem_utils.free(alloc, dir_path);
        const joined = try std.fs.path.join(alloc, &.{ dir_path, sub_path });
        defer mem_utils.free(alloc, joined);
        return realpathAlloc(alloc, joined);
    } else if (comptime builtin.os.tag == .linux) {
        const dir_path = handlePathAlloc(alloc, dir.handle) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FileNotFound,
        };
        if (sub_path.len == 0) return dir_path;
        defer mem_utils.free(alloc, dir_path);
        const joined = try std.fs.path.join(alloc, &.{ dir_path, sub_path });
        defer mem_utils.free(alloc, joined);
        return realpathAlloc(alloc, joined);
    } else if (comptime builtin.os.tag == .wasi) {
        if (std.fs.path.isAbsolute(sub_path)) return mem_utils.dupe(alloc, sub_path);
        return std.fs.path.resolve(alloc, &.{sub_path});
    } else {
        @compileError("dirRealpathAlloc not implemented for this OS");
    }
}

test "Windows canonical paths agree for directories files and open handles" {
    if (comptime builtin.os.tag != .windows) return test_tier.skip(.platform_unsupported, "Windows canonical paths require Windows");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "canonical.txt", "path evidence");
    const dir_path = try dirRealpathAlloc(alloc, tmp.dir, "");
    defer alloc.free(dir_path);
    const dot_path = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dot_path);
    try std.testing.expectEqualStrings(dir_path, dot_path);
    const file_path = try dirRealpathAlloc(alloc, tmp.dir, "canonical.txt");
    defer alloc.free(file_path);
    try std.testing.expect(std.fs.path.isAbsolute(file_path));
    const absolute_path = try realpathAlloc(alloc, file_path);
    defer alloc.free(absolute_path);
    var file = try tmp.dir.openFile(getIo(), "canonical.txt", .{});
    defer file.close(getIo());
    const handle_path = try openedFilePathAlloc(alloc, file);
    defer alloc.free(handle_path);
    try std.testing.expectEqualStrings(file_path, absolute_path);
    try std.testing.expectEqualStrings(file_path, handle_path);
}

fn writeTempFile(dir: std.Io.Dir, name: []const u8, content: []const u8) !void {
    var file = try dir.createFile(getIo(), name, .{ .truncate = true });
    defer file.close(getIo());
    try file.writeStreamingAll(getIo(), content);
}

fn readTempFile(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, max_bytes: usize) ![]u8 {
    var file = try dir.openFile(getIo(), name, .{});
    defer file.close(getIo());
    return readFileToEnd(alloc, &file, max_bytes);
}

test "cloneEnvironMap owns an independent copy of map environment state" {
    const previous_map = global_environ;
    const previous_raw = global_raw_environ;
    defer {
        global_environ = previous_map;
        global_raw_environ = previous_raw;
    }

    var source = std.process.Environ.Map.init(std.testing.allocator);
    defer source.deinit();
    try source.put("PATH", "/map/bin");
    setEnvironMap(&source);

    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try source.put("PATH", "/changed");
    try std.testing.expectEqualStrings("/map/bin", cloned.get("PATH").?);
}

test "cloneEnvironMap copies installed raw environment state" {
    const previous_map = global_environ;
    const previous_raw = global_raw_environ;
    defer {
        global_environ = previous_map;
        global_raw_environ = previous_raw;
    }

    const raw_entries = [_:null]?[*:0]const u8{
        "PATH=/raw/bin",
        "HOME=/raw/home",
    };
    setRawEnviron(@ptrCast(&raw_entries));

    var cloned = try cloneEnvironMap(std.testing.allocator);
    defer cloned.deinit();
    try std.testing.expectEqualStrings("/raw/bin", cloned.get("PATH").?);
    try std.testing.expectEqualStrings("/raw/home", cloned.get("HOME").?);
}

test "environment scopes shadow missing keys and restore nested callers" {
    const alloc = std.testing.allocator;
    var outer: std.process.Environ.Map = .init(alloc);
    defer outer.deinit();
    try outer.put("SCOPE_VALUE", "outer-value");
    try outer.put("OUTER_ONLY", "outer-only-value");
    try outer.put("SESSION_TEST_LOG_MARKER", "environment.jsonl");
    var inner: std.process.Environ.Map = .init(alloc);
    defer inner.deinit();
    try inner.put("SCOPE_VALUE", "inner-value");

    var outer_scope = bindEnvironmentWithLogPath(&outer, "outer.jsonl");
    defer outer_scope.deinit();
    {
        var inner_scope = bindEnvironment(&inner);
        defer inner_scope.deinit();
        try std.testing.expectEqualStrings("inner-value", getenv("SCOPE_VALUE").?);
        try std.testing.expect(getenv("OUTER_ONLY") == null);
        try std.testing.expect(environMap().? == &inner);
        var captured = try cloneEnvironMap(alloc);
        defer captured.deinit();
        try std.testing.expectEqualStrings("inner-value", captured.get("SCOPE_VALUE").?);
        try std.testing.expect(captured.get("OUTER_ONLY") == null);
        try std.testing.expect(captured.get("SESSION_TEST_LOG_MARKER") == null);
        try std.testing.expectEqualStrings("outer.jsonl", scopedLogPath().?);
        {
            var log_scope = bindEnvironmentWithLogPath(&inner, "inner.jsonl");
            defer log_scope.deinit();
            try std.testing.expectEqualStrings("inner.jsonl", scopedLogPath().?);
            {
                var cleared = bindEnvironmentWithLogPath(&inner, null);
                defer cleared.deinit();
                try std.testing.expect(scopedLogPath() == null);
            }
            try std.testing.expectEqualStrings("inner.jsonl", scopedLogPath().?);
        }
        try std.testing.expectEqualStrings("outer.jsonl", scopedLogPath().?);
    }
    try std.testing.expectEqualStrings("outer-value", getenv("SCOPE_VALUE").?);
    try std.testing.expectEqualStrings("outer-only-value", getenv("OUTER_ONLY").?);
    try std.testing.expectEqualStrings("environment.jsonl", getenv("SESSION_TEST_LOG_MARKER").?);
    try std.testing.expectEqualStrings("outer.jsonl", scopedLogPath().?);
}

test "spawnThread retains independent scopes through nested concurrent workers" {
    if (builtin.single_threaded) return test_tier.skip(.platform_unsupported, "requires threads");
    const Worker = struct {
        started: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        expected: []const u8,
        expected_log_path: []const u8,
        observed: bool = false,
        nested_observed: bool = false,

        fn nested(self: *@This()) void {
            const value = getenv("SCOPE_VALUE") orelse return;
            const path = scopedLogPath() orelse return;
            self.nested_observed = std.mem.eql(u8, self.expected, value) and std.mem.eql(u8, self.expected_log_path, path);
        }

        fn run(self: *@This()) void {
            self.started.set(getIo());
            self.release.waitUncancelable(getIo());
            const value = getenv("SCOPE_VALUE") orelse return;
            const path = scopedLogPath() orelse return;
            self.observed = std.mem.eql(u8, self.expected, value) and std.mem.eql(u8, self.expected_log_path, path);
            const thread = spawnThread(.{}, nested, .{self}) catch return;
            thread.join();
        }
    };
    var a: std.process.Environ.Map = .init(std.testing.allocator);
    defer a.deinit();
    try a.put("SCOPE_VALUE", "session-a");
    var b: std.process.Environ.Map = .init(std.testing.allocator);
    defer b.deinit();
    try b.put("SCOPE_VALUE", "session-b");
    var first: Worker = .{ .expected = "session-a", .expected_log_path = "first.jsonl" };
    var second: Worker = .{ .expected = "session-b", .expected_log_path = "second.jsonl" };
    const previous = environMap();
    const previous_log_path = scopedLogPath();
    const first_thread = blk: {
        var scope = bindEnvironmentWithLogPath(&a, first.expected_log_path);
        defer scope.deinit();
        break :blk try spawnThread(.{}, Worker.run, .{&first});
    };
    var first_joined = false;
    defer {
        first.release.set(getIo());
        if (!first_joined) first_thread.join();
    }
    first.started.waitUncancelable(getIo());
    const second_thread = blk: {
        var scope = bindEnvironmentWithLogPath(&b, second.expected_log_path);
        defer scope.deinit();
        break :blk try spawnThread(.{}, Worker.run, .{&second});
    };
    var second_joined = false;
    defer {
        second.release.set(getIo());
        if (!second_joined) second_thread.join();
    }
    second.started.waitUncancelable(getIo());
    first.release.set(getIo());
    second.release.set(getIo());
    // Join before examining the non-atomic worker results.
    first_thread.join();
    first_joined = true;
    second_thread.join();
    second_joined = true;
    try std.testing.expect(first.observed and first.nested_observed);
    try std.testing.expect(second.observed and second.nested_observed);
    try std.testing.expect(environMap() == previous);
    if (previous_log_path) |path| {
        try std.testing.expectEqualStrings(path, scopedLogPath().?);
    } else try std.testing.expect(scopedLogPath() == null);
}

test "selectConcurrent restores a reused pool worker before an unbound task" {
    if (builtin.single_threaded) return test_tier.skip(.platform_unsupported, "requires a worker pool");
    const Observation = struct {
        scope: ?*const std.process.Environ.Map,
        value: ?[]const u8,
        log_path: ?[]const u8,
        thread_id: std.Thread.Id,
    };
    const Probe = struct {
        fn run() Observation {
            return .{
                .scope = scoped_environ,
                .value = getenv("REIRIN_POOL_ENV_TEST"),
                .log_path = scopedLogPath(),
                .thread_id = std.Thread.getCurrentId(),
            };
        }
    };
    const Event = union(enum) { observed: Observation };
    var a: std.process.Environ.Map = .init(std.testing.allocator);
    defer a.deinit();
    try a.put("REIRIN_POOL_ENV_TEST", "session-a");
    var b: std.process.Environ.Map = .init(std.testing.allocator);
    defer b.deinit();
    try b.put("REIRIN_POOL_ENV_TEST", "session-b");
    var pool: std.Io.Threaded = .init(std.testing.allocator, .{
        .async_limit = .nothing,
        .concurrent_limit = .limited(1),
    });
    defer pool.deinit();
    const pool_io = pool.io();
    var observations: [3]Observation = undefined;
    for (&observations, 0..) |*observation, index| {
        var scope: ?EnvironmentScope = if (index == 0) bindEnvironmentWithLogPath(&a, "pool-a.jsonl") else if (index == 1) bindEnvironmentWithLogPath(&b, "pool-b.jsonl") else null;
        defer if (scope) |*value| value.deinit();
        var buffer: [1]Event = undefined;
        var select: std.Io.Select(Event) = .init(pool_io, &buffer);
        defer select.cancelDiscard();
        while (true) {
            // A select can finish before its pool worker retires the task.
            // Keep one worker so thread reuse is asserted, not assumed.
            pool.mutex.lockUncancelable(pool_io);
            const available = pool.busy_count == 0;
            pool.mutex.unlock(pool_io);
            if (available) break;
            std.Thread.yield() catch {};
        }
        if (index < 2)
            try selectConcurrent(&select, .observed, Probe.run, .{})
        else
            try select.concurrent(.observed, Probe.run, .{});
        observation.* = (try select.await()).observed;
    }
    try std.testing.expectEqualStrings("session-a", observations[0].value.?);
    try std.testing.expectEqualStrings("session-b", observations[1].value.?);
    try std.testing.expectEqualStrings("pool-a.jsonl", observations[0].log_path.?);
    try std.testing.expectEqualStrings("pool-b.jsonl", observations[1].log_path.?);
    try std.testing.expect(observations[0].scope == &a);
    try std.testing.expect(observations[1].scope == &b);
    try std.testing.expect(observations[2].scope == null);
    try std.testing.expect(observations[2].log_path == null);
    try std.testing.expectEqual(observations[0].thread_id, observations[1].thread_id);
    try std.testing.expectEqual(observations[0].thread_id, observations[2].thread_id);
}

test "readFileToEnd returns content below the cap and rejects exact or oversized input" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "bounded.txt", "0123456789");

    for ([_]usize{ 100, 11, 10, 9, 0 }) |cap| {
        const result = readTempFile(alloc, tmp.dir, "bounded.txt", cap);
        if (result) |data| {
            defer alloc.free(data);
            try std.testing.expect(cap > 10);
            try std.testing.expectEqualStrings("0123456789", data);
        } else |err| {
            try std.testing.expect(cap <= 10);
            try std.testing.expectEqual(error.StreamTooLong, err);
        }
    }
}

test "localClock converts UTC timestamps bounds years and follows the process timezone" {
    if (comptime !supports_local_clock) {
        try std.testing.expectEqual(@as(?LocalClock, null), localClock(0));
        return;
    }
    const environment = @cImport({
        @cInclude("stdlib.h");
    });
    const alloc = std.testing.allocator;
    const previous_tz = if (std.c.getenv("TZ")) |value|
        try alloc.dupeZ(u8, std.mem.sliceTo(value, 0))
    else
        null;
    defer if (previous_tz) |value| alloc.free(value);
    try std.testing.expectEqual(@as(c_int, 0), environment.setenv("TZ", "UTC0", 1));
    defer {
        if (previous_tz) |value| {
            _ = environment.setenv("TZ", value.ptr, 1);
        } else {
            _ = environment.unsetenv("TZ");
        }
        local_time.tzset();
    }
    local_time.tzset();

    const cases = [_]struct { wall_ms: i64, clock: LocalClock }{
        .{ .wall_ms = 0, .clock = .{ .minutes = 0, .year = 1970, .yday = 0, .month = 1 } },
        .{ .wall_ms = 999, .clock = .{ .minutes = 0, .year = 1970, .yday = 0, .month = 1 } },
        .{ .wall_ms = -1, .clock = .{ .minutes = 1439, .year = 1969, .yday = 364, .month = 12 } },
        .{ .wall_ms = 1_709_164_800_000, .clock = .{ .minutes = 0, .year = 2024, .yday = 59, .month = 2 } },
        .{ .wall_ms = 1_709_164_800_000 + (12 * 60 + 34) * 60_000 + 56_789, .clock = .{ .minutes = 754, .year = 2024, .yday = 59, .month = 2 } },
        .{ .wall_ms = 1_709_251_200_000, .clock = .{ .minutes = 0, .year = 2024, .yday = 60, .month = 3 } },
    };
    for (cases) |case| try std.testing.expectEqualDeep(@as(?LocalClock, case.clock), localClock(case.wall_ms));
    try std.testing.expectEqual(@as(?LocalClock, null), localClock(std.math.maxInt(i64)));
    try std.testing.expectEqual(@as(?LocalClock, null), localClock(std.math.minInt(i64)));

    try std.testing.expectEqual(@as(c_int, 0), environment.setenv("TZ", "FIX-5:30", 1));
    local_time.tzset();
    try std.testing.expectEqualDeep(
        @as(?LocalClock, .{ .minutes = 330, .year = 1970, .yday = 0, .month = 1 }),
        localClock(0),
    );
    try std.testing.expectEqualDeep(
        @as(?LocalClock, .{ .minutes = 329, .year = 1970, .yday = 0, .month = 1 }),
        localClock(-1),
    );
}

test "writeFileAtomic replaces file content and leaves no temp file behind" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const file_path = try std.fs.path.join(alloc, &.{ root, "state.json" });
    defer alloc.free(file_path);

    try writeFileAtomic(alloc, file_path, "first");
    try writeFileAtomic(alloc, file_path, "second");

    var file = try std.Io.Dir.openFileAbsolute(getIo(), file_path, .{});
    defer file.close(getIo());
    const content = try readFileToEnd(alloc, &file, 128);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("second", content);

    var check_dir = try std.Io.Dir.openDirAbsolute(getIo(), root, .{ .iterate = true });
    defer check_dir.close(getIo());
    var iter = check_dir.iterate();
    var count: usize = 0;
    while (try iter.next(getIo())) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.name, ".tmp.") == null);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

test "writeFileAtomic preserves existing file permissions" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX file modes are unavailable on Windows");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const file_path = try std.fs.path.join(alloc, &.{ root, "script.sh" });
    defer alloc.free(file_path);

    try writeFileAtomic(alloc, file_path, "first");
    try std.Io.Dir.cwd().setFilePermissions(getIo(), file_path, std.Io.File.Permissions.fromMode(0o755), .{});
    try writeFileAtomic(alloc, file_path, "second");

    const stat = try std.Io.Dir.cwd().statFile(getIo(), file_path, .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o755), stat.permissions.toMode() & 0o777);
}

test "copyFileAtomic copies through temp file and cleans up" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const source_path = try std.fs.path.join(alloc, &.{ root, "source.txt" });
    defer alloc.free(source_path);
    const dest_path = try std.fs.path.join(alloc, &.{ root, "dest.txt" });
    defer alloc.free(dest_path);

    try writeFileAtomic(alloc, source_path, "source");
    try copyFileAtomic(alloc, source_path, dest_path);

    var file = try std.Io.Dir.openFileAbsolute(getIo(), dest_path, .{});
    defer file.close(getIo());
    const content = try readFileToEnd(alloc, &file, 128);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("source", content);

    var check_dir = try std.Io.Dir.openDirAbsolute(getIo(), root, .{ .iterate = true });
    defer check_dir.close(getIo());
    var iter = check_dir.iterate();
    while (try iter.next(getIo())) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.name, ".tmp.") == null);
    }
}

test "copyFileAtomic failed replacement leaves existing destination intact" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const source_path = try std.fs.path.join(alloc, &.{ root, "source.txt" });
    defer alloc.free(source_path);
    const dest_dir = try std.fs.path.join(alloc, &.{ root, "dest" });
    defer alloc.free(dest_dir);

    try writeFileAtomic(alloc, source_path, "source");
    try std.Io.Dir.cwd().createDirPath(getIo(), dest_dir);
    var destination = try tmp.dir.openDir(getIo(), "dest", .{});
    defer destination.close(getIo());
    try writeTempFile(destination, "keep.txt", "preserved");
    if (copyFileAtomic(alloc, source_path, dest_dir)) {
        return error.TestExpectedError;
    } else |_| {}
    const preserved = try readTempFile(alloc, destination, "keep.txt", 32);
    defer alloc.free(preserved);
    try std.testing.expectEqualStrings("preserved", preserved);

    var check_dir = try std.Io.Dir.openDirAbsolute(getIo(), root, .{ .iterate = true });
    defer check_dir.close(getIo());
    var iter = check_dir.iterate();
    while (try iter.next(getIo())) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.name, ".tmp.") == null);
    }
}

test "realpathAlloc on nonexistent path returns FileNotFound" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const missing = try std.fs.path.join(alloc, &.{ root, "missing-realpath-target" });
    defer alloc.free(missing);

    try std.testing.expectError(error.FileNotFound, realpathAlloc(alloc, missing));
}

test "realpathAlloc distinguishes non-directory and symlink-loop paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTempFile(tmp.dir, "file", "content");
    try tmp.dir.symLink(getIo(), "loop", "loop", .{});
    const root = try dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const not_dir = try std.fs.path.join(alloc, &.{ root, "file/child" });
    defer alloc.free(not_dir);
    const loop = try std.fs.path.join(alloc, &.{ root, "loop/child" });
    defer alloc.free(loop);

    try std.testing.expectError(error.NotDir, realpathAlloc(alloc, not_dir));
    try std.testing.expectError(error.SymLinkLoop, realpathAlloc(alloc, loop));
}

const DurableFailureState = struct {
    fail_temp_sync: bool = false,
    fail_parent_sync: bool = false,
    now_ms: i64 = 0,
};

fn testDurableSyncFile(ctx: ?*anyopaque, file: std.Io.File) anyerror!void {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    if (state.fail_temp_sync) return error.InjectedSyncFailure;
    try syncFile(file);
}

fn testDurableSyncDir(ctx: ?*anyopaque, dir: std.Io.Dir) anyerror!void {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    if (state.fail_parent_sync) return error.InjectedSyncFailure;
    try syncVerifiedDir(dir);
}

fn testLockAlwaysBusy(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
    return false;
}

fn testLockUnsupported(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
    return error.FileLocksUnsupported;
}

fn testLockNow(ctx: ?*anyopaque) i64 {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    return state.now_ms;
}

fn testLockSleep(ctx: ?*anyopaque, millis: u64) std.Io.Cancelable!void {
    const state: *DurableFailureState = @ptrCast(@alignCast(ctx.?));
    state.now_ms += @intCast(millis);
}

test "durable replace distinguishes pre-rename failure from indeterminate post-rename failure" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { pre_rename: bool, expected_error: anyerror, expected_bytes: []const u8 }{
        .{ .pre_rename = true, .expected_error = error.DurableReplacePreRenameFailed, .expected_bytes = "old" },
        .{ .pre_rename = false, .expected_error = error.DurableReplacePostRenameFailed, .expected_bytes = "new" },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
        defer dir.close();
        try durableReplaceVerified(alloc, &dir, "settings.json", "old");

        var state = DurableFailureState{ .fail_temp_sync = case.pre_rename, .fail_parent_sync = !case.pre_rename };
        try std.testing.expectError(case.expected_error, durableReplaceVerifiedWithOps(alloc, &dir, "settings.json", "new", .{
            .ctx = &state,
            .sync_file = testDurableSyncFile,
            .sync_dir = testDurableSyncDir,
        }));

        const bytes = try readTempFile(alloc, dir.dir, "settings.json", 16);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings(case.expected_bytes, bytes);
    }
}

test "staged durable replacement leaves the target unchanged until publish" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    try durableReplaceVerified(alloc, &dir, "draft.json", "original");
    {
        var staged = try stageDurableReplaceVerified(alloc, &dir, "draft.json", "aborted");
        defer staged.deinit();
        const bytes = try readTempFile(alloc, dir.dir, "draft.json", 16);
        defer alloc.free(bytes);
        try std.testing.expectEqualStrings("original", bytes);
    }
    const bytes = try readTempFile(alloc, dir.dir, "draft.json", 16);
    defer alloc.free(bytes);
    try std.testing.expectEqualStrings("original", bytes);
}

test "durable staging allocation failures preserve the exact target at every index" {
    const Case = struct {
        fn run(failing: std.mem.Allocator) !void {
            const alloc = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
            defer dir.close();
            try durableReplaceVerified(alloc, &dir, "draft.json", "original");
            errdefer {
                const bytes = readTempFile(alloc, dir.dir, "draft.json", 16) catch @panic("original target lost");
                defer alloc.free(bytes);
                std.testing.expectEqualStrings("original", bytes) catch @panic("target changed before publish");
            }
            var staged = try stageDurableReplaceVerified(failing, &dir, "draft.json", "committed");
            defer staged.deinit();
            const published = try staged.publish();
            try std.testing.expect(published.persistence_error == null);
            const bytes = try readTempFile(alloc, dir.dir, "draft.json", 16);
            defer alloc.free(bytes);
            try std.testing.expectEqualStrings("committed", bytes);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "durable publish returns commit authority after post-rename sync failure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    try durableReplaceVerified(alloc, &dir, "draft.json", "original");
    var state = DurableFailureState{ .fail_temp_sync = true };
    const ops: DurableOps = .{ .ctx = &state, .sync_file = testDurableSyncFile, .sync_dir = testDurableSyncDir };
    try std.testing.expectError(error.DurableReplacePreRenameFailed, stageDurableReplaceVerifiedWithOps(alloc, &dir, "draft.json", "not committed", ops));
    const original = try readTempFile(alloc, dir.dir, "draft.json", 16);
    defer alloc.free(original);
    try std.testing.expectEqualStrings("original", original);

    state = .{ .fail_parent_sync = true };
    var staged = try stageDurableReplaceVerifiedWithOps(alloc, &dir, "draft.json", "committed", ops);
    defer staged.deinit();
    const published = try staged.publish();
    try std.testing.expectEqual(error.DurableReplacePostRenameFailed, published.persistence_error.?);
    try std.testing.expect(!staged.temp_exists);
    const committed = try readTempFile(alloc, dir.dir, "draft.json", 16);
    defer alloc.free(committed);
    try std.testing.expectEqualStrings("committed", committed);
}

test "private durable file mode is exactly 0600" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX file modes are unavailable on Windows");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    try durableReplaceVerified(alloc, &dir, "settings.json", "{}\n");

    const stat = try dir.dir.statFile(getIo(), "settings.json", .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "private durable directory mode is exactly 0700" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX directory modes are unavailable on Windows");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var parent = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer parent.close();
    var child = try openOrCreateVerifiedPrivateDir(&parent, "state");
    defer child.close();

    const stat = try child.dir.stat(getIo());
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), stat.permissions.toMode() & 0o777);
}

test "caller-owned directory rejects unsafe private children" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(getIo(), .{ .sub_path = "file", .data = "not a directory" });
    try std.testing.expectError(
        error.DurablePathUnsafe,
        openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "file"),
    );

    try tmp.dir.createDir(getIo(), "target", .default_dir);
    tmp.dir.symLink(getIo(), "target", "link", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied) return test_tier.skip(.platform_unsupported, "filesystem does not permit symlinks");
        return err;
    };
    try std.testing.expectError(
        error.DurablePathUnsafe,
        openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "link"),
    );
}

test "timed advisory lock returns busy after deadline" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    var state = DurableFailureState{};
    const ops = LockOps{
        .ctx = &state,
        .try_lock = testLockAlwaysBusy,
        .now_ms = testLockNow,
        .sleep_ms = testLockSleep,
    };

    try std.testing.expectError(
        error.LockBusy,
        acquireTimedAdvisoryLockWithOps(&dir, "settings.lock", 25, ops),
    );
}

test "cancellable timed advisory lock stops between busy attempts" {
    const CancelState = struct {
        cancel: *std.atomic.Value(bool),
        now_ms: i64 = 0,

        fn tryLock(_: ?*anyopaque, _: std.Io.File) anyerror!bool {
            return false;
        }

        fn now(raw: ?*anyopaque) i64 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            return self.now_ms;
        }

        fn sleep(raw: ?*anyopaque, millis: u64) std.Io.Cancelable!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.now_ms += @intCast(millis);
            self.cancel.store(true, .release);
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(
        getIo(),
        ".",
        .{ .iterate = true, .follow_symlinks = false },
    ) };
    defer dir.close();
    var cancel = std.atomic.Value(bool).init(false);
    var state = CancelState{ .cancel = &cancel };

    try std.testing.expectError(
        error.Cancelled,
        acquireTimedAdvisoryLockCancellableWithOps(
            &dir,
            "credentials.lock",
            2_000,
            &cancel,
            .{
                .ctx = &state,
                .try_lock = CancelState.tryLock,
                .now_ms = CancelState.now,
                .sleep_ms = CancelState.sleep,
            },
        ),
    );
    try std.testing.expectEqual(@as(i64, 10), state.now_ms);
}

test "timed advisory lock reports unsupported without unlocked fallback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir = VerifiedDir{ .dir = try tmp.dir.openDir(getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) };
    defer dir.close();
    const ops = LockOps{ .try_lock = testLockUnsupported };

    try std.testing.expectError(
        error.LockUnsupported,
        acquireTimedAdvisoryLockWithOps(&dir, "settings.lock", 25, ops),
    );
}

test "native rename replaces a destination across directory handles without copying" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var source_dir = try tmp.dir.createDirPathOpen(getIo(), "source", .{});
    defer source_dir.close(getIo());
    var destination_dir = try tmp.dir.createDirPathOpen(getIo(), "destination", .{});
    defer destination_dir.close(getIo());
    try source_dir.writeFile(getIo(), .{ .sub_path = "staged", .data = "new bytes" });
    try destination_dir.writeFile(getIo(), .{ .sub_path = "installed", .data = "old bytes" });
    try renameNative(source_dir, "staged", destination_dir, "installed");
    try std.testing.expectError(error.FileNotFound, source_dir.statFile(getIo(), "staged", .{}));
    var bytes: [32]u8 = undefined;
    try std.testing.expectEqualStrings("new bytes", try destination_dir.readFile(getIo(), "installed", &bytes));
}
