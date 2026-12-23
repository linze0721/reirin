//! Immutable data snapshots bound to a visual and the query engine behind
//! `_reirin/visual/query` and the sandbox `ctx.query`.
//!
//! A snapshot parses raw bytes (`jsonl`, `csv`, `lines`, `json`) or an inline
//! JSON value once into arena-owned rows: every row is a JSON object, and
//! `columns` lists the keys in first-seen order. Queries never mutate rows.

const std = @import("std");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const FilterOp = schema.FilterOp;

pub const max_snapshot_bytes = 16 * 1024 * 1024;
pub const max_rows = 200_000;
pub const max_columns = 256;
pub const max_query_limit = 1000;
pub const max_sources = 16;

pub const Format = enum {
    jsonl,
    csv,
    lines,
    json,

    pub fn parse(text: []const u8) ?Format {
        return std.meta.stringToEnum(Format, text);
    }
};

pub const ParseError = error{ OutOfMemory, SnapshotTooLarge, TooManyRows, TooManyColumns, InvalidData };

pub const QueryRequest = struct {
    source: []const u8 = "",
    filter_field: ?[]const u8 = null,
    filter_op: FilterOp = .eq,
    filter_value: ?[]const u8 = null,
    search: ?[]const u8 = null,
    sort_by: ?[]const u8 = null,
    sort_desc: bool = false,
    group_by: ?[]const u8 = null,
    offset: usize = 0,
    limit: usize = 100,
};

pub const Group = struct {
    /// Field value shared by the group, borrowed from the snapshot.
    key: Value,
    count: usize,
    /// First row of the group, borrowed from the snapshot.
    sample: Value,
};

/// Rows and groups borrow from the snapshot; only the slices are owned.
pub const QueryResult = struct {
    total: usize,
    offset: usize,
    limit: usize,
    columns: []const []const u8,
    rows: []Value,
    groups: ?[]Group = null,

    pub fn deinit(r: QueryResult, alloc: Allocator) void {
        alloc.free(r.rows);
        if (r.groups) |groups| alloc.free(groups);
    }

    /// Writes `total`, `offset`, `limit`, `columns`, `rows`, and `groups`
    /// into an object the caller has already begun.
    pub fn writeFields(r: QueryResult, jw: *std.json.Stringify) std.json.Stringify.Error!void {
        try jw.objectField("total");
        try jw.write(r.total);
        try jw.objectField("offset");
        try jw.write(r.offset);
        try jw.objectField("limit");
        try jw.write(r.limit);
        try jw.objectField("columns");
        try jw.write(r.columns);
        try jw.objectField("rows");
        try jw.write(r.rows);
        if (r.groups) |groups| {
            try jw.objectField("groups");
            try jw.beginArray();
            for (groups) |g| {
                try jw.beginObject();
                try jw.objectField("key");
                try jw.write(g.key);
                try jw.objectField("count");
                try jw.write(g.count);
                try jw.objectField("sample");
                try jw.write(g.sample);
                try jw.endObject();
            }
            try jw.endArray();
        }
    }
};

