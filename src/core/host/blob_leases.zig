//! In-memory upload and download leases, serialized by the BlobStore mutex.
//! Reserve the full declared upload size before accepting bytes. Pending and
//! complete-but-unattached uploads share the same fixed PUT-to-attachment TTL.
//! Server-granted download leases have their own fixed TTL and no upload byte
//! charge; attachment must not release them. This table performs no disk I/O.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// A connection may declare at most 256 MiB of unattached uploads in total.
/// A zero-byte upload is valid, including when the byte budget is exhausted.
pub const max_unattached_bytes_per_connection: u64 = 256 * 1024 * 1024;

/// Unattached uploads expire 15 minutes after PUT, not after their last chunk.
/// The caller injects timestamps in milliseconds from one consistent clock.
pub const upload_lease_ttl_ms: i64 = 15 * 60 * 1000;

/// Server-granted download leases expire 15 minutes after their first grant.
/// Reads and repeated snapshot delivery must not extend this deadline.
pub const download_lease_ttl_ms: i64 = 15 * 60 * 1000;

pub const Lease = struct {
    pub const Kind = enum { upload, download };

    kind: Kind,
    conn_id: u64,
    blob_id: []const u8,
    declared_size: u64,
    /// Widened so PUT time plus TTL is exact for every injected i64 timestamp.
    /// A lease is expired when now_ms >= expires_at_ms.
    expires_at_ms: i128,

    /// Only call on a lease transferred by takeExpired or takeConnection.
    /// Use the allocator passed to LeaseTable.init, which owns this id, not
    /// necessarily the allocator used for the returned slice of leases.
    pub fn deinit(self: *Lease, alloc: Allocator) void {
        alloc.free(self.blob_id);
        self.* = undefined;
    }
};

