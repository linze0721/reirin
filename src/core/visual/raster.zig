//! Pure-Zig soft rasterizer for visuals the terminal cannot draw as text:
//! an RGBA framebuffer, anti-aliased 2D primitives, pixel-font text through
//! the snapcompact 8x13 font and GNU Unifont (ASCII and CJK alike), scene
//! rendering for `canvas`, `chart`, and `graph` nodes, and PNG, Sixel, and
//! Kitty graphics encoders.
//!
//! Scenes draw shapes at 2x and box-filter them down, then lay bitmap text on
//! the final pixels so glyphs stay crisp. Colors come only from semantic roles
//! resolved against a light or dark palette on the desktop paper tokens
//! (`desktop/crates/reirin-desktop/src/theme.rs`): neutral ink for nearly
//! everything, one accent for the key series, bar, or node.

const std = @import("std");
const schema = @import("schema.zig");
const normalize = @import("../snapcompact/normalize.zig");
const unifont = @import("../snapcompact/unifont.zig");
const test_tier = @import("test_tier");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const SemanticRole = schema.SemanticRole;
const flate = std.compress.flate;

pub const max_dimension = 4096;
pub const max_pixels = 8 * 1024 * 1024;
/// Graph nodes drawn; the rest are summarized in the title.
const max_graph_nodes = 400;
/// Text cell: 8x13 glyphs and 8x16 or 16x16 Unifont glyphs share a 16px row.
const cell_width = 8;
const cell_height = 16;
/// Puts the 8x13 baseline on the Unifont baseline.
const fixed_top = 2;

pub const Theme = enum {
    light,
    dark,

    pub fn parse(text: []const u8) ?Theme {
        return std.meta.stringToEnum(Theme, text);
    }
};

pub const Encoding = enum {
    png,
    sixel,
    kitty,

    pub fn parse(text: []const u8) ?Encoding {
        return std.meta.stringToEnum(Encoding, text);
    }
};

pub const Rgba = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8 = 255,

    fn hex(comptime text: []const u8) Rgba {
        comptime {
            @setEvalBranchQuota(10_000);
            std.debug.assert(text.len == 7 and text[0] == '#');
            const v = std.fmt.parseInt(u24, text[1..], 16) catch unreachable;
            return .{ .r = @truncate(v >> 16), .g = @truncate(v >> 8), .b = @truncate(v) };
        }
    }

    /// `a` at `t` = 0, `b` at `t` = 1, opaque.
    pub fn mix(a: Rgba, b: Rgba, t: f32) Rgba {
        const k = std.math.clamp(t, 0, 1);
        return .{ .r = lerp8(a.r, b.r, k), .g = lerp8(a.g, b.g, k), .b = lerp8(a.b, b.b, k) };
    }

    pub fn withAlpha(c: Rgba, a: u8) Rgba {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = a };
    }

    fn lerp8(a: u8, b: u8, t: f32) u8 {
        const x = @as(f32, @floatFromInt(a)) + (@as(f32, @floatFromInt(b)) - @as(f32, @floatFromInt(a))) * t;
        return @intFromFloat(std.math.clamp(@round(x), 0, 255));
    }
};

pub const Palette = struct {
    paper: Rgba,
    /// Cards and node fills, a step off the paper.
    surface: Rgba,
    /// Gridlines.
    grid: Rgba,
    /// Card outlines and chart baselines.
    border: Rgba,
    /// Unemphasized data marks and graph edges next to the accent.
    neutral: Rgba,
    primary: Rgba,
    secondary: Rgba,
    muted: Rgba,
    accent: Rgba,
    good: Rgba,
    warn: Rgba,
    bad: Rgba,
    /// The accent, then a neutral ink ramp.
    series: [8]Rgba,

    pub fn of(theme: Theme) *const Palette {
        return switch (theme) {
            .light => &light,
            .dark => &dark,
        };
    }

    pub fn role(p: *const Palette, r: SemanticRole) Rgba {
        return switch (r) {
            .primary => p.primary,
            .secondary => p.secondary,
            .muted => p.muted,
            .accent => p.accent,
            .good => p.good,
            .warn => p.warn,
            .bad => p.bad,
            else => p.series[@intFromEnum(r) - @intFromEnum(SemanticRole.series_0)],
        };
    }

    const light: Palette = .{
        .paper = .hex("#FAF9F5"),
        .surface = .hex("#FFFFFF"),
        .grid = .hex("#E6E4DC"),
        .border = .hex("#DEDCD4"),
        .neutral = .hex("#B4B2AA"),
        .primary = .hex("#181818"),
        .secondary = .hex("#6A6A6A"),
        .muted = .hex("#8E8D89"),
        .accent = .hex("#A85236"),
        .good = .hex("#4B7547"),
        .warn = .hex("#8F5C0E"),
        .bad = .hex("#B23A2E"),
        .series = .{ .hex("#A85236"), .hex("#3A3A3A"), .hex("#7A7A7A"), .hex("#A8A8A8"), .hex("#5A5A5A"), .hex("#8E8E8E"), .hex("#262626"), .hex("#B8B8B8") },
    };

    const dark: Palette = .{
        .paper = .hex("#1F1E1D"),
        .surface = .hex("#2A2927"),
        .grid = .hex("#34332F"),
        .border = .hex("#3D3C38"),
        .neutral = .hex("#65645F"),
        .primary = .hex("#F5F4ED"),
        .secondary = .hex("#9C9A92"),
        .muted = .hex("#7A7872"),
        .accent = .hex("#DC8163"),
        .good = .hex("#8DB383"),
        .warn = .hex("#D8A24A"),
        .bad = .hex("#E17D71"),
        .series = .{ .hex("#DC8163"), .hex("#D6D6D6"), .hex("#9A9A9A"), .hex("#6E6E6E"), .hex("#BDBDBD"), .hex("#848484"), .hex("#F5F4ED"), .hex("#5E5E5E") },
    };
};

pub const Error = error{ OutOfMemory, InvalidDimensions, CorruptFontData };

pub const Align = enum { left, center, right };

