//! Starts a command that outlives reirin. A short-lived re-exec helper calls
//! setsid, spawns the shell with stdout and stderr on a private log file,
//! reports the target pid, and exits, so init adopts the target and nothing
//! reirin tears down (managed sessions, foreground supervisors, its own exit)
//! can reach it.

const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const io_mod = @import("../shared/io.zig");
const self_exe = @import("../shared/self_exe.zig");

const Allocator = std.mem.Allocator;

pub const supported = builtin.link_libc and
    std.process.can_spawn and
    builtin.os.tag != .windows and
    builtin.os.tag != .wasi;

const helper_token = "__reirin_detached_session__";
const log_dir_name_prefix = "reirin-detached-";
const max_report_bytes: usize = 128;

pub const Started = struct {
    pid: std.posix.pid_t,
    /// Owned by the allocator passed to `start`.
    log_path: []u8,

    pub fn deinit(self: *Started, alloc: Allocator) void {
        alloc.free(self.log_path);
        self.* = undefined;
    }
};

pub const StartOptions = struct {
    argv: []const []const u8,
    cwd: []const u8,
    environ_map: ?*const std.process.Environ.Map = null,
    /// Directory that holds the private log directory; defaults to TMPDIR or /tmp.
    temp_root: ?[]const u8 = null,
};

pub fn isInvocation(args: []const [:0]const u8) bool {
    if (comptime !supported) return false;
    return args.len > 0 and std.mem.eql(u8, args[0], helper_token);
}

/// Helper process entry: `<reirin> __reirin_detached_session__ <argv...>`.
/// stdin is /dev/null, stdout reports to the parent, stderr is the log file.
pub fn runBootstrap(args: []const [:0]const u8) !void {
    if (comptime !supported) return error.OperationUnsupported;
    if (!isInvocation(args) or args.len < 2) return error.InvalidDetachedInvocation;
    const zio = io_mod.getIo();
    const report = std.Io.File.stdout();
    if (std.c.setsid() == -1) {
        report.writeStreamingAll(zio, "error:SetsidFailed\n") catch {};
        std.process.exit(1);
    }
    const log = std.Io.File.stderr();
    const target = std.process.spawn(zio, .{
        .argv = args[1..],
        .stdin = .ignore,
        .stdout = .{ .file = log },
        .stderr = .inherit,
    }) catch |err| {
        var buffer: [max_report_bytes]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, "error:{s}\n", .{@errorName(err)}) catch "error:SpawnFailed\n";
        report.writeStreamingAll(zio, line) catch {};
        std.process.exit(1);
    };
    const pid = target.id orelse {
        report.writeStreamingAll(zio, "error:MissingPid\n") catch {};
        std.process.exit(1);
    };
    var buffer: [max_report_bytes]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "pid:{d}\n", .{pid});
    try report.writeStreamingAll(zio, line);
    // Exit without waiting: the target is reparented and reaped by init.
    std.process.exit(0);
}

pub fn start(alloc: Allocator, options: StartOptions) !Started {
    if (comptime !supported) return error.DetachUnsupported;
    const zio = io_mod.getIo();

    var log_dir = try openLogDir(alloc, options.temp_root);
    defer log_dir.close();
    var name_buffer: [64]u8 = undefined;
    var random_bytes: [8]u8 = undefined;
    zio.random(&random_bytes);
    const name = try std.fmt.bufPrint(&name_buffer, "{d}-{s}.log", .{
        io_mod.milliTimestamp(),
        std.fmt.bytesToHex(random_bytes, .lower),
    });
    const log_file = try log_dir.dir.createFile(zio, name, .{
        .exclusive = true,
        .permissions = io_mod.private_file_permissions,
        .resolve_beneath = true,
    });
    defer log_file.close(zio);
    const dir_path = try io_mod.dirRealpathAlloc(alloc, log_dir.dir, ".");
    defer alloc.free(dir_path);
    const log_path = try std.fs.path.join(alloc, &.{ dir_path, name });
    errdefer alloc.free(log_path);

    const executable = try helperExecutable(alloc);
    defer alloc.free(executable);
    var helper_argv: std.ArrayList([]const u8) = .empty;
    defer helper_argv.deinit(alloc);
    try helper_argv.ensureTotalCapacity(alloc, options.argv.len + 2);
    helper_argv.appendAssumeCapacity(executable);
    helper_argv.appendAssumeCapacity(helper_token);
    helper_argv.appendSliceAssumeCapacity(options.argv);

    var helper = try std.process.spawn(zio, .{
        .argv = helper_argv.items,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .{ .file = log_file },
        .cwd = .{ .path = options.cwd },
        .environ_map = options.environ_map orelse io_mod.environMap(),
    });
    var report: [max_report_bytes]u8 = undefined;
    const report_len = readReport(helper.stdout.?, &report) catch |err| {
        helper.kill(zio);
        return err;
    };
    const term = try helper.wait(zio);
    const pid = try parseReport(report[0..report_len]);
    switch (term) {
        .exited => |code| if (code != 0) return error.DetachedStartFailed,
        else => return error.DetachedStartFailed,
    }
    return .{ .pid = pid, .log_path = log_path };
}