pub const DataSnapshot = struct {
    arena: std.heap.ArenaAllocator,
    format: Format,
    columns: []const []const u8,
    rows: []const Value,

    /// Parse `bytes` into a new heap-allocated snapshot.
    pub fn parse(gpa: Allocator, format: Format, bytes: []const u8) ParseError!*DataSnapshot {
        if (bytes.len > max_snapshot_bytes) return error.SnapshotTooLarge;
        const snap = try gpa.create(DataSnapshot);
        errdefer gpa.destroy(snap);
        snap.* = .{ .arena = .init(gpa), .format = format, .columns = &.{}, .rows = &.{} };
        errdefer snap.arena.deinit();
        var b: Builder = .{ .arena = snap.arena.allocator() };
        switch (format) {
            .jsonl => try b.parseJsonl(bytes),
            .csv => try b.parseCsv(bytes),
            .lines => try b.parseLines(bytes),
            .json => {
                const value = std.json.parseFromSliceLeaky(Value, b.arena, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.InvalidData,
                };
                try b.addTopLevel(value, false);
            },
        }
        try b.finish(snap);
        return snap;
    }

    /// Snapshot of an inline JSON value; the value is deep-copied.
    pub fn fromValue(gpa: Allocator, value: Value) ParseError!*DataSnapshot {
        const snap = try gpa.create(DataSnapshot);
        errdefer gpa.destroy(snap);
        snap.* = .{ .arena = .init(gpa), .format = .json, .columns = &.{}, .rows = &.{} };
        errdefer snap.arena.deinit();
        var b: Builder = .{ .arena = snap.arena.allocator() };
        try b.addTopLevel(value, true);
        try b.finish(snap);
        return snap;
    }

    pub fn destroy(snap: *DataSnapshot, gpa: Allocator) void {
        snap.arena.deinit();
        gpa.destroy(snap);
    }

    pub fn query(snap: *const DataSnapshot, alloc: Allocator, req: QueryRequest) Allocator.Error!QueryResult {
        var scratch: std.heap.ArenaAllocator = .init(alloc);
        defer scratch.deinit();
        const tmp = scratch.allocator();

        var matched: std.ArrayList(u32) = .empty;
        try matched.ensureTotalCapacity(tmp, snap.rows.len);
        const filter: ?Filter = if (req.filter_field) |field| try Filter.init(tmp, field, req.filter_op, req.filter_value orelse "") else null;
        for (snap.rows, 0..) |row, i| {
            if (filter) |f| if (!f.matches(row)) continue;
            if (req.search) |needle| if (needle.len > 0 and !rowContains(row, needle, 0)) continue;
            matched.appendAssumeCapacity(@intCast(i));
        }

        const limit = std.math.clamp(req.limit, 1, max_query_limit);
        if (req.group_by) |field| return snap.groupRows(alloc, tmp, matched.items, field, req.offset, limit);

        if (req.sort_by) |field| {
            const keys = try tmp.alloc(SortKey, snap.rows.len);
            for (matched.items) |i| keys[i] = SortKey.of(snap.rows[i].object.get(field));
            std.mem.sort(u32, matched.items, SortContext{ .keys = keys, .desc = req.sort_desc }, SortContext.lessThan);
        }
        const start = @min(req.offset, matched.items.len);
        const end = @min(start + limit, matched.items.len);
        const rows = try alloc.alloc(Value, end - start);
        for (matched.items[start..end], rows) |i, *out| out.* = snap.rows[i];
        return .{ .total = matched.items.len, .offset = req.offset, .limit = limit, .columns = snap.columns, .rows = rows };
    }

    fn groupRows(snap: *const DataSnapshot, alloc: Allocator, tmp: Allocator, matched: []const u32, field: []const u8, offset: usize, limit: usize) Allocator.Error!QueryResult {
        var index: std.StringArrayHashMapUnmanaged(usize) = .empty;
        var groups: std.ArrayList(Group) = .empty;
        for (matched) |i| {
            const row = snap.rows[i];
            const key = row.object.get(field) orelse .null;
            var buf: [64]u8 = undefined;
            const text = scalarText(key, &buf) orelse "\x00complex";
            const gop = try index.getOrPut(tmp, text);
            if (gop.found_existing) {
                groups.items[gop.value_ptr.*].count += 1;
            } else {
                gop.key_ptr.* = try tmp.dupe(u8, text);
                gop.value_ptr.* = groups.items.len;
                try groups.append(tmp, .{ .key = key, .count = 1, .sample = row });
            }
        }
        std.mem.sort(Group, groups.items, {}, struct {
            fn lessThan(_: void, a: Group, b: Group) bool {
                if (a.count != b.count) return a.count > b.count;
                return SortKey.of(a.key).order(SortKey.of(b.key)) == .lt;
            }
        }.lessThan);
        const start = @min(offset, groups.items.len);
        const end = @min(start + limit, groups.items.len);
        const page = try alloc.dupe(Group, groups.items[start..end]);
        errdefer alloc.free(page);
        return .{
            .total = groups.items.len,
            .offset = offset,
            .limit = limit,
            .columns = snap.columns,
            .rows = try alloc.alloc(Value, 0),
            .groups = page,
        };
    }

    /// JSON query entry point. Never fails except on allocation: a malformed
    /// request yields `{"error":"..."}`.
    pub fn queryJson(snap: *const DataSnapshot, alloc: Allocator, req_json: []const u8) Allocator.Error![]u8 {
        var scratch: std.heap.ArenaAllocator = .init(alloc);
        defer scratch.deinit();
        const req = parseRequest(scratch.allocator(), req_json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidRequest => return errorJson(alloc, "invalid query options; expected an object with filter_field, filter_op, filter_value, search, sort_by, sort_desc, group_by, offset, limit"),
        };
        return snap.queryToJson(alloc, req);
    }

    fn queryToJson(snap: *const DataSnapshot, alloc: Allocator, req: QueryRequest) Allocator.Error![]u8 {
        const result = try snap.query(alloc, req);
        defer result.deinit(alloc);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };
        writeResult(&jw, req.source, result) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    /// Rows as a JSON array, for session export.
    pub fn writeRows(snap: *const DataSnapshot, jw: *std.json.Stringify) std.json.Stringify.Error!void {
        try jw.write(snap.rows);
    }
};

