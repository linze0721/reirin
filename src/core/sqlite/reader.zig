//! Read-only SQLite database reader built only on std. It opens a database and
//! its committed WAL frames, looks up rowid tables through `sqlite_schema`, and
//! iterates their rows in rowid order. No file is ever created or modified.
//! Supports UTF-8 databases; index b-trees and WITHOUT ROWID tables are not read.
const std = @import("std");
const format = @import("format.zig");
const schema = @import("schema.zig");
const btree = @import("btree.zig");
const pager_mod = @import("pager.zig");

pub const Value = format.Value;
pub const Column = schema.Column;

pub const Error = error{
    CorruptDatabase,
    PageOutOfRange,
    PageCycle,
    PayloadTooLarge,
    TableNotFound,
    UnsupportedTable,
    UnsupportedTableSql,
    WithoutRowidTable,
} || std.mem.Allocator.Error || std.Io.File.ReadPositionalError;

pub const OpenError = pager_mod.Pager.OpenError;

pub const Database = struct {
    alloc: std.mem.Allocator,
    pager: pager_mod.Pager,

    /// Opens `path` relative to `dir` read-only, including committed frames
    /// from its `-wal` file. The result must not move while a `Rows` is live.
    pub fn open(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) OpenError!Database {
        return .{ .alloc = alloc, .pager = try .open(alloc, io, dir, path) };
    }

    pub fn close(self: *Database) void {
        self.pager.close(self.alloc);
        self.* = undefined;
    }

    /// Looks up a rowid table by case-insensitive name. `sqlite_schema` (and
    /// its alias `sqlite_master`) resolve to the schema table itself. The
    /// caller owns the result and releases it with `Table.deinit`.
    pub fn table(self: *const Database, name: []const u8) Error!Table {
        if (std.ascii.eqlIgnoreCase(name, "sqlite_schema") or std.ascii.eqlIgnoreCase(name, "sqlite_master")) {
            return Table.init(self.alloc, name, 1, "CREATE TABLE sqlite_schema(type text, name text, tbl_name text, rootpage integer, sql text)");
        }
        const schema_table = try self.table("sqlite_schema");
        defer schema_table.deinit();
        var rows = try schema_table.rows(self);
        defer rows.deinit();
        while (try rows.next()) |row| {
            const kind = row.values[0];
            const row_name = row.values[1];
            if (kind != .text or !std.mem.eql(u8, kind.text, "table")) continue;
            if (row_name != .text or !std.ascii.eqlIgnoreCase(row_name.text, name)) continue;
            const root = switch (row.values[3]) {
                .integer => |page| page,
                else => return error.CorruptDatabase,
            };
            // Virtual tables have root page 0 and no b-tree.
            if (root == 0) return error.UnsupportedTable;
            const sql = switch (row.values[4]) {
                .text => |text| text,
                else => return error.CorruptDatabase,
            };
            const root_page = std.math.cast(u32, root) orelse return error.PageOutOfRange;
            return Table.init(self.alloc, row_name.text, root_page, sql);
        }
        return error.TableNotFound;
    }
};

pub const Table = struct {
    arena: *std.heap.ArenaAllocator,
    name: []const u8,
    root_page: u32,
    columns: []const Column,
    /// Index of the `INTEGER PRIMARY KEY` column that aliases the rowid.
    rowid_column: ?usize,

    fn init(alloc: std.mem.Allocator, name: []const u8, root_page: u32, sql: []const u8) Error!Table {
        const arena = try alloc.create(std.heap.ArenaAllocator);
        arena.* = .init(alloc);
        errdefer {
            arena.deinit();
            alloc.destroy(arena);
        }
        const shape = try schema.parseCreateTable(arena.allocator(), sql);
        return .{
            .arena = arena,
            .name = try arena.allocator().dupe(u8, name),
            .root_page = root_page,
            .columns = shape.columns,
            .rowid_column = shape.rowid_column,
        };
    }

    pub fn deinit(self: Table) void {
        const alloc = self.arena.child_allocator;
        self.arena.deinit();
        alloc.destroy(self.arena);
    }

    /// Case-insensitive column lookup, matching SQL identifier rules.
    pub fn columnIndex(self: *const Table, name: []const u8) ?usize {
        for (self.columns, 0..) |column, i| {
            if (std.ascii.eqlIgnoreCase(column.name, name)) return i;
        }
        return null;
    }

    /// Starts a rowid-order scan. `db` and this table must outlive the result,
    /// which the caller releases with `Rows.deinit`.
    pub fn rows(self: *const Table, db: *const Database) Error!Rows {
        return .{
            .table = self,
            .cursor = try .init(db.alloc, &db.pager, self.root_page),
            .values = .empty,
            .resolved = .empty,
        };
    }
};

