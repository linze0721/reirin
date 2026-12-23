//! Bounded, in-memory ownership of blob/image payload bytes; never performs I/O.
//! The host BlobStore supplies synchronization for every operation. A pinned
//! view may outlive the Store mutex lock, but must be unpinned under that mutex.
//! Cache keys are copied; payload allocations are transferred without copying.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Default resident payload budget: 64 MiB. Metadata is not charged to this
/// budget. Larger blobs must be streamed by the Store outside this cache.
pub const default_limit_bytes: usize = 64 * 1024 * 1024;

/// Bytes remain valid until the caller's matching Cache.unpin(key).
pub const BorrowedView = struct {
    bytes: []const u8,
};

/// Externally synchronized byte cache. Only unpinned entries are on the LRU
/// list, oldest first. A final unpin makes the entry most recently used, so
/// eviction never scans pinned entries or unrelated Store metadata. Lookups,
/// pin/unpin, and each eviction take O(1) expected time (apart from key hashing).
pub const Cache = struct {
    alloc: Allocator,
    limit: usize,
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,
    unpinned_lru: std.DoublyLinkedList = .{},
    resident_bytes: usize = 0,
    pinned_bytes: usize = 0,

    const Entry = struct {
        key: []u8,
        bytes: []u8,
        pin_count: usize = 0,
        node: std.DoublyLinkedList.Node = .{},
    };

    pub fn init(alloc: Allocator, limit: usize) Cache {
        return .{ .alloc = alloc, .limit = limit };
    }

    /// All borrowed views must have been unpinned before destroying the cache.
    pub fn deinit(self: *Cache) void {
        var iterator = self.entries.valueIterator();
        while (iterator.next()) |value| {
            const entry = value.*;
            std.debug.assert(entry.pin_count == 0);
            self.alloc.free(entry.bytes);
            self.alloc.free(entry.key);
            self.alloc.destroy(entry);
        }
        self.entries.deinit(self.alloc);
        self.* = undefined;
    }

    /// Each successful pin requires one unpin with the same key. A miss does
    /// not change the cache. Payloads are immutable for their entire residency.
    pub fn pin(self: *Cache, key: []const u8) ?BorrowedView {
        const entry = self.entries.get(key) orelse return null;
        if (entry.pin_count == 0) {
            self.unpinned_lru.remove(&entry.node);
            self.pinned_bytes += entry.bytes.len;
        }
        entry.pin_count += 1;
        return .{ .bytes = entry.bytes };
    }

    /// The caller must hold a matching pin. The last release returns the entry
    /// to the most-recently-used end of the evictable list.
    pub fn unpin(self: *Cache, key: []const u8) void {
        const entry = self.entries.get(key) orelse unreachable;
        std.debug.assert(entry.pin_count != 0);
        entry.pin_count -= 1;
        if (entry.pin_count == 0) {
            self.pinned_bytes -= entry.bytes.len;
            self.unpinned_lru.append(&entry.node);
        }
    }

    /// Transfers owned_bytes, allocated with this cache's allocator, only on
    /// true. False means duplicate key, oversized payload, or insufficient room
    /// after accounting for pins; the caller retains the allocation on false
    /// or error. Neither case evicts entries. Keys are copied, payloads are not.
    pub fn insert(self: *Cache, key: []const u8, owned_bytes: []u8) Allocator.Error!bool {
        if (self.entries.contains(key)) return false;
        if (owned_bytes.len > self.limit - self.pinned_bytes) return false;

        // Finish every fallible allocation before evicting or taking ownership.
        const entry = try self.alloc.create(Entry);
        errdefer self.alloc.destroy(entry);
        const owned_key = try self.alloc.dupe(u8, key);
        errdefer self.alloc.free(owned_key);
        try self.entries.ensureUnusedCapacity(self.alloc, 1);

        const remaining_budget = self.limit - owned_bytes.len;
        while (self.resident_bytes > remaining_budget) {
            const oldest = self.unpinned_lru.first.?;
            const evicted: *Entry = @alignCast(@fieldParentPtr("node", oldest));
            self.discard(evicted);
        }

        entry.* = .{ .key = owned_key, .bytes = owned_bytes };
        self.entries.putAssumeCapacityNoClobber(owned_key, entry);
        self.unpinned_lru.append(&entry.node);
        self.resident_bytes += owned_bytes.len;
        return true;
    }

    /// Returns false for an absent or pinned key. Removal never invalidates an
    /// outstanding view and performs no allocation or I/O.
    pub fn remove(self: *Cache, key: []const u8) error{}!bool {
        const entry = self.entries.get(key) orelse return false;
        if (entry.pin_count != 0) return false;
        self.discard(entry);
        return true;
    }

    /// Includes pinned and unpinned payloads, always at most the configured limit.
    pub fn residentBytes(self: *const Cache) usize {
        return self.resident_bytes;
    }

    fn discard(self: *Cache, entry: *Entry) void {
        std.debug.assert(entry.pin_count == 0);
        self.unpinned_lru.remove(&entry.node);
        const removed = self.entries.remove(entry.key);
        std.debug.assert(removed);
        self.resident_bytes -= entry.bytes.len;
        self.alloc.free(entry.bytes);
        self.alloc.free(entry.key);
        self.alloc.destroy(entry);
    }
};