pub const Framebuffer = struct {
    width: u32,
    height: u32,
    /// Row-major RGBA, 4 bytes per pixel.
    pixels: []u8,
    /// Integer text magnification for crisp bitmap glyphs.
    text_scale: u32 = 1,

    pub fn init(alloc: Allocator, width: u32, height: u32) Error!Framebuffer {
        if (width == 0 or height == 0 or width > max_dimension or height > max_dimension) return error.InvalidDimensions;
        if (@as(u64, width) * height > max_pixels) return error.InvalidDimensions;
        const pixels = try alloc.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, 0);
        return .{ .width = width, .height = height, .pixels = pixels, .text_scale = if (@min(width, height) >= 900) 2 else 1 };
    }

    pub fn deinit(fb: *Framebuffer, alloc: Allocator) void {
        alloc.free(fb.pixels);
        fb.* = undefined;
    }

    pub fn clear(fb: *Framebuffer, color: Rgba) void {
        const px = [4]u8{ color.r, color.g, color.b, color.a };
        var i: usize = 0;
        while (i < fb.pixels.len) : (i += 4) fb.pixels[i..][0..4].* = px;
    }

    pub fn pixel(fb: *const Framebuffer, x: u32, y: u32) Rgba {
        const p = fb.pixels[(@as(usize, y) * fb.width + x) * 4 ..][0..4];
        return .{ .r = p[0], .g = p[1], .b = p[2], .a = p[3] };
    }

    /// Source-over blend of `color` scaled by `coverage` (0..1).
    pub fn blendPixel(fb: *Framebuffer, x: i32, y: i32, color: Rgba, coverage: f32) void {
        if (x < 0 or y < 0 or x >= fb.width or y >= fb.height) return;
        const a = std.math.clamp(coverage, 0, 1) * @as(f32, @floatFromInt(color.a)) / 255.0;
        if (a <= 0) return;
        const p = fb.pixels[(@as(usize, @intCast(y)) * fb.width + @as(usize, @intCast(x))) * 4 ..][0..4];
        if (a >= 1) {
            p.* = .{ color.r, color.g, color.b, 255 };
            return;
        }
        const src = [3]u8{ color.r, color.g, color.b };
        const dst_a = @as(f32, @floatFromInt(p[3])) / 255.0;
        const out_a = a + dst_a * (1 - a);
        for (0..3) |c| {
            const s = @as(f32, @floatFromInt(src[c]));
            const d = @as(f32, @floatFromInt(p[c]));
            p[c] = @intFromFloat(std.math.clamp(@round((s * a + d * dst_a * (1 - a)) / out_a), 0, 255));
        }
        p[3] = @intFromFloat(std.math.clamp(@round(out_a * 255), 0, 255));
    }

    pub fn fillRect(fb: *Framebuffer, x: i32, y: i32, w: i32, h: i32, color: Rgba) void {
        const x0 = @max(x, 0);
        const y0 = @max(y, 0);
        const x1 = @min(x +| w, @as(i32, @intCast(fb.width)));
        const y1 = @min(y +| h, @as(i32, @intCast(fb.height)));
        var yy = y0;
        while (yy < y1) : (yy += 1) {
            var xx = x0;
            while (xx < x1) : (xx += 1) fb.blendPixel(xx, yy, color, 1);
        }
    }

    pub fn strokeRect(fb: *Framebuffer, x: i32, y: i32, w: i32, h: i32, thickness: i32, color: Rgba) void {
        const t = @max(1, @min(thickness, @divTrunc(@min(w, h) + 1, 2)));
        fb.fillRect(x, y, w, t, color);
        fb.fillRect(x, y + h - t, w, t, color);
        fb.fillRect(x, y + t, t, h - 2 * t, color);
        fb.fillRect(x + w - t, y + t, t, h - 2 * t, color);
    }

    /// One-pixel anti-aliased line (Xiaolin Wu).
    pub fn drawLine(fb: *Framebuffer, ax: f32, ay: f32, bx: f32, by: f32, color: Rgba) void {
        var x0 = ax;
        var y0 = ay;
        var x1 = bx;
        var y1 = by;
        const steep = @abs(y1 - y0) > @abs(x1 - x0);
        if (steep) {
            std.mem.swap(f32, &x0, &y0);
            std.mem.swap(f32, &x1, &y1);
        }
        if (x0 > x1) {
            std.mem.swap(f32, &x0, &x1);
            std.mem.swap(f32, &y0, &y1);
        }
        const dx = x1 - x0;
        const gradient = if (dx == 0) 1 else (y1 - y0) / dx;
        const xs = @round(x0);
        const xe = @round(x1);
        if (xe - xs > 2 * max_dimension) return;
        var y = y0 + gradient * (xs - x0);
        var x = xs;
        while (x <= xe) : (x += 1) {
            const fy = @floor(y);
            const frac = y - fy;
            const ix: i32 = @intFromFloat(std.math.clamp(x, -1, max_dimension + 1));
            const iy: i32 = @intFromFloat(std.math.clamp(fy, -2, max_dimension + 1));
            if (steep) {
                fb.blendPixel(iy, ix, color, 1 - frac);
                fb.blendPixel(iy + 1, ix, color, frac);
            } else {
                fb.blendPixel(ix, iy, color, 1 - frac);
                fb.blendPixel(ix, iy + 1, color, frac);
            }
            y += gradient;
        }
    }

    /// Anti-aliased line of `width` px with round caps. Pixel centers sit at
    /// +0.5, so a 1 px line on `y` = 3.5 fills row 3 alone.
    pub fn drawThickLine(fb: *Framebuffer, ax: f32, ay: f32, bx: f32, by: f32, width: f32, color: Rgba) void {
        // Wu puts pixel centers on integers.
        if (width <= 1.25) return fb.drawLine(ax - 0.5, ay - 0.5, bx - 0.5, by - 0.5, color);
        const half = width / 2;
        const bounds = fb.clip(@min(ax, bx) - half - 1, @min(ay, by) - half - 1, @max(ax, bx) + half + 1, @max(ay, by) + half + 1) orelse return;
        const dx = bx - ax;
        const dy = by - ay;
        const len2 = dx * dx + dy * dy;
        var y = bounds.y0;
        while (y <= bounds.y1) : (y += 1) {
            var x = bounds.x0;
            while (x <= bounds.x1) : (x += 1) {
                const px = @as(f32, @floatFromInt(x)) + 0.5 - ax;
                const py = @as(f32, @floatFromInt(y)) + 0.5 - ay;
                const t = if (len2 == 0) 0 else std.math.clamp((px * dx + py * dy) / len2, 0, 1);
                const ex = px - t * dx;
                const ey = py - t * dy;
                fb.blendPixel(x, y, color, half + 0.5 - @sqrt(ex * ex + ey * ey));
            }
        }
    }

    /// Dashed line of `width` px: `dash` px on, `dash` px off.
    pub fn drawDashedLine(fb: *Framebuffer, ax: f32, ay: f32, bx: f32, by: f32, width: f32, dash: f32, color: Rgba) void {
        fb.drawDashedPolyline(&.{ .{ ax, ay }, .{ bx, by } }, width, dash, color);
    }

    /// Dashed polyline whose on/off pattern runs on across vertices.
    pub fn drawDashedPolyline(fb: *Framebuffer, points: []const [2]f32, width: f32, dash: f32, color: Rgba) void {
        if (points.len < 2 or !(dash > 0)) return;
        var on = true;
        var left = dash;
        for (points[0 .. points.len - 1], points[1..]) |a, b| {
            const len = distance(b[0] - a[0], b[1] - a[1]);
            if (len == 0) continue;
            const ux = (b[0] - a[0]) / len;
            const uy = (b[1] - a[1]) / len;
            var d: f32 = 0;
            while (d < len) {
                const step = @min(left, len - d);
                if (on) fb.drawThickLine(a[0] + ux * d, a[1] + uy * d, a[0] + ux * (d + step), a[1] + uy * (d + step), width, color);
                d += step;
                left -= step;
                if (left <= 0) {
                    on = !on;
                    left = dash;
                }
            }
        }
    }

    /// Cubic Bezier from `p0` to `p3` as a `width` px polyline of
    /// `bezier_segments` pieces.
    pub fn drawCubicBezier(fb: *Framebuffer, p0: [2]f32, p1: [2]f32, p2: [2]f32, p3: [2]f32, width: f32, color: Rgba) void {
        const pts = bezierPoints(.{ p0, p1, p2, p3 });
        for (pts[0..bezier_segments], pts[1..]) |a, b| fb.drawThickLine(a[0], a[1], b[0], b[1], width, color);
    }

    /// Anti-aliased rectangle with corner radius `r`; 0 keeps square corners.
    pub fn fillRoundedRect(fb: *Framebuffer, x: f32, y: f32, w: f32, h: f32, r: f32, color: Rgba) void {
        fb.fillRoundedRectEdges(x, y, w, h, r, r, color);
    }

    /// `fillRoundedRect` with separate radii for the top and bottom corners,
    /// for bars that round only away from their baseline.
    pub fn fillRoundedRectEdges(fb: *Framebuffer, x: f32, y: f32, w: f32, h: f32, top: f32, bottom: f32, color: Rgba) void {
        if (!(w > 0 and h > 0)) return;
        const bounds = fb.clip(x - 1, y - 1, x + w + 1, y + h + 1) orelse return;
        const shape: RoundedRect = .init(x, y, w, h, top, bottom);
        var py = bounds.y0;
        while (py <= bounds.y1) : (py += 1) {
            var px = bounds.x0;
            while (px <= bounds.x1) : (px += 1) {
                fb.blendPixel(px, py, color, 0.5 - shape.sdf(@as(f32, @floatFromInt(px)) + 0.5, @as(f32, @floatFromInt(py)) + 0.5));
            }
        }
    }

    /// Anti-aliased `width` px outline drawn inside the rounded rectangle.
    pub fn strokeRoundedRect(fb: *Framebuffer, x: f32, y: f32, w: f32, h: f32, r: f32, width: f32, color: Rgba) void {
        if (!(w > 0 and h > 0)) return;
        const half = std.math.clamp(width, 0.5, @min(w, h) / 2) / 2;
        const bounds = fb.clip(x - 1, y - 1, x + w + 1, y + h + 1) orelse return;
        const inner_r = @max(0, r - half);
        const shape: RoundedRect = .init(x + half, y + half, w - 2 * half, h - 2 * half, inner_r, inner_r);
        var py = bounds.y0;
        while (py <= bounds.y1) : (py += 1) {
            var px = bounds.x0;
            while (px <= bounds.x1) : (px += 1) {
                const d = shape.sdf(@as(f32, @floatFromInt(px)) + 0.5, @as(f32, @floatFromInt(py)) + 0.5);
                fb.blendPixel(px, py, color, half + 0.5 - @abs(d));
            }
        }
    }

    pub fn fillCircle(fb: *Framebuffer, cx: f32, cy: f32, r: f32, color: Rgba) void {
        const bounds = fb.clip(cx - r - 1, cy - r - 1, cx + r + 1, cy + r + 1) orelse return;
        var y = bounds.y0;
        while (y <= bounds.y1) : (y += 1) {
            var x = bounds.x0;
            while (x <= bounds.x1) : (x += 1) {
                const d = distance(@as(f32, @floatFromInt(x)) + 0.5 - cx, @as(f32, @floatFromInt(y)) + 0.5 - cy);
                fb.blendPixel(x, y, color, r + 0.5 - d);
            }
        }
    }

    pub fn strokeCircle(fb: *Framebuffer, cx: f32, cy: f32, r: f32, width: f32, color: Rgba) void {
        const half = @max(width, 1) / 2;
        const bounds = fb.clip(cx - r - half - 1, cy - r - half - 1, cx + r + half + 1, cy + r + half + 1) orelse return;
        var y = bounds.y0;
        while (y <= bounds.y1) : (y += 1) {
            var x = bounds.x0;
            while (x <= bounds.x1) : (x += 1) {
                const d = distance(@as(f32, @floatFromInt(x)) + 0.5 - cx, @as(f32, @floatFromInt(y)) + 0.5 - cy);
                fb.blendPixel(x, y, color, half + 0.5 - @abs(d - r));
            }
        }
    }

    /// Even-odd scanline fill sampled at pixel centers.
    pub fn fillPolygon(fb: *Framebuffer, alloc: Allocator, points: []const [2]f32, color: Rgba) Allocator.Error!void {
        if (points.len < 3) return;
        var min_y: f32 = points[0][1];
        var max_y: f32 = points[0][1];
        for (points) |p| {
            min_y = @min(min_y, p[1]);
            max_y = @max(max_y, p[1]);
        }
        const y0: i32 = @intFromFloat(std.math.clamp(@floor(min_y), 0, @as(f32, @floatFromInt(fb.height))));
        const y1: i32 = @intFromFloat(std.math.clamp(@ceil(max_y), 0, @as(f32, @floatFromInt(fb.height))));
        const xs = try alloc.alloc(f32, points.len);
        defer alloc.free(xs);
        var y = y0;
        while (y < y1) : (y += 1) {
            const sy = @as(f32, @floatFromInt(y)) + 0.5;
            var n: usize = 0;
            for (points, 0..) |a, i| {
                const b = points[(i + 1) % points.len];
                if ((a[1] <= sy and b[1] > sy) or (b[1] <= sy and a[1] > sy)) {
                    xs[n] = a[0] + (sy - a[1]) / (b[1] - a[1]) * (b[0] - a[0]);
                    n += 1;
                }
            }
            std.mem.sort(f32, xs[0..n], {}, std.sort.asc(f32));
            var k: usize = 0;
            while (k + 1 < n) : (k += 2) {
                const start: i32 = @intFromFloat(std.math.clamp(@ceil(xs[k] - 0.5), -1, max_dimension + 1));
                const end: i32 = @intFromFloat(std.math.clamp(@ceil(xs[k + 1] - 0.5), -1, max_dimension + 1));
                fb.fillRect(start, y, end - start, 1, color);
            }
        }
    }

    /// Line from `a` to `b` ending in a filled head scaled to `width`.
    pub fn drawArrow(fb: *Framebuffer, alloc: Allocator, ax: f32, ay: f32, bx: f32, by: f32, width: f32, color: Rgba) Allocator.Error!void {
        const len = distance(bx - ax, by - ay);
        if (len == 0) return;
        const dir = [2]f32{ (bx - ax) / len, (by - ay) / len };
        const head = @min(len * 0.5, @max(6, width * 5));
        // Stop inside the head so the round cap never pokes past its flanks.
        fb.drawThickLine(ax, ay, bx - dir[0] * head * 0.6, by - dir[1] * head * 0.6, width, color);
        try fb.fillArrowHead(alloc, .{ bx, by }, dir, head, color);
    }

    /// Filled triangle `head` px long with its tip on `tip`, pointing along
    /// the unit vector `dir`.
    pub fn fillArrowHead(fb: *Framebuffer, alloc: Allocator, tip: [2]f32, dir: [2]f32, head: f32, color: Rgba) Allocator.Error!void {
        const bx = tip[0] - dir[0] * head;
        const by = tip[1] - dir[1] * head;
        const spread = head * 0.5;
        const tri = [_][2]f32{ tip, .{ bx - dir[1] * spread, by + dir[0] * spread }, .{ bx + dir[1] * spread, by - dir[0] * spread } };
        try fb.fillPolygon(alloc, &tri, color);
    }

    /// Box-filter `src`, exactly twice `dst`'s size, into `dst`.
    pub fn downsample2x(dst: *Framebuffer, src: *const Framebuffer) void {
        std.debug.assert(src.width == dst.width * 2 and src.height == dst.height * 2);
        const src_stride = @as(usize, src.width) * 4;
        const dst_stride = @as(usize, dst.width) * 4;
        for (0..dst.height) |y| {
            const top = src.pixels[2 * y * src_stride ..][0..src_stride];
            const bottom = src.pixels[(2 * y + 1) * src_stride ..][0..src_stride];
            const out = dst.pixels[y * dst_stride ..][0..dst_stride];
            for (out, 0..) |*o, i| {
                const s = (i / 4) * 8 + i % 4;
                const sum = @as(u16, top[s]) + top[s + 4] + bottom[s] + bottom[s + 4];
                o.* = @intCast((sum + 2) / 4);
            }
        }
    }

    const Bounds = struct { x0: i32, y0: i32, x1: i32, y1: i32 };

    fn clip(fb: *const Framebuffer, x0: f32, y0: f32, x1: f32, y1: f32) ?Bounds {
        const w: f32 = @floatFromInt(fb.width - 1);
        const h: f32 = @floatFromInt(fb.height - 1);
        if (!(x1 >= 0 and y1 >= 0 and x0 <= w and y0 <= h)) return null;
        return .{
            .x0 = @intFromFloat(@floor(@max(x0, 0))),
            .y0 = @intFromFloat(@floor(@max(y0, 0))),
            .x1 = @intFromFloat(@ceil(@min(x1, w))),
            .y1 = @intFromFloat(@ceil(@min(y1, h))),
        };
    }

    /// Text line height in pixels at the framebuffer's text scale.
    pub fn lineHeight(fb: *const Framebuffer) i32 {
        return @intCast(cell_height * fb.text_scale);
    }

    /// Width in pixels `drawText` takes for `text` within `max_width`.
    pub fn measureText(fb: *const Framebuffer, alloc: Allocator, text: []const u8, max_width: ?i32) Allocator.Error!i32 {
        const norm = try normalize.normalize(alloc, text);
        defer alloc.free(norm);
        const advance: i32 = @intCast(cell_width * fb.text_scale);
        return @as(i32, @intCast(fitCells(cellsOf(norm), advance, max_width).cells)) * advance;
    }

    /// Draw one line of text with its top edge at `y`, aligned on `x`,
    /// truncated with ".." to `max_width` pixels when given. Returns the
    /// drawn width.
    pub fn drawText(fb: *Framebuffer, alloc: Allocator, x: i32, y: i32, text: []const u8, color: Rgba, text_align: Align, max_width: ?i32) Error!i32 {
        const norm = try normalize.normalize(alloc, text);
        defer alloc.free(norm);
        const scale: i32 = @intCast(fb.text_scale);
        const advance = cell_width * scale;
        const fit = fitCells(cellsOf(norm), advance, max_width);
        const cells = fit.cells;
        const limit_cells = fit.glyphs;
        const width: i32 = @as(i32, @intCast(cells)) * advance;
        var left = switch (text_align) {
            .left => x,
            .center => x - @divTrunc(width, 2),
            .right => x - width,
        };
        var used: usize = 0;
        var fallback: ?unifont.Bitmaps = null;
        var i: usize = 0;
        while (i < norm.len) {
            const decoded = normalize.decodeAt(norm, i);
            i += decoded.len;
            const span = normalize.cells(decoded.cp);
            if (used + span > limit_cells) {
                for (0..cells - used) |_| {
                    fb.fillRect(left + 3 * scale, y + 12 * scale, scale, scale, color);
                    left += advance;
                }
                break;
            }
            used += span;
            defer left += @as(i32, span) * advance;
            if (decoded.cp == normalize.newline_glyph) continue;
            const glyph = normalize.glyph(decoded.cp) orelse continue;
            switch (glyph) {
                .fixed => |index| for (normalize.glyphRows(index), 0..) |bits, r| {
                    fb.blitRow(bits, 8, left, y + (fixed_top + @as(i32, @intCast(r))) * scale, scale, color);
                },
                .narrow => |index| {
                    if (fallback == null) fallback = try unifont.bitmaps();
                    for (fallback.?.narrow(index), 0..) |bits, r| fb.blitRow(bits, 8, left, y + @as(i32, @intCast(r)) * scale, scale, color);
                },
                .wide => |index| {
                    if (fallback == null) fallback = try unifont.bitmaps();
                    const rows = fallback.?.wide(index);
                    for (0..cell_height) |r| {
                        const bits = std.mem.readInt(u16, rows[r * 2 ..][0..2], .big);
                        fb.blitRow(bits, 16, left, y + @as(i32, @intCast(r)) * scale, scale, color);
                    }
                },
            }
        }
        return width;
    }

    fn blitRow(fb: *Framebuffer, bits: u16, comptime width: u5, left: i32, top: i32, scale: i32, color: Rgba) void {
        if (bits == 0) return;
        for (0..width) |b| {
            if (bits & (@as(u16, 1) << @intCast(width - 1 - b)) != 0) {
                fb.fillRect(left + @as(i32, @intCast(b)) * scale, top, scale, scale, color);
            }
        }
    }
};

