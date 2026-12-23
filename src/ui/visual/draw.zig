//! Drawing primitives shared by the inline visual card and the viewer:
//! palette roles, clipped line building, wrapping, side-by-side merging,
//! Scene IR field access, and dot-matrix grids (Braille 2×4, quadrant 2×2).
//! Every distinction is carried by a glyph or word, so the neutral palette
//! emits no escape sequences and loses nothing but color. Scene text is
//! sanitized before it reaches a line: control bytes (including ESC and C1)
//! become spaces, so scene data can never inject terminal sequences.
const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const line_break = @import("../../core/shared/line_break.zig");
const shared_theme = @import("../../core/shared/theme.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Error = Allocator.Error;

/// Prose wraps at this many cells (`readable_measure_cells`).
pub const readable_measure_cells: usize = 100;

/// Every style slot empty: renderers emit text, spacing, and glyphs only.
pub const neutral_theme: shared_theme.Theme = blk: {
    @setEvalBranchQuota(10_000);
    var theme = shared_theme.reirin_dark;
    for (@typeInfo(shared_theme.Theme).@"struct".fields) |f| {
        if (f.type == []const u8) @field(theme, f.name) = "";
    }
    for (@typeInfo(shared_theme.SyntaxPalette).@"struct".fields) |f| {
        if (f.type == []const u8) @field(theme.syntax, f.name) = "";
    }
    theme.name = "neutral";
    break :blk theme;
};

/// Three text tones plus the one accent, resolved from theme slots the same
/// way `shared_theme.roleStyle` does. With color support off every role is
/// empty.
pub const Palette = struct {
    primary: []const u8 = "",
    title: []const u8 = "",
    secondary: []const u8 = "",
    label: []const u8 = "",
    tertiary: []const u8 = "",
    accent: []const u8 = "",
    border: []const u8 = "",
    added: []const u8 = "",
    removed: []const u8 = "",
    /// Search matches: underlined while color is on; neutral output
    /// carries no escapes, so the filter banner names the match instead.
    mark: []const u8 = "",
    mark_close: []const u8 = "",

    pub fn init(theme: shared_theme.Theme) Palette {
        const t = if (shared_theme.colorEnabled()) theme else neutral_theme;
        return .{
            .primary = t.hint_style,
            .title = t.subtitle_style,
            .secondary = t.system_notice_text_style,
            .label = t.system_notice_label_style,
            .tertiary = t.dim_style,
            .accent = t.approval_button_active_style,
            .border = t.divider_style,
            .added = t.diff_added_marker_fallback,
            .removed = t.diff_removed_marker_fallback,
            .mark = if (t.dim_style.len > 0) "\x1b[4m" else "",
            .mark_close = if (t.dim_style.len > 0) "\x1b[24m" else "",
        };
    }

    /// Maps a Scene IR `SemanticRole` to a tone. State and series roles
    /// share the secondary tone; glyphs and words carry their meaning.
    pub fn tone(self: Palette, role: ?[]const u8) []const u8 {
        const r = role orelse return self.secondary;
        if (std.mem.eql(u8, r, "primary")) return self.primary;
        if (std.mem.eql(u8, r, "accent")) return self.accent;
        if (std.mem.eql(u8, r, "muted")) return self.tertiary;
        return self.secondary;
    }
};

/// The glyph that tells state roles apart without color.
pub fn toneGlyph(role: ?[]const u8) []const u8 {
    const r = role orelse return "•";
    if (std.mem.eql(u8, r, "good")) return "✓";
    if (std.mem.eql(u8, r, "warn")) return "!";
    if (std.mem.eql(u8, r, "bad")) return "✗";
    return "•";
}

fn needsSanitize(text: []const u8) bool {
    for (text, 0..) |byte, i| {
        if (byte < 0x20 or byte == 0x7f) return true;
        if (byte == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f) return true;
    }
    return false;
}

/// Replaces C0 controls, DEL, and C1 controls with spaces.
pub fn sanitize(a: Allocator, text: []const u8) Error![]const u8 {
    if (!needsSanitize(text)) return text;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, text.len);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const byte = text[i];
        if (byte < 0x20 or byte == 0x7f) {
            out.appendAssumeCapacity(' ');
        } else if (byte == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f) {
            out.appendAssumeCapacity(' ');
            i += 1;
        } else out.appendAssumeCapacity(byte);
    }
    return out.items;
}

