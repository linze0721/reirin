//! Panic persistence bypasses std.Io, allocators, and telemetry locks. The native
//! build omits frame pointers and unwind tables, so only the panic's supplied
//! return address is reliably available; no allocating debug-info unwind runs.
//! Windows files inherit the profile's user ACL (as with other private state).
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const sink = @import("sink_local.zig");
const otlp = @import("otlp.zig");
const consent = @import("consent.zig");
const build_options = @import("build_options");
const max_crash_bytes = 4 * 1024 * 1024;
const message_bytes = 64 * 1024;
var panicking = std.atomic.Value(bool).init(false);
const NativeHandle = if (builtin.os.tag == .windows) std.os.windows.HANDLE else std.posix.fd_t;

/// Install with `pub const panic = std.debug.FullPanic(telemetry.panicHandler)`.
/// No heap allocation, stack unwinder, telemetry mutex, or background worker is
/// used before handing control to the standard panic implementation.
pub fn panicHandler(message: []const u8, first_trace_address: ?usize) noreturn {
    if (panicking.cmpxchgStrong(false, true, .acq_rel, .monotonic) == null) {
        if (comptime builtin.cpu.arch != .wasm32 and builtin.cpu.arch != .wasm64) {
            persistCrash(message, first_trace_address orelse @returnAddress()) catch {};
        }
    }
    std.debug.defaultPanic(message, first_trace_address);
}

fn persistCrash(message: []const u8, address: usize) !void {
    if (consent.isEphemeral()) return;
    const home = io_mod.getenv("HOME") orelse io_mod.getenv("USERPROFILE") orelse return error.NoHomeDirectory;
    const timestamp = rawTimestamp();
    var lines: [64][]const u8 = undefined;
    const count = sink.recentLines(&lines);
    try persistCrashAt(home, timestamp, message, address, lines[0..count]);
}

fn persistCrashAt(home: []const u8, timestamp: u64, message: []const u8, address: usize, lines: []const []const u8) !void {
    if (consent.isEphemeral()) return;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buffer, "{s}/.reirin/telemetry/crash/{d}.json", .{ home, timestamp });
    const handle = try rawCreateCrash(home, path);
    defer rawClose(handle);
    var buffer: [4096]u8 = undefined;
    var out: RawWriter = .{ .handle = handle, .interface = .{ .vtable = &.{ .drain = RawWriter.drain }, .buffer = &buffer } };
    try writeCrash(&out.interface, timestamp, message, address, lines);
    try out.interface.flush();
    rawSync(handle);
}

fn writeCrash(writer: *std.Io.Writer, timestamp: u64, message: []const u8, address: usize, lines: []const []const u8) !void {
    // Use the shared exact secret matcher, with bounded stack storage and no
    // redaction logging (which could recurse into the mutex that just panicked).
    var masked_buffer: [message_bytes]u8 = undefined;
    var masked: std.Io.Writer = .fixed(masked_buffer[0 .. masked_buffer.len - 3]);
    var truncated = false;
    const source = if (std.unicode.utf8ValidateSlice(message)) message else "[non-UTF-8 panic message]";
    text_utils.maskSecretsToWriter(&masked, source) catch {
        truncated = true;
    };
    var safe: []const u8 = masked.buffered();
    if (truncated) {
        // A partial UTF-8 character may be the last byte accepted by the writer.
        while (safe.len > 0 and !std.unicode.utf8ValidateSlice(safe)) safe = safe[0 .. safe.len - 1];
        @memcpy(masked_buffer[safe.len..][0..3], "...");
        safe = masked_buffer[0 .. safe.len + 3];
    }
    try writer.print("{{\"t\":{d},\"message\":", .{timestamp});
    try std.json.Stringify.encodeJsonString(safe, .{}, writer);
    try writer.writeAll(",\"version\":");
    try std.json.Stringify.encodeJsonString(build_options.version, .{}, writer);
    try writer.print(",\"return_addresses\":[\"0x{x}\"],\"message_truncated\":{s},\"logs\":[", .{ address, if (truncated) "true" else "false" });
    for (lines, 0..) |line, index| {
        if (index != 0) try writer.writeByte(',');
        try std.json.Stringify.encodeJsonString(line, .{}, writer);
    }
    try writer.writeAll("]}\n");
}

const RawWriter = struct {
    handle: NativeHandle,
    interface: std.Io.Writer,

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *RawWriter = @alignCast(@fieldParentPtr("interface", writer));
        try rawWriteAll(self.handle, writer.buffered());
        writer.end = 0;
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try rawWriteAll(self.handle, bytes);
            consumed += bytes.len;
        }
        for (0..splat) |_| {
            const bytes = data[data.len - 1];
            try rawWriteAll(self.handle, bytes);
            consumed += bytes.len;
        }
        return consumed;
    }
};