fn writeResult(jw: *std.json.Stringify, source: []const u8, result: QueryResult) std.json.Stringify.Error!void {
    try jw.beginObject();
    if (source.len > 0) {
        try jw.objectField("source");
        try jw.write(source);
    }
    try result.writeFields(jw);
    try jw.endObject();
}

pub fn errorJson(alloc: Allocator, message: []const u8) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(alloc, .{ .@"error" = message }, .{});
}

/// Parse a query request; strings borrow from `arena`.
pub fn parseRequest(arena: Allocator, req_json: []const u8) error{ OutOfMemory, InvalidRequest }!QueryRequest {
    const trimmed = std.mem.trim(u8, req_json, " \t\r\n");
    if (trimmed.len == 0) return .{};
    const value = std.json.parseFromSliceLeaky(Value, arena, trimmed, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidRequest,
    };
    return requestFromValue(arena, value);
}

/// Request fields borrow from `value` except numeric filter values, which
/// are formatted into `arena`. Accepts `sort_desc: bool` or `sort_dir`.
pub fn requestFromValue(arena: Allocator, value: Value) error{ OutOfMemory, InvalidRequest }!QueryRequest {
    if (value == .null) return .{};
    if (value != .object) return error.InvalidRequest;
    const obj = value.object;
    var req: QueryRequest = .{};
    req.source = try optStr(obj, "source") orelse "";
    req.filter_field = try optStr(obj, "filter_field");
    if (try optStr(obj, "filter_op")) |op| req.filter_op = FilterOp.parse(op) orelse return error.InvalidRequest;
    if (obj.get("filter_value")) |fv| req.filter_value = switch (fv) {
        .null => null,
        .string => |s| s,
        .integer, .float, .number_string, .bool => blk: {
            var buf: [64]u8 = undefined;
            break :blk try arena.dupe(u8, scalarText(fv, &buf).?);
        },
        .array => try std.json.Stringify.valueAlloc(arena, fv, .{}),
        .object => return error.InvalidRequest,
    };
    req.search = try optStr(obj, "search");
    req.sort_by = try optStr(obj, "sort_by");
    if (obj.get("sort_desc")) |d| switch (d) {
        .bool => |b| req.sort_desc = b,
        .null => {},
        else => return error.InvalidRequest,
    };
    if (try optStr(obj, "sort_dir")) |dir| {
        if (std.mem.eql(u8, dir, "desc")) req.sort_desc = true else if (std.mem.eql(u8, dir, "asc")) req.sort_desc = false else return error.InvalidRequest;
    }
    req.group_by = try optStr(obj, "group_by");
    if (try optCount(obj, "offset")) |n| req.offset = n;
    if (try optCount(obj, "limit")) |n| req.limit = n;
    return req;
}

fn optStr(obj: ObjectMap, key: []const u8) error{InvalidRequest}!?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .null => null,
        .string => |s| s,
        else => error.InvalidRequest,
    };
}

fn optCount(obj: ObjectMap, key: []const u8) error{InvalidRequest}!?usize {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .null => null,
        .integer => |n| if (n < 0) error.InvalidRequest else @intCast(@min(n, max_rows)),
        .float => |f| if (f < 0 or !std.math.isFinite(f)) error.InvalidRequest else @intFromFloat(@min(f, max_rows)),
        else => error.InvalidRequest,
    };
}

