//! Terminal tape writer and replay reader.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const test_env = @import("../shared/test_env.zig");
const DebugOptions = @import("../app/debug_options.zig").DebugOptions;

const Allocator = std.mem.Allocator;
const testing = std.testing;

pub const magic = "FXTP\x01";

pub const Kind = enum(u8) {
    stdout = 1,
    stdin = 2,
    resize = 3,
    sigint = 4,
    marker = 5,
    _,
};

const State = struct {
    enabled: bool = false,
    failed: bool = false,
    record_stdin: bool = false,
    show_inline_notice: bool = false,
    file: ?std.Io.File = null,
    path: ?[]u8 = null,
    path_alloc: ?Allocator = null,
    last_ms: i64 = 0,
};

var state_mutex: std.Io.Mutex = .init;
var state: State = .{};

const StartupDestination = union(enum) {
    inactive,
    automatic,
    explicit: []const u8,
};

const StartupPolicy = struct {
    destination: StartupDestination,
    record_stdin: bool,
    strict_start: bool,
    show_inline_notice: bool,
};

fn resolve_startup_policy(options: DebugOptions) StartupPolicy {
    const destination: StartupDestination = if (options.record) |path|
        .{ .explicit = path }
    else if (options.debug_record)
        .automatic
    else
        .inactive;
    const active = switch (destination) {
        .inactive => false,
        .automatic, .explicit => true,
    };
    return .{
        .destination = destination,
        .record_stdin = active and options.record_input,
        .strict_start = options.debug_record,
        .show_inline_notice = active and !options.debug_record_silent_banner,
    };
}

fn nowMs() i64 {
    return io_mod.milliTimestamp();
}

const CaptureStatus = union(enum) {
    inactive,
    active: struct {
        path: []u8,
        show_inline_notice: bool,
    },
    failed,

    pub fn deinit(self: *CaptureStatus, alloc: Allocator) void {
        switch (self.*) {
            .active => |active| mem_utils.free(alloc, active.path),
            .inactive, .failed => {},
        }
        self.* = undefined;
    }
};

pub fn configureFromOptions(
    alloc: Allocator,
    initial_cols: u16,
    initial_rows: u16,
    reirin_version: []const u8,
    options: DebugOptions,
) !void {
    const policy = resolve_startup_policy(options);
    switch (policy.destination) {
        .inactive => return,
        .automatic => try configureAutomatic(
            alloc,
            initial_cols,
            initial_rows,
            reirin_version,
            policy.show_inline_notice,
        ),
        .explicit => |path| configureWithOptions(
            alloc,
            path,
            initial_cols,
            initial_rows,
            reirin_version,
            false,
            false,
            policy.show_inline_notice,
        ) catch |err| {
            if (policy.strict_start) return err;
            telemetry.log(.err, "record", .{}, "capture initialization failed err={s}", .{@errorName(err)});
            return;
        },
    }

    if (policy.record_stdin) {
        const zio = io_mod.getIo();
        state_mutex.lockUncancelable(zio);
        defer state_mutex.unlock(zio);
        state.record_stdin = true;
    }
}

fn configureAutomatic(
    alloc: Allocator,
    initial_cols: u16,
    initial_rows: u16,
    reirin_version: []const u8,
    show_inline_notice: bool,
) !void {
    const home = if (io_mod.getenv("HOME")) |value| blk: {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        break :blk if (trimmed.len > 0) trimmed else null;
    } else null;
    const root = if (home) |value|
        try profile_paths.recordingsDir(alloc, value)
    else
        try std.fs.path.join(alloc, &.{ io_mod.getenv("TMPDIR") orelse "/tmp", "reirin-recordings" });
    defer mem_utils.free(alloc, root);
    try io_mod.makeDirRecursive(root);

    var attempts: u8 = 0;
    while (attempts < 8) : (attempts += 1) {
        var random_bytes: [6]u8 = undefined;
        io_mod.getIo().random(&random_bytes);
        const random_hex = std.fmt.bytesToHex(random_bytes, .lower);
        const path = try std.fmt.allocPrint(alloc, "{s}/reirin-record-{d}-{s}.reirintape", .{ root, nowMs(), random_hex });
        defer mem_utils.free(alloc, path);

        configureWithOptions(alloc, path, initial_cols, initial_rows, reirin_version, true, true, show_inline_notice) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return;
    }
    return error.PathAlreadyExists;
}