/// One output row clipped to `max` cells. Bytes live in the arena `a`.
pub const Line = struct {
    a: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    cells: usize = 0,
    max: usize,

    pub fn init(a: Allocator, max: usize) Line {
        return .{ .a = a, .max = max };
    }

    pub fn room(self: *const Line) usize {
        return self.max -| self.cells;
    }

    /// Appends `text` in `style`, clipped at the right edge without
    /// splitting a wide grapheme.
    pub fn put(self: *Line, style: []const u8, text: []const u8) Error!void {
        const clean = try sanitize(self.a, text);
        const clipped = display_width.prefixByWidth(clean, self.room());
        if (clipped.len == 0) return;
        try self.raw(style, clipped, display_width.visibleWidth(clipped));
    }

    /// Like `put`, but ends with `…` when the text does not fit.
    pub fn putEllipsis(self: *Line, style: []const u8, text: []const u8) Error!void {
        const clean = try sanitize(self.a, text);
        const r = self.room();
        if (display_width.visibleWidth(clean) <= r) return self.put(style, clean);
        if (r == 0) return;
        const head = display_width.prefixByWidth(clean, r - 1);
        try self.raw(style, head, display_width.visibleWidth(head));
        try self.raw(style, "…", 1);
    }

    pub fn putFmt(self: *Line, style: []const u8, comptime fmt: []const u8, args: anytype) Error!void {
        try self.put(style, try std.fmt.allocPrint(self.a, fmt, args));
    }

    fn raw(self: *Line, style: []const u8, bytes: []const u8, cells: usize) Error!void {
        try self.rawWith(style, if (style.len > 0) shared_theme.closingFor(style) else "", bytes, cells);
    }

    fn rawWith(self: *Line, open: []const u8, close: []const u8, bytes: []const u8, cells: usize) Error!void {
        try self.bytes.appendSlice(self.a, open);
        try self.bytes.appendSlice(self.a, bytes);
        try self.bytes.appendSlice(self.a, close);
        self.cells += cells;
    }

    /// Appends `text` between an explicit open and close sequence.
    pub fn putStyled(self: *Line, open: []const u8, close: []const u8, text: []const u8) Error!void {
        const clean = try sanitize(self.a, text);
        const clipped = display_width.prefixByWidth(clean, self.room());
        if (clipped.len == 0) return;
        try self.rawWith(open, close, clipped, display_width.visibleWidth(clipped));
    }

    /// Appends already-styled bytes from another line, clipped to the room left.
    pub fn putLine(self: *Line, other: []const u8) Error!void {
        const clipped = display_width.prefixByWidthIgnoringAnsi(other, self.room());
        try self.bytes.appendSlice(self.a, clipped);
        self.cells += display_width.visibleWidthIgnoringAnsi(clipped);
    }

    pub fn pad(self: *Line, n: usize) Error!void {
        const count = @min(n, self.room());
        try self.bytes.appendNTimes(self.a, ' ', count);
        self.cells += count;
    }

    pub fn padTo(self: *Line, col: usize) Error!void {
        if (col > self.cells) try self.pad(col - self.cells);
    }

    pub fn slice(self: *const Line) []const u8 {
        return self.bytes.items;
    }
};

pub const Rect = struct { line: usize, col: usize, rows: usize, cols: usize };

/// Rendered rows plus the row of the focused element and the reserved
/// raster rectangle, both relative to these rows.
pub const Lines = struct {
    items: std.ArrayList([]const u8) = .empty,
    focus: ?usize = null,
    raster: ?Rect = null,

    pub fn len(self: *const Lines) usize {
        return self.items.items.len;
    }

    pub fn push(self: *Lines, a: Allocator, line: []const u8) Error!void {
        try self.items.append(a, line);
    }

    pub fn pushLine(self: *Lines, a: Allocator, line: *const Line) Error!void {
        try self.items.append(a, line.slice());
    }

    pub fn blank(self: *Lines, a: Allocator) Error!void {
        try self.items.append(a, "");
    }

    /// The next pushed row holds the focused element.
    pub fn markFocus(self: *Lines) void {
        self.focus = self.items.items.len;
    }

    pub fn append(self: *Lines, a: Allocator, other: Lines) Error!void {
        const offset = self.items.items.len;
        if (self.focus == null) {
            if (other.focus) |f| self.focus = offset + f;
        }
        if (self.raster == null) {
            if (other.raster) |r| self.raster = .{ .line = offset + r.line, .col = r.col, .rows = r.rows, .cols = r.cols };
        }
        try self.items.appendSlice(a, other.items.items);
    }
};