/// Named immutable snapshots of one visual, by alias.
pub const SnapshotSet = struct {
    entries: std.StringArrayHashMapUnmanaged(*DataSnapshot) = .empty,

    pub fn deinit(set: *SnapshotSet, gpa: Allocator) void {
        var it = set.entries.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            entry.value_ptr.*.destroy(gpa);
        }
        set.entries.deinit(gpa);
        set.* = .{};
    }

    /// Takes ownership of `snap` on success.
    pub fn add(set: *SnapshotSet, gpa: Allocator, alias: []const u8, snap: *DataSnapshot) error{ OutOfMemory, DuplicateSource, TooManySources, InvalidAlias }!void {
        if (alias.len == 0 or alias.len > 128) return error.InvalidAlias;
        if (set.entries.contains(alias)) return error.DuplicateSource;
        if (set.entries.count() >= max_sources) return error.TooManySources;
        const key = try gpa.dupe(u8, alias);
        errdefer gpa.free(key);
        try set.entries.put(gpa, key, snap);
    }

    pub fn get(set: *const SnapshotSet, alias: []const u8) ?*const DataSnapshot {
        return set.entries.get(alias);
    }

    pub fn names(set: *const SnapshotSet) []const []const u8 {
        return set.entries.keys();
    }

    pub fn query(set: *const SnapshotSet, alloc: Allocator, req: QueryRequest) error{ OutOfMemory, UnknownSource }!QueryResult {
        const snap = set.get(req.source) orelse return error.UnknownSource;
        return snap.query(alloc, req);
    }

    /// `ctx.query(source, opts)` from the sandbox. Never fails except on
    /// allocation; problems come back as `{"error":"..."}`.
    pub fn queryJsonSource(set: *const SnapshotSet, alloc: Allocator, source: []const u8, opts_json: []const u8) Allocator.Error![]u8 {
        var scratch: std.heap.ArenaAllocator = .init(alloc);
        defer scratch.deinit();
        var req = parseRequest(scratch.allocator(), opts_json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidRequest => return errorJson(alloc, "invalid query options"),
        };
        req.source = source;
        const snap = set.get(source) orelse {
            const message = try std.fmt.allocPrint(scratch.allocator(), "unknown data source \"{s}\"", .{source});
            return errorJson(alloc, message);
        };
        return snap.queryToJson(alloc, req);
    }

    /// Request JSON carrying its own `source`.
    pub fn queryJson(set: *const SnapshotSet, alloc: Allocator, req_json: []const u8) Allocator.Error![]u8 {
        var scratch: std.heap.ArenaAllocator = .init(alloc);
        defer scratch.deinit();
        const req = parseRequest(scratch.allocator(), req_json) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidRequest => return errorJson(alloc, "invalid query request"),
        };
        const snap = set.get(req.source) orelse return errorJson(alloc, "unknown data source");
        return snap.queryToJson(alloc, req);
    }
};

