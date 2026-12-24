//! Profile settings hook: configure(.{ .enabled = settings.telemetry.enabled,
//! .content = settings.telemetry.content }); never use project settings for consent.
//! Callers supply configuration without an allocator; records own temporary arenas.
//! Install identity is read under a stable interprocess lock and published only
//! by syncing a private temporary file and atomically replacing the final path.
//! Session attribution is always explicit in Context. Process consent, install
//! identity, exporter and diagnostic overrides are shared; their mutable state
//! is atomic or mutex-protected, never used as an implicit session selector.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const otlp = @import("otlp.zig");
const contexts = @import("context.zig");
const spans = @import("span.zig");
const logs = @import("log.zig");
const metrics = @import("metrics.zig");
const consent = @import("consent.zig");
const sink = @import("sink_local.zig");
const DebugOptions = @import("../app/debug_options.zig").DebugOptions;
pub const Context = contexts.Context;
pub const nextTurnId = contexts.nextTurnId;
pub const nextStepId = contexts.nextStepId;
pub const nextSubagentId = contexts.nextSubagentId;
pub const rootContext = contexts.rootContext;
pub const traceparent = contexts.traceparent;
pub const parseTraceparent = contexts.parseTraceparent;
pub const Level = otlp.Level;
pub const Span = spans.Span;
pub const startSpan = spans.startSpan;
pub const log = logs.log;
pub const event = logs.event;
/// True when the severity passes the common threshold; local output may also filter by scope.
pub const accepts = logs.accepts;
pub const count = metrics.count;
pub const observe = metrics.observe;
pub const configure = consent.configure;
/// True when content attributes are kept; check before serializing large content payloads.
pub const contentEnabled = consent.contentEnabled;
pub const ConsentSettings = consent.Settings;
/// Configured profile consent, independent of the calling session.
pub const settings = consent.settings;
/// True only after the profile has resolved and enabled uploads.
pub const uploadEnabled = consent.uploadEnabled;
pub const ConsentOverride = consent.TestOverride;
pub const overrideConsentForTest = consent.overrideForTest;
/// Resolve before recording or starting background work. Ephemeral runs may
/// upload from memory and honor explicit logs, but never create implicit state.
pub const setEphemeral = consent.setEphemeral;
pub const setLogPath = sink.setLogPath;
pub const logPathOverride = sink.logPathOverride;
pub const currentPath = sink.currentPath;
pub const flush = sink.flush;
pub const max_path_bytes = sink.max_path_bytes;
/// Whether a nonempty `--telemetry-log` destination was supplied.
pub const hasDebugLogPath = sink.hasDebugLogPath;
pub const childLoggingArgs = sink.childLoggingArgs;

/// Install process-wide diagnostic options before dispatch or background work.
/// String options are borrowed and must stay valid until replaced.
pub fn configureDebug(options: DebugOptions) void {
    _ = sink.replaceDebugOptions(options);
}

pub const DebugOverride = struct {
    previous: DebugOptions,

    pub fn restore(self: DebugOverride) void {
        configureDebug(self.previous);
    }
};

/// Temporarily replace process-wide diagnostic options. Keep strings alive and
/// join any test workers before restoring. Nested overrides restore in LIFO order.
pub fn overrideDebugForTest(options: DebugOptions) DebugOverride {
    if (!builtin.is_test) @compileError("telemetry debug overrides are for tests only");
    return .{ .previous = sink.replaceDebugOptions(options) };
}
pub const panicHandler = @import("crash.zig").panicHandler;
pub fn shutdown() void {
    sink.shutdown();
    metrics.flush();
    metrics.deinit();
}
var install_mutex: std.Io.Mutex = .init;
var install_id: ?[32]u8 = null;
var ephemeral_install_id: ?[32]u8 = null;
// Durable identity I/O can emit telemetry recursively on the same thread.
// Only recursive construction is dropped; independent roots wait for the cache.
threadlocal var resource_initializing: bool = false;

