const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const io_mod = @import("../shared/io.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const session = @import("session.zig");
const session_codec = @import("session_codec.zig");
const session_layout = @import("session_layout.zig");
const session_store = @import("session_store.zig");
const summary_codec = @import("session_summary_codec.zig");
const discovery_projection = @import("session_discovery_projection.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
// Disposable v5 stat-window proofs also bind managed-parent content, including
// empty exclusions; any mismatch falls back to canonical discovery.
const magic = "reirin-resume-catalog-v5\n";
const file_name = ".resume-catalog";
pub const max_bytes = 64 * 1024 * 1024;
pub const max_records = 100_000;
const Fingerprint = [Sha256.digest_length]u8;

pub const Entry = struct {
    fingerprint: ?Fingerprint,
    value: union(enum) { visible: session_store.SessionSummary, excluded: []u8 },

    fn id(self: Entry) []const u8 {
        return switch (self.value) {
            .visible => |summary| summary.id,
            .excluded => |name| name,
        };
    }

    pub fn deinit(self: *Entry, alloc: Allocator) void {
        switch (self.value) {
            .visible => |*summary| summary.deinit(alloc),
            .excluded => |name| mem_utils.free(alloc, name),
        }
        self.* = undefined;
    }
};

const Summary = struct {
    workspace_root: ?[]const u8,
    origin_workspace_root: ?[]const u8,
    title: ?[]const u8,
    preview: ?[]const u8,
    display_metadata_present: bool,
    created_at_ms: i64,
    updated_at_ms: i64,
    history_len: u64,
    language: []const u8,
    has_checkpoint: bool,
    has_managed_children: bool,

    fn from(source: *const session_store.SessionSummary) Summary {
        return .{
            .workspace_root = source.workspace_root,
            .origin_workspace_root = source.origin_workspace_root,
            .title = source.title,
            .preview = source.preview,
            .display_metadata_present = source.display_metadata_present,
            .created_at_ms = source.created_at_ms,
            .updated_at_ms = source.updated_at_ms,
            .history_len = source.history_len,
            .language = source.conversation_language.view(),
            .has_checkpoint = source.has_checkpoint,
            .has_managed_children = source.has_managed_children,
        };
    }

    fn clone(self: Summary, alloc: Allocator, id: []const u8) !session_store.SessionSummary {
        return summary_codec.cloneSessionSummary(alloc, .{
            .id = @constCast(id),
            .workspace_root = if (self.workspace_root) |value| @constCast(value) else null,
            .origin_workspace_root = if (self.origin_workspace_root) |value| @constCast(value) else null,
            .title = if (self.title) |value| @constCast(value) else null,
            .preview = if (self.preview) |value| @constCast(value) else null,
            .display_metadata_present = self.display_metadata_present,
            .created_at_ms = self.created_at_ms,
            .updated_at_ms = self.updated_at_ms,
            .history_len = std.math.cast(usize, self.history_len) orelse return error.InvalidCatalogCache,
            .conversation_language = try session.ConversationLanguage.fromSlice(self.language),
            .has_checkpoint = self.has_checkpoint,
            .has_managed_children = self.has_managed_children,
        });
    }
};

const Row = struct {
    id: []const u8,
    fingerprint: []const u8,
    value: union(enum) {
        visible: Summary,
        excluded: void,
    },
};

/// Owns parsed cache bytes. Reused entries are separately owned by the caller.
pub const Loaded = struct {
    bytes: ?[]u8 = null,
    parsed: ?std.json.Parsed([]Row) = null,
    index: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn deinit(self: *Loaded, alloc: Allocator) void {
        self.index.deinit(alloc);
        if (self.parsed) |*parsed| parsed.deinit();
        if (self.bytes) |bytes| mem_utils.free(alloc, bytes);
        self.* = .{};
    }

    pub fn count(self: *const Loaded) usize {
        return self.index.count();
    }
    pub fn present(self: *const Loaded) bool {
        return self.parsed != null;
    }
    pub fn contains(self: *const Loaded, id: []const u8) bool {
        return self.index.contains(id);
    }

    pub fn load(alloc: Allocator, dir: ?io_mod.VerifiedDir, cancelled: ?*const std.atomic.Value(bool)) !Loaded {
        const root = dir orelse return .{};
        return loadChecked(alloc, root.dir, cancelled) catch |err| switch (err) {
            error.OutOfMemory, error.Cancelled => return err,
            error.FileNotFound => .{},
            else => blk: {
                telemetry.log(.warn, "core", .{}, "session catalog cache ignored err={s}", .{@errorName(err)});
                break :blk .{};
            },
        };
    }

    fn loadChecked(alloc: Allocator, dir: std.Io.Dir, cancelled: ?*const std.atomic.Value(bool)) !Loaded {
        var file = try io_mod.openFileNoFollow(dir, file_name, .{ .follow_symlinks = false, .allow_directory = false, .resolve_beneath = true });
        defer file.close(io_mod.getIo());
        const stat = try file.stat(io_mod.getIo());
        if (stat.kind != .file or stat.nlink > 1 or (@import("builtin").os.tag != .windows and (stat.permissions.toMode() & 0o077) != 0) or stat.size > max_bytes) return error.InvalidCatalogCache;
        const bytes = try alloc.alloc(u8, @intCast(stat.size));
        errdefer mem_utils.free(alloc, bytes);
        var offset: usize = 0;
        while (offset < bytes.len) {
            if (cancelled) |stop| if (stop.load(.acquire)) return error.Cancelled;
            const end = @min(bytes.len, offset + 64 * 1024);
            const read = try file.readPositionalAll(io_mod.getIo(), bytes[offset..end], offset);
            if (read != end - offset) return error.InvalidCatalogCache;
            offset = end;
        }
        if (bytes.len < magic.len + Sha256.digest_length or !std.mem.startsWith(u8, bytes, magic)) return error.InvalidCatalogCache;
        const payload = bytes[magic.len + Sha256.digest_length ..];
        var digest: Fingerprint = undefined;
        Sha256.hash(payload, &digest, .{});
        if (!std.mem.eql(u8, &digest, bytes[magic.len..][0..Sha256.digest_length])) return error.InvalidCatalogCache;
        const parsed = try std.json.parseFromSlice([]Row, alloc, payload, .{ .allocate = .alloc_if_needed, .ignore_unknown_fields = false, .max_value_len = max_bytes });
        errdefer parsed.deinit();
        if (parsed.value.len > max_records) return error.InvalidCatalogCache;
        var index: std.StringHashMapUnmanaged(usize) = .empty;
        errdefer index.deinit(alloc);
        try index.ensureTotalCapacity(alloc, @intCast(parsed.value.len));
        for (parsed.value, 0..) |row, i| {
            if (cancelled) |stop| if (stop.load(.acquire)) return error.Cancelled;
            try session_layout.validateSessionId(row.id);
            if (row.fingerprint.len != 64) return error.InvalidCatalogCache;
            var fingerprint_bytes: Fingerprint = undefined;
            _ = std.fmt.hexToBytes(&fingerprint_bytes, row.fingerprint) catch return error.InvalidCatalogCache;
            if (row.value == .visible) {
                const summary = row.value.visible;
                if (summary.created_at_ms < 0 or summary.updated_at_ms < summary.created_at_ms) return error.InvalidCatalogCache;
                if (summary.history_len == 0 and !summary.has_checkpoint and !summary.has_managed_children) return error.InvalidCatalogCache;
                _ = try session.ConversationLanguage.fromSlice(summary.language);
                _ = std.math.cast(usize, summary.history_len) orelse return error.InvalidCatalogCache;
                if (summary.title) |title| {
                    if (title.len > session_codec.max_session_title_bytes or !std.unicode.utf8ValidateSlice(title)) return error.InvalidCatalogCache;
                }
                for ([_]?[]const u8{ summary.workspace_root, summary.origin_workspace_root }) |root| {
                    if (root) |path| {
                        if (!std.fs.path.isAbsolute(path) or path.len > std.Io.Dir.max_path_bytes) return error.InvalidCatalogCache;
                    }
                }
            }
            const entry = index.getOrPutAssumeCapacity(row.id);
            if (entry.found_existing) return error.InvalidCatalogCache;
            entry.value_ptr.* = i;
        }
        return .{ .bytes = bytes, .parsed = parsed, .index = index };
    }

    pub fn reuse(self: *const Loaded, alloc: Allocator, id: []const u8, fingerprint_value: Fingerprint) !?Entry {
        const position = self.index.get(id) orelse return null;
        const row = self.parsed.?.value[position];
        if (!matches(row, fingerprint_value)) return null;
        return try cloneRow(alloc, row, fingerprint_value);
    }

    /// Clones every visible row into picker summaries, excluding `active_id`.
    /// Rows are NOT revalidated against current on-disk state; the result is
    /// stale evidence for instant paint only, and canonical admission still
    /// re-checks any selection. Caller owns the list and each summary.
    pub fn cloneVisibleSummaries(self: *const Loaded, alloc: Allocator, active_id: ?[]const u8) !std.ArrayList(session_store.SessionSummary) {
        var summaries: std.ArrayList(session_store.SessionSummary) = .empty;
        errdefer {
            for (summaries.items) |*summary| summary.deinit(alloc);
            summaries.deinit(alloc);
        }
        const parsed = self.parsed orelse return summaries;
        for (parsed.value) |row| {
            const summary = switch (row.value) {
                .visible => |*value| value,
                .excluded => continue,
            };
            if (active_id) |active| if (std.mem.eql(u8, active, row.id)) continue;
            var cloned = try summary.clone(alloc, row.id);
            errdefer cloned.deinit(alloc);
            try summaries.append(alloc, cloned);
        }
        return summaries;
    }

    fn matches(row: Row, value: Fingerprint) bool {
        const hex = std.fmt.bytesToHex(value, .lower);
        return std.mem.eql(u8, row.fingerprint, &hex);
    }

    fn cloneRow(alloc: Allocator, row: Row, value: Fingerprint) !Entry {
        return .{ .fingerprint = value, .value = switch (row.value) {
            .visible => |summary| .{ .visible = try summary.clone(alloc, row.id) },
            .excluded => .{ .excluded = try mem_utils.dupe(alloc, row.id) },
        } };
    }
};

/// A narrow cache-writing handle obtained only from a writable app store.
pub const Writer = struct {
    dir: io_mod.VerifiedDir,

    pub fn init(store: session_store.Store) !?Writer {
        if (store.canonical_root.mode != .writable) return null;
        const root = store.canonical_root.sessions orelse return null;
        return .{ .dir = .{ .dir = try root.dir.openDir(io_mod.getIo(), ".", .{ .iterate = true, .follow_symlinks = false }) } };
    }
    pub fn deinit(self: *Writer) void {
        self.dir.close();
    }

    pub fn save(self: *Writer, alloc: Allocator, entries: []const Entry, cancelled: *const std.atomic.Value(bool)) !void {
        if (cancelled.load(.acquire)) return error.Cancelled;
        if (entries.len > max_records) return error.CatalogCacheTooLarge;
        var payload: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&payload);
        payload.writer.writeByte('[') catch return error.OutOfMemory;
        var written: usize = 0;
        for (entries) |*entry| {
            if (cancelled.load(.acquire)) return error.Cancelled;
            const value = entry.fingerprint orelse continue;
            const hex = std.fmt.bytesToHex(value, .lower);
            try writeRow(&payload, &written, .{ .id = entry.id(), .fingerprint = &hex, .value = switch (entry.value) {
                .visible => |*summary| .{ .visible = Summary.from(summary) },
                .excluded => .excluded,
            } });
        }
        payload.writer.writeByte(']') catch return error.OutOfMemory;
        if (cancelled.load(.acquire)) return error.Cancelled;
        var digest: Fingerprint = undefined;
        Sha256.hash(payload.written(), &digest, .{});
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        out.writer.writeAll(magic) catch return error.OutOfMemory;
        out.writer.writeAll(&digest) catch return error.OutOfMemory;
        out.writer.writeAll(payload.written()) catch return error.OutOfMemory;
        try io_mod.durableReplaceVerified(alloc, &self.dir, file_name, out.written());
    }
};

fn writeRow(payload: *std.Io.Writer.Allocating, written: *usize, row: Row) !void {
    if (written.* == max_records) return error.CatalogCacheTooLarge;
    if (written.* != 0) payload.writer.writeByte(',') catch return error.OutOfMemory;
    // This writer is memory-only: WriteFailed means allocation exhaustion.
    std.json.Stringify.value(row, .{}, &payload.writer) catch return error.OutOfMemory;
    written.* += 1;
    if (payload.written().len > max_bytes - magic.len - Sha256.digest_length - 1) return error.CatalogCacheTooLarge;
}

/// Reports whether a persisted catalog exists, without parsing it. Callers use
/// this to decide whether warming the catalog is worth any work at all.
pub fn catalogFileExists(sessions: ?io_mod.VerifiedDir) bool {
    const root = sessions orelse return false;
    const stat = root.dir.statFile(io_mod.getIo(), file_name, .{ .follow_symlinks = false }) catch |err| {
        if (err != error.FileNotFound) telemetry.log(.warn, "core", .{}, "session catalog probe failed err={s}", .{@errorName(err)});
        return false;
    };
    return stat.kind == .file;
}

/// Stats are freshness evidence only. Cache misses still use canonical discovery and admission.
pub fn fingerprint(dir: std.Io.Dir, id: []const u8) !?Fingerprint {
    try session_layout.validateSessionId(id);
    const before = (try statOptional(dir, id)) orelse return null;
    if (before.kind != .directory) return null;
    var digest = Sha256.init(.{});
    addStat(&digest, before);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const session_path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ id, "session.json" });
    const session_stat = (try statOptional(dir, session_path)) orelse return null;
    if (session_stat.kind != .file or session_stat.nlink != 1) return null;
    addStat(&digest, session_stat);
    // Absence of events.jsonl is part of the proof: a later appearance must
    // invalidate a cached row.
    const events_path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ id, "events.jsonl" });
    if (try statOptional(dir, events_path)) |stat| {
        if (stat.kind != .file or stat.nlink != 1) return null;
        digest.update(&.{1});
        addStat(&digest, stat);
    } else digest.update(&.{0});
    // Classification also observes authority, display, recovery and tree state.
    // Bind sidecar absence as well as updates so excluded empty sessions become
    // visible as soon as their first sequence-bound recovery is published.
    for ([_][]const u8{ "authority.json", "authority.pending.json", "display.json", "recovery.json", "tree-head", discovery_projection.file_name }) |name| {
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}", .{ id, name });
        if (try statOptional(dir, path)) |stat| {
            if (stat.kind != .file or stat.nlink != 1) return null;
            digest.update(&.{1});
            addStat(&digest, stat);
        } else digest.update(&.{0});
    }
    const child_path = try std.fmt.bufPrint(&path_buffer, "{s}/subagent", .{id});
    const child = try statOptional(dir, child_path);
    if (child) |stat| {
        if (stat.kind != .directory) return null;
        digest.update(&.{1});
        addStat(&digest, stat);
        for ([_][]const u8{ "owner.json", "children.json" }) |name| {
            const path = try std.fmt.bufPrint(&path_buffer, "{s}/subagent/{s}", .{ id, name });
            if (try statOptional(dir, path)) |marker| {
                if (marker.kind != .file or marker.nlink != 1) return null;
                digest.update(&.{1});
                addStat(&digest, marker);
            } else digest.update(&.{0});
        }
    } else digest.update(&.{0});
    const after = (try statOptional(dir, id)) orelse return null;
    if (!sameStat(before, after)) return null;
    var value: Fingerprint = undefined;
    digest.final(&value);
    return value;
}

