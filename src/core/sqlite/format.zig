//! SQLite file-format primitives: the database header, varints, serial types,
//! and record decoding. See https://www.sqlite.org/fileformat2.html.
const std = @import("std");

pub const header_size = 100;
const magic = "SQLite format 3\x00";

pub const HeaderError = error{
    NotADatabase,
    UnsupportedFileFormat,
    UnsupportedTextEncoding,
    UnsupportedSchemaFormat,
};

pub const Header = struct {
    page_size: u32,
    reserved_bytes: u8,
    /// Page count stored in the header, or null when the header marks it stale.
    page_count: ?u32,
    schema_format: u32,

    pub fn usableSize(self: Header) u32 {
        return self.page_size - self.reserved_bytes;
    }
};

/// Decodes a page-size field; the value 1 encodes 65536.
pub fn parsePageSize(raw: u32) ?u32 {
    const size: u32 = if (raw == 1) 65536 else raw;
    if (size < 512 or size > 65536 or !std.math.isPowerOfTwo(size)) return null;
    return size;
}

pub fn parseHeader(bytes: *const [header_size]u8) HeaderError!Header {
    if (!std.mem.eql(u8, bytes[0..16], magic)) return error.NotADatabase;
    const page_size = parsePageSize(readU16(bytes[16..18])) orelse return error.NotADatabase;
    // Bytes 18 and 19 are the write and read versions: 1 legacy, 2 WAL.
    // A larger read version forbids reading.
    if (bytes[18] == 0 or bytes[19] == 0) return error.NotADatabase;
    if (bytes[19] > 2) return error.UnsupportedFileFormat;
    const reserved = bytes[20];
    if (page_size - reserved < 480) return error.NotADatabase;
    // The payload fractions are fixed by the format.
    if (bytes[21] != 64 or bytes[22] != 32 or bytes[23] != 32) return error.NotADatabase;
    const schema_format = readU32(bytes[44..48]);
    if (schema_format > 4) return error.UnsupportedSchemaFormat;
    // Encoding 0 appears only before the schema is first written.
    switch (readU32(bytes[56..60])) {
        0, 1 => {},
        2, 3 => return error.UnsupportedTextEncoding,
        else => return error.NotADatabase,
    }
    const change_counter = readU32(bytes[24..28]);
    const in_header_pages = readU32(bytes[28..32]);
    const version_valid_for = readU32(bytes[92..96]);
    return .{
        .page_size = page_size,
        .reserved_bytes = reserved,
        .page_count = if (in_header_pages != 0 and change_counter == version_valid_for) in_header_pages else null,
        .schema_format = schema_format,
    };
}

pub fn readU16(bytes: *const [2]u8) u16 {
    return std.mem.readInt(u16, bytes, .big);
}

pub fn readU32(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .big);
}

pub const Varint = struct {
    value: u64,
    len: u8,
};

/// Decodes a 1-9 byte big-endian varint from the start of `bytes`.
pub fn readVarint(bytes: []const u8) error{CorruptDatabase}!Varint {
    var value: u64 = 0;
    for (0..8) |i| {
        if (i >= bytes.len) return error.CorruptDatabase;
        const byte = bytes[i];
        value = (value << 7) | (byte & 0x7f);
        if (byte & 0x80 == 0) return .{ .value = value, .len = @intCast(i + 1) };
    }
    if (bytes.len < 9) return error.CorruptDatabase;
    return .{ .value = (value << 8) | bytes[8], .len = 9 };
}

pub const Value = union(enum) {
    null,
    integer: i64,
    float: f64,
    text: []const u8,
    blob: []const u8,

    /// Returns a copy whose text or blob bytes the caller owns; release it with `free`.
    pub fn dupe(self: Value, alloc: std.mem.Allocator) std.mem.Allocator.Error!Value {
        return switch (self) {
            .text => |bytes| .{ .text = try alloc.dupe(u8, bytes) },
            .blob => |bytes| .{ .blob = try alloc.dupe(u8, bytes) },
            else => self,
        };
    }

    /// Releases a value returned by `dupe`.
    pub fn free(self: Value, alloc: std.mem.Allocator) void {
        switch (self) {
            .text, .blob => |bytes| alloc.free(bytes),
            else => {},
        }
    }
};