/// Uses only ctx.session_id; null omits session.id entirely.
/// Returned attributes and copied identity/session strings belong to allocator.
pub fn resource(allocator: std.mem.Allocator, ctx: Context) !otlp.Resource {
    const session = ctx.session_id;
    const io = io_mod.getIo();
    if (resource_initializing) return error.ResourceInitializing;
    resource_initializing = true;
    defer resource_initializing = false;
    install_mutex.lockUncancelable(io);
    const id = blk: {
        defer install_mutex.unlock(io);
        break :blk try getInstallId(allocator);
    };
    const attrs = try allocator.alloc(otlp.Attribute, if (session == null) 5 else 6);
    errdefer allocator.free(attrs);
    const id_text = try allocator.dupe(u8, &id);
    errdefer allocator.free(id_text);
    @memcpy(attrs[0..5], &[_]otlp.Attribute{
        .{ .key = "service.name", .value = .{ .string = "reirin" } },
        .{ .key = "service.version", .value = .{ .string = @import("build_options").version } },
        .{ .key = "os.type", .value = .{ .string = if (builtin.os.tag == .macos) "darwin" else @tagName(builtin.os.tag) } },
        .{ .key = "host.arch", .value = .{ .string = switch (builtin.cpu.arch) {
            .x86_64 => "amd64",
            .aarch64 => "arm64",
            .arm => "arm32",
            else => @tagName(builtin.cpu.arch),
        } } },
        .{ .key = "reirin.install_id", .value = .{ .string = id_text } },
    });
    if (session) |value| attrs[5] = .{ .key = "session.id", .value = .{ .string = try allocator.dupe(u8, value) } };
    return .{ .attributes = attrs };
}
fn getInstallId(allocator: std.mem.Allocator) ![32]u8 {
    if (consent.isEphemeral()) {
        if (ephemeral_install_id) |id| return id;
        const id = otlp.hexId(16, contexts.randomId(16));
        ephemeral_install_id = id;
        return id;
    }
    if (install_id) |id| return id;
    const home = io_mod.getenv("HOME") orelse io_mod.getenv("USERPROFILE") orelse return error.HomeNotFound;
    const io = io_mod.getIo();
    var home_dir = try std.Io.Dir.openDirAbsolute(io, home, .{ .iterate = true });
    defer home_dir.close(io);
    var profile = try io_mod.openOrCreateVerifiedPrivateDirFromDir(home_dir, ".reirin");
    defer profile.close();
    var dir = try io_mod.openOrCreateVerifiedPrivateDir(&profile, "telemetry");
    defer dir.close();
    // Lock a separate inode that is never replaced, then reread the winner.
    // Malformed files (for example a torn write) are replaced under this lock.
    var lock = try io_mod.acquireTimedAdvisoryLock(&dir, "install_id.lock", 2_000);
    defer lock.release();
    if (try readInstallId(dir.dir)) |id| {
        install_id = id;
        return id;
    }
    const id = otlp.hexId(16, contexts.randomId(16));
    try io_mod.durableReplaceVerified(allocator, &dir, "install_id", &id);
    install_id = id;
    return id;
}

fn readInstallId(dir: std.Io.Dir) !?[32]u8 {
    const io = io_mod.getIo();
    var file = io_mod.openFileNoFollow(dir, "install_id", .{
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.SymLinkLoop, error.IsDir, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if (comptime builtin.os.tag != .windows) {
        if (stat.permissions.toMode() & 0o777 != 0o600) return error.PrivateStatePermissionsUnsupported;
    }
    var bytes: [33]u8 = undefined;
    const n = try file.readPositionalAll(io, &bytes, 0);
    if (n != 32) return null;
    var parsed: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&parsed, bytes[0..32]) catch return null;
    return otlp.hexId(16, parsed);
}

test "telemetry disabled path writes nothing and span end is idempotent" {
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    const path = try std.fs.path.join(std.testing.allocator, &.{ home.home, "disabled.jsonl" });
    defer std.testing.allocator.free(path);
    const debug = overrideDebugForTest(.{ .telemetry_log = path });
    defer debug.restore();
    const consent_scope = overrideConsentForTest(.{ .enabled = false });
    defer consent_scope.restore();
    sink.setEnabled(false);
    defer sink.setEnabled(true);
    var s = startSpan("disabled", .{}, .internal);
    s.attr("answer", @as(u32, 42));
    s.content("secret", "do not persist");
    s.event("disabled", .{});
    s.fail("disabled");
    s.end();
    s.end();
    log(.fatal, "disabled", .{}, "must not be written", .{});
    event(.info, "disabled", "disabled", .{}, "must not be written", .{});
    count("disabled", .{}, 1, .{});
    observe("disabled", .{}, 1, "s", .{});
    try std.testing.expect(!s.active);
    try std.testing.expectEqual(@as(usize, 0), s.attrs.len);
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.statFile(std.testing.io, "disabled.jsonl", .{}));
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.statFile(std.testing.io, ".reirin", .{}));
}