fn readReport(pipe: std.Io.File, buffer: []u8) !usize {
    const zio = io_mod.getIo();
    var len: usize = 0;
    while (len < buffer.len) {
        const read = pipe.readStreaming(zio, &.{buffer[len..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (read == 0) break;
        len += read;
    }
    return len;
}

fn parseReport(report: []const u8) !std.posix.pid_t {
    const line = std.mem.trimEnd(u8, report, "\n");
    if (std.mem.startsWith(u8, line, "pid:")) {
        return std.fmt.parseInt(std.posix.pid_t, line["pid:".len..], 10) catch error.DetachedStartFailed;
    }
    return error.DetachedStartFailed;
}

fn helperExecutable(alloc: Allocator) ![]u8 {
    if (comptime builtin.is_test) {
        const path_z = std.c.getenv("REIRIN_TEST_PRODUCT_EXE") orelse
            return error.TestProductExecutableMissing;
        return alloc.dupe(u8, std.mem.sliceTo(path_z, 0));
    }
    return self_exe.pathForReexec(alloc);
}

fn normalizeTempRootBuf(buf: []u8, raw: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, raw, "/");
    if (trimmed.len == 0) return "/";
    if (comptime builtin.os.tag == .macos) {
        inline for (.{ .{ "/tmp", "/private/tmp" }, .{ "/var", "/private/var" } }) |pair| {
            if (std.mem.eql(u8, trimmed, pair[0])) return pair[1];
            if (std.mem.startsWith(u8, trimmed, pair[0] ++ "/")) {
                return std.fmt.bufPrint(buf, "{s}{s}", .{ pair[1], trimmed[pair[0].len..] }) catch trimmed;
            }
        }
    }
    return trimmed;
}

/// Opens `<temp root>/reirin-detached-<euid>`, created 0700 and verified so a
/// shared temp directory cannot redirect or expose another user's logs.
fn openLogDir(alloc: Allocator, temp_root: ?[]const u8) !io_mod.VerifiedDir {
    const default_root = if (comptime builtin.os.tag == .macos) "/private/tmp" else "/tmp";
    const root = temp_root orelse io_mod.getenv("TMPDIR") orelse default_root;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var parent = try io_mod.openDirAbsoluteNoFollow(normalizeTempRootBuf(&path_buf, root), .{ .iterate = true });
    defer parent.close(io_mod.getIo());
    const name = try std.fmt.allocPrint(alloc, "{s}{d}", .{ log_dir_name_prefix, std.c.geteuid() });
    defer alloc.free(name);
    return io_mod.openOrCreateVerifiedPrivateDirFromDir(parent, name);
}

test "detached report parsing accepts only a pid line" {
    try std.testing.expectEqual(@as(std.posix.pid_t, 4242), try parseReport("pid:4242\n"));
    try std.testing.expectError(error.DetachedStartFailed, parseReport("error:FileNotFound\n"));
    try std.testing.expectError(error.DetachedStartFailed, parseReport(""));
    try std.testing.expectError(error.DetachedStartFailed, parseReport("pid:abc\n"));
}

test "detached process survives its starter, leaves reirin's session, and logs output" {
    try test_tier.requireSlow();
    if (comptime !supported) return test_tier.skip(.platform_unsupported, "detached processes need POSIX spawn");
    if (std.c.getenv("REIRIN_TEST_PRODUCT_EXE") == null) {
        return test_tier.skip(.missing_fixture, "REIRIN_TEST_PRODUCT_EXE is unset");
    }
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    // The target writes its log line, then blocks opening this FIFO until the
    // test opens the read end, so the log is complete once the read returns.
    const fifo = try std.fs.path.joinZ(alloc, &.{ root, "ready" });
    defer alloc.free(fifo);
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(fifo, 0o600));
    const script = try std.fmt.allocPrint(alloc, "printf 'detached-ready\\n'; printf x > '{s}'; exec sleep 30", .{fifo});
    defer alloc.free(script);

    var started = try start(alloc, .{
        .argv = &.{ "/bin/sh", "-c", script },
        .cwd = root,
        .temp_root = root,
    });
    defer started.deinit(alloc);
    defer _ = std.c.kill(started.pid, std.posix.SIG.KILL);

    try std.testing.expect(std.mem.startsWith(u8, started.log_path, root));
    // The starter has already been reaped; the target is alive in its own session.
    try std.testing.expectEqual(@as(c_int, 0), std.c.kill(started.pid, @enumFromInt(0)));
    if (comptime builtin.os.tag == .linux) {
        try std.testing.expect(std.os.linux.getsid(started.pid) != std.os.linux.getsid(0));
    }

    const ready = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), fifo, .{});
    defer ready.close(io_mod.getIo());
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try ready.readStreaming(io_mod.getIo(), &.{&byte}));
    var output: [64]u8 = undefined;
    const written = try std.Io.Dir.cwd().readFile(io_mod.getIo(), started.log_path, &output);
    try std.testing.expectEqualStrings("detached-ready\n", written);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;
