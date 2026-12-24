//! Private JSONL mirror. Records arriving here already obey consent/content and
//! severity policy; scope filtering applies only to this mirror and stderr.
//! Relative ACP and `--telemetry-log` paths are resolved from the workspace cwd.
//! Ephemeral mode suppresses implicit files; explicit paths and stderr remain on.
//! Without a session id, only an explicit destination writes a file. Process
//! logs still reach the recent-log ring, stderr and the consent-gated exporter.
//! A session without a saved directory uses the profile log, like main's
//! unsaved runtime.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const consent = @import("consent.zig");
const otlp = @import("otlp.zig");
const Context = @import("context.zig").Context;
const DebugOptions = @import("../app/debug_options.zig").DebugOptions;

const max_file_bytes: u64 = 32 * 1024 * 1024;
pub const max_path_bytes = std.Io.Dir.max_path_bytes;
const ring_slots = 64;
const ring_buffer_bytes = 64 * 1024;
const ring_max_line_bytes = 4 * 1024;
const queue_alloc = std.heap.smp_allocator;
const max_queue_records: usize = 1024;
const max_queue_bytes: usize = 4 * 1024 * 1024;
const max_retained_write_buffer_bytes: usize = 512 * 1024;
const session_dir_cache_slots: usize = 16;
const session_dir_positive_ttl_ns: i128 = 5 * std.time.ns_per_s;
const session_dir_negative_ttl_ns: i128 = 200 * std.time.ns_per_ms;
const RingEntry = struct {
    offset: u32 = 0,
    len: u16 = 0,
};
const QueueItem = struct {
    path: []u8,
    line: []u8,
};
const SessionDirCacheEntry = struct {
    path_buf: [max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    exists: bool = false,
    checked_ns: i128 = 0,
    last_used: u64 = 0,
};
var local_enabled = std.atomic.Value(bool).init(true);
var config_mutex: std.Io.Mutex = .init;
var override_path: [max_path_bytes]u8 = undefined;
var override_len: usize = 0;
var has_override_path: std.atomic.Value(bool) = .init(false);
// Borrowed strings are accessed only under config_mutex. Keep the common gates
// lock-free so rejected debug records never take any lock.
var debug_options: DebugOptions = .{};
var minimum_level: std.atomic.Value(u8) = .init(@intFromEnum(std.log.Level.info));
var log_stderr: std.atomic.Value(bool) = .init(false);
var has_scope_filter: std.atomic.Value(bool) = .init(false);
var has_debug_log_path: std.atomic.Value(bool) = .init(false);
var bench: std.atomic.Value(bool) = .init(false);
var session_dir_cache: [session_dir_cache_slots]SessionDirCacheEntry = @splat(.{});
var session_dir_cache_len: usize = 0;
var session_dir_cache_clock: u64 = 0;
var queue_mutex: std.Io.Mutex = .init;
var queue_cond: std.Io.Condition = .init;
var flushed_cond: std.Io.Condition = .init;
var queue_items: [max_queue_records]QueueItem = undefined;
var queue_head: usize = 0;
var queue_len: usize = 0;
var queue_bytes: usize = 0;
var enqueued_seq: u64 = 0;
var flushed_seq: u64 = 0;
var dropped_records: std.atomic.Value(u64) = .init(0);
var writer_started: std.atomic.Value(bool) = .init(false);
var writer_running: bool = false;
var writer_stopping: bool = false;
var writer_shutting_down: bool = false;
var writer_thread: if (builtin.single_threaded) void else ?std.Thread = if (builtin.single_threaded) {} else null;
var test_before_batch_write: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};
var test_stat_count: if (builtin.is_test) std.atomic.Value(u64) else void = if (builtin.is_test) .init(0) else {};
var ring_buf: [ring_buffer_bytes]u8 = undefined;
var ring_entries: [ring_slots]RingEntry = @splat(.{});
var ring_write_pos: usize = 0;
var ring_next: usize = 0;
var ring_count: usize = 0;
var ring_busy = std.atomic.Value(bool).init(false);
var ring_frozen = std.atomic.Value(bool).init(false);

pub fn replaceDebugOptions(options: DebugOptions) DebugOptions {
    flush();
    const io = io_mod.getIo();
    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    const previous = debug_options;
    debug_options = options;
    if (options.log_scopes) |scopes| {
        const trimmed = std.mem.trim(u8, scopes, " \t\r\n");
        debug_options.log_scopes = if (trimmed.len == 0) null else trimmed;
    }
    if (options.telemetry_log) |path| {
        if (path.len == 0) debug_options.telemetry_log = null;
    }
    minimum_level.store(@intFromEnum(options.log_level orelse .info), .release);
    log_stderr.store(options.log_stderr, .release);
    has_scope_filter.store(debug_options.log_scopes != null, .release);
    has_debug_log_path.store(debug_options.telemetry_log != null, .release);
    bench.store(options.bench, .release);
    return previous;
}

/// Serialize only logging switches for another process. The borrowed flag
/// values remain valid for the invocation, like the original parsed argv.
pub fn childLoggingArgs(alloc: std.mem.Allocator, buffer: *[DebugOptions.max_args][]const u8) ![][]const u8 {
    const io = io_mod.getIo();
    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    const logging: DebugOptions = .{
        .log_level = debug_options.log_level,
        .log_scopes = debug_options.log_scopes,
        .log_stderr = debug_options.log_stderr,
        .telemetry_log = debug_options.telemetry_log,
    };
    return logging.argv(alloc, buffer);
}

pub fn minimumLogLevel() std.log.Level {
    return @enumFromInt(minimum_level.load(.acquire));
}

pub fn benchEnabled() bool {
    return bench.load(.acquire);
}

pub fn hasDebugLogPath() bool {
    return has_debug_log_path.load(.acquire);
}

pub fn enabled() bool {
    return local_enabled.load(.acquire) and (!consent.isEphemeral() or hasExplicitPath() or log_stderr.load(.acquire));
}

fn hasExplicitPath() bool {
    return io_mod.scopedLogPath() != null or has_override_path.load(.acquire) or hasDebugLogPath();
}

fn diskEnabled(ctx: Context) bool {
    return local_enabled.load(.acquire) and (hasExplicitPath() or (!consent.isEphemeral() and ctx.session_id != null));
}

pub fn setEnabled(value: bool) void {
    local_enabled.store(value, .release);
}

/// Copies a process override. A scoped connection destination takes precedence;
/// otherwise this nonempty path wins over the process debug path.
pub fn setLogPath(path: []const u8) void {
    flush();
    const io = io_mod.getIo();
    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    if (path.len >= override_path.len or std.mem.findScalar(u8, path, 0) != null) return;
    @memcpy(override_path[0..path.len], path);
    override_len = path.len;
    has_override_path.store(path.len != 0, .release);
}