pub const Row = struct {
    rowid: i64,
    /// One value per table column, rowid aliases and ADD COLUMN defaults
    /// already applied. Text and blob bytes are borrowed from the scan and
    /// stay valid only until the next `Rows.next` or `Rows.deinit`; use
    /// `Value.dupe` to keep a copy.
    values: []const Value,
    table: *const Table,

    pub fn get(self: Row, index: usize) Value {
        return self.values[index];
    }

    pub fn getByName(self: Row, name: []const u8) ?Value {
        return self.values[self.table.columnIndex(name) orelse return null];
    }
};

pub const Rows = struct {
    table: *const Table,
    cursor: btree.Cursor,
    values: std.ArrayList(Value),
    resolved: std.ArrayList(Value),

    pub fn deinit(self: *Rows) void {
        const alloc = self.cursor.alloc;
        self.cursor.deinit();
        self.values.deinit(alloc);
        self.resolved.deinit(alloc);
        self.* = undefined;
    }

    /// Returns the next row in ascending rowid order, or null at the end.
    /// VIRTUAL generated columns and defaults this reader cannot evaluate read
    /// as null.
    pub fn next(self: *Rows) Error!?Row {
        const alloc = self.cursor.alloc;
        const cell = try self.cursor.next() orelse return null;
        try format.decodeRecord(alloc, cell.payload, &self.values);
        self.resolved.clearRetainingCapacity();
        try self.resolved.ensureTotalCapacity(alloc, self.table.columns.len);
        for (self.table.columns, 0..) |column, i| {
            const index = column.record_index orelse {
                self.resolved.appendAssumeCapacity(.null);
                continue;
            };
            var value: Value = if (index < self.values.items.len) self.values.items[index] else column.default orelse .null;
            if (self.table.rowid_column == i and value == .null) value = .{ .integer = cell.rowid };
            self.resolved.appendAssumeCapacity(value);
        }
        return .{ .rowid = cell.rowid, .values = self.resolved.items, .table = self.table };
    }
};

const test_tier = @import("test_tier");

/// Encodes a record of small integers and text, enough for hand-built pages.
fn testRecord(buf: []u8, values: []const Value) []const u8 {
    var header_len: usize = 1;
    var body_len: usize = 0;
    for (values) |value| switch (value) {
        .null => header_len += 1,
        .integer => {
            header_len += 1;
            body_len += 1;
        },
        .text => |text| {
            header_len += if (text.len * 2 + 13 < 128) 1 else 2;
            body_len += text.len;
        },
        else => unreachable,
    };
    buf[0] = @intCast(header_len);
    var header_pos: usize = 1;
    var body_pos = header_len;
    for (values) |value| switch (value) {
        .null => {
            buf[header_pos] = 0;
            header_pos += 1;
        },
        .integer => |int| {
            buf[header_pos] = 1;
            header_pos += 1;
            buf[body_pos] = @bitCast(@as(i8, @intCast(int)));
            body_pos += 1;
        },
        .text => |text| {
            const serial = text.len * 2 + 13;
            if (serial < 128) {
                buf[header_pos] = @intCast(serial);
                header_pos += 1;
            } else {
                buf[header_pos] = @intCast(0x80 | (serial >> 7));
                buf[header_pos + 1] = @intCast(serial & 0x7f);
                header_pos += 2;
            }
            @memcpy(buf[body_pos..][0..text.len], text);
            body_pos += text.len;
        },
        else => unreachable,
    };
    return buf[0..body_pos];
}