fn statOptional(dir: std.Io.Dir, path: []const u8) !?std.Io.File.Stat {
    return dir.statFile(io_mod.getIo(), path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => err,
    };
}

fn sameStat(a: std.Io.File.Stat, b: std.Io.File.Stat) bool {
    return a.inode == b.inode and a.nlink == b.nlink and a.kind == b.kind and a.size == b.size and
        a.permissions == b.permissions and a.mtime.nanoseconds == b.mtime.nanoseconds and a.ctime.nanoseconds == b.ctime.nanoseconds;
}

fn addStat(hash: *Sha256, stat: std.Io.File.Stat) void {
    const inode: @Int(.unsigned, @bitSizeOf(std.Io.File.INode)) = @bitCast(stat.inode);
    const values = [_]u128{ inode, stat.nlink, stat.size, @intFromEnum(stat.kind), @intFromEnum(stat.permissions), @bitCast(@as(i128, stat.mtime.nanoseconds)), @bitCast(@as(i128, stat.ctime.nanoseconds)) };
    var bytes: [16]u8 = undefined;
    for (values) |value| {
        std.mem.writeInt(u128, &bytes, value, .little);
        hash.update(&bytes);
    }
}

test "catalog cache round trips owned rows and ignores incomplete observations" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var writer = Writer{ .dir = .{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) } };
    defer writer.deinit();
    var entries = [_]Entry{
        .{ .fingerprint = @splat(1), .value = .{ .visible = try summary_codec.cloneSessionSummary(alloc, .{
            .id = @constCast("visible"),
            .workspace_root = @constCast("/workspace"),
            .origin_workspace_root = @constCast("/origin"),
            .title = @constCast("Saved title"),
            .created_at_ms = 1,
            .updated_at_ms = 2,
            .history_len = 3,
            .conversation_language = .literal("en"),
        }) } },
        .{ .fingerprint = @splat(2), .value = .{ .excluded = try alloc.dupe(u8, "private") } },
        .{ .fingerprint = null, .value = .{ .excluded = try alloc.dupe(u8, "temporary-failure") } },
    };
    defer for (&entries) |*entry| entry.deinit(alloc);
    var stopped = std.atomic.Value(bool).init(false);
    try writer.save(alloc, &entries, &stopped);
    var loaded = try Loaded.load(alloc, writer.dir, null);
    defer loaded.deinit(alloc);
    try std.testing.expect(loaded.present());
    try std.testing.expectEqual(@as(usize, 2), loaded.count());
    try std.testing.expect(!loaded.contains("temporary-failure"));
    var visible = (try loaded.reuse(alloc, "visible", @splat(1))).?;
    defer visible.deinit(alloc);
    try std.testing.expectEqualStrings("Saved title", visible.value.visible.title.?);
    try std.testing.expectEqual(@as(usize, 3), visible.value.visible.history_len);
    try std.testing.expect((try loaded.reuse(alloc, "visible", @splat(3))) == null);
    var excluded = (try loaded.reuse(alloc, "private", @splat(2))).?;
    defer excluded.deinit(alloc);
    try std.testing.expectEqualStrings("private", excluded.value.excluded);
    stopped.store(true, .release);
    try std.testing.expectError(error.Cancelled, writer.save(alloc, &.{}, &stopped));
    var retained = try Loaded.load(alloc, writer.dir, null);
    defer retained.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), retained.count());
}