fn configureWithOptions(
    alloc: Allocator,
    path: []const u8,
    initial_cols: u16,
    initial_rows: u16,
    reirin_version: []const u8,
    exclusive: bool,
    private: bool,
    show_inline_notice: bool,
) !void {
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    if (state.enabled) return;

    try ensureParentDir(path);

    const file = try openTape(path, exclusive, private);
    errdefer file.close(zio);

    const owned_path = try mem_utils.dupe(alloc, path);
    errdefer mem_utils.free(alloc, owned_path);

    const header = buildHeader(initial_cols, initial_rows, reirin_version);
    try file.writeStreamingAll(zio, &header.fixed);
    if (header.version_tail.len > 0) {
        try file.writeStreamingAll(zio, header.version_tail);
    }

    const now = nowMs();
    state = .{
        .enabled = true,
        .show_inline_notice = show_inline_notice,
        .file = file,
        .path = owned_path,
        .path_alloc = alloc,
        .last_ms = now,
    };
}

fn openTape(path: []const u8, exclusive: bool, private: bool) !std.Io.File {
    const zio = io_mod.getIo();
    if (std.fs.path.isAbsolute(path)) {
        if (private) {
            return std.Io.Dir.createFileAbsolute(zio, path, .{
                .truncate = !exclusive,
                .exclusive = exclusive,
                .permissions = io_mod.private_file_permissions,
            });
        }
        return std.Io.Dir.createFileAbsolute(zio, path, .{ .truncate = !exclusive, .exclusive = exclusive });
    }
    if (private) {
        return std.Io.Dir.cwd().createFile(zio, path, .{
            .truncate = !exclusive,
            .exclusive = exclusive,
            .permissions = io_mod.private_file_permissions,
        });
    }
    return std.Io.Dir.cwd().createFile(zio, path, .{ .truncate = !exclusive, .exclusive = exclusive });
}

const Header = struct {
    fixed: [header_len]u8,
    version_tail: []const u8,
};

fn buildHeader(initial_cols: u16, initial_rows: u16, reirin_version: []const u8) Header {
    var header: Header = .{
        .fixed = undefined,
        .version_tail = reirin_version,
    };
    @memcpy(header.fixed[0..magic.len], magic);
    var idx: usize = magic.len;
    std.mem.writeInt(u16, header.fixed[idx..][0..2], initial_cols, .little);
    idx += 2;
    std.mem.writeInt(u16, header.fixed[idx..][0..2], initial_rows, .little);
    idx += 2;
    std.mem.writeInt(i64, header.fixed[idx..][0..8], nowMs(), .little);
    idx += 8;
    header.fixed[idx] = @intCast(@min(reirin_version.len, @as(usize, 255)));
    return header;
}

fn writeFrame(kind: Kind, payload: []const u8) void {
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    writeFrameLocked(zio, kind, payload);
}

fn writeFrameLocked(zio: std.Io, kind: Kind, payload: []const u8) void {
    if (!state.enabled) return;
    const file = state.file.?;

    const now = nowMs();
    const delta: i32 = @intCast(std.math.clamp(now - state.last_ms, 0, std.math.maxInt(i32)));
    state.last_ms = now;

    var header: [9]u8 = undefined;
    std.mem.writeInt(i32, header[0..4], delta, .little);
    header[4] = @intFromEnum(kind);
    const len: u32 = @intCast(@min(payload.len, std.math.maxInt(u32)));
    std.mem.writeInt(u32, header[5..9], len, .little);

    file.writeStreamingAll(zio, &header) catch |err| {
        telemetry.log(.err, "record", .{}, "capture frame header write failed err={s}", .{@errorName(err)});
        stopCaptureLocked(zio, true);
        return;
    };
    if (len > 0) {
        file.writeStreamingAll(zio, payload[0..len]) catch |err| {
            telemetry.log(.err, "record", .{}, "capture frame payload write failed err={s}", .{@errorName(err)});
            stopCaptureLocked(zio, true);
            return;
        };
    }
}

pub fn recordStdout(bytes: []const u8) void {
    if (bytes.len == 0) return;
    writeFrame(.stdout, bytes);
}