/// Writes a table leaf (type 0x0d) holding `payloads` with rowids 1..n.
/// Cells use one-byte varints, so payloads stay under 128 bytes.
fn testLeafPage(page: []u8, header_offset: usize, payloads: []const []const u8) void {
    var content_end = page.len;
    page[header_offset] = 0x0d;
    std.mem.writeInt(u16, page[header_offset + 3 ..][0..2], @intCast(payloads.len), .big);
    for (payloads, 0..) |payload, i| {
        content_end -= payload.len + 2;
        page[content_end] = @intCast(payload.len);
        page[content_end + 1] = @intCast(i + 1);
        @memcpy(page[content_end + 2 ..][0..payload.len], payload);
        std.mem.writeInt(u16, page[header_offset + 8 + i * 2 ..][0..2], @intCast(content_end), .big);
    }
    std.mem.writeInt(u16, page[header_offset + 5 ..][0..2], @intCast(content_end), .big);
}

fn testDatabaseImage(image: *[3 * 512]u8) void {
    @memset(image, 0);
    @memcpy(image[0..16], "SQLite format 3\x00");
    std.mem.writeInt(u16, image[16..18], 512, .big);
    image[18] = 1;
    image[19] = 1;
    image[21] = 64;
    image[22] = 32;
    image[23] = 32;
    std.mem.writeInt(u32, image[28..32], 3, .big);
    std.mem.writeInt(u32, image[44..48], 4, .big);
    std.mem.writeInt(u32, image[56..60], 1, .big);
    var schema_buf: [128]u8 = undefined;
    const schema_record = testRecord(&schema_buf, &.{
        .{ .text = "table" },
        .{ .text = "t" },
        .{ .text = "t" },
        .{ .integer = 2 },
        .{ .text = "CREATE TABLE t(id INTEGER PRIMARY KEY, \"label\" TEXT)" },
    });
    testLeafPage(image[0..512], format.header_size, &.{schema_record});
    var row_a: [16]u8 = undefined;
    var row_b: [16]u8 = undefined;
    testLeafPage(image[512..1024], 0, &.{
        testRecord(&row_a, &.{ .null, .{ .text = "one" } }),
        testRecord(&row_b, &.{ .null, .{ .text = "two" } }),
    });
}

test "Database reads a hand-built page image and rejects page cycles and bad pointers" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var image: [3 * 512]u8 = undefined;
    testDatabaseImage(&image);
    try tmp.dir.writeFile(io, .{ .sub_path = "hand.db", .data = &image });
    {
        var db = try Database.open(alloc, io, tmp.dir, "hand.db");
        defer db.close();
        try std.testing.expectError(error.TableNotFound, db.table("missing"));
        const t = try db.table("T");
        defer t.deinit();
        try std.testing.expectEqual(@as(?usize, 0), t.rowid_column);
        var rows = try t.rows(&db);
        defer rows.deinit();
        const first = (try rows.next()).?;
        try std.testing.expectEqual(@as(i64, 1), first.get(0).integer);
        try std.testing.expectEqualStrings("one", first.getByName("LABEL").?.text);
        const second = (try rows.next()).?;
        try std.testing.expectEqual(@as(i64, 2), second.rowid);
        try std.testing.expectEqualStrings("two", second.get(1).text);
        try std.testing.expect(try rows.next() == null);
    }

    // Page 2 becomes an interior page whose children are itself, then a page
    // past the end of the database.
    const cases = [_]struct { child: u32, err: Error }{
        .{ .child = 2, .err = error.PageCycle },
        .{ .child = 9, .err = error.PageOutOfRange },
    };
    for (cases) |case| {
        testDatabaseImage(&image);
        const page = image[512..1024];
        @memset(page, 0);
        page[0] = 0x05;
        std.mem.writeInt(u32, page[8..12], case.child, .big);
        try tmp.dir.writeFile(io, .{ .sub_path = "hand.db", .data = &image });
        var db = try Database.open(alloc, io, tmp.dir, "hand.db");
        defer db.close();
        const t = try db.table("t");
        defer t.deinit();
        var rows = try t.rows(&db);
        defer rows.deinit();
        try std.testing.expectError(case.err, rows.next());
    }

    // A cell pointer past the usable page is corrupt, not a crash.
    testDatabaseImage(&image);
    std.mem.writeInt(u16, image[512 + 8 ..][0..2], 600, .big);
    try tmp.dir.writeFile(io, .{ .sub_path = "hand.db", .data = &image });
    var db = try Database.open(alloc, io, tmp.dir, "hand.db");
    defer db.close();
    const t = try db.table("t");
    defer t.deinit();
    var rows = try t.rows(&db);
    defer rows.deinit();
    try std.testing.expectError(error.CorruptDatabase, rows.next());
}