fn cellsOf(norm: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < norm.len) {
        const decoded = normalize.decodeAt(norm, i);
        i += decoded.len;
        n += normalize.cells(decoded.cp);
    }
    return n;
}

fn distance(dx: f32, dy: f32) f32 {
    return @sqrt(dx * dx + dy * dy);
}

const Fit = struct { cells: usize, glyphs: usize };

/// Cells `drawText` spans for `total` cells of text within `max_width`, and
/// how many of them hold glyphs before the ".." marker.
fn fitCells(total: usize, advance: i32, max_width: ?i32) Fit {
    const mw = max_width orelse return .{ .cells = total, .glyphs = total };
    const fit: usize = @intCast(@max(0, @divTrunc(mw, advance)));
    if (total <= fit) return .{ .cells = total, .glyphs = total };
    const glyphs = if (fit > 2) fit - 2 else 0;
    return .{ .cells = @min(fit, glyphs + 2), .glyphs = glyphs };
}

/// Pieces in a flattened cubic Bezier.
const bezier_segments = 24;

fn bezierPoints(c: [4][2]f32) [bezier_segments + 1][2]f32 {
    var out: [bezier_segments + 1][2]f32 = undefined;
    for (&out, 0..) |*o, i| o.* = bezierAt(c, @as(f32, @floatFromInt(i)) / bezier_segments);
    return out;
}

fn bezierAt(c: [4][2]f32, t: f32) [2]f32 {
    const u = 1 - t;
    const w = [4]f32{ u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t };
    return .{
        w[0] * c[0][0] + w[1] * c[1][0] + w[2] * c[2][0] + w[3] * c[3][0],
        w[0] * c[0][1] + w[1] * c[1][1] + w[2] * c[2][1] + w[3] * c[3][1],
    };
}

/// Rectangle whose top and bottom corners round by separate radii.
const RoundedRect = struct {
    cx: f32,
    cy: f32,
    hw: f32,
    hh: f32,
    top: f32,
    bottom: f32,

    fn init(x: f32, y: f32, w: f32, h: f32, top: f32, bottom: f32) RoundedRect {
        const limit = @max(0, @min(w, h) / 2);
        return .{ .cx = x + w / 2, .cy = y + h / 2, .hw = w / 2, .hh = h / 2, .top = std.math.clamp(top, 0, limit), .bottom = std.math.clamp(bottom, 0, limit) };
    }

    /// Signed distance from (`px`, `py`) to the edge; negative inside.
    fn sdf(s: RoundedRect, px: f32, py: f32) f32 {
        const r = if (py < s.cy) s.top else s.bottom;
        const qx = @abs(px - s.cx) - s.hw + r;
        const qy = @abs(py - s.cy) - s.hh + r;
        return distance(@max(qx, 0), @max(qy, 0)) + @min(@max(qx, qy), 0) - r;
    }
};

fn field(obj: ObjectMap, key: []const u8) ?Value {
    const v = obj.get(key) orelse return null;
    return if (v == .null) null else v;
}

fn num(obj: ObjectMap, key: []const u8) ?f32 {
    const n = schema.numberOf(field(obj, key) orelse return null) orelse return null;
    return @floatCast(std.math.clamp(n, -1e9, 1e9));
}

fn str(obj: ObjectMap, key: []const u8) ?[]const u8 {
    const v = field(obj, key) orelse return null;
    return if (v == .string) v.string else null;
}

fn items(obj: ObjectMap, key: []const u8) []Value {
    const v = field(obj, key) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

fn roleColor(palette: *const Palette, obj: ObjectMap, key: []const u8) ?Rgba {
    const role = SemanticRole.parse(str(obj, key) orelse return null) orelse return null;
    return palette.role(role);
}

fn toI(f: f32) i32 {
    return @intFromFloat(std.math.clamp(@round(f), -2 * max_dimension, 2 * max_dimension));
}

pub const RenderError = Error || error{UnsupportedNode};

/// Render one `canvas`, `chart`, or `graph` node to fill `fb`.
pub fn renderNode(alloc: Allocator, fb: *Framebuffer, node: Value, theme: Theme) RenderError!void {
    const palette = Palette.of(theme);
    fb.clear(palette.paper);
    if (node != .object) return error.UnsupportedNode;
    const obj = node.object;
    const type_name = str(obj, "type") orelse return error.UnsupportedNode;
    const kind = std.meta.stringToEnum(schema.NodeType, type_name) orelse return error.UnsupportedNode;
    if (kind != .canvas and kind != .chart and kind != .graph) return error.UnsupportedNode;
    var area: Rect = .{ .x = 0, .y = 0, .w = @floatFromInt(fb.width), .h = @floatFromInt(fb.height) };
    const pad: f32 = @floatFromInt(16 * fb.text_scale);
    area = area.inset(pad);
    if (str(obj, "title")) |title| {
        _ = try fb.drawText(alloc, toI(area.x), toI(area.y), title, palette.primary, .left, toI(area.w));
        const used: f32 = @floatFromInt(fb.lineHeight() + 10 * @as(i32, @intCast(fb.text_scale)));
        area.y += used;
        area.h -= used;
    }
    if (area.w < 8 or area.h < 8) return;
    switch (kind) {
        .canvas => try renderCanvas(alloc, fb, obj, palette, area),
        .chart => try renderChart(alloc, fb, obj, palette, area),
        .graph => try renderGraph(alloc, fb, obj, palette, area),
        else => unreachable,
    }
}

const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    fn inset(r: Rect, d: f32) Rect {
        return .{ .x = r.x + d, .y = r.y + d, .w = @max(0, r.w - 2 * d), .h = @max(0, r.h - 2 * d) };
    }
};