const Builder = struct {
    arena: Allocator,
    rows: std.ArrayList(Value) = .empty,
    columns: std.ArrayList([]const u8) = .empty,
    column_set: std.StringHashMapUnmanaged(void) = .empty,

    fn finish(b: *Builder, snap: *DataSnapshot) ParseError!void {
        snap.rows = try b.rows.toOwnedSlice(b.arena);
        snap.columns = try b.columns.toOwnedSlice(b.arena);
    }

    fn addRow(b: *Builder, row: Value) ParseError!void {
        if (b.rows.items.len >= max_rows) return error.TooManyRows;
        var it = row.object.iterator();
        while (it.next()) |entry| try b.addColumn(entry.key_ptr.*);
        try b.rows.append(b.arena, row);
    }

    fn addColumn(b: *Builder, name: []const u8) ParseError!void {
        const gop = try b.column_set.getOrPut(b.arena, name);
        if (gop.found_existing) return;
        if (b.columns.items.len >= max_columns) return error.TooManyColumns;
        try b.columns.append(b.arena, name);
    }

    /// Objects stay rows; any other value becomes `{"value": v}`.
    fn addValue(b: *Builder, value: Value) ParseError!void {
        if (value == .object) return b.addRow(value);
        var obj: ObjectMap = .empty;
        try obj.put(b.arena, "value", value);
        try b.addRow(.{ .object = obj });
    }

    /// A top-level array contributes one row per element; anything else is one row.
    fn addTopLevel(b: *Builder, value: Value, copy: bool) ParseError!void {
        const owned = if (copy) schema.cloneValue(b.arena, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooDeep => return error.InvalidData,
        } else value;
        switch (owned) {
            .array => |arr| {
                if (arr.items.len > max_rows) return error.TooManyRows;
                for (arr.items) |item| try b.addValue(item);
            },
            else => try b.addValue(owned),
        }
    }

    fn parseJsonl(b: *Builder, bytes: []const u8) ParseError!void {
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const value = std.json.parseFromSliceLeaky(Value, b.arena, line, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidData,
            };
            try b.addValue(value);
        }
    }

    fn parseLines(b: *Builder, bytes: []const u8) ParseError!void {
        var it = std.mem.splitScalar(u8, bytes, '\n');
        var number: i64 = 0;
        while (it.next()) |raw| {
            number += 1;
            // A trailing newline does not start another line.
            if (it.index == null and raw.len == 0) break;
            const line = std.mem.trimEnd(u8, raw, "\r");
            var obj: ObjectMap = .empty;
            try obj.ensureTotalCapacity(b.arena, 2);
            obj.putAssumeCapacity("line", .{ .integer = number });
            obj.putAssumeCapacity("text", .{ .string = try b.arena.dupe(u8, line) });
            try b.addRow(.{ .object = obj });
        }
    }

    fn parseCsv(b: *Builder, bytes: []const u8) ParseError!void {
        var reader: CsvReader = .{ .bytes = bytes };
        var fields: std.ArrayList([]const u8) = .empty;
        var header: []const []const u8 = &.{};
        var first = true;
        while (try reader.next(b.arena, &fields)) {
            if (fields.items.len == 1 and fields.items[0].len == 0) continue;
            if (first) {
                first = false;
                const names = try b.arena.alloc([]const u8, fields.items.len);
                for (fields.items, names, 0..) |field, *name, i| {
                    const trimmed = std.mem.trim(u8, field, " \t");
                    name.* = if (trimmed.len == 0) try std.fmt.allocPrint(b.arena, "col_{d}", .{i + 1}) else trimmed;
                    if (b.column_set.contains(name.*)) name.* = try std.fmt.allocPrint(b.arena, "{s}_{d}", .{ name.*, i + 1 });
                    try b.addColumn(name.*);
                }
                header = names;
                continue;
            }
            var obj: ObjectMap = .empty;
            try obj.ensureTotalCapacity(b.arena, header.len);
            for (header, 0..) |name, i| {
                obj.putAssumeCapacity(name, if (i < fields.items.len) .{ .string = fields.items[i] } else .null);
            }
            if (b.rows.items.len >= max_rows) return error.TooManyRows;
            try b.rows.append(b.arena, .{ .object = obj });
        }
    }
};

/// RFC 4180 records: quoted fields, doubled quotes, CRLF or LF endings.
const CsvReader = struct {
    bytes: []const u8,
    pos: usize = 0,

    /// Fills `fields` with the next record (strings owned by `arena`).
    fn next(r: *CsvReader, arena: Allocator, fields: *std.ArrayList([]const u8)) ParseError!bool {
        if (r.pos >= r.bytes.len) return false;
        fields.clearRetainingCapacity();
        var field: std.ArrayList(u8) = .empty;
        var quoted = false;
        var was_quoted = false;
        while (r.pos < r.bytes.len) {
            const c = r.bytes[r.pos];
            r.pos += 1;
            if (quoted) {
                if (c != '"') {
                    try field.append(arena, c);
                } else if (r.pos < r.bytes.len and r.bytes[r.pos] == '"') {
                    try field.append(arena, '"');
                    r.pos += 1;
                } else {
                    quoted = false;
                }
                continue;
            }
            switch (c) {
                '"' => if (field.items.len == 0 and !was_quoted) {
                    quoted = true;
                    was_quoted = true;
                } else try field.append(arena, c),
                ',' => {
                    try fields.append(arena, try field.toOwnedSlice(arena));
                    was_quoted = false;
                },
                '\n' => break,
                '\r' => if (r.pos < r.bytes.len and r.bytes[r.pos] == '\n') {
                    r.pos += 1;
                    break;
                } else try field.append(arena, c),
                else => try field.append(arena, c),
            }
        }
        if (quoted) return error.InvalidData;
        try fields.append(arena, try field.toOwnedSlice(arena));
        return true;
    }
};