/// Copies the explicit setLogPath override (empty when none) into `buffer`; for
/// callers that temporarily replace the override and must restore it exactly.
pub fn logPathOverride(buffer: []u8) []const u8 {
    const io = io_mod.getIo();
    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    const len = @min(override_len, buffer.len);
    @memcpy(buffer[0..len], override_path[0..len]);
    return buffer[0..len];
}

fn safeSessionId(id: []const u8) bool {
    return id.len != 0 and !std.mem.eql(u8, id, ".") and !std.mem.eql(u8, id, "..") and
        std.mem.findAny(u8, id, "/\\:\x00") == null;
}

pub fn writeSpan(ctx: Context, record: otlp.SpanRecord) void {
    if (!diskEnabled(ctx)) return;
    const bytes = encodeLocalSpan(queue_alloc, record) catch return;
    enqueueLineOwned(ctx, bytes);
}

pub fn writeLog(ctx: Context, record: otlp.LogRecord) void {
    if (!enabled() or !scopeAllowed(record.scope)) return;
    const bytes = encodeLocalLog(queue_alloc, record) catch return;
    rememberLine(bytes);
    if (log_stderr.load(.acquire)) writeStderr(record);
    enqueueLineOwned(ctx, bytes);
}

fn scopeAllowed(scope: []const u8) bool {
    if (!has_scope_filter.load(.acquire)) return true;
    const io = io_mod.getIo();
    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    const filter = debug_options.log_scopes orelse return true;
    var parts = std.mem.splitScalar(u8, filter, ',');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, std.mem.trim(u8, part, " \t\r\n"), scope)) return true;
    }
    return false;
}

fn writeStderr(record: otlp.LogRecord) void {
    // Escape controls to keep a log record on one terminal-safe human line.
    var out: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer out.deinit();
    out.writer.print("{d} [", .{record.time_unix_nano / std.time.ns_per_ms}) catch return;
    stderrText(&out.writer, record.scope) catch return;
    out.writer.writeAll("] ") catch return;
    stderrText(&out.writer, record.body) catch return;
    out.writer.writeByte('\n') catch return;
    std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), out.written()) catch {};
}

fn stderrText(writer: *std.Io.Writer, text: []const u8) !void {
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) {
            try writer.print("\\x{x:0>2}", .{byte});
        } else {
            try writer.writeByte(byte);
        }
    }
}

fn rememberLine(line: []const u8) void {
    if (ring_frozen.load(.acquire)) return;
    while (ring_busy.cmpxchgStrong(false, true, .acquire, .monotonic) != null) {
        if (ring_frozen.load(.acquire)) return;
        std.atomic.spinLoopHint();
    }
    defer ring_busy.store(false, .release);
    if (ring_frozen.load(.acquire)) return;
    const truncated = line.len > ring_max_line_bytes;
    var copy_len = if (truncated) ring_max_line_bytes - 3 else line.len;
    if (truncated) {
        while (copy_len > 0 and !std.unicode.utf8ValidateSlice(line[0..copy_len])) copy_len -= 1;
    }
    const stored_len = copy_len + if (truncated) @as(usize, 3) else 0;
    if (ring_count == ring_slots) ring_count -= 1;
    if (ring_write_pos + stored_len > ring_buffer_bytes) {
        while (ring_count > 0) {
            const oldest = (ring_next + ring_slots - ring_count) % ring_slots;
            if (ring_entries[oldest].offset < ring_write_pos) break;
            ring_count -= 1;
        }
        ring_write_pos = 0;
    }
    const start = ring_write_pos;
    const end = start + stored_len;
    while (ring_count > 0) {
        const oldest = (ring_next + ring_slots - ring_count) % ring_slots;
        const entry = ring_entries[oldest];
        const entry_start: usize = entry.offset;
        const entry_end: usize = entry_start + entry.len;
        const overlaps = if (entry.len == 0)
            entry_start >= start and entry_start < end
        else
            entry_start < end and entry_end > start;
        if (!overlaps) break;
        ring_count -= 1;
    }
    @memcpy(ring_buf[start..][0..copy_len], line[0..copy_len]);
    if (truncated) @memcpy(ring_buf[start + copy_len ..][0..3], "...");
    ring_entries[ring_next] = .{ .offset = @intCast(start), .len = @intCast(stored_len) };
    ring_write_pos = end;
    ring_next = (ring_next + 1) % ring_slots;
    ring_count += 1;
}

/// Panic-only, nonblocking snapshot, oldest first. Freezes the ring permanently
/// so returned slices remain unchanged even if another thread emits a log.
/// If panic interrupts a ring writer, returns zero rather than deadlocking.
/// Entries larger than 4 KiB have a trailing "..."; the disk mirror is uncut.
pub fn recentLines(out: *[64][]const u8) usize {
    ring_frozen.store(true, .release);
    if (ring_busy.cmpxchgStrong(false, true, .acquire, .monotonic) != null) return 0;
    defer ring_busy.store(false, .release);
    const start = (ring_next + ring_slots - ring_count) % ring_slots;
    for (0..ring_count) |index| {
        const slot = (start + index) % ring_slots;
        const entry = ring_entries[slot];
        out[index] = ring_buf[entry.offset..][0..entry.len];
    }
    return ring_count;
}

/// Resolved local path (scoped ACP path, setLogPath, `--telemetry-log`, the
/// supplied saved session, or the profile log for an unsaved one), copied into
/// `buffer`. Null without a session or explicit destination, when no home is
/// available, or when the path does not fit. Creates nothing.
pub fn currentPath(ctx: Context, buffer: []u8) ?[]const u8 {
    return resolveLogPath(ctx, buffer, false);
}

fn resolveLogPath(ctx: Context, buffer: []u8, allow_negative_cache: bool) ?[]const u8 {
    const io = io_mod.getIo();
    config_mutex.lockUncancelable(io);
    defer config_mutex.unlock(io);
    var scratch: [max_path_bytes]u8 = undefined;
    const path = logPath(ctx, &scratch, allow_negative_cache) catch return null;
    if (path.len > buffer.len) return null;
    @memcpy(buffer[0..path.len], path);
    return buffer[0..path.len];
}

