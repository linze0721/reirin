//! Palette-indexed quadrant scene (2×2 sub-pixels per cell), safe text overlays,
//! and terminal cell diffing.
const std = @import("std");
const shared_theme = @import("../../core/shared/theme.zig");
const display = @import("../../core/shared/display_width.zig");
const motion = @import("../motion.zig");
const Allocator = std.mem.Allocator;

pub const Slot = enum(u8) {
    void,
    clear,
    grass,
    grass_dark,
    grass_light,
    dirt,
    dirt_dark,
    sand,
    water,
    water_light,
    leaf,
    leaf_dark,
    trunk,
    stone_top,
    stone_front,
    stone_dark,
    brick,
    wood_light,
    wood,
    wood_dark,
    roof_a_top,
    roof_a_front,
    roof_b_top,
    roof_b_front,
    roof_c_top,
    roof_c_front,
    metal,
    metal_dark,
    gold,
    white,
    black,
    ink,
    paper,
    shadow,
    skin,
    skin_dark,
    hair,
    hair_light,
    cloth,
    cloth_dark,
    cloth_s0,
    cloth_s0_dark,
    cloth_s1,
    cloth_s1_dark,
    cloth_s2,
    cloth_s2_dark,
    cloth_s3,
    cloth_s3_dark,
    cloth_s4,
    cloth_s4_dark,
    cloth_s5,
    cloth_s5_dark,
    knight_cloth,
    knight_cloth_dark,
    strategist_cloth,
    strategist_cloth_dark,
    herald_cloth,
    herald_cloth_dark,
    ranger_cloth,
    ranger_cloth_dark,
    fire,
    fire_hot,
    ember,
    window_lit,
    lantern,
    magic,
    spark,
    ui_panel,
    ui_panel_light,
    ui_shadow,
    ui_accent,
    ui_text,
    ui_text_dim,
    ui_good,
    ui_warn,
    ui_bad,
    ui_select,
    window_dark,
    rain,
    snow,
};
fn emissive(slot: Slot) bool {
    return switch (slot) {
        .fire, .fire_hot, .ember, .window_lit, .lantern, .magic, .spark => true,
        else => false,
    };
}
pub const Remap = struct { from: Slot, to: Slot };
pub const Sprite = struct { w: u16, h: u16, px: []const Slot };
const BlitOptions = struct { flip_x: bool = false, remap: []const Remap = &.{} };
const TextStyle = struct { fg: Slot = .ui_text, bg: ?Slot = null, bold: bool = false };
const Overlay = struct {
    bytes: [64]u8 = @splat(0),
    len: u8 = 0,
    width: u2 = 0,
    continuation: bool = false,
    style: TextStyle = .{},
};

pub const Canvas = struct {
    cols: u16,
    rows: u16,
    pixels: []Slot,
    overlays: []Overlay,
    shades: []u8,
    pub fn init(alloc: Allocator, cols: u16, rows: u16) !Canvas {
        const count = @as(usize, cols) * rows;
        const pixels = try alloc.alloc(Slot, count * 4);
        errdefer alloc.free(pixels);
        const overlays = try alloc.alloc(Overlay, count);
        errdefer alloc.free(overlays);
        const shades = try alloc.alloc(u8, count);
        @memset(pixels, .void);
        @memset(overlays, .{});
        @memset(shades, 0);
        return .{ .cols = cols, .rows = rows, .pixels = pixels, .overlays = overlays, .shades = shades };
    }
    pub fn deinit(self: *Canvas, alloc: Allocator) void {
        alloc.free(self.pixels);
        alloc.free(self.overlays);
        alloc.free(self.shades);
        self.* = undefined;
    }
    /// Sub-pixel width: two per terminal column.
    pub fn width(self: Canvas) i32 {
        return @as(i32, self.cols) * 2;
    }
    /// Sub-pixel height: two per terminal row.
    pub fn height(self: Canvas) i32 {
        return @as(i32, self.rows) * 2;
    }
    pub fn get(self: Canvas, x: i32, y: i32) Slot {
        if (x < 0 or y < 0 or x >= self.width() or y >= self.height()) return .void;
        return self.pixels[@as(usize, @intCast(y)) * @as(usize, self.cols) * 2 + @as(usize, @intCast(x))];
    }
    pub fn set(self: *Canvas, x: i32, y: i32, slot: Slot) void {
        if (slot == .clear or x < 0 or y < 0 or x >= self.width() or y >= self.height()) return;
        self.pixels[@as(usize, @intCast(y)) * @as(usize, self.cols) * 2 + @as(usize, @intCast(x))] = slot;
    }
    pub fn fill(self: *Canvas, x: i32, y: i32, w: i32, h: i32, slot: Slot) void {
        var py = @max(0, y);
        while (py < @min(self.height(), y + h)) : (py += 1) {
            var px = @max(0, x);
            while (px < @min(self.width(), x + w)) : (px += 1) self.set(px, py, slot);
        }
    }
    pub fn blit(self: *Canvas, sprite: Sprite, x: i32, y: i32, options: BlitOptions) void {
        for (0..sprite.h) |sy| for (0..sprite.w) |sx| {
            const source_x = if (options.flip_x) sprite.w - 1 - sx else sx;
            var slot = sprite.px[sy * sprite.w + source_x];
            if (slot == .clear or slot == .void) continue;
            for (options.remap) |remap| if (slot == remap.from) {
                slot = remap.to;
                break;
            };
            self.set(x + @as(i32, @intCast(sx)), y + @as(i32, @intCast(sy)), slot);
        };
    }
    pub fn shade(self: *Canvas, col: u16, row: u16, cols: u16, rows: u16, level: u8) void {
        for (@min(row, self.rows)..@min(@as(u32, row) + rows, self.rows)) |r| {
            for (@min(col, self.cols)..@min(@as(u32, col) + cols, self.cols)) |c| self.shades[r * self.cols + c] = @min(level, 3);
        }
    }
    fn eraseOverlay(self: *Canvas, index: usize) void {
        if (self.overlays[index].continuation) self.overlays[index - 1] = .{};
        if (self.overlays[index].width == 2) self.overlays[index + 1] = .{};
        self.overlays[index] = .{};
    }
    /// Clears overlay cells, repairing wide glyphs across either rectangle edge.
    /// Pixel colors and shade bands are unaffected.
    pub fn clearText(self: *Canvas, col: u16, row: u16, cols: u16, rows: u16) void {
        for (@min(row, self.rows)..@min(@as(u32, row) + rows, self.rows)) |r| {
            for (@min(col, self.cols)..@min(@as(u32, col) + cols, self.cols)) |c| self.eraseOverlay(r * self.cols + c);
        }
    }
    /// Queries whole overlay cells without clipping or changing text, pixels, or shades.
    /// Wide glyph leads and continuations both occupy their display columns.
    pub fn textVacant(self: Canvas, row: u16, col: u16, cols: u16) bool {
        if (cols == 0 or row >= self.rows or col >= self.cols or cols > self.cols - col) return false;
        const start = @as(usize, row) * self.cols + col;
        for (self.overlays[start..][0..cols]) |overlay| {
            if (overlay.len > 0 or overlay.continuation) return false;
        }
        return true;
    }
    /// Drops control codepoints and invalid UTF-8; clips at whole display units.
    pub fn text(self: *Canvas, row: u16, col: u16, bytes: []const u8, style: TextStyle, max_cols: u16) u16 {
        if (row >= self.rows or col >= self.cols) return 0;
        const available = @min(max_cols, self.cols - col);
        var written: u16 = 0;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const n = std.unicode.utf8ByteSequenceLength(bytes[offset]) catch {
                offset += 1;
                continue;
            };
            if (offset + n > bytes.len) break;
            const cp = std.unicode.utf8Decode(bytes[offset..][0..n]) catch {
                offset += 1;
                continue;
            };
            if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) {
                offset += n;
                continue;
            }
            const unit = display.displayUnitAt(bytes, offset);
            // RGI emoji are one unit; ordinary combining marks follow separately.
            const cell_width: u16 = @intCast(@min(unit.cell_width, 2));
            if (cell_width == 0) {
                if (written > 0) {
                    var previous = @as(usize, row) * self.cols + col + written - 1;
                    if (self.overlays[previous].continuation) previous -= 1;
                    const overlay = &self.overlays[previous];
                    if (@as(usize, overlay.len) + n <= overlay.bytes.len) {
                        @memcpy(overlay.bytes[overlay.len..][0..n], bytes[offset..][0..n]);
                        overlay.len += n;
                    }
                }
                offset += unit.byte_len;
                continue;
            }
            if (written + cell_width > available) break;
            const index = @as(usize, row) * self.cols + col + written;
            self.eraseOverlay(index);
            if (cell_width == 2) self.eraseOverlay(index + 1);
            var overlay: Overlay = .{ .style = style, .width = @intCast(cell_width) };
            // Extremely long combining sequences are clipped at valid codepoint boundaries.
            var i: usize = 0;
            while (i < unit.byte_len) {
                const size = std.unicode.utf8ByteSequenceLength(bytes[offset + i]) catch break;
                if (i + size > unit.byte_len) break;
                const rune = std.unicode.utf8Decode(bytes[offset + i ..][0..size]) catch break;
                if (rune >= 0x20 and !(rune >= 0x7f and rune <= 0x9f)) {
                    if (@as(usize, overlay.len) + size > overlay.bytes.len) break;
                    @memcpy(overlay.bytes[overlay.len..][0..size], bytes[offset + i ..][0..size]);
                    overlay.len += size;
                }
                i += size;
            }
            self.overlays[index] = overlay;
            if (cell_width == 2) self.overlays[index + 1] = .{ .continuation = true };
            written += cell_width;
            offset += unit.byte_len;
        }
        return written;
    }
};