pub fn recordStdin(bytes: []const u8) void {
    if (bytes.len == 0) return;

    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    if (!state.record_stdin) return;
    writeFrameLocked(zio, .stdin, bytes);
}

pub fn recordResize(cols: u16, rows: u16) void {
    var payload: [4]u8 = undefined;
    std.mem.writeInt(u16, payload[0..2], cols, .little);
    std.mem.writeInt(u16, payload[2..4], rows, .little);
    writeFrame(.resize, &payload);
}

pub fn recordMarker(label: []const u8) void {
    writeFrame(.marker, label);
}

pub fn shutdown() void {
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    stopCaptureLocked(zio, false);
}

pub fn captureStatus(alloc: Allocator) !CaptureStatus {
    const zio = io_mod.getIo();
    state_mutex.lockUncancelable(zio);
    defer state_mutex.unlock(zio);

    if (state.enabled) {
        return .{ .active = .{
            .path = try mem_utils.dupe(alloc, state.path.?),
            .show_inline_notice = state.show_inline_notice,
        } };
    }
    return if (state.failed) .failed else .inactive;
}

fn stopCaptureLocked(zio: std.Io, failed: bool) void {
    if (failed) telemetry.log(.err, "record", .{}, "capture stopped after a frame write failure", .{});
    if (state.file) |*file| file.close(zio);
    if (state.path) |path| state.path_alloc.?.free(path);
    state = .{ .failed = failed };
}

fn ensureParentDir(path: []const u8) !void {
    const parent = std.fs.path.dirname(path) orelse return;
    if (parent.len == 0) return;
    try io_mod.makeDirRecursive(parent);
}

pub const ReplayHeader = struct {
    cols: u16,
    rows: u16,
    epoch_ms: i64,
    version: []const u8,
};

pub const ReplayFrame = struct {
    delta_ms: i32,
    kind: Kind,
    payload: []const u8,
};

pub const Parser = struct {
    bytes: []const u8,
    pos: usize = 0,
    header: ReplayHeader,

    pub fn init(bytes: []const u8) !Parser {
        if (bytes.len < header_len) return error.TapeTooShort;
        if (!std.mem.eql(u8, bytes[0..magic.len], magic)) return error.BadTapeMagic;

        var idx: usize = magic.len;
        const cols = std.mem.readInt(u16, bytes[idx..][0..2], .little);
        idx += 2;
        const rows = std.mem.readInt(u16, bytes[idx..][0..2], .little);
        idx += 2;
        const epoch_ms = std.mem.readInt(i64, bytes[idx..][0..8], .little);
        idx += 8;
        const version_len = bytes[idx];
        idx += 1;
        if (idx + version_len > bytes.len) return error.TruncatedVersion;
        const version = bytes[idx .. idx + version_len];
        idx += version_len;

        return .{
            .bytes = bytes,
            .pos = idx,
            .header = .{
                .cols = cols,
                .rows = rows,
                .epoch_ms = epoch_ms,
                .version = version,
            },
        };
    }

    pub fn next(self: *Parser) !?ReplayFrame {
        if (self.pos >= self.bytes.len) return null;
        if (self.pos + 9 > self.bytes.len) return error.TruncatedFrameHeader;

        const delta_ms = std.mem.readInt(i32, self.bytes[self.pos..][0..4], .little);
        const kind_raw = self.bytes[self.pos + 4];
        const payload_len = std.mem.readInt(u32, self.bytes[self.pos + 5 ..][0..4], .little);
        const start = self.pos + 9;
        const end = start + payload_len;
        if (end > self.bytes.len) return error.TruncatedFramePayload;

        self.pos = end;
        return .{
            .delta_ms = delta_ms,
            .kind = @enumFromInt(kind_raw),
            .payload = self.bytes[start..end],
        };
    }
};

const header_len = magic.len + 2 + 2 + 8 + 1;

var test_empty_env: std.process.Environ.Map = std.process.Environ.Map.init(std.heap.c_allocator);

fn resetEnvForTest() void {
    io_mod.setEnvironMap(&test_empty_env);
}

