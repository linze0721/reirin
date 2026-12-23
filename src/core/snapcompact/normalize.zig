//! Snapcompact text normalization for the frame fonts.
//!
//! Ported from oh-my-pi `packages/snapcompact/src/snapcompact.ts`
//! (`normalize`, MIT). The per-code-point decisions (glyph kept, ASCII fold,
//! dropped, whitespace) are precomputed into `glyph_table.ranges` by
//! `scripts/snapcompact/gen_fonts.mjs`, which evaluates the reference rules
//! (CHAR_FOLD, EMOJI_FOLD, box drawing, NFKD fold, pictograph/control/
//! combining-mark drops) against the 8x13 glyph set. Code points the 8x13 font
//! lacks and no rule folds or drops keep their GNU Unifont glyph (the
//! reference draws these through its Silver TrueType fallback); only those
//! neither font draws print as `?`.

const std = @import("std");
const font = @import("glyph_table.zig");
const display_width = @import("../shared/display_width.zig");

const Allocator = std.mem.Allocator;

/// Printed in place of newline runs; the renderer fills its whole cell with
/// ink so line structure survives whitespace collapsing at a one-cell cost.
pub const newline_glyph: u21 = 0x2588;
const newline_glyph_utf8 = "\u{2588}";
const replacement_char: u21 = 0xfffd;

/// Must match the `K` table in the generator.
const Kind = enum(u3) { fallback, keep, map, str, drop, space, line_break, format };

const Class = struct {
    kind: Kind,
    /// `keep`: glyph index; `map`: replacement code point; `str`: pool ref.
    payload: u32 = 0,
};

fn classify(cp: u21) Class {
    // Printable ASCII is the overwhelmingly common case and maps 1:1 onto
    // the first 95 glyphs.
    if (cp > 0x20 and cp < 0x7f) return .{ .kind = .keep, .payload = cp - 0x20 };
    var lo: usize = 0;
    var hi: usize = font.ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (rangeStart(font.ranges[mid]) <= cp) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return .{ .kind = .fallback };
    const entry = font.ranges[lo - 1];
    const offset = cp - rangeStart(entry);
    const len: u32 = @as(u32, @intCast((entry >> 21) & 0x1ffff)) + 1;
    if (offset >= len) return .{ .kind = .fallback };
    const kind: Kind = @enumFromInt(@as(u3, @intCast((entry >> 38) & 0x7)));
    const payload: u32 = @intCast(entry >> 41);
    return switch (kind) {
        .keep, .map => .{ .kind = kind, .payload = payload + offset },
        else => .{ .kind = kind, .payload = payload },
    };
}

fn rangeStart(entry: u64) u21 {
    return @intCast(entry & 0x1fffff);
}

/// Where a kept code point's bitmap lives.
pub const Glyph = union(enum) {
    /// Index into the 8x13 `glyph_bits`; one cell.
    fixed: u16,
    /// Unifont 8x16 bitmap index; one cell.
    narrow: u16,
    /// Unifont 16x16 bitmap index; two cells.
    wide: u16,

    /// Grid cells the glyph occupies.
    fn cells(g: Glyph) u2 {
        return if (g == .wide) 2 else 1;
    }
};

/// The glyph for a code point either font draws, or null.
pub fn glyph(cp: u21) ?Glyph {
    const class = classify(cp);
    if (class.kind != .keep) return null;
    const payload = class.payload;
    if (payload & font.unifont_flag == 0) return .{ .fixed = @intCast(payload) };
    const index: u16 = @intCast(payload & (font.unifont_wide_flag - 1));
    return if (payload & font.unifont_wide_flag != 0) .{ .wide = index } else .{ .narrow = index };
}

/// Grid cells a normalized code point occupies: 2 for a Unifont wide glyph,
/// otherwise 1 (including the newline glyph and undrawable `?`).
pub fn cells(cp: u21) u2 {
    if (cp < 0x7f) return 1;
    return if (glyph(cp)) |g| g.cells() else 1;
}

/// 13 bitmap rows (MSB leftmost) for a `.fixed` glyph index.
pub fn glyphRows(index: u16) *const [font.glyph_rows]u8 {
    const start = @as(usize, index) * font.glyph_rows;
    return font.glyph_bits[start..][0..font.glyph_rows];
}