fn renderCanvas(alloc: Allocator, fb: *Framebuffer, obj: ObjectMap, palette: *const Palette, area: Rect) Error!void {
    const cw = num(obj, "width") orelse return;
    const ch = num(obj, "height") orelse return;
    if (cw <= 0 or ch <= 0) return;
    const s = @min(area.w / cw, area.h / ch);
    const ox = area.x + (area.w - cw * s) / 2;
    const oy = area.y + (area.h - ch * s) / 2;
    fb.fillRect(toI(ox), toI(oy), toI(cw * s), toI(ch * s), palette.surface);
    var points: std.ArrayList([2]f32) = .empty;
    defer points.deinit(alloc);
    for (items(obj, "shapes")) |item| {
        if (item != .object) continue;
        const shape = item.object;
        const kind = std.meta.stringToEnum(schema.ShapeKind, str(shape, "kind") orelse continue) orelse continue;
        const fill = roleColor(palette, shape, "fill");
        const explicit_stroke = roleColor(palette, shape, "stroke");
        const stroke = explicit_stroke orelse if (fill == null) palette.primary else null;
        const sw = @max(1, (num(shape, "stroke_width") orelse 1.5) * s);
        const x = ox + (num(shape, "x") orelse 0) * s;
        const y = oy + (num(shape, "y") orelse 0) * s;
        const x2 = ox + (num(shape, "x2") orelse 0) * s;
        const y2 = oy + (num(shape, "y2") orelse 0) * s;
        points.clearRetainingCapacity();
        for (items(shape, "points")) |p| {
            if (p != .array or p.array.items.len != 2) continue;
            const px = schema.numberOf(p.array.items[0]) orelse continue;
            const py = schema.numberOf(p.array.items[1]) orelse continue;
            try points.append(alloc, .{ ox + @as(f32, @floatCast(std.math.clamp(px, -1e6, 1e6))) * s, oy + @as(f32, @floatCast(std.math.clamp(py, -1e6, 1e6))) * s });
        }
        var cx = x;
        var cy = y;
        switch (kind) {
            .rect => {
                const w = (num(shape, "w") orelse 0) * s;
                const h = (num(shape, "h") orelse 0) * s;
                if (fill) |c| fb.fillRect(toI(x), toI(y), toI(w), toI(h), c);
                if (stroke) |c| fb.strokeRect(toI(x), toI(y), toI(w), toI(h), toI(sw), c);
                cx = x + w / 2;
                cy = y + h / 2;
            },
            .circle => {
                const r = (num(shape, "r") orelse 0) * s;
                if (fill) |c| fb.fillCircle(x, y, r, c);
                if (stroke) |c| fb.strokeCircle(x, y, r, sw, c);
            },
            .line => fb.drawThickLine(x, y, x2, y2, sw, stroke orelse fill.?),
            .arrow => try fb.drawArrow(alloc, x, y, x2, y2, sw, stroke orelse fill.?),
            .polyline => {
                const c = stroke orelse fill.?;
                if (points.items.len >= 2) for (points.items[0 .. points.items.len - 1], points.items[1..]) |a, b| {
                    fb.drawThickLine(a[0], a[1], b[0], b[1], sw, c);
                };
            },
            .polygon => {
                if (fill) |c| try fb.fillPolygon(alloc, points.items, c);
                if (stroke) |c| for (points.items, 0..) |a, i| {
                    const b = points.items[(i + 1) % points.items.len];
                    fb.drawThickLine(a[0], a[1], b[0], b[1], sw, c);
                };
            },
            .text => {
                const c = fill orelse explicit_stroke orelse palette.primary;
                _ = try fb.drawText(alloc, toI(x), toI(y), str(shape, "text") orelse "", c, .left, null);
                continue;
            },
        }
        if (str(shape, "label")) |label| {
            const lh: f32 = @floatFromInt(fb.lineHeight());
            _ = try fb.drawText(alloc, toI(cx), toI(cy - lh / 2), label, palette.primary, .center, null);
        }
    }
}

/// Chart x axis: numeric when every x is a number, otherwise categories in
/// first-seen order.
const XAxis = struct {
    numeric: bool,
    min: f32 = 0,
    max: f32 = 1,
    categories: std.StringArrayHashMapUnmanaged(void) = .empty,

    fn deinit(x: *XAxis, alloc: Allocator) void {
        x.categories.deinit(alloc);
    }

    fn slot(x: *const XAxis, v: Value) ?f32 {
        if (x.numeric) return @floatCast(schema.numberOf(v) orelse return null);
        var buf: [64]u8 = undefined;
        const key = scalarKey(v, &buf) orelse return null;
        return @floatFromInt(x.categories.getIndex(key) orelse return null);
    }
};

fn scalarKey(v: Value, buf: []u8) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        .integer => |n| std.fmt.bufPrint(buf, "{d}", .{n}) catch null,
        .float => |f| std.fmt.bufPrint(buf, "{d}", .{f}) catch null,
        .number_string => |s| s,
        else => null,
    };
}

fn renderChart(alloc: Allocator, fb: *Framebuffer, obj: ObjectMap, palette: *const Palette, full: Rect) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const kind = std.meta.stringToEnum(schema.ChartKind, str(obj, "kind") orelse "bar") orelse .bar;
    const series = items(obj, "series");
    const scale: f32 = @floatFromInt(fb.text_scale);
    const lh: f32 = @floatFromInt(fb.lineHeight());

    // Categorical axes keep every distinct x; timeline and heatmap lanes are series or x keys.
    var xaxis: XAxis = .{ .numeric = kind == .line or kind == .area or kind == .scatter };
    var ymin: f32 = std.math.inf(f32);
    var ymax: f32 = -std.math.inf(f32);
    var vmin: f32 = std.math.inf(f32);
    var vmax: f32 = -std.math.inf(f32);
    if (xaxis.numeric) for (series) |s| for (items(objOf(s) orelse continue, "points")) |p| {
        const po = objOf(p) orelse continue;
        if (schema.numberOf(field(po, "x") orelse .null) == null) xaxis.numeric = false;
    };
    xaxis.min = std.math.inf(f32);
    xaxis.max = -std.math.inf(f32);
    for (series) |s| for (items(objOf(s) orelse continue, "points")) |p| {
        const po = objOf(p) orelse continue;
        const xv = field(po, "x") orelse continue;
        if (xaxis.numeric) {
            const xn: f32 = @floatCast(std.math.clamp(schema.numberOf(xv).?, -1e9, 1e9));
            xaxis.min = @min(xaxis.min, xn);
            xaxis.max = @max(xaxis.max, xn);
        } else {
            var buf: [64]u8 = undefined;
            const key = scalarKey(xv, &buf) orelse continue;
            if (!xaxis.categories.contains(key)) try xaxis.categories.put(arena, try arena.dupe(u8, key), {});
        }
        if (num(po, "y")) |y| {
            ymin = @min(ymin, y);
            ymax = @max(ymax, y);
        }
        if (num(po, "y2")) |y| {
            ymin = @min(ymin, y);
            ymax = @max(ymax, y);
        }
        if (num(po, "value") orelse num(po, "y")) |v| {
            vmin = @min(vmin, v);
            vmax = @max(vmax, v);
        }
    };
    if (!std.math.isFinite(ymin)) {
        ymin = 0;
        ymax = 1;
    }
    if (kind == .bar or kind == .area) {
        ymin = @min(ymin, 0);
        ymax = @max(ymax, 0);
    }
    if (!xaxis.numeric) {
        xaxis.min = 0;
        xaxis.max = @floatFromInt(@max(xaxis.categories.count(), 1));
    } else if (!std.math.isFinite(xaxis.min)) {
        xaxis.min = 0;
        xaxis.max = 1;
    }
    if (xaxis.max <= xaxis.min) xaxis.max = xaxis.min + 1;

    // Legend row for multi-series charts.
    var area = full;
    if (series.len > 1 and kind != .heatmap) {
        var lx = area.x;
        for (series, 0..) |s, i| {
            const so = objOf(s) orelse continue;
            const color = seriesColor(palette, so, i);
            fb.fillRect(toI(lx), toI(area.y + lh * 0.3), toI(10 * scale), toI(lh * 0.4), color);
            lx += 14 * scale;
            lx += @floatFromInt(try fb.drawText(alloc, toI(lx), toI(area.y), str(so, "name") orelse "", palette.secondary, .left, toI(area.x + area.w - lx)));
            lx += 12 * scale;
            if (lx >= area.x + area.w) break;
        }
        area.y += lh + 4 * scale;
        area.h -= lh + 4 * scale;
    }

    // Lanes: heatmap rows are series, timeline rows are x categories.
    const lanes: []const []const u8 = switch (kind) {
        .heatmap => blk: {
            const names = try arena.alloc([]const u8, series.len);
            for (series, names) |s, *n| n.* = if (objOf(s)) |so| str(so, "name") orelse "" else "";
            break :blk names;
        },
        .timeline => xaxis.categories.keys(),
        else => &.{},
    };
    var label_w: f32 = 0;
    if (lanes.len > 0) {
        for (lanes) |name| label_w = @max(label_w, @as(f32, @floatFromInt(try fb.measureText(alloc, name, null))));
        label_w = @min(label_w + 8 * scale, area.w * 0.3);
    } else {
        label_w = 7 * 8 * scale;
    }
    const x_label = str(obj, "x_label");
    const y_label = str(obj, "y_label");
    var plot: Rect = .{
        .x = area.x + label_w,
        .y = area.y + lh * 0.5,
        .w = area.w - label_w - 8 * scale,
        .h = area.h - lh * 0.5 - lh - 6 * scale - (if (x_label != null) lh else 0),
    };
    if (y_label) |label| {
        _ = try fb.drawText(alloc, toI(area.x), toI(area.y), label, palette.muted, .left, toI(area.w));
        plot.y += lh;
        plot.h -= lh;
    }
    if (plot.w < 16 or plot.h < 16) return;
    // Timeline's value axis runs horizontally over y..y2.
    const horizontal_values = kind == .timeline;
    const value_axis = niceRange(ymin, ymax);
    const value_len = if (horizontal_values) plot.w else plot.h;
    const vmap = struct {
        fn at(range: Range, len: f32, v: f32) f32 {
            return (v - range.lo) / (range.hi - range.lo) * len;
        }
    }.at;

    if (kind != .heatmap) {
        var buf: [32]u8 = undefined;
        var t = value_axis.lo;
        var guard: usize = 0;
        while (t <= value_axis.hi + value_axis.step * 0.001 and guard < 32) : ({
            t += value_axis.step;
            guard += 1;
        }) {
            const d = vmap(value_axis, value_len, t);
            const label = formatNumber(&buf, t);
            if (horizontal_values) {
                const gx = plot.x + d;
                fb.drawDashedLine(gx, plot.y, gx, plot.y + plot.h, 1 * scale, 4 * scale, palette.grid);
                _ = try fb.drawText(alloc, toI(gx), toI(plot.y + plot.h + 4 * scale), label, palette.muted, .center, null);
            } else {
                const gy = plot.y + plot.h - d;
                if (@abs(t) < value_axis.step * 0.001) {
                    fb.drawThickLine(plot.x, gy, plot.x + plot.w, gy, 1 * scale, palette.border);
                } else {
                    fb.drawDashedLine(plot.x, gy, plot.x + plot.w, gy, 1 * scale, 4 * scale, palette.grid);
                }
                _ = try fb.drawText(alloc, toI(plot.x - 6 * scale), toI(gy - lh / 2), label, palette.muted, .right, toI(label_w - 6 * scale));
            }
        }
    }

    const cat_count: f32 = @floatFromInt(@max(xaxis.categories.count(), 1));
    const band = plot.w / cat_count;
    const xmap = struct {
        fn at(axis: *const XAxis, rect: Rect, b: f32, slot: f32) f32 {
            if (axis.numeric) return rect.x + (slot - axis.min) / (axis.max - axis.min) * rect.w;
            return rect.x + (slot + 0.5) * b;
        }
    }.at;
    const ymap = struct {
        fn at(range: Range, rect: Rect, v: f32) f32 {
            return rect.y + rect.h - (v - range.lo) / (range.hi - range.lo) * rect.h;
        }
    }.at;

    // Category labels along the bottom, thinned to fit.
    if (!xaxis.numeric and kind != .timeline) {
        const label_cells = @max(1, band / (8 * scale));
        const every: usize = @intFromFloat(@max(1, @ceil(6 / label_cells)));
        for (xaxis.categories.keys(), 0..) |name, i| {
            if (i % every != 0) continue;
            const cx = xmap(&xaxis, plot, band, @floatFromInt(i));
            _ = try fb.drawText(alloc, toI(cx), toI(plot.y + plot.h + 3 * scale), name, palette.muted, .center, toI(band * @as(f32, @floatFromInt(every)) - 2 * scale));
        }
    } else if (xaxis.numeric) {
        const xr = niceRange(xaxis.min, xaxis.max);
        var buf: [32]u8 = undefined;
        var t = xr.lo;
        var guard: usize = 0;
        while (t <= xaxis.max + xr.step * 0.001 and guard < 32) : ({
            t += xr.step;
            guard += 1;
        }) {
            if (t < xaxis.min - xr.step * 0.001) continue;
            _ = try fb.drawText(alloc, toI(xmap(&xaxis, plot, band, t)), toI(plot.y + plot.h + 3 * scale), formatNumber(&buf, t), palette.muted, .center, null);
        }
    }
    if (x_label) |label| _ = try fb.drawText(alloc, toI(plot.x + plot.w / 2), toI(plot.y + plot.h + lh + 6 * scale), label, palette.muted, .center, toI(plot.w));

    var pts: std.ArrayList([2]f32) = .empty;
    const baseline = ymap(value_axis, plot, std.math.clamp(0, value_axis.lo, value_axis.hi));
    const series_count: f32 = @floatFromInt(@max(series.len, 1));
    for (series, 0..) |s, si| {
        const so = objOf(s) orelse continue;
        const color = seriesColor(palette, so, si);
        pts.clearRetainingCapacity();
        for (items(so, "points")) |p| {
            const po = objOf(p) orelse continue;
            const slot = xaxis.slot(field(po, "x") orelse continue) orelse continue;
            const y = num(po, "y") orelse continue;
            switch (kind) {
                .bar => {
                    const inner = band * 0.62;
                    const bw = inner / series_count;
                    const bx = plot.x + slot * band + (band - inner) * 0.5 + bw * @as(f32, @floatFromInt(si));
                    const top = ymap(value_axis, plot, y);
                    const bar_h = @max(1.0, @abs(baseline - top));
                    const bar_w = @max(2.0, bw - 2 * scale);
                    const r = @min(5 * scale, bar_w * 0.35);
                    const positive = top <= baseline;
                    fb.fillRoundedRectEdges(bx, @min(top, baseline), bar_w, bar_h, if (positive) r else 0, if (positive) 0 else r, color);
                    if (series.len == 1 and band >= 24 * scale) {
                        var vbuf: [32]u8 = undefined;
                        const vlabel = formatNumber(&vbuf, y);
                        const ly = if (positive) @min(top, baseline) - lh - 2 * scale else @max(top, baseline) + 2 * scale;
                        _ = try fb.drawText(alloc, toI(bx + bar_w / 2), toI(ly), vlabel, palette.secondary, .center, toI(band));
                    }
                },
                .scatter => {
                    const r = if (num(po, "value")) |v| 2.5 + 5.5 * normalized(v, vmin, vmax) else 3.5;
                    const cx = xmap(&xaxis, plot, band, slot);
                    const cy = ymap(value_axis, plot, y);
                    fb.fillCircle(cx, cy, r * scale, palette.paper);
                    fb.strokeCircle(cx, cy, r * scale, 1.5 * scale, color);
                },
                .line, .area => try pts.append(arena, .{ xmap(&xaxis, plot, band, slot), ymap(value_axis, plot, y) }),
                .heatmap => {
                    const v = num(po, "value") orelse y;
                    const rows: f32 = series_count;
                    const ch = plot.h / rows;
                    const cell_color = Rgba.mix(palette.surface, color, 0.14 + 0.86 * normalized(v, vmin, vmax));
                    fb.fillRoundedRect(plot.x + slot * band + scale, plot.y + ch * @as(f32, @floatFromInt(si)) + scale, @max(1, band - 2 * scale), @max(1, ch - 2 * scale), 3 * scale, cell_color);
                },
                .timeline => {
                    const lane_h = plot.h / cat_count;
                    const y2 = num(po, "y2") orelse y;
                    const x0 = plot.x + vmap(value_axis, plot.w, @min(y, y2));
                    const x1 = plot.x + vmap(value_axis, plot.w, @max(y, y2));
                    const ly = plot.y + lane_h * slot + lane_h * 0.22;
                    fb.fillRoundedRect(x0, ly, @max(3 * scale, x1 - x0), @max(2, lane_h * 0.56), 4 * scale, color);
                    if (str(po, "label")) |label| {
                        if (lane_h >= lh) _ = try fb.drawText(alloc, toI(x0 + 4 * scale), toI(ly + lane_h * 0.28 - lh / 2), label, palette.paper, .left, toI(x1 - x0 - 6 * scale));
                    }
                },
            }
        }
        if (kind == .line or kind == .area) {
            if (kind == .area and pts.items.len >= 2) {
                const poly = try arena.alloc([2]f32, pts.items.len + 2);
                @memcpy(poly[0..pts.items.len], pts.items);
                poly[pts.items.len] = .{ pts.items[pts.items.len - 1][0], baseline };
                poly[pts.items.len + 1] = .{ pts.items[0][0], baseline };
                try fb.fillPolygon(alloc, poly, Rgba.mix(palette.paper, color, 0.14));
            }
            if (pts.items.len >= 2) for (pts.items[0 .. pts.items.len - 1], pts.items[1..]) |a, b| fb.drawThickLine(a[0], a[1], b[0], b[1], 2 * scale, color);
            if (pts.items.len <= 64) for (pts.items) |p| {
                fb.fillCircle(p[0], p[1], 3.5 * scale, palette.paper);
                fb.strokeCircle(p[0], p[1], 3.5 * scale, 1.5 * scale, color);
            };
        }
    }

    // Lane labels on the left.
    if (lanes.len > 0) {
        const lane_h = plot.h / @as(f32, @floatFromInt(lanes.len));
        if (lane_h >= lh * 0.8) for (lanes, 0..) |name, i| {
            const ly = plot.y + lane_h * (@as(f32, @floatFromInt(i)) + 0.5) - lh / 2;
            _ = try fb.drawText(alloc, toI(plot.x - 4 * scale), toI(ly), name, palette.secondary, .right, toI(label_w - 4 * scale));
        };
    }
    fb.drawThickLine(plot.x, plot.y + plot.h, plot.x + plot.w, plot.y + plot.h, 1 * scale, palette.border);
}