fn sessionDirExists(session_dir: []const u8, allow_negative_cache: bool) bool {
    const now_ns = io_mod.nanoTimestamp();
    var matched_index: ?usize = null;
    for (session_dir_cache[0..session_dir_cache_len], 0..) |*entry, index| {
        if (entry.path_len == session_dir.len and std.mem.eql(u8, entry.path_buf[0..entry.path_len], session_dir)) {
            session_dir_cache_clock += 1;
            entry.last_used = session_dir_cache_clock;
            const age_ns = now_ns - entry.checked_ns;
            if (entry.exists) {
                if (age_ns >= 0 and age_ns < session_dir_positive_ttl_ns) return true;
            } else if (allow_negative_cache and age_ns >= 0 and age_ns < session_dir_negative_ttl_ns) {
                return false;
            }
            matched_index = index;
            break;
        }
    }
    if (comptime builtin.is_test) {
        _ = test_stat_count.fetchAdd(1, .monotonic);
    }
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), session_dir, .{ .follow_symlinks = false }) catch null;
    const exists = stat != null and stat.?.kind == .directory;
    if (session_dir.len <= max_path_bytes) {
        const slot = matched_index orelse blk: {
            if (session_dir_cache_len < session_dir_cache_slots) {
                defer session_dir_cache_len += 1;
                break :blk session_dir_cache_len;
            }
            var oldest: usize = 0;
            for (session_dir_cache[1..session_dir_cache_slots], 1..) |entry, index| {
                if (entry.last_used < session_dir_cache[oldest].last_used) oldest = index;
            }
            break :blk oldest;
        };
        session_dir_cache_clock += 1;
        var entry = &session_dir_cache[slot];
        @memcpy(entry.path_buf[0..session_dir.len], session_dir);
        entry.path_len = session_dir.len;
        entry.exists = exists;
        entry.checked_ns = now_ns;
        entry.last_used = session_dir_cache_clock;
    }
    return exists;
}

fn logPath(ctx: Context, buffer: []u8, allow_negative_cache: bool) ![]const u8 {
    if (io_mod.scopedLogPath()) |path| return path;
    if (override_len != 0) return override_path[0..override_len];
    if (debug_options.telemetry_log) |path| return path;
    const id = ctx.session_id orelse return error.NoSession;
    if (!safeSessionId(id)) return error.InvalidSessionId;
    const home = io_mod.getenv("HOME") orelse io_mod.getenv("USERPROFILE") orelse return error.NoHomeDirectory;
    const session_dir = try std.fmt.bufPrint(buffer, "{s}/.reirin/sessions/{s}", .{ home, id });
    // Only a saved session owns a directory. Memory-only sessions (storage
    // unavailable or not yet persisted) must not create one for their logs.
    if (sessionDirExists(session_dir, allow_negative_cache)) {
        return std.fmt.bufPrint(buffer, "{s}/.reirin/sessions/{s}/logs/telemetry.jsonl", .{ home, id });
    }
    return std.fmt.bufPrint(buffer, "{s}/.reirin/logs/telemetry.jsonl", .{home});
}

/// Drains all currently queued local telemetry records to disk.
pub fn flush() void {
    if (comptime builtin.single_threaded) return;
    if (!writer_started.load(.acquire)) return;
    const io = io_mod.getIo();
    queue_mutex.lockUncancelable(io);
    defer queue_mutex.unlock(io);
    const target_seq = enqueued_seq;
    if (flushed_seq >= target_seq) return;
    queue_cond.signal(io);
    while (flushed_seq < target_seq and writer_running) {
        flushed_cond.waitUncancelable(io, &queue_mutex);
    }
}

/// Flushes all queued local telemetry records and stops the lazy writer thread.
pub fn shutdown() void {
    if (comptime builtin.single_threaded) return;
    if (!writer_started.load(.acquire)) return;
    const io = io_mod.getIo();
    var thread_to_join: ?std.Thread = null;
    {
        queue_mutex.lockUncancelable(io);
        defer queue_mutex.unlock(io);
        while (writer_shutting_down) {
            flushed_cond.waitUncancelable(io, &queue_mutex);
        }
        thread_to_join = writer_thread;
        if (thread_to_join == null) return;
        writer_thread = null;
        writer_shutting_down = true;
        writer_stopping = true;
        queue_cond.signal(io);
    }
    thread_to_join.?.join();
    {
        queue_mutex.lockUncancelable(io);
        defer queue_mutex.unlock(io);
        writer_running = false;
        writer_stopping = false;
        writer_shutting_down = false;
        writer_started.store(false, .release);
        flushed_cond.broadcast(io);
    }
}

fn enqueueLineOwned(ctx: Context, line: []u8) void {
    if (!diskEnabled(ctx)) {
        queue_alloc.free(line);
        return;
    }
    var path_buf: [max_path_bytes]u8 = undefined;
    const path = resolveLogPath(ctx, &path_buf, true) orelse {
        queue_alloc.free(line);
        return;
    };
    if (comptime builtin.single_threaded) {
        defer queue_alloc.free(line);
        appendLine(path, line, max_file_bytes) catch {};
        return;
    }
    const owned_path = queue_alloc.dupe(u8, path) catch {
        queue_alloc.free(line);
        return;
    };
    const item_bytes = owned_path.len + line.len;
    const io = io_mod.getIo();
    queue_mutex.lockUncancelable(io);
    defer queue_mutex.unlock(io);
    if (writer_shutting_down or queue_len >= max_queue_records or (queue_len > 0 and queue_bytes + item_bytes > max_queue_bytes)) {
        _ = dropped_records.fetchAdd(1, .monotonic);
        queue_alloc.free(owned_path);
        queue_alloc.free(line);
        return;
    }
    if (!writer_running) {
        writer_stopping = false;
        writer_thread = std.Thread.spawn(.{}, writerMain, .{}) catch {
            _ = dropped_records.fetchAdd(1, .monotonic);
            queue_alloc.free(owned_path);
            queue_alloc.free(line);
            return;
        };
        writer_running = true;
        writer_started.store(true, .release);
    }
    const tail = (queue_head + queue_len) % max_queue_records;
    queue_items[tail] = .{ .path = owned_path, .line = line };
    queue_len += 1;
    queue_bytes += item_bytes;
    enqueued_seq += 1;
    queue_cond.signal(io);
}