/// Text of a scalar value; numbers format into `buf`. Null for null,
/// arrays, and objects.
pub fn scalarText(value: Value, buf: []u8) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        .number_string => |s| s,
        .integer => |n| std.fmt.bufPrint(buf, "{d}", .{n}) catch null,
        .float => |f| std.fmt.bufPrint(buf, "{d}", .{f}) catch null,
        .bool => |b| if (b) "true" else "false",
        .null, .array, .object => null,
    };
}

/// Numeric value of a number or a numeric-looking string.
fn numericOf(value: Value) ?f64 {
    if (schema.numberOf(value)) |n| return n;
    if (value != .string) return null;
    const s = std.mem.trim(u8, value.string, " \t");
    if (s.len == 0) return null;
    const n = std.fmt.parseFloat(f64, s) catch return null;
    return if (std.math.isFinite(n)) n else null;
}

const SortKey = struct {
    num: ?f64,
    value: Value,

    fn of(value: ?Value) SortKey {
        const v = value orelse .null;
        return .{ .num = numericOf(v), .value = v };
    }

    /// Numbers before text, text before missing values; numbers compare
    /// numerically and everything else lexically.
    fn order(a: SortKey, b: SortKey) std.math.Order {
        if (a.num != null and b.num != null) return std.math.order(a.num.?, b.num.?);
        if (a.num != null) return .lt;
        if (b.num != null) return .gt;
        var abuf: [64]u8 = undefined;
        var bbuf: [64]u8 = undefined;
        const at = scalarText(a.value, &abuf);
        const bt = scalarText(b.value, &bbuf);
        if (at == null and bt == null) return .eq;
        if (at == null) return .gt;
        if (bt == null) return .lt;
        return std.mem.order(u8, at.?, bt.?);
    }
};

const SortContext = struct {
    keys: []const SortKey,
    desc: bool,

    fn lessThan(ctx: SortContext, a: u32, b: u32) bool {
        const ka = ctx.keys[a];
        const kb = ctx.keys[b];
        // Missing values sort last in both directions.
        const a_missing = ka.num == null and ka.value == .null;
        const b_missing = kb.num == null and kb.value == .null;
        if (a_missing != b_missing) return b_missing;
        const ord = ka.order(kb);
        if (ord == .eq) return a < b;
        return if (ctx.desc) ord == .gt else ord == .lt;
    }
};

const Filter = struct {
    field: []const u8,
    op: FilterOp,
    text: []const u8,
    num: ?f64,
    set: []const []const u8,

    fn init(arena: Allocator, field: []const u8, op: FilterOp, text: []const u8) Allocator.Error!Filter {
        var set: std.ArrayList([]const u8) = .empty;
        if (op == .in) {
            const parsed = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch null;
            if (parsed != null and parsed.? == .array) {
                for (parsed.?.array.items) |item| {
                    var buf: [64]u8 = undefined;
                    if (scalarText(item, &buf)) |s| try set.append(arena, try arena.dupe(u8, s));
                }
            } else {
                var it = std.mem.splitScalar(u8, text, ',');
                while (it.next()) |part| try set.append(arena, std.mem.trim(u8, part, " \t"));
            }
        }
        return .{ .field = field, .op = op, .text = text, .num = numericOf(.{ .string = text }), .set = set.items };
    }

    fn matches(f: Filter, row: Value) bool {
        const value = row.object.get(f.field) orelse .null;
        var buf: [64]u8 = undefined;
        const text = scalarText(value, &buf);
        const num = numericOf(value);
        return switch (f.op) {
            .eq => f.equal(text, num),
            .neq => !f.equal(text, num),
            .contains => if (text) |t| std.ascii.findIgnoreCase(t, f.text) != null else false,
            .gt, .gte, .lt, .lte => blk: {
                const ord = if (num != null and f.num != null)
                    std.math.order(num.?, f.num.?)
                else if (text) |t|
                    std.mem.order(u8, t, f.text)
                else
                    break :blk false;
                break :blk switch (f.op) {
                    .gt => ord == .gt,
                    .gte => ord != .lt,
                    .lt => ord == .lt,
                    .lte => ord != .gt,
                    else => unreachable,
                };
            },
            .in => for (f.set) |item| {
                if (text) |t| if (std.mem.eql(u8, t, item)) break true;
                if (num) |n| if (numericOf(.{ .string = item })) |m| if (n == m) break true;
            } else false,
        };
    }

    fn equal(f: Filter, text: ?[]const u8, num: ?f64) bool {
        if (num != null and f.num != null) return num.? == f.num.?;
        const t = text orelse return f.text.len == 0;
        return std.mem.eql(u8, t, f.text);
    }
};