pub const LeaseTable = struct {
    alloc: Allocator,
    blobs: std.StringHashMapUnmanaged(BlobLeases) = .empty,
    connections: std.AutoHashMapUnmanaged(u64, Reservation) = .empty,

    const ConnectionKey = struct {
        conn_id: u64,
        kind: Lease.Kind,
    };

    const BlobLeases = struct {
        // Dense values make get(id) and allocation-free upload release cheap.
        leases: std.array_hash_map.Auto(ConnectionKey, Lease) = .{},
    };

    const Reservation = struct {
        declared_size: u64 = 0,
        lease_count: usize = 0,
    };

    const Selection = union(enum) {
        expired: i64,
        connection: u64,

        fn matches(self: Selection, lease: Lease) bool {
            return switch (self) {
                .expired => |now_ms| now_ms >= lease.expires_at_ms,
                .connection => |conn_id| lease.conn_id == conn_id,
            };
        }
    };

    pub fn init(alloc: Allocator) LeaseTable {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *LeaseTable) void {
        var it = self.blobs.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.leases.values()) |*lease| lease.deinit(self.alloc);
            entry.value_ptr.leases.deinit(self.alloc);
            self.alloc.free(entry.key_ptr.*);
        }
        self.blobs.deinit(self.alloc);
        self.connections.deinit(self.alloc);
        self.* = .{ .alloc = self.alloc };
    }

    /// Duplicates blob_id on success. The full declared size counts immediately,
    /// independently of received bytes or completion. Over-budget PUTs fail
    /// with BlobTooLarge without changing reservations. A blob may be leased
    /// by multiple connections, each charged for its own upload reservation.
    /// Re-reserving the same connection, id and kind returns InvalidParams,
    /// never extending its TTL or charging twice. Any error leaves leases and
    /// byte accounting unchanged.
    pub fn reserve(self: *LeaseTable, conn_id: u64, blob_id: []const u8, declared_size: u64, now_ms: i64) !void {
        return self.reserveKind(conn_id, blob_id, declared_size, now_ms, .upload);
    }

    /// Grants a download lease without charging or checking the upload budget.
    /// Its fixed 15-minute TTL starts at this grant. Existing grants must not
    /// be refreshed: the same connection/id download tuple returns InvalidParams.
    /// Download leases have declared_size zero and may coexist with uploads.
    pub fn reserveDownload(self: *LeaseTable, conn_id: u64, blob_id: []const u8, now_ms: i64) !void {
        return self.reserveKind(conn_id, blob_id, 0, now_ms, .download);
    }

    fn reserveKind(self: *LeaseTable, conn_id: u64, blob_id: []const u8, declared_size: u64, now_ms: i64, kind: Lease.Kind) !void {
        const key: ConnectionKey = .{ .conn_id = conn_id, .kind = kind };
        const existing = self.blobs.getPtr(blob_id);
        if (existing) |blob| {
            if (blob.leases.contains(key)) return error.InvalidParams;
        }
        const current = self.connections.get(conn_id) orelse Reservation{};
        if (kind == .upload and declared_size > max_unattached_bytes_per_connection - current.declared_size) return error.BlobTooLarge;

        var new_blob: BlobLeases = .{};
        const blob = existing orelse &new_blob;
        errdefer if (existing == null) new_blob.leases.deinit(self.alloc);
        try blob.leases.ensureUnusedCapacity(self.alloc, 1);
        if (existing == null) try self.blobs.ensureUnusedCapacity(self.alloc, 1);
        if (kind == .upload and current.lease_count == 0) try self.connections.ensureUnusedCapacity(self.alloc, 1);
        // The index key has independent ownership so removing any one viewer
        // cannot invalidate the blob index or an id transferred to the caller.
        const index_id = if (existing == null) try self.alloc.dupe(u8, blob_id) else null;
        errdefer if (index_id) |id| self.alloc.free(id);
        const owned_id = try self.alloc.dupe(u8, blob_id);
        blob.leases.putAssumeCapacityNoClobber(key, .{
            .kind = kind,
            .conn_id = conn_id,
            .blob_id = owned_id,
            .declared_size = declared_size,
            .expires_at_ms = @as(i128, now_ms) + switch (kind) {
                .upload => upload_lease_ttl_ms,
                .download => download_lease_ttl_ms,
            },
        });
        if (index_id) |id| self.blobs.putAssumeCapacityNoClobber(id, new_blob);
        if (kind == .upload) self.connections.putAssumeCapacity(conn_id, .{
            .declared_size = current.declared_size + declared_size,
            .lease_count = current.lease_count + 1,
        });
    }

    /// Drops every upload and download lease for an id, without deleting its
    /// blob. Use for blob discard, not attachment. Missing ids are harmless.
    pub fn release(self: *LeaseTable, blob_id: []const u8) void {
        const removed = self.blobs.fetchRemove(blob_id) orelse return;
        var blob = removed.value;
        for (blob.leases.values()) |*lease| {
            self.releaseReservation(lease.*);
            lease.deinit(self.alloc);
        }
        blob.leases.deinit(self.alloc);
        self.alloc.free(removed.key);
    }

    /// Releases uploads only, after attachment ownership commits, never during
    /// preparation or rollback. Download viewers keep their independent leases.
    pub fn releaseUploads(self: *LeaseTable, blob_id: []const u8) void {
        const entry = self.blobs.getEntry(blob_id) orelse return;
        const index_id = entry.key_ptr.*;
        const blob = entry.value_ptr;
        var index: usize = 0;
        while (index < blob.leases.count()) {
            const lease = blob.leases.values()[index];
            if (lease.kind == .upload) {
                blob.leases.swapRemoveAt(index);
                self.releaseReservation(lease);
                self.alloc.free(lease.blob_id);
            } else {
                index += 1;
            }
        }
        self.pruneBlob(index_id, blob);
    }

    /// Final-GET release is connection-local and download-only. An upload lease
    /// on the same connection/id and other viewers remain untouched. Idempotent.
    pub fn releaseDownload(self: *LeaseTable, conn_id: u64, blob_id: []const u8) void {
        if (self.remove(conn_id, blob_id, .download)) |lease| self.alloc.free(lease.blob_id);
    }

    /// An arbitrary lease for diagnostics. Its id borrows this table until that
    /// lease is released, taken, or the table is deinitialized. Reads do not
    /// refresh TTLs. Use the kind-specific lookup for connection authorization.
    pub fn get(self: *const LeaseTable, blob_id: []const u8) ?Lease {
        const blob = self.blobs.get(blob_id) orelse return null;
        return blob.leases.values()[0];
    }

    /// Upload-only lookup for chunk authorization. The result is borrowed.
    pub fn getForConnection(self: *const LeaseTable, conn_id: u64, blob_id: []const u8) ?Lease {
        const blob = self.blobs.get(blob_id) orelse return null;
        return blob.leases.get(.{ .conn_id = conn_id, .kind = .upload });
    }

    /// Download-only lookup. The result is borrowed; duplicate grants must not
    /// use reserveDownload to refresh an existing lease's deadline.
    pub fn getDownload(self: *const LeaseTable, conn_id: u64, blob_id: []const u8) ?Lease {
        const blob = self.blobs.get(blob_id) orelse return null;
        return blob.leases.get(.{ .conn_id = conn_id, .kind = .download });
    }

    /// O(1) presence check across all connections and both kinds of lease.
    pub fn has(self: *const LeaseTable, blob_id: []const u8) bool {
        return self.blobs.contains(blob_id);
    }

    /// Removes expired leases of either kind, releasing upload reservations,
    /// without freeing their ids. The caller owns the returned slice (free with
    /// alloc) and each id (Lease.deinit with the table's allocator). Each id has
    /// independent ownership, including when several leases name one blob.
    /// Ids outlive table deinit. Reclaim a blob only if has(id) is now false and
    /// no non-lease owner remains. Ordering is unspecified. Allocation failure
    /// leaves the table unchanged.
    pub fn takeExpired(self: *LeaseTable, alloc: Allocator, now_ms: i64) ![]Lease {
        return self.take(alloc, .{ .expired = now_ms });
    }

    /// Transfers every lease of a disconnected connection, regardless of kind
    /// or expiry. Ownership and failure semantics match takeExpired.
    pub fn takeConnection(self: *LeaseTable, alloc: Allocator, conn_id: u64) ![]Lease {
        return self.take(alloc, .{ .connection = conn_id });
    }

    fn take(self: *LeaseTable, alloc: Allocator, selection: Selection) ![]Lease {
        var count: usize = 0;
        var it = self.blobs.valueIterator();
        while (it.next()) |blob| {
            for (blob.leases.values()) |lease| {
                if (selection.matches(lease)) count += 1;
            }
        }
        const taken = try alloc.alloc(Lease, count);
        var index: usize = 0;
        it = self.blobs.valueIterator();
        while (it.next()) |blob| {
            for (blob.leases.values()) |lease| {
                if (selection.matches(lease)) {
                    taken[index] = lease;
                    index += 1;
                }
            }
        }
        // Finish iteration before removals, and allocate before any mutation.
        for (taken) |lease| _ = self.remove(lease.conn_id, lease.blob_id, lease.kind).?;
        return taken;
    }

    fn remove(self: *LeaseTable, conn_id: u64, blob_id: []const u8, kind: Lease.Kind) ?Lease {
        const blob = self.blobs.getPtr(blob_id) orelse return null;
        const removed = blob.leases.fetchSwapRemove(.{ .conn_id = conn_id, .kind = kind }) orelse return null;
        self.releaseReservation(removed.value);
        self.pruneBlob(blob_id, blob);
        return removed.value;
    }

    fn releaseReservation(self: *LeaseTable, lease: Lease) void {
        if (lease.kind == .download) return;
        const reservation = self.connections.getPtr(lease.conn_id).?;
        reservation.declared_size -= lease.declared_size;
        reservation.lease_count -= 1;
        if (reservation.lease_count == 0) _ = self.connections.remove(lease.conn_id);
    }

    fn pruneBlob(self: *LeaseTable, blob_id: []const u8, blob: *BlobLeases) void {
        if (blob.leases.count() != 0) return;
        blob.leases.deinit(self.alloc);
        const removed = self.blobs.fetchRemove(blob_id).?;
        self.alloc.free(removed.key);
    }
};

