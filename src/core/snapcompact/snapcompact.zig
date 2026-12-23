//! Snapcompact frame renderer: prints normalized conversation text into
//! dense PNG frames of 8x13 pixel-font glyphs that vision models read back
//! near-verbatim at roughly a third of the text token cost. Scripts the 8x13
//! font lacks (CJK, Hangul, Cyrillic extensions, Arabic, Indic, ...) print
//! through GNU Unifont at its natural 8x16 or 16x16 size; 16px-wide glyphs
//! span two grid cells.
//!
//! Ported from oh-my-pi (MIT): shape selection, geometry, and pagination from
//! `packages/snapcompact/src/snapcompact.ts`; rasterization and PNG layout
//! from `crates/pi-natives/src/snapcompact.rs`. Only the black-ink, unstretched
//! 8x13 shapes are kept (`11on16-bw`, `8on22-bw`, `8on16-bw`); the sentence-hue,
//! stretched, and doc-column paths are not ported, and Unifont bitmaps stand in
//! for the reference's Silver TrueType fallback. Wide-cell placement mirrors
//! the reference `charCells`/`paginateCells` and native `place_cell`.
//!
//! Allocator-explicit and free of I/O; the only global state is the Unifont
//! table `unifont.zig` decompresses once on first use.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const normalize_mod = @import("normalize.zig");
const unifont = @import("unifont.zig");
const test_tier = @import("test_tier");

const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

pub const normalize = normalize_mod.normalize;
pub const isRenderable = normalize_mod.isRenderable;
pub const newline_glyph = normalize_mod.newline_glyph;

/// Natural 8x13 glyph box; glyphs print top-left aligned at this size on the
/// shape's cell pitch (the reference `stretch: false`).
const glyph_width = 8;
const glyph_height = 13;
/// Unifont glyph height; narrow glyphs are 8px and wide ones 16px across.
const unifont_height = 16;

/// Hard stop against absurd allocations (reference `MAX_FRAME_SIZE`).
const max_frame_size = 16384;

/// Eval-validated 8x13 frame variants, keyed by their research names.
pub const Variant = enum {
    /// 8x13 glyphs on an 11px advance (extra tracking). Anthropic winner.
    @"11on16-bw",
    /// 8x13 glyphs on a 22px pitch (extra leading). OpenAI/Google winner.
    @"8on22-bw",
    /// 8x13 glyphs on an 8x16 pitch. GLM line; densest readable 8x13 cell.
    @"8on16-bw",

    fn cell(variant: Variant) struct { width: u16, height: u16 } {
        return switch (variant) {
            .@"11on16-bw" => .{ .width = 11, .height = 16 },
            .@"8on22-bw" => .{ .width = 8, .height = 22 },
            .@"8on16-bw" => .{ .width = 8, .height = 16 },
        };
    }
};

/// Provider families with distinct image billing (reference `BillingFamily`).
/// `unknown` shares Anthropic's pixel-area pricing as the safe ceiling.
pub const Family = enum { anthropic, google, openai, unknown };

pub const ImageLimits = struct {
    count: usize,
    request_bytes: usize,
    image_bytes: usize,
};

/// Conservative cross-model API limits, not an archive-specific page cap.
/// https://platform.claude.com/docs/en/build-with-claude/vision
/// https://developers.openai.com/api/docs/guides/images-vision
/// https://ai.google.dev/gemini-api/docs/image-understanding
/// OpenAI's older 500-image/50 MB allowance also covers compatible endpoints;
/// Anthropic's 5 MB allowance covers Bedrock. Unknown uses each smallest limit.
pub fn imageLimits(family: Family) ImageLimits {
    return switch (family) {
        .anthropic => .{ .count = 100, .request_bytes = 32_000_000, .image_bytes = 5_000_000 },
        .openai => .{ .count = 500, .request_bytes = 50_000_000, .image_bytes = 20_000_000 },
        .google => .{ .count = 3600, .request_bytes = 20_000_000, .image_bytes = 20_000_000 },
        .unknown => .{ .count = 100, .request_bytes = 20_000_000, .image_bytes = 5_000_000 },
    };
}

/// Most archive pages one compaction carries, however much token room the
/// request has. A user decision: the same 17 frames omp's effective limit
/// allows (a 3 MB request-image budget over ~170 KB pages). History past it
/// is the oldest overflow that `snapcompact_overflow` summarizes or drops.
pub const max_archive_frames: usize = 17;

/// Resolution hint for frame images; `original` is the OpenAI-only
/// `detail: "original"` the billing estimate assumes.
pub const ImageDetail = enum { default, original };