fn rowContains(value: Value, needle: []const u8, depth: usize) bool {
    if (depth > schema.max_value_depth) return false;
    var buf: [64]u8 = undefined;
    switch (value) {
        .object => |obj| {
            for (obj.values()) |item| if (rowContains(item, needle, depth + 1)) return true;
            return false;
        },
        .array => |arr| {
            for (arr.items) |item| if (rowContains(item, needle, depth + 1)) return true;
            return false;
        },
        else => {
            const text = scalarText(value, &buf) orelse return false;
            return std.ascii.findIgnoreCase(text, needle) != null;
        },
    }
}

const testing = std.testing;

fn rowField(row: Value, key: []const u8) Value {
    return row.object.get(key) orelse .null;
}

test "visual snapshot parses jsonl, csv, lines, and json" {
    const gpa = testing.allocator;
    const jsonl = try DataSnapshot.parse(gpa, .jsonl, "{\"a\":1,\"b\":\"x\"}\n\n{\"a\":2,\"c\":true}\r\n7\n");
    defer jsonl.destroy(gpa);
    try testing.expectEqual(@as(usize, 3), jsonl.rows.len);
    try testing.expectEqual(@as(usize, 4), jsonl.columns.len);
    try testing.expectEqualStrings("value", jsonl.columns[3]);
    try testing.expectError(error.InvalidData, DataSnapshot.parse(gpa, .jsonl, "{\"a\":1}\nnot json\n"));

    const csv = try DataSnapshot.parse(gpa, .csv, "name,qty,note\r\napple,3,\"red, sweet\"\r\npear,10,\"say \"\"hi\"\"\"\nfig,2\n");
    defer csv.destroy(gpa);
    try testing.expectEqual(@as(usize, 3), csv.rows.len);
    try testing.expectEqualStrings("red, sweet", rowField(csv.rows[0], "note").string);
    try testing.expectEqualStrings("say \"hi\"", rowField(csv.rows[1], "note").string);
    try testing.expect(rowField(csv.rows[2], "note") == .null);
    try testing.expectError(error.InvalidData, DataSnapshot.parse(gpa, .csv, "a\n\"open"));

    const lines = try DataSnapshot.parse(gpa, .lines, "first\r\nsecond\n");
    defer lines.destroy(gpa);
    try testing.expectEqual(@as(usize, 2), lines.rows.len);
    try testing.expectEqual(@as(i64, 2), rowField(lines.rows[1], "line").integer);
    try testing.expectEqualStrings("first", rowField(lines.rows[0], "text").string);

    const json = try DataSnapshot.parse(gpa, .json, "[{\"k\":\"a\"},{\"k\":\"b\"}]");
    defer json.destroy(gpa);
    try testing.expectEqual(@as(usize, 2), json.rows.len);
    const single = try DataSnapshot.parse(gpa, .json, "{\"only\":1}");
    defer single.destroy(gpa);
    try testing.expectEqual(@as(usize, 1), single.rows.len);
}