fn appendHeader(out: *std.ArrayList(u8), alloc: Allocator, cols: u16, rows: u16, epoch_ms: i64, version: []const u8) !void {
    try out.appendSlice(alloc, magic);
    var fixed: [2 + 2 + 8 + 1]u8 = undefined;
    std.mem.writeInt(u16, fixed[0..2], cols, .little);
    std.mem.writeInt(u16, fixed[2..4], rows, .little);
    std.mem.writeInt(i64, fixed[4..12], epoch_ms, .little);
    fixed[12] = @intCast(@min(version.len, @as(usize, 255)));
    try out.appendSlice(alloc, &fixed);
    try out.appendSlice(alloc, version);
}

fn appendFrame(out: *std.ArrayList(u8), alloc: Allocator, delta_ms: i32, kind: u8, payload: []const u8) !void {
    var fixed: [9]u8 = undefined;
    std.mem.writeInt(i32, fixed[0..4], delta_ms, .little);
    fixed[4] = kind;
    std.mem.writeInt(u32, fixed[5..9], @intCast(payload.len), .little);
    try out.appendSlice(alloc, &fixed);
    try out.appendSlice(alloc, payload);
}

fn expectNoFrame(bytes: []const u8) !void {
    var parser = try Parser.init(bytes);
    try testing.expect((try parser.next()) == null);
}

fn configure(alloc: Allocator, path: []const u8, initial_cols: u16, initial_rows: u16, reirin_version: []const u8) !void {
    try configureWithOptions(alloc, path, initial_cols, initial_rows, reirin_version, false, false, true);
}

test "writer helper frames parse back through Parser" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_env.dirJoinPath(alloc, tmp.dir, "frames.reirintape");
    defer alloc.free(path);

    shutdown();
    defer shutdown();
    try configure(alloc, path, 80, 24, "vtest");
    recordStdout("hello\n");
    recordResize(60, 20);
    writeFrame(.sigint, "");
    recordMarker("");
    recordMarker("after-resize");
    recordStdout("world");
    shutdown();

    const bytes = try test_env.readAbsoluteFile(alloc, path, 1024 * 1024);
    defer alloc.free(bytes);

    var parser = try Parser.init(bytes);
    try testing.expectEqual(@as(u16, 80), parser.header.cols);
    try testing.expectEqual(@as(u16, 24), parser.header.rows);
    try testing.expectEqualStrings("vtest", parser.header.version);

    const f1 = (try parser.next()).?;
    try testing.expectEqual(Kind.stdout, f1.kind);
    try testing.expectEqualStrings("hello\n", f1.payload);

    const f2 = (try parser.next()).?;
    try testing.expectEqual(Kind.resize, f2.kind);
    try testing.expectEqual(@as(usize, 4), f2.payload.len);
    try testing.expectEqual(@as(u16, 60), std.mem.readInt(u16, f2.payload[0..2], .little));
    try testing.expectEqual(@as(u16, 20), std.mem.readInt(u16, f2.payload[2..4], .little));

    const f3 = (try parser.next()).?;
    try testing.expectEqual(Kind.sigint, f3.kind);
    try testing.expectEqual(@as(usize, 0), f3.payload.len);

    const f4 = (try parser.next()).?;
    try testing.expectEqual(Kind.marker, f4.kind);
    try testing.expectEqual(@as(usize, 0), f4.payload.len);

    const f5 = (try parser.next()).?;
    try testing.expectEqual(Kind.marker, f5.kind);
    try testing.expectEqualStrings("after-resize", f5.payload);

    const f6 = (try parser.next()).?;
    try testing.expectEqual(Kind.stdout, f6.kind);
    try testing.expectEqualStrings("world", f6.payload);

    try testing.expect((try parser.next()) == null);
}

test "Parser.init rejects bad magic short tapes and truncated versions" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);
    try appendHeader(&bytes, testing.allocator, 80, 24, 123, "ab");
    bytes.items[header_len - 1] = 3;
    const garbage = "NOTA\x01" ++ [_]u8{0} ** 32;
    const cases = [_]struct { input: []const u8, expected: anyerror }{
        .{ .input = garbage, .expected = error.BadTapeMagic },
        .{ .input = magic[0 .. magic.len - 1], .expected = error.TapeTooShort },
        .{ .input = bytes.items, .expected = error.TruncatedVersion },
    };
    for (cases) |case| try testing.expectError(case.expected, Parser.init(case.input));
}