pub const Shape = struct {
    variant: Variant,
    /// Cell advance in pixels.
    cell_width: u16,
    /// Cell pitch in pixels.
    cell_height: u16,
    /// Frame edge (PNG width, and height bound) in pixels.
    frame_size: u16,
    /// Billed-token estimate for one full frame on the target family.
    frame_token_estimate: u32,
    image_detail: ImageDetail = .default,
    family: Family = .unknown,

    /// A variant's geometry priced for `family` at `frame_size`.
    pub fn init(variant: Variant, family: Family, frame_size: u16) Shape {
        const cell = variant.cell();
        const billing = familyBilling(family, frame_size);
        return .{
            .variant = variant,
            .cell_width = cell.width,
            .cell_height = cell.height,
            .frame_size = frame_size,
            .frame_token_estimate = billing.tokens,
            .image_detail = billing.detail,
            .family = family,
        };
    }
};

/// Standard frame edge every variant was evaluated at.
const default_frame_size = 1568;
/// Largest square Anthropic does not downscale: (1932/28)^2 = 4761 <= 4784
/// visual-token cap, and under the 2000px many-image limit.
const high_res_anthropic_frame_size = 1932;
/// Fixed-price image families can use a larger frame without extra tokens.
const fixed_price_frame_size = 2048;

/// Per-frame billing formulas (reference `familyBilling`):
/// Anthropic/unknown 28px patches capped at 4784, +5%; OpenAI 32px patches
/// capped at 10000, x1.2; Google a fixed 1120 tokens per image.
fn familyBilling(family: Family, frame_size: u16) struct { tokens: u32, detail: ImageDetail } {
    switch (family) {
        .google => return .{ .tokens = 1120, .detail = .default },
        .openai => {
            const side: u32 = std.math.divCeil(u32, frame_size, 32) catch unreachable;
            const patches: u32 = @min(side * side, 10_000);
            return .{ .tokens = std.math.divCeil(u32, patches * 6, 5) catch unreachable, .detail = .original };
        },
        .anthropic, .unknown => {
            const side: u32 = std.math.divCeil(u32, frame_size, 28) catch unreachable;
            const patches: u32 = @min(side * side, 4784);
            return .{ .tokens = std.math.divCeil(u32, patches * 105, 100) catch unreachable, .detail = .default };
        },
    }
}

const Ideal = struct { variant: Variant, frame_size: u16 = default_frame_size };

fn familyVariant(family: Family) Variant {
    return switch (family) {
        .anthropic => .@"11on16-bw",
        .google, .openai, .unknown => .@"8on22-bw",
    };
}

/// Eval-ideal format for a model id, or null when the line is unmeasured
/// (reference `idealShapeVariant` + `MODEL_VARIANTS`). Matching is
/// case-insensitive and ignores gateway prefixes such as `anthropic/`.
// User-provider model family detection, not hosted gateway identity.
fn idealShape(model_id: []const u8) ?Ideal {
    if (std.ascii.indexOfIgnoreCase(model_id, "claude")) |at| {
        const rest = model_id[at..];
        // Opus 4.7+ and every Fable/Mythos line read 1932px frames natively.
        if (std.ascii.indexOfIgnoreCase(rest, "fable") != null or
            std.ascii.indexOfIgnoreCase(rest, "mythos") != null or
            opusAtLeast47(rest))
        {
            return .{ .variant = .@"11on16-bw", .frame_size = high_res_anthropic_frame_size };
        }
        // Older Claude lines downscale past 1568px.
        return .{ .variant = .@"11on16-bw" };
    }
    if (std.ascii.indexOfIgnoreCase(model_id, "gemini") != null) {
        return .{ .variant = .@"8on22-bw", .frame_size = fixed_price_frame_size };
    }
    if (std.ascii.indexOfIgnoreCase(model_id, "gpt") != null or
        std.ascii.indexOfIgnoreCase(model_id, "codex") != null or
        std.ascii.indexOfIgnoreCase(model_id, "kimi") != null)
    {
        return .{ .variant = .@"8on22-bw" };
    }
    if (std.ascii.indexOfIgnoreCase(model_id, "glm") != null) return .{ .variant = .@"8on16-bw" };
    return null;
}

/// True for an Opus id whose version is >= 4.7. The version is the first
/// one or two numeric tokens (`-`/`.`/`_` separated) after `claude`, before
/// any `@` suffix, skipping date stamps: `claude-opus-4-8`, `claude-4.8-opus`,
/// `claude-opus-5`, `claude-opus-5-11` all parse; `claude-opus-4-6` does not
/// qualify.
fn opusAtLeast47(claude_rest: []const u8) bool {
    if (std.ascii.indexOfIgnoreCase(claude_rest, "opus") == null) return false;
    const end = std.mem.indexOfScalar(u8, claude_rest, '@') orelse claude_rest.len;
    var tokens = std.mem.tokenizeAny(u8, claude_rest[0..end], "-._/: ");
    var version: [2]u32 = .{ 0, 0 };
    var found: usize = 0;
    while (tokens.next()) |token| {
        if (found == 2) break;
        if (token.len >= 6) continue; // date stamp such as 20250929
        const value = std.fmt.parseUnsigned(u32, token, 10) catch continue;
        version[found] = value;
        found += 1;
    }
    return version[0] > 4 or (version[0] == 4 and version[1] >= 7);
}

