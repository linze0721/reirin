//! Column metadata parsed from the `CREATE TABLE` text stored in `sqlite_schema`.
const std = @import("std");
const format = @import("format.zig");

pub const ParseError = error{ UnsupportedTableSql, WithoutRowidTable } || std.mem.Allocator.Error;

pub const Affinity = enum { text, numeric, integer, real, blob };

pub const Column = struct {
    name: []const u8,
    affinity: Affinity,
    /// Position in the stored record, or null for a VIRTUAL generated column.
    record_index: ?usize,
    /// Value for rows written before an `ALTER TABLE ADD COLUMN`; null when
    /// the default is an expression this reader cannot evaluate.
    default: ?format.Value,
};

pub const TableShape = struct {
    columns: []Column,
    /// The `INTEGER PRIMARY KEY` column that aliases the rowid.
    rowid_column: ?usize,
};

/// Parses a `CREATE TABLE` statement. Names and default text are allocated
/// with `alloc`, which is expected to be an arena owned by the table.
pub fn parseCreateTable(alloc: std.mem.Allocator, sql: []const u8) ParseError!TableShape {
    var lexer: Lexer = .{ .src = sql };
    // Skip to the column list: CREATE [TEMP] TABLE [IF NOT EXISTS] name (
    while (true) {
        const token = lexer.next() orelse return error.UnsupportedTableSql;
        if (token.kind == .punct and token.text[0] == '(') break;
    }
    var columns: std.ArrayList(Column) = .empty;
    var pk_columns: std.ArrayList([]const u8) = .empty;
    var rowid_column: ?usize = null;
    var record_count: usize = 0;
    var definition: std.ArrayList(Token) = .empty;
    var integer_types: std.ArrayList(bool) = .empty;
    while (true) {
        definition.clearRetainingCapacity();
        const end = try collectDefinition(alloc, &lexer, &definition);
        const tokens = definition.items;
        if (tokens.len == 0) return error.UnsupportedTableSql;
        if (isTableConstraint(tokens[0])) {
            try parseTablePrimaryKey(alloc, tokens, &pk_columns);
        } else {
            const parsed = try parseColumn(alloc, tokens);
            if (parsed.alias_rowid) rowid_column = columns.items.len;
            var column = parsed.column;
            if (!parsed.virtual) {
                column.record_index = record_count;
                record_count += 1;
            }
            try columns.append(alloc, column);
            try integer_types.append(alloc, parsed.integer_type);
        }
        if (end == ')') break;
    }
    // Trailing table options: WITHOUT ROWID, STRICT.
    while (lexer.next()) |token| {
        if (token.kind == .word and std.ascii.eqlIgnoreCase(token.text, "without")) return error.WithoutRowidTable;
    }
    if (pk_columns.items.len == 1 and rowid_column == null) {
        for (columns.items, 0..) |column, i| {
            if (std.ascii.eqlIgnoreCase(column.name, pk_columns.items[0]) and integer_types.items[i]) {
                rowid_column = i;
                break;
            }
        }
    }
    if (columns.items.len == 0) return error.UnsupportedTableSql;
    return .{ .columns = columns.items, .rowid_column = rowid_column };
}

const TokenKind = enum { word, quoted, string, number, punct, blob };

