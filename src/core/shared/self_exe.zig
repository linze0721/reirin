const std = @import("std");
const mem_utils = @import("mem_utils.zig");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const test_tier = @import("test_tier");

const Allocator = std.mem.Allocator;

const linux_self_exe = "/proc/self/exe";

/// Returns an owned path that re-execs this process. Linux uses
/// `/proc/self/exe` so replacing the on-disk binary does not break later spawns.
pub fn pathForReexec(alloc: Allocator) ![]u8 {
    if (testProductExe()) |path| return mem_utils.dupe(alloc, path);
    return productionPathForReexec(alloc);
}

fn productionPathForReexec(alloc: Allocator) ![]u8 {
    if (comptime builtin.os.tag == .linux) return mem_utils.dupe(alloc, linux_self_exe);
    return std.process.executablePathAlloc(io_mod.getIo(), alloc);
}

/// Returns an owned path another process can use to launch reirin. Linux prefers
/// the on-disk path, falling back to `/proc/<pid>/exe` after replacement.
pub fn pathForPeerReexec(alloc: Allocator) ![]u8 {
    if (testProductExe()) |path| return mem_utils.dupe(alloc, path);
    return productionPathForPeerReexec(alloc);
}

fn productionPathForPeerReexec(alloc: Allocator) ![]u8 {
    if (comptime builtin.os.tag == .linux) {
        const pid = std.c.getpid();
        if (std.process.executablePathAlloc(io_mod.getIo(), alloc)) |resolved| {
            defer mem_utils.free(alloc, resolved);
            if (onDiskPathIsExecutable(resolved)) return mem_utils.dupe(alloc, resolved);
            telemetry.log(.warn, "self_exe", .{}, "peer re-exec falling back to /proc/{d}/exe on_disk_bytes={d}", .{ pid, resolved.len });
        } else |err| {
            telemetry.log(.warn, "self_exe", .{}, "peer re-exec falling back to /proc/{d}/exe reason={s}", .{ pid, @errorName(err) });
        }
        return std.fmt.allocPrint(alloc, "/proc/{d}/exe", .{pid});
    }
    return std.process.executablePathAlloc(io_mod.getIo(), alloc);
}

fn onDiskPathIsExecutable(path: []const u8) bool {
    var file = std.Io.Dir.cwd().openFile(io_mod.getIo(), path, .{}) catch |err| {
        if (err != error.FileNotFound) telemetry.log(.warn, "self_exe", .{}, "peer re-exec executable probe failed err={s}", .{@errorName(err)});
        return false;
    };
    file.close(io_mod.getIo());
    return true;
}

fn sameFile(left: []const u8, right: []const u8) !bool {
    var left_file = try std.Io.Dir.cwd().openFile(io_mod.getIo(), left, .{});
    defer left_file.close(io_mod.getIo());
    var right_file = try std.Io.Dir.cwd().openFile(io_mod.getIo(), right, .{});
    defer right_file.close(io_mod.getIo());
    const left_stat = try left_file.stat(io_mod.getIo());
    const right_stat = try right_file.stat(io_mod.getIo());
    return left_stat.inode == right_stat.inode;
}

fn testProductExe() ?[]const u8 {
    if (comptime builtin.is_test) {
        const path_z = std.c.getenv("REIRIN_TEST_PRODUCT_EXE") orelse return null;
        const path = std.mem.sliceTo(path_z, 0);
        return if (path.len == 0) null else path;
    }
    return null;
}

test "linux re-exec paths name the live inode, not the replaced on-disk file" {
    if (builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "live inode re-exec paths require Linux procfs");
    const alloc = std.testing.allocator;

    // Bypass the test override to cover the Linux production branch.
    const same_process = try productionPathForReexec(alloc);
    defer alloc.free(same_process);
    try std.testing.expectEqualStrings(linux_self_exe, same_process);

    const peer = try productionPathForPeerReexec(alloc);
    defer alloc.free(peer);

    const on_disk = try std.process.executablePathAlloc(io_mod.getIo(), alloc);
    defer alloc.free(on_disk);
    try std.testing.expect(!std.mem.eql(u8, on_disk, same_process));
    try std.testing.expect(try sameFile(same_process, on_disk));
    if (onDiskPathIsExecutable(on_disk)) {
        try std.testing.expectEqualStrings(on_disk, peer);
    } else {
        const expected_peer = try std.fmt.allocPrint(alloc, "/proc/{d}/exe", .{std.c.getpid()});
        defer alloc.free(expected_peer);
        try std.testing.expectEqualStrings(expected_peer, peer);
    }
}

test "on-disk probe rejects a replaced binary so the peer path falls back" {
    if (builtin.os.tag != .linux) return test_tier.skip(.platform_unsupported, "on-disk re-exec fallback requires Linux procfs");
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir_path);
    const victim = try std.fs.path.join(alloc, &.{ dir_path, "reirin-probe" });
    defer alloc.free(victim);

    {
        var file = try std.Io.Dir.cwd().createFile(io_mod.getIo(), victim, .{});
        file.close(io_mod.getIo());
    }
    try std.testing.expect(onDiskPathIsExecutable(victim));

    try std.Io.Dir.cwd().deleteFile(io_mod.getIo(), victim);
    try std.testing.expect(!onDiskPathIsExecutable(victim));
}
