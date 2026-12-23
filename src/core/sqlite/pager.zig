//! Read-only page source: the newest committed WAL frame for a page when one
//! exists, otherwise the page image in the main database file.
const std = @import("std");
const format = @import("format.zig");
const wal = @import("wal.zig");

pub const Error = error{ CorruptDatabase, PageOutOfRange } || std.Io.File.ReadPositionalError;

pub const Pager = struct {
    io: std.Io,
    db_file: std.Io.File,
    wal_file: ?std.Io.File,
    wal_index: ?wal.Index,
    header: format.Header,
    page_count: u32,

    pub const OpenError = format.HeaderError || Error || std.Io.File.OpenError || std.Io.File.StatError || std.mem.Allocator.Error;

    /// Opens `path` and its `-wal` sibling read-only. The `-shm` index and any
    /// rollback journal are ignored, and no file is ever written.
    pub fn open(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) OpenError!Pager {
        const db_file = try dir.openFile(io, path, .{ .allow_directory = false });
        errdefer db_file.close(io);
        var raw: [format.header_size]u8 = undefined;
        if (try db_file.readPositionalAll(io, &raw, 0) != raw.len) return error.NotADatabase;
        var header = try format.parseHeader(&raw);

        var wal_file: ?std.Io.File = null;
        var wal_index: ?wal.Index = null;
        errdefer if (wal_index) |*index| index.deinit(alloc);
        errdefer if (wal_file) |file| file.close(io);
        // Read version 2 marks WAL mode; legacy-mode databases ignore a stray WAL.
        if (raw[19] == 2) {
            const wal_path = try std.mem.concat(alloc, u8, &.{ path, "-wal" });
            defer alloc.free(wal_path);
            if (dir.openFile(io, wal_path, .{ .allow_directory = false })) |file| {
                wal_file = file;
                wal_index = try wal.load(alloc, io, file, header.page_size);
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => |e| return e,
            }
        }

        var pager: Pager = .{
            .io = io,
            .db_file = db_file,
            .wal_file = wal_file,
            .wal_index = wal_index,
            .header = header,
            .page_count = 0,
        };
        if (wal_index) |index| {
            pager.page_count = index.page_count;
            // Page 1 in the WAL carries the committed header.
            if (index.frames.get(1)) |offset| {
                if (try wal_file.?.readPositionalAll(io, &raw, offset) != raw.len) return error.CorruptDatabase;
                header = try format.parseHeader(&raw);
                if (header.page_size != pager.header.page_size) return error.CorruptDatabase;
                pager.header = header;
            }
        } else {
            const file_pages = try db_file.length(io) / header.page_size;
            pager.page_count = header.page_count orelse std.math.cast(u32, file_pages) orelse return error.CorruptDatabase;
        }
        if (pager.page_count == 0) return error.CorruptDatabase;
        return pager;
    }

    pub fn close(self: *Pager, alloc: std.mem.Allocator) void {
        if (self.wal_index) |*index| index.deinit(alloc);
        if (self.wal_file) |file| file.close(self.io);
        self.db_file.close(self.io);
        self.* = undefined;
    }

    pub fn pageSize(self: *const Pager) u32 {
        return self.header.page_size;
    }

    pub fn usableSize(self: *const Pager) u32 {
        return self.header.usableSize();
    }

    /// Reads page `page_no` (1-based) into `buf`, which is exactly one page long.
    pub fn readPage(self: *const Pager, page_no: u32, buf: []u8) Error!void {
        std.debug.assert(buf.len == self.header.page_size);
        if (page_no == 0 or page_no > self.page_count) return error.PageOutOfRange;
        if (self.wal_index) |index| {
            if (index.frames.get(page_no)) |offset| {
                if (try self.wal_file.?.readPositionalAll(self.io, buf, offset) != buf.len) return error.CorruptDatabase;
                return;
            }
        }
        const offset = @as(u64, page_no - 1) * self.header.page_size;
        const read = try self.db_file.readPositionalAll(self.io, buf, offset);
        if (read == buf.len) return;
        // Pages past the end of the main file exist only when the WAL grew the
        // database; a missing page in a legacy file means truncation.
        if (self.wal_index == null) return error.CorruptDatabase;
        @memset(buf[read..], 0);
    }
};