fn writerMain() void {
    const io = io_mod.getIo();
    var drained: [max_queue_records]QueueItem = undefined;
    var processed: [max_queue_records]bool = undefined;
    var group_lines: std.ArrayList([]const u8) = .empty;
    defer group_lines.deinit(queue_alloc);
    var write_buf: std.ArrayList(u8) = .empty;
    defer write_buf.deinit(queue_alloc);

    while (true) {
        var count: usize = 0;
        var batch_seq: u64 = 0;
        {
            queue_mutex.lockUncancelable(io);
            defer queue_mutex.unlock(io);
            while (queue_len == 0 and !writer_stopping) {
                queue_cond.waitUncancelable(io, &queue_mutex);
            }
            if (queue_len == 0 and writer_stopping) {
                writer_running = false;
                flushed_cond.broadcast(io);
                return;
            }
            count = queue_len;
            for (0..count) |idx| {
                drained[idx] = queue_items[(queue_head + idx) % max_queue_records];
            }
            queue_head = (queue_head + count) % max_queue_records;
            queue_len = 0;
            queue_bytes = 0;
            batch_seq = enqueued_seq;
        }

        if (comptime builtin.is_test) {
            if (test_before_batch_write) |hook| hook();
        }

        @memset(processed[0..count], false);
        for (0..count) |i| {
            if (processed[i]) continue;
            const target_path = drained[i].path;
            group_lines.clearRetainingCapacity();
            for (i..count) |j| {
                if (!processed[j] and std.mem.eql(u8, drained[j].path, target_path)) {
                    processed[j] = true;
                    group_lines.append(queue_alloc, drained[j].line) catch {};
                }
            }
            if (group_lines.items.len != 0) {
                appendBatchWithBuffer(target_path, group_lines.items, max_file_bytes, &write_buf) catch {};
            }
        }

        for (drained[0..count]) |item| {
            queue_alloc.free(item.path);
            queue_alloc.free(item.line);
        }
        if (write_buf.capacity > max_retained_write_buffer_bytes) {
            write_buf.clearAndFree(queue_alloc);
        }

        {
            queue_mutex.lockUncancelable(io);
            defer queue_mutex.unlock(io);
            if (batch_seq > flushed_seq) flushed_seq = batch_seq;
            flushed_cond.broadcast(io);
        }
    }
}

fn openPrivateFile(dir: std.Io.Dir, name: []const u8) !std.Io.File {
    const io = io_mod.getIo();
    const file = io_mod.openFileNoFollow(dir, name, .{
        .mode = .write_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .lock = .exclusive,
    }) catch |err| switch (err) {
        error.FileNotFound => dir.createFile(io, name, .{
            .exclusive = true,
            .truncate = false,
            .permissions = io_mod.private_file_permissions,
            .lock = .exclusive,
            .resolve_beneath = true,
        }) catch |create_err| switch (create_err) {
            error.PathAlreadyExists => try io_mod.openFileNoFollow(dir, name, .{
                .mode = .write_only,
                .allow_directory = false,
                .follow_symlinks = false,
                .lock = .exclusive,
            }),
            else => return create_err,
        },
        else => return err,
    };
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1) return error.UnsafeLogFile;
    if (comptime builtin.os.tag != .windows) {
        if (stat.permissions.toMode() & 0o777 != 0o600) try file.setPermissions(io, io_mod.private_file_permissions);
    }
    return file;
}

fn appendLine(path: []const u8, bytes: []const u8, cap: u64) !void {
    if (bytes.len >= cap) return error.RecordTooLarge;
    var write_buf: std.ArrayList(u8) = .empty;
    defer write_buf.deinit(queue_alloc);
    try appendBatchWithBuffer(path, &.{bytes}, cap, &write_buf);
}

fn appendBatchWithBuffer(path: []const u8, lines: []const []const u8, cap: u64, write_buf: *std.ArrayList(u8)) !void {
    if (lines.len == 0) return;
    const io = io_mod.getIo();
    const parent = std.fs.path.dirname(path) orelse ".";
    const dir = try std.Io.Dir.cwd().createDirPathOpen(io, parent, .{
        .permissions = io_mod.private_dir_permissions,
        .open_options = .{ .iterate = true },
    });
    defer dir.close(io);
    const name = std.fs.path.basename(path);
    // Lock an inode that is not renamed, so simultaneous CLI processes cannot
    // append to the old backup after waiting on a pre-rotation data-file lock.
    var lock_buffer: [max_path_bytes]u8 = undefined;
    const lock_name = try std.fmt.bufPrint(&lock_buffer, ".{s}.lock", .{name});
    const lock = try openPrivateFile(dir, lock_name);
    defer lock.close(io);
    var file = try openPrivateFile(dir, name);
    var file_open = true;
    defer if (file_open) file.close(io);
    var size = (try file.stat(io)).size;
    var backup_buffer: [max_path_bytes]u8 = undefined;
    write_buf.clearRetainingCapacity();

    for (lines) |bytes| {
        if (bytes.len >= cap) continue;
        const record_bytes: u64 = bytes.len + 1;
        if (size +| @as(u64, write_buf.items.len) +| record_bytes > cap) {
            if (write_buf.items.len != 0) {
                try file.writePositionalAll(io, write_buf.items, size);
                size += write_buf.items.len;
                write_buf.clearRetainingCapacity();
            }
            if (size +| record_bytes > cap) {
                const backup = try std.fmt.bufPrint(&backup_buffer, "{s}.1", .{name});
                file.close(io);
                file_open = false;
                try dir.rename(name, dir, backup, io);
                file = try openPrivateFile(dir, name);
                file_open = true;
                size = 0;
            }
        }
        try write_buf.ensureUnusedCapacity(queue_alloc, bytes.len + 1);
        write_buf.appendSliceAssumeCapacity(bytes);
        write_buf.appendAssumeCapacity('\n');
    }
    if (write_buf.items.len != 0) {
        try file.writePositionalAll(io, write_buf.items, size);
    }
}

/// Caller owns the JSON object, without its JSONL newline.
pub fn encodeLocalSpan(allocator: std.mem.Allocator, record: otlp.SpanRecord) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.print("{{\"type\":\"span\",\"t\":{d},\"ms\":{d},\"name\":", .{
        record.start_time_unix_nano / std.time.ns_per_ms,
        @as(f64, @floatFromInt(record.end_time_unix_nano -| record.start_time_unix_nano)) / std.time.ns_per_ms,
    });
    try json(writer, record.name);
    const trace = otlp.hexId(16, record.trace_id);
    const span = otlp.hexId(8, record.span_id);
    try writer.print(",\"trace_id\":\"{s}\",\"span_id\":\"{s}\",\"parent_span_id\":", .{ trace, span });
    if (record.parent_span_id) |id| {
        const parent = otlp.hexId(8, id);
        try json(writer, @as([]const u8, &parent));
    } else try writer.writeAll("null");
    try writer.print(",\"status\":\"{s}\",\"attrs\":", .{@tagName(record.status)});
    try attributes(writer, record.attributes);
    try writer.writeAll(",\"events\":[");
    for (record.events, 0..) |event, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try json(writer, event.name);
        try writer.print(",\"t\":{d},\"attrs\":", .{event.time_unix_nano / std.time.ns_per_ms});
        try attributes(writer, event.attributes);
        try writer.writeByte('}');
    }
    try writer.writeAll("]}");
    return out.toOwnedSlice();
}