const TestInstallHome = struct {
    home: @import("../shared/test_env.zig").LeaseHome,
    previous_id: ?[32]u8,

    fn install(self: *TestInstallHome) !void {
        try self.home.install(std.testing.allocator);
        errdefer self.home.deinit(std.testing.allocator);
        const io = io_mod.getIo();
        const home_dir = try self.home.tmp.dir.openDir(io, ".", .{ .iterate = true });
        errdefer home_dir.close(io);
        if (comptime builtin.os.tag != .windows) try home_dir.setPermissions(io, io_mod.private_dir_permissions);
        self.home.tmp.dir.close(io);
        self.home.tmp.dir = home_dir;
        install_mutex.lockUncancelable(io);
        defer install_mutex.unlock(io);
        self.previous_id = install_id;
        install_id = null;
    }

    fn resetCache(_: *TestInstallHome) void {
        const io = io_mod.getIo();
        install_mutex.lockUncancelable(io);
        defer install_mutex.unlock(io);
        install_id = null;
    }

    fn openTelemetryDir(self: *TestInstallHome) !io_mod.VerifiedDir {
        var profile = try io_mod.openOrCreateVerifiedPrivateDirFromDir(self.home.tmp.dir, ".reirin");
        defer profile.close();
        return io_mod.openOrCreateVerifiedPrivateDir(&profile, "telemetry");
    }

    fn deinit(self: *TestInstallHome) void {
        const io = io_mod.getIo();
        install_mutex.lockUncancelable(io);
        install_id = self.previous_id;
        install_mutex.unlock(io);
        self.home.deinit(std.testing.allocator);
    }
};

fn testResourceString(value: otlp.Resource, key: []const u8) ?[]const u8 {
    for (value.attributes) |attribute| {
        if (std.mem.eql(u8, attribute.key, key)) return attribute.value.string;
    }
    return null;
}

test "telemetry ephemeral recording and resource encoding create no local state" {
    var home: TestInstallHome = undefined;
    try home.install();
    defer home.deinit();
    const consent_scope = overrideConsentForTest(.{ .enabled = false });
    defer consent_scope.restore();
    const debug = overrideDebugForTest(.{});
    defer debug.restore();
    var previous_path_buffer: [max_path_bytes]u8 = undefined;
    const previous_path = logPathOverride(&previous_path_buffer);
    defer setLogPath(previous_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ home.home.home, "override", "telemetry.jsonl" });
    defer std.testing.allocator.free(path);
    setLogPath("");
    const previous_ephemeral = consent.isEphemeral();
    setEphemeral(true);
    defer setEphemeral(previous_ephemeral);

    log(.info, "ephemeral", .{}, "must remain in memory", .{});
    event(.warn, "ephemeral", "ephemeral", .{}, "must remain in memory", .{});
    var operation = startSpan("ephemeral", .{}, .internal);
    operation.attr("reirin.ephemeral", true);
    operation.end();
    count("ephemeral.counter", .{}, 1, .{});
    observe("ephemeral.duration", .{}, 1, "s", .{});
    defer metrics.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const first = try resource(allocator, .{});
    const second = try resource(allocator, .{});
    try std.testing.expectEqualStrings(testResourceString(first, "reirin.install_id").?, testResourceString(second, "reirin.install_id").?);
    try std.testing.expectEqualStrings(@import("build_options").version, testResourceString(first, "service.version").?);
    configure(.{ .enabled = true });
    try std.testing.expect(uploadEnabled());
    const encoded = try otlp.encodeLogs(allocator, first, &.{.{ .time_unix_nano = 1, .level = .info, .scope = "ephemeral", .body = "memory upload" }});
    try std.testing.expect(std.mem.find(u8, encoded, "memory upload") != null);
    try std.testing.expectError(error.FileNotFound, home.home.tmp.dir.statFile(std.testing.io, ".reirin", .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(std.testing.io, path, .{}));

    // Re-enabling persistence leaves the saved-run mirror unchanged.
    configure(.{ .enabled = false });
    setEphemeral(false);
    setLogPath(path);
    log(.info, "saved", .{}, "saved mirror", .{});
    flush();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(4096));
    try std.testing.expect(std.mem.find(u8, bytes, "saved mirror") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "must remain in memory") == null);
}