fn objOf(v: Value) ?ObjectMap {
    return if (v == .object) v.object else null;
}

fn seriesColor(palette: *const Palette, so: ObjectMap, index: usize) Rgba {
    return roleColor(palette, so, "tone") orelse palette.role(SemanticRole.series(index));
}

fn normalized(v: f32, lo: f32, hi: f32) f32 {
    if (!(hi > lo)) return 1;
    return std.math.clamp((v - lo) / (hi - lo), 0, 1);
}

const Range = struct { lo: f32, hi: f32, step: f32 };

/// Round `[lo, hi]` out to about five ticks on a 1-2-5 step.
fn niceRange(lo: f32, hi: f32) Range {
    var a = lo;
    var b = hi;
    if (!(b > a)) {
        a -= 1;
        b += 1;
    }
    const raw = (b - a) / 5;
    const mag = std.math.pow(f32, 10, @floor(std.math.log10(raw)));
    const norm = raw / mag;
    const step = mag * @as(f32, if (norm < 1.5) 1 else if (norm < 3) 2 else if (norm < 7) 5 else 10);
    return .{ .lo = @floor(a / step) * step, .hi = @ceil(b / step) * step, .step = step };
}

fn formatNumber(buf: []u8, v: f32) []const u8 {
    const a = @abs(v);
    const r = if (a >= 1e9)
        std.fmt.bufPrint(buf, "{d:.1}G", .{v / 1e9})
    else if (a >= 1e6)
        std.fmt.bufPrint(buf, "{d:.1}M", .{v / 1e6})
    else if (a >= 1e4)
        std.fmt.bufPrint(buf, "{d:.1}k", .{v / 1e3})
    else if (a == @round(a))
        std.fmt.bufPrint(buf, "{d}", .{@as(i64, @intFromFloat(v))})
    else if (a >= 1)
        std.fmt.bufPrint(buf, "{d:.1}", .{v})
    else
        std.fmt.bufPrint(buf, "{d:.2}", .{v});
    const text = r catch return "?";
    // "1.0k" reads better as "1k".
    if (std.mem.find(u8, text, ".0")) |dot| {
        if (dot + 2 == text.len or !std.ascii.isDigit(text[dot + 2])) {
            std.mem.copyForwards(u8, buf[dot..], text[dot + 2 ..]);
            return buf[0 .. text.len - 2];
        }
    }
    return text;
}