pub const DrawList = struct {
    pub const Item = struct { base_y: i32, x: i32, y: i32, sprite: Sprite, options: BlitOptions = .{}, order: u16 = 0 };
    alloc: Allocator,
    items: std.ArrayList(Item) = .empty,
    pub fn init(alloc: Allocator) DrawList {
        return .{ .alloc = alloc };
    }
    pub fn deinit(self: *DrawList, alloc: Allocator) void {
        self.items.deinit(alloc);
    }
    pub fn add(self: *DrawList, item: Item) !void {
        try self.items.append(self.alloc, item);
    }
    fn before(_: void, a: Item, b: Item) bool {
        return a.base_y < b.base_y or (a.base_y == b.base_y and a.order < b.order);
    }
    /// Item `x` is in world sub-pixels (two per world column) and `y` in
    /// world half-rows; the camera is in world columns and half-rows.
    pub fn draw(self: *DrawList, canvas: *Canvas, cam_x: i32, cam_y: i32) void {
        std.sort.insertion(Item, self.items.items, {}, before);
        for (self.items.items) |item| canvas.blit(item.sprite, item.x - cam_x * 2, item.y - cam_y, item.options);
    }
};

pub const Tint = struct { r: u16 = 1000, g: u16 = 1000, b: u16 = 1000 };
pub const Theme = struct { light: bool, background: ?shared_theme.Rgb };
const slot_count = @typeInfo(Slot).@"enum".fields.len;
const Resolved = struct { rgb: shared_theme.Rgb, ansi256: u8, ansi16: u8 };
const Palette = struct {
    slots: [slot_count]Resolved,
    /// Overlay foregrounds follow the theme, never the world's day/night tint.
    text_slots: [slot_count]Resolved,
    shaded_slots: [3][slot_count]Resolved,
    shaded_background: [3]Resolved,
    background: shared_theme.Rgb,
    light: bool,
};
fn rgb(hex: u24) shared_theme.Rgb {
    return .{ .r = @truncate(hex >> 16), .g = @truncate(hex >> 8), .b = @truncate(hex) };
}
fn baseColor(slot: Slot, light_theme: bool) shared_theme.Rgb {
    const pair: [2]u24 = switch (slot) {
        .void, .clear => .{ 0x18232f, 0xe7e7df },
        .grass => .{ 0x42604d, 0x7eaa5b },
        .grass_dark => .{ 0x314a40, 0x5f8949 },
        .grass_light => .{ 0x58765a, 0xa1bf6d },
        .dirt => .{ 0x796b51, 0xb89b6d },
        .dirt_dark => .{ 0x594c40, 0x90744f },
        .sand => .{ 0xa49970, 0xdbc78c },
        .water => .{ 0x31576b, 0x4d94aa },
        .water_light => .{ 0x548397, 0x86c8cd },
        .leaf => .{ 0x3e6451, 0x4f8f54 },
        .leaf_dark => .{ 0x28473c, 0x326948 },
        .trunk => .{ 0x5e4b42, 0x7e5c42 },
        .stone_top => .{ 0x89959a, 0xbdc3b6 },
        .stone_front => .{ 0x5f6d78, 0x919e9c },
        .stone_dark => .{ 0x3d4b59, 0x637780 },
        .brick => .{ 0x8c6c64, 0xb18b78 },
        .wood_light => .{ 0xae8a5c, 0xd5ad71 },
        .wood => .{ 0x806345, 0xab8051 },
        .wood_dark => .{ 0x513e32, 0x775639 },
        .roof_a_top => .{ 0x95615f, 0xbc6d58 },
        .roof_a_front => .{ 0x693f48, 0x914b47 },
        .roof_b_top => .{ 0x527b83, 0x5f9b9c },
        .roof_b_front => .{ 0x36515e, 0x416f7e },
        .roof_c_top => .{ 0x716a94, 0x8e83ae },
        .roof_c_front => .{ 0x4c456b, 0x635c86 },
        .metal => .{ 0xb1bdc1, 0xc8d0cb },
        .metal_dark => .{ 0x627681, 0x708792 },
        .gold => .{ 0xe3bb65, 0xd4a23e },
        .white => .{ 0xe7e5d6, 0xfff8e5 },
        .black => .{ 0x242832, 0x343744 },
        .ink => .{ 0x30374b, 0x3c4a60 },
        .paper => .{ 0xcac4a5, 0xeee0b8 },
        .shadow => .{ 0x24333c, 0x879687 },
        .skin => .{ 0xd5ad87, 0xedc39a },
        .skin_dark => .{ 0x996f5d, 0xb78265 },
        .hair => .{ 0x493b3b, 0x554235 },
        .hair_light => .{ 0xb1a06c, 0xd4bb77 },
        .cloth, .cloth_s0, .knight_cloth => .{ 0x779dc1, 0x4b82b5 },
        .cloth_dark, .cloth_s0_dark, .knight_cloth_dark => .{ 0x435e86, 0x355b86 },
        .cloth_s1, .herald_cloth => .{ 0xbb7c72, 0xbb6256 },
        .cloth_s1_dark, .herald_cloth_dark => .{ 0x804d58, 0x8b434c },
        .cloth_s2, .ranger_cloth => .{ 0x81a37a, 0x5d975c },
        .cloth_s2_dark, .ranger_cloth_dark => .{ 0x4e7159, 0x3c704b },
        .cloth_s3, .strategist_cloth => .{ 0xa38dbb, 0x9a79b8 },
        .cloth_s3_dark, .strategist_cloth_dark => .{ 0x6a5d87, 0x6c558e },
        .cloth_s4 => .{ 0xc3aa76, 0xb49450 },
        .cloth_s4_dark => .{ 0x88724b, 0x846b38 },
        .cloth_s5 => .{ 0x73aaa7, 0x509b99 },
        .cloth_s5_dark => .{ 0x426d76, 0x386d79 },
        .fire => .{ 0xffa24d, 0xffa24d },
        .fire_hot => .{ 0xffe5a0, 0xffe5a0 },
        .ember => .{ 0xef7046, 0xef7046 },
        .window_lit => .{ 0xf4cf7a, 0xf4cf7a },
        .lantern => .{ 0xffd891, 0xffd891 },
        .magic => .{ 0x8ddbd2, 0x8ddbd2 },
        .spark => .{ 0xffedb2, 0xffedb2 },
        .ui_panel => .{ 0x263644, 0xd9dfd5 },
        .ui_panel_light => .{ 0x415363, 0xf0eee0 },
        .ui_shadow => .{ 0x19242e, 0x87958f },
        .ui_accent => .{ 0xe6c180, 0x896126 },
        .ui_text => .{ 0xe8e9dc, 0x273c4b },
        .ui_text_dim => .{ 0xa1b1b3, 0x586e77 },
        .ui_good => .{ 0x9ac59c, 0x397247 },
        .ui_warn => .{ 0xe6bd75, 0x966627 },
        .ui_bad => .{ 0xdb8f88, 0xa34442 },
        .ui_select => .{ 0xffe6a0, 0x805a23 },
        .window_dark => .{ 0x2b4051, 0x4d6672 },
        .rain => .{ 0x7aabc3, 0x6696ae },
        .snow => .{ 0xd7e9e8, 0xf8ffff },
    };
    return rgb(pair[@intFromBool(light_theme)]);
}
fn mix(a: shared_theme.Rgb, b: shared_theme.Rgb, amount: u16) shared_theme.Rgb {
    return .{ .r = mixChannel(a.r, b.r, amount), .g = mixChannel(a.g, b.g, amount), .b = mixChannel(a.b, b.b, amount) };
}
fn mixChannel(a: u8, b: u8, amount: u16) u8 {
    return @intCast((@as(u32, a) * (1000 - amount) + @as(u32, b) * amount) / 1000);
}
fn tintChannel(channel: u8, multiplier: u16) u8 {
    return @intCast(@min(255, @as(u32, channel) * multiplier / 1000));
}
fn resolve(value: shared_theme.Rgb) Resolved {
    return .{ .rgb = value, .ansi256 = shared_theme.rgbToAnsi256(value.r, value.g, value.b), .ansi16 = shared_theme.rgbToAnsi16(value.r, value.g, value.b) };
}
pub fn palette(theme: Theme, tint: Tint) Palette {
    var result: Palette = .{ .slots = undefined, .text_slots = undefined, .shaded_slots = undefined, .shaded_background = undefined, .background = theme.background orelse baseColor(.void, theme.light), .light = theme.light };
    inline for (std.meta.tags(Slot)) |slot| {
        var value = baseColor(slot, theme.light);
        // Cloth only colors nameplate text; lifting it toward the primary
        // tone keeps each hue while it stays legible over the scene.
        const tint_floor: u16 = switch (slot) {
            .cloth, .cloth_s0, .cloth_s1, .cloth_s2, .cloth_s3, .cloth_s4, .cloth_s5, .knight_cloth, .strategist_cloth, .herald_cloth, .ranger_cloth => 700,
            else => 0,
        };
        result.text_slots[@intFromEnum(slot)] = resolve(if (tint_floor > 0) mix(value, baseColor(.ui_text, theme.light), 400) else value);
        // Keep bright class cloth readable at night without lifting its dark folds.
        if (!emissive(slot)) value = .{ .r = tintChannel(value.r, @max(tint.r, tint_floor)), .g = tintChannel(value.g, @max(tint.g, tint_floor)), .b = tintChannel(value.b, @max(tint.b, tint_floor)) };
        if (slot == .shadow) value = mix(value, result.background, 550);
        result.slots[@intFromEnum(slot)] = resolve(value);
        for (0..3) |level| result.shaded_slots[level][@intFromEnum(slot)] = resolve(shaded(value, &result, @intCast(level + 1)));
    }
    for (0..3) |level| result.shaded_background[level] = resolve(shaded(result.background, &result, @intCast(level + 1)));
    return result;
}

