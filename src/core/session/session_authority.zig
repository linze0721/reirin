const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const session_log = @import("session_log.zig");

/// Opens an in-session file with symlink/escape protections, rejecting
/// non-regular or hard-linked targets as `error.SessionPathUnsafe`.
pub fn openSessionFile(
    session_dir: *io_mod.VerifiedDir,
    name: []const u8,
    mode: session_log.OpenMode,
) !std.Io.File {
    if (std.mem.eql(u8, name, "events.jsonl")) {
        return @import("session_tree.zig").open_events(session_dir, if (mode == .writable) .read_write else .read_only);
    }
    const file = io_mod.openFileNoFollow(session_dir.dir, name, .{
        .mode = if (mode == .writable) .read_write else .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.SymLinkLoop, error.IsDir, error.NotDir => return error.SessionPathUnsafe,
        else => return err,
    };
    errdefer file.close(io_mod.getIo());
    try verifyOpenedSessionFile(try file.stat(io_mod.getIo()), mode);
    return file;
}

fn verifyOpenedSessionFile(
    stat: std.Io.File.Stat,
    mode: session_log.OpenMode,
) !void {
    if (stat.kind != .file or stat.nlink > 1) {
        return error.SessionPathUnsafe;
    }
    // Atomic replacement can unlink the old inode after a read-only open but
    // before fstat. The descriptor remains a safe, immutable snapshot.
    if (mode == .writable and stat.nlink != 1) {
        return error.SessionPathUnsafe;
    }
}

test "read-only session files accept an atomically unlinked descriptor" {
    var stat = std.mem.zeroes(std.Io.File.Stat);
    stat.kind = .file;
    stat.nlink = 0;
    try verifyOpenedSessionFile(stat, .read_only);
    try std.testing.expectError(
        error.SessionPathUnsafe,
        verifyOpenedSessionFile(stat, .writable),
    );

    stat.nlink = 2;
    try std.testing.expectError(
        error.SessionPathUnsafe,
        verifyOpenedSessionFile(stat, .read_only),
    );
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "session event log opens reject a FIFO without blocking" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "FIFO session-file boundary requires POSIX");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer mem_utils.free(alloc, root);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = try std.fmt.bufPrintZ(&path_buf, "{s}/events.jsonl", .{root});
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(path_z, 0o600));
    var dir = io_mod.VerifiedDir{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) };
    defer dir.close();
    // Without a writer, a blocking open of the FIFO would never return.
    for ([_]session_log.OpenMode{ .read_only, .writable }) |mode| {
        try std.testing.expectError(error.SessionPathUnsafe, openSessionFile(&dir, "events.jsonl", mode));
    }
}

/// Reports whether `name` exists directly under the session dir, mapping
/// unsafe link/dir shapes to `error.SessionPathUnsafe`.
pub fn entryExistsRelative(
    session_dir: *io_mod.VerifiedDir,
    name: []const u8,
) !bool {
    _ = session_dir.dir.statFile(io_mod.getIo(), name, .{
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return false,
        error.SymLinkLoop, error.NotDir => return error.SessionPathUnsafe,
        else => return err,
    };
    return true;
}
