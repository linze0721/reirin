//! One snapshot serialization path for framed and in-process clients. Framed
//! output retains at most the inline limit, then spools directly into a verified
//! private file. The source is removed after the Commands store imports it.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const queries = @import("queries.zig");
const drafts = @import("drafts.zig");
const Allocator = std.mem.Allocator;

pub const max_inline_snapshot_bytes: usize = 8 * 1024 * 1024;

pub const Options = struct {
    /// Null means an in-process transport, with no framing limit or file access.
    frame_limit: ?usize = null,
    /// Internal fixtures can exercise the real overflow path with small inputs.
    inline_limit_bytes: usize = max_inline_snapshot_bytes,
};

pub const Spool = struct {
    alloc: Allocator,
    blobs: *queries.BlobStore,
    connection_id: u64,
    options: Options,
    inline_bytes: std.ArrayList(u8) = .empty,
    file: ?std.Io.File = null,
    memory_spill: bool = false,
    temp_name: ?[]u8 = null,
    failure: ?anyerror = null,
    buffer: [16 * 1024]u8 = undefined,
    writer: std.Io.Writer = undefined,

    pub fn init(self: *Spool, alloc: Allocator, blobs: *queries.BlobStore, connection_id: u64, options: Options) void {
        self.* = .{ .alloc = alloc, .blobs = blobs, .connection_id = connection_id, .options = options };
        self.writer = .{ .vtable = &.{ .drain = drain }, .buffer = &self.buffer };
    }

    pub fn deinit(self: *Spool) void {
        if (self.file) |file| file.close(io_mod.getIo());
        if (self.temp_name) |name| {
            self.blobs.directory.?.dir.deleteFile(io_mod.getIo(), name) catch |err| {
                if (err != error.FileNotFound) @import("../telemetry/telemetry.zig").log(.err, "host", .{}, "snapshot spool cleanup failed err={s}", .{@errorName(err)});
            };
            self.alloc.free(name);
        }
        self.inline_bytes.deinit(self.alloc);
        self.* = undefined;
    }

    /// Finalizes bytes already consumed from the source model. Downloading never
    /// retains the source model, a session writer, or any transcript mutex.
    pub fn finish(self: *Spool, session_id: []const u8, seq: u64) !Snapshot {
        self.writer.flush() catch return self.failure orelse error.WriteFailed;
        if (self.file == null and !self.memory_spill) return self.finishFlushed("", seq);
        const name = try std.fmt.allocPrint(self.alloc, "snapshot-{s}-{d}.json", .{ session_id, seq });
        defer self.alloc.free(name);
        return self.finishFlushed(name, seq);
    }

    /// Shared serializer spool for snapshot and immutable interaction documents.
    pub fn finishNamed(self: *Spool, name: []const u8, seq: u64) !Snapshot {
        self.writer.flush() catch return self.failure orelse error.WriteFailed;
        return self.finishFlushed(name, seq);
    }

    fn finishFlushed(self: *Spool, name: []const u8, seq: u64) !Snapshot {
        if (self.file) |file| {
            try io_mod.syncFile(file);
            const path = try io_mod.dirRealpathAlloc(self.alloc, self.blobs.directory.?.dir, self.temp_name.?);
            defer self.alloc.free(path);
            const ref = try self.blobs.importFileForConnection(self.connection_id, "application/json", name, path);
            return .{ .alloc = self.alloc, .seq = seq, .body = .{ .blob = ref }, .lease = .{ .store = self.blobs, .connection_id = self.connection_id } };
        }
        if (self.memory_spill) {
            const ref = try self.blobs.importOwnedBytesForConnection(self.connection_id, "application/json", name, &self.inline_bytes, self.alloc);
            return .{ .alloc = self.alloc, .seq = seq, .body = .{ .blob = ref }, .lease = .{ .store = self.blobs, .connection_id = self.connection_id } };
        }
        return .{ .alloc = self.alloc, .seq = seq, .body = .{ .inline_json = try self.inline_bytes.toOwnedSlice(self.alloc) } };
    }

    fn spill(self: *Spool) !void {
        const directory = (try self.blobs.writableDirectory()) orelse {
            self.memory_spill = true;
            return;
        };
        var random: [16]u8 = undefined;
        io_mod.getIo().random(&random);
        const name = try std.fmt.allocPrint(self.alloc, ".snapshot-{s}.tmp", .{std.fmt.bytesToHex(random, .lower)});
        errdefer self.alloc.free(name);
        const file = try directory.dir.createFile(io_mod.getIo(), name, .{
            .read = true,
            .truncate = false,
            .exclusive = true,
            .permissions = io_mod.private_file_permissions,
            .resolve_beneath = true,
        });
        errdefer file.close(io_mod.getIo());
        errdefer directory.dir.deleteFile(io_mod.getIo(), name) catch {};
        if (comptime builtin.os.tag != .windows) try file.setPermissions(io_mod.getIo(), io_mod.private_file_permissions);
        const stat = try file.stat(io_mod.getIo());
        try io_mod.verifyOpenedRegularFile(stat, .read_write);
        if (comptime builtin.os.tag != .windows) {
            if (stat.permissions.toMode() & 0o777 != 0o600) return error.PrivateStatePermissionsUnsupported;
        }
        try file.writeStreamingAll(io_mod.getIo(), self.inline_bytes.items);
        self.inline_bytes.deinit(self.alloc);
        self.inline_bytes = .empty;
        self.file = file;
        self.temp_name = name;
    }

    fn append(self: *Spool, bytes: []const u8) !void {
        if (self.file == null and !self.memory_spill and self.options.frame_limit != null and bytes.len > self.options.inline_limit_bytes - self.inline_bytes.items.len) try self.spill();
        if (self.file) |file| {
            try file.writeStreamingAll(io_mod.getIo(), bytes);
        } else {
            const needed = try std.math.add(usize, self.inline_bytes.items.len, bytes.len);
            if (self.options.frame_limit != null and !self.memory_spill) {
                // ArrayList's geometric growth must not overshoot the cap.
                if (needed > self.inline_bytes.capacity) {
                    const capacity = @min(self.options.inline_limit_bytes, @max(needed, self.inline_bytes.capacity + self.inline_bytes.capacity / 2 + 4096));
                    try self.inline_bytes.ensureTotalCapacityPrecise(self.alloc, capacity);
                }
                self.inline_bytes.appendSliceAssumeCapacity(bytes);
            } else try self.inline_bytes.appendSlice(self.alloc, bytes);
        }
    }

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Spool = @alignCast(@fieldParentPtr("writer", writer));
        self.append(writer.buffered()) catch |err| {
            self.failure = err;
            return error.WriteFailed;
        };
        writer.end = 0;
        var consumed: usize = 0;
        for (data, 0..) |part, index| {
            const repeat = if (index + 1 == data.len) splat else 1;
            for (0..repeat) |_| {
                self.append(part) catch |err| {
                    self.failure = err;
                    return error.WriteFailed;
                };
                consumed += part.len;
            }
        }
        return consumed;
    }
};