const default_color = std.math.maxInt(u32);
const Cell = struct {
    fg: u32 = default_color,
    bg: u32 = default_color,
    bytes: [64]u8 = @splat(0),
    len: u8 = 1,
    width: u2 = 1,
    bold: bool = false,
    continuation: bool = false,
    /// Pixel cells only: the quadrant mask of `fg`, so emission may write
    /// the complement glyph with swapped colors when that is shorter.
    mask: ?u4 = null,
    fn eql(a: Cell, b: Cell) bool {
        return a.fg == b.fg and a.bg == b.bg and a.bold == b.bold and a.width == b.width and a.continuation == b.continuation and a.len == b.len and std.mem.eql(u8, a.bytes[0..a.len], b.bytes[0..b.len]);
    }
};
pub const FrameCache = struct {
    cells: []Cell = &.{},
    scratch: []Cell = &.{},
    cols: u16 = 0,
    rows: u16 = 0,
    origin_row: u16 = 0,
    valid: bool = false,
    pub fn invalidate(self: *FrameCache) void {
        self.valid = false;
    }
    pub fn deinit(self: *FrameCache, alloc: Allocator) void {
        alloc.free(self.cells);
        alloc.free(self.scratch);
        self.* = .{};
    }
};
fn colorValue(value: Resolved, capability: motion.ColorCapability) u32 {
    return switch (capability) {
        .truecolor => (@as(u32, value.rgb.r) << 16) | (@as(u32, value.rgb.g) << 8) | value.rgb.b,
        .ansi256 => value.ansi256,
        .ansi16 => value.ansi16,
        .none => unreachable,
    };
}
fn colorRgb(value: shared_theme.Rgb, capability: motion.ColorCapability) u32 {
    return switch (capability) {
        .truecolor => (@as(u32, value.r) << 16) | (@as(u32, value.g) << 8) | value.b,
        .ansi256 => shared_theme.rgbToAnsi256(value.r, value.g, value.b),
        .ansi16 => shared_theme.rgbToAnsi16(value.r, value.g, value.b),
        .none => unreachable,
    };
}
fn shaded(value: shared_theme.Rgb, pal: *const Palette, level: u8) shared_theme.Rgb {
    return mix(value, shadeTarget(pal), @as(u16, level) * 160);
}
fn shadeTarget(pal: *const Palette) shared_theme.Rgb {
    return if (pal.light) rgb(0xffffff) else rgb(0x101820);
}
/// sRGB channel to linear light, for WCAG relative luminance.
const linear_channel = blk: {
    @setEvalBranchQuota(200_000);
    var table: [256]f32 = undefined;
    for (&table, 0..) |*value, index| {
        const c = @as(f32, @floatFromInt(index)) / 255.0;
        value.* = if (c <= 0.04045) c / 12.92 else @exp(2.4 * @log((c + 0.055) / 1.055));
    }
    break :blk table;
};
fn luminance(value: shared_theme.Rgb) f32 {
    return 0.2126 * linear_channel[value.r] + 0.7152 * linear_channel[value.g] + 0.0722 * linear_channel[value.b];
}
/// The darkened (light theme: lightened) halo behind one overlay cell:
/// shade level 2 or the band's level, deepened in steps until the text
/// reaches 4.5:1 against it, up to 80% of the way to the shade target.
fn halo(average: shared_theme.Rgb, fg: shared_theme.Rgb, pal: *const Palette, shade_level: u8) shared_theme.Rgb {
    const target = shadeTarget(pal);
    const text = luminance(fg) + 0.05;
    var amount: u16 = @as(u16, @max(2, shade_level)) * 160;
    while (true) : (amount += 80) {
        const bg = mix(average, target, @min(amount, 800));
        const back = luminance(bg) + 0.05;
        if (amount >= 800 or @max(text, back) >= 4.5 * @min(text, back)) return bg;
    }
}
/// One resolved sub-pixel: the emitted color value and the RGB used to
/// measure error, even when the value is a quantized palette index.
const Sub = struct { value: u32, rgb: shared_theme.Rgb };
/// One encoded cell: sub-pixels whose `mask` bit is set (TL 1, TR 2, BL 4,
/// BR 8) take `fg`; the others take `bg`. `err` is the summed color error.
const Quad = struct { mask: u4 = 0, fg: u32 = default_color, bg: u32 = default_color, err: u64 = 0 };
/// Indexed by mask. Space and the half blocks are the half-block subset.
const quadrant_glyphs = [16][]const u8{ " ", "▘", "▝", "▀", "▖", "▌", "▞", "▛", "▗", "▚", "▐", "▜", "▄", "▙", "▟", "█" };
/// `half` restricts every cell to space, `▀`, and `▄`.
const Encoding = enum { quadrant, half };
fn encodingFor(capability: motion.ColorCapability) Encoding {
    // Sixteen colors collapse most sub-cell distinctions into dither noise.
    return if (capability == .ansi16) .half else .quadrant;
}
fn subAt(canvas: *const Canvas, x: i32, y: i32, pal: *const Palette, capability: motion.ColorCapability, shade_level: u8) Sub {
    const slot = canvas.get(x, y);
    if (slot == .void or slot == .clear) {
        if (shade_level == 0) return .{ .value = default_color, .rgb = pal.background };
        const resolved = pal.shaded_background[shade_level - 1];
        return .{ .value = colorValue(resolved, capability), .rgb = resolved.rgb };
    }
    const resolved = if (shade_level == 0) pal.slots[@intFromEnum(slot)] else pal.shaded_slots[shade_level - 1][@intFromEnum(slot)];
    return .{ .value = colorValue(resolved, capability), .rgb = resolved.rgb };
}
fn colorError(a: shared_theme.Rgb, b: shared_theme.Rgb) u64 {
    const dr: i64 = @as(i64, a.r) - b.r;
    const dg: i64 = @as(i64, a.g) - b.g;
    const db: i64 = @as(i64, a.b) - b.b;
    return @intCast(2 * dr * dr + 4 * dg * dg + 3 * db * db);
}
/// Picks the fg/bg orientation: the terminal default can only be a
/// background, the minority color is the foreground, and an even split puts
/// the top-left sub-pixel in the foreground (so `▀` keeps the upper color).
fn orient(choice: [4]u1, colors: [2]Sub, err: u64) Quad {
    var counts: [2]u8 = .{ 0, 0 };
    for (choice) |c| counts[c] += 1;
    if (counts[0] == 0 or counts[1] == 0) return .{ .bg = colors[@intFromBool(counts[0] == 0)].value, .err = err };
    const fg: u1 = if (colors[0].value == default_color) 1 else if (colors[1].value == default_color) 0 else if (counts[0] != counts[1]) @intFromBool(counts[1] < counts[0]) else choice[0];
    var mask: u4 = 0;
    for (choice, 0..) |c, bit| {
        if (c == fg) mask |= @as(u4, 1) << @intCast(bit);
    }
    return .{ .mask = mask, .fg = colors[fg].value, .bg = colors[1 - fg].value, .err = err };
}
fn bestPair(px: [4]Sub, a: Sub, b: Sub, encoding: Encoding) Quad {
    var choice: [4]u1 = .{ 0, 0, 0, 0 };
    var err: u64 = 0;
    switch (encoding) {
        .quadrant => for (px, 0..) |p, i| {
            const ea = colorError(p.rgb, a.rgb);
            const eb = colorError(p.rgb, b.rgb);
            choice[i] = @intFromBool(eb < ea);
            err += @min(ea, eb);
        },
        .half => for ([_]usize{ 0, 2 }) |first| {
            const ea = colorError(px[first].rgb, a.rgb) + colorError(px[first + 1].rgb, a.rgb);
            const eb = colorError(px[first].rgb, b.rgb) + colorError(px[first + 1].rgb, b.rgb);
            const side: u1 = @intFromBool(eb < ea);
            choice[first] = side;
            choice[first + 1] = side;
            err += @min(ea, eb);
        },
    }
    return orient(choice, .{ a, b }, err);
}
/// Exhaustive two-color fit over the distinct sub-pixel colors, first in
/// TL, TR, BL, BR order; ties keep the earliest candidate.
fn bestFit(px: [4]Sub, candidates: []const Sub, encoding: Encoding) Quad {
    var best: ?Quad = null;
    for (candidates, 0..) |a, i| {
        const single = bestPair(px, a, a, encoding);
        if (best == null or single.err < best.?.err) best = single;
        for (candidates[i + 1 ..]) |b| {
            const pair = bestPair(px, a, b, encoding);
            if (pair.err < best.?.err) best = pair;
        }
    }
    return best.?;
}
/// Pure 2×2 encoder. A quadrant glyph is used only when it is strictly more
/// accurate than the half-block form, so uniform halves keep `▀`/`▄`.
fn encode(px: [4]Sub, encoding: Encoding) Quad {
    var candidates: [4]Sub = undefined;
    var count: usize = 0;
    for (px) |p| {
        for (candidates[0..count]) |c| {
            if (c.value == p.value) break;
        } else {
            candidates[count] = p;
            count += 1;
        }
    }
    const half = bestFit(px, candidates[0..count], .half);
    if (encoding == .half or half.err == 0) return half;
    const quad = bestFit(px, candidates[0..count], .quadrant);
    return if (quad.err < half.err) quad else half;
}
fn cellAt(canvas: *const Canvas, index: usize, pal: *const Palette, capability: motion.ColorCapability) Cell {
    const col: i32 = @intCast(index % canvas.cols);
    const row: i32 = @intCast(index / canvas.cols);
    const overlay = canvas.overlays[index];
    var cell: Cell = .{};
    if (overlay.continuation) {
        cell.continuation = true;
        cell.width = 0;
        cell.len = 0;
        return cell;
    }
    const shade_level = canvas.shades[index];
    if (overlay.len > 0) {
        cell.bytes = overlay.bytes;
        cell.len = overlay.len;
        cell.width = overlay.width;
        cell.bold = overlay.style.bold;
        cell.fg = colorValue(pal.text_slots[@intFromEnum(overlay.style.fg)], capability);
        if (overlay.style.bg) |bg| {
            cell.bg = if (bg == .void or bg == .clear) default_color else colorValue(pal.slots[@intFromEnum(bg)], capability);
        } else {
            var quarters: [4]shared_theme.Rgb = undefined;
            for (&quarters, 0..) |*quarter, i| {
                const slot = canvas.get(col * 2 + @as(i32, @intCast(i % 2)), row * 2 + @as(i32, @intCast(i / 2)));
                quarter.* = if (slot == .void or slot == .clear) pal.background else pal.slots[@intFromEnum(slot)].rgb;
            }
            const average = mix(mix(quarters[0], quarters[1], 500), mix(quarters[2], quarters[3], 500), 500);
            cell.bg = colorRgb(halo(average, pal.text_slots[@intFromEnum(overlay.style.fg)].rgb, pal, shade_level), capability);
        }
        return cell;
    }
    var px: [4]Sub = undefined;
    for (&px, 0..) |*p, i| p.* = subAt(canvas, col * 2 + @as(i32, @intCast(i % 2)), row * 2 + @as(i32, @intCast(i / 2)), pal, capability, shade_level);
    const quad = encode(px, encodingFor(capability));
    const glyph = quadrant_glyphs[quad.mask];
    @memcpy(cell.bytes[0..glyph.len], glyph);
    cell.len = @intCast(glyph.len);
    cell.fg = quad.fg;
    cell.bg = quad.bg;
    cell.mask = quad.mask;
    return cell;
}
const Sgr = struct { fg: u32 = default_color, bg: u32 = default_color, bold: bool = false };
fn number(out: *std.ArrayList(u8), alloc: Allocator, value: anytype) !void {
    var buffer: [32]u8 = undefined;
    try out.appendSlice(alloc, try std.fmt.bufPrint(&buffer, "{d}", .{value}));
}
/// Appends one SGR parameter group, opening the sequence or adding `;`.
fn colorParams(out: *std.ArrayList(u8), alloc: Allocator, value: u32, foreground: bool, capability: motion.ColorCapability) !void {
    if (value == default_color) return out.appendSlice(alloc, if (foreground) "39" else "49");
    switch (capability) {
        .truecolor => {
            try out.appendSlice(alloc, if (foreground) "38;2;" else "48;2;");
            try number(out, alloc, (value >> 16) & 255);
            try out.append(alloc, ';');
            try number(out, alloc, (value >> 8) & 255);
            try out.append(alloc, ';');
            try number(out, alloc, value & 255);
        },
        .ansi256 => {
            try out.appendSlice(alloc, if (foreground) "38;5;" else "48;5;");
            try number(out, alloc, value);
        },
        .ansi16 => try number(out, alloc, (if (foreground) @as(u32, 30) else 40) + (value % 8) + (if (value >= 8) @as(u32, 60) else 0)),
        .none => unreachable,
    }
}
fn openParam(out: *std.ArrayList(u8), alloc: Allocator, open: *bool) !void {
    try out.appendSlice(alloc, if (open.*) ";" else "\x1b[");
    open.* = true;
}
/// A two-color pixel cell can be written as its complement glyph with
/// swapped colors. The canonical cell (kept in the frame cache) is used
/// unless the swap needs strictly fewer SGR bytes from the current state.
/// The terminal default stays a background, and uniform cells stay spaces.
fn oriented(cell: Cell, state: Sgr, capability: motion.ColorCapability) Cell {
    const mask = cell.mask orelse return cell;
    if (mask == 0 or mask == 15 or cell.bg == default_color) return cell;
    var swapped = cell;
    swapped.fg = cell.bg;
    swapped.bg = cell.fg;
    const glyph = quadrant_glyphs[~mask];
    @memcpy(swapped.bytes[0..glyph.len], glyph);
    swapped.len = @intCast(glyph.len);
    swapped.mask = ~mask;
    return if (sgrCost(swapped, state, capability) < sgrCost(cell, state, capability)) swapped else cell;
}
/// Bytes of the SGR sequence `emitCell` writes before `cell` from `state`.
fn sgrCost(cell: Cell, state: Sgr, capability: motion.ColorCapability) usize {
    var cost: usize = 0;
    var params: usize = 0;
    if (cell.bold != state.bold) {
        params += 1;
        cost += if (cell.bold) @as(usize, 1) else 2;
    }
    if (cell.fg != state.fg) {
        params += 1;
        cost += paramCost(cell.fg, capability);
    }
    if (cell.bg != state.bg) {
        params += 1;
        cost += paramCost(cell.bg, capability);
    }
    return if (params > 0) cost + 2 + params else 0;
}
/// Coalesces bold, foreground, and background changes into one SGR.
fn emitCell(alloc: Allocator, out: *std.ArrayList(u8), canonical: Cell, state: *Sgr, capability: motion.ColorCapability) !void {
    if (canonical.continuation) return;
    const cell = oriented(canonical, state.*, capability);
    var open = false;
    if (cell.bold != state.bold) {
        try openParam(out, alloc, &open);
        try out.appendSlice(alloc, if (cell.bold) "1" else "22");
        state.bold = cell.bold;
    }
    if (cell.fg != state.fg) {
        try openParam(out, alloc, &open);
        try colorParams(out, alloc, cell.fg, true, capability);
        state.fg = cell.fg;
    }
    if (cell.bg != state.bg) {
        try openParam(out, alloc, &open);
        try colorParams(out, alloc, cell.bg, false, capability);
        state.bg = cell.bg;
    }
    if (open) try out.append(alloc, 'm');
    try out.appendSlice(alloc, cell.bytes[0..cell.len]);
}
fn cup(alloc: Allocator, out: *std.ArrayList(u8), row: usize, col: usize) !void {
    try out.appendSlice(alloc, "\x1b[");
    try number(out, alloc, row);
    try out.append(alloc, ';');
    try number(out, alloc, col);
    try out.append(alloc, 'H');
}
fn digits(value: usize) usize {
    var n = value;
    var count: usize = 1;
    while (n >= 10) : (n /= 10) count += 1;
    return count;
}
fn paramCost(value: u32, capability: motion.ColorCapability) usize {
    if (value == default_color) return 2;
    return switch (capability) {
        .truecolor => 7 + digits((value >> 16) & 255) + digits((value >> 8) & 255) + digits(value & 255),
        .ansi256 => 5 + digits(value),
        .ansi16 => if (value >= 8) 3 else 2,
        .none => unreachable,
    };
}
/// Exact byte count `emitCell` would append for `cells` from `initial`.
fn rewriteCost(cells: []const Cell, initial: Sgr, capability: motion.ColorCapability) usize {
    var state = initial;
    var cost: usize = 0;
    for (cells) |canonical| {
        if (canonical.continuation) continue;
        const cell = oriented(canonical, state, capability);
        cost += cell.len + sgrCost(cell, state, capability);
        state = .{ .fg = cell.fg, .bg = cell.bg, .bold = cell.bold };
    }
    return cost;
}
/// Appends no bytes at all for an unchanged frame; callers own cursor hiding.
pub fn emit(alloc: Allocator, out: *std.ArrayList(u8), canvas: *const Canvas, pal: *const Palette, capability: motion.ColorCapability, cache: *FrameCache, clear: bool, origin_row: u16) !void {
    const count = @as(usize, canvas.cols) * canvas.rows;
    if (cache.cells.len != count) {
        const cells = try alloc.alloc(Cell, count);
        errdefer alloc.free(cells);
        const scratch = try alloc.alloc(Cell, count);
        alloc.free(cache.cells);
        alloc.free(cache.scratch);
        cache.cells = cells;
        cache.scratch = scratch;
        cache.valid = false;
    }
    const full = clear or !cache.valid or cache.cols != canvas.cols or cache.rows != canvas.rows or cache.origin_row != origin_row;
    for (cache.scratch, 0..) |*cell, i| cell.* = cellAt(canvas, i, pal, capability);
    var started = false;
    var state: Sgr = .{};
    var cursor: ?usize = null;
    for (cache.scratch, 0..) |cell, i| {
        if (cell.continuation) continue;
        if (!full and cell.eql(cache.cells[i])) continue;
        if (!started) {
            try out.appendSlice(alloc, "\x1b[0m");
            started = true;
        }
        if (cursor == null or cursor.? != i) {
            const row = i / canvas.cols + origin_row;
            const col = i % canvas.cols + 1;
            const same_row = cursor != null and cursor.? < i and cursor.? / canvas.cols == i / canvas.cols;
            const jump = if (same_row) i - cursor.? else 0;
            const forward_cost = if (jump == 1) @as(usize, 3) else 3 + digits(jump);
            const move_cost = if (same_row) @min(4 + digits(row) + digits(col), forward_cost) else 4 + digits(row) + digits(col);
            if (same_row and rewriteCost(cache.scratch[cursor.?..i], state, capability) <= move_cost) {
                for (cache.scratch[cursor.?..i]) |gap| try emitCell(alloc, out, gap, &state, capability);
            } else if (same_row and forward_cost < 4 + digits(row) + digits(col)) {
                try out.appendSlice(alloc, "\x1b[");
                if (jump > 1) try number(out, alloc, jump);
                try out.append(alloc, 'C');
            } else try cup(alloc, out, row, col);
        }
        try emitCell(alloc, out, cell, &state, capability);
        // Crew inherits DECAWM-OFF: printing at the margin never advances rows.
        cursor = if (i % canvas.cols + cell.width >= canvas.cols) null else i + cell.width;
    }
    if (started) try out.appendSlice(alloc, "\x1b[0m");
    std.mem.swap([]Cell, &cache.cells, &cache.scratch);
    cache.cols = canvas.cols;
    cache.rows = canvas.rows;
    cache.origin_row = origin_row;
    cache.valid = true;
}