test "telemetry ephemeral runs honor explicit process log paths in priority order" {
    var home: TestInstallHome = undefined;
    try home.install();
    defer home.deinit();
    const consent_scope = overrideConsentForTest(.{ .enabled = false });
    defer consent_scope.restore();
    const previous_ephemeral = consent.isEphemeral();
    defer setEphemeral(previous_ephemeral);
    var previous_path_buffer: [max_path_bytes]u8 = undefined;
    const previous_path = logPathOverride(&previous_path_buffer);
    defer setLogPath(previous_path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const override_path = try std.fs.path.join(allocator, &.{ home.home.home, "explicit-override.jsonl" });
    const flag_path = try std.fs.path.join(allocator, &.{ home.home.home, "explicit-flag.jsonl" });
    const debug = overrideDebugForTest(.{ .telemetry_log = flag_path });
    defer debug.restore();
    setEphemeral(true);
    setLogPath(override_path);
    log(.info, "explicit", .{}, "process path override", .{});
    var operation = startSpan("explicit span", .{}, .internal);
    operation.end();
    flush();
    const override_bytes = try home.home.tmp.dir.readFileAlloc(std.testing.io, "explicit-override.jsonl", allocator, .limited(4096));
    try std.testing.expect(std.mem.find(u8, override_bytes, "process path override") != null);
    try std.testing.expect(std.mem.find(u8, override_bytes, "explicit span") != null);
    try std.testing.expectError(error.FileNotFound, home.home.tmp.dir.statFile(std.testing.io, "explicit-flag.jsonl", .{}));

    setLogPath("");
    event(.info, "explicit", "override", .{}, "debug flag path", .{});
    flush();
    const flag_bytes = try home.home.tmp.dir.readFileAlloc(std.testing.io, "explicit-flag.jsonl", allocator, .limited(4096));
    try std.testing.expect(std.mem.find(u8, flag_bytes, "debug flag path") != null);
    _ = try resource(allocator, .{});
    try std.testing.expectError(error.FileNotFound, home.home.tmp.dir.statFile(std.testing.io, ".reirin", .{}));
}

test "telemetry ephemeral runs leave persisted identity logs spool and crashes untouched" {
    var home: TestInstallHome = undefined;
    try home.install();
    defer home.deinit();
    const consent_scope = overrideConsentForTest(.{});
    defer consent_scope.restore();
    const previous_ephemeral = consent.isEphemeral();
    setEphemeral(false);
    defer setEphemeral(previous_ephemeral);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const saved_resource = try resource(allocator, .{});
    const saved_id = testResourceString(saved_resource, "reirin.install_id").?;
    const test_env = @import("../shared/test_env.zig");
    const pending_spool = "{\"resourceLogs\":[{}]}";
    const pending_crash = "{\"t\":123,\"version\":\"1.2.3\",\"message\":\"pending\",\"return_addresses\":[],\"logs\":[]}";
    try test_env.writeTempFile(&home.home.tmp, ".reirin/telemetry/spool/123-logs.json", pending_spool);
    try test_env.writeTempFile(&home.home.tmp, ".reirin/telemetry/crash/123.json", pending_crash);
    try test_env.writeTempFile(&home.home.tmp, ".reirin/logs/telemetry.jsonl", "existing mirror\n");
    setEphemeral(true);
    @import("crash.zig").uploadPendingCrashes();
    const ephemeral_resource = try resource(allocator, .{});
    try std.testing.expect(!std.mem.eql(u8, saved_id, testResourceString(ephemeral_resource, "reirin.install_id").?));
    const io = std.testing.io;
    try std.testing.expectEqualStrings(saved_id, try home.home.tmp.dir.readFileAlloc(io, ".reirin/telemetry/install_id", allocator, .limited(64)));
    try std.testing.expectEqualStrings(pending_spool, try home.home.tmp.dir.readFileAlloc(io, ".reirin/telemetry/spool/123-logs.json", allocator, .limited(4096)));
    try std.testing.expectEqualStrings(pending_crash, try home.home.tmp.dir.readFileAlloc(io, ".reirin/telemetry/crash/123.json", allocator, .limited(4096)));
    try std.testing.expectEqualStrings("existing mirror\n", try home.home.tmp.dir.readFileAlloc(io, ".reirin/logs/telemetry.jsonl", allocator, .limited(4096)));
}

test "telemetry install identity persists privately and reloads" {
    var home: TestInstallHome = undefined;
    try home.install();
    defer home.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const first = try resource(allocator, .{});
    const id = testResourceString(first, "reirin.install_id").?;
    try std.testing.expectEqual(@as(usize, 32), id.len);
    var parsed: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&parsed, id);

    const io = io_mod.getIo();
    var dir = try home.openTelemetryDir();
    defer dir.close();
    var file = try io_mod.openFileNoFollow(dir.dir, "install_id", .{ .follow_symlinks = false });
    defer file.close(io);
    const bytes = try io_mod.readFileToEnd(allocator, &file, 33);
    try std.testing.expectEqualStrings(id, bytes);
    if (comptime builtin.os.tag != .windows) {
        const profile_stat = try home.home.tmp.dir.statFile(io, ".reirin", .{ .follow_symlinks = false });
        const dir_stat = try dir.dir.stat(io);
        const file_stat = try file.stat(io);
        const lock_stat = try dir.dir.statFile(io, "install_id.lock", .{ .follow_symlinks = false });
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), profile_stat.permissions.toMode() & 0o777);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), dir_stat.permissions.toMode() & 0o777);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), file_stat.permissions.toMode() & 0o777);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), lock_stat.permissions.toMode() & 0o777);
    }
    home.resetCache();
    const reloaded = try resource(allocator, .{});
    try std.testing.expectEqualStrings(id, testResourceString(reloaded, "reirin.install_id").?);
    var entries = dir.dir.iterate();
    while (try entries.next(io)) |entry| {
        try std.testing.expect(std.mem.eql(u8, entry.name, "install_id") or std.mem.eql(u8, entry.name, "install_id.lock"));
    }
}