/// Runs the sqlite3 CLI in `dir`, one dot-command or statement per argument.
fn runSqlite(dir: std.Io.Dir, db_name: []const u8, commands: []const []const u8) !void {
    const alloc = std.testing.allocator;
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(alloc);
    try argv.appendSlice(alloc, &.{ "sqlite3", "-bail", db_name });
    try argv.appendSlice(alloc, commands);
    const result = std.process.run(alloc, std.testing.io, .{ .argv = argv.items, .cwd = .{ .dir = dir } }) catch |err| switch (err) {
        error.FileNotFound => return test_tier.skip(.missing_tool, "sqlite3 is unavailable"),
        else => return err,
    };
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("sqlite3 failed: {s}\n", .{result.stderr});
        return error.SqliteFailed;
    }
}

test "Database scans a deep multi-page table with every serial type and quoted names" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try runSqlite(tmp.dir, "multi.db", &.{
        "PRAGMA page_size=512",
        "CREATE TABLE \"Big \"\"T\"\"\" (`id` INTEGER PRIMARY KEY, [label] TEXT NOT NULL, CONSTRAINT c CHECK (length(label) > 0))",
        "WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM c WHERE i<4000) INSERT INTO \"Big \"\"T\"\"\" SELECT i * 3, printf('row-%06d-%s', i, substr('abcdefghijklmnopqrstuvwxyz', 1 + i % 26)) FROM c",
        "CREATE TABLE types(n, i8, i16, i24, i32, i48, i64, f, zero, one, empty_text TEXT, empty_blob BLOB, txt TEXT, blb BLOB, rid INTEGER PRIMARY KEY)",
        "INSERT INTO types VALUES (NULL, -128, 32767, -8388608, 2147483647, -140737488355328, 9223372036854775807, -1.25, 0, 1, '', x'', 'h\u{e9}llo', x'00ff10', 42)",
        "ALTER TABLE types ADD COLUMN added_real REAL DEFAULT 2",
        "ALTER TABLE types ADD COLUMN added_text TEXT DEFAULT 'it''s'",
        "ALTER TABLE types ADD COLUMN added_null",
    });
    var db = try Database.open(alloc, io, tmp.dir, "multi.db");
    defer db.close();

    {
        const t = try db.table("big \"t\"");
        defer t.deinit();
        try std.testing.expectEqualStrings("Big \"T\"", t.name);
        try std.testing.expectEqual(@as(usize, 2), t.columns.len);
        try std.testing.expectEqualStrings("label", t.columns[1].name);
        var rows = try t.rows(&db);
        defer rows.deinit();
        var count: i64 = 0;
        var expected_label: [64]u8 = undefined;
        while (try rows.next()) |row| {
            count += 1;
            try std.testing.expectEqual(count * 3, row.rowid);
            try std.testing.expectEqual(count * 3, row.getByName("id").?.integer);
            const letter = "abcdefghijklmnopqrstuvwxyz"[@intCast(@mod(count, 26))..];
            const label = try std.fmt.bufPrint(&expected_label, "row-{d:0>6}-{s}", .{ @as(u64, @intCast(count)), letter });
            try std.testing.expectEqualStrings(label, row.get(1).text);
        }
        try std.testing.expectEqual(@as(i64, 4000), count);
        // 4000 rows of ~40 bytes fill about 270 512-byte pages, which needs
        // two interior levels above the leaves.
        try std.testing.expect(rows.cursor.visited.count() > 250);
    }

    const t = try db.table("types");
    defer t.deinit();
    try std.testing.expectEqual(@as(?usize, 14), t.rowid_column);
    var rows = try t.rows(&db);
    defer rows.deinit();
    const row = (try rows.next()).?;
    const expected = [_]Value{
        .null,
        .{ .integer = -128 },
        .{ .integer = 32767 },
        .{ .integer = -8388608 },
        .{ .integer = 2147483647 },
        .{ .integer = -140737488355328 },
        .{ .integer = std.math.maxInt(i64) },
        .{ .float = -1.25 },
        .{ .integer = 0 },
        .{ .integer = 1 },
        .{ .text = "" },
        .{ .blob = "" },
        .{ .text = "h\u{e9}llo" },
        .{ .blob = "\x00\xff\x10" },
        .{ .integer = 42 },
        .{ .float = 2 },
        .{ .text = "it's" },
        .null,
    };
    try std.testing.expectEqual(expected.len, row.values.len);
    for (expected, row.values) |want, got| {
        try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .text, .blob => |bytes| try std.testing.expectEqualSlices(u8, bytes, switch (got) {
                .text, .blob => |got_bytes| got_bytes,
                else => unreachable,
            }),
            else => try std.testing.expectEqual(want, got),
        }
    }
    try std.testing.expectEqual(@as(i64, 42), row.rowid);
    try std.testing.expect(try rows.next() == null);
}