test "upload leases reserve declared bytes at PUT through the exact cap" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();

    try table.reserve(1, "pending", max_unattached_bytes_per_connection - 1, 0);
    try table.reserve(1, "complete-unattached", 1, 1);
    try std.testing.expectError(error.BlobTooLarge, table.reserve(1, "over-cap", 1, 2));
    try std.testing.expect(table.get("over-cap") == null);
    try std.testing.expectEqual(max_unattached_bytes_per_connection - 1, table.get("pending").?.declared_size);
    try std.testing.expectEqual(@as(u64, 1), table.get("complete-unattached").?.declared_size);

    try table.reserve(1, "empty", 0, 3);
    try std.testing.expectEqual(@as(u64, 0), table.get("empty").?.declared_size);
    try std.testing.expectError(error.BlobTooLarge, table.reserve(2, "single-over-cap", max_unattached_bytes_per_connection + 1, 0));
    try std.testing.expectError(error.BlobTooLarge, table.reserve(2, "largest-size", std.math.maxInt(u64), 0));
}

test "upload lease byte budgets are independent for two connections" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();

    try table.reserve(10, "first", max_unattached_bytes_per_connection, 0);
    try table.reserve(20, "second", max_unattached_bytes_per_connection, 0);
    try std.testing.expectError(error.BlobTooLarge, table.reserve(10, "first-extra", 1, 0));
    try std.testing.expectError(error.BlobTooLarge, table.reserve(20, "second-extra", 1, 0));
    try std.testing.expectEqual(@as(u64, 10), table.get("first").?.conn_id);
    try std.testing.expectEqual(@as(u64, 20), table.get("second").?.conn_id);
}