test "catalog cache corruption and duplicate identifiers require rebuilding" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var writer = Writer{ .dir = .{ .dir = try tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true }) } };
    defer writer.deinit();
    const duplicate = Entry{ .fingerprint = @splat(4), .value = .{ .excluded = @constCast("duplicate") } };
    var stopped = std.atomic.Value(bool).init(false);
    try writer.save(alloc, &.{ duplicate, duplicate }, &stopped);
    var invalid = try Loaded.load(alloc, writer.dir, null);
    defer invalid.deinit(alloc);
    try std.testing.expect(!invalid.present());
    try io_mod.durableReplaceVerified(alloc, &writer.dir, file_name, "corrupt cache");
    var corrupt = try Loaded.load(alloc, writer.dir, null);
    defer corrupt.deinit(alloc);
    try std.testing.expect(!corrupt.present());
}

fn fingerprintTestSource(dir: std.Io.Dir, id: []const u8) !void {
    try dir.createDir(io_mod.getIo(), id, io_mod.private_dir_permissions);
    var child = try dir.openDir(io_mod.getIo(), id, .{});
    defer child.close(io_mod.getIo());
    for ([_][]const u8{ "session.json", "events.jsonl" }) |name| {
        var file = try child.createFile(io_mod.getIo(), name, .{ .permissions = io_mod.private_file_permissions });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "{}\n");
    }
}