test "Parser.next rejects truncated frame headers and payloads" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);

    try appendHeader(&bytes, testing.allocator, 80, 24, 123, "");
    try bytes.appendSlice(testing.allocator, &.{ 1, 2, 3 });
    var short_header = try Parser.init(bytes.items);
    try testing.expectError(error.TruncatedFrameHeader, short_header.next());

    bytes.clearRetainingCapacity();
    try appendHeader(&bytes, testing.allocator, 80, 24, 123, "");
    var frame_header: [9]u8 = undefined;
    std.mem.writeInt(i32, frame_header[0..4], 0, .little);
    frame_header[4] = @intFromEnum(Kind.stdout);
    std.mem.writeInt(u32, frame_header[5..9], 5, .little);
    try bytes.appendSlice(testing.allocator, &frame_header);
    try bytes.appendSlice(testing.allocator, "ab");
    var short_payload = try Parser.init(bytes.items);
    try testing.expectError(error.TruncatedFramePayload, short_payload.next());
}

test "Parser.next accepts unknown kind bytes and malformed kind-specific payload lengths" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(testing.allocator);

    try appendHeader(&bytes, testing.allocator, 80, 24, 123, "");
    try appendFrame(&bytes, testing.allocator, 7, 200, "x");
    try appendFrame(&bytes, testing.allocator, 0, @intFromEnum(Kind.resize), "x");

    var parser = try Parser.init(bytes.items);
    const unknown = (try parser.next()).?;
    try testing.expectEqual(@as(u8, 200), @intFromEnum(unknown.kind));
    try testing.expectEqual(@as(i32, 7), unknown.delta_ms);
    try testing.expectEqualStrings("x", unknown.payload);
    const resize = (try parser.next()).?;
    try testing.expectEqual(Kind.resize, resize.kind);
    try testing.expectEqualStrings("x", resize.payload);
    try testing.expect((try parser.next()) == null);
}

test "debug recording request creates a private tape under home" {
    const alloc = testing.allocator;
    resetEnvForTest();
    defer resetEnvForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);

    shutdown();
    defer shutdown();
    io_mod.setEnvironMap(&env);
    try configureFromOptions(alloc, 80, 24, "vtest", .{ .debug_record = true });

    var status = try captureStatus(alloc);
    defer status.deinit(alloc);
    switch (status) {
        .active => |active| {
            const expected_dir = try profile_paths.recordingsDir(alloc, home);
            defer alloc.free(expected_dir);
            try testing.expect(std.mem.startsWith(u8, active.path, expected_dir));
            const file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), active.path, .{});
            defer file.close(io_mod.getIo());
            if (@import("builtin").os.tag != .windows) {
                const stat = try file.stat(io_mod.getIo());
                try testing.expectEqual(@as(std.posix.mode_t, 0), stat.permissions.toMode() & 0o077);
            }
        },
        else => return error.TestExpectedActiveRecording,
    }
}

test "startup policy resolves typed recording switches without effects" {
    const ExpectedDestination = enum { inactive, automatic, explicit };
    const cases = [_]struct {
        input: DebugOptions,
        destination: ExpectedDestination,
        explicit_path: ?[]const u8 = null,
        record_stdin: bool = false,
        strict_start: bool = false,
        show_inline_notice: bool = false,
    }{
        .{
            .input = .{},
            .destination = .inactive,
        },
        .{
            .input = .{ .debug_record = true },
            .destination = .automatic,
            .strict_start = true,
            .show_inline_notice = true,
        },
        .{
            .input = .{ .record_input = true },
            .destination = .inactive,
        },
        .{
            .input = .{
                .record = "/tmp/recording.reirintape",
                .record_input = true,
                .debug_record_silent_banner = true,
            },
            .destination = .explicit,
            .explicit_path = "/tmp/recording.reirintape",
            .record_stdin = true,
        },
        .{
            .input = .{
                .debug_record = true,
                .record = "/tmp/explicit.reirintape",
            },
            .destination = .explicit,
            .explicit_path = "/tmp/explicit.reirintape",
            .strict_start = true,
            .show_inline_notice = true,
        },
        .{
            .input = .{ .record = "/tmp/no-input.reirintape" },
            .destination = .explicit,
            .explicit_path = "/tmp/no-input.reirintape",
            .show_inline_notice = true,
        },
    };

    for (cases) |case| {
        const policy = resolve_startup_policy(case.input);
        try testing.expectEqual(case.record_stdin, policy.record_stdin);
        try testing.expectEqual(case.strict_start, policy.strict_start);
        try testing.expectEqual(case.show_inline_notice, policy.show_inline_notice);
        switch (policy.destination) {
            .inactive => try testing.expectEqual(ExpectedDestination.inactive, case.destination),
            .automatic => try testing.expectEqual(ExpectedDestination.automatic, case.destination),
            .explicit => |path| {
                try testing.expectEqual(ExpectedDestination.explicit, case.destination);
                try testing.expectEqualStrings(case.explicit_path.?, path);
            },
        }
    }
}