/// Frame shape for a reader: the model id picks its line's eval-winning
/// variant and frame size (a Claude served through any gateway keeps its own
/// shape); unmeasured or empty ids fall back to the family winner at 1568px.
/// Billing always follows `family`, the API actually carrying the request.
pub fn resolveShape(model_id: []const u8, family: Family) Shape {
    const ideal = idealShape(model_id) orelse Ideal{ .variant = familyVariant(family) };
    return Shape.init(ideal.variant, family, ideal.frame_size);
}

pub const Geometry = struct {
    cols: usize,
    rows: usize,
    /// Cells per frame (`cols * rows`).
    capacity: usize,
};

pub fn geometry(shape: Shape) Geometry {
    const cols = shape.frame_size / shape.cell_width;
    const rows = shape.frame_size / shape.cell_height;
    return .{ .cols = cols, .rows = rows, .capacity = @as(usize, cols) * rows };
}

/// Walks normalized text cell by cell the way the renderer places it: one
/// cell per code point, two for a Unifont wide glyph, and a wide glyph that
/// would straddle the right edge moves to the next row, leaving a blank pad
/// cell (reference `paginateCells`, native `place_cell`).
const Placer = struct {
    cols: usize,
    /// Next free cell.
    cell: usize = 0,

    /// First cell and width of the next code point, without committing it.
    fn peek(p: Placer, cp: u21) struct { at: usize, cells: usize } {
        const w: usize = normalize_mod.cells(cp);
        var at = p.cell;
        if (w == 2 and p.cols >= 2 and at % p.cols == p.cols - 1) at += 1;
        return .{ .at = at, .cells = w };
    }
};

/// Split normalized text into pages of at most `capacity` cells, hard-wrapped
/// by cell (no word wrap). A wide glyph counts two cells and never splits
/// across rows or pages. Pages are contiguous slices of `normalized`; only the
/// outer slice is allocated and owned by the caller. Empty input yields no
/// pages.
pub fn paginate(alloc: Allocator, normalized: []const u8, shape: Shape) Allocator.Error![][]const u8 {
    const geo = geometry(shape);
    var pages: std.ArrayList([]const u8) = .empty;
    errdefer pages.deinit(alloc);
    if (geo.capacity == 0) return pages.toOwnedSlice(alloc);
    var start: usize = 0;
    var placer: Placer = .{ .cols = geo.cols };
    var i: usize = 0;
    while (i < normalized.len) {
        const decoded = normalize_mod.decodeAt(normalized, i);
        var slot = placer.peek(decoded.cp);
        if (i > start and slot.at + slot.cells > geo.capacity) {
            try pages.append(alloc, normalized[start..i]);
            start = i;
            placer.cell = 0;
            slot = placer.peek(decoded.cp);
        }
        placer.cell = slot.at + slot.cells;
        i += decoded.len;
    }
    if (i > start) try pages.append(alloc, normalized[start..]);
    return pages.toOwnedSlice(alloc);
}

pub const hq_edge_frames: usize = 3;

pub const ArchivePage = struct {
    text: []const u8,
    shape: Shape,
    low_quality: bool = false,
};

pub fn denseCompanion(high: Shape) Shape {
    var low = Shape.init(.@"8on16-bw", high.family, high.frame_size);
    // Cell pitch changes capacity, not pixel dimensions or image billing.
    low.frame_token_estimate = high.frame_token_estimate;
    low.image_detail = high.image_detail;
    return low;
}