test "catalog fingerprint binds authority fence display sidecar and missing event log" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "session");
    {
        var file = try tmp.dir.createFile(std.testing.io, "session/session.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{}\n");
    }
    // A session without an event log still has a fingerprint.
    const without_events = (try fingerprint(tmp.dir, "session")).?;
    try std.testing.expectEqual(without_events, (try fingerprint(tmp.dir, "session")).?);
    // A later appearance of events.jsonl invalidates the observation.
    {
        var file = try tmp.dir.createFile(std.testing.io, "session/events.jsonl", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{}\n");
    }
    const with_events = (try fingerprint(tmp.dir, "session")).?;
    try std.testing.expect(!std.mem.eql(u8, &without_events, &with_events));
    // Adding or removing the authority marker, fence, or display sidecar must
    // invalidate the observation even when session.json and events.jsonl are
    // untouched.
    for ([_][]const u8{ "authority.json", "authority.pending.json", "display.json" }) |name| {
        const path = try std.fmt.allocPrint(std.testing.allocator, "session/{s}", .{name});
        defer std.testing.allocator.free(path);
        const absent = (try fingerprint(tmp.dir, "session")).?;
        var file = try tmp.dir.createFile(std.testing.io, path, .{});
        try file.writeStreamingAll(std.testing.io, "{}\n");
        file.close(std.testing.io);
        const present = (try fingerprint(tmp.dir, "session")).?;
        try std.testing.expect(!std.mem.eql(u8, &absent, &present));
        try tmp.dir.deleteFile(std.testing.io, path);
    }
}

