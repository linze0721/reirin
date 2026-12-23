//! In-order traversal of table b-trees, including overflow-page payloads.
const std = @import("std");
const format = @import("format.zig");
const Pager = @import("pager.zig").Pager;

pub const Error = error{ PageCycle, PayloadTooLarge, OutOfMemory } || @import("pager.zig").Error;

/// SQLite's own cursor depth bound; deeper trees are corrupt.
const max_depth = 20;
/// SQLite's hard upper bound for any string or blob (SQLITE_MAX_LENGTH).
const max_payload = 1_000_000_000;

const page_type_table_interior = 0x05;
const page_type_table_leaf = 0x0d;

pub const Cell = struct {
    rowid: i64,
    /// Borrowed from the cursor; valid until the next call to `next` or `deinit`.
    payload: []const u8,
};

const Level = struct {
    page: []u8,
    /// Offset of the b-tree page header: 100 on page 1, else 0.
    header_offset: usize,
    cell_count: u16,
    leaf: bool,
    right_child: u32,
    /// Next cell to visit; for interior pages `cell_count` means the right child.
    index: usize,
};

pub const Cursor = struct {
    alloc: std.mem.Allocator,
    pager: *const Pager,
    root: u32,
    started: bool,
    depth: usize,
    levels: [max_depth]Level,
    /// One page buffer per depth, allocated as the traversal first reaches it.
    buffers: [max_depth]?[]u8,
    /// Pages already entered by this scan, so a shared or looping page is an error.
    visited: std.DynamicBitSetUnmanaged,
    overflow: std.ArrayList(u8),
    /// Overflow page buffer, allocated on the first spilled payload.
    overflow_page: ?[]u8,
    last_rowid: ?i64,

    pub fn init(alloc: std.mem.Allocator, pager: *const Pager, root: u32) Error!Cursor {
        if (root == 0 or root > pager.page_count) return error.PageOutOfRange;
        return .{
            .alloc = alloc,
            .pager = pager,
            .root = root,
            .started = false,
            .depth = 0,
            .levels = undefined,
            .buffers = @splat(null),
            .visited = try .initEmpty(alloc, @as(usize, pager.page_count) + 1),
            .overflow = .empty,
            .overflow_page = null,
            .last_rowid = null,
        };
    }

    pub fn deinit(self: *Cursor) void {
        for (self.buffers) |buffer| if (buffer) |b| self.alloc.free(b);
        self.visited.deinit(self.alloc);
        self.overflow.deinit(self.alloc);
        if (self.overflow_page) |page| self.alloc.free(page);
        self.* = undefined;
    }

    /// Returns the next cell in ascending rowid order, or null at the end.
    pub fn next(self: *Cursor) Error!?Cell {
        if (!self.started) {
            self.started = true;
            try self.push(self.root);
        }
        while (self.depth > 0) {
            const level = &self.levels[self.depth - 1];
            if (level.leaf) {
                if (level.index < level.cell_count) {
                    const offset = try self.cellOffset(level.*, level.index);
                    level.index += 1;
                    const cell = try self.leafCell(level.page, offset);
                    if (self.last_rowid) |last| if (cell.rowid <= last) return error.CorruptDatabase;
                    self.last_rowid = cell.rowid;
                    return cell;
                }
                self.depth -= 1;
                continue;
            }
            if (level.index < level.cell_count) {
                const offset = try self.cellOffset(level.*, level.index);
                level.index += 1;
                if (offset + 4 > self.pager.usableSize()) return error.CorruptDatabase;
                try self.push(format.readU32(level.page[offset..][0..4]));
            } else if (level.index == level.cell_count) {
                level.index += 1;
                try self.push(level.right_child);
            } else {
                self.depth -= 1;
            }
        }
        return null;
    }

    fn push(self: *Cursor, page_no: u32) Error!void {
        if (self.depth == max_depth) return error.CorruptDatabase;
        if (page_no == 0 or page_no > self.pager.page_count) return error.PageOutOfRange;
        if (self.visited.isSet(page_no)) return error.PageCycle;
        self.visited.set(page_no);
        const page_size = self.pager.pageSize();
        const buffer = self.buffers[self.depth] orelse blk: {
            const allocated = try self.alloc.alloc(u8, page_size);
            self.buffers[self.depth] = allocated;
            break :blk allocated;
        };
        try self.pager.readPage(page_no, buffer);
        const header_offset: usize = if (page_no == 1) format.header_size else 0;
        const header = buffer[header_offset..];
        const leaf = switch (header[0]) {
            page_type_table_leaf => true,
            page_type_table_interior => false,
            else => return error.CorruptDatabase,
        };
        const header_len: usize = if (leaf) 8 else 12;
        const cell_count = format.readU16(header[3..5]);
        if (header_offset + header_len + @as(usize, cell_count) * 2 > self.pager.usableSize()) return error.CorruptDatabase;
        self.levels[self.depth] = .{
            .page = buffer,
            .header_offset = header_offset,
            .cell_count = cell_count,
            .leaf = leaf,
            .right_child = if (leaf) 0 else format.readU32(header[8..12]),
            .index = 0,
        };
        self.depth += 1;
    }

    fn cellOffset(self: *const Cursor, level: Level, index: usize) Error!usize {
        const header_len: usize = if (level.leaf) 8 else 12;
        const pointers = level.header_offset + header_len;
        const offset = format.readU16(level.page[pointers + index * 2 ..][0..2]);
        if (offset < pointers + @as(usize, level.cell_count) * 2 or offset >= self.pager.usableSize()) return error.CorruptDatabase;
        return offset;
    }

    fn leafCell(self: *Cursor, page: []const u8, offset: usize) Error!Cell {
        const usable = self.pager.usableSize();
        const cell = page[offset..usable];
        const size = try format.readVarint(cell);
        const rowid = try format.readVarint(cell[size.len..]);
        if (size.value > max_payload) return error.PayloadTooLarge;
        const payload_len: usize = @intCast(size.value);
        const start = size.len + rowid.len;
        const local = localPayloadSize(usable, payload_len);
        const local_end = start + local;
        const result_rowid: i64 = @bitCast(rowid.value);
        if (local == payload_len) {
            if (local_end > cell.len) return error.CorruptDatabase;
            return .{ .rowid = result_rowid, .payload = cell[start..local_end] };
        }
        if (local_end + 4 > cell.len) return error.CorruptDatabase;
        // Each overflow page holds usable - 4 bytes, so a corrupt size cannot
        // need more pages than the database has.
        if ((payload_len - local) / (usable - 4) >= self.pager.page_count) return error.CorruptDatabase;
        self.overflow.clearRetainingCapacity();
        try self.overflow.ensureTotalCapacity(self.alloc, payload_len);
        self.overflow.appendSliceAssumeCapacity(cell[start..local_end]);
        var page_no = format.readU32(cell[local_end..][0..4]);
        const scratch = self.overflow_page orelse blk: {
            const allocated = try self.alloc.alloc(u8, self.pager.pageSize());
            self.overflow_page = allocated;
            break :blk allocated;
        };
        while (self.overflow.items.len < payload_len) {
            if (page_no == 0 or page_no > self.pager.page_count) return error.PageOutOfRange;
            if (self.visited.isSet(page_no)) return error.PageCycle;
            self.visited.set(page_no);
            try self.pager.readPage(page_no, scratch);
            const take = @min(usable - 4, payload_len - self.overflow.items.len);
            self.overflow.appendSliceAssumeCapacity(scratch[4..][0..take]);
            page_no = format.readU32(scratch[0..4]);
        }
        if (page_no != 0) return error.CorruptDatabase;
        return .{ .rowid = result_rowid, .payload = self.overflow.items };
    }
};

/// Bytes of a table-leaf payload stored on the b-tree page itself.
fn localPayloadSize(usable: u32, payload_len: usize) usize {
    const max_local: usize = usable - 35;
    if (payload_len <= max_local) return payload_len;
    const min_local: usize = (usable - 12) * 32 / 255 - 23;
    const k = min_local + (payload_len - min_local) % (usable - 4);
    return if (k <= max_local) k else min_local;
}

test "localPayloadSize matches the file-format spill thresholds" {
    try std.testing.expectEqual(@as(usize, 4061), localPayloadSize(4096, 4061));
    // 4062 bytes spill: M=489, K=489+(4062-489)%4092=4062 > X, so M stays local.
    try std.testing.expectEqual(@as(usize, 489), localPayloadSize(4096, 4062));
    // K fits when the remainder is small: P = M + 4092 + 10.
    try std.testing.expectEqual(@as(usize, 499), localPayloadSize(4096, 489 + 4092 + 10));
}