/// Places `parts` side by side, each padded to its width with `gap` cells
/// between columns. Rows end at their last non-empty cell.
pub fn mergeColumns(a: Allocator, parts: []const Lines, widths: []const usize, gap: usize) Error!Lines {
    var out: Lines = .{};
    var height: usize = 0;
    for (parts) |part| height = @max(height, part.len());
    for (0..height) |row| {
        var buf: std.ArrayList(u8) = .empty;
        var end: usize = 0;
        for (parts, widths, 0..) |part, width, i| {
            const cell = if (row < part.len()) part.items.items[row] else "";
            try buf.appendSlice(a, cell);
            if (cell.len > 0) end = buf.items.len;
            if (i + 1 < parts.len) {
                const used = display_width.visibleWidthIgnoringAnsi(cell);
                try buf.appendNTimes(a, ' ', (width -| used) + gap);
            }
        }
        try out.push(a, buf.items[0..end]);
    }
    var col: usize = 0;
    for (parts, widths) |part, width| {
        if (out.focus == null) out.focus = part.focus;
        if (out.raster == null) {
            if (part.raster) |r| out.raster = .{ .line = r.line, .col = col + r.col, .rows = r.rows, .cols = r.cols };
        }
        col += width + gap;
    }
    return out;
}

/// Splits `text` into rows of at most `width` cells with the shared
/// line-break rules (kinsoku included).
pub fn wrap(a: Allocator, text: []const u8, width: usize) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (width == 0) return out.items;
    const clean = try sanitizeKeepNewlines(a, text);
    var rest = clean;
    while (rest.len > 0) {
        const f = line_break.fit(rest, width);
        if (f.end == 0 and f.next == 0) {
            const unit = display_width.displayUnitAt(rest, 0);
            const take = @max(unit.byte_len, 1);
            try out.append(a, rest[0..take]);
            rest = rest[take..];
            continue;
        }
        try out.append(a, rest[0..f.end]);
        rest = rest[@max(f.next, 1)..];
    }
    return out.items;
}

/// Like `sanitize`, but keeps `\n` so wrapping can honor paragraph breaks.
fn sanitizeKeepNewlines(a: Allocator, text: []const u8) Error![]const u8 {
    if (!needsSanitize(text)) return text;
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    while (std.mem.findScalarPos(u8, text, start, '\n')) |nl| {
        try out.appendSlice(a, try sanitize(a, text[start..nl]));
        try out.append(a, '\n');
        start = nl + 1;
    }
    try out.appendSlice(a, try sanitize(a, text[start..]));
    return out.items;
}