/// Owns only the page array; text borrows `normalized`. Foveate only when HQ
/// exceeds the budget. Unlike omp's pinned middle head, keep one contiguous
/// newest suffix so our oldest-prefix summary remains the sole overflow path.
pub fn planArchive(alloc: Allocator, normalized: []const u8, high: Shape, budget: usize) ![]ArchivePage {
    if (budget == 0) return alloc.alloc(ArchivePage, 0);
    const high_pages = try paginate(alloc, normalized, high);
    defer mem_utils.free(alloc, high_pages);
    const low = denseCompanion(high);
    if (high_pages.len <= budget or high.variant == low.variant) {
        const kept = high_pages[high_pages.len - @min(budget, high_pages.len) ..];
        const result = try alloc.alloc(ArchivePage, kept.len);
        for (result, kept) |*page, text| page.* = .{ .text = text, .shape = high };
        return result;
    }
    // Small budgets shrink both edges symmetrically, leaving one dense page.
    const edges: usize = @min(hq_edge_frames, (budget - 1) / 2);
    const middle_budget = budget - 2 * edges;
    const head_end = if (edges == 0) 0 else @intFromPtr(high_pages[edges].ptr) - @intFromPtr(normalized.ptr);
    const tail_start = if (edges == 0) normalized.len else @intFromPtr(high_pages[high_pages.len - edges].ptr) - @intFromPtr(normalized.ptr);
    const low_pages = try paginate(alloc, normalized[head_end..tail_start], low);
    defer mem_utils.free(alloc, low_pages);
    const middle = low_pages[low_pages.len - @min(middle_budget, low_pages.len) ..];
    var head = high_pages[0..edges];
    var replacement_head: ?[][]const u8 = null;
    defer if (replacement_head) |pages| mem_utils.free(alloc, pages);
    if (low_pages.len > middle_budget and edges > 0) {
        const middle_start = @intFromPtr(middle[0].ptr) - @intFromPtr(normalized.ptr);
        replacement_head = try paginate(alloc, normalized[0..middle_start], high);
        const preceding = replacement_head.?;
        head = preceding[preceding.len - edges ..];
    }
    const result = try alloc.alloc(ArchivePage, head.len + middle.len + edges);
    for (head, 0..) |text, index| result[index] = .{ .text = text, .shape = high };
    for (middle, head.len..) |text, index| result[index] = .{ .text = text, .shape = low, .low_quality = true };
    for (high_pages[high_pages.len - edges ..], head.len + middle.len..) |text, index| result[index] = .{ .text = text, .shape = high };
    return result;
}

/// Render one page of normalized text as a PNG: 1-bit grayscale, black ink on
/// white, width `frame_size`, height hugging the rows the text uses. Text past
/// the frame capacity is clipped; code points without a glyph leave a blank
/// cell, U+2588 fills its whole cell. 8x13 glyphs print top-left in their
/// cell; Unifont glyphs print vertically centred on the cell pitch and
/// horizontally centred in their one- or two-cell span. The Unifont table is
/// only loaded when the page draws from it. Caller owns the returned bytes.
pub fn renderPage(alloc: Allocator, page: []const u8, shape: Shape) ![]u8 {
    if (shape.frame_size > max_frame_size) return error.InvalidFrameSize;
    const geo = geometry(shape);
    if (geo.cols == 0 or geo.rows == 0) return error.InvalidFrameSize;

    var cell_count: usize = 0;
    {
        var placer: Placer = .{ .cols = geo.cols };
        var i: usize = 0;
        while (i < page.len and placer.cell < geo.capacity) {
            const decoded = normalize_mod.decodeAt(page, i);
            i += decoded.len;
            const slot = placer.peek(decoded.cp);
            if (slot.at + slot.cells > geo.capacity) break;
            placer.cell = slot.at + slot.cells;
        }
        cell_count = placer.cell;
    }
    const used_rows = @max(std.math.divCeil(usize, cell_count, geo.cols) catch unreachable, 1);

    const width: usize = shape.frame_size;
    const height: usize = used_rows * shape.cell_height;
    const row_bytes = (width + 7) / 8;
    const stride = row_bytes + 1; // leading filter byte (0 = None)
    const raw = try alloc.alloc(u8, stride * height);
    defer mem_utils.free(alloc, raw);
    // Grayscale 1-bit: 1 = white. Filter bytes are reset below.
    @memset(raw, 0xff);
    for (0..height) |y| raw[y * stride] = 0;

    var canvas: Canvas = .{ .raw = raw, .stride = stride, .width = width };
    var fallback: ?unifont.Bitmaps = null;
    // Unifont's 16px pitch fills a 16px cell and centres on a taller one.
    const unifont_top = (shape.cell_height - unifont_height) / 2;
    var placer: Placer = .{ .cols = geo.cols };
    var i: usize = 0;
    while (i < page.len) {
        const decoded = normalize_mod.decodeAt(page, i);
        i += decoded.len;
        const slot = placer.peek(decoded.cp);
        if (slot.at + slot.cells > geo.capacity) break;
        placer.cell = slot.at + slot.cells;
        const left = (slot.at % geo.cols) * shape.cell_width;
        const top = (slot.at / geo.cols) * shape.cell_height;
        if (decoded.cp == newline_glyph) {
            canvas.fillRect(left, top, shape.cell_width, shape.cell_height);
            continue;
        }
        const glyph = normalize_mod.glyph(decoded.cp) orelse continue;
        const span = slot.cells * shape.cell_width;
        switch (glyph) {
            .fixed => |index| for (normalize_mod.glyphRows(index), 0..) |bits, r| {
                canvas.blitRow(bits, glyph_width, left, top + r);
            },
            .narrow => |index| {
                if (fallback == null) fallback = try unifont.bitmaps();
                const x = left + (span - 8) / 2;
                for (fallback.?.narrow(index), 0..) |bits, r| canvas.blitRow(bits, 8, x, top + unifont_top + r);
            },
            .wide => |index| {
                if (fallback == null) fallback = try unifont.bitmaps();
                const x = left + (span - 16) / 2;
                const rows = fallback.?.wide(index);
                for (0..unifont_height) |r| {
                    const bits = std.mem.readInt(u16, rows[r * 2 ..][0..2], .big);
                    canvas.blitRow(bits, 16, x, top + unifont_top + r);
                }
            },
        }
    }

    return encodePng(alloc, raw, @intCast(width), @intCast(height));
}