test "visual snapshot query filters, searches, sorts, groups, and paginates" {
    const gpa = testing.allocator;
    const snap = try DataSnapshot.parse(gpa, .jsonl,
        \\{"id":1,"level":"info","ms":"120","msg":"Boot OK"}
        \\{"id":2,"level":"warn","ms":"9","msg":"slow disk"}
        \\{"id":3,"level":"error","ms":"1500","msg":"Disk failure"}
        \\{"id":4,"level":"info","ms":"75","msg":"ready"}
        \\{"id":5,"level":"info","msg":"no timing"}
    );
    defer snap.destroy(gpa);

    {
        const r = try snap.query(gpa, .{ .filter_field = "level", .filter_value = "info" });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 3), r.total);
    }
    {
        const r = try snap.query(gpa, .{ .filter_field = "ms", .filter_op = .gt, .filter_value = "100" });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), r.total);
    }
    {
        const r = try snap.query(gpa, .{ .filter_field = "level", .filter_op = .in, .filter_value = "warn, error" });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), r.total);
    }
    {
        const r = try snap.query(gpa, .{ .filter_field = "msg", .filter_op = .contains, .filter_value = "DISK" });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 2), r.total);
    }
    {
        const r = try snap.query(gpa, .{ .search = "disk", .filter_field = "level", .filter_op = .neq, .filter_value = "warn" });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), r.total);
        try testing.expectEqual(@as(i64, 3), rowField(r.rows[0], "id").integer);
    }
    {
        // Numeric-aware: "9" < "75" < "120" < "1500"; missing last.
        const r = try snap.query(gpa, .{ .sort_by = "ms" });
        defer r.deinit(gpa);
        const want = [_]i64{ 2, 4, 1, 3, 5 };
        for (want, r.rows) |id, row| try testing.expectEqual(id, rowField(row, "id").integer);
    }
    {
        const r = try snap.query(gpa, .{ .sort_by = "ms", .sort_desc = true, .offset = 1, .limit = 2 });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 5), r.total);
        try testing.expectEqual(@as(usize, 2), r.rows.len);
        try testing.expectEqual(@as(i64, 1), rowField(r.rows[0], "id").integer);
        try testing.expectEqual(@as(i64, 4), rowField(r.rows[1], "id").integer);
    }
    {
        const r = try snap.query(gpa, .{ .group_by = "level" });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 3), r.total);
        const groups = r.groups.?;
        try testing.expectEqualStrings("info", groups[0].key.string);
        try testing.expectEqual(@as(usize, 3), groups[0].count);
        try testing.expectEqual(@as(i64, 1), rowField(groups[0].sample, "id").integer);
    }
    {
        const r = try snap.query(gpa, .{ .limit = 0 });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), r.limit);
        const big = try snap.query(gpa, .{ .limit = 50_000 });
        defer big.deinit(gpa);
        try testing.expectEqual(@as(usize, max_query_limit), big.limit);
    }
}

test "visual snapshot set routes JSON queries by alias" {
    const gpa = testing.allocator;
    var set: SnapshotSet = .{};
    defer set.deinit(gpa);
    const snap = try DataSnapshot.parse(gpa, .csv, "k,v\na,1\nb,2\nc,3\n");
    set.add(gpa, "kv", snap) catch |err| {
        snap.destroy(gpa);
        return err;
    };
    const dup = try DataSnapshot.parse(gpa, .lines, "x");
    defer dup.destroy(gpa);
    try testing.expectError(error.DuplicateSource, set.add(gpa, "kv", dup));

    const out = try set.queryJsonSource(gpa, "kv", "{\"sort_by\":\"v\",\"sort_dir\":\"desc\",\"limit\":2}");
    defer gpa.free(out);
    try testing.expectEqualStrings(
        \\{"source":"kv","total":3,"offset":0,"limit":2,"columns":["k","v"],"rows":[{"k":"c","v":"3"},{"k":"b","v":"2"}]}
    , out);
    const missing = try set.queryJsonSource(gpa, "nope", "{}");
    defer gpa.free(missing);
    try testing.expect(std.mem.find(u8, missing, "unknown data source") != null);
    const bad = try set.queryJson(gpa, "{\"source\":\"kv\",\"filter_op\":\"like\"}");
    defer gpa.free(bad);
    try testing.expect(std.mem.startsWith(u8, bad, "{\"error\""));
    const grouped = try set.queryJson(gpa, "{\"source\":\"kv\",\"filter_field\":\"v\",\"filter_op\":\"gte\",\"filter_value\":2,\"group_by\":\"k\"}");
    defer gpa.free(grouped);
    try testing.expect(std.mem.find(u8, grouped, "\"groups\":[{\"key\":\"b\",\"count\":1") != null);
}