test "catalog fingerprints invalidate recovery appearance updates and deletion" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try fingerprintTestSource(tmp.dir, "recovery");
    var dir = try tmp.dir.openDir(std.testing.io, "recovery", .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(std.testing.io);
    const absent = (try fingerprint(tmp.dir, "recovery")).?;
    var file = try dir.createFile(std.testing.io, "recovery.json", .{ .read = true, .permissions = io_mod.private_file_permissions });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, "first checkpoint");
    const present = (try fingerprint(tmp.dir, "recovery")).?;
    try std.testing.expect(!std.mem.eql(u8, &absent, &present));
    const parent = try dir.stat(std.testing.io);
    try file.writePositionalAll(std.testing.io, "updated checkpoint with steering", 0);
    try std.testing.expect(sameStat(parent, try dir.stat(std.testing.io)));
    const changed = (try fingerprint(tmp.dir, "recovery")).?;
    try std.testing.expect(!std.mem.eql(u8, &present, &changed));
    var verified = io_mod.VerifiedDir{ .dir = dir };
    try io_mod.durableReplaceVerified(alloc, &verified, "recovery.json", "atomic replacement");
    const replaced = (try fingerprint(tmp.dir, "recovery")).?;
    try std.testing.expect(!std.mem.eql(u8, &changed, &replaced));
    try dir.deleteFile(std.testing.io, "recovery.json");
    try std.testing.expect(!std.mem.eql(u8, &replaced, &(try fingerprint(tmp.dir, "recovery")).?));
    try dir.createDir(std.testing.io, "recovery.json", io_mod.private_dir_permissions);
    try std.testing.expect((try fingerprint(tmp.dir, "recovery")) == null);
    try dir.deleteDir(std.testing.io, "recovery.json");
    if (@import("builtin").os.tag != .windows) {
        try dir.symLink(std.testing.io, "events.jsonl", "recovery.json", .{});
        try std.testing.expect((try fingerprint(tmp.dir, "recovery")) == null);
    }
}