const Token = struct {
    kind: TokenKind,
    text: []const u8,
};

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,

    fn next(self: *Lexer) ?Token {
        self.skipTrivia();
        if (self.pos >= self.src.len) return null;
        const start = self.pos;
        const c = self.src[self.pos];
        switch (c) {
            '"', '`', '[', '\'' => {
                const close: u8 = if (c == '[') ']' else c;
                self.pos += 1;
                while (self.pos < self.src.len) : (self.pos += 1) {
                    if (self.src[self.pos] != close) continue;
                    // Doubled quotes escape the quote character, except in brackets.
                    if (close != ']' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == close) {
                        self.pos += 1;
                        continue;
                    }
                    self.pos += 1;
                    break;
                }
                return .{ .kind = if (c == '\'') .string else .quoted, .text = self.src[start..self.pos] };
            },
            '0'...'9', '.' => {
                if (c == '.' and !(self.pos + 1 < self.src.len and std.ascii.isDigit(self.src[self.pos + 1]))) {
                    self.pos += 1;
                    return .{ .kind = .punct, .text = self.src[start..self.pos] };
                }
                while (self.pos < self.src.len) : (self.pos += 1) {
                    const d = self.src[self.pos];
                    if (std.ascii.isAlphanumeric(d) or d == '.' or d == '_') continue;
                    // Exponent signs: 1e-5, 1E+5.
                    if ((d == '-' or d == '+') and (self.src[self.pos - 1] | 0x20) == 'e' and !isHexPrefix(self.src[start..self.pos])) continue;
                    break;
                }
                return .{ .kind = .number, .text = self.src[start..self.pos] };
            },
            else => {
                if ((c == 'x' or c == 'X') and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '\'') {
                    self.pos += 1;
                    const quoted = self.next().?;
                    return .{ .kind = .blob, .text = self.src[start .. start + 1 + quoted.text.len] };
                }
                if (isWordByte(c)) {
                    while (self.pos < self.src.len and isWordByte(self.src[self.pos])) self.pos += 1;
                    return .{ .kind = .word, .text = self.src[start..self.pos] };
                }
                self.pos += 1;
                return .{ .kind = .punct, .text = self.src[start..self.pos] };
            },
        }
    }

    fn skipTrivia(self: *Lexer) void {
        while (self.pos < self.src.len) {
            const rest = self.src[self.pos..];
            if (std.ascii.isWhitespace(rest[0])) {
                self.pos += 1;
            } else if (std.mem.startsWith(u8, rest, "--")) {
                self.pos = if (std.mem.findScalar(u8, rest, '\n')) |nl| self.pos + nl + 1 else self.src.len;
            } else if (std.mem.startsWith(u8, rest, "/*")) {
                self.pos = if (std.mem.find(u8, rest[2..], "*/")) |close| self.pos + 2 + close + 2 else self.src.len;
            } else break;
        }
    }
};