test "debug recording request uses the temporary fallback when HOME is empty" {
    const alloc = testing.allocator;
    resetEnvForTest();
    defer resetEnvForTest();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const temporary_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temporary_root);
    const recordings = try std.fs.path.join(alloc, &.{ temporary_root, "reirin-recordings" });
    defer alloc.free(recordings);

    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", "");
    try env.put("TMPDIR", temporary_root);

    shutdown();
    defer shutdown();
    io_mod.setEnvironMap(&env);
    try configureFromOptions(alloc, 80, 24, "vtest", .{ .debug_record = true });

    var status = try captureStatus(alloc);
    defer status.deinit(alloc);
    switch (status) {
        .active => |active| {
            try testing.expectEqualStrings(recordings, std.fs.path.dirname(active.path).?);
            shutdown();
            const file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), active.path, .{});
            file.close(io_mod.getIo());
        },
        else => return error.TestExpectedActiveRecording,
    }
}

test "configure records stdin only when requested" {
    const alloc = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    for ([_]bool{ true, false }, 0..) |record_input, idx| {
        const name = try std.fmt.allocPrint(alloc, "stdin-{d}.reirintape", .{idx});
        defer alloc.free(name);
        const path = try test_env.dirJoinPath(alloc, tmp.dir, name);
        defer alloc.free(path);

        shutdown();
        try configureFromOptions(alloc, 80, 24, "v", .{ .record = path, .record_input = record_input });
        recordStdin("typed");
        shutdown();

        const bytes = try test_env.readAbsoluteFile(alloc, path, 1024 * 1024);
        defer alloc.free(bytes);
        if (!record_input) {
            try expectNoFrame(bytes);
            continue;
        }
        var parser = try Parser.init(bytes);
        const frame = (try parser.next()).?;
        try testing.expectEqual(Kind.stdin, frame.kind);
        try testing.expectEqualStrings("typed", frame.payload);
        try testing.expect((try parser.next()) == null);
    }
}

test "configure is idempotent while enabled and shutdown is idempotent" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const first = try test_env.dirJoinPath(alloc, tmp.dir, "first.reirintape");
    defer alloc.free(first);
    const second = try test_env.dirJoinPath(alloc, tmp.dir, "second.reirintape");
    defer alloc.free(second);

    shutdown();
    try configure(alloc, first, 80, 24, "v");
    try configure(alloc, second, 10, 5, "ignored");
    recordStdout("only-first");
    shutdown();
    shutdown();

    const first_bytes = try test_env.readAbsoluteFile(alloc, first, 1024 * 1024);
    defer alloc.free(first_bytes);
    var parser = try Parser.init(first_bytes);
    const frame = (try parser.next()).?;
    try testing.expectEqual(Kind.stdout, frame.kind);
    try testing.expectEqualStrings("only-first", frame.payload);

    try testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(io_mod.getIo(), second, .{}));
}

test "long versions keep the full written tail while declaring length 255" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try test_env.dirJoinPath(alloc, tmp.dir, "long-version.reirintape");
    defer alloc.free(path);

    var version: [300]u8 = undefined;
    @memset(&version, 'v');

    shutdown();
    defer shutdown();
    try configure(alloc, path, 80, 24, &version);
    shutdown();

    const bytes = try test_env.readAbsoluteFile(alloc, path, 1024 * 1024);
    defer alloc.free(bytes);

    try testing.expectEqual(@as(u8, 255), bytes[header_len - 1]);
    try testing.expectEqual(@as(usize, header_len + version.len), bytes.len);
    try testing.expectEqualSlices(u8, &version, bytes[header_len..][0..version.len]);

    const parser = try Parser.init(bytes);
    try testing.expectEqual(@as(usize, 255), parser.header.version.len);
}
