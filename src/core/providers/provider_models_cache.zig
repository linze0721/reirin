//! Shared in-memory and disk cache for configured-provider model listings.
//! Keys are SHA-256 hashes of protocol, listing URL, auth mode, and optional
//! credential so secrets never touch disk and credential changes isolate views.
const std = @import("std");
const builtin = @import("builtin");
const mem_utils = @import("../shared/mem_utils.zig");
const collections = @import("../shared/collections.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const test_config = @import("../config/test_config.zig");
const telemetry = @import("../telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;

const cache_dir_name = "cache";
const cache_file_name = "provider-models.json";
const cache_version: u8 = 1;
pub const fresh_ttl_seconds: i64 = 10 * 60;
pub const stale_ttl_seconds: i64 = 24 * 60 * 60;
const max_entries: usize = 64;
const max_cache_bytes: usize = 4 * 1024 * 1024;
const max_ids_per_entry: usize = 4096;

pub const Key = [64]u8;

pub const LookupResult = struct {
    /// Owned model IDs; caller frees with `collections.freeStringList`.
    ids: std.ArrayList([]u8),
    /// True when the entry is within `fresh_ttl_seconds`.
    fresh: bool,
};

const Entry = struct {
    fetched: i64,
    ids: [][]u8,

    fn deinit(self: Entry, alloc: Allocator) void {
        for (self.ids) |id| mem_utils.free(alloc, id);
        alloc.free(self.ids);
    }
};

const Store = struct {
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    loaded_home: ?[]u8 = null,

    fn deinit(self: *Store, alloc: Allocator) void {
        var it = self.entries.iterator();
        while (it.next()) |item| {
            mem_utils.free(alloc, item.key_ptr.*);
            item.value_ptr.deinit(alloc);
        }
        self.entries.deinit(alloc);
        if (self.loaded_home) |home| mem_utils.free(alloc, home);
        self.* = .{};
    }

    fn resetForHome(self: *Store, alloc: Allocator, home: ?[]const u8) Allocator.Error!void {
        if (self.loaded_home) |existing| {
            if (home) |next| {
                if (std.mem.eql(u8, existing, next)) return;
            }
            self.deinit(alloc);
        } else if (home == null) {
            return;
        }
        if (home) |next| {
            self.loaded_home = try mem_utils.dupe(alloc, next);
            try self.loadFromDisk(alloc, next);
        }
    }

    fn loadFromDisk(self: *Store, alloc: Allocator, home: []const u8) !void {
        const path = cachePath(alloc, home) catch |err| switch (err) {
            error.InvalidPath => return,
            error.OutOfMemory => return error.OutOfMemory,
        };
        defer mem_utils.free(alloc, path);
        const zio = io_mod.getIo();
        var file = std.Io.Dir.openFileAbsolute(zio, path, .{}) catch |err| {
            if (err != error.FileNotFound) telemetry.log(.warn, "catalog", .{}, "provider model cache open failed err={s}", .{@errorName(err)});
            return;
        };
        defer file.close(zio);
        const bytes = io_mod.readFileToEnd(alloc, &file, max_cache_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                telemetry.log(.warn, "catalog", .{}, "provider model cache read failed err={s}", .{@errorName(err)});
                return;
            },
        };
        defer mem_utils.free(alloc, bytes);
        try self.parseInto(alloc, bytes);
    }

    fn parseInto(self: *Store, alloc: Allocator, bytes: []const u8) Allocator.Error!void {
        const DiskEntry = struct {
            fetched: ?i64 = null,
            ids: ?[]const []const u8 = null,
        };
        const DiskFile = struct {
            version: ?u8 = null,
            entries: ?std.json.ArrayHashMap(DiskEntry) = null,
        };

        var scratch: std.heap.ArenaAllocator = .init(alloc);
        defer scratch.deinit();
        const parsed = std.json.parseFromSliceLeaky(DiskFile, scratch.allocator(), bytes, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_if_needed,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                telemetry.log(.warn, "catalog", .{}, "provider model cache parse failed err={s}", .{@errorName(err)});
                return;
            },
        };
        if (parsed.version != cache_version) return;
        const entries = parsed.entries orelse return;
        var it = entries.map.iterator();
        while (it.next()) |item| {
            const key = item.key_ptr.*;
            if (key.len != 64) continue;
            const fetched = item.value_ptr.fetched orelse continue;
            const ids = item.value_ptr.ids orelse continue;
            if (ids.len == 0 or ids.len > max_ids_per_entry) continue;
            if (self.entries.get(key)) |existing| {
                if (existing.fetched >= fetched) continue;
            }
            try self.putEntry(alloc, key, fetched, ids);
        }
    }

    fn putEntry(self: *Store, alloc: Allocator, key: []const u8, fetched: i64, ids: []const []const u8) Allocator.Error!void {
        if (ids.len == 0) return;
        const count = @min(ids.len, max_ids_per_entry);
        const owned_ids = try alloc.alloc([]u8, count);
        var built: usize = 0;
        errdefer {
            for (owned_ids[0..built]) |id| mem_utils.free(alloc, id);
            alloc.free(owned_ids);
        }
        for (ids[0..count]) |id| {
            owned_ids[built] = try mem_utils.dupe(alloc, id);
            built += 1;
        }

        if (self.entries.getPtr(key)) |existing| {
            existing.deinit(alloc);
            existing.* = .{ .fetched = fetched, .ids = owned_ids };
            return;
        }
        if (self.entries.count() >= max_entries) self.evictOldest(alloc);
        const owned_key = try mem_utils.dupe(alloc, key);
        errdefer mem_utils.free(alloc, owned_key);
        try self.entries.put(alloc, owned_key, .{ .fetched = fetched, .ids = owned_ids });
    }

    fn evictOldest(self: *Store, alloc: Allocator) void {
        if (self.entries.count() == 0) return;
        const keys = self.entries.keys();
        const values = self.entries.values();
        var oldest_idx: usize = 0;
        for (values[1..], 1..) |entry, idx| {
            if (entry.fetched < values[oldest_idx].fetched) oldest_idx = idx;
        }
        const key = keys[oldest_idx];
        const value = values[oldest_idx];
        self.entries.swapRemoveAt(oldest_idx);
        mem_utils.free(alloc, key);
        value.deinit(alloc);
    }

    fn lookup(self: *const Store, alloc: Allocator, key: []const u8, now: i64) Allocator.Error!?LookupResult {
        const entry = self.entries.get(key) orelse return null;
        const age = now - entry.fetched;
        if (age < 0 or age >= stale_ttl_seconds or entry.ids.len == 0) return null;
        var out: std.ArrayList([]u8) = .empty;
        errdefer collections.freeStringList(alloc, &out);
        try out.ensureTotalCapacity(alloc, entry.ids.len);
        for (entry.ids) |id| out.appendAssumeCapacity(try mem_utils.dupe(alloc, id));
        return .{ .ids = out, .fresh = age < fresh_ttl_seconds };
    }

    fn renderJson(self: *const Store, alloc: Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("version");
        try json.write(cache_version);
        try json.objectField("entries");
        try json.beginObject();
        var it = self.entries.iterator();
        while (it.next()) |item| {
            try json.objectField(item.key_ptr.*);
            try json.beginObject();
            try json.objectField("fetched");
            try json.write(item.value_ptr.fetched);
            try json.objectField("ids");
            try json.write(item.value_ptr.ids);
            try json.endObject();
        }
        try json.endObject();
        try json.endObject();
        return out.toOwnedSlice();
    }
};