/// Caller owns the JSON object, without its JSONL newline.
pub fn encodeLocalLog(allocator: std.mem.Allocator, record: otlp.LogRecord) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.print("{{\"type\":\"log\",\"t\":{d},\"level\":\"{s}\",\"scope\":", .{
        record.time_unix_nano / std.time.ns_per_ms,
        if (record.level == .err) "error" else @tagName(record.level),
    });
    try json(writer, record.scope);
    try writer.writeAll(",\"event\":");
    try json(writer, record.event_name);
    try writer.writeAll(",\"body\":");
    try json(writer, record.body);
    const trace = otlp.hexId(16, record.trace_id);
    const span = otlp.hexId(8, record.span_id);
    try writer.print(",\"trace_id\":\"{s}\",\"span_id\":\"{s}\",\"attrs\":", .{ trace, span });
    try attributes(writer, record.attributes);
    try writer.writeByte('}');
    return out.toOwnedSlice();
}

fn json(writer: *std.Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = true, .emit_nonportable_numbers_as_strings = false }, writer);
}

fn attributes(writer: *std.Io.Writer, attrs: []const otlp.Attribute) !void {
    try writer.writeByte('{');
    for (attrs, 0..) |attr, index| {
        if (index != 0) try writer.writeByte(',');
        try json(writer, attr.key);
        try writer.writeByte(':');
        switch (attr.value) {
            .string => |value| try json(writer, value),
            .int => |value| try json(writer, value),
            .double => |value| if (std.math.isFinite(value)) try json(writer, value) else try writer.writeAll("null"),
            .bool => |value| try json(writer, value),
        }
    }
    try writer.writeByte('}');
}

test "telemetry local log exact line shape and escaping" {
    const bytes = try encodeLocalLog(std.testing.allocator, .{
        .time_unix_nano = 123 * std.time.ns_per_ms,
        .level = .err,
        .scope = "tool",
        .body = "failed \"safe\"\n",
        .attributes = &.{.{ .key = "retry", .value = .{ .int = 2 } }},
    });
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(
        "{\"type\":\"log\",\"t\":123,\"level\":\"error\",\"scope\":\"tool\",\"event\":null,\"body\":\"failed \\\"safe\\\"\\n\",\"trace_id\":\"00000000000000000000000000000000\",\"span_id\":\"0000000000000000\",\"attrs\":{\"retry\":2}}",
        bytes,
    );
}

test "telemetry local span exact keys typed attrs and events" {
    const bytes = try encodeLocalSpan(std.testing.allocator, .{
        .name = "work",
        .trace_id = @splat(0xab),
        .span_id = @splat(0xcd),
        .start_time_unix_nano = 100 * std.time.ns_per_ms,
        .end_time_unix_nano = 102 * std.time.ns_per_ms,
        .attributes = &.{.{ .key = "ok", .value = .{ .bool = true } }},
        .events = &.{.{ .name = "ready", .time_unix_nano = 101 * std.time.ns_per_ms }},
    });
    defer std.testing.allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqual(@as(usize, 10), object.count());
    try std.testing.expectEqualStrings("span", object.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 100), object.get("t").?.integer);
    const duration = object.get("ms").?;
    try std.testing.expectEqual(@as(f64, 2), if (duration == .float) duration.float else @as(f64, @floatFromInt(duration.integer)));
    try std.testing.expectEqualStrings("abababababababababababababababab", object.get("trace_id").?.string);
    try std.testing.expectEqualStrings("cdcdcdcdcdcdcdcd", object.get("span_id").?.string);
    try std.testing.expect(object.get("parent_span_id").? == .null);
    try std.testing.expectEqualStrings("ok", object.get("status").?.string);
    try std.testing.expect(object.get("attrs").?.object.get("ok").?.bool);
    try std.testing.expectEqualStrings("ready", object.get("events").?.array.items[0].object.get("name").?.string);
}

test "telemetry rotation keeps one backup before crossing cap and files are private" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "telemetry.jsonl" });
    defer std.testing.allocator.free(path);
    try appendLine(path, "{\"a\":1}", 16);
    try appendLine(path, "{\"b\":2}", 16);
    try appendLine(path, "{\"c\":3}", 16);
    const live = try tmp.dir.readFileAlloc(io, "telemetry.jsonl", std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(live);
    const backup = try tmp.dir.readFileAlloc(io, "telemetry.jsonl.1", std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(backup);
    try std.testing.expectEqualStrings("{\"c\":3}\n", live);
    try std.testing.expectEqualStrings("{\"a\":1}\n{\"b\":2}\n", backup);
    try appendLine(path, "{\"d\":4}", 16);
    try appendLine(path, "{\"e\":5}", 16);
    const replaced = try tmp.dir.readFileAlloc(io, "telemetry.jsonl.1", std.testing.allocator, .limited(32));
    defer std.testing.allocator.free(replaced);
    try std.testing.expectEqualStrings("{\"c\":3}\n{\"d\":4}\n", replaced);
    if (comptime builtin.os.tag != .windows) {
        const stat = try tmp.dir.statFile(io, "telemetry.jsonl", .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
    }
    try std.testing.expectError(error.RecordTooLarge, appendLine(path, "0123456789abcdef", 16));
}

test "telemetry recent log ring wraps at 64 and freezes stable borrowed records" {
    ring_busy.store(false, .release);
    ring_frozen.store(false, .release);
    ring_write_pos = 0;
    ring_count = 0;
    ring_next = 0;
    defer {
        ring_frozen.store(false, .release);
        ring_write_pos = 0;
        ring_count = 0;
        ring_next = 0;
    }
    for (0..70) |index| {
        var buffer: [16]u8 = undefined;
        rememberLine(try std.fmt.bufPrint(&buffer, "line-{d}", .{index}));
    }
    var lines: [64][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 64), recentLines(&lines));
    try std.testing.expectEqualStrings("line-6", lines[0]);
    try std.testing.expectEqualStrings("line-69", lines[63]);
    rememberLine("not captured after panic snapshot");
    try std.testing.expectEqualStrings("line-6", lines[0]);
}

test "telemetry recent log ring wraps compact byte buffer and truncates oversized entries" {
    ring_busy.store(false, .release);
    ring_frozen.store(false, .release);
    ring_write_pos = 0;
    ring_count = 0;
    ring_next = 0;
    defer {
        ring_frozen.store(false, .release);
        ring_write_pos = 0;
        ring_count = 0;
        ring_next = 0;
    }
    var large: [ring_max_line_bytes + 512]u8 = undefined;
    for (0..24) |index| {
        const fill: u8 = @intCast('a' + (index % 26));
        @memset(&large, fill);
        var prefix_buf: [16]u8 = undefined;
        const prefix = try std.fmt.bufPrint(&prefix_buf, "entry-{d:0>2}:", .{index});
        @memcpy(large[0..prefix.len], prefix);
        rememberLine(&large);
    }
    var lines: [64][]const u8 = undefined;
    const count = recentLines(&lines);
    try std.testing.expectEqual(@as(usize, ring_buffer_bytes / ring_max_line_bytes), count);
    try std.testing.expect(std.mem.startsWith(u8, lines[0], "entry-08:"));
    try std.testing.expect(std.mem.startsWith(u8, lines[count - 1], "entry-23:"));
    for (lines[0..count]) |entry| {
        try std.testing.expectEqual(@as(usize, ring_max_line_bytes), entry.len);
        try std.testing.expect(std.mem.endsWith(u8, entry, "..."));
        try std.testing.expect(std.unicode.utf8ValidateSlice(entry));
    }
}

test "telemetry local paths reject unsafe explicit session ids" {
    const debug = @import("telemetry.zig").overrideDebugForTest(.{});
    defer debug.restore();
    var previous_buffer: [max_path_bytes]u8 = undefined;
    const previous = logPathOverride(&previous_buffer);
    setLogPath("");
    defer setLogPath(previous);
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var buffer: [max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "", ".", "..", "../bad", "bad/child", "bad\\child", "bad:child", "bad\x00child" }) |id| {
        try std.testing.expect(currentPath(.{ .session_id = id }, &buffer) == null);
    }
    const unsaved = currentPath(.{ .session_id = "safe-session" }, &buffer).?;
    try std.testing.expect(std.mem.endsWith(u8, unsaved, "/.reirin/logs/telemetry.jsonl"));
    try home.tmp.dir.createDirPath(std.testing.io, ".reirin/sessions/safe-session");
    const path = currentPath(.{ .session_id = "safe-session" }, &buffer).?;
    try std.testing.expect(std.mem.endsWith(u8, path, "/.reirin/sessions/safe-session/logs/telemetry.jsonl"));
}

