//! Read-only write-ahead-log recovery: validates the WAL header, salts, and
//! cumulative checksums, and indexes the newest committed frame per page.
//! The `-shm` index is never consulted or written.
const std = @import("std");
const format = @import("format.zig");

const wal_header_size = 32;
const frame_header_size = 24;
const magic_little: u32 = 0x377f0682;
const magic_big: u32 = 0x377f0683;
const wal_version: u32 = 3007000;

pub const Index = struct {
    /// Page number to the file offset of that page's newest committed image.
    frames: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    /// Database size in pages after the last valid commit.
    page_count: u32,
    page_size: u32,

    pub fn deinit(self: *Index, alloc: std.mem.Allocator) void {
        self.frames.deinit(alloc);
        self.* = undefined;
    }
};

pub const LoadError = std.Io.File.ReadPositionalError || std.mem.Allocator.Error;

/// Returns null when the WAL is empty, has an invalid header, disagrees with
/// `db_page_size`, or holds no valid commit. A partially valid WAL yields the
/// frames through its last valid commit, matching SQLite recovery.
pub fn load(alloc: std.mem.Allocator, io: std.Io, file: std.Io.File, db_page_size: ?u32) LoadError!?Index {
    var header: [wal_header_size]u8 = undefined;
    if (try file.readPositionalAll(io, &header, 0) != header.len) return null;
    const magic = format.readU32(header[0..4]);
    if (magic != magic_little and magic != magic_big) return null;
    const big = magic == magic_big;
    if (format.readU32(header[4..8]) != wal_version) return null;
    const page_size = format.parsePageSize(format.readU32(header[8..12])) orelse return null;
    if (db_page_size) |expected| if (expected != page_size) return null;
    var sum: [2]u32 = .{ 0, 0 };
    checksum(big, header[0..24], &sum);
    if (sum[0] != format.readU32(header[24..28]) or sum[1] != format.readU32(header[28..32])) return null;
    const salt = header[16..24].*;

    const frame = try alloc.alloc(u8, frame_header_size + page_size);
    defer alloc.free(frame);
    var index: Index = .{ .page_count = 0, .page_size = page_size };
    errdefer index.deinit(alloc);
    var pending: std.ArrayList(struct { page: u32, offset: u64 }) = .empty;
    defer pending.deinit(alloc);

    var offset: u64 = wal_header_size;
    while (true) : (offset += frame.len) {
        if (try file.readPositionalAll(io, frame, offset) != frame.len) break;
        if (!std.mem.eql(u8, frame[8..16], &salt)) break;
        const page = format.readU32(frame[0..4]);
        if (page == 0) break;
        checksum(big, frame[0..8], &sum);
        checksum(big, frame[frame_header_size..], &sum);
        if (sum[0] != format.readU32(frame[16..20]) or sum[1] != format.readU32(frame[20..24])) break;
        try pending.append(alloc, .{ .page = page, .offset = offset + frame_header_size });
        const commit_size = format.readU32(frame[4..8]);
        if (commit_size != 0) {
            for (pending.items) |entry| try index.frames.put(alloc, entry.page, entry.offset);
            pending.clearRetainingCapacity();
            index.page_count = commit_size;
        }
    }
    if (index.page_count == 0) {
        index.deinit(alloc);
        return null;
    }
    return index;
}

/// The WAL checksum: Fibonacci-weighted sums over 32-bit words whose byte
/// order follows the header magic. `bytes.len` is a multiple of 8.
fn checksum(big: bool, bytes: []const u8, sum: *[2]u32) void {
    const endian: std.builtin.Endian = if (big) .big else .little;
    var s0 = sum[0];
    var s1 = sum[1];
    var i: usize = 0;
    while (i < bytes.len) : (i += 8) {
        s0 +%= std.mem.readInt(u32, bytes[i..][0..4], endian) +% s1;
        s1 +%= std.mem.readInt(u32, bytes[i + 4 ..][0..4], endian) +% s0;
    }
    sum.* = .{ s0, s1 };
}

/// Appends a frame with a correct checksum; used to build test fixtures.
fn appendTestFrame(alloc: std.mem.Allocator, wal: *std.ArrayList(u8), sum: *[2]u32, page: u32, commit_size: u32, data: []const u8) !void {
    var header: [frame_header_size]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], page, .big);
    std.mem.writeInt(u32, header[4..8], commit_size, .big);
    @memcpy(header[8..16], wal.items[16..24]);
    checksum(false, header[0..8], sum);
    checksum(false, data, sum);
    std.mem.writeInt(u32, header[16..20], sum[0], .big);
    std.mem.writeInt(u32, header[20..24], sum[1], .big);
    try wal.appendSlice(alloc, &header);
    try wal.appendSlice(alloc, data);
}

test "load keeps frames through the last valid commit and drops later ones" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var wal: std.ArrayList(u8) = .empty;
    defer wal.deinit(alloc);
    var header = [_]u8{0} ** wal_header_size;
    std.mem.writeInt(u32, header[0..4], magic_little, .big);
    std.mem.writeInt(u32, header[4..8], wal_version, .big);
    std.mem.writeInt(u32, header[8..12], 512, .big);
    @memcpy(header[16..24], "saltsalt");
    var sum: [2]u32 = .{ 0, 0 };
    checksum(false, header[0..24], &sum);
    std.mem.writeInt(u32, header[24..28], sum[0], .big);
    std.mem.writeInt(u32, header[28..32], sum[1], .big);
    try wal.appendSlice(alloc, &header);

    const page = [_]u8{7} ** 512;
    try appendTestFrame(alloc, &wal, &sum, 2, 0, &page); // frame 0: uncommitted
    try appendTestFrame(alloc, &wal, &sum, 3, 3, &page); // frame 1: commit, size 3
    try appendTestFrame(alloc, &wal, &sum, 2, 0, &page); // frame 2: newer page 2
    try appendTestFrame(alloc, &wal, &sum, 4, 4, &page); // frame 3: commit, size 4
    try appendTestFrame(alloc, &wal, &sum, 2, 0, &page); // frame 4: never committed
    const frame_len: u64 = frame_header_size + 512;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "x.db-wal", .data = wal.items });
    {
        const file = try tmp.dir.openFile(io, "x.db-wal", .{});
        defer file.close(io);
        var index = (try load(alloc, io, file, 512)).?;
        defer index.deinit(alloc);
        try std.testing.expectEqual(@as(u32, 4), index.page_count);
        try std.testing.expectEqual(@as(u32, 3), index.frames.count());
        try std.testing.expectEqual(wal_header_size + 2 * frame_len + frame_header_size, index.frames.get(2).?);
        try std.testing.expect(try load(alloc, io, file, 4096) == null);
    }

    // A bad checksum in the second commit falls back to the first commit.
    wal.items[wal_header_size + 3 * frame_len + frame_header_size] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = "x.db-wal", .data = wal.items });
    {
        const file = try tmp.dir.openFile(io, "x.db-wal", .{});
        defer file.close(io);
        var index = (try load(alloc, io, file, null)).?;
        defer index.deinit(alloc);
        try std.testing.expectEqual(@as(u32, 3), index.page_count);
        try std.testing.expectEqual(wal_header_size + frame_header_size, index.frames.get(2).?);
    }

    // A salt mismatch on the first frame leaves no valid commit.
    wal.items[wal_header_size + 8] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = "x.db-wal", .data = wal.items });
    {
        const file = try tmp.dir.openFile(io, "x.db-wal", .{});
        defer file.close(io);
        try std.testing.expect(try load(alloc, io, file, null) == null);
    }
}