fn renderGraph(alloc: Allocator, fb: *Framebuffer, obj: ObjectMap, palette: *const Palette, area: Rect) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scale: f32 = @floatFromInt(fb.text_scale);
    const lh: f32 = @floatFromInt(fb.lineHeight());

    const all_nodes = items(obj, "nodes");
    const nodes = all_nodes[0..@min(all_nodes.len, max_graph_nodes)];
    if (nodes.len == 0) return;
    var index: std.StringHashMapUnmanaged(u32) = .empty;
    for (nodes, 0..) |n, i| {
        const no = objOf(n) orelse continue;
        try index.put(arena, str(no, "id") orelse continue, @intCast(i));
    }
    const Edge = struct { from: u32, to: u32, obj: ObjectMap };
    var edges: std.ArrayList(Edge) = .empty;
    for (items(obj, "edges")) |e| {
        const eo = objOf(e) orelse continue;
        const from = index.get(str(eo, "from") orelse continue) orelse continue;
        const to = index.get(str(eo, "to") orelse continue) orelse continue;
        try edges.append(arena, .{ .from = from, .to = to, .obj = eo });
    }

    const layout = std.meta.stringToEnum(schema.GraphLayout, str(obj, "layout") orelse "layered") orelse .layered;
    const centers = try arena.alloc([2]f32, nodes.len);
    const n_f: f32 = @floatFromInt(nodes.len);
    var box_w: f32 = 0;
    switch (layout) {
        .radial => {
            const cx = area.x + area.w / 2;
            const cy = area.y + area.h / 2;
            const r = @min(area.w, area.h) / 2 - lh * 1.5;
            for (centers, 0..) |*c, i| {
                const t = @as(f32, @floatFromInt(i)) / n_f * std.math.tau - std.math.pi / 2.0;
                c.* = .{ cx + r * @cos(t), cy + r * @sin(t) };
            }
            box_w = @min(area.w / 4, std.math.tau * r / n_f * 0.9);
        },
        .grid => {
            const cols: usize = @intFromFloat(@ceil(@sqrt(n_f * area.w / @max(area.h, 1))));
            const c_count = std.math.clamp(cols, 1, nodes.len);
            const rows = (nodes.len + c_count - 1) / c_count;
            const cw = area.w / @as(f32, @floatFromInt(c_count));
            const rh = area.h / @as(f32, @floatFromInt(rows));
            for (centers, 0..) |*c, i| c.* = .{ area.x + cw * (@as(f32, @floatFromInt(i % c_count)) + 0.5), area.y + rh * (@as(f32, @floatFromInt(i / c_count)) + 0.5) };
            box_w = cw * 0.85;
        },
        .layered, .state_machine => {
            // Longest-path layering by Kahn's order; nodes on cycles stay in layer 0.
            const layer = try arena.alloc(u32, nodes.len);
            const indeg = try arena.alloc(u32, nodes.len);
            @memset(layer, 0);
            @memset(indeg, 0);
            for (edges.items) |e| if (e.from != e.to) {
                indeg[e.to] += 1;
            };
            var queue: std.ArrayList(u32) = .empty;
            for (indeg, 0..) |d, i| if (d == 0) try queue.append(arena, @intCast(i));
            var head: usize = 0;
            while (head < queue.items.len) : (head += 1) {
                const u = queue.items[head];
                for (edges.items) |e| {
                    if (e.from != u or e.to == u) continue;
                    layer[e.to] = @max(layer[e.to], layer[u] + 1);
                    indeg[e.to] -= 1;
                    if (indeg[e.to] == 0) try queue.append(arena, e.to);
                }
            }
            var layers: u32 = 1;
            for (layer) |l| layers = @max(layers, l + 1);
            const counts = try arena.alloc(u32, layers);
            @memset(counts, 0);
            for (layer) |l| counts[l] += 1;
            const seen = try arena.alloc(u32, layers);
            @memset(seen, 0);
            const cw = area.w / @as(f32, @floatFromInt(layers));
            for (centers, layer) |*c, l| {
                const rh = area.h / @as(f32, @floatFromInt(counts[l]));
                c.* = .{ area.x + cw * (@as(f32, @floatFromInt(l)) + 0.5), area.y + rh * (@as(f32, @floatFromInt(seen[l])) + 0.5) };
                seen[l] += 1;
            }
            box_w = cw * 0.68;
        },
    }
    var has_sublabels = false;
    for (nodes) |n| if (objOf(n)) |no| {
        if (str(no, "sublabel") != null or std.mem.indexOfScalar(u8, str(no, "label") orelse "", '\n') != null) {
            has_sublabels = true;
            break;
        }
    };
    const box_h = if (has_sublabels) lh * 2 + 18 * scale else lh + 16 * scale;
    box_w = @max(box_w, 36 * scale);

    // Size each box to its label and optional sublabel (or second line after '\n') within the layout cell.
    const widths = try arena.alloc(f32, nodes.len);
    for (nodes, widths) |n, *w| {
        const no = objOf(n) orelse {
            w.* = box_w;
            continue;
        };
        const raw_label = str(no, "label") orelse "";
        const split = splitLabelLines(raw_label, str(no, "sublabel"));
        const label_w: f32 = @floatFromInt(try fb.measureText(alloc, split.title, null));
        const sub_w: f32 = if (split.sub) |sub| @floatFromInt(try fb.measureText(alloc, sub, null)) else 0;
        const min_w = @min(48 * scale, box_w);
        w.* = std.math.clamp(@max(label_w, sub_w) + 26 * scale, min_w, box_w);
    }

    for (edges.items) |e| {
        const a = centers[e.from];
        const b = centers[e.to];
        const color = roleColor(palette, e.obj, "tone") orelse palette.neutral;
        const width = 1.4 * scale;
        const dashed = if (field(e.obj, "dashed")) |d| d == .bool and d.bool else false;
        if (e.from == e.to) {
            fb.strokeCircle(a[0] + widths[e.from] / 2, a[1] - box_h / 2, box_h / 2, width, color);
            continue;
        }
        const horiz = @abs(b[0] - a[0]) >= @abs(b[1] - a[1]);
        const start: [2]f32 = if (horiz)
            .{ a[0] + (if (b[0] >= a[0]) widths[e.from] / 2 else -widths[e.from] / 2), a[1] }
        else
            boxExit(a, b, widths[e.from], box_h);
        const end: [2]f32 = if (horiz)
            .{ b[0] + (if (b[0] >= a[0]) -widths[e.to] / 2 else widths[e.to] / 2), b[1] }
        else
            boxExit(b, a, widths[e.to], box_h);
        const dx = end[0] - start[0];
        const dy = end[1] - start[1];
        const c1: [2]f32 = if (horiz) .{ start[0] + dx * 0.45, start[1] } else .{ start[0], start[1] + dy * 0.45 };
        const c2: [2]f32 = if (horiz) .{ end[0] - dx * 0.45, end[1] } else .{ end[0], end[1] - dy * 0.45 };
        const pts = bezierPoints(.{ start, c1, c2, end });
        const head = @min(distance(dx, dy) * 0.4, 7 * scale);
        const prev = pts[bezier_segments - 1];
        const tlen = distance(end[0] - prev[0], end[1] - prev[1]);
        const dir: [2]f32 = if (tlen > 0) .{ (end[0] - prev[0]) / tlen, (end[1] - prev[1]) / tlen } else .{ 1, 0 };
        if (dashed) {
            fb.drawDashedPolyline(&pts, width, 5 * scale, color);
        } else {
            fb.drawCubicBezier(start, c1, c2, .{ end[0] - dir[0] * head * 0.6, end[1] - dir[1] * head * 0.6 }, width, color);
        }
        fb.fillCircle(start[0], start[1], 2.5 * scale, color);
        try fb.fillArrowHead(alloc, end, dir, head, color);
    }

    for (nodes, centers, widths) |n, c, w| {
        const no = objOf(n) orelse continue;
        const active = if (field(no, "active")) |a| a == .bool and a.bool else false;
        const tone = roleColor(palette, no, "tone") orelse palette.secondary;
        const x = c[0] - w / 2;
        const y = c[1] - box_h / 2;
        const radius = @min(10 * scale, box_h * 0.4);
        fb.fillRoundedRect(x, y, w, box_h, radius, palette.surface);
        const ring: f32 = if (active) 1.6 * scale else 1.0 * scale;
        fb.strokeRoundedRect(x, y, w, box_h, radius, ring, if (active) palette.accent else palette.border);
        const dot_color = if (active) palette.accent else tone;
        const split = splitLabelLines(str(no, "label") orelse "", str(no, "sublabel"));
        const label_y = if (split.sub != null) c[1] - lh - 1 * scale else c[1] - lh / 2;
        fb.fillCircle(x + 11 * scale, label_y + lh / 2, 2.8 * scale, dot_color);
        _ = try fb.drawText(alloc, toI(x + 19 * scale), toI(label_y), split.title, palette.primary, .left, toI(w - 24 * scale));
        if (split.sub) |sub| {
            _ = try fb.drawText(alloc, toI(x + 19 * scale), toI(c[1] + 2 * scale), sub, palette.secondary, .left, toI(w - 24 * scale));
        }
    }
    for (edges.items) |e| {
        const label = str(e.obj, "label") orelse continue;
        if (e.from == e.to) continue;
        const a = centers[e.from];
        const b = centers[e.to];
        const horiz = @abs(b[0] - a[0]) >= @abs(b[1] - a[1]);
        const start: [2]f32 = if (horiz)
            .{ a[0] + (if (b[0] >= a[0]) widths[e.from] / 2 else -widths[e.from] / 2), a[1] }
        else
            boxExit(a, b, widths[e.from], box_h);
        const end: [2]f32 = if (horiz)
            .{ b[0] + (if (b[0] >= a[0]) -widths[e.to] / 2 else widths[e.to] / 2), b[1] }
        else
            boxExit(b, a, widths[e.to], box_h);
        const dx = end[0] - start[0];
        const dy = end[1] - start[1];
        const c1: [2]f32 = if (horiz) .{ start[0] + dx * 0.45, start[1] } else .{ start[0], start[1] + dy * 0.45 };
        const c2: [2]f32 = if (horiz) .{ end[0] - dx * 0.45, end[1] } else .{ end[0], end[1] - dy * 0.45 };
        const mid = bezierAt(.{ start, c1, c2, end }, 0.5);
        const label_y = if (horiz) mid[1] - box_h / 2 - lh - 6 * scale else mid[1] - lh / 2;
        _ = try fb.drawText(alloc, toI(mid[0]), toI(label_y), label, palette.secondary, .center, null);
    }
    if (all_nodes.len > nodes.len) {
        var buf: [64]u8 = undefined;
        const note = std.fmt.bufPrint(&buf, "+{d} more nodes", .{all_nodes.len - nodes.len}) catch "";
        _ = try fb.drawText(alloc, toI(area.x + area.w), toI(area.y + area.h - lh), note, palette.muted, .right, null);
    }
}

fn splitLabelLines(raw_label: []const u8, explicit_sub: ?[]const u8) struct { title: []const u8, sub: ?[]const u8 } {
    if (std.mem.indexOfScalar(u8, raw_label, '\n')) |nl| {
        const rest = raw_label[nl + 1 ..];
        const second = if (std.mem.indexOfScalar(u8, rest, '\n')) |nl2| rest[0..nl2] else rest;
        return .{
            .title = std.mem.trim(u8, raw_label[0..nl], " \r\t"),
            .sub = explicit_sub orelse if (second.len > 0) std.mem.trim(u8, second, " \r\t") else null,
        };
    }
    return .{ .title = raw_label, .sub = explicit_sub };
}

/// Point where the ray from `c` toward `toward` leaves a `w` x `h` box centered on `c`.
fn boxExit(c: [2]f32, toward: [2]f32, w: f32, h: f32) [2]f32 {
    const dx = toward[0] - c[0];
    const dy = toward[1] - c[1];
    if (dx == 0 and dy == 0) return c;
    const tx = if (dx == 0) std.math.inf(f32) else (w / 2) / @abs(dx);
    const ty = if (dy == 0) std.math.inf(f32) else (h / 2) / @abs(dy);
    const t = @min(@min(tx, ty), 1);
    return .{ c[0] + dx * t, c[1] + dy * t };
}

const png_signature = "\x89PNG\r\n\x1a\n";

/// 8-bit RGBA, non-interlaced PNG with one zlib IDAT.
pub fn encodePngRgba(alloc: Allocator, fb: *const Framebuffer) Allocator.Error![]u8 {
    const stride = @as(usize, fb.width) * 4;
    const raw = try alloc.alloc(u8, (stride + 1) * fb.height);
    defer alloc.free(raw);
    for (0..fb.height) |y| {
        const row = raw[y * (stride + 1) ..][0 .. stride + 1];
        const src = fb.pixels[y * stride ..][0..stride];
        // Up filter: flat backgrounds become zero runs.
        row[0] = if (y == 0) 0 else 2;
        if (y == 0) {
            @memcpy(row[1..], src);
        } else {
            const prev = fb.pixels[(y - 1) * stride ..][0..stride];
            for (row[1..], src, prev) |*o, s, p| o.* = s -% p;
        }
    }

    var idat: std.Io.Writer.Allocating = try .initCapacity(alloc, raw.len / 8 + 64);
    defer idat.deinit();
    {
        const window = try alloc.alloc(u8, flate.max_window_len);
        defer alloc.free(window);
        // Compress carries ~224 KiB of match state; keep it off the stack.
        const compressor = try alloc.create(flate.Compress);
        defer alloc.destroy(compressor);
        compressor.* = flate.Compress.init(&idat.writer, window, .zlib, .default) catch return error.OutOfMemory;
        compressor.writer.writeAll(raw) catch return error.OutOfMemory;
        compressor.finish() catch return error.OutOfMemory;
    }
    const compressed = idat.written();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, png_signature.len + 3 * 12 + 13 + compressed.len);
    out.appendSliceAssumeCapacity(png_signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], fb.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], fb.height, .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // color type: RGBA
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
    var crc: std.hash.Crc32 = .init();
    crc.update(chunk_type);
    crc.update(data);
    var crc_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_be, crc.final(), .big);
    out.appendSliceAssumeCapacity(&crc_be);
}