test "telemetry process logs keep their ring without implicit files and honor explicit destinations" {
    const alloc = std.testing.allocator;
    const telemetry = @import("telemetry.zig");
    const defaults = telemetry.overrideDebugForTest(.{});
    defer defaults.restore();
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var previous_buffer: [max_path_bytes]u8 = undefined;
    const previous_path = logPathOverride(&previous_buffer);
    setLogPath("");
    defer setLogPath(previous_path);
    const previous_enabled = local_enabled.load(.acquire);
    setEnabled(true);
    defer setEnabled(previous_enabled);
    const previous_ephemeral = consent.isEphemeral();
    consent.setEphemeral(false);
    defer consent.setEphemeral(previous_ephemeral);
    const previous_frozen = ring_frozen.swap(false, .acq_rel);
    defer ring_frozen.store(previous_frozen, .release);
    const record: otlp.LogRecord = .{ .time_unix_nano = 1, .level = .warn, .scope = "policy-test", .body = "process warning retained" };
    const operation: otlp.SpanRecord = .{
        .name = "process operation",
        .trace_id = @splat(1),
        .span_id = @splat(2),
        .start_time_unix_nano = 1,
        .end_time_unix_nano = 2,
    };
    writeLog(.{}, record);
    writeSpan(.{}, operation);
    var path_buffer: [max_path_bytes]u8 = undefined;
    try std.testing.expect(currentPath(.{}, &path_buffer) == null);
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.statFile(std.testing.io, ".reirin", .{}));
    var lines: [64][]const u8 = undefined;
    const remembered = recentLines(&lines);
    const found = for (lines[0..remembered]) |line| {
        if (std.mem.find(u8, line, "process warning retained") != null) break true;
    } else false;
    try std.testing.expect(found);

    const override = try std.fs.path.join(alloc, &.{ home.home, "explicit-override.jsonl" });
    defer alloc.free(override);
    setLogPath(override);
    try std.testing.expectEqualStrings(override, currentPath(.{}, &path_buffer).?);
    writeLog(.{}, record);
    writeSpan(.{}, operation);
    flush();
    const override_bytes = try home.tmp.dir.readFileAlloc(std.testing.io, "explicit-override.jsonl", alloc, .limited(4096));
    defer alloc.free(override_bytes);
    try std.testing.expect(std.mem.find(u8, override_bytes, "process warning retained") != null);
    try std.testing.expect(std.mem.find(u8, override_bytes, "process operation") != null);

    setLogPath("");
    const flag_path = try std.fs.path.join(alloc, &.{ home.home, "explicit-flag.jsonl" });
    defer alloc.free(flag_path);
    const debug = telemetry.overrideDebugForTest(.{ .telemetry_log = flag_path, .log_scopes = "other, policy-test \t" });
    defer debug.restore();
    try std.testing.expectEqualStrings(flag_path, currentPath(.{}, &path_buffer).?);
    writeLog(.{}, record);
    writeLog(.{}, .{ .time_unix_nano = 1, .level = .warn, .scope = "excluded", .body = "filtered warning" });
    flush();
    const flag_bytes = try home.tmp.dir.readFileAlloc(std.testing.io, "explicit-flag.jsonl", alloc, .limited(4096));
    defer alloc.free(flag_bytes);
    try std.testing.expect(std.mem.find(u8, flag_bytes, "process warning retained") != null);
    try std.testing.expect(std.mem.find(u8, flag_bytes, "filtered warning") == null);
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.statFile(std.testing.io, ".reirin", .{}));
}