fn isHexPrefix(text: []const u8) bool {
    return text.len >= 2 and text[0] == '0' and (text[1] | 0x20) == 'x';
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

/// Collects one comma-separated definition at parenthesis depth zero and
/// returns the delimiter that ended it.
fn collectDefinition(alloc: std.mem.Allocator, lexer: *Lexer, out: *std.ArrayList(Token)) ParseError!u8 {
    var depth: usize = 0;
    while (lexer.next()) |token| {
        if (token.kind == .punct) switch (token.text[0]) {
            '(' => depth += 1,
            ')' => {
                if (depth == 0) return ')';
                depth -= 1;
            },
            ',' => if (depth == 0) return ',',
            else => {},
        };
        try out.append(alloc, token);
    }
    return error.UnsupportedTableSql;
}

fn isKeyword(token: Token, keyword: []const u8) bool {
    return token.kind == .word and std.ascii.eqlIgnoreCase(token.text, keyword);
}

fn isTableConstraint(token: Token) bool {
    for ([_][]const u8{ "constraint", "primary", "unique", "check", "foreign" }) |keyword| {
        if (isKeyword(token, keyword)) return true;
    }
    return false;
}

fn isColumnConstraintStart(token: Token) bool {
    for ([_][]const u8{ "constraint", "primary", "not", "null", "unique", "check", "default", "collate", "references", "generated", "as" }) |keyword| {
        if (isKeyword(token, keyword)) return true;
    }
    return false;
}

/// Returns an identifier with its quoting removed.
fn identifierName(alloc: std.mem.Allocator, token: Token) std.mem.Allocator.Error![]const u8 {
    if (token.kind != .quoted and token.kind != .string) return alloc.dupe(u8, token.text);
    const open = token.text[0];
    const close: u8 = if (open == '[') ']' else open;
    var inner = token.text[1..];
    if (inner.len > 0 and inner[inner.len - 1] == close) inner = inner[0 .. inner.len - 1];
    if (close == ']') return alloc.dupe(u8, inner);
    const doubled = [2]u8{ close, close };
    return std.mem.replaceOwned(u8, alloc, inner, &doubled, doubled[0..1]);
}

fn parseTablePrimaryKey(alloc: std.mem.Allocator, tokens: []const Token, pk_columns: *std.ArrayList([]const u8)) ParseError!void {
    var i: usize = 0;
    if (isKeyword(tokens[0], "constraint")) i = 2;
    if (i + 2 >= tokens.len or !isKeyword(tokens[i], "primary") or !isKeyword(tokens[i + 1], "key")) return;
    // Parentheses nested inside a definition are kept as tokens:
    // PRIMARY KEY ( a [COLLATE x] [ASC|DESC] [, ...] ).
    i += 2;
    if (tokens[i].kind != .punct or tokens[i].text[0] != '(') return;
    i += 1;
    var expect_name = true;
    while (i < tokens.len) : (i += 1) {
        const token = tokens[i];
        if (token.kind == .punct) {
            if (token.text[0] == ')') break;
            if (token.text[0] == ',') expect_name = true;
            continue;
        }
        if (!expect_name) continue;
        try pk_columns.append(alloc, try identifierName(alloc, token));
        expect_name = false;
    }
}

const ParsedColumn = struct {
    column: Column,
    alias_rowid: bool,
    virtual: bool,
    /// The declared type is exactly INTEGER, the rowid-alias requirement.
    integer_type: bool,
};

fn parseColumn(alloc: std.mem.Allocator, tokens: []const Token) ParseError!ParsedColumn {
    const name = try identifierName(alloc, tokens[0]);
    var i: usize = 1;
    // The declared type is every token up to the first column constraint.
    const type_start = i;
    var depth: usize = 0;
    while (i < tokens.len) : (i += 1) {
        const token = tokens[i];
        if (token.kind == .punct and token.text[0] == '(') depth += 1;
        if (token.kind == .punct and token.text[0] == ')') depth -|= 1;
        if (depth == 0 and isColumnConstraintStart(token)) break;
    }
    const type_tokens = tokens[type_start..i];
    const affinity = typeAffinity(type_tokens);

    var result: ParsedColumn = .{
        .column = .{ .name = name, .affinity = affinity, .record_index = null, .default = .null },
        .alias_rowid = false,
        .virtual = false,
        .integer_type = type_tokens.len == 1 and type_tokens[0].kind == .word and std.ascii.eqlIgnoreCase(type_tokens[0].text, "integer"),
    };
    var generated = false;
    var stored = false;
    depth = 0;
    while (i < tokens.len) : (i += 1) {
        const token = tokens[i];
        if (token.kind == .punct and token.text[0] == '(') depth += 1;
        if (token.kind == .punct and token.text[0] == ')') depth -|= 1;
        // Keywords inside CHECK, DEFAULT, or generated expressions are not constraints.
        if (depth != 0) continue;
        if (isKeyword(token, "primary") and i + 1 < tokens.len and isKeyword(tokens[i + 1], "key")) {
            const desc = i + 2 < tokens.len and isKeyword(tokens[i + 2], "desc");
            result.alias_rowid = result.integer_type and !desc;
            i += 1;
        } else if (isKeyword(token, "default") and i + 1 < tokens.len) {
            const parsed = parseDefault(alloc, tokens[i + 1 ..], affinity) catch |err| switch (err) {
                error.UnsupportedDefault => null,
                error.OutOfMemory => return error.OutOfMemory,
            };
            result.column.default = if (parsed) |p| p.value else null;
            if (parsed) |p| i += p.consumed;
        } else if (isKeyword(token, "as")) {
            generated = true;
        } else if (isKeyword(token, "stored")) {
            stored = true;
        }
    }
    result.virtual = generated and !stored;
    return result;
}

/// SQLite's affinity rules, matched against the declared type's words.
fn typeAffinity(tokens: []const Token) Affinity {
    if (tokens.len == 0) return .blob;
    if (typeContains(tokens, "int")) return .integer;
    if (typeContains(tokens, "char") or typeContains(tokens, "clob") or typeContains(tokens, "text")) return .text;
    if (typeContains(tokens, "blob")) return .blob;
    if (typeContains(tokens, "real") or typeContains(tokens, "floa") or typeContains(tokens, "doub")) return .real;
    return .numeric;
}

fn typeContains(tokens: []const Token, needle: []const u8) bool {
    for (tokens) |token| {
        if (token.kind != .word and token.kind != .quoted) continue;
        if (std.ascii.findIgnoreCase(token.text, needle) != null) return true;
    }
    return false;
}

const ParsedDefault = struct { value: format.Value, consumed: usize };

fn parseDefault(alloc: std.mem.Allocator, tokens: []const Token, affinity: Affinity) (error{UnsupportedDefault} || std.mem.Allocator.Error)!ParsedDefault {
    var i: usize = 0;
    var negative = false;
    if (tokens[0].kind == .punct and (tokens[0].text[0] == '-' or tokens[0].text[0] == '+')) {
        negative = tokens[0].text[0] == '-';
        i = 1;
        if (tokens.len < 2 or tokens[1].kind != .number) return error.UnsupportedDefault;
    }
    const token = tokens[i];
    const consumed = i + 1;
    switch (token.kind) {
        .number => {
            const literal = try numberLiteral(token.text, negative);
            if (affinity == .text) {
                const text = if (negative) try std.mem.concat(alloc, u8, &.{ "-", token.text }) else try alloc.dupe(u8, token.text);
                return .{ .value = .{ .text = text }, .consumed = consumed };
            }
            return .{ .value = applyNumericAffinity(literal, affinity), .consumed = consumed };
        },
        .string => {
            const text = try identifierName(alloc, token);
            if (affinity == .integer or affinity == .numeric or affinity == .real) {
                if (numberLiteral(std.mem.trim(u8, text, " \t\r\n"), false)) |literal| {
                    return .{ .value = applyNumericAffinity(literal, affinity), .consumed = consumed };
                } else |_| {}
            }
            return .{ .value = .{ .text = text }, .consumed = consumed };
        },
        .blob => {
            const hex = token.text[2 .. token.text.len - 1];
            if (hex.len % 2 != 0) return error.UnsupportedDefault;
            const bytes = try alloc.alloc(u8, hex.len / 2);
            _ = std.fmt.hexToBytes(bytes, hex) catch return error.UnsupportedDefault;
            return .{ .value = .{ .blob = bytes }, .consumed = consumed };
        },
        .word => {
            if (std.ascii.eqlIgnoreCase(token.text, "null")) return .{ .value = .null, .consumed = consumed };
            if (std.ascii.eqlIgnoreCase(token.text, "true")) return .{ .value = applyNumericAffinity(.{ .integer = 1 }, affinity), .consumed = consumed };
            if (std.ascii.eqlIgnoreCase(token.text, "false")) return .{ .value = applyNumericAffinity(.{ .integer = 0 }, affinity), .consumed = consumed };
            return error.UnsupportedDefault;
        },
        .quoted, .punct => return error.UnsupportedDefault,
    }
}

fn numberLiteral(text: []const u8, negative: bool) error{UnsupportedDefault}!format.Value {
    if (isHexPrefix(text)) {
        const magnitude = std.fmt.parseInt(u64, text[2..], 16) catch return error.UnsupportedDefault;
        const value: i64 = @bitCast(magnitude);
        return .{ .integer = if (negative) -%value else value };
    }
    if (std.fmt.parseInt(i64, text, 10)) |value| {
        return .{ .integer = if (negative) -value else value };
    } else |_| {}
    const value = std.fmt.parseFloat(f64, text) catch return error.UnsupportedDefault;
    return .{ .float = if (negative) -value else value };
}

/// Mirrors SQLite: REAL stores floats, INTEGER and NUMERIC store integral
/// floats as integers, and BLOB keeps the literal type.
fn applyNumericAffinity(value: format.Value, affinity: Affinity) format.Value {
    return switch (affinity) {
        .real => switch (value) {
            .integer => |int| .{ .float = @floatFromInt(int) },
            else => value,
        },
        .integer, .numeric => switch (value) {
            .float => |float| if (@trunc(float) == float and @abs(float) < 9.2e18) .{ .integer = @intFromFloat(float) } else value,
            else => value,
        },
        .text, .blob => value,
    };
}

test "parseCreateTable unquotes names and skips table constraints" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const shape = try parseCreateTable(arena.allocator(),
        \\CREATE TABLE "odd ""t""" (
        \\  `id` text PRIMARY KEY,
        \\  "two words" INTEGER NOT NULL CHECK ("two words" > 0), -- comment, with comma
        \\  [br x] VARCHAR(10, 2) DEFAULT 'a''b',
        \\  plain DEFAULT -0x10 /* (unbalanced */,
        \\  r REAL DEFAULT 1,
        \\  CONSTRAINT `fk` FOREIGN KEY (`id`) REFERENCES `x`(`id`) ON DELETE CASCADE,
        \\  PRIMARY KEY ("two words")
        \\) STRICT
    );
    const names = [_][]const u8{ "id", "two words", "br x", "plain", "r" };
    try std.testing.expectEqual(names.len, shape.columns.len);
    for (names, shape.columns, 0..) |name, column, i| {
        try std.testing.expectEqualStrings(name, column.name);
        try std.testing.expectEqual(@as(?usize, i), column.record_index);
    }
    try std.testing.expectEqual(@as(?usize, 1), shape.rowid_column);
    try std.testing.expectEqual(Affinity.text, shape.columns[2].affinity);
    try std.testing.expectEqualStrings("a'b", shape.columns[2].default.?.text);
    try std.testing.expectEqual(@as(i64, -16), shape.columns[3].default.?.integer);
    try std.testing.expectEqual(@as(f64, 1), shape.columns[4].default.?.float);
}