test "upload lease release returns only its declared budget and is idempotent" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();

    try table.reserve(1, "retained", max_unattached_bytes_per_connection - 7, 0);
    try table.reserve(1, "released", 7, 0);
    table.release("released");
    table.release("released");
    table.release("missing");
    try std.testing.expect(table.get("released") == null);
    try std.testing.expect(table.get("retained") != null);
    try std.testing.expectError(error.BlobTooLarge, table.reserve(1, "too-much", 8, 0));
    try table.reserve(1, "replacement", 7, 0);

    table.release("retained");
    table.release("replacement");
    try table.reserve(1, "new-empty", 0, 0);
    try table.reserve(1, "new-full", max_unattached_bytes_per_connection, 0);
    table.release("new-full");
    table.release("new-empty");
    try table.reserve(1, "after-empty", max_unattached_bytes_per_connection, 0);
}

test "upload leases expire exactly fifteen minutes after PUT" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();
    const put_ms: i64 = 1234;
    try table.reserve(1, "expired", max_unattached_bytes_per_connection, put_ms);
    try table.reserve(2, "newer", 0, put_ms + 1);

    const before = try table.takeExpired(alloc, put_ms + upload_lease_ttl_ms - 1);
    defer alloc.free(before);
    try std.testing.expectEqual(@as(usize, 0), before.len);
    const expired = try table.takeExpired(alloc, put_ms + upload_lease_ttl_ms);
    defer {
        for (expired) |*lease| lease.deinit(alloc);
        alloc.free(expired);
    }
    try std.testing.expectEqual(@as(usize, 1), expired.len);
    try std.testing.expectEqualStrings("expired", expired[0].blob_id);
    try std.testing.expectEqual(@as(i128, put_ms) + upload_lease_ttl_ms, expired[0].expires_at_ms);
    try std.testing.expect(table.get("expired") == null);
    try std.testing.expect(table.get("newer") != null);
    try table.reserve(1, "budget-returned", max_unattached_bytes_per_connection, put_ms + upload_lease_ttl_ms);
}

test "attachment release prevents expiry and disconnect reclamation" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();
    try table.reserve(1, "attached", max_unattached_bytes_per_connection, 0);
    table.releaseUploads("attached");

    const expired = try table.takeExpired(alloc, upload_lease_ttl_ms);
    defer alloc.free(expired);
    try std.testing.expectEqual(@as(usize, 0), expired.len);
    const disconnected = try table.takeConnection(alloc, 1);
    defer alloc.free(disconnected);
    try std.testing.expectEqual(@as(usize, 0), disconnected.len);
    try table.reserve(1, "next-upload", max_unattached_bytes_per_connection, upload_lease_ttl_ms);
}

