//! GNU Unifont fallback bitmaps for snapcompact frames.
//!
//! The glyphs the 8x13 font lacks (CJK, Hangul, Indic, Arabic, and most
//! other BMP scripts) are embedded raw-deflate compressed in `unifont.bin`,
//! generated with `glyph_table.zig` by `scripts/snapcompact/gen_fonts.mjs`.
//! Nothing is decompressed until a frame first draws such a glyph; the table
//! then lives for the rest of the process, so startup cost and memory stay
//! untouched for Latin-only history.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const table = @import("glyph_table.zig");
const io_mod = @import("../shared/io.zig");
const test_tier = @import("test_tier");

const flate = std.compress.flate;

const deflated = @embedFile("unifont.bin");
const rows = table.unifont_rows;
const narrow_bytes = table.unifont_narrow_count * rows;
const total_bytes = narrow_bytes + table.unifont_wide_count * rows * 2;

var load_mutex: std.Io.Mutex = .init;
var loaded: std.atomic.Value(?*const [total_bytes]u8) = .init(null);

const Error = error{ OutOfMemory, CorruptFontData };

/// Decompressed Unifont bitmaps, MSB leftmost.
pub const Bitmaps = struct {
    bytes: *const [total_bytes]u8,

    /// 16 rows of one byte for an index from `normalize.glyph`'s `narrow`.
    pub fn narrow(b: Bitmaps, index: u16) *const [rows]u8 {
        return b.bytes[@as(usize, index) * rows ..][0..rows];
    }

    /// 16 rows of two big-endian bytes for an index from `wide`.
    pub fn wide(b: Bitmaps, index: u16) *const [rows * 2]u8 {
        return b.bytes[narrow_bytes + @as(usize, index) * rows * 2 ..][0 .. rows * 2];
    }
};

/// The bitmaps, decompressed on first call. Thread-safe: concurrent first
/// callers wait for one decompression. The table is allocated from the page
/// allocator and intentionally kept until exit.
pub fn bitmaps() Error!Bitmaps {
    if (loaded.load(.acquire)) |bytes| return .{ .bytes = bytes };
    const io = io_mod.getIo();
    load_mutex.lockUncancelable(io);
    defer load_mutex.unlock(io);
    if (loaded.load(.acquire)) |bytes| return .{ .bytes = bytes };
    const bytes = try decompress(std.heap.page_allocator);
    loaded.store(bytes, .release);
    return .{ .bytes = bytes };
}

fn decompress(alloc: std.mem.Allocator) Error!*const [total_bytes]u8 {
    const out = try alloc.create([total_bytes]u8);
    errdefer alloc.destroy(out);
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer mem_utils.free(alloc, window);
    var reader: std.Io.Reader = .fixed(deflated);
    var inflate: flate.Decompress = .init(&reader, .raw, window);
    inflate.reader.readSliceAll(out) catch return error.CorruptFontData;
    // The stream must end exactly at the table's end.
    var probe: [1]u8 = undefined;
    const extra = inflate.reader.readSliceShort(&probe) catch return error.CorruptFontData;
    if (extra != 0) return error.CorruptFontData;
    return out;
}

test "snapcompact unifont table decompresses once across threads" {
    try test_tier.requireSlow();
    // Keep the real compressed-font loading boundary out of the fast tier.
    var results: [4]Error!Bitmaps = undefined;
    var threads: [results.len]std.Thread = undefined;
    for (&threads, &results) |*thread, *result| {
        thread.* = try std.Thread.spawn(.{}, struct {
            fn run(out: *Error!Bitmaps) void {
                out.* = bitmaps();
            }
        }.run, .{result});
    }
    for (threads) |thread| thread.join();
    const first = try results[0];
    for (results[1..]) |result| try std.testing.expectEqual(first.bytes, (try result).bytes);
    try std.testing.expectEqual(first.bytes, (try bitmaps()).bytes);
}