test "telemetry install identity preserves an existing valid winner" {
    var home: TestInstallHome = undefined;
    try home.install();
    defer home.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var dir = try home.openTelemetryDir();
    defer dir.close();
    const winner = "ABCDEF0123456789ABCDEF0123456789";
    try io_mod.durableReplaceVerified(allocator, &dir, "install_id", winner);
    const value = try resource(allocator, .{});
    try std.testing.expectEqualStrings("abcdef0123456789abcdef0123456789", testResourceString(value, "reirin.install_id").?);
    var file = try io_mod.openFileNoFollow(dir.dir, "install_id", .{ .follow_symlinks = false });
    defer file.close(io_mod.getIo());
    const bytes = try io_mod.readFileToEnd(allocator, &file, 33);
    try std.testing.expectEqualStrings(winner, bytes);
}

test "telemetry install identity recovers malformed partial files" {
    var home: TestInstallHome = undefined;
    try home.install();
    defer home.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    // Seed private ancestors and the stable lock inode without durable setup;
    // only the identity recoveries below need to exercise publication syncing.
    const io = std.testing.io;
    try home.home.tmp.dir.createDir(io, ".reirin", io_mod.private_dir_permissions);
    try home.home.tmp.dir.createDir(io, ".reirin/telemetry", io_mod.private_dir_permissions);
    var dir = try home.openTelemetryDir();
    defer dir.close();
    {
        const lock = try dir.dir.createFile(io, "install_id.lock", .{ .permissions = io_mod.private_file_permissions });
        lock.close(io);
    }
    const malformed = [_][]const u8{
        "",
        "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz",
        "0123456789abcdef0123456789abcdef\n",
    };
    for (malformed) |partial| {
        {
            var file = try dir.dir.createFile(io_mod.getIo(), "install_id", .{
                .permissions = io_mod.private_file_permissions,
            });
            defer file.close(io_mod.getIo());
            try file.writeStreamingAll(io_mod.getIo(), partial);
        }
        home.resetCache();
        const recovered = try resource(allocator, .{});
        const id = testResourceString(recovered, "reirin.install_id").?;
        try std.testing.expectEqual(@as(usize, 32), id.len);
        var parsed: [16]u8 = undefined;
        _ = try std.fmt.hexToBytes(&parsed, id);
        {
            var file = try io_mod.openFileNoFollow(dir.dir, "install_id", .{ .follow_symlinks = false });
            defer file.close(io_mod.getIo());
            const bytes = try io_mod.readFileToEnd(allocator, &file, 33);
            try std.testing.expectEqualStrings(id, bytes);
        }
        home.resetCache();
        const reloaded = try resource(allocator, .{});
        try std.testing.expectEqualStrings(id, testResourceString(reloaded, "reirin.install_id").?);
    }
}