/// Lenient UTF-8 step: invalid or truncated sequences decode as U+FFFD and
/// advance one byte, like a JS string built from lossy UTF-8.
pub fn decodeAt(text: []const u8, i: usize) struct { cp: u21, len: usize } {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return .{ .cp = replacement_char, .len = 1 };
    if (i + len > text.len) return .{ .cp = replacement_char, .len = 1 };
    const cp = std.unicode.utf8Decode(text[i..][0..len]) catch return .{ .cp = replacement_char, .len = 1 };
    return .{ .cp = cp, .len = len };
}

/// Prepare text for printing with the frame fonts: strip ANSI escapes,
/// collapse whitespace runs to one space (runs containing a line break become
/// one U+2588 glyph, runs of only zero-width format characters vanish), fold
/// symbols the 8x13 font lacks to ASCII, drop emoji pictographs, controls, and
/// combining marks, keep what Unifont draws, print `?` for anything neither
/// font draws, then collapse
/// repeated spaces and trim leading/trailing spaces and newline glyphs.
/// Caller owns the returned UTF-8.
pub fn normalize(alloc: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, text.len);

    var in_run = false;
    var run_space = false;
    var run_break = false;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(text, i);
            continue;
        }
        const decoded = decodeAt(text, i);
        i += decoded.len;
        const class = classify(decoded.cp);
        switch (class.kind) {
            .space => {
                in_run = true;
                run_space = true;
                continue;
            },
            .line_break => {
                in_run = true;
                run_break = true;
                continue;
            },
            .format => {
                in_run = true;
                continue;
            },
            else => {},
        }
        if (in_run) {
            if (run_break) {
                try out.appendSlice(alloc, newline_glyph_utf8);
            } else if (run_space) {
                try out.append(alloc, ' ');
            }
            in_run = false;
            run_space = false;
            run_break = false;
        }
        switch (class.kind) {
            .keep => try appendCodepoint(alloc, &out, decoded.cp),
            .map => try appendCodepoint(alloc, &out, @intCast(class.payload)),
            .str => {
                const offset = class.payload & 0xffff;
                const len = class.payload >> 16;
                try out.appendSlice(alloc, font.pool[offset..][0..len]);
            },
            .fallback => try out.append(alloc, '?'),
            .drop, .space, .line_break, .format => {},
        }
    }
    // A trailing whitespace run is an edge run and would be trimmed anyway.

    // Collapse space runs that folds or drops produced (`/ +/g`).
    var w: usize = 0;
    for (out.items) |byte| {
        if (byte == ' ' and w > 0 and out.items[w - 1] == ' ') continue;
        out.items[w] = byte;
        w += 1;
    }
    var items = out.items[0..w];
    // Trim edge runs of spaces and newline glyphs.
    var start: usize = 0;
    while (start < items.len) {
        if (items[start] == ' ') {
            start += 1;
        } else if (std.mem.startsWith(u8, items[start..], newline_glyph_utf8)) {
            start += newline_glyph_utf8.len;
        } else break;
    }
    items = items[start..];
    while (items.len > 0) {
        if (items[items.len - 1] == ' ') {
            items.len -= 1;
        } else if (std.mem.endsWith(u8, items, newline_glyph_utf8)) {
            items.len -= newline_glyph_utf8.len;
        } else break;
    }
    const kept = items.len;
    std.mem.copyForwards(u8, out.items[0..kept], items);
    out.shrinkRetainingCapacity(kept);
    return out.toOwnedSlice(alloc);
}

fn appendCodepoint(alloc: Allocator, out: *std.ArrayList(u8), cp: u21) Allocator.Error!void {
    var buf: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buf) catch unreachable; // table holds valid scalars only
    try out.appendSlice(alloc, buf[0..len]);
}

