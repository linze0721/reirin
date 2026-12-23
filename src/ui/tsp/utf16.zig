//! UTF-8 to UTF-16 code unit offset conversion and safe surrogate-pair
//! boundary splicing for Tern Surface Protocol (TSP) editors and inputs.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// Returns the number of UTF-16 code units represented by `utf8`.
/// Invalid UTF-8 sequences are advanced one byte at a time as single units.
pub fn utf16Len(utf8: []const u8) usize {
    return byteOffsetToUtf16(utf8, utf8.len);
}

/// Converts a UTF-8 byte offset in `utf8` into a UTF-16 code unit offset.
/// Offsets beyond `utf8.len` clamp to `utf16Len(utf8)`. An offset inside a
/// multi-byte UTF-8 sequence rounds down to the start of that scalar.
pub fn byteOffsetToUtf16(utf8: []const u8, byte_offset: usize) usize {
    const limit = @min(byte_offset, utf8.len);
    var i: usize = 0;
    var units: usize = 0;
    while (i < limit) {
        const seq_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            i += 1;
            units += 1;
            continue;
        };
        if (i + seq_len > utf8.len) {
            i += 1;
            units += 1;
            continue;
        }
        if (i + seq_len > limit) break;
        const cp = std.unicode.utf8Decode(utf8[i .. i + seq_len]) catch {
            i += 1;
            units += 1;
            continue;
        };
        units += if (cp >= 0x10000) 2 else 1;
        i += seq_len;
    }
    return units;
}

/// Converts a UTF-16 code unit offset into a UTF-8 byte offset in `utf8`.
/// Offsets past the end clamp to `utf8.len`. An offset pointing at the low
/// surrogate of a supplementary scalar rounds down to the scalar's start.
pub fn utf16OffsetToByte(utf8: []const u8, utf16_offset: usize) usize {
    var i: usize = 0;
    var units: usize = 0;
    while (i < utf8.len and units < utf16_offset) {
        const seq_len = std.unicode.utf8ByteSequenceLength(utf8[i]) catch {
            i += 1;
            units += 1;
            continue;
        };
        if (i + seq_len > utf8.len) {
            i += 1;
            units += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(utf8[i .. i + seq_len]) catch {
            i += 1;
            units += 1;
            continue;
        };
        const width: usize = if (cp >= 0x10000) 2 else 1;
        if (units + width > utf16_offset) break;
        units += width;
        i += seq_len;
    }
    return i;
}

/// Replaces UTF-16 range `[from_u16, to_u16)` in `utf8` with `replacement`.
/// Clamps bounds safely and rounds mid-surrogate edges down to scalar starts.
pub fn spliceUtf16(
    alloc: Allocator,
    utf8: []const u8,
    from_u16: usize,
    to_u16: usize,
    replacement: []const u8,
) Allocator.Error![]u8 {
    const start_u16 = @min(from_u16, to_u16);
    const end_u16 = @max(from_u16, to_u16);
    const start_byte = utf16OffsetToByte(utf8, start_u16);
    const end_byte = @max(start_byte, utf16OffsetToByte(utf8, end_u16));
    const out = try alloc.alloc(u8, start_byte + replacement.len + (utf8.len - end_byte));
    @memcpy(out[0..start_byte], utf8[0..start_byte]);
    @memcpy(out[start_byte..][0..replacement.len], replacement);
    @memcpy(out[start_byte + replacement.len ..], utf8[end_byte..]);
    return out;
}

test "utf16 handles ASCII, 2-byte, 3-byte CJK, and 4-byte supplementary scalars" {
    // 'a' (1B,1u) + 'é' (2B,1u) + '中' (3B,1u) + U+1F680 (4B,2u) + 'z' (1B,1u)
    const sample = "a\xc3\xa9\xe4\xb8\xad\xf0\x9f\x9a\x80z";
    try std.testing.expectEqual(@as(usize, 6), utf16Len(sample));
    try std.testing.expectEqual(@as(usize, 0), byteOffsetToUtf16(sample, 0));
    try std.testing.expectEqual(@as(usize, 1), byteOffsetToUtf16(sample, 1));
    try std.testing.expectEqual(@as(usize, 2), byteOffsetToUtf16(sample, 3));
    try std.testing.expectEqual(@as(usize, 3), byteOffsetToUtf16(sample, 6));
    try std.testing.expectEqual(@as(usize, 5), byteOffsetToUtf16(sample, 10));
    try std.testing.expectEqual(@as(usize, 6), byteOffsetToUtf16(sample, 11));
    try std.testing.expectEqual(@as(usize, 6), byteOffsetToUtf16(sample, 99));

    // Mid-UTF-8 byte offset rounds down to scalar boundary.
    try std.testing.expectEqual(@as(usize, 3), byteOffsetToUtf16(sample, 8));

    // UTF-16 back to UTF-8, including low-surrogate offset 4 rounding down to byte 6.
    try std.testing.expectEqual(@as(usize, 0), utf16OffsetToByte(sample, 0));
    try std.testing.expectEqual(@as(usize, 3), utf16OffsetToByte(sample, 2));
    try std.testing.expectEqual(@as(usize, 6), utf16OffsetToByte(sample, 3));
    try std.testing.expectEqual(@as(usize, 6), utf16OffsetToByte(sample, 4));
    try std.testing.expectEqual(@as(usize, 10), utf16OffsetToByte(sample, 5));
    try std.testing.expectEqual(@as(usize, 11), utf16OffsetToByte(sample, 6));
    try std.testing.expectEqual(@as(usize, 11), utf16OffsetToByte(sample, 99));
}

test "spliceUtf16 replaces surrogate and CJK ranges cleanly" {
    const sample = "hi\xe4\xb8\xad\xf0\x9f\x9a\x80!";
    const replaced = try spliceUtf16(std.testing.allocator, sample, 2, 5, "ok");
    defer std.testing.allocator.free(replaced);
    try std.testing.expectEqualStrings("hiok!", replaced);

    const inserted = try spliceUtf16(std.testing.allocator, "abc", 1, 1, "XY");
    defer std.testing.allocator.free(inserted);
    try std.testing.expectEqualStrings("aXYbc", inserted);
}