test "disconnect takes every lease of only the selected connection" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();
    try table.reserve(1, "pending", max_unattached_bytes_per_connection, 100);
    try table.reserve(1, "zero-complete", 0, 200);
    try table.reserve(2, "other-connection", max_unattached_bytes_per_connection, 100);

    const disconnected = try table.takeConnection(alloc, 1);
    defer {
        for (disconnected) |*lease| lease.deinit(alloc);
        alloc.free(disconnected);
    }
    try std.testing.expectEqual(@as(usize, 2), disconnected.len);
    var found_pending = false;
    var found_zero = false;
    for (disconnected) |lease| {
        try std.testing.expectEqual(@as(u64, 1), lease.conn_id);
        found_pending = found_pending or std.mem.eql(u8, lease.blob_id, "pending");
        found_zero = found_zero or std.mem.eql(u8, lease.blob_id, "zero-complete");
    }
    try std.testing.expect(found_pending and found_zero);
    try std.testing.expect(table.get("pending") == null);
    try std.testing.expect(table.get("zero-complete") == null);
    try std.testing.expect(table.get("other-connection") != null);
    try table.reserve(1, "replacement", max_unattached_bytes_per_connection, 300);

    const absent = try table.takeConnection(alloc, 3);
    defer alloc.free(absent);
    try std.testing.expectEqual(@as(usize, 0), absent.len);
}

test "chunk lookups and duplicate reservations cannot refresh the PUT lease" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();
    const put_ms: i64 = 1000;
    try table.reserve(1, "active-upload", max_unattached_bytes_per_connection, put_ms);

    // Chunk authorization only reads the reservation. No activity or completion
    // operation exists that could extend the fixed PUT-to-attachment deadline.
    for (0..4) |_| {
        const lease = table.getForConnection(1, "active-upload").?;
        try std.testing.expectEqual(@as(i128, put_ms) + upload_lease_ttl_ms, lease.expires_at_ms);
    }
    try std.testing.expectError(error.InvalidParams, table.reserve(1, "active-upload", 0, put_ms + upload_lease_ttl_ms - 1));
    try std.testing.expect(table.getForConnection(2, "active-upload") == null);
    try std.testing.expectEqual(@as(u64, 1), table.getForConnection(1, "active-upload").?.conn_id);
    try std.testing.expectError(error.BlobTooLarge, table.reserve(1, "budget-still-reserved", 1, put_ms));

    const expired = try table.takeExpired(alloc, put_ms + upload_lease_ttl_ms);
    defer {
        for (expired) |*lease| lease.deinit(alloc);
        alloc.free(expired);
    }
    try std.testing.expectEqual(@as(usize, 1), expired.len);
    try std.testing.expectEqualStrings("active-upload", expired[0].blob_id);
}

test "taken upload ids own their bytes beyond lease removal and table deinit" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();
    var id = "owned-id".*;
    try table.reserve(1, &id, 1, 0);
    @memset(&id, 'x');
    try std.testing.expectEqualStrings("owned-id", table.get("owned-id").?.blob_id);

    const taken = try table.takeConnection(alloc, 1);
    defer {
        for (taken) |*lease| lease.deinit(alloc);
        alloc.free(taken);
    }
    table.deinit();
    try std.testing.expectEqual(@as(usize, 1), taken.len);
    try std.testing.expectEqualStrings("owned-id", taken[0].blob_id);
}

test "upload lease expiry tolerates backwards and extreme injected timestamps" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();
    try table.reserve(1, "future", 0, std.math.maxInt(i64));
    try table.reserve(2, "ancient", 0, std.math.minInt(i64));

    const expired = try table.takeExpired(alloc, std.math.minInt(i64) + upload_lease_ttl_ms);
    defer {
        for (expired) |*lease| lease.deinit(alloc);
        alloc.free(expired);
    }
    try std.testing.expectEqual(@as(usize, 1), expired.len);
    try std.testing.expectEqualStrings("ancient", expired[0].blob_id);
    try std.testing.expect(table.get("future") != null);
}