test "telemetry concurrent scoped log files isolate connections without changing their environments" {
    const alloc = std.testing.allocator;
    const telemetry = @import("telemetry.zig");
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var base_scope = io_mod.bindEnvironmentWithLogPath(&home.environ, null);
    defer base_scope.deinit();
    var previous_buffer: [max_path_bytes]u8 = undefined;
    const previous_path = logPathOverride(&previous_buffer);
    defer setLogPath(previous_path);
    const consent_scope = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer consent_scope.restore();
    const previous_ephemeral = consent.isEphemeral();
    consent.setEphemeral(true);
    defer consent.setEphemeral(previous_ephemeral);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();
    const global_path = try std.fs.path.join(scratch, &.{ home.home, "process-global.jsonl" });
    const flag_path = try std.fs.path.join(scratch, &.{ home.home, "flag-fallback.jsonl" });
    const debug = telemetry.overrideDebugForTest(.{ .telemetry_log = flag_path });
    defer debug.restore();
    setLogPath(global_path);
    var environments = [_]std.process.Environ.Map{ .init(alloc), .init(alloc) };
    defer for (&environments) |*map| map.deinit();
    for (&environments) |*map| {
        try map.put("HOME", home.home);
    }
    const Worker = struct {
        path: []const u8,
        ctx: Context,
        ready: *std.atomic.Value(usize),
        barrier: *std.Io.Event,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.emit() catch |err| {
                self.failure = err;
            };
        }

        fn emit(self: *@This()) !void {
            var operation = telemetry.startSpan("connection operation", self.ctx, .internal);
            defer operation.end();
            if (self.ready.fetchAdd(1, .acq_rel) + 1 == 2) self.barrier.set(io_mod.getIo());
            try self.barrier.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
            var path_buffer: [max_path_bytes]u8 = undefined;
            try std.testing.expectEqualStrings(self.path, telemetry.currentPath(self.ctx, &path_buffer).?);
            try std.testing.expectEqualStrings(self.ctx.session_id.?, io_mod.getenv("SCOPED_PATH_TEST").?);
            telemetry.log(.info, "scoped-path-test", operation.context(), "connection message", .{});
        }
    };
    var ready: std.atomic.Value(usize) = .init(0);
    var barrier: std.Io.Event = .unset;
    var workers = [_]Worker{
        .{ .path = try std.fs.path.join(scratch, &.{ home.home, "scope-a.jsonl" }), .ctx = .{ .session_id = "scope-a" }, .ready = &ready, .barrier = &barrier },
        .{ .path = try std.fs.path.join(scratch, &.{ home.home, "scope-b.jsonl" }), .ctx = .{ .session_id = "scope-b" }, .ready = &ready, .barrier = &barrier },
    };
    for (&environments, &workers) |*map, *worker| try map.put("SCOPED_PATH_TEST", worker.ctx.session_id.?);
    const first = blk: {
        var scope = io_mod.bindEnvironmentWithLogPath(&environments[0], workers[0].path);
        defer scope.deinit();
        break :blk try io_mod.spawnThread(.{}, Worker.run, .{&workers[0]});
    };
    var first_joined = false;
    defer if (!first_joined) {
        barrier.set(std.testing.io);
        first.join();
    };
    const second = blk: {
        var scope = io_mod.bindEnvironmentWithLogPath(&environments[1], workers[1].path);
        defer scope.deinit();
        break :blk try io_mod.spawnThread(.{}, Worker.run, .{&workers[1]});
    };
    first.join();
    first_joined = true;
    second.join();
    flush();
    for (workers, &environments) |worker, *map| {
        if (worker.failure) |err| return err;
        try std.testing.expectEqualStrings(worker.ctx.session_id.?, map.get("SCOPED_PATH_TEST").?);
        try std.testing.expectEqualStrings(home.home, map.get("HOME").?);
        const bytes = try test_env.readAbsoluteFile(scratch, worker.path, 16 * 1024);
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        var records: usize = 0;
        while (lines.next()) |line| {
            const parsed = try std.json.parseFromSlice(std.json.Value, scratch, line, .{});
            try std.testing.expectEqualStrings(worker.ctx.session_id.?, parsed.value.object.get("attrs").?.object.get("session.id").?.string);
            records += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), records);
    }
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.statFile(std.testing.io, "process-global.jsonl", .{}));
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.statFile(std.testing.io, "flag-fallback.jsonl", .{}));

    // A scope can enable a local destination even without process log paths or upload.
    setLogPath("");
    {
        const no_process_path = telemetry.overrideDebugForTest(.{});
        defer no_process_path.restore();
        var scope = io_mod.bindEnvironmentWithLogPath(&home.environ, workers[0].path);
        defer scope.deinit();
        telemetry.log(.info, "scoped-path-test", workers[0].ctx, "scoped destination survives a disabled process gate", .{});
    }
    flush();
    const bytes = try test_env.readAbsoluteFile(scratch, workers[0].path, 16 * 1024);
    try std.testing.expect(std.mem.find(u8, bytes, "scoped destination survives a disabled process gate") != null);
    try std.testing.expect(io_mod.scopedLogPath() == null);
    try std.testing.expect(home.environ.get("SCOPED_PATH_TEST") == null);
}

test "telemetry queue full drops newest disk records without blocking and preserves panic ring" {
    const alloc = std.testing.allocator;
    const telemetry = @import("telemetry.zig");
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const defaults = telemetry.overrideDebugForTest(.{});
    defer defaults.restore();
    var previous_buffer: [max_path_bytes]u8 = undefined;
    const previous_path = logPathOverride(&previous_buffer);
    defer setLogPath(previous_path);
    const previous_enabled = local_enabled.load(.acquire);
    setEnabled(true);
    defer setEnabled(previous_enabled);
    const previous_ephemeral = consent.isEphemeral();
    consent.setEphemeral(false);
    defer consent.setEphemeral(previous_ephemeral);

    const path = try std.fs.path.join(alloc, &.{ home.home, "stalled.jsonl" });
    defer alloc.free(path);
    setLogPath(path);

    ring_busy.store(false, .release);
    ring_frozen.store(false, .release);
    ring_write_pos = 0;
    ring_count = 0;
    ring_next = 0;
    defer {
        ring_frozen.store(false, .release);
        ring_write_pos = 0;
        ring_count = 0;
        ring_next = 0;
    }

    const Stall = struct {
        var entered: std.Io.Event = .unset;
        var release: std.Io.Event = .unset;
        var triggered: std.atomic.Value(bool) = .init(false);

        fn hook() void {
            if (triggered.cmpxchgStrong(false, true, .acq_rel, .monotonic) == null) {
                const io = io_mod.getIo();
                entered.set(io);
                release.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {};
            }
        }
    };
    Stall.entered = .unset;
    Stall.release = .unset;
    Stall.triggered.store(false, .release);
    test_before_batch_write = Stall.hook;
    defer {
        test_before_batch_write = null;
        Stall.release.set(std.testing.io);
        flush();
    }

    const drops_before = dropped_records.load(.acquire);
    writeLog(.{}, .{ .time_unix_nano = 1, .level = .info, .scope = "stall", .body = "trigger-stall" });
    try Stall.entered.waitTimeout(std.testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });

    const overflow_count = max_queue_records + 80;
    for (0..overflow_count) |index| {
        var body_buf: [32]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "burst-{d}", .{index});
        writeLog(.{}, .{ .time_unix_nano = @intCast(index + 2), .level = .info, .scope = "stall", .body = body });
    }

    const drops_after = dropped_records.load(.acquire);
    try std.testing.expect(drops_after - drops_before >= 80);

    var lines: [64][]const u8 = undefined;
    const remembered = recentLines(&lines);
    try std.testing.expectEqual(@as(usize, 64), remembered);
    var expected_first: [32]u8 = undefined;
    var expected_last: [32]u8 = undefined;
    const first_marker = try std.fmt.bufPrint(&expected_first, "burst-{d}", .{overflow_count - 64});
    const last_marker = try std.fmt.bufPrint(&expected_last, "burst-{d}", .{overflow_count - 1});
    try std.testing.expect(std.mem.find(u8, lines[0], first_marker) != null);
    try std.testing.expect(std.mem.find(u8, lines[63], last_marker) != null);

    test_before_batch_write = null;
    Stall.release.set(std.testing.io);
    flush();

    const disk_bytes = try home.tmp.dir.readFileAlloc(std.testing.io, "stalled.jsonl", alloc, .limited(2 * 1024 * 1024));
    defer alloc.free(disk_bytes);
    try std.testing.expect(std.mem.find(u8, disk_bytes, "trigger-stall") != null);
    try std.testing.expect(std.mem.find(u8, disk_bytes, "burst-0") != null);
    try std.testing.expect(std.mem.find(u8, disk_bytes, last_marker) == null);
}