/// The text `printf('%07d', i)` concatenated for i in 0..count, as generated
/// by the SQL in `overflow_text_sql`.
fn expectOverflowText(text: []const u8, count: usize) !void {
    try std.testing.expectEqual(count * 7, text.len);
    var expected: [7]u8 = undefined;
    for (0..count) |i| {
        _ = try std.fmt.bufPrint(&expected, "{d:0>7}", .{i});
        try std.testing.expectEqualStrings(&expected, text[i * 7 ..][0..7]);
    }
}

fn overflowTextSql(buf: []u8, table: []const u8, count: usize) ![]const u8 {
    return std.fmt.bufPrint(buf, "INSERT INTO {s}(body) SELECT group_concat(printf('%07d', i), '') FROM (WITH RECURSIVE c(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM c WHERE i<{d}) SELECT i FROM c)", .{ table, count - 1 });
}

test "Database follows overflow chains at 4096 and 65536 byte page sizes" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sql_small: [256]u8 = undefined;
    var sql_large: [256]u8 = undefined;
    try runSqlite(tmp.dir, "small.db", &.{
        "CREATE TABLE docs(id INTEGER PRIMARY KEY, body TEXT)",
        try overflowTextSql(&sql_small, "docs", 3000),
        "INSERT INTO docs(body) VALUES ('short')",
    });
    try runSqlite(tmp.dir, "large.db", &.{
        "PRAGMA page_size=65536",
        "CREATE TABLE docs(id INTEGER PRIMARY KEY, body TEXT)",
        try overflowTextSql(&sql_large, "docs", 30000),
    });
    const cases = [_]struct { name: []const u8, page_size: u32, count: usize }{
        .{ .name = "small.db", .page_size = 4096, .count = 3000 },
        .{ .name = "large.db", .page_size = 65536, .count = 30000 },
    };
    for (cases) |case| {
        var db = try Database.open(alloc, io, tmp.dir, case.name);
        defer db.close();
        try std.testing.expectEqual(case.page_size, db.pager.pageSize());
        const t = try db.table("docs");
        defer t.deinit();
        var rows = try t.rows(&db);
        defer rows.deinit();
        const row = (try rows.next()).?;
        try std.testing.expect(row.get(1).text.len > case.page_size);
        try expectOverflowText(row.get(1).text, case.count);
        const owned = try row.get(1).dupe(alloc);
        defer owned.free(alloc);
        if (case.page_size == 4096) {
            try std.testing.expectEqualStrings("short", (try rows.next()).?.get(1).text);
            try expectOverflowText(owned.text, case.count);
        }
        try std.testing.expect(try rows.next() == null);
    }
}