/// Test helper: paints both sub-pixels of terminal column `col` at sub-row `y`.
fn setCell(canvas: *Canvas, col: i32, y: i32, slot: Slot) void {
    canvas.set(col * 2, y, slot);
    canvas.set(col * 2 + 1, y, slot);
}
fn testSub(value: u32, hex: u24) Sub {
    return .{ .value = value, .rgb = rgb(hex) };
}

test "crew pixel quadrant encoder picks exact glyphs and colors on small fixtures" {
    const red = testSub(1, 0xff0000);
    const blue = testSub(2, 0x0000ff);
    const none = testSub(default_color, 0x18232f);
    const green = testSub(7, 0x00ff00);
    const cases = [_]struct { px: [4]Sub, glyph: []const u8, fg: u32, bg: u32 }{
        // Minority color is the foreground.
        .{ .px = .{ red, blue, blue, blue }, .glyph = "▘", .fg = 1, .bg = 2 },
        .{ .px = .{ blue, blue, blue, red }, .glyph = "▗", .fg = 1, .bg = 2 },
        .{ .px = .{ red, red, red, blue }, .glyph = "▗", .fg = 2, .bg = 1 },
        // Even splits keep the top-left color in the foreground.
        .{ .px = .{ red, blue, red, blue }, .glyph = "▌", .fg = 1, .bg = 2 },
        .{ .px = .{ blue, red, blue, red }, .glyph = "▌", .fg = 2, .bg = 1 },
        .{ .px = .{ red, blue, blue, red }, .glyph = "▚", .fg = 1, .bg = 2 },
        .{ .px = .{ blue, red, red, blue }, .glyph = "▚", .fg = 2, .bg = 1 },
        // Exact horizontal halves stay half blocks.
        .{ .px = .{ red, red, blue, blue }, .glyph = "▀", .fg = 1, .bg = 2 },
        .{ .px = .{ blue, blue, red, red }, .glyph = "▀", .fg = 2, .bg = 1 },
        .{ .px = .{ red, red, red, red }, .glyph = " ", .fg = default_color, .bg = 1 },
        // The terminal default can only be a background, even as the minority.
        .{ .px = .{ none, green, green, green }, .glyph = "▟", .fg = 7, .bg = default_color },
        .{ .px = .{ none, none, green, green }, .glyph = "▄", .fg = 7, .bg = default_color },
    };
    for (cases) |case| {
        const quad = encode(case.px, .quadrant);
        try std.testing.expectEqualStrings(case.glyph, quadrant_glyphs[quad.mask]);
        try std.testing.expectEqual(case.fg, quad.fg);
        try std.testing.expectEqual(case.bg, quad.bg);
        try std.testing.expectEqual(@as(u64, 0), quad.err);
    }
}