const Canvas = struct {
    raw: []u8,
    stride: usize,
    width: usize,

    fn ink(c: *Canvas, x: usize, y: usize) void {
        if (x >= c.width) return;
        c.raw[y * c.stride + 1 + x / 8] &= ~(@as(u8, 0x80) >> @intCast(x % 8));
    }

    /// Ink one glyph row of `width` pixels, MSB leftmost.
    fn blitRow(c: *Canvas, bits: u16, comptime width: u5, left: usize, y: usize) void {
        if (bits == 0) return;
        for (0..width) |b| {
            if (bits & (@as(u16, 1) << @intCast(width - 1 - b)) != 0) c.ink(left + b, y);
        }
    }

    fn fillRect(c: *Canvas, left: usize, top: usize, w: usize, h: usize) void {
        for (top..top + h) |y| for (left..left + w) |x| c.ink(x, y);
    }
};

const png_signature = "\x89PNG\r\n\x1a\n";

/// Wrap filtered scanlines (`raw`) as a 1-bit grayscale PNG with a zlib IDAT.
fn encodePng(alloc: Allocator, raw: []const u8, width: u32, height: u32) ![]u8 {
    var idat: std.Io.Writer.Allocating = try .initCapacity(alloc, raw.len / 16 + 64);
    defer mem_utils.deinitWriter(&idat);
    {
        const window = try alloc.alloc(u8, flate.max_window_len);
        defer mem_utils.free(alloc, window);
        // Compress carries ~224 KiB of match state; keep it off the stack.
        const compressor = try alloc.create(flate.Compress);
        defer alloc.destroy(compressor);
        compressor.* = try flate.Compress.init(&idat.writer, window, .zlib, .best);
        try compressor.writer.writeAll(raw);
        try compressor.finish();
    }
    const compressed = idat.written();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, png_signature.len + 3 * 12 + 13 + compressed.len);
    out.appendSliceAssumeCapacity(png_signature);

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], width, .big);
    std.mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 1; // bit depth
    ihdr[9] = 0; // color type: grayscale
    ihdr[10] = 0; // compression: deflate
    ihdr[11] = 0; // filter method
    ihdr[12] = 0; // no interlace
    appendChunk(&out, "IHDR", &ihdr);
    appendChunk(&out, "IDAT", compressed);
    appendChunk(&out, "IEND", "");
    return out.toOwnedSlice(alloc);
}

fn appendChunk(out: *std.ArrayList(u8), chunk_type: *const [4]u8, data: []const u8) void {
    var len_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_be, @intCast(data.len), .big);
    out.appendSliceAssumeCapacity(&len_be);
    out.appendSliceAssumeCapacity(chunk_type);
    out.appendSliceAssumeCapacity(data);
    var crc = std.hash.Crc32.init();
    crc.update(chunk_type);
    crc.update(data);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc.final(), .big);
    out.appendSliceAssumeCapacity(&crc_be);
}

test {
    _ = normalize_mod;
    _ = unifont;
}

const testing = std.testing;