fn rawWriteAll(handle: NativeHandle, bytes: []const u8) std.Io.Writer.Error!void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        if (comptime builtin.os.tag == .windows) {
            var written: u32 = 0;
            const len: u32 = @intCast(@min(bytes.len - offset, std.math.maxInt(u32)));
            if (windows.WriteFile(handle, bytes[offset..].ptr, len, &written, null) == 0 or written == 0) return error.WriteFailed;
            offset += written;
        } else {
            const result = std.posix.system.write(handle, bytes[offset..].ptr, bytes.len - offset);
            switch (std.posix.errno(result)) {
                .SUCCESS => {
                    if (result == 0) return error.WriteFailed;
                    offset += @intCast(result);
                },
                .INTR => continue,
                else => return error.WriteFailed,
            }
        }
    }
}

fn rawClose(handle: NativeHandle) void {
    if (comptime builtin.os.tag == .windows) {
        _ = windows.CloseHandle(handle);
    } else {
        _ = std.posix.system.close(handle);
    }
}

fn rawSync(handle: NativeHandle) void {
    if (comptime builtin.os.tag == .windows) {
        _ = windows.FlushFileBuffers(handle);
    } else {
        _ = std.posix.system.fsync(handle);
    }
}

fn rawTimestamp() u64 {
    if (comptime builtin.os.tag == .windows) {
        var time: windows.FileTime = undefined;
        windows.GetSystemTimeAsFileTime(&time);
        const ticks = (@as(u64, time.high) << 32) | time.low;
        return (ticks -| 116_444_736_000_000_000) / 10_000;
    } else {
        var time: std.posix.system.timespec = undefined;
        const result = std.posix.system.clock_gettime(.REALTIME, &time);
        if (std.posix.errno(result) != .SUCCESS or time.sec < 0) return 0;
        return @as(u64, @intCast(time.sec)) *| 1000 +| @as(u64, @intCast(@max(0, time.nsec))) / 1_000_000;
    }
}

fn rawCreateCrash(home: []const u8, path: [:0]const u8) !NativeHandle {
    if (comptime builtin.os.tag == .windows) {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        inline for (.{ ".reirin", ".reirin/telemetry", ".reirin/telemetry/crash" }) |suffix| {
            const dir = try std.fmt.bufPrint(&buffer, "{s}/{s}", .{ home, suffix });
            var directory_buffer: [std.Io.Dir.max_path_bytes]u16 = undefined;
            const directory = try windows.widePath(&directory_buffer, dir);
            if (windows.CreateDirectoryW(directory, null) == 0 and std.os.windows.GetLastError() != .ALREADY_EXISTS) return error.CreateCrashDirectoryFailed;
        }
        var filename_buffer: [std.Io.Dir.max_path_bytes]u16 = undefined;
        const filename = try windows.widePath(&filename_buffer, path);
        const handle = windows.CreateFileW(filename, 0x40000000, 0, null, 1, 0x80 | 0x00200000, null);
        if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.CreateCrashFileFailed;
        return handle;
    } else {
        const home_dir = try rawOpenAt(std.posix.AT.FDCWD, home, .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0);
        defer rawClose(home_dir);
        const profile_dir = try rawPrivateDirectory(home_dir, ".reirin");
        defer rawClose(profile_dir);
        const telemetry_dir = try rawPrivateDirectory(profile_dir, "telemetry");
        defer rawClose(telemetry_dir);
        const crash_dir = try rawPrivateDirectory(telemetry_dir, "crash");
        defer rawClose(crash_dir);
        const name = std.fs.path.basename(path);
        return rawOpenAt(crash_dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true, .NOFOLLOW = true }, 0o600);
    }
}

fn rawPrivateDirectory(parent: NativeHandle, name: [:0]const u8) !NativeHandle {
    const result = std.posix.system.mkdirat(parent, name, 0o700);
    switch (std.posix.errno(result)) {
        .SUCCESS, .EXIST => {},
        else => return error.CreateCrashDirectoryFailed,
    }
    const handle = try rawOpenAt(parent, name, .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0);
    errdefer rawClose(handle);
    if (std.posix.errno(std.posix.system.fchmod(handle, 0o700)) != .SUCCESS) return error.PrivateCrashDirectoryFailed;
    return handle;
}