/// True when `normalize(text)` prints every code point without the `?`
/// fallback: each one is drawn by the 8x13 font or Unifont, folds to text
/// they draw, or is dropped as whitespace, control, combining mark, or emoji.
/// U+FFFD and invalid UTF-8 already stand for lost bytes, so printing them as
/// `?` loses nothing and never disqualifies a page.
/// False for e.g. supplementary-plane ideographs neither font carries;
/// callers keep such pages as text.
pub fn isRenderable(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const decoded = decodeAt(text, i);
        i += decoded.len;
        if (decoded.cp != replacement_char and classify(decoded.cp).kind == .fallback) return false;
    }
    return true;
}

fn expectNormalized(input: []const u8, expected: []const u8) !void {
    const got = try normalize(std.testing.allocator, input);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(expected, got);
}

test "snapcompact normalization preserves text while removing unsafe presentation" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "a \t b   c", .expected = "a b c" },
        .{ .input = "x → y ✓ “quoted” — em…", .expected = "x -> y v \"quoted\" - em..." },
        .{ .input = "café größe", .expected = "café größe" },
        .{ .input = "box │─┌ emoji 🎞", .expected = "box |-+ emoji" },
        .{ .input = "a\n\n\tb   c\r\nd", .expected = "a\u{2588}b c\u{2588}d" },
        .{ .input = "\n\nbody\n", .expected = "body" },
        .{ .input = "  \n\t  ", .expected = "" },
        .{ .input = "", .expected = "" },
        .{ .input = "\x1b[31mred\x1b[0m plain", .expected = "red plain" },
        .{ .input = "\x1b]8;;https://x.test\x07link\x1b]8;;\x1b\\ ok", .expected = "link ok" },
        .{ .input = "a\x00b\x07c\u{200b}d\u{feff}e\u{0301}f", .expected = "abcdef" },
        // Format characters do not separate words; real whitespace does.
        .{ .input = "x\u{200b} y", .expected = "x y" },
        .{ .input = "✅ pass ⚠️ warn ❌ fail 😄", .expected = "[OK] pass [WARN] warn [FAIL] fail" },
        .{ .input = "✗ ✘", .expected = "x x" },
        .{ .input = "x⁵", .expected = "x5" },
        .{ .input = "ＨＥＬＬＯ", .expected = "HELLO" },
        .{ .input = "ﬁle", .expected = "file" },
        .{ .input = "step ① then ②", .expected = "step 1 then 2" },
        .{ .input = "section Ⅻ", .expected = "section XII" },
        .{ .input = "⅓ cup", .expected = "1/3 cup" },
        .{ .input = "𝐇𝐞𝐥𝐥𝐨", .expected = "Hello" },
        .{ .input = "™ ‹q› ′ ″ ⇐ ↑", .expected = "TM <q> ' \" <= ^" },
        .{ .input = "emoji 🎞 \u{e000}", .expected = "emoji ?" },
        .{ .input = "50‰ ⇕ †", .expected = "50‰ ⇕ †" },
        // Extended_Pictographic arrows follow the decorative emoji rule.
        .{ .input = "a ↕ b", .expected = "a b" },
        .{ .input = "a\xffb", .expected = "a?b" },
    };
    for (cases) |case| try expectNormalized(case.input, case.expected);
}

test "snapcompact isRenderable accepts scripts either font draws" {
    try std.testing.expect(isRenderable("café → x ✅ 😄 │ \x1b[1mbold\x1b[0m\n"));
    const mixed = "parse_config 解析配置 こんにちは 안녕 Привет مرحبا नमस्ते ㄅ";
    try std.testing.expect(isRenderable(mixed));
    // Combining marks drop under the reference rules, Devanagari included.
    try expectNormalized(mixed, "parse_config 解析配置 こんにちは 안녕 Привет مرحبا नमसत ㄅ");
    // Supplementary-plane ideographs are in neither font; U+FFFD stays `?`.
    try std.testing.expect(!isRenderable("CJK Ext B \u{20000}"));
    try expectNormalized("x\u{20000}y\u{fffd}", "x?y?");
    // Already-lost bytes print as `?` without disqualifying the page.
    try std.testing.expect(isRenderable("Shift-JIS noise \u{fffd}\u{fffd} and a\xffb"));
    try std.testing.expect(!isRenderable("\u{fffd} then \u{20000}"));
    // Private use still prints `?`, never a Unifont glyph.
    try std.testing.expect(!isRenderable("\u{e000}"));
}