pub const max_sixel_colors = 64;

/// Sixel DCS image. Colors are quantized to at most 64 registers by
/// popularity over a 15-bit histogram, then each pixel maps to the nearest
/// register; alpha is composited over black.
pub fn encodeSixel(alloc: Allocator, fb: *const Framebuffer) Allocator.Error![]u8 {
    const bins = 1 << 15;
    const counts = try alloc.alloc(u32, bins);
    defer alloc.free(counts);
    @memset(counts, 0);
    const pixel_count = @as(usize, fb.width) * fb.height;
    for (0..pixel_count) |i| counts[bin(fb.pixels[i * 4 ..][0..4])] += 1;

    // Top bins by count.
    var palette: [max_sixel_colors][3]u8 = undefined;
    var palette_len: usize = 0;
    {
        var used: std.ArrayList(u16) = .empty;
        defer used.deinit(alloc);
        for (counts, 0..) |c, b| if (c > 0) try used.append(alloc, @intCast(b));
        std.mem.sort(u16, used.items, counts, struct {
            fn more(cs: []const u32, a: u16, b: u16) bool {
                return cs[a] > cs[b] or (cs[a] == cs[b] and a < b);
            }
        }.more);
        for (used.items[0..@min(used.items.len, max_sixel_colors)]) |b| {
            palette[palette_len] = .{ expand5(@intCast(b >> 10)), expand5(@intCast((b >> 5) & 31)), expand5(@intCast(b & 31)) };
            palette_len += 1;
        }
    }

    // Bin to nearest register, memoized across bins.
    const register = try alloc.alloc(u8, bins);
    defer alloc.free(register);
    @memset(register, 0xff);
    const indices = try alloc.alloc(u8, pixel_count);
    defer alloc.free(indices);
    for (0..pixel_count) |i| {
        const b = bin(fb.pixels[i * 4 ..][0..4]);
        if (register[b] == 0xff) register[b] = nearest(palette[0..palette_len], .{ expand5(@intCast(b >> 10)), expand5(@intCast((b >> 5) & 31)), expand5(@intCast(b & 31)) });
        indices[i] = register[b];
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    writeSixel(w, fb.width, fb.height, palette[0..palette_len], indices, alloc) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeSixel(w: *std.Io.Writer, width: u32, height: u32, palette: []const [3]u8, indices: []const u8, alloc: Allocator) !void {
    // P2=1: pixels not painted keep the background.
    try w.print("\x1bP0;1;0q\"1;1;{d};{d}", .{ width, height });
    for (palette, 0..) |c, i| {
        try w.print("#{d};2;{d};{d};{d}", .{ i, pct(c[0]), pct(c[1]), pct(c[2]) });
    }
    const row = try alloc.alloc(u8, width);
    defer alloc.free(row);
    var band: u32 = 0;
    while (band < height) : (band += 6) {
        var present = [_]bool{false} ** max_sixel_colors;
        const rows = @min(6, height - band);
        for (0..rows) |dy| for (indices[(band + dy) * width ..][0..width]) |idx| {
            present[idx] = true;
        };
        var first = true;
        for (present[0..palette.len], 0..) |is_present, color| {
            if (!is_present) continue;
            if (!first) try w.writeByte('$');
            first = false;
            for (row, 0..) |*cell, x| {
                var bits: u8 = 0;
                for (0..rows) |dy| {
                    if (indices[(band + dy) * width + x] == color) bits |= @as(u8, 1) << @intCast(dy);
                }
                cell.* = 63 + bits;
            }
            try w.print("#{d}", .{color});
            try writeRuns(w, row);
        }
        try w.writeByte('-');
    }
    try w.writeAll("\x1b\\");
}

fn writeRuns(w: *std.Io.Writer, row: []const u8) !void {
    var i: usize = 0;
    while (i < row.len) {
        var j = i + 1;
        while (j < row.len and row[j] == row[i]) j += 1;
        const run = j - i;
        if (run >= 4) {
            try w.print("!{d}{c}", .{ run, row[i] });
        } else {
            try w.splatByteAll(row[i], run);
        }
        i = j;
    }
}

fn bin(p: *const [4]u8) u16 {
    const a: u32 = p[3];
    const r = @as(u32, p[0]) * a / 255;
    const g = @as(u32, p[1]) * a / 255;
    const b = @as(u32, p[2]) * a / 255;
    return @intCast(((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3));
}

fn expand5(v: u8) u8 {
    return (v << 3) | (v >> 2);
}

fn pct(v: u8) u32 {
    return (@as(u32, v) * 100 + 127) / 255;
}

fn nearest(palette: []const [3]u8, c: [3]u8) u8 {
    var best: usize = 0;
    var best_d: u32 = std.math.maxInt(u32);
    for (palette, 0..) |p, i| {
        var d: u32 = 0;
        for (0..3) |k| {
            const diff = @as(i32, p[k]) - @as(i32, c[k]);
            d += @intCast(diff * diff);
        }
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return @intCast(best);
}

pub const kitty_chunk_bytes = 4096;

/// Kitty graphics transmit-and-display of PNG data: base64 split into
/// <= 4096-byte chunks, `m=1` on all but the last. `q=2` keeps the
/// terminal from answering on the input stream.
pub fn encodeKittyApc(alloc: Allocator, png_bytes: []const u8, image_id: u32) Allocator.Error![]u8 {
    const encoder = std.base64.standard.Encoder;
    const b64 = try alloc.alloc(u8, encoder.calcSize(png_bytes.len));
    defer alloc.free(b64);
    _ = encoder.encode(b64, png_bytes);
    var out: std.Io.Writer.Allocating = try .initCapacity(alloc, b64.len + (b64.len / kitty_chunk_bytes + 1) * 48);
    defer out.deinit();
    const w = &out.writer;
    var offset: usize = 0;
    var first = true;
    while (first or offset < b64.len) {
        const end = @min(offset + kitty_chunk_bytes, b64.len);
        const more: u8 = if (end < b64.len) 1 else 0;
        if (first) {
            w.print("\x1b_Ga=T,f=100,q=2,i={d},m={d};", .{ image_id, more }) catch return error.OutOfMemory;
        } else {
            w.print("\x1b_Gm={d};", .{more}) catch return error.OutOfMemory;
        }
        w.writeAll(b64[offset..end]) catch return error.OutOfMemory;
        w.writeAll("\x1b\\") catch return error.OutOfMemory;
        offset = end;
        first = false;
    }
    return out.toOwnedSlice();
}

/// Render `node` at `width` x `height` and encode it.
pub fn rasterize(alloc: Allocator, node: Value, width: u32, height: u32, theme: Theme, encoding: Encoding, image_id: u32) RenderError![]u8 {
    var fb: Framebuffer = try .init(alloc, width, height);
    defer fb.deinit(alloc);
    const ssaa = width <= 1600 and height <= 1200 and @as(u64, width) * 2 * @as(u64, height) * 2 <= max_pixels;
    if (ssaa) {
        var hi: Framebuffer = try .init(alloc, width * 2, height * 2);
        defer hi.deinit(alloc);
        hi.text_scale = fb.text_scale * 2;
        try renderNode(alloc, &hi, node, theme);
        fb.downsample2x(&hi);
    } else {
        try renderNode(alloc, &fb, node, theme);
    }
    return switch (encoding) {
        .png => encodePngRgba(alloc, &fb),
        .sixel => encodeSixel(alloc, &fb),
        .kitty => {
            const png = try encodePngRgba(alloc, &fb);
            defer alloc.free(png);
            return encodeKittyApc(alloc, png, image_id);
        },
    };
}

const testing = std.testing;

fn parseTest(arena: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{ .allocate = .alloc_always });
}

fn expectPngValid(png: []const u8, width: u32, height: u32) !void {
    try testing.expect(std.mem.startsWith(u8, png, png_signature));
    var pos: usize = png_signature.len;
    var seen_iend = false;
    var chunks: usize = 0;
    while (pos < png.len) {
        const len = std.mem.readInt(u32, png[pos..][0..4], .big);
        const kind = png[pos + 4 ..][0..4];
        const data = png[pos + 8 ..][0..len];
        const crc = std.mem.readInt(u32, png[pos + 8 + len ..][0..4], .big);
        var check: std.hash.Crc32 = .init();
        check.update(kind);
        check.update(data);
        try testing.expectEqual(check.final(), crc);
        if (chunks == 0) {
            try testing.expectEqualStrings("IHDR", kind);
            try testing.expectEqual(width, std.mem.readInt(u32, data[0..4], .big));
            try testing.expectEqual(height, std.mem.readInt(u32, data[4..8], .big));
            try testing.expectEqual(@as(u8, 8), data[8]);
            try testing.expectEqual(@as(u8, 6), data[9]);
        }
        if (std.mem.eql(u8, kind, "IEND")) seen_iend = true;
        chunks += 1;
        pos += 12 + len;
    }
    try testing.expect(seen_iend);
    try testing.expectEqual(png.len, pos);
}

test "visual raster primitives blend, clip, and draw text" {
    var fb: Framebuffer = try .init(testing.allocator, 64, 32);
    defer fb.deinit(testing.allocator);
    const pal = Palette.of(.light);
    fb.clear(pal.paper);
    try testing.expectEqual(pal.paper, fb.pixel(0, 0));
    fb.fillRect(-5, -5, 10, 10, pal.bad);
    try testing.expectEqual(pal.bad, fb.pixel(4, 4));
    try testing.expectEqual(pal.paper, fb.pixel(5, 5));
    fb.blendPixel(20, 20, .{ .r = 0, .g = 0, .b = 0 }, 0.5);
    const half = fb.pixel(20, 20);
    try testing.expect(half.r > 100 and half.r < 140);
    fb.drawLine(0, 31, 63, 31, pal.primary);
    fb.drawThickLine(10, 10, 50, 20, 3, pal.accent);
    fb.fillCircle(32, 16, 5, pal.good);
    try testing.expectEqual(pal.good, fb.pixel(32, 16));
    fb.strokeCircle(32, 16, 8, 1, pal.warn);
    try fb.fillPolygon(testing.allocator, &.{ .{ 40, 2 }, .{ 60, 2 }, .{ 50, 12 } }, pal.series[1]);
    try testing.expectEqual(pal.series[1], fb.pixel(50, 4));
    try fb.drawArrow(testing.allocator, 2, 28, 30, 28, 1.5, pal.muted);
    fb.strokeRect(0, 0, 64, 32, 1, pal.secondary);

    var text_fb: Framebuffer = try .init(testing.allocator, 80, 20);
    defer text_fb.deinit(testing.allocator);
    text_fb.clear(pal.paper);
    const w = try text_fb.drawText(testing.allocator, 0, 0, "Hi \x1b[31m!", pal.primary, .left, null);
    try testing.expectEqual(@as(i32, 4 * cell_width), w);
    var inked: usize = 0;
    for (0..20) |y| for (0..80) |x| {
        if (text_fb.pixel(@intCast(x), @intCast(y)).r == pal.primary.r) inked += 1;
    };
    try testing.expect(inked > 10);
    try testing.expectEqual(@as(i32, 3 * cell_width), try text_fb.drawText(testing.allocator, 0, 0, "abcdefgh", pal.primary, .left, 3 * cell_width));
    try testing.expectError(error.InvalidDimensions, Framebuffer.init(testing.allocator, 0, 10));
}

test "visual raster draws CJK through Unifont wide glyphs" {
    // Decompressing the Unifont table is the slow part.
    try test_tier.requireSlow();
    var fb: Framebuffer = try .init(testing.allocator, 64, 16);
    defer fb.deinit(testing.allocator);
    const pal = Palette.of(.dark);
    fb.clear(pal.paper);
    const w = try fb.drawText(testing.allocator, 0, 0, "a\u{89e3}\u{6790}", pal.primary, .left, null);
    // One narrow cell plus two wide glyphs of two cells each.
    try testing.expectEqual(@as(i32, 5 * cell_width), w);
    var inked: usize = 0;
    for (0..16) |y| for (cell_width..5 * cell_width) |x| {
        if (std.meta.eql(fb.pixel(@intCast(x), @intCast(y)), pal.primary)) inked += 1;
    };
    try testing.expect(inked > 40);
}

test "visual raster renders canvas, charts, and graphs to valid PNG" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scenes = [_][]const u8{
        \\{"type":"canvas","title":"Shapes","width":100,"height":60,"shapes":[
        \\ {"kind":"rect","x":5,"y":5,"w":30,"h":20,"fill":"accent","label":"A"},
        \\ {"kind":"circle","x":60,"y":20,"r":10,"stroke":"good","stroke_width":2},
        \\ {"kind":"line","x":0,"y":59,"x2":99,"y2":0},
        \\ {"kind":"polyline","points":[[0,0],[10,10],[20,0]],"stroke":"warn"},
        \\ {"kind":"polygon","points":[[70,40],[95,40],[82,58]],"fill":"bad","stroke":"primary"},
        \\ {"kind":"arrow","x":10,"y":50,"x2":50,"y2":50,"stroke":"series_2"},
        \\ {"kind":"text","x":40,"y":30,"text":"hello"}]}
        ,
        \\{"type":"chart","kind":"bar","title":"Bars","x_label":"day","y_label":"count","series":[
        \\ {"name":"a","points":[{"x":"mon","y":3},{"x":"tue","y":-2}]},{"name":"b","tone":"good","points":[{"x":"mon","y":5}]}]}
        ,
        \\{"type":"chart","kind":"line","series":[{"name":"s","points":[{"x":0,"y":1},{"x":1.5,"y":4},{"x":3,"y":2}]}]}
        ,
        \\{"type":"chart","kind":"area","series":[{"name":"s","points":[{"x":0,"y":1},{"x":1,"y":3}]}]}
        ,
        \\{"type":"chart","kind":"scatter","series":[{"name":"s","points":[{"x":1,"y":1,"value":5},{"x":2,"y":3,"value":9}]}]}
        ,
        \\{"type":"chart","kind":"heatmap","series":[{"name":"r1","points":[{"x":"a","y":0,"value":1},{"x":"b","y":0,"value":9}]},
        \\ {"name":"r2","points":[{"x":"a","y":0,"value":4}]}]}
        ,
        \\{"type":"chart","kind":"timeline","series":[{"name":"jobs","points":[{"x":"build","y":0,"y2":40,"label":"compile"},{"x":"test","y":35,"y2":90}]}]}
        ,
        \\{"type":"graph","title":"Deps","nodes":[{"id":"a","label":"main.zig","tone":"accent","active":true},{"id":"b","label":"registry","sublabel":"core"},
        \\ {"id":"c","label":"io"}],"edges":[{"from":"a","to":"b","label":"uses"},{"from":"b","to":"c","dashed":true},{"from":"c","to":"a"},{"from":"c","to":"c"}]}
        ,
        \\{"type":"graph","layout":"radial","nodes":[{"id":"a","label":"A"},{"id":"b","label":"B"},{"id":"c","label":"C"}],"edges":[{"from":"a","to":"b"}]}
        ,
        \\{"type":"graph","layout":"grid","nodes":[{"id":"a","label":"A"},{"id":"b","label":"B"}],"edges":[]}
    };
    for (scenes) |text| {
        const node = try parseTest(a, text);
        if (try schema.validateScene(a, node)) |diag| {
            std.debug.print("{s}: {s}\n", .{ diag.path, diag.message });
            return error.TestUnexpectedResult;
        }
        for ([_]Theme{ .light, .dark }) |theme| {
            const png = try rasterize(testing.allocator, node, 160, 100, theme, .png, 1);
            defer testing.allocator.free(png);
            try expectPngValid(png, 160, 100);
        }
    }
    const unsupported = try parseTest(a, "{\"type\":\"text\",\"text\":\"x\"}");
    try testing.expectError(error.UnsupportedNode, rasterize(testing.allocator, unsupported, 10, 10, .light, .png, 1));
}

test "visual raster PNG round-trips pixels through zlib" {
    var fb: Framebuffer = try .init(testing.allocator, 7, 5);
    defer fb.deinit(testing.allocator);
    fb.clear(Palette.of(.dark).paper);
    fb.fillRect(2, 1, 3, 3, Palette.of(.dark).accent);
    const png = try encodePngRgba(testing.allocator, &fb);
    defer testing.allocator.free(png);
    try expectPngValid(png, 7, 5);
    const idat_len = std.mem.readInt(u32, png[33..][0..4], .big);
    try testing.expectEqualStrings("IDAT", png[37..41]);
    var reader: std.Io.Reader = .fixed(png[41..][0..idat_len]);
    const window = try testing.allocator.alloc(u8, flate.max_window_len);
    defer testing.allocator.free(window);
    var inflate: flate.Decompress = .init(&reader, .zlib, window);
    var raw: [5 * (1 + 7 * 4)]u8 = undefined;
    try inflate.reader.readSliceAll(&raw);
    // Undo the Up filter and compare.
    const stride = 7 * 4;
    var prev: [stride]u8 = @splat(0);
    for (0..5) |y| {
        const row = raw[y * (stride + 1) ..][0 .. stride + 1];
        var cur: [stride]u8 = undefined;
        for (&cur, row[1..], prev) |*c, r, p| c.* = if (row[0] == 2) r +% p else r;
        try testing.expectEqualSlices(u8, fb.pixels[y * stride ..][0..stride], &cur);
        prev = cur;
    }
}

test "visual raster Sixel output is a well formed DCS" {
    var fb: Framebuffer = try .init(testing.allocator, 40, 13);
    defer fb.deinit(testing.allocator);
    const pal = Palette.of(.light);
    fb.clear(pal.paper);
    fb.fillRect(0, 0, 20, 13, pal.accent);
    fb.drawThickLine(0, 0, 39, 12, 2, pal.series[1]);
    const six = try encodeSixel(testing.allocator, &fb);
    defer testing.allocator.free(six);
    try testing.expect(std.mem.startsWith(u8, six, "\x1bP0;1;0q\"1;1;40;13"));
    try testing.expect(std.mem.endsWith(u8, six, "\x1b\\"));
    // Three bands of six rows for 13 rows.
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, six, "-"));
    var registers: usize = 0;
    var i: usize = 0;
    while (std.mem.findPos(u8, six, i, ";2;")) |at| : (i = at + 3) registers += 1;
    try testing.expect(registers >= 2 and registers <= max_sixel_colors);
    for (six[2 .. six.len - 2]) |c| try testing.expect(c != 0x1b and c >= 0x20 and c < 0x7f);
}