test "crew pixel three colors keep the half block unless a quadrant is strictly better" {
    const red = testSub(1, 0xff0000);
    const near = testSub(2, 0xfa0000);
    const blue = testSub(3, 0x0000ff);
    // The near-red pixel joins red at equal cost either way; the tie keeps `▀`.
    const tie = encode(.{ red, near, blue, blue }, .quadrant);
    try std.testing.expectEqualStrings("▀", quadrant_glyphs[tie.mask]);
    try std.testing.expectEqual(@as(u32, 1), tie.fg);
    try std.testing.expectEqual(@as(u32, 3), tie.bg);
    try std.testing.expectEqual(colorError(near.rgb, red.rgb), tie.err);
    // A diagonal is strictly better as a quadrant, with the minority on top.
    const corner = encode(.{ red, near, near, blue }, .quadrant);
    try std.testing.expectEqualStrings("▗", quadrant_glyphs[corner.mask]);
    try std.testing.expectEqual(@as(u32, 3), corner.fg);
}

test "crew pixel half encoding fallback never emits quadrant glyphs" {
    const red = testSub(1, 0xff0000);
    const blue = testSub(2, 0x0000ff);
    const left = encode(.{ red, blue, red, blue }, .half);
    try std.testing.expect(left.mask == 0 or left.mask == 3 or left.mask == 12);
    try std.testing.expectEqual(encodingFor(.ansi16), Encoding.half);
    try std.testing.expectEqual(encodingFor(.ansi256), Encoding.quadrant);
    try std.testing.expectEqual(encodingFor(.truecolor), Encoding.quadrant);
    const a = std.testing.allocator;
    var canvas = try Canvas.init(a, 2, 1);
    defer canvas.deinit(a);
    canvas.fill(0, 0, 4, 2, .white);
    canvas.set(1, 0, .black);
    canvas.set(1, 1, .black);
    const pal = palette(.{ .light = false, .background = null }, .{});
    const sixteen = cellAt(&canvas, 0, &pal, .ansi16);
    for ([_][]const u8{ "▘", "▝", "▖", "▌", "▞", "▛", "▗", "▚", "▐", "▜", "▙", "▟", "█" }) |glyph| {
        try std.testing.expect(!std.mem.eql(u8, glyph, sixteen.bytes[0..sixteen.len]));
    }
    // An even split keeps the top-left (white) color in the foreground.
    const truecolor = cellAt(&canvas, 0, &pal, .truecolor);
    try std.testing.expectEqualStrings("▌", truecolor.bytes[0..truecolor.len]);
    const indexed = cellAt(&canvas, 0, &pal, .ansi256);
    try std.testing.expectEqualStrings("▌", indexed.bytes[0..indexed.len]);
    try std.testing.expectEqual(@as(u32, pal.slots[@intFromEnum(Slot.white)].ansi256), indexed.fg);
    try std.testing.expectEqual(@as(u32, pal.slots[@intFromEnum(Slot.black)].ansi256), indexed.bg);
}