test "shared upload ids have independent connection budgets and deadlines" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();
    try table.reserve(1, "shared", max_unattached_bytes_per_connection, 0);
    try table.reserve(2, "shared", max_unattached_bytes_per_connection, 100);
    try std.testing.expectEqual(@as(u64, 1), table.getForConnection(1, "shared").?.conn_id);
    try std.testing.expectEqual(@as(u64, 2), table.getForConnection(2, "shared").?.conn_id);
    try std.testing.expectError(error.InvalidParams, table.reserve(1, "shared", 0, 99));
    try std.testing.expectError(error.BlobTooLarge, table.reserve(1, "first-extra", 1, 0));
    try std.testing.expectError(error.BlobTooLarge, table.reserve(2, "second-extra", 1, 0));

    const expired = try table.takeExpired(alloc, upload_lease_ttl_ms);
    defer {
        for (expired) |*lease| lease.deinit(alloc);
        alloc.free(expired);
    }
    try std.testing.expectEqual(@as(usize, 1), expired.len);
    try std.testing.expectEqual(@as(u64, 1), expired[0].conn_id);
    try std.testing.expect(table.has("shared"));
    try std.testing.expect(table.getForConnection(1, "shared") == null);
    try std.testing.expect(table.getForConnection(2, "shared") != null);
    try std.testing.expectEqual(@as(u64, 2), table.get("shared").?.conn_id);
    try table.reserve(1, "new-first", max_unattached_bytes_per_connection, 100);
    try std.testing.expectError(error.BlobTooLarge, table.reserve(2, "still-over-cap", 1, 100));

    const disconnected = try table.takeConnection(alloc, 2);
    defer {
        for (disconnected) |*lease| lease.deinit(alloc);
        alloc.free(disconnected);
    }
    try std.testing.expectEqual(@as(usize, 1), disconnected.len);
    try std.testing.expect(!table.has("shared"));
    try std.testing.expectEqualStrings("shared", expired[0].blob_id);
    try std.testing.expectEqualStrings("shared", disconnected[0].blob_id);
}

test "download grants do not consume the PUT budget or authorize chunks" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();
    try table.reserve(1, "upload", max_unattached_bytes_per_connection, 0);
    try table.reserveDownload(1, "snapshot", 0);
    try table.reserveDownload(1, "another-snapshot", 0);
    try std.testing.expectEqual(Lease.Kind.download, table.getDownload(1, "snapshot").?.kind);
    try std.testing.expectEqual(@as(u64, 0), table.getDownload(1, "snapshot").?.declared_size);
    try std.testing.expect(table.getForConnection(1, "snapshot") == null);
    try std.testing.expect(table.getDownload(1, "upload") == null);
    try std.testing.expectError(error.BlobTooLarge, table.reserve(1, "extra-upload", 1, 0));

    table.releaseDownload(1, "upload");
    try std.testing.expect(table.getForConnection(1, "upload") != null);
    table.releaseUploads("upload");
    try table.reserve(1, "replacement-upload", max_unattached_bytes_per_connection, 0);
    try std.testing.expect(table.has("snapshot"));
}

test "final GET releases only its viewer download and never the upload lease" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();
    try table.reserve(1, "shared", 1, 0);
    try table.reserveDownload(1, "shared", 0);
    try table.reserveDownload(2, "shared", 0);
    table.releaseDownload(1, "shared");
    table.releaseDownload(1, "shared");
    table.releaseDownload(3, "shared");
    table.releaseDownload(1, "missing");
    try std.testing.expect(table.getDownload(1, "shared") == null);
    try std.testing.expect(table.getForConnection(1, "shared") != null);
    try std.testing.expect(table.getDownload(2, "shared") != null);
    try std.testing.expect(table.has("shared"));

    table.releaseDownload(2, "shared");
    try std.testing.expect(table.has("shared"));
    table.releaseUploads("shared");
    try std.testing.expect(!table.has("shared"));
}