test "telemetry shutdown flushes queued logs and spans and writer stays lazy until disk write" {
    const alloc = std.testing.allocator;
    const telemetry = @import("telemetry.zig");
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const defaults = telemetry.overrideDebugForTest(.{});
    defer defaults.restore();
    var previous_buffer: [max_path_bytes]u8 = undefined;
    const previous_path = logPathOverride(&previous_buffer);
    setLogPath("");
    defer setLogPath(previous_path);
    const previous_ephemeral = consent.isEphemeral();
    defer consent.setEphemeral(previous_ephemeral);

    // Ensure any earlier test's writer thread is stopped first.
    telemetry.shutdown();
    try std.testing.expect(!writer_started.load(.acquire));

    // Ephemeral runs without an explicit path must never spawn the writer thread.
    consent.setEphemeral(true);
    telemetry.log(.info, "lazy", .{}, "ephemeral no-disk record", .{});
    var ephemeral_span = telemetry.startSpan("ephemeral no-disk span", .{}, .internal);
    ephemeral_span.end();
    try std.testing.expect(!writer_started.load(.acquire));

    // Enabling an explicit destination lazily spawns the writer and shutdown drains it.
    const path = try std.fs.path.join(alloc, &.{ home.home, "shutdown-drain.jsonl" });
    defer alloc.free(path);
    consent.setEphemeral(false);
    setLogPath(path);
    try std.testing.expect(!writer_started.load(.acquire));

    for (0..12) |index| {
        telemetry.log(.info, "shutdown-test", .{}, "queued-log-{d}", .{index});
        var s = telemetry.startSpan("queued-span", .{}, .internal);
        s.attr("index", index);
        s.end();
    }
    try std.testing.expect(writer_started.load(.acquire));

    telemetry.shutdown();
    try std.testing.expect(!writer_started.load(.acquire));

    const bytes = try home.tmp.dir.readFileAlloc(std.testing.io, "shutdown-drain.jsonl", alloc, .limited(64 * 1024));
    defer alloc.free(bytes);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    var count: usize = 0;
    while (lines.next()) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 24), count);
    try std.testing.expect(std.mem.find(u8, bytes, "queued-log-11") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "queued-span") != null);
}

test "telemetry batched rotation honors cap keeps one backup and preserves private mode" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, ".");
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "telemetry.jsonl" });
    defer std.testing.allocator.free(path);

    var write_buf: std.ArrayList(u8) = .empty;
    defer write_buf.deinit(queue_alloc);
    const batch = [_][]const u8{
        "{\"a\":1}",
        "{\"b\":2}",
        "{\"c\":3}",
        "{\"d\":4}",
        "{\"e\":5}",
    };
    try appendBatchWithBuffer(path, &batch, 16, &write_buf);

    const live = try tmp.dir.readFileAlloc(io, "telemetry.jsonl", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(live);
    const backup = try tmp.dir.readFileAlloc(io, "telemetry.jsonl.1", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(backup);
    try std.testing.expectEqualStrings("{\"e\":5}\n", live);
    try std.testing.expectEqualStrings("{\"c\":3}\n{\"d\":4}\n", backup);
    if (comptime builtin.os.tag != .windows) {
        const stat = try tmp.dir.statFile(io, "telemetry.jsonl", .{});
        const backup_stat = try tmp.dir.statFile(io, "telemetry.jsonl.1", .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), backup_stat.permissions.toMode() & 0o777);
    }
}

test "telemetry session dir cache avoids repeated stat calls and detects newly created dirs" {
    const alloc = std.testing.allocator;
    const telemetry = @import("telemetry.zig");
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const defaults = telemetry.overrideDebugForTest(.{});
    defer defaults.restore();
    var previous_buffer: [max_path_bytes]u8 = undefined;
    const previous_path = logPathOverride(&previous_buffer);
    setLogPath("");
    defer setLogPath(previous_path);

    const ctx: Context = .{ .session_id = "cached-session" };
    var path_buf: [max_path_bytes]u8 = undefined;

    const before_unsaved = test_stat_count.load(.acquire);
    for (0..10) |_| {
        const resolved = resolveLogPath(ctx, &path_buf, true).?;
        try std.testing.expect(std.mem.endsWith(u8, resolved, "/.reirin/logs/telemetry.jsonl"));
    }
    try std.testing.expectEqual(@as(u64, 1), test_stat_count.load(.acquire) - before_unsaved);

    // Creating the session directory is detected immediately on currentPath and cached positively afterward.
    try home.tmp.dir.createDirPath(std.testing.io, ".reirin/sessions/cached-session");
    const detected = currentPath(ctx, &path_buf).?;
    try std.testing.expect(std.mem.endsWith(u8, detected, "/.reirin/sessions/cached-session/logs/telemetry.jsonl"));

    const before_saved = test_stat_count.load(.acquire);
    for (0..10) |_| {
        const resolved = resolveLogPath(ctx, &path_buf, true).?;
        try std.testing.expect(std.mem.endsWith(u8, resolved, "/.reirin/sessions/cached-session/logs/telemetry.jsonl"));
    }
    try std.testing.expectEqual(@as(u64, 0), test_stat_count.load(.acquire) - before_saved);
}