test "snapcompact resolveShape picks model line shape and family billing" {
    const anthropic = resolveShape("", .anthropic);
    try testing.expectEqual(Variant.@"11on16-bw", anthropic.variant);
    try testing.expectEqual(@as(u16, 11), anthropic.cell_width);
    try testing.expectEqual(@as(u16, 16), anthropic.cell_height);
    try testing.expectEqual(@as(u16, 1568), anthropic.frame_size);
    try testing.expectEqual(@as(u32, 3293), anthropic.frame_token_estimate); // ceil(56^2 * 1.05)

    const unknown = resolveShape("qwen/qwen3-vl", .unknown);
    try testing.expectEqual(Variant.@"8on22-bw", unknown.variant);
    try testing.expectEqual(@as(u16, 22), unknown.cell_height);
    try testing.expectEqual(anthropic.frame_token_estimate, unknown.frame_token_estimate);

    const openai = resolveShape("gpt-5.5", .openai);
    try testing.expectEqual(Variant.@"8on22-bw", openai.variant);
    try testing.expectEqual(@as(u32, 2882), openai.frame_token_estimate); // ceil(49^2 * 1.2)
    try testing.expectEqual(ImageDetail.original, openai.image_detail);

    // A high-res Claude through an OpenAI gateway keeps its geometry and
    // 1932px frame; billing follows the gateway family.
    const via_router = resolveShape("anthropic/claude-fable-5", .openai);
    try testing.expectEqual(@as(u16, 11), via_router.cell_width);
    try testing.expectEqual(@as(u16, 1932), via_router.frame_size);
    try testing.expectEqual(@as(u32, (61 * 61 * 6 + 4) / 5), via_router.frame_token_estimate);
    const on_vertex = resolveShape("claude-fable-5@20250929", .google);
    try testing.expectEqual(@as(u16, 1932), on_vertex.frame_size);
    try testing.expectEqual(@as(u32, 1120), on_vertex.frame_token_estimate);

    for ([_][]const u8{
        "claude-opus-4-8",                "anthropic--claude-4.8-opus", "claude-opus-4-10",
        "~anthropic/claude-fable-latest", "claude-opus-5",              "CLAUDE-OPUS-5",
        "claude-opus-5-11",
    }) |id| try testing.expectEqual(@as(u16, 1932), resolveShape(id, .anthropic).frame_size);
    for ([_][]const u8{ "claude-opus-4-6", "claude-3-5-sonnet", "claude-opus-4-1-20250805" }) |id| {
        try testing.expectEqual(anthropic, resolveShape(id, .anthropic));
    }

    const fixed_price = resolveShape("gemini-3.5-flash", .google);
    try testing.expectEqual(@as(u16, 2048), fixed_price.frame_size);
    try testing.expectEqual(@as(u16, 22), fixed_price.cell_height);
    try testing.expectEqual(@as(u32, 1120), fixed_price.frame_token_estimate);

    try testing.expectEqual(Variant.@"8on22-bw", resolveShape("moonshotai/kimi-k2.6", .openai).variant);
    try testing.expectEqual(Variant.@"8on16-bw", resolveShape("z-ai/glm-4.6v", .openai).variant);
}

test "snapcompact paginate hard-wraps by cell capacity" {
    const shape = resolveShape("", .anthropic);
    const geo = geometry(shape);
    try testing.expectEqual(@as(usize, 142), geo.cols); // 1568 / 11
    try testing.expectEqual(@as(usize, 98), geo.rows); // 1568 / 16
    try testing.expectEqual(geo.cols * geo.rows, geo.capacity);

    const alloc = testing.allocator;
    const empty = try paginate(alloc, "", shape);
    defer alloc.free(empty);
    try testing.expectEqual(@as(usize, 0), empty.len);

    // Multi-byte code points count one cell each and never split.
    const unit = "ab\u{2588}é ";
    const reps = geo.capacity * 2 / 5 + 3; // two full pages plus a partial one
    const text = try alloc.alloc(u8, unit.len * reps);
    defer alloc.free(text);
    for (0..reps) |r| @memcpy(text[r * unit.len ..][0..unit.len], unit);
    const pages = try paginate(alloc, text, shape);
    defer alloc.free(pages);
    try testing.expectEqual(@as(usize, 3), pages.len);
    try testing.expectEqual(geo.capacity, try std.unicode.utf8CountCodepoints(pages[0]));
    try testing.expectEqual(geo.capacity, try std.unicode.utf8CountCodepoints(pages[1]));
    try testing.expectEqual(reps * 5 - 2 * geo.capacity, try std.unicode.utf8CountCodepoints(pages[2]));
    try testing.expectEqual(text.ptr + text.len, pages[2].ptr + pages[2].len);
}

const DecodedPng = struct {
    width: u32,
    height: u32,
    /// Filtered scanlines as stored in IDAT.
    raw: []u8,

    fn pixel(d: DecodedPng, x: usize, y: usize) bool {
        const stride = (d.width + 7) / 8 + 1;
        return d.raw[y * stride + 1 + x / 8] & (@as(u8, 0x80) >> @intCast(x % 8)) == 0;
    }
};

/// Minimal test decoder: validates signature, chunk CRCs, IHDR format, and
/// the zlib stream (including Adler-32) via std.
fn decodePngForTest(alloc: Allocator, png: []const u8) !DecodedPng {
    if (!std.mem.startsWith(u8, png, png_signature)) return error.BadSignature;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(alloc);
    var width: u32 = 0;
    var height: u32 = 0;
    var pos: usize = png_signature.len;
    var saw_end = false;
    while (pos < png.len) {
        const len = std.mem.readInt(u32, png[pos..][0..4], .big);
        const kind = png[pos + 4 ..][0..4];
        const data = png[pos + 8 ..][0..len];
        const crc = std.mem.readInt(u32, png[pos + 8 + len ..][0..4], .big);
        var hasher = std.hash.Crc32.init();
        hasher.update(kind);
        hasher.update(data);
        if (hasher.final() != crc) return error.BadCrc;
        if (std.mem.eql(u8, kind, "IHDR")) {
            width = std.mem.readInt(u32, data[0..4], .big);
            height = std.mem.readInt(u32, data[4..8], .big);
            try testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 0 }, data[8..13]);
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(alloc, data);
        } else if (std.mem.eql(u8, kind, "IEND")) {
            saw_end = true;
        }
        pos += 12 + len;
    }
    if (!saw_end) return error.MissingIend;
    var reader: std.Io.Reader = .fixed(idat.items);
    var window: [flate.max_window_len]u8 = undefined;
    var decompress: flate.Decompress = .init(&reader, .zlib, &window);
    const raw = try decompress.reader.allocRemaining(alloc, .unlimited);
    errdefer mem_utils.free(alloc, raw);
    try testing.expectEqual(@as(usize, ((width + 7) / 8 + 1) * height), raw.len);
    return .{ .width = width, .height = height, .raw = raw };
}