var global_mutex: std.Io.Mutex = .init;
var global_store: Store = .{};

pub fn makeKey(protocol: []const u8, models_url: []const u8, auth_kind: []const u8, token: ?[]const u8) Key {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(protocol);
    hasher.update("\x00");
    hasher.update(models_url);
    hasher.update("\x00");
    hasher.update(auth_kind);
    hasher.update("\x00");
    if (token) |value| {
        hasher.update("1\x00");
        hasher.update(value);
    } else {
        hasher.update("0");
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn nowSeconds() i64 {
    return @divFloor(io_mod.milliTimestamp(), 1000);
}

fn cachePath(alloc: Allocator, home: []const u8) ![]u8 {
    if (!std.fs.path.isAbsolute(home)) return error.InvalidPath;
    return std.fs.path.join(alloc, &.{ home, profile_paths.root_dir_name, cache_dir_name, cache_file_name });
}

/// Non-blocking lookup in the process-wide cache (lazily hydrated once from
/// `~/.reirin/cache/provider-models.json`). Never performs network I/O.
pub fn lookup(alloc: Allocator, key: *const Key) Allocator.Error!?LookupResult {
    if (comptime builtin.is_test) return null;
    const home = io_mod.getenv("HOME");
    const zio = io_mod.getIo();
    global_mutex.lockUncancelable(zio);
    defer global_mutex.unlock(zio);
    global_store.resetForHome(std.heap.smp_allocator, home) catch {};
    return global_store.lookup(alloc, key, nowSeconds());
}

/// Records a successful non-empty model listing in memory and best-effort persists
/// it under `~/.reirin/cache/provider-models.json`.
pub fn store(key: *const Key, ids: []const []const u8) void {
    if (comptime builtin.is_test) return;
    if (ids.len == 0) return;
    const home = io_mod.getenv("HOME");
    const now = nowSeconds();
    const zio = io_mod.getIo();
    const store_alloc = std.heap.smp_allocator;

    global_mutex.lockUncancelable(zio);
    defer global_mutex.unlock(zio);
    global_store.resetForHome(store_alloc, home) catch {};
    global_store.putEntry(store_alloc, key, now, ids) catch return;

    if (home) |home_dir| {
        writeDisk(store_alloc, home_dir, &global_store) catch |err| {
            telemetry.log(.warn, "catalog", .{}, "provider model cache write failed err={s}", .{@errorName(err)});
        };
    }
}

fn writeDisk(alloc: Allocator, home: []const u8, store_ref: *const Store) !void {
    if (test_config.get().fail_on_durable_mutation orelse false) return;
    const path = try cachePath(alloc, home);
    defer mem_utils.free(alloc, path);
    const zio = io_mod.getIo();
    const private_dir = io_mod.private_dir_permissions;
    const root = try std.fs.path.join(alloc, &.{ home, profile_paths.root_dir_name });
    defer mem_utils.free(alloc, root);
    std.Io.Dir.createDirAbsolute(zio, root, private_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const dir_path = std.fs.path.dirname(path).?;
    std.Io.Dir.createDirAbsolute(zio, dir_path, private_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    var dir = try std.Io.Dir.openDirAbsolute(zio, dir_path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(zio);
    try dir.setPermissions(zio, private_dir);

    const text = try store_ref.renderJson(alloc);
    defer mem_utils.free(alloc, text);
    var random_bytes: [8]u8 = undefined;
    zio.random(&random_bytes);
    const temp_name = try std.fmt.allocPrint(alloc, ".{s}.tmp.{s}", .{ cache_file_name, std.fmt.bytesToHex(random_bytes, .lower) });
    defer mem_utils.free(alloc, temp_name);
    var renamed = false;
    defer if (!renamed) dir.deleteFile(zio, temp_name) catch {};
    {
        var file = try dir.createFile(zio, temp_name, .{ .exclusive = true, .permissions = io_mod.private_file_permissions });
        defer file.close(zio);
        try file.setPermissions(zio, io_mod.private_file_permissions);
        try file.writeStreamingAll(zio, text);
    }
    try std.Io.Dir.rename(dir, temp_name, dir, cache_file_name, zio);
    renamed = true;
}

test "provider model cache key isolates protocol, url, auth, and credential without leaking secrets" {
    const a = makeKey("openai-responses", "https://example.com/v1/models", "bearer", "secret-alpha");
    const b = makeKey("openai-responses", "https://example.com/v1/models", "bearer", "secret-beta");
    const c = makeKey("openai-responses", "https://example.com/v1/models", "bearer", null);
    const d = makeKey("anthropic-messages", "https://example.com/v1/models", "bearer", "secret-alpha");
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    try std.testing.expect(!std.mem.eql(u8, &a, &c));
    try std.testing.expect(!std.mem.eql(u8, &a, &d));
    try std.testing.expect(std.mem.find(u8, &a, "secret") == null);
}

test "provider model cache round-trips disk persistence, respects fresh/stale/expired TTL, and evicts oldest" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const key = makeKey("openai-chat-completions", "https://example.com/v1/models", "bearer", "token-1");
    {
        var s: Store = .{};
        defer s.deinit(alloc);
        try s.putEntry(alloc, &key, 10_000, &.{ "model-a", "model-b" });
        try writeDisk(alloc, home, &s);
    }

    var reloaded: Store = .{};
    defer reloaded.deinit(alloc);
    try reloaded.resetForHome(alloc, home);

    var fresh = (try reloaded.lookup(alloc, &key, 10_000 + fresh_ttl_seconds - 1)).?;
    defer collections.freeStringList(alloc, &fresh.ids);
    try std.testing.expect(fresh.fresh);
    try std.testing.expectEqual(@as(usize, 2), fresh.ids.items.len);
    try std.testing.expectEqualStrings("model-a", fresh.ids.items[0]);
    try std.testing.expectEqualStrings("model-b", fresh.ids.items[1]);

    var stale = (try reloaded.lookup(alloc, &key, 10_000 + fresh_ttl_seconds)).?;
    defer collections.freeStringList(alloc, &stale.ids);
    try std.testing.expect(!stale.fresh);

    try std.testing.expect(try reloaded.lookup(alloc, &key, 10_000 + stale_ttl_seconds) == null);

    // Eviction keeps entry count bounded at max_entries and removes the oldest timestamp.
    var bounded: Store = .{};
    defer bounded.deinit(alloc);
    for (0..max_entries + 3) |i| {
        var buf: [32]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "https://e.test/{d}", .{i});
        const k = makeKey("openai-chat-completions", url, "none", null);
        try bounded.putEntry(alloc, &k, @intCast(1000 + i), &.{"m"});
    }
    try std.testing.expectEqual(max_entries, bounded.entries.count());
    const oldest_key = makeKey("openai-chat-completions", "https://e.test/0", "none", null);
    try std.testing.expect(try bounded.lookup(alloc, &oldest_key, 1100) == null);
    const newest_key = makeKey("openai-chat-completions", "https://e.test/66", "none", null);
    var newest = (try bounded.lookup(alloc, &newest_key, 1100)).?;
    defer collections.freeStringList(alloc, &newest.ids);
    try std.testing.expect(newest.fresh);
}