test "telemetry resource session uses only the supplied snapshot" {
    var home: TestInstallHome = undefined;
    try home.install();
    defer home.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const captured = try resource(allocator, .{ .session_id = "captured-session" });
    try std.testing.expectEqualStrings(@import("build_options").version, testResourceString(captured, "service.version").?);
    try std.testing.expectEqualStrings("captured-session", testResourceString(captured, "session.id").?);
    const without_session = try resource(allocator, .{});
    try std.testing.expect(testResourceString(without_session, "session.id") == null);
    const other = try resource(allocator, .{ .session_id = "other-session" });
    try std.testing.expectEqualStrings("other-session", testResourceString(other, "session.id").?);
    try std.testing.expectEqualStrings("captured-session", testResourceString(captured, "session.id").?);
}

test "telemetry resource construction drops recursive identity initialization" {
    resource_initializing = true;
    defer resource_initializing = false;
    try std.testing.expectError(error.ResourceInitializing, resource(std.testing.allocator, .{}));
}

test "telemetry concurrent sessions isolate spans logs resources and local paths" {
    var home: TestInstallHome = undefined;
    try home.install();
    defer home.deinit();
    const consent_scope = overrideConsentForTest(.{ .enabled = false });
    defer consent_scope.restore();
    const debug = overrideDebugForTest(.{});
    defer debug.restore();
    const previous_ephemeral = consent.isEphemeral();
    setEphemeral(false);
    defer setEphemeral(previous_ephemeral);
    var previous_path_buffer: [max_path_bytes]u8 = undefined;
    const previous_path = logPathOverride(&previous_path_buffer);
    setLogPath("");
    defer setLogPath(previous_path);
    // Saved sessions own their directory; without it records use the profile log.
    try home.home.tmp.dir.createDirPath(io_mod.getIo(), ".reirin/sessions/concurrent-a");
    try home.home.tmp.dir.createDirPath(io_mod.getIo(), ".reirin/sessions/concurrent-b");

    const Run = struct {
        session_id: []const u8,
        ready: *std.atomic.Value(usize),
        barrier: *std.Io.Event,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.record() catch |err| {
                self.failure = err;
            };
        }

        fn record(self: *@This()) !void {
            var parent = rootContext(nextTurnId());
            parent.session_id = self.session_id;
            var root = startSpan("concurrent root", parent, .internal);
            defer root.end();
            if (self.ready.fetchAdd(1, .acq_rel) + 1 == 2) self.barrier.set(io_mod.getIo());
            try self.barrier.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
            var child = startSpan("concurrent child", root.context(), .internal);
            defer child.end();
            log(.info, "session-test", child.context(), "session log", .{});
            event(.info, "session-test", "session-event", child.context(), "session event", .{});
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            const value = try resource(arena.allocator(), child.context());
            try std.testing.expectEqualStrings(self.session_id, testResourceString(value, "session.id").?);
        }
    };
    var ready: std.atomic.Value(usize) = .init(0);
    var barrier: std.Io.Event = .unset;
    var runs = [_]Run{
        .{ .session_id = "concurrent-a", .ready = &ready, .barrier = &barrier },
        .{ .session_id = "concurrent-b", .ready = &ready, .barrier = &barrier },
    };
    const first = try io_mod.spawnThread(.{}, Run.run, .{&runs[0]});
    var first_joined = false;
    defer if (!first_joined) {
        barrier.set(std.testing.io);
        first.join();
    };
    const second = try io_mod.spawnThread(.{}, Run.run, .{&runs[1]});
    first.join();
    first_joined = true;
    second.join();
    flush();
    for (runs) |run| {
        if (run.failure) |err| return err;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var path_buffer: [max_path_bytes]u8 = undefined;
        const ctx: Context = .{ .session_id = run.session_id };
        const path = currentPath(ctx, &path_buffer).?;
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena.allocator(), .limited(16 * 1024));
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        var records: usize = 0;
        while (lines.next()) |line| {
            const parsed = try std.json.parseFromSlice(std.json.Value, arena.allocator(), line, .{});
            const attrs = parsed.value.object.get("attrs").?.object;
            try std.testing.expectEqualStrings(run.session_id, attrs.get("session.id").?.string);
            records += 1;
        }
        try std.testing.expectEqual(@as(usize, 4), records);
    }
    log(.info, "session-test", .{}, "process log", .{});
    var path_buffer: [max_path_bytes]u8 = undefined;
    try std.testing.expect(currentPath(.{}, &path_buffer) == null);
    try std.testing.expectError(error.FileNotFound, home.home.tmp.dir.statFile(std.testing.io, ".reirin/logs", .{}));
}