fn insertTestBytes(cache: *Cache, key: []const u8, bytes: []const u8) !void {
    const owned = try cache.alloc.dupe(u8, bytes);
    var transferred = false;
    defer if (!transferred) cache.alloc.free(owned);
    transferred = try cache.insert(key, owned);
    try std.testing.expect(transferred);
}

test "blob cache evicts least recently used unpinned bytes" {
    var cache = Cache.init(std.testing.allocator, 6);
    defer cache.deinit();
    try insertTestBytes(&cache, "blob-a", "aa");
    try insertTestBytes(&cache, "blob-b", "bb");
    try insertTestBytes(&cache, "image-c", "cc");

    const a = cache.pin("blob-a").?;
    try std.testing.expectEqualStrings("aa", a.bytes);
    cache.unpin("blob-a");
    try insertTestBytes(&cache, "blob-d", "dd");
    try std.testing.expect(cache.pin("blob-b") == null);
    try std.testing.expectEqual(@as(usize, 6), cache.residentBytes());

    const c = cache.pin("image-c").?;
    try std.testing.expectEqualStrings("cc", c.bytes);
    cache.unpin("image-c");
    try insertTestBytes(&cache, "image-e", "ee");
    try std.testing.expect(cache.pin("blob-a") == null);
    const d = cache.pin("blob-d").?;
    try std.testing.expectEqualStrings("dd", d.bytes);
    cache.unpin("blob-d");

    try insertTestBytes(&cache, "blob-large", "large");
    try std.testing.expect(cache.pin("image-c") == null);
    try std.testing.expect(cache.pin("blob-d") == null);
    try std.testing.expect(cache.pin("image-e") == null);
    try std.testing.expectEqual(@as(usize, 5), cache.residentBytes());
}

test "blob cache remains within its 64 MiB budget across many blobs" {
    var tracked = std.testing.FailingAllocator.init(std.heap.page_allocator, .{});
    const alloc = tracked.allocator();
    {
        var cache = Cache.init(alloc, default_limit_bytes);
        defer cache.deinit();
        const payload_size = 1024 * 1024;
        for (0..96) |index| {
            var key_buf: [32]u8 = undefined;
            const key = try std.fmt.bufPrint(&key_buf, "blob-{d}", .{index});
            const bytes = try alloc.alloc(u8, payload_size);
            var transferred = false;
            defer if (!transferred) alloc.free(bytes);
            transferred = try cache.insert(key, bytes);
            try std.testing.expect(transferred);
            try std.testing.expectEqual(@min((index + 1) * payload_size, default_limit_bytes), cache.residentBytes());
        }
        try std.testing.expect(cache.pin("blob-0") == null);
        try std.testing.expect(cache.pin("blob-31") == null);
        try std.testing.expect(cache.pin("blob-32") != null);
        cache.unpin("blob-32");
        try std.testing.expect(cache.pin("blob-95") != null);
        cache.unpin("blob-95");
    }
    try std.testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
}

test "blob cache never evicts or removes multiply pinned bytes" {
    const alloc = std.testing.allocator;
    var cache = Cache.init(alloc, 8);
    defer cache.deinit();
    try insertTestBytes(&cache, "blob-a", "aaaa");
    try insertTestBytes(&cache, "blob-b", "bbbb");
    const first = cache.pin("blob-a").?;
    const second = cache.pin("blob-a").?;
    try std.testing.expectEqual(first.bytes.ptr, second.bytes.ptr);
    try insertTestBytes(&cache, "blob-c", "cccc");
    try std.testing.expect(cache.pin("blob-b") == null);
    try std.testing.expect(!try cache.remove("blob-a"));

    const refused = try alloc.dupe(u8, "large");
    defer alloc.free(refused);
    try std.testing.expect(!try cache.insert("blob-too-large-for-unpinned-space", refused));
    try std.testing.expectEqualStrings("large", refused);
    try std.testing.expectEqual(@as(usize, 8), cache.residentBytes());
    const c = cache.pin("blob-c").?;
    try std.testing.expectEqualStrings("cccc", c.bytes);
    cache.unpin("blob-c");

    cache.unpin("blob-a");
    try std.testing.expect(!try cache.remove("blob-a"));
    try insertTestBytes(&cache, "blob-d", "dddd");
    try std.testing.expect(cache.pin("blob-c") == null);
    try std.testing.expectEqualStrings("aaaa", second.bytes);
    cache.unpin("blob-a");
    try std.testing.expect(try cache.remove("blob-a"));
    try std.testing.expect(!try cache.remove("blob-a"));
    try std.testing.expectEqual(@as(usize, 4), cache.residentBytes());
}