fn serialTypeSize(serial: u64) error{CorruptDatabase}!u64 {
    return switch (serial) {
        0, 8, 9 => 0,
        1 => 1,
        2 => 2,
        3 => 3,
        4 => 4,
        5 => 6,
        6, 7 => 8,
        10, 11 => error.CorruptDatabase,
        else => (serial - 12) / 2,
    };
}

/// `bytes` holds exactly the body bytes for `serial`.
fn decodeValue(serial: u64, bytes: []const u8) Value {
    return switch (serial) {
        0 => .null,
        1...6 => .{ .integer = readSigned(bytes) },
        7 => .{ .float = @bitCast(std.mem.readInt(u64, bytes[0..8], .big)) },
        8 => .{ .integer = 0 },
        9 => .{ .integer = 1 },
        else => if (serial % 2 == 0) .{ .blob = bytes } else .{ .text = bytes },
    };
}

fn readSigned(bytes: []const u8) i64 {
    var value: u64 = if (bytes[0] & 0x80 != 0) std.math.maxInt(u64) else 0;
    for (bytes) |byte| value = (value << 8) | byte;
    return @bitCast(value);
}

/// Decodes a record into `out`, one value per stored column. Values borrow
/// text and blob bytes from `payload`.
pub fn decodeRecord(
    alloc: std.mem.Allocator,
    payload: []const u8,
    out: *std.ArrayList(Value),
) (error{CorruptDatabase} || std.mem.Allocator.Error)!void {
    out.clearRetainingCapacity();
    const header_len = try readVarint(payload);
    if (header_len.value < header_len.len or header_len.value > payload.len) return error.CorruptDatabase;
    const header_end: usize = @intCast(header_len.value);
    var header_pos: usize = header_len.len;
    var body_pos: usize = header_end;
    while (header_pos < header_end) {
        const serial = try readVarint(payload[header_pos..header_end]);
        header_pos += serial.len;
        const size = try serialTypeSize(serial.value);
        if (size > payload.len - body_pos) return error.CorruptDatabase;
        const len: usize = @intCast(size);
        try out.append(alloc, decodeValue(serial.value, payload[body_pos..][0..len]));
        body_pos += len;
    }
}

test "readVarint decodes one, two, and nine byte forms and rejects truncation" {
    try std.testing.expectEqual(Varint{ .value = 0x7f, .len = 1 }, try readVarint(&.{ 0x7f, 0xff }));
    try std.testing.expectEqual(Varint{ .value = 0x81, .len = 2 }, try readVarint(&.{ 0x81, 0x01 }));
    const nine = [_]u8{0xff} ** 9;
    try std.testing.expectEqual(Varint{ .value = std.math.maxInt(u64), .len = 9 }, try readVarint(&nine));
    try std.testing.expectError(error.CorruptDatabase, readVarint(&.{ 0x81, 0x81 }));
    try std.testing.expectError(error.CorruptDatabase, readVarint(nine[0..8]));
    try std.testing.expectError(error.CorruptDatabase, readVarint(&.{}));
}

