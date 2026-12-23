const std = @import("std");
const mem_utils = @import("mem_utils.zig");
const io_mod = @import("io.zig");
const test_tier = @import("test_tier");

var stable_test_environ: ?*std.process.Environ.Map = null;

pub fn stableEmptyTestEnviron() !*const std.process.Environ.Map {
    if (stable_test_environ) |map| return map;

    const alloc = std.heap.page_allocator;
    const map = try alloc.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(alloc);
    stable_test_environ = map;
    return map;
}

/// Reinstalls the stable empty environment after a test overrode it.
pub fn restoreTestEnviron() void {
    if (stable_test_environ) |map| io_mod.setEnvironMap(map);
}

/// Installs a fresh (intentionally leaked) environment containing only HOME.
pub fn setTestHome(home: ?[]const u8) !void {
    const map = try std.heap.c_allocator.create(std.process.Environ.Map);
    map.* = std.process.Environ.Map.init(std.heap.c_allocator);
    if (home) |value| try map.put("HOME", value);
    io_mod.setEnvironMap(map);
}

/// Isolated HOME so captured workers take the production workspace writer
/// lease without touching the developer's profile. Restores the stable
/// empty test environment on deinit.
pub const LeaseHome = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    root: []u8,
    environ: std.process.Environ.Map,

    pub fn install(self: *LeaseHome, alloc: std.mem.Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDir(std.testing.io, "workspace", io_mod.private_dir_permissions);
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer mem_utils.free(alloc, self.home);
        self.root = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "workspace");
        errdefer mem_utils.free(alloc, self.root);
        self.environ = std.process.Environ.Map.init(alloc);
        errdefer self.environ.deinit();
        try self.environ.put("HOME", self.home);
        _ = try stableEmptyTestEnviron();
        io_mod.setEnvironMap(&self.environ);
    }

    pub fn deinit(self: *LeaseHome, alloc: std.mem.Allocator) void {
        restoreTestEnviron();
        self.environ.deinit();
        mem_utils.free(alloc, self.root);
        mem_utils.free(alloc, self.home);
        self.tmp.cleanup();
    }
};

/// Writes `content` to `sub_path` under `tmp`, creating parent directories.
pub fn writeTempFile(tmp: *std.testing.TmpDir, sub_path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(sub_path)) |parent| {
        try tmp.dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try tmp.dir.createFile(io_mod.getIo(), sub_path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

/// Reads the whole file at absolute `path`, failing past `max_bytes`.
pub fn readAbsoluteFile(alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, max_bytes);
}

/// Creates or truncates the file at absolute `path` and writes `content`.
pub fn writeAbsoluteFile(path: []const u8, content: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

/// Returns the absolute path of `name` inside `dir`.
pub fn dirJoinPath(alloc: std.mem.Allocator, dir: std.Io.Dir, name: []const u8) ![]u8 {
    const root = try io_mod.dirRealpathAlloc(alloc, dir, ".");
    defer mem_utils.free(alloc, root);
    return std.fs.path.join(alloc, &.{ root, name });
}

/// Builds an awake-clock timestamp `milliseconds` after the clock origin.
pub fn awakeTimestamp(milliseconds: i64) std.Io.Clock.Timestamp {
    return .{
        .clock = .awake,
        .raw = .fromNanoseconds(@as(i96, milliseconds) * std.time.ns_per_ms),
    };
}

/// Writes `content` to `sub_path` under `tmp`, creating parent directories,
/// and returns the file's resolved absolute path.
pub fn writeTempFileRealpath(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, sub_path: []const u8, content: []const u8) ![]u8 {
    if (std.fs.path.dirname(sub_path)) |parent| {
        try tmp.dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try tmp.dir.createFile(std.testing.io, sub_path, .{});
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, sub_path);
}

/// Runs `git <args>` in `cwd`, skipping only when git is unavailable.
pub fn runGitForTest(alloc: std.mem.Allocator, cwd: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.append(alloc, "git");
    try argv.appendSlice(alloc, args);

    const result = std.process.run(alloc, std.testing.io, .{
        .argv = argv.items,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch |err| switch (err) {
        error.FileNotFound => return test_tier.skip(.missing_tool, "git is unavailable"),
        else => return err,
    };
    defer mem_utils.free(alloc, result.stdout);
    defer mem_utils.free(alloc, result.stderr);

    switch (result.term) {
        .exited => |code| if (code != 0) return error.GitCommandFailed,
        else => return error.GitCommandFailed,
    }
}