pub const Snapshot = struct {
    alloc: Allocator,
    seq: u64,
    body: union(enum) { inline_json: []u8, blob: drafts.BlobRef },
    lease: ?struct { store: *queries.BlobStore, connection_id: u64 } = null,
    published: bool = false,

    pub fn deinit(self: *Snapshot) void {
        if (self.body == .inline_json) self.alloc.free(self.body.inline_json) else if (!self.published) {
            if (self.lease) |lease| lease.store.releaseDownloadForConnection(lease.connection_id, self.body.blob.blob_id) catch |err| {
                @import("../telemetry/telemetry.zig").log(.err, "host", .{}, "snapshot download rollback failed err={s}", .{@errorName(err)});
            };
        }
        self.* = undefined;
    }

    /// A successfully queued response transfers download lifetime to the
    /// connection's final chunk, close, or fixed expiration deadline.
    pub fn publish(self: *Snapshot) void {
        self.published = true;
    }

    /// Attach always identifies the resolved session before a blob download.
    pub fn attachResult(self: *const Snapshot, session_id: []const u8, crew: []const u8) ![]u8 {
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"session_id\":");
        try std.json.Stringify.value(session_id, .{}, &out.writer);
        try self.writeField(&out.writer);
        try out.writer.writeAll(",\"crew\":");
        try out.writer.writeAll(crew);
        try out.writer.writeByte('}');
        return out.toOwnedSlice();
    }

    pub fn childResult(self: *Snapshot, child_id: []const u8) ![]u8 {
        if (self.body == .inline_json) {
            const bytes = self.body.inline_json;
            self.body.inline_json = &.{};
            return bytes;
        }
        return std.json.Stringify.valueAlloc(self.alloc, .{ .child_session_id = child_id, .snapshot_seq = self.seq, .snapshot_blob = self.body.blob }, .{ .emit_null_optional_fields = false });
    }

    pub fn backgroundResult(self: *Snapshot, turn_id: []const u8) ![]u8 {
        if (self.body == .inline_json) {
            const bytes = self.body.inline_json;
            self.body.inline_json = &.{};
            return bytes;
        }
        return std.json.Stringify.valueAlloc(self.alloc, .{ .turn_id = turn_id, .snapshot_seq = self.seq, .snapshot_blob = self.body.blob }, .{ .emit_null_optional_fields = false });
    }

    fn writeField(self: *const Snapshot, writer: *std.Io.Writer) !void {
        switch (self.body) {
            .inline_json => |bytes| {
                try writer.writeAll(",\"snapshot\":");
                try writer.writeAll(bytes);
            },
            .blob => |ref| {
                try writer.print(",\"snapshot_seq\":{d},\"snapshot_blob\":", .{self.seq});
                try std.json.Stringify.value(ref, .{ .emit_null_optional_fields = false }, writer);
            },
        }
    }
};