test "snapcompact renderPage round-trips glyph pixels through PNG" {
    const alloc = testing.allocator;
    const shape = resolveShape("", .anthropic);
    const geo = geometry(shape);

    // One row plus two cells: "A", a newline block, then filler wrapping.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try text.appendSlice(alloc, "A\u{2588}");
    for (0..geo.cols) |_| try text.append(alloc, 'x');

    const png = try renderPage(alloc, text.items, shape);
    defer alloc.free(png);
    const decoded = try decodePngForTest(alloc, png);
    defer alloc.free(decoded.raw);

    try testing.expectEqual(@as(u32, shape.frame_size), decoded.width);
    try testing.expectEqual(@as(u32, 2 * shape.cell_height), decoded.height); // hugs used rows

    // Cell 0: 'A' glyph at natural size, top-aligned, rest of the cell white.
    const a_rows = normalize_mod.glyphRows(normalize_mod.glyph('A').?.fixed);
    try testing.expectEqual(@as(u8, 0x18), a_rows[2]);
    for (0..shape.cell_height) |y| for (0..shape.cell_width) |x| {
        const expected = y < glyph_height and x < glyph_width and
            a_rows[y] & (@as(u8, 0x80) >> @intCast(x)) != 0;
        try testing.expectEqual(expected, decoded.pixel(x, y));
    };
    // Cell 1: U+2588 fills its whole cell.
    for (0..shape.cell_height) |y| for (shape.cell_width..2 * shape.cell_width) |x| {
        try testing.expect(decoded.pixel(x, y));
    };
    // Wrapped filler lands on row 1, cell 0 ('x' row 7 has ink).
    const x_rows = normalize_mod.glyphRows(normalize_mod.glyph('x').?.fixed);
    for (0..glyph_width) |x| {
        const expected = x_rows[7] & (@as(u8, 0x80) >> @intCast(x)) != 0;
        try testing.expectEqual(expected, decoded.pixel(x, shape.cell_height + 7));
    }

    // Empty page still yields a valid single-row frame.
    const blank = try renderPage(alloc, "", shape);
    defer alloc.free(blank);
    const blank_decoded = try decodePngForTest(alloc, blank);
    defer alloc.free(blank_decoded.raw);
    try testing.expectEqual(@as(u32, shape.cell_height), blank_decoded.height);
}

/// Cells `page` fills when placed from cell 0, wide glyphs and edge pads
/// included.
fn placedCells(page: []const u8, cols: usize) usize {
    var placer: Placer = .{ .cols = cols };
    var i: usize = 0;
    while (i < page.len) {
        const decoded = normalize_mod.decodeAt(page, i);
        i += decoded.len;
        const slot = placer.peek(decoded.cp);
        placer.cell = slot.at + slot.cells;
    }
    return placer.cell;
}

test "snapcompact CJK counts two cells and never splits across rows or pages" {
    const alloc = testing.allocator;
    try testing.expectEqual(@as(u2, 2), normalize_mod.cells('中'));
    try testing.expectEqual(@as(u2, 2), normalize_mod.cells('한'));
    try testing.expectEqual(@as(u2, 1), normalize_mod.cells('Ж'));
    try testing.expectEqual(@as(u2, 1), normalize_mod.cells('a'));
    try testing.expectEqual(@as(u2, 1), normalize_mod.cells(newline_glyph));
    try testing.expectEqual(@as(usize, 1 + 2 + 2 + 1), placedCells("a中文b", 142));

    // A wide glyph reaching a row's last cell moves to the next row and
    // leaves one pad cell behind: on 5 columns "ab中文" fills a, b, 中, then
    // pads cell 4 and puts 文 at cells 5 and 6.
    try testing.expectEqual(@as(usize, 7), placedCells("ab中文", 5));
    try testing.expectEqual(@as(usize, 7), placedCells("abcd中", 5));

    const shape = resolveShape("", .anthropic);
    const geo = geometry(shape);
    // Odd-width units push wide glyphs onto row edges, exercising the pad.
    const unit = "x中文";
    const reps = geo.capacity; // five cells each: several pages
    const text = try alloc.alloc(u8, unit.len * reps);
    defer alloc.free(text);
    for (0..reps) |r| @memcpy(text[r * unit.len ..][0..unit.len], unit);
    const pages = try paginate(alloc, text, shape);
    defer alloc.free(pages);
    try testing.expect(pages.len > 2);
    var total: usize = 0;
    for (pages, 0..) |page, index| {
        try testing.expect(std.unicode.utf8ValidateSlice(page));
        const used = placedCells(page, geo.cols);
        try testing.expect(used <= geo.capacity);
        // Every page but the last is full up to one pad or wide glyph.
        if (index + 1 < pages.len) try testing.expect(used + 2 > geo.capacity);
        total += page.len;
    }
    try testing.expectEqual(text.len, total);
}