test "visual raster Kitty APC chunks base64 PNG at 4096 bytes" {
    const payload = try testing.allocator.alloc(u8, 7000);
    defer testing.allocator.free(payload);
    for (payload, 0..) |*b, i| b.* = @truncate(i * 31);
    const apc = try encodeKittyApc(testing.allocator, payload, 42);
    defer testing.allocator.free(apc);
    var chunks: usize = 0;
    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(testing.allocator);
    var rest: []const u8 = apc;
    while (rest.len > 0) {
        try testing.expect(std.mem.startsWith(u8, rest, "\x1b_G"));
        const end = std.mem.find(u8, rest, "\x1b\\").?;
        const body = rest[3..end];
        const semi = std.mem.findScalar(u8, body, ';').?;
        const control = body[0..semi];
        const data = body[semi + 1 ..];
        try testing.expect(data.len <= kitty_chunk_bytes);
        if (chunks == 0) try testing.expect(std.mem.startsWith(u8, control, "a=T,f=100,q=2,i=42,"));
        rest = rest[end + 2 ..];
        try testing.expect(std.mem.endsWith(u8, control, if (rest.len > 0) "m=1" else "m=0"));
        try decoded.appendSlice(testing.allocator, data);
        chunks += 1;
    }
    try testing.expectEqual(@as(usize, 3), chunks);
    const out = try testing.allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(decoded.items));
    defer testing.allocator.free(out);
    try std.base64.standard.Decoder.decode(out, decoded.items);
    try testing.expectEqualSlices(u8, payload, out);
}

test "visual raster rounded rect, cubic bezier, and 2x SSAA downsample" {
    var hi: Framebuffer = try .init(testing.allocator, 64, 64);
    defer hi.deinit(testing.allocator);
    hi.clear(Palette.of(.dark).paper);
    hi.fillRoundedRect(8, 8, 48, 32, 10, Palette.of(.dark).surface);
    hi.strokeRoundedRect(8, 8, 48, 32, 10, 2, Palette.of(.dark).accent);
    hi.drawCubicBezier(.{ 8, 52 }, .{ 24, 42 }, .{ 40, 62 }, .{ 56, 52 }, 2.5, Palette.of(.dark).primary);
    var dst: Framebuffer = try .init(testing.allocator, 32, 32);
    defer dst.deinit(testing.allocator);
    dst.downsample2x(&hi);
    // Corner stays paper (rounded off), interior is surface.
    const corner_off = (4 * dst.width + 4) * 4;
    const inner_off = (12 * dst.width + 16) * 4;
    const paper = Palette.of(.dark).paper;
    const surface = Palette.of(.dark).surface;
    try testing.expectEqualSlices(u8, &.{ paper.r, paper.g, paper.b, paper.a }, dst.pixels[corner_off .. corner_off + 4]);
    try testing.expectEqualSlices(u8, &.{ surface.r, surface.g, surface.b, surface.a }, dst.pixels[inner_off .. inner_off + 4]);
}