test "crew pixel blank foreground is independent of preceding colored cells" {
    const terminal = @import("../../core/terminal/engine.zig");
    const a = std.testing.allocator;
    var canvas = try Canvas.init(a, 3, 1);
    defer canvas.deinit(a);
    canvas.fill(0, 0, 6, 2, .grass);
    setCell(&canvas, 0, 0, .white);
    setCell(&canvas, 0, 1, .black);
    _ = canvas.text(0, 2, "X", .{ .fg = .ui_accent }, 1);
    const pal = palette(.{ .light = false, .background = null }, .{});
    inline for (.{ motion.ColorCapability.truecolor, motion.ColorCapability.ansi256, motion.ColorCapability.ansi16 }) |capability| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        var cache: FrameCache = .{};
        defer cache.deinit(a);
        var grid = try terminal.Grid.init(a, 3, 1);
        defer grid.deinit();
        var stats: terminal.FeedStats = .{};
        try emit(a, &out, &canvas, &pal, capability, &cache, false, 1);
        try grid.feedWithStats(out.items, &stats);
        try std.testing.expect(!grid.cellAt(1, 1).?.style.fg.eql(.default));
        const blank = grid.cellAt(1, 2).?;
        try std.testing.expectEqual(@as(u21, ' '), blank.codepoint);
        try std.testing.expect(blank.style.fg.eql(.default));
        try std.testing.expect(!grid.cellAt(1, 3).?.style.fg.eql(.default));
    }
}