test "parseCreateTable aliases only exact INTEGER ascending primary keys" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectEqual(@as(?usize, 1), (try parseCreateTable(alloc, "create table t(a, b integer primary key asc)")).rowid_column);
    try std.testing.expectEqual(@as(?usize, null), (try parseCreateTable(alloc, "create table t(a int primary key)")).rowid_column);
    try std.testing.expectEqual(@as(?usize, null), (try parseCreateTable(alloc, "create table t(a integer primary key desc)")).rowid_column);
    try std.testing.expectEqual(@as(?usize, null), (try parseCreateTable(alloc, "create table t(a integer, b, primary key(a, b))")).rowid_column);
    try std.testing.expectError(error.WithoutRowidTable, parseCreateTable(alloc, "create table t(a text primary key) without rowid"));
    try std.testing.expectError(error.UnsupportedTableSql, parseCreateTable(alloc, "create table t(a"));
}

test "parseCreateTable leaves VIRTUAL generated columns out of the record" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const shape = try parseCreateTable(arena.allocator(), "CREATE TABLE t1(a, d AS (c*2) STORED, b AS (a+1) VIRTUAL, c, e, f AS (a+5))");
    const expected = [_]?usize{ 0, 1, null, 2, 3, null };
    for (expected, shape.columns) |want, column| try std.testing.expectEqual(want, column.record_index);
}