test "snapcompact renderPage draws Unifont glyphs centred in their cells" {
    try test_tier.requireSlow();
    // Exercise the shipped font bytes, including cold decompression, in full.
    const alloc = testing.allocator;
    const zhong = normalize_mod.glyph('中').?.wide;
    // Cyrillic stays on 8x13; Devanagari KA is a 16px-wide Unifont glyph.
    try testing.expect(normalize_mod.glyph('Ж').? == .fixed);
    try testing.expect(normalize_mod.glyph('\u{0915}').? == .wide);
    const alef = normalize_mod.glyph('\u{0627}').?.narrow; // Arabic ALEF
    const tables = try unifont.bitmaps();
    // Unifont 18.0.01 U+4E2D row 4 is the box top, 0x3FF8.
    try testing.expectEqual(@as(u8, 0x3f), tables.wide(zhong)[8]);
    try testing.expectEqual(@as(u8, 0xf8), tables.wide(zhong)[9]);
    // U+0627 row 5 is the stem, 0x08.
    try testing.expectEqual(@as(u8, 0x08), tables.narrow(alef)[5]);

    for ([_]Shape{ resolveShape("", .anthropic), resolveShape("gpt-5.5", .openai) }) |shape| {
        const png = try renderPage(alloc, "中\u{0627}", shape);
        defer alloc.free(png);
        const decoded = try decodePngForTest(alloc, png);
        defer alloc.free(decoded.raw);
        try testing.expectEqual(@as(u32, shape.cell_height), decoded.height);
        const top = (shape.cell_height - 16) / 2;
        // 中 spans cells 0..1, centred horizontally.
        const zhong_left = (2 * shape.cell_width - 16) / 2;
        const rows = tables.wide(zhong);
        for (0..16) |r| {
            const bits = std.mem.readInt(u16, rows[r * 2 ..][0..2], .big);
            for (0..16) |b| {
                const expected = bits & (@as(u16, 0x8000) >> @intCast(b)) != 0;
                try testing.expectEqual(expected, decoded.pixel(zhong_left + b, top + r));
            }
        }
        // ALEF sits in cell 2, centred in one cell.
        const alef_left = 2 * shape.cell_width + (shape.cell_width - 8) / 2;
        for (tables.narrow(alef), 0..) |bits, r| for (0..8) |b| {
            const expected = bits & (@as(u8, 0x80) >> @intCast(b)) != 0;
            try testing.expectEqual(expected, decoded.pixel(alef_left + b, top + r));
        };
    }
}

test "snapcompact foveates only over budget and preserves three HQ edge pages" {
    const alloc = testing.allocator;
    const high = Shape.init(.@"8on22-bw", .openai, 88);
    const text = try alloc.alloc(u8, geometry(high).capacity * 10);
    defer alloc.free(text);
    @memset(text, 'x');
    const fits = try planArchive(alloc, text, high, 10);
    defer alloc.free(fits);
    try testing.expectEqual(@as(usize, 10), fits.len);
    for (fits) |page| try testing.expect(!page.low_quality);
    const mixed = try planArchive(alloc, text, high, 9);
    defer alloc.free(mixed);
    try testing.expectEqual(@as(usize, 9), mixed.len);
    for (mixed, 0..) |page, index| {
        const dense = index >= 3 and index < mixed.len - 3;
        try testing.expectEqual(dense, page.low_quality);
        try testing.expectEqual(if (dense) Variant.@"8on16-bw" else high.variant, page.shape.variant);
        try testing.expectEqual(high.frame_size, page.shape.frame_size);
        try testing.expectEqual(high.frame_token_estimate, page.shape.frame_token_estimate);
        try testing.expect(placedCells(page.text, geometry(page.shape).cols) <= geometry(page.shape).capacity);
        if (index > 0) try testing.expectEqual(@intFromPtr(mixed[index - 1].text.ptr) + mixed[index - 1].text.len, @intFromPtr(page.text.ptr));
    }
    try testing.expectEqual(@intFromPtr(text.ptr) + text.len, @intFromPtr(mixed[mixed.len - 1].text.ptr) + mixed[mixed.len - 1].text.len);
}