test "catalog picker fingerprint binds in-place parent registry changes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "parent/subagent");
    {
        var file = try tmp.dir.createFile(std.testing.io, "parent/session.json", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{}\n");
    }
    var child = try tmp.dir.openDir(std.testing.io, "parent/subagent", .{});
    defer child.close(std.testing.io);
    for ([_][]const u8{"children.json"}) |name| {
        const absent = (try fingerprint(tmp.dir, "parent")).?;
        var file = try child.createFile(std.testing.io, name, .{ .read = true });
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "empty");
        try file.setTimestamps(std.testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = std.time.ns_per_s } } });
        const present = (try fingerprint(tmp.dir, "parent")).?;
        try std.testing.expect(!std.mem.eql(u8, &absent, &present));
        const directory = try child.stat(std.testing.io);
        try file.writePositionalAll(std.testing.io, "managed children", 0);
        try file.setTimestamps(std.testing.io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 2 * std.time.ns_per_s } } });
        try std.testing.expect(sameStat(directory, try child.stat(std.testing.io)));
        const changed = (try fingerprint(tmp.dir, "parent")).?;
        try std.testing.expect(!std.mem.eql(u8, &present, &changed));
        try child.deleteFile(std.testing.io, name);
        try std.testing.expect(!std.mem.eql(u8, &changed, &(try fingerprint(tmp.dir, "parent")).?));
    }
}

test "catalog fingerprint detects event appends and child directory permissions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "session/subagent");
    for ([_][]const u8{ "session/session.json", "session/events.jsonl" }) |path| {
        var file = try tmp.dir.createFile(std.testing.io, path, .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "{}\n");
    }
    const first = (try fingerprint(tmp.dir, "session")).?;
    var events = try tmp.dir.openFile(std.testing.io, "session/events.jsonl", .{ .mode = .read_write });
    defer events.close(std.testing.io);
    try events.writePositionalAll(std.testing.io, "more\n", 3);
    const appended = (try fingerprint(tmp.dir, "session")).?;
    try std.testing.expect(!std.mem.eql(u8, &first, &appended));
    if (@import("builtin").os.tag != .windows) {
        var child = try tmp.dir.openDir(std.testing.io, "session/subagent", .{ .iterate = true });
        defer child.close(std.testing.io);
        try child.setPermissions(std.testing.io, io_mod.private_dir_permissions);
        const private = (try fingerprint(tmp.dir, "session")).?;
        try child.setPermissions(std.testing.io, .fromMode(0o755));
        const changed = (try fingerprint(tmp.dir, "session")).?;
        try std.testing.expect(!std.mem.eql(u8, &private, &changed));
    }
}