test "attachment releases all shared uploads but preserves download viewers" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();
    try table.reserve(1, "shared", max_unattached_bytes_per_connection, 0);
    try table.reserve(2, "shared", max_unattached_bytes_per_connection, 0);
    try table.reserveDownload(1, "shared", 0);
    try table.reserveDownload(2, "shared", 0);
    // A borrowed lease id is a valid release argument, even when it is freed
    // by this operation before the independent blob index is pruned.
    table.releaseUploads(table.getForConnection(1, "shared").?.blob_id);
    table.releaseUploads("shared");
    table.releaseUploads("missing");
    try std.testing.expect(table.getForConnection(1, "shared") == null);
    try std.testing.expect(table.getForConnection(2, "shared") == null);
    try std.testing.expect(table.getDownload(1, "shared") != null);
    try std.testing.expect(table.getDownload(2, "shared") != null);
    try table.reserve(1, "next-first", max_unattached_bytes_per_connection, 0);
    try table.reserve(2, "next-second", max_unattached_bytes_per_connection, 0);

    table.release("shared");
    try std.testing.expect(!table.has("shared"));
    table.release("shared");
}

test "download grant expiry is fixed and duplicate delivery cannot refresh it" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();
    const grant_ms: i64 = 400;
    try table.reserveDownload(1, "snapshot", grant_ms);
    try std.testing.expectError(error.InvalidParams, table.reserveDownload(1, "snapshot", grant_ms + download_lease_ttl_ms - 1));
    try table.reserveDownload(2, "snapshot", grant_ms + 1);
    try std.testing.expectEqual(@as(i128, grant_ms) + download_lease_ttl_ms, table.getDownload(1, "snapshot").?.expires_at_ms);

    const before = try table.takeExpired(alloc, grant_ms + download_lease_ttl_ms - 1);
    defer alloc.free(before);
    try std.testing.expectEqual(@as(usize, 0), before.len);
    const expired = try table.takeExpired(alloc, grant_ms + download_lease_ttl_ms);
    defer {
        for (expired) |*lease| lease.deinit(alloc);
        alloc.free(expired);
    }
    try std.testing.expectEqual(@as(usize, 1), expired.len);
    try std.testing.expectEqual(Lease.Kind.download, expired[0].kind);
    try std.testing.expectEqual(@as(u64, 1), expired[0].conn_id);
    try std.testing.expect(table.getDownload(1, "snapshot") == null);
    try std.testing.expect(table.getDownload(2, "snapshot") != null);
    try std.testing.expect(table.has("snapshot"));
}

test "disconnect transfers both kinds without invalidating another viewer" {
    const alloc = std.testing.allocator;
    var table = LeaseTable.init(alloc);
    defer table.deinit();
    try table.reserve(1, "shared", max_unattached_bytes_per_connection, 0);
    try table.reserveDownload(1, "shared", 0);
    try table.reserveDownload(2, "shared", 0);
    const disconnected = try table.takeConnection(alloc, 1);
    defer {
        for (disconnected) |*lease| lease.deinit(alloc);
        alloc.free(disconnected);
    }
    try std.testing.expectEqual(@as(usize, 2), disconnected.len);
    var uploads: usize = 0;
    var downloads: usize = 0;
    for (disconnected) |lease| {
        try std.testing.expectEqual(@as(u64, 1), lease.conn_id);
        try std.testing.expectEqualStrings("shared", lease.blob_id);
        switch (lease.kind) {
            .upload => uploads += 1,
            .download => downloads += 1,
        }
    }
    try std.testing.expectEqual(@as(usize, 1), uploads);
    try std.testing.expectEqual(@as(usize, 1), downloads);
    try std.testing.expect(table.getForConnection(1, "shared") == null);
    try std.testing.expect(table.getDownload(1, "shared") == null);
    try std.testing.expect(table.getDownload(2, "shared") != null);
    try std.testing.expect(table.has("shared"));
    try table.reserve(1, "replacement", max_unattached_bytes_per_connection, 0);
    table.deinit();
    for (disconnected) |lease| try std.testing.expectEqualStrings("shared", lease.blob_id);
}