// Avoid the POSIX convenience wrapper's unexpected-errno diagnostic: even an
// unusual filesystem failure must not invoke an allocating stack unwinder.
fn rawOpenAt(parent: NativeHandle, name: []const u8, flags: std.posix.O, permissions: std.posix.mode_t) !NativeHandle {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (name.len >= buffer.len or std.mem.findScalar(u8, name, 0) != null) return error.InvalidCrashPath;
    @memcpy(buffer[0..name.len], name);
    buffer[name.len] = 0;
    while (true) {
        const result = std.posix.system.openat(parent, buffer[0..name.len :0].ptr, flags, permissions);
        switch (std.posix.errno(result)) {
            .SUCCESS => return @intCast(result),
            .INTR => continue,
            else => return error.OpenCrashPathFailed,
        }
    }
}

const windows = struct {
    const w = std.os.windows;
    const FileTime = extern struct { low: u32, high: u32 };
    extern "kernel32" fn CreateDirectoryW([*:0]const u16, ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?w.HANDLE) callconv(.winapi) w.HANDLE;
    extern "kernel32" fn WriteFile(w.HANDLE, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(w.HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn FlushFileBuffers(w.HANDLE) callconv(.winapi) i32;
    extern "kernel32" fn GetSystemTimeAsFileTime(*FileTime) callconv(.winapi) void;

    fn widePath(buffer: []u16, path: []const u8) ![:0]const u16 {
        if (path.len >= buffer.len) return error.NameTooLong;
        const len = try std.unicode.utf8ToUtf16LeImpl(buffer, path, .can_encode_surrogate_half);
        for (buffer[0..len]) |*char| if (char.* == '/') {
            char.* = '\\';
        };
        buffer[len] = 0;
        return buffer[0..len :0];
    }
};

pub fn uploadPendingCrashes() void {}

fn pendingName(name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".json") or name.len == 5) return false;
    for (name[0 .. name.len - 5]) |byte| if (!std.ascii.isDigit(byte)) return false;
    _ = std.fmt.parseInt(u64, name[0 .. name.len - 5], 10) catch return false;
    return true;
}

fn pendingRecord(allocator: std.mem.Allocator, value: std.json.Value, include_content: bool) !otlp.LogRecord {
    if (value != .object) return error.InvalidCrashRecord;
    const object = value.object;
    const time = object.get("t") orelse return error.InvalidCrashRecord;
    const message = object.get("message") orelse return error.InvalidCrashRecord;
    const crashed_version = object.get("version") orelse return error.InvalidCrashRecord;
    const addresses = object.get("return_addresses") orelse return error.InvalidCrashRecord;
    const logs = object.get("logs") orelse return error.InvalidCrashRecord;
    if (time != .integer or time.integer < 0 or time.integer > std.math.maxInt(u64) / std.time.ns_per_ms or
        message != .string or crashed_version != .string or addresses != .array or logs != .array or logs.array.items.len > 64) return error.InvalidCrashRecord;
    if (crashed_version.string.len == 0 or crashed_version.string.len > 128) return error.InvalidCrashRecord;
    for (crashed_version.string) |char| {
        if (!std.ascii.isAlphanumeric(char) and std.mem.findScalar(u8, ".+-_", char) == null) return error.InvalidCrashRecord;
    }
    if (addresses.array.items.len > 64) return error.InvalidCrashRecord;
    for (addresses.array.items) |address| {
        if (address != .string or !std.mem.startsWith(u8, address.string, "0x")) return error.InvalidCrashRecord;
        _ = std.fmt.parseInt(usize, address.string[2..], 16) catch return error.InvalidCrashRecord;
    }
    for (logs.array.items) |line| if (line != .string) return error.InvalidCrashRecord;
    var attrs: std.ArrayList(otlp.Attribute) = .empty;
    try attrs.appendSlice(allocator, &.{
        .{ .key = "error.type", .value = .{ .string = "panic" } },
        .{ .key = "reirin.crash.version", .value = .{ .string = crashed_version.string } },
        .{ .key = "reirin.crash.time_unix_ms", .value = .{ .int = time.integer } },
        .{ .key = "reirin.crash.return_addresses", .value = .{ .string = try std.json.Stringify.valueAlloc(allocator, addresses, .{}) } },
    });
    if (include_content) {
        const safe_message = try text_utils.maskSecrets(allocator, message.string);
        const raw_logs = try std.json.Stringify.valueAlloc(allocator, logs, .{});
        const safe_logs = try text_utils.maskSecrets(allocator, raw_logs);
        try attrs.appendSlice(allocator, &.{
            .{ .key = "reirin.crash.message", .value = .{ .string = safe_message } },
            .{ .key = "reirin.crash.logs", .value = .{ .string = safe_logs } },
        });
    }
    return .{
        .time_unix_nano = @as(u64, @intCast(time.integer)) * std.time.ns_per_ms,
        .level = .fatal,
        .scope = "crash",
        .event_name = "reirin.crash",
        .body = "Previous process terminated with a panic",
        .attributes = attrs.items,
    };
}