test "crew pixel color capabilities and SGR elision" {
    const a = std.testing.allocator;
    var canvas = try Canvas.init(a, 12, 1);
    defer canvas.deinit(a);
    // Keep this SGR-elision fixture distinct even after ANSI16 quantization.
    canvas.fill(0, 0, 24, 1, .white);
    canvas.fill(0, 1, 24, 1, .black);
    const pal = palette(.{ .light = false, .background = null }, .{});
    inline for (.{ motion.ColorCapability.truecolor, motion.ColorCapability.ansi256, motion.ColorCapability.ansi16 }) |capability| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        var cache: FrameCache = .{};
        defer cache.deinit(a);
        try emit(a, &out, &canvas, &pal, capability, &cache, false, 1);
        try std.testing.expectEqual(@as(usize, 12), std.mem.count(u8, out.items, "▀"));
        switch (capability) {
            .truecolor => try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "38;2;")),
            .ansi256 => try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "38;5;")),
            .ansi16 => {
                try std.testing.expect(std.mem.find(u8, out.items, "38;") == null);
                try std.testing.expect(std.mem.find(u8, out.items, "48;") == null);
            },
            .none => unreachable,
        }
        out.clearRetainingCapacity();
        try emit(a, &out, &canvas, &pal, capability, &cache, false, 1);
        try std.testing.expectEqual(@as(usize, 0), out.items.len);
    }
}

test "crew pixel equal quantized colors emit spaces without foreground SGR" {
    const a = std.testing.allocator;
    var canvas = try Canvas.init(a, 12, 1);
    defer canvas.deinit(a);
    canvas.fill(0, 0, 24, 1, .grass);
    canvas.fill(0, 1, 24, 1, .stone_front);
    var pal = palette(.{ .light = false, .background = null }, .{});
    // A coarse terminal palette can collapse distinct scene colors to one index.
    pal.slots[@intFromEnum(Slot.grass)].ansi16 = pal.slots[@intFromEnum(Slot.stone_front)].ansi16;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var cache: FrameCache = .{};
    defer cache.deinit(a);
    try emit(a, &out, &canvas, &pal, .ansi16, &cache, false, 1);
    try std.testing.expectEqual(@as(usize, 12), std.mem.count(u8, out.items, " "));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.items, "▀"));
    for (cache.cells) |cell| {
        try std.testing.expectEqual(default_color, cell.fg);
        try std.testing.expectEqual(@as(u32, pal.slots[@intFromEnum(Slot.grass)].ansi16), cell.bg);
    }
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.items, "\x1b[3"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, out.items, "\x1b[9"));
}

test "crew pixel diff emits changed cells and cheap gaps only" {
    const a = std.testing.allocator;
    var canvas = try Canvas.init(a, 40, 2);
    defer canvas.deinit(a);
    canvas.fill(0, 0, 80, 4, .grass);
    const pal = palette(.{ .light = false, .background = null }, .{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var cache: FrameCache = .{};
    defer cache.deinit(a);
    try emit(a, &out, &canvas, &pal, .truecolor, &cache, false, 1);
    out.clearRetainingCapacity();
    setCell(&canvas, 0, 0, .fire);
    setCell(&canvas, 39, 2, .fire);
    try emit(a, &out, &canvas, &pal, .truecolor, &cache, false, 1);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.items, "▀"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.items, "H"));
    out.clearRetainingCapacity();
    setCell(&canvas, 0, 0, .magic);
    setCell(&canvas, 2, 0, .magic);
    try emit(a, &out, &canvas, &pal, .truecolor, &cache, false, 1);
    // The unchanged gap would need a foreground reset; a three-byte cursor
    // forward is cheaper than either rewriting it or another CUP.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "H"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "\x1b[C"));
    out.clearRetainingCapacity();
    setCell(&canvas, 0, 0, .fire);
    setCell(&canvas, 1, 0, .fire);
    try emit(a, &out, &canvas, &pal, .truecolor, &cache, false, 1);
    // One cell run shares one coalesced SGR.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "38;2;"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "m▀▀"));
}

test "crew pixel text sanitizes controls and respects wide display units" {
    const a = std.testing.allocator;
    var canvas = try Canvas.init(a, 12, 2);
    defer canvas.deinit(a);
    try std.testing.expectEqual(@as(u16, 4), canvas.text(0, 0, "A\x1b\x00\xc2\x9b界B", .{}, 12));
    try std.testing.expectEqualStrings("A", canvas.overlays[0].bytes[0..canvas.overlays[0].len]);
    try std.testing.expectEqualStrings("界", canvas.overlays[1].bytes[0..canvas.overlays[1].len]);
    try std.testing.expect(canvas.overlays[2].continuation);
    try std.testing.expectEqualStrings("B", canvas.overlays[3].bytes[0..canvas.overlays[3].len]);
    try std.testing.expectEqual(@as(u16, 0), canvas.text(1, 0, "界", .{}, 1));
    try std.testing.expectEqual(@as(u16, 1), canvas.text(1, 0, "e\xcc\x81", .{}, 1));
    try std.testing.expectEqualStrings("e\xcc\x81", canvas.overlays[12].bytes[0..canvas.overlays[12].len]);
    _ = canvas.text(0, 2, "X", .{}, 1);
    try std.testing.expectEqual(@as(u8, 0), canvas.overlays[1].len);
    try std.testing.expect(!canvas.overlays[2].continuation);
}