test "Database prefers committed WAL frames and ignores uncommitted ones without writing files" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The first session checkpoints on close, so "old" lives in the main file.
    try runSqlite(tmp.dir, "w.db", &.{
        "PRAGMA journal_mode=WAL",
        "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)",
        "INSERT INTO t(v) VALUES ('old')",
    });
    try runSqlite(tmp.dir, "w.db", &.{
        ".dbconfig no_ckpt_on_close on",
        "UPDATE t SET v = 'new'",
        "INSERT INTO t(v) VALUES ('second')",
        "CREATE TABLE wal_only(x)",
        "INSERT INTO wal_only VALUES (7)",
    });
    const committed_wal = try tmp.dir.readFileAlloc(io, "w.db-wal", alloc, .unlimited);
    const committed_wal_len = committed_wal.len;
    alloc.free(committed_wal);
    // A one-page cache spills this open transaction into the WAL; the CLI
    // exits without COMMIT, leaving valid but uncommitted frames behind.
    try runSqlite(tmp.dir, "w.db", &.{
        ".dbconfig no_ckpt_on_close on",
        "PRAGMA cache_size=1",
        "PRAGMA cache_spill=1",
        "BEGIN",
        "UPDATE t SET v = 'uncommitted'",
        "WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM c WHERE i<2000) INSERT INTO t(v) SELECT printf('%0200d', i) FROM c",
    });

    const names = [_][]const u8{ "w.db", "w.db-wal", "w.db-shm" };
    var before: [names.len][]u8 = undefined;
    for (names, 0..) |name, i| before[i] = try tmp.dir.readFileAlloc(io, name, alloc, .unlimited);
    defer for (before) |bytes| alloc.free(bytes);
    // The uncommitted transaction appended frames after the committed ones.
    try std.testing.expect(before[1].len > committed_wal_len);

    {
        var db = try Database.open(alloc, io, tmp.dir, "w.db");
        defer db.close();
        const t = try db.table("t");
        defer t.deinit();
        var rows = try t.rows(&db);
        defer rows.deinit();
        try std.testing.expectEqualStrings("new", (try rows.next()).?.get(1).text);
        try std.testing.expectEqualStrings("second", (try rows.next()).?.get(1).text);
        try std.testing.expect(try rows.next() == null);
        const wal_only = try db.table("wal_only");
        defer wal_only.deinit();
        var wal_rows = try wal_only.rows(&db);
        defer wal_rows.deinit();
        try std.testing.expectEqual(@as(i64, 7), (try wal_rows.next()).?.get(0).integer);
    }
    for (names, before) |name, bytes| {
        const after = try tmp.dir.readFileAlloc(io, name, alloc, .unlimited);
        defer alloc.free(after);
        try std.testing.expectEqualSlices(u8, bytes, after);
    }
}

test "Database returns errors for truncated, mislabeled, and corrupt files" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try runSqlite(tmp.dir, "good.db", &.{
        "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)",
        "WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM c WHERE i<500) INSERT INTO t(v) SELECT printf('%0100d', i) FROM c",
    });
    const good = try tmp.dir.readFileAlloc(io, "good.db", alloc, .unlimited);
    defer alloc.free(good);
    const bad = try alloc.dupe(u8, good);
    defer alloc.free(bad);

    try tmp.dir.writeFile(io, .{ .sub_path = "bad.db", .data = good[0..50] });
    try std.testing.expectError(error.NotADatabase, Database.open(alloc, io, tmp.dir, "bad.db"));

    @memcpy(bad[0..6], "MySQL ");
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.db", .data = bad });
    try std.testing.expectError(error.NotADatabase, Database.open(alloc, io, tmp.dir, "bad.db"));

    @memcpy(bad, good);
    std.mem.writeInt(u32, bad[56..60], 2, .big);
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.db", .data = bad });
    try std.testing.expectError(error.UnsupportedTextEncoding, Database.open(alloc, io, tmp.dir, "bad.db"));

    // A file cut mid-table fails when the scan reaches the missing pages.
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.db", .data = good[0 .. 3 * 4096 + 100] });
    {
        var db = try Database.open(alloc, io, tmp.dir, "bad.db");
        defer db.close();
        const t = try db.table("t");
        defer t.deinit();
        var rows = try t.rows(&db);
        defer rows.deinit();
        const result = while (true) {
            const row = rows.next() catch |err| break err;
            if (row == null) break error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(error.CorruptDatabase, result);
    }

    // Overwriting a leaf page with garbage yields an error from the scan.
    @memcpy(bad, good);
    @memset(bad[2 * 4096 ..][0..4096], 0xa5);
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.db", .data = bad });
    var db = try Database.open(alloc, io, tmp.dir, "bad.db");
    defer db.close();
    const t = try db.table("t");
    defer t.deinit();
    var rows = try t.rows(&db);
    defer rows.deinit();
    const result = while (true) {
        const row = rows.next() catch |err| break err;
        if (row == null) break error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(error.CorruptDatabase, result);
}