test "blob cache owns keys and transfers payload allocations only on insertion" {
    const alloc = std.testing.allocator;
    var cache = Cache.init(alloc, 16);
    defer cache.deinit();
    const key = try alloc.dupe(u8, "image-owned");
    defer alloc.free(key);
    const bytes = try alloc.dupe(u8, "payload");
    var transferred = false;
    defer if (!transferred) alloc.free(bytes);
    transferred = try cache.insert(key, bytes);
    try std.testing.expect(transferred);
    @memset(key, 'x');

    const view = cache.pin("image-owned").?;
    try std.testing.expectEqual(bytes.ptr, view.bytes.ptr);
    try std.testing.expectEqualStrings("payload", view.bytes);
    const duplicate = try alloc.dupe(u8, "replacement");
    defer alloc.free(duplicate);
    try std.testing.expect(!try cache.insert("image-owned", duplicate));
    try std.testing.expectEqualStrings("replacement", duplicate);
    try std.testing.expectEqualStrings("payload", view.bytes);
    cache.unpin("image-owned");
    try std.testing.expect(try cache.remove("image-owned"));
    try std.testing.expectEqual(@as(usize, 0), cache.residentBytes());
}

test "blob cache refuses oversized bytes without allocation or taking ownership" {
    const cases = [_]struct { limit: usize, size: usize }{
        .{ .limit = 0, .size = 1 },
        .{ .limit = 4, .size = 5 },
        .{ .limit = default_limit_bytes, .size = default_limit_bytes + 1 },
    };
    for (cases) |case| {
        var tracked = std.testing.FailingAllocator.init(std.heap.page_allocator, .{});
        const alloc = tracked.allocator();
        {
            var cache = Cache.init(alloc, case.limit);
            defer cache.deinit();
            const bytes = try alloc.alloc(u8, case.size);
            defer alloc.free(bytes);
            bytes[0] = 42;
            bytes[bytes.len - 1] = 42;
            tracked.fail_index = tracked.alloc_index;
            try std.testing.expect(!try cache.insert("blob-oversized", bytes));
            try std.testing.expect(!tracked.has_induced_failure);
            try std.testing.expectEqual(@as(u8, 42), bytes[0]);
            try std.testing.expectEqual(@as(u8, 42), bytes[bytes.len - 1]);
            try std.testing.expectEqual(@as(usize, 0), cache.residentBytes());
            try std.testing.expect(cache.pin("blob-oversized") == null);
        }
        try std.testing.expectEqual(tracked.allocated_bytes, tracked.freed_bytes);
    }
}

test "blob cache allocation failures preserve caller bytes and existing residents" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: Allocator) !void {
            var cache = Cache.init(alloc, 4);
            defer cache.deinit();
            try insertTestBytes(&cache, "blob-old", "old!");
            const incoming = try alloc.dupe(u8, "new!");
            var transferred = false;
            defer if (!transferred) alloc.free(incoming);
            transferred = cache.insert("blob-new", incoming) catch |err| {
                const old = cache.pin("blob-old").?;
                try std.testing.expectEqualStrings("old!", old.bytes);
                cache.unpin("blob-old");
                try std.testing.expectEqualStrings("new!", incoming);
                try std.testing.expectEqual(@as(usize, 4), cache.residentBytes());
                try std.testing.expect(cache.pin("blob-new") == null);
                return err;
            };
            try std.testing.expect(transferred);
            try std.testing.expect(cache.pin("blob-old") == null);
            const current = cache.pin("blob-new").?;
            try std.testing.expectEqual(incoming.ptr, current.bytes.ptr);
            try std.testing.expectEqualStrings("new!", current.bytes);
            cache.unpin("blob-new");
        }
    }.run, .{});
}