/// Pads or clips `text` (already sanitized) to exactly `width` cells.
pub fn aligned(a: Allocator, text: []const u8, width: usize, alignment: Align) Error![]const u8 {
    var w = display_width.visibleWidth(text);
    var body = text;
    if (w > width) {
        if (width == 0) return "";
        const head = display_width.prefixByWidth(text, width - 1);
        body = try std.mem.concat(a, u8, &.{ head, "…" });
        w = display_width.visibleWidth(head) + 1;
    }
    const slack = width -| w;
    const left = switch (alignment) {
        .left => 0,
        .right => slack,
        .center => slack / 2,
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendNTimes(a, ' ', left);
    try out.appendSlice(a, body);
    try out.appendNTimes(a, ' ', slack - left);
    return out.items;
}

/// `glyph` repeated `n` times, for rules, tracks, and bars.
pub fn repeat(a: Allocator, glyph: []const u8, n: usize) Error![]const u8 {
    const out = try a.alloc(u8, glyph.len * n);
    for (0..n) |i| @memcpy(out[i * glyph.len ..][0..glyph.len], glyph);
    return out;
}

pub const Align = enum { left, right, center };

pub fn parseAlign(text: ?[]const u8) Align {
    const t = text orelse return .left;
    if (std.mem.eql(u8, t, "right")) return .right;
    if (std.mem.eql(u8, t, "center")) return .center;
    return .left;
}

// --- Scene IR field access ---

pub fn field(v: Value, key: []const u8) ?Value {
    return switch (v) {
        .object => |o| o.get(key),
        else => null,
    };
}

pub fn str(v: Value, key: []const u8) ?[]const u8 {
    const f = field(v, key) orelse return null;
    return switch (f) {
        .string => |s| s,
        else => null,
    };
}

pub fn toF64(v: Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}

pub fn num(v: Value, key: []const u8) ?f64 {
    return toF64(field(v, key) orelse return null);
}

pub fn boolean(v: Value, key: []const u8) ?bool {
    const f = field(v, key) orelse return null;
    return switch (f) {
        .bool => |b| b,
        else => null,
    };
}

pub fn items(v: Value, key: []const u8) []const Value {
    const f = field(v, key) orelse return &.{};
    return switch (f) {
        .array => |arr| arr.items,
        else => &.{},
    };
}

/// Display text for a scalar; objects and arrays render as compact JSON.
pub fn valueText(a: Allocator, v: Value) Error![]const u8 {
    return switch (v) {
        .null => "",
        .bool => |b| if (b) "true" else "false",
        .integer => |i| try std.fmt.allocPrint(a, "{d}", .{i}),
        .float => |f| try fmtNum(a, f),
        .number_string => |s| s,
        .string => |s| s,
        .array, .object => try std.json.Stringify.valueAlloc(a, v, .{}),
    };
}

/// Integers print exactly; other values keep at most three decimals.
pub fn fmtNum(a: Allocator, f: f64) Error![]const u8 {
    if (!std.math.isFinite(f)) return if (std.math.isNan(f)) "NaN" else if (f > 0) "∞" else "-∞";
    if (@abs(f) < 1e15 and f == @round(f)) return std.fmt.allocPrint(a, "{d}", .{@as(i64, @intFromFloat(f))});
    const text = try std.fmt.allocPrint(a, "{d:.3}", .{f});
    var end = text.len;
    while (end > 0 and text[end - 1] == '0') end -= 1;
    if (end > 0 and text[end - 1] == '.') end -= 1;
    return text[0..end];
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

// --- dot-matrix grids ---

pub const DotKind = enum { braille, quadrant };

const braille_bits = [4][2]u8{ .{ 0x01, 0x08 }, .{ 0x02, 0x10 }, .{ 0x04, 0x20 }, .{ 0x40, 0x80 } };
const quadrant_bits = [2][2]u8{ .{ 1, 2 }, .{ 4, 8 } };
const quadrant_glyphs = [16]u21{ ' ', '▘', '▝', '▀', '▖', '▌', '▞', '▛', '▗', '▚', '▐', '▜', '▄', '▙', '▟', '█' };

/// Sub-cell dots: Braille packs 2×4 dots per cell, quadrant blocks 2×2.
pub const DotGrid = struct {
    kind: DotKind,
    cols: usize,
    rows: usize,
    cells: []u8,

    pub fn init(a: Allocator, kind: DotKind, cols: usize, rows: usize) Error!DotGrid {
        const cells = try a.alloc(u8, cols * rows);
        @memset(cells, 0);
        return .{ .kind = kind, .cols = cols, .rows = rows, .cells = cells };
    }

    fn cellHeight(self: *const DotGrid) usize {
        return if (self.kind == .braille) 4 else 2;
    }

    pub fn dotWidth(self: *const DotGrid) usize {
        return self.cols * 2;
    }

    pub fn dotHeight(self: *const DotGrid) usize {
        return self.rows * self.cellHeight();
    }

    fn bit(self: *const DotGrid, x: usize, y: usize) u8 {
        const ch = self.cellHeight();
        return if (self.kind == .braille) braille_bits[y % ch][x % 2] else quadrant_bits[y % ch][x % 2];
    }

    pub fn set(self: *DotGrid, x: isize, y: isize) void {
        if (x < 0 or y < 0) return;
        const ux: usize = @intCast(x);
        const uy: usize = @intCast(y);
        if (ux >= self.dotWidth() or uy >= self.dotHeight()) return;
        self.cells[(uy / self.cellHeight()) * self.cols + ux / 2] |= self.bit(ux, uy);
    }

    pub fn get(self: *const DotGrid, x: usize, y: usize) bool {
        if (x >= self.dotWidth() or y >= self.dotHeight()) return false;
        return self.cells[(y / self.cellHeight()) * self.cols + x / 2] & self.bit(x, y) != 0;
    }

    pub fn line(self: *DotGrid, x0: isize, y0: isize, x1: isize, y1: isize) void {
        var x = x0;
        var y = y0;
        const dx: isize = @intCast(@abs(x1 - x0));
        const dy: isize = -@as(isize, @intCast(@abs(y1 - y0)));
        const sx: isize = if (x0 < x1) 1 else -1;
        const sy: isize = if (y0 < y1) 1 else -1;
        var err = dx + dy;
        var guard: usize = 0;
        while (guard < 1 << 16) : (guard += 1) {
            self.set(x, y);
            if (x == x1 and y == y1) break;
            const e2 = 2 * err;
            if (e2 >= dy) {
                err += dy;
                x += sx;
            }
            if (e2 <= dx) {
                err += dx;
                y += sy;
            }
        }
    }

    pub fn fillRect(self: *DotGrid, x0: isize, y0: isize, x1: isize, y1: isize) void {
        var y = @max(@min(y0, y1), 0);
        const y_end = @min(@max(y0, y1), @as(isize, @intCast(self.dotHeight())));
        while (y <= y_end) : (y += 1) self.line(@min(x0, x1), y, @max(x0, x1), y);
    }

    pub fn glyph(self: *const DotGrid, col: usize, row: usize) u21 {
        const bits = self.cells[row * self.cols + col];
        if (bits == 0) return ' ';
        return switch (self.kind) {
            .braille => 0x2800 + @as(u21, bits),
            .quadrant => quadrant_glyphs[bits & 0xf],
        };
    }

    pub fn rowText(self: *const DotGrid, a: Allocator, row: usize) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (0..self.cols) |col| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(self.glyph(col, row), &buf) catch unreachable;
            try out.appendSlice(a, buf[0..n]);
        }
        return out.items;
    }
};