fn warn(operation: []const u8, err: anyerror) void {
    @import("log.zig").log(.warn, "telemetry", .{}, "pending crash {s} failed error={s}", .{ operation, @errorName(err) });
}

test "telemetry crash JSON masks secrets without allocation and retains ring and return address" {
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeCrash(&writer, 123, "panic token=super-secret-value", 0x1234, &.{"{\"type\":\"log\"}"});
    const bytes = writer.buffered();
    try std.testing.expect(std.mem.find(u8, bytes, "super-secret-value") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 123), parsed.value.object.get("t").?.integer);
    try std.testing.expectEqualStrings(build_options.version, parsed.value.object.get("version").?.string);
    try std.testing.expectEqualStrings("0x1234", parsed.value.object.get("return_addresses").?.array.items[0].string);
    try std.testing.expectEqualStrings("{\"type\":\"log\"}", parsed.value.object.get("logs").?.array.items[0].string);
}

test "telemetry pending crash is fatal and content is gated and masked again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const record = try std.json.Stringify.valueAlloc(allocator, .{
        .t = @as(u64, 123),
        .version = build_options.version,
        .message = "token=super-secret-value",
        .return_addresses = [_][]const u8{"0xabcd"},
        .logs = [_][]const u8{"token=other-secret-value"},
    }, .{});
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, record, .{});
    const metadata = try pendingRecord(allocator, parsed.value, false);
    try std.testing.expectEqual(otlp.Level.fatal, metadata.level);
    try std.testing.expectEqual(@as(usize, 4), metadata.attributes.len);
    try std.testing.expectEqualStrings("reirin.crash.version", metadata.attributes[1].key);
    try std.testing.expectEqualStrings(build_options.version, metadata.attributes[1].value.string);
    try std.testing.expectEqualStrings("Previous process terminated with a panic", metadata.body);
    const with_content = try pendingRecord(allocator, parsed.value, true);
    try std.testing.expectEqual(@as(usize, 6), with_content.attributes.len);
    try std.testing.expect(std.mem.find(u8, with_content.attributes[4].value.string, "super-secret-value") == null);
    try std.testing.expect(std.mem.find(u8, with_content.attributes[5].value.string, "other-secret-value") == null);
    try std.testing.expect(pendingName("123.json"));
    try std.testing.expect(!pendingName("../123.json"));
    try std.testing.expect(!pendingName("123.json.sent"));
}

test "telemetry native crash persistence writes a private record and panicking prevents upload removal" {
    try test_tier.requireSlow();
    if (comptime builtin.cpu.arch == .wasm32 or builtin.cpu.arch == .wasm64) return test_tier.skip(.platform_unsupported, "native crash persistence requires native filesystem access");
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    const previous_panicking = panicking.swap(false, .acq_rel);
    defer panicking.store(previous_panicking, .release);
    const previous_ephemeral = consent.isEphemeral();
    defer @import("telemetry.zig").setEphemeral(previous_ephemeral);
    @import("telemetry.zig").setEphemeral(true);
    try persistCrashAt(home.home, 123456788, "unsaved panic", 0x1234, &.{});
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.statFile(std.testing.io, ".reirin", .{}));
    @import("telemetry.zig").setEphemeral(false);

    // Exercise the exact native panic write path without aborting or freezing
    // the process-global log ring used by subsequent tests.
    try persistCrashAt(home.home, 123456789, "panic token=super-secret-value", 0x1234, &.{"{\"type\":\"log\"}"});
    const io = std.testing.io;
    const path = ".reirin/telemetry/crash/123456789.json";
    const bytes = try home.tmp.dir.readFileAlloc(io, path, std.testing.allocator, .limited(max_crash_bytes));
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "super-secret-value") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 123456789), parsed.value.object.get("t").?.integer);
    if (comptime builtin.os.tag != .windows) {
        const stat = try home.tmp.dir.statFile(io, path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
        const directory = try home.tmp.dir.statFile(io, ".reirin/telemetry/crash", .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), directory.permissions.toMode() & 0o777);
    }

    panicking.store(true, .release);
    uploadPendingCrashes();
    const retained = try home.tmp.dir.statFile(io, path, .{});
    try std.testing.expectEqual(@as(u64, bytes.len), retained.size);
}