test "decodeRecord maps every serial type to its typed value" {
    const alloc = std.testing.allocator;
    const float_bits: u64 = @bitCast(@as(f64, -2.5));
    var float_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &float_bytes, float_bits, .big);
    // Header: size 13, then serial types 0,1,2,3,4,5,6,7,8,9,14 (blob 1),
    // 17 (text 2).
    const record = [_]u8{ 13, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 14, 17 } ++
        [_]u8{0xff} ++ // i8 -1
        [_]u8{ 0x7f, 0xff } ++ // i16 32767
        [_]u8{ 0x80, 0x00, 0x00 } ++ // i24 -8388608
        [_]u8{ 0x00, 0x01, 0x00, 0x00 } ++ // i32 65536
        [_]u8{ 0x01, 0x00, 0x00, 0x00, 0x00, 0x00 } ++ // i48 2^40
        [_]u8{ 0x80, 0, 0, 0, 0, 0, 0, 0 } ++ // i64 min
        float_bytes ++ [_]u8{0xab} ++ "hi".*;
    var values: std.ArrayList(Value) = .empty;
    defer values.deinit(alloc);
    try decodeRecord(alloc, &record, &values);
    const expected = [_]Value{
        .null,
        .{ .integer = -1 },
        .{ .integer = 32767 },
        .{ .integer = -8388608 },
        .{ .integer = 65536 },
        .{ .integer = 1 << 40 },
        .{ .integer = std.math.minInt(i64) },
        .{ .float = -2.5 },
        .{ .integer = 0 },
        .{ .integer = 1 },
        .{ .blob = &.{0xab} },
        .{ .text = "hi" },
    };
    try std.testing.expectEqual(expected.len, values.items.len);
    for (expected, values.items) |want, got| try std.testing.expect(std.meta.eql(want, got) or switch (want) {
        .text => |bytes| got == .text and std.mem.eql(u8, bytes, got.text),
        .blob => |bytes| got == .blob and std.mem.eql(u8, bytes, got.blob),
        else => false,
    });
}

test "decodeRecord rejects reserved serial types and bodies past the payload" {
    const alloc = std.testing.allocator;
    var values: std.ArrayList(Value) = .empty;
    defer values.deinit(alloc);
    try std.testing.expectError(error.CorruptDatabase, decodeRecord(alloc, &.{ 2, 10 }, &values));
    try std.testing.expectError(error.CorruptDatabase, decodeRecord(alloc, &.{ 2, 6, 0, 0 }, &values));
    try std.testing.expectError(error.CorruptDatabase, decodeRecord(alloc, &.{ 9, 0 }, &values));
    try std.testing.expectError(error.CorruptDatabase, decodeRecord(alloc, &.{ 0, 0 }, &values));
}

test "parseHeader decodes 65536 page size and rejects UTF-16 and bad magic" {
    var bytes = [_]u8{0} ** header_size;
    @memcpy(bytes[0..16], magic);
    bytes[16] = 0;
    bytes[17] = 1;
    bytes[18] = 2;
    bytes[19] = 2;
    bytes[20] = 8;
    bytes[21] = 64;
    bytes[22] = 32;
    bytes[23] = 32;
    std.mem.writeInt(u32, bytes[24..28], 7, .big);
    std.mem.writeInt(u32, bytes[28..32], 3, .big);
    std.mem.writeInt(u32, bytes[92..96], 7, .big);
    std.mem.writeInt(u32, bytes[44..48], 4, .big);
    std.mem.writeInt(u32, bytes[56..60], 1, .big);
    const header = try parseHeader(&bytes);
    try std.testing.expectEqual(@as(u32, 65536), header.page_size);
    try std.testing.expectEqual(@as(u32, 65528), header.usableSize());
    try std.testing.expectEqual(@as(?u32, 3), header.page_count);

    std.mem.writeInt(u32, bytes[92..96], 6, .big);
    try std.testing.expectEqual(@as(?u32, null), (try parseHeader(&bytes)).page_count);

    std.mem.writeInt(u32, bytes[56..60], 2, .big);
    try std.testing.expectError(error.UnsupportedTextEncoding, parseHeader(&bytes));
    std.mem.writeInt(u32, bytes[56..60], 1, .big);
    bytes[17] = 3;
    try std.testing.expectError(error.NotADatabase, parseHeader(&bytes));
    bytes[17] = 1;
    bytes[0] = 'X';
    try std.testing.expectError(error.NotADatabase, parseHeader(&bytes));
}