/// Maps a scene coordinate onto `[0, span]` dots; degenerate ranges center.
pub fn scale(v: f64, lo: f64, hi: f64, span: usize) isize {
    if (!(hi > lo) or !std.math.isFinite(v)) return @intCast(span / 2);
    const t = std.math.clamp((v - lo) / (hi - lo), 0, 1);
    return @intFromFloat(@round(t * @as(f64, @floatFromInt(span))));
}

pub const PlotKind = enum { line, area, scatter };

pub fn plot(grid: *DotGrid, xs: []const f64, ys: []const f64, x_lo: f64, x_hi: f64, y_lo: f64, y_hi: f64, kind: PlotKind) void {
    const dw = grid.dotWidth();
    const dh = grid.dotHeight();
    if (dw == 0 or dh == 0) return;
    const bottom: isize = @intCast(dh - 1);
    var prev: ?[2]isize = null;
    for (xs, ys) |x, y| {
        const px = scale(x, x_lo, x_hi, dw - 1);
        const py = bottom - scale(y, y_lo, y_hi, dh - 1);
        switch (kind) {
            .scatter => grid.set(px, py),
            .line, .area => if (prev) |p| grid.line(p[0], p[1], px, py) else grid.set(px, py),
        }
        prev = .{ px, py };
    }
    if (kind != .area) return;
    for (0..dw) |x| {
        var top: ?usize = null;
        for (0..dh) |y| {
            if (grid.get(x, y)) {
                top = y;
                break;
            }
        }
        const t = top orelse continue;
        grid.line(@intCast(x), @intCast(t), @intCast(x), bottom);
    }
}

pub const shades = [_][]const u8{ " ", "░", "▒", "▓", "█" };

/// Shade glyph for `t` in `[0, 1]`; any positive value shows at least `░`.
pub fn shade(t: f64) []const u8 {
    if (!(t > 0)) return shades[0];
    const level: usize = @intFromFloat(@ceil(std.math.clamp(t, 0, 1) * 4));
    return shades[@max(level, 1)];
}

const partial_blocks = [_][]const u8{ "", "▏", "▎", "▍", "▌", "▋", "▊", "▉" };
pub const vertical_levels = [_][]const u8{ " ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" };

/// A horizontal bar `cells` wide in eighth-block resolution.
pub fn hbar(a: Allocator, cells: f64) Error![]const u8 {
    const eighths: usize = if (cells > 0) @intFromFloat(@min(@round(cells * 8), 8 * 4096)) else 0;
    var out: std.ArrayList(u8) = .empty;
    for (0..eighths / 8) |_| try out.appendSlice(a, "█");
    try out.appendSlice(a, partial_blocks[eighths % 8]);
    return out.items;
}

test "sanitize replaces escape and C1 controls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try sanitize(arena.allocator(), "a\x1b[31mb\xc2\x9bc\td");
    try std.testing.expectEqualStrings("a [31mb c d", out);
}

test "line clips by display width without splitting wide glyphs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var line = Line.init(arena.allocator(), 5);
    try line.put("", "表示テスト");
    try std.testing.expectEqualStrings("表示", line.slice());
    try std.testing.expectEqual(@as(usize, 4), line.cells);
}

test "braille grid draws a diagonal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var grid = try DotGrid.init(arena.allocator(), .braille, 2, 1);
    grid.line(0, 3, 3, 0);
    const row = try grid.rowText(arena.allocator(), 0);
    try std.testing.expect(std.mem.find(u8, row, " ") == null);
}