test "crew pixel blit clipping remap and stable depth order" {
    const a = std.testing.allocator;
    var canvas = try Canvas.init(a, 3, 2);
    defer canvas.deinit(a);
    const sprite: Sprite = .{ .w = 2, .h = 1, .px = &.{ .grass, .clear } };
    canvas.blit(sprite, -1, 0, .{ .flip_x = true, .remap = &.{.{ .from = .grass, .to = .gold }} });
    try std.testing.expectEqual(Slot.gold, canvas.get(0, 0));
    canvas.set(0, 0, .clear);
    try std.testing.expectEqual(Slot.gold, canvas.get(0, 0));
    var list = DrawList.init(a);
    defer list.deinit(a);
    const wall: Sprite = .{ .w = 1, .h = 1, .px = &.{.stone_front} };
    const person: Sprite = .{ .w = 1, .h = 1, .px = &.{.skin} };
    try list.add(.{ .base_y = 8, .x = 1, .y = 1, .sprite = wall });
    try list.add(.{ .base_y = 7, .x = 1, .y = 1, .sprite = person });
    list.draw(&canvas, 0, 0);
    try std.testing.expectEqual(Slot.stone_front, canvas.get(1, 1));
    list.items.clearRetainingCapacity();
    try list.add(.{ .base_y = 8, .x = 1, .y = 1, .sprite = wall });
    try list.add(.{ .base_y = 8, .x = 1, .y = 1, .sprite = person });
    list.draw(&canvas, 0, 0);
    try std.testing.expectEqual(Slot.skin, canvas.get(1, 1));
}

test "crew pixel emission swaps to the complement glyph only when it saves SGR bytes" {
    const a = std.testing.allocator;
    var canvas = try Canvas.init(a, 3, 1);
    defer canvas.deinit(a);
    // Cell 0 is fire over grass; cell 1 is grass over fire. Written left to
    // right, cell 1 reuses the active colors as `▄`, not new colors as `▀`.
    setCell(&canvas, 0, 0, .fire);
    setCell(&canvas, 0, 1, .grass);
    setCell(&canvas, 1, 0, .grass);
    setCell(&canvas, 1, 1, .fire);
    // Cell 2 has the terminal default below: it never swaps.
    setCell(&canvas, 2, 0, .fire);
    const pal = palette(.{ .light = false, .background = null }, .{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var cache: FrameCache = .{};
    defer cache.deinit(a);
    try emit(a, &out, &canvas, &pal, .truecolor, &cache, false, 1);
    try std.testing.expect(std.mem.find(u8, out.items, "▀▄") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "38;2;"));
    try std.testing.expect(std.mem.endsWith(u8, out.items, "49m▀\x1b[0m"));
    // The cache keeps the canonical cell, so an unchanged frame emits nothing.
    out.clearRetainingCapacity();
    try emit(a, &out, &canvas, &pal, .truecolor, &cache, false, 1);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

test "crew pixel text overlays diff and invalidate with palette and origin" {
    const a = std.testing.allocator;
    var canvas = try Canvas.init(a, 12, 2);
    defer canvas.deinit(a);
    canvas.fill(0, 0, 24, 4, .grass);
    const pal = palette(.{ .light = false, .background = null }, .{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var cache: FrameCache = .{};
    defer cache.deinit(a);
    _ = canvas.text(0, 1, "界A", .{ .bold = true }, 6);
    try emit(a, &out, &canvas, &pal, .truecolor, &cache, false, 2);
    try std.testing.expect(std.mem.find(u8, out.items, "界A") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[1;") != null or std.mem.find(u8, out.items, "\x1b[1m") != null);
    out.clearRetainingCapacity();
    try emit(a, &out, &canvas, &pal, .truecolor, &cache, false, 2);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    _ = canvas.text(0, 1, "B", .{}, 1);
    try emit(a, &out, &canvas, &pal, .truecolor, &cache, false, 2);
    try std.testing.expect(std.mem.find(u8, out.items, "B") != null);
    try std.testing.expectEqualStrings(" ", cache.cells[2].bytes[0..cache.cells[2].len]);
    try std.testing.expect(std.mem.find(u8, out.items, "界") == null);
    out.clearRetainingCapacity();
    cache.invalidate();
    try emit(a, &out, &canvas, &pal, .truecolor, &cache, false, 2);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[2;1H") != null);
    out.clearRetainingCapacity();
    try emit(a, &out, &canvas, &pal, .truecolor, &cache, false, 3);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[3;1H") != null);
    out.clearRetainingCapacity();
    const night = palette(.{ .light = false, .background = null }, .{ .r = 500, .g = 600, .b = 800 });
    try emit(a, &out, &canvas, &night, .truecolor, &cache, false, 3);
    try std.testing.expect(out.items.len > 0);
}

test "crew pixel positions every row with terminal autowrap disabled" {
    const a = std.testing.allocator;
    var canvas = try Canvas.init(a, 3, 3);
    defer canvas.deinit(a);
    canvas.fill(0, 0, 6, 6, .grass);
    const pal = palette(.{ .light = false, .background = null }, .{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var cache: FrameCache = .{};
    defer cache.deinit(a);
    try emit(a, &out, &canvas, &pal, .truecolor, &cache, false, 2);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[2;1H") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[3;1H") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\x1b[4;1H") != null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.items, "H"));
}

test "crew pixel clearText clips and repairs wide glyphs at both edges" {
    const a = std.testing.allocator;
    var canvas = try Canvas.init(a, 8, 2);
    defer canvas.deinit(a);
    canvas.fill(0, 0, 16, 4, .grass);
    canvas.shade(0, 0, 8, 2, 3);
    _ = canvas.text(0, 0, "A界B界C", .{}, 8);
    _ = canvas.text(1, 6, "界", .{}, 2);
    canvas.clearText(2, 0, 3, 1);
    try std.testing.expectEqualStrings("A", canvas.overlays[0].bytes[0..canvas.overlays[0].len]);
    try std.testing.expectEqualStrings("C", canvas.overlays[6].bytes[0..canvas.overlays[6].len]);
    for (canvas.overlays[1..6]) |overlay| {
        try std.testing.expectEqual(@as(u8, 0), overlay.len);
        try std.testing.expect(!overlay.continuation);
    }
    canvas.clearText(7, 1, std.math.maxInt(u16), std.math.maxInt(u16));
    try std.testing.expectEqual(@as(u8, 0), canvas.overlays[14].len);
    try std.testing.expect(!canvas.overlays[15].continuation);
    canvas.clearText(std.math.maxInt(u16), std.math.maxInt(u16), 1, 1);
    canvas.clearText(0, 0, 0, 2);
    try std.testing.expectEqualStrings("A", canvas.overlays[0].bytes[0..canvas.overlays[0].len]);
    for (canvas.pixels) |slot| try std.testing.expectEqual(Slot.grass, slot);
    for (canvas.shades) |level| try std.testing.expectEqual(@as(u8, 3), level);
}