test "snapshot spool chooses exact encoded threshold and rolls back unpublished files and leases" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const encode = @import("encode.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var store = try queries.BlobStore.initProfile(alloc, root, .{});
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const value = try @import("snapshot_value.zig").borrow(arena.allocator(), .{ .seq = @as(u64, 7), .blocks = &.{.{ .text = "\"\"\"\"\"\"\"\"\"\"" }} }, .{});
    const expected = try encode.snapshot(alloc, value, .en);
    defer alloc.free(expected);
    for ([_]usize{ expected.len, expected.len - 1 }) |limit| {
        var spool: Spool = undefined;
        spool.init(alloc, &store, 91, .{ .frame_limit = 16 * 1024 * 1024, .inline_limit_bytes = limit });
        defer spool.deinit();
        try encode.writeSnapshot(alloc, &spool.writer, value, .en);
        var result = try spool.finish("threshold", 7);
        if (limit == expected.len) {
            defer result.deinit();
            try std.testing.expect(result.body == .inline_json);
            try std.testing.expectEqualStrings(expected, result.body.inline_json);
            try std.testing.expect(spool.file == null);
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), ".reirin", .{}));
        } else {
            try std.testing.expect(result.body == .blob);
            try std.testing.expectEqual(@as(usize, 0), spool.inline_bytes.capacity);
            try std.testing.expectEqual(@as(usize, 0), spool.inline_bytes.items.len);
            const stat = try spool.file.?.stat(io_mod.getIo());
            try std.testing.expectEqual(@as(u64, expected.len), stat.size);
            if (comptime builtin.os.tag != .windows) try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
            const id = try alloc.dupe(u8, result.body.blob.blob_id);
            defer alloc.free(id);
            var bytes = try store.getVerified(alloc, id);
            defer bytes.deinit(alloc);
            try std.testing.expectEqualStrings(expected, bytes.bytes);
            result.deinit();
            try std.testing.expectError(error.BlobNotFound, store.borrow(id));
        }
    }
    try std.testing.expectEqual(@as(u32, 0), store.blobs.count());
    var entries = store.directory.?.dir.iterate();
    while (try entries.next(io_mod.getIo())) |entry| try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".snapshot-"));
}

test "in process snapshot spool never opens a file even when native storage is unavailable" {
    const alloc = std.testing.allocator;
    var store = queries.BlobStore.init(alloc);
    defer store.deinit();
    var spool: Spool = undefined;
    spool.init(alloc, &store, 92, .{ .frame_limit = null, .inline_limit_bytes = 1 });
    defer spool.deinit();
    try spool.writer.writeAll("{\"seq\":8,\"blocks\":[]}");
    var result = try spool.finish("in-process", 8);
    defer result.deinit();
    try std.testing.expect(result.body == .inline_json);
    try std.testing.expectEqualStrings("{\"seq\":8,\"blocks\":[]}", result.body.inline_json);
    try std.testing.expect(spool.file == null);
    try std.testing.expectEqual(@as(u32, 0), store.blobs.count());
}

test "named review spool supports memory only leased blob deliveries" {
    const alloc = std.testing.allocator;
    var store = queries.BlobStore.init(alloc);
    defer store.deinit();
    var spool: Spool = undefined;
    spool.init(alloc, &store, 93, .{ .frame_limit = queries.wire_limit, .inline_limit_bytes = 2 });
    defer spool.deinit();
    const expected = "{\"lines\":[]}";
    try spool.writer.writeAll(expected);
    var document = try spool.finishNamed("frozen-review.json", 0);
    defer document.deinit();
    try std.testing.expect(document.body == .blob);
    try std.testing.expectEqualStrings("frozen-review.json", document.body.blob.name.?);
    try std.testing.expect(spool.file == null);
    const id = try alloc.dupe(u8, document.body.blob.blob_id);
    defer alloc.free(id);
    document.publish();
    var chunk = try store.getForConnection(alloc, 93, &.{}, id, 0, expected.len);
    defer chunk.deinit(alloc);
    const bytes = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(chunk.data_b64));
    defer alloc.free(bytes);
    try std.base64.standard.Decoder.decode(bytes, chunk.data_b64);
    try std.testing.expectEqualStrings(expected, bytes);
    try std.testing.expect(chunk.eof);
    try std.testing.expectError(error.BlobNotFound, store.borrow(id));
}
