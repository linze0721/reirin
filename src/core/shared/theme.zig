//! Built-in color themes plus theme.json loading.
//!
//! The built-in palettes use three paper and ink tones, a terracotta focus
//! accent, and restrained semantic colors. Each variant resolves to the
//! terminal's color depth. Core presentation and UI rendering share them.
//! User themes load from
//! `~/.reirin/themes/<name>.json` (selected with the `theme` setting) in either the
//! native reirin slot schema or the VS Code theme schema (`colors` +
//! `tokenColors`), so editor themes like GitHub Dark apply
//! directly. Hex colors resolve to truecolor escapes when the terminal
//! supports them, otherwise they quantize to the xterm-256 palette.

const std = @import("std");
const mem_utils = @import("mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("io.zig");
const test_env = @import("test_env.zig");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

pub const SyntaxPalette = struct {
    /// `syntax: false` in a native theme turns syntax highlighting off; the
    /// style slots keep their defaults but the highlighter passes text through.
    enabled: bool = true,
    keyword_style: []const u8,
    string_style: []const u8,
    number_style: []const u8,
    comment_style: []const u8,
    /// Command words (the grammar's variable.function).
    function_style: []const u8,
    /// `$VAR`, `${VAR}`, and `~` references.
    variable_style: []const u8,
    /// `&&`, `|`, redirects, glob stars.
    operator_style: []const u8,
};

pub const Theme = struct {
    name: []const u8,
    light: bool,

    divider_style: []const u8,
    hint_style: []const u8,
    statusline_style: []const u8,
    tag_style: []const u8,
    subtitle_style: []const u8,
    system_notice_label_style: []const u8,
    system_notice_text_style: []const u8,
    dim_style: []const u8,
    warning_style: []const u8,
    green_style: []const u8,
    red_style: []const u8,
    diff_added_style: []const u8,
    diff_removed_style: []const u8,
    // The line number and +/- sign carry the only color in an otherwise
    // monochrome diff: green for additions (#30A46C), red for deletions
    // (#E5484D). Truecolor when the terminal supports it, 256-color fallback
    // otherwise. Both variants ship in every theme because capability is a
    // terminal property, not a theme property.
    diff_added_marker_truecolor: []const u8,
    diff_removed_marker_truecolor: []const u8,
    diff_added_marker_fallback: []const u8,
    diff_removed_marker_fallback: []const u8,
    approval_button_active_style: []const u8,
    approval_button_inactive_style: []const u8,
    selected_completion_style: []const u8,
    permission_auto_style: []const u8,
    user_card_marker_style: []const u8,
    user_card_accent_style: []const u8,
    inline_code_open: []const u8,
    task_completed_open: []const u8,
    tool_stdout_style: []const u8,
    tool_stderr_style: []const u8,
    link_style: []const u8,
    surface_subtle_bg: []const u8 = "",
    surface_code_bg: []const u8 = "",
    syntax: SyntaxPalette,
};

const Ink = struct {
    rgb: u24,
    indexed: u8,
    basic: u8,

    fn fg(comptime self: Ink, comptime support: ColorSupport, comptime attrs: []const u8) []const u8 {
        return switch (support) {
            .full => rgbEscape(self.rgb, attrs ++ "38"),
            .ansi256 => std.fmt.comptimePrint("\x1b[" ++ attrs ++ "38;5;{d}m", .{self.indexed}),
            .ansi16 => std.fmt.comptimePrint("\x1b[" ++ attrs ++ "{d}m", .{self.basic}),
            .none => if (std.mem.eql(u8, attrs, "1;")) "\x1b[1m" else "",
        };
    }
};

fn rgbEscape(comptime rgb: u24, comptime prefix: []const u8) []const u8 {
    return std.fmt.comptimePrint("\x1b[" ++ prefix ++ ";2;{d};{d};{d}m", .{ rgb >> 16, (rgb >> 8) & 0xff, rgb & 0xff });
}

const SurfaceInk = struct {
    rgb: u24,
    indexed: u8,

    fn bg(comptime self: SurfaceInk, comptime support: ColorSupport) []const u8 {
        return switch (support) {
            .full => rgbEscape(self.rgb, "48"),
            .ansi256 => std.fmt.comptimePrint("\x1b[48;5;{d}m", .{self.indexed}),
            .ansi16, .none => "",
        };
    }
};

const PaperPalette = struct {
    primary: Ink,
    secondary: Ink,
    tertiary: Ink,
    accent: Ink,
    sage: Ink,
    ochre: Ink,
    vermilion: Ink,
    subtle: SurfaceInk,
    code: SurfaceInk,
};

const dark_paper: PaperPalette = .{
    .primary = .{ .rgb = 0xfaf9f5, .indexed = 231, .basic = 97 },
    .secondary = .{ .rgb = 0xc2c0b6, .indexed = 250, .basic = 37 },
    .tertiary = .{ .rgb = 0x9c9a92, .indexed = 246, .basic = 90 },
    .accent = .{ .rgb = 0xdc8163, .indexed = 173, .basic = 33 },
    .sage = .{ .rgb = 0x8db383, .indexed = 108, .basic = 92 },
    .ochre = .{ .rgb = 0xd8a24a, .indexed = 179, .basic = 93 },
    .vermilion = .{ .rgb = 0xe17d71, .indexed = 174, .basic = 91 },
    .subtle = .{ .rgb = 0x30302e, .indexed = 236 },
    .code = .{ .rgb = 0x363633, .indexed = 237 },
};

// A light ANSI16 palette has only black for both readable ink tones.
const light_paper: PaperPalette = .{
    .primary = .{ .rgb = 0x141413, .indexed = 233, .basic = 30 },
    .secondary = .{ .rgb = 0x3d3d3a, .indexed = 237, .basic = 30 },
    .tertiary = .{ .rgb = 0x6c6b66, .indexed = 242, .basic = 90 },
    .accent = .{ .rgb = 0xa85236, .indexed = 130, .basic = 31 },
    .sage = .{ .rgb = 0x4b7547, .indexed = 65, .basic = 32 },
    .ochre = .{ .rgb = 0x8f5c0e, .indexed = 94, .basic = 33 },
    .vermilion = .{ .rgb = 0xb23a2e, .indexed = 131, .basic = 31 },
    .subtle = .{ .rgb = 0xf0eee6, .indexed = 255 },
    .code = .{ .rgb = 0xece9e0, .indexed = 254 },
};

/// Data colors that keep their hue: the diff line-number markers in both
/// capability forms.
const DiffMarkers = struct {
    added_truecolor: []const u8,
    removed_truecolor: []const u8,
    added_fallback: []const u8,
    removed_fallback: []const u8,
};

const extended_diff_markers: DiffMarkers = .{
    .added_truecolor = "\x1b[38;2;48;164;108m",
    .removed_truecolor = "\x1b[38;2;229;72;77m",
    .added_fallback = "\x1b[38;5;71m",
    .removed_fallback = "\x1b[38;5;167m",
};

fn ansi16DiffMarkers(comptime light: bool) DiffMarkers {
    const added = if (light) "\x1b[32m" else "\x1b[92m";
    const removed = if (light) "\x1b[31m" else "\x1b[91m";
    return .{ .added_truecolor = added, .removed_truecolor = removed, .added_fallback = added, .removed_fallback = removed };
}

fn tonedTheme(comptime light: bool, comptime support: ColorSupport) Theme {
    const palette = if (light) light_paper else dark_paper;
    const primary = palette.primary.fg(support, "");
    const primary_bold = palette.primary.fg(support, "1;");
    const secondary = palette.secondary.fg(support, "");
    const tertiary = palette.tertiary.fg(support, "");
    const accent = palette.accent.fg(support, "");
    const sage = palette.sage.fg(support, "");
    const ochre = palette.ochre.fg(support, "");
    const markers: DiffMarkers = switch (support) {
        .full, .ansi256 => extended_diff_markers,
        .ansi16 => ansi16DiffMarkers(light),
        .none => .{ .added_truecolor = "", .removed_truecolor = "", .added_fallback = "", .removed_fallback = "" },
    };
    return .{
        .name = if (light) "reirin-light" else "reirin-dark",
        .light = light,

        .divider_style = tertiary,
        .hint_style = primary,
        .statusline_style = tertiary,
        .tag_style = primary_bold,
        .subtitle_style = primary_bold,
        .system_notice_label_style = palette.secondary.fg(support, "1;"),
        .system_notice_text_style = secondary,
        .dim_style = tertiary,
        .warning_style = ochre,
        .green_style = sage,
        .red_style = palette.vermilion.fg(support, ""),
        .diff_added_style = secondary,
        .diff_removed_style = secondary,
        .diff_added_marker_truecolor = markers.added_truecolor,
        .diff_removed_marker_truecolor = markers.removed_truecolor,
        .diff_added_marker_fallback = markers.added_fallback,
        .diff_removed_marker_fallback = markers.removed_fallback,
        // Choices carry no background: an explicit caret marks the selection,
        // the accent colors only that caret's row.
        .approval_button_active_style = accent,
        .approval_button_inactive_style = secondary,
        .selected_completion_style = primary_bold,
        .permission_auto_style = secondary,
        .user_card_marker_style = tertiary,
        .user_card_accent_style = secondary,
        .inline_code_open = primary,
        .task_completed_open = secondary,
        .tool_stdout_style = tertiary,
        .tool_stderr_style = secondary,
        .link_style = secondary,
        .surface_subtle_bg = palette.subtle.bg(support),
        .surface_code_bg = palette.code.bg(support),
        .syntax = .{
            .keyword_style = accent,
            .string_style = sage,
            .number_style = ochre,
            .comment_style = palette.tertiary.fg(support, "3;"),
            .function_style = primary,
            .variable_style = secondary,
            .operator_style = secondary,
        },
    };
}

pub const reirin_dark: Theme = tonedTheme(false, .full);
pub const reirin_light: Theme = tonedTheme(true, .full);
pub const reirin_dark_ansi16: Theme = tonedTheme(false, .ansi16);
pub const reirin_light_ansi16: Theme = tonedTheme(true, .ansi16);

/// Set by the UI before it resolves a theme. `full` is truecolor. `none`
/// also strips explicitly supplied color at the terminal output boundary.
pub const ColorSupport = enum { full, ansi256, ansi16, none };

var color_support: ColorSupport = .full;

pub fn setColorSupport(support: ColorSupport) void {
    color_support = support;
}

pub fn colorEnabled() bool {
    return color_support != .none;
}

pub fn builtin(light: bool) Theme {
    return builtinFor(light, color_support);
}

fn builtinFor(light: bool, support: ColorSupport) Theme {
    return switch (support) {
        .full => if (light) reirin_light else reirin_dark,
        .ansi256 => if (light) tonedTheme(true, .ansi256) else tonedTheme(false, .ansi256),
        .ansi16 => if (light) reirin_light_ansi16 else reirin_dark_ansi16,
        .none => if (light) tonedTheme(true, .none) else tonedTheme(false, .none),
    };
}

/// Copies `bytes` without SGR color parameters: basic and bright foregrounds
/// and backgrounds, their 39/49 resets, and the 38/48/58 extended forms.
/// Attribute parameters and every other byte pass through unchanged; an SGR
/// left with no parameter is dropped, while a bare reset (`ESC[m`, `ESC[0m`)
/// stays. Hyperlinks are OSC and untouched.
pub fn writeWithoutColor(writer: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    var rest = bytes;
    while (std.mem.find(u8, rest, "\x1b[")) |start| {
        try writer.writeAll(rest[0..start]);
        const params_start = start + 2;
        var end = params_start;
        while (end < rest.len and rest[end] >= 0x30 and rest[end] <= 0x3f) : (end += 1) {}
        // Only plain SGR is rewritten; private, intermediate, unterminated,
        // and non-SGR sequences pass through whole.
        if (end >= rest.len or rest[end] != 'm' or
            (end > params_start and rest[params_start] >= 0x3c))
        {
            const copy_end = @min(end + 1, rest.len);
            try writer.writeAll(rest[start..copy_end]);
            rest = rest[copy_end..];
            continue;
        }
        try writeSgrWithoutColor(writer, rest[params_start..end]);
        rest = rest[end + 1 ..];
    }
    try writer.writeAll(rest);
}

fn writeSgrWithoutColor(writer: *std.Io.Writer, params: []const u8) std.Io.Writer.Error!void {
    if (params.len == 0) return writer.writeAll("\x1b[m");
    var kept: usize = 0;
    var it = std.mem.splitScalar(u8, params, ';');
    while (it.next()) |param| {
        // Colon sub-parameters (`38:2::r:g:b`) belong to the introducer.
        const head_end = std.mem.findScalar(u8, param, ':') orelse param.len;
        const value = std.fmt.parseInt(u16, param[0..head_end], 10) catch {
            try writeKeptParam(writer, &kept, param);
            continue;
        };
        switch (value) {
            38, 48, 58 => if (head_end == param.len) {
                // `;5;n` carries one more parameter, `;2;r;g;b` three more.
                const extra: usize = if (it.next()) |mode|
                    (if (std.mem.eql(u8, mode, "5")) 1 else if (std.mem.eql(u8, mode, "2")) 3 else 0)
                else
                    0;
                for (0..extra) |_| _ = it.next();
            },
            30...37, 39, 40...47, 49, 59, 90...97, 100...107 => {},
            else => try writeKeptParam(writer, &kept, param),
        }
    }
    if (kept > 0) try writer.writeByte('m');
}

fn writeKeptParam(writer: *std.Io.Writer, kept: *usize, param: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(if (kept.* == 0) "\x1b[" else ";");
    try writer.writeAll(param);
    kept.* += 1;
}

/// `writeWithoutColor` into a new allocation owned by the caller.
pub fn dupeWithoutColor(alloc: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    writeWithoutColor(&out.writer, bytes) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

test "writeWithoutColor drops color parameters and keeps attributes, resets, and other sequences" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "\x1b[38;5;245mdim\x1b[39m", .expected = "dim" },
        .{ .input = "\x1b[1;38;5;255mtitle\x1b[39m\x1b[22m", .expected = "\x1b[1mtitle\x1b[22m" },
        .{ .input = "\x1b[3;38;2;1;2;3;48;5;239mx\x1b[0m", .expected = "\x1b[3mx\x1b[0m" },
        .{ .input = "\x1b[31;1;42m!\x1b[m", .expected = "\x1b[1m!\x1b[m" },
        .{ .input = "\x1b[4:3;58:2::1:2:3mu\x1b[59;24m", .expected = "\x1b[4:3mu\x1b[24m" },
        .{ .input = "\x1b[97m\x1b[100m\x1b[7mrev\x1b[27m", .expected = "\x1b[7mrev\x1b[27m" },
        .{ .input = "\x1b]8;;https://x.example\x1b\\link\x1b]8;;\x1b\\", .expected = "\x1b]8;;https://x.example\x1b\\link\x1b]8;;\x1b\\" },
        .{ .input = "\x1b[2;5H\x1b[?25l\x1b[>4;2m\x1b[2K", .expected = "\x1b[2;5H\x1b[?25l\x1b[>4;2m\x1b[2K" },
        .{ .input = "tail \x1b[38;5", .expected = "tail \x1b[38;5" },
    };
    for (cases) |case| {
        const out = try dupeWithoutColor(std.testing.allocator, case.input);
        defer std.testing.allocator.free(out);
        try std.testing.expectEqualStrings(case.expected, out);
    }
}

/// The theme currently applied to the process. Core producers that cannot
/// import ui state read their colors through `current()`; `activate` is called
/// by the ui layer whenever a theme is applied.
var active_theme: Theme = reirin_dark;

pub fn current() Theme {
    return active_theme;
}

pub fn activate(theme: Theme) void {
    active_theme = theme;
}

/// Semantic names for presentation code that is not tied to one legacy slot.
/// Every role resolves to a theme slot, so custom themes keep working.
pub const Role = enum {
    /// Highest-contrast text: the one primary element of a region.
    primary,
    /// Normal supporting text: labels, unselected names, notice bodies.
    secondary,
    /// Low-contrast meta: hints, timings, descriptions.
    tertiary,
    /// The current interaction: focus caret, selected choice, live activity.
    accent,
    /// Meta text; the tertiary tone.
    muted,
    /// Disabled rows; the tertiary tone.
    faint,
    /// Semantic inks supplement the glyph and wording of each outcome.
    success,
    warning,
    err,
    /// The user's voice: a quiet attribution rail.
    user,
    /// The assistant's voice: a quiet answer marker, never above the answer.
    assistant,
    code,
    border,
};

pub fn roleStyle(role: Role) []const u8 {
    if (!colorEnabled()) return "";
    const theme = &active_theme;
    return switch (role) {
        .primary => theme.hint_style,
        .secondary => theme.system_notice_text_style,
        .tertiary, .muted, .faint, .assistant => theme.dim_style,
        .accent => theme.approval_button_active_style,
        .success => theme.green_style,
        .warning => theme.warning_style,
        .err => theme.red_style,
        .user => theme.user_card_marker_style,
        .code => theme.inline_code_open,
        .border => theme.divider_style,
    };
}

pub const ThemeChoice = union(enum) {
    pin_light,
    pin_dark,
    custom: []const u8,
};

/// Classifies the `theme` setting: Auto follows terminal appearance, Light and Dark pin a built-in
/// variant, and other values name a theme file under ~/.reirin/themes.
pub fn classifyValue(value: []const u8) ?ThemeChoice {
    if (value.len == 0 or std.ascii.eqlIgnoreCase(value, "auto")) return null;
    if (std.ascii.eqlIgnoreCase(value, "light")) return .pin_light;
    if (std.ascii.eqlIgnoreCase(value, "dark")) return .pin_dark;
    return .{ .custom = value };
}

/// Where the active theme came from: the configured custom theme file key (so
/// live terminal flips can re-resolve it), and whether a light/dark variant is
/// pinned by configuration. Recorded once at startup by the app lifecycle.
/// The name is copied into bounded internal storage: callers never donate
/// memory, and the bound matches loadNamed's validation.
var source_name_buf: [64]u8 = undefined;
var source_name_len: usize = 0;
var source_name_set: bool = false;
var variant_pinned: bool = false;

pub fn setSource(name: ?[]const u8, pinned: bool) void {
    source_name_set = false;
    source_name_len = 0;
    if (name) |value| {
        if (value.len <= source_name_buf.len) {
            @memcpy(source_name_buf[0..value.len], value);
            source_name_len = value.len;
            source_name_set = true;
        } else {
            telemetry.log(.warn, "theme", .{}, "theme_source_name_too_long len={d}", .{value.len});
        }
    }
    variant_pinned = pinned;
}

pub fn sourceName() ?[]const u8 {
    if (!source_name_set) return null;
    return source_name_buf[0..source_name_len];
}

pub fn variantPinned() bool {
    return variant_pinned;
}

// --- Hex colors and terminal capability resolution ---

pub const HexColor = struct { rgb: Rgb, alpha: u8 };

/// Parses `#rgb`, `#rrggbb`, and `#rrggbbaa` (the forms VS Code themes use).
pub fn parseHexColor(bytes: []const u8) ?HexColor {
    if (bytes.len < 2 or bytes[0] != '#') return null;
    const hex = bytes[1..];
    const n = std.fmt.charToDigit;
    switch (hex.len) {
        3 => {
            const r = n(hex[0], 16) catch return null;
            const g = n(hex[1], 16) catch return null;
            const b = n(hex[2], 16) catch return null;
            return .{ .rgb = .{ .r = r * 17, .g = g * 17, .b = b * 17 }, .alpha = 0xff };
        },
        6, 8 => {
            var channels: [4]u8 = .{ 0, 0, 0, 0xff };
            const count = hex.len / 2;
            for (0..count) |i| {
                const hi = n(hex[i * 2], 16) catch return null;
                const lo = n(hex[i * 2 + 1], 16) catch return null;
                channels[i] = hi * 16 + lo;
            }
            return .{ .rgb = .{ .r = channels[0], .g = channels[1], .b = channels[2] }, .alpha = channels[3] };
        },
        else => return null,
    }
}

/// Composites a possibly translucent color over a background, the same way an
/// editor renders theme colors with an alpha channel.
pub fn blendOver(fg: Rgb, alpha: u8, bg: Rgb) Rgb {
    if (alpha == 0xff) return fg;
    const a: u32 = alpha;
    const inv: u32 = 0xff - a;
    return .{
        .r = @intCast((@as(u32, fg.r) * a + @as(u32, bg.r) * inv + 127) / 255),
        .g = @intCast((@as(u32, fg.g) * a + @as(u32, bg.g) * inv + 127) / 255),
        .b = @intCast((@as(u32, fg.b) * a + @as(u32, bg.b) * inv + 127) / 255),
    };
}

const cube_levels = [6]u8{ 0, 95, 135, 175, 215, 255 };

fn cubeLevelIndex(v: u8) u8 {
    var best: u8 = 0;
    var best_dist: u32 = std.math.maxInt(u32);
    for (cube_levels, 0..) |level, i| {
        const d = if (level > v) level - v else v - level;
        if (d < best_dist) {
            best_dist = d;
            best = @intCast(i);
        }
    }
    return best;
}

fn colorDistance(r1: u8, g1: u8, b1: u8, r2: u8, g2: u8, b2: u8) u32 {
    const dr = @as(i32, r1) - r2;
    const dg = @as(i32, g1) - g2;
    const db = @as(i32, b1) - b2;
    return @intCast(dr * dr + dg * dg + db * db);
}

/// Maps an RGB color to the nearest xterm-256 palette index, choosing between
/// the 6x6x6 color cube (16-231) and the grayscale ramp (232-255).
pub fn rgbToAnsi256(r: u8, g: u8, b: u8) u8 {
    const ri = cubeLevelIndex(r);
    const gi = cubeLevelIndex(g);
    const bi = cubeLevelIndex(b);
    const cube_dist = colorDistance(r, g, b, cube_levels[ri], cube_levels[gi], cube_levels[bi]);

    const avg: u32 = (@as(u32, r) + g + b) / 3;
    const gray_idx: u32 = if (avg < 8) 0 else @min((avg - 8) / 10, 23);
    const gray_level: u8 = @intCast(8 + gray_idx * 10);
    const gray_dist = colorDistance(r, g, b, gray_level, gray_level, gray_level);

    if (gray_dist < cube_dist) return @intCast(232 + gray_idx);
    return 16 + 36 * ri + 6 * gi + bi;
}

/// Maps an RGB color to the nearest of the 16 system colors (0-15), measured
/// against the xterm default palette. For 16-color terminals.
pub fn rgbToAnsi16(r: u8, g: u8, b: u8) u8 {
    var best: u8 = 0;
    var best_dist: u32 = std.math.maxInt(u32);
    for (0..16) |i| {
        const system = ansi256ToRgb(@intCast(i));
        const d = colorDistance(r, g, b, system.r, system.g, system.b);
        if (d < best_dist) {
            best_dist = d;
            best = @intCast(i);
        }
    }
    return best;
}

const ansi16_foreground_styles = [16][]const u8{
    "\x1b[30m", "\x1b[31m", "\x1b[32m", "\x1b[33m", "\x1b[34m", "\x1b[35m", "\x1b[36m", "\x1b[37m",
    "\x1b[90m", "\x1b[91m", "\x1b[92m", "\x1b[93m", "\x1b[94m", "\x1b[95m", "\x1b[96m", "\x1b[97m",
};

/// Static basic SGR foreground (30-37, 90-97) for a system color index.
pub fn ansi16ForegroundStyle(index: u4) []const u8 {
    return ansi16_foreground_styles[index];
}

/// Inverse of the xterm-256 palette mapping: the 16 system colors use the
/// xterm defaults, then the 6x6x6 cube, then the grayscale ramp.
pub fn ansi256ToRgb(index: u8) Rgb {
    const system = [16]Rgb{
        .{ .r = 0, .g = 0, .b = 0 },       .{ .r = 205, .g = 0, .b = 0 },
        .{ .r = 0, .g = 205, .b = 0 },     .{ .r = 205, .g = 205, .b = 0 },
        .{ .r = 0, .g = 0, .b = 238 },     .{ .r = 205, .g = 0, .b = 205 },
        .{ .r = 0, .g = 205, .b = 205 },   .{ .r = 229, .g = 229, .b = 229 },
        .{ .r = 127, .g = 127, .b = 127 }, .{ .r = 255, .g = 0, .b = 0 },
        .{ .r = 0, .g = 255, .b = 0 },     .{ .r = 255, .g = 255, .b = 0 },
        .{ .r = 92, .g = 92, .b = 255 },   .{ .r = 255, .g = 0, .b = 255 },
        .{ .r = 0, .g = 255, .b = 255 },   .{ .r = 255, .g = 255, .b = 255 },
    };
    if (index < 16) return system[index];
    if (index >= 232) {
        const level: u8 = 8 + (index - 232) * 10;
        return .{ .r = level, .g = level, .b = level };
    }
    const cube = index - 16;
    return .{
        .r = cube_levels[cube / 36],
        .g = cube_levels[(cube / 6) % 6],
        .b = cube_levels[cube % 6],
    };
}

/// Extracts the last foreground color an SGR style string sets (`38;5;N`,
/// `38;2;R;G;B`, or a basic 30-37/90-97 code). Null when it sets none.
pub fn sgrForegroundRgb(sgr: []const u8) ?Rgb {
    var result: ?Rgb = null;
    var rest = sgr;
    while (std.mem.indexOf(u8, rest, "\x1b[")) |start| {
        const body_start = start + 2;
        const end = std.mem.indexOfScalarPos(u8, rest, body_start, 'm') orelse break;
        var params: [8]u16 = undefined;
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, rest[body_start..end], ';');
        while (it.next()) |part| {
            if (count == params.len) break;
            params[count] = std.fmt.parseInt(u16, part, 10) catch 0;
            count += 1;
        }
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const p = params[i];
            if (p == 38 and i + 2 < count and params[i + 1] == 5) {
                result = ansi256ToRgb(@intCast(@min(params[i + 2], 255)));
                i += 2;
            } else if (p == 38 and i + 4 < count and params[i + 1] == 2) {
                result = .{
                    .r = @intCast(@min(params[i + 2], 255)),
                    .g = @intCast(@min(params[i + 3], 255)),
                    .b = @intCast(@min(params[i + 4], 255)),
                };
                i += 4;
            } else if (p >= 30 and p <= 37) {
                result = ansi256ToRgb(@intCast(p - 30));
            } else if (p >= 90 and p <= 97) {
                result = ansi256ToRgb(@intCast(p - 90 + 8));
            }
        }
        rest = rest[end + 1 ..];
    }
    return result;
}

test "ansi256ToRgb round-trips the cube and grayscale ramp" {
    for ([_]u8{ 16, 21, 71, 167, 196, 231, 232, 245, 252, 255 }) |index| {
        const rgb = ansi256ToRgb(index);
        try std.testing.expectEqual(index, rgbToAnsi256(rgb.r, rgb.g, rgb.b));
    }
}

test "sgrForegroundRgb reads indexed, truecolor, and basic foregrounds" {
    try std.testing.expectEqual(ansi256ToRgb(252), sgrForegroundRgb("\x1b[38;5;252m").?);
    try std.testing.expectEqual(Rgb{ .r = 48, .g = 164, .b = 108 }, sgrForegroundRgb("\x1b[1;38;2;48;164;108m").?);
    try std.testing.expectEqual(ansi256ToRgb(1), sgrForegroundRgb("\x1b[31m").?);
    try std.testing.expect(sgrForegroundRgb("\x1b[1m") == null);
}

const SlotSpec = struct {
    fg: ?Rgb = null,
    bg: ?Rgb = null,
    bold: bool = false,
    italic: bool = false,
};

const ColorDepth = enum { truecolor, ansi256, ansi16 };

fn parseDepth(truecolor: bool) ColorDepth {
    if (color_support == .ansi16) return .ansi16;
    return if (truecolor) .truecolor else .ansi256;
}

fn parseSupport(options: ParseOptions) ColorSupport {
    return switch (color_support) {
        .full => if (options.truecolor) .full else .ansi256,
        else => color_support,
    };
}

fn slotDepth(options: ParseOptions) ColorDepth {
    return parseDepth(parseSupport(options) == .full);
}

fn writeColorParam(writer: *std.Io.Writer, prefix: []const u8, rgb: Rgb, depth: ColorDepth) !void {
    switch (depth) {
        .truecolor => try writer.print("{s};2;{d};{d};{d}", .{ prefix, rgb.r, rgb.g, rgb.b }),
        .ansi256 => try writer.print("{s};5;{d}", .{ prefix, rgbToAnsi256(rgb.r, rgb.g, rgb.b) }),
        .ansi16 => {
            // Basic 30-37/90-97 foregrounds and 40-47/100-107 backgrounds.
            const index = rgbToAnsi16(rgb.r, rgb.g, rgb.b);
            const base: u8 = if (std.mem.eql(u8, prefix, "48")) 40 else 30;
            try writer.print("{d}", .{base + index % 8 + (if (index >= 8) @as(u8, 60) else 0)});
        },
    }
}

/// True when an SGR open sets the given parameter ("1" bold, "3" italic, "48"
/// background), parsed from the parameter list rather than substring matched.
/// Handles slots built from multiple concatenated SGR escapes.
pub fn sgrHasParam(open: []const u8, param: []const u8) bool {
    var rest = open;
    while (std.mem.find(u8, rest, "\x1b[")) |start| {
        const after = rest[start + 2 ..];
        const end = std.mem.findScalar(u8, after, 'm') orelse return false;
        var it = std.mem.splitScalar(u8, after[0..end], ';');
        var skip: usize = 0;
        while (it.next()) |part| {
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            if (std.mem.eql(u8, part, "38") or std.mem.eql(u8, part, "48")) {
                if (std.mem.eql(u8, part, param)) return true;
                // Color introducer: 5;n consumes one parameter, 2;r;g;b three.
                // Skipping keeps RGB triples from reading as bold/italic.
                const mode = it.next() orelse break;
                if (std.mem.eql(u8, mode, "2")) {
                    skip = 3;
                } else if (std.mem.eql(u8, mode, "5")) {
                    skip = 1;
                }
                continue;
            }
            if (std.mem.eql(u8, part, param)) return true;
        }
        rest = after[end + 1 ..];
    }
    return false;
}

/// True when an SGR open sets a basic 40-47 or 100-107 background, the form
/// 16-color custom themes resolve to. Extended color arguments are skipped.
fn sgrHasBasicBackground(open: []const u8) bool {
    var rest = open;
    while (std.mem.find(u8, rest, "\x1b[")) |start| {
        const after = rest[start + 2 ..];
        const end = std.mem.findScalar(u8, after, 'm') orelse return false;
        var it = std.mem.splitScalar(u8, after[0..end], ';');
        while (it.next()) |part| {
            if (std.mem.eql(u8, part, "38") or std.mem.eql(u8, part, "48")) {
                const mode = it.next() orelse break;
                const skip: usize = if (std.mem.eql(u8, mode, "2")) 3 else if (std.mem.eql(u8, mode, "5")) 1 else 0;
                for (0..skip) |_| _ = it.next();
                continue;
            }
            const value = std.fmt.parseInt(u8, part, 10) catch continue;
            if ((value >= 40 and value <= 47) or (value >= 100 and value <= 107)) return true;
        }
        rest = after[end + 1 ..];
    }
    return false;
}

/// The closing sequence that fully neutralizes an SGR open: always resets the
/// foreground, and resets background, bold, and italic only when the open set
/// them. Builtin fg-only slots keep their historical one-escape close.
pub fn closingFor(open: []const u8) []const u8 {
    const has_bg = sgrHasParam(open, "48") or sgrHasBasicBackground(open);
    const has_bold = sgrHasParam(open, "1");
    const has_italic = sgrHasParam(open, "3");
    if (has_bg) {
        if (has_bold and has_italic) return "\x1b[39m\x1b[49m\x1b[22m\x1b[23m";
        if (has_bold) return "\x1b[39m\x1b[49m\x1b[22m";
        if (has_italic) return "\x1b[39m\x1b[49m\x1b[23m";
        return "\x1b[39m\x1b[49m";
    }
    if (has_bold and has_italic) return "\x1b[39m\x1b[22m\x1b[23m";
    if (has_bold) return "\x1b[39m\x1b[22m";
    if (has_italic) return "\x1b[39m\x1b[23m";
    return "\x1b[39m";
}

/// Renders a slot style as one SGR escape. Caller owns the returned slice.
fn slotEscapeChecked(alloc: std.mem.Allocator, spec: SlotSpec, depth: ColorDepth) ParseError![]u8 {
    return slotEscape(alloc, spec, depth) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Writer.Allocating reports allocation failure as WriteFailed in 0.16.
        error.WriteFailed => error.OutOfMemory,
    };
}

fn slotEscape(alloc: std.mem.Allocator, spec: SlotSpec, depth: ColorDepth) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    const writer = &out.writer;
    try writer.writeAll("\x1b[");
    if (spec.bold) try writer.writeAll("1;");
    if (spec.italic) try writer.writeAll("3;");
    if (spec.fg) |fg| try writeColorParam(writer, "38", fg, depth);
    if (spec.bg) |bg| {
        if (spec.fg != null or spec.bold or spec.italic) try writer.writeByte(';');
        try writeColorParam(writer, "48", bg, depth);
    }
    try writer.writeByte('m');
    return out.toOwnedSlice();
}

// --- theme.json parsing ---

pub const max_theme_bytes: usize = 1024 * 1024;

pub const ParseError = error{ InvalidTheme, OutOfMemory };
pub const ParseOptions = struct { truecolor: bool = true };

/// Parses a theme.json document, auto-detecting the native reirin slot schema and
/// the VS Code theme schema. Slots the file does not mention inherit from the
/// matching builtin variant, so partial themes compose with the reirin look.
///
/// The returned Theme borrows from `alloc`; themes are process-lifetime state,
/// so the caller keeps the allocation alive rather than freeing per theme.
pub fn parse(alloc: std.mem.Allocator, bytes: []const u8, options: ParseOptions) ParseError!Theme {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return error.InvalidTheme;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidTheme,
    };
    if (looksLikeVsCode(root)) return parseVsCode(alloc, root, options);
    return parseNative(alloc, root, options);
}

fn looksLikeVsCode(root: std.json.ObjectMap) bool {
    if (root.get("tokenColors")) |token_colors| {
        if (token_colors == .array) return true;
    }
    if (root.get("colors")) |colors| {
        if (colors == .object) {
            var it = colors.object.iterator();
            while (it.next()) |entry| {
                if (std.mem.findScalar(u8, entry.key_ptr.*, '.') != null) return true;
            }
        }
    }
    return false;
}

fn jsonString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

/// Maps JSON slot keys to Theme fields: field names minus a trailing
/// `_style` or `_open` ("divider", "inline_code"). Unknown keys are ignored
/// so newer theme files keep loading on older binaries.
fn assignSlotEscape(theme: *Theme, json_key: []const u8, escape: []const u8) void {
    const fields = @typeInfo(Theme).@"struct".fields;
    inline for (fields) |field| {
        if (field.type == []const u8 and !std.mem.eql(u8, field.name, "name")) {
            const stripped = comptime blk: {
                if (std.mem.endsWith(u8, field.name, "_style")) break :blk field.name[0 .. field.name.len - "_style".len];
                if (std.mem.endsWith(u8, field.name, "_open")) break :blk field.name[0 .. field.name.len - "_open".len];
                break :blk field.name;
            };
            if (std.mem.eql(u8, json_key, stripped)) {
                @field(theme, field.name) = escape;
                return;
            }
        }
    }
}

fn parseSlotSpec(value: std.json.Value) ParseError!SlotSpec {
    return switch (value) {
        .string => |s| blk: {
            const parsed = parseHexColor(s) orelse return error.InvalidTheme;
            if (parsed.alpha != 0xff) return error.InvalidTheme;
            break :blk SlotSpec{ .fg = parsed.rgb };
        },
        .object => |object| blk: {
            var spec: SlotSpec = .{};
            if (object.get("fg")) |fg| {
                const parsed = parseHexColor(jsonString(fg) orelse return error.InvalidTheme) orelse return error.InvalidTheme;
                if (parsed.alpha != 0xff) return error.InvalidTheme;
                spec.fg = parsed.rgb;
            }
            if (object.get("bg")) |bg| {
                const parsed = parseHexColor(jsonString(bg) orelse return error.InvalidTheme) orelse return error.InvalidTheme;
                if (parsed.alpha != 0xff) return error.InvalidTheme;
                spec.bg = parsed.rgb;
            }
            if (object.get("bold")) |bold| {
                if (bold != .bool) return error.InvalidTheme;
                spec.bold = bold.bool;
            }
            if (object.get("italic")) |italic| {
                if (italic != .bool) return error.InvalidTheme;
                spec.italic = italic.bool;
            }
            if (spec.fg == null and spec.bg == null) return error.InvalidTheme;
            break :blk spec;
        },
        else => error.InvalidTheme,
    };
}

fn applySlot(theme: *Theme, alloc: std.mem.Allocator, json_key: []const u8, spec: SlotSpec, options: ParseOptions) ParseError!void {
    if (std.mem.eql(u8, json_key, "diff_added_marker") or std.mem.eql(u8, json_key, "diff_removed_marker")) {
        // Markers resolve both capability forms from one color so the
        // terminal picks at render time, matching the builtin contract.
        const fg = spec.fg orelse return error.InvalidTheme;
        if (spec.bg != null or spec.bold or spec.italic) return error.InvalidTheme;
        // Under the 16-color switch both forms quantize to basic colors.
        const truecolor = try slotEscapeChecked(alloc, .{ .fg = fg }, parseDepth(true));
        const fallback = try slotEscapeChecked(alloc, .{ .fg = fg }, parseDepth(false));
        if (json_key[5] == 'a') {
            theme.diff_added_marker_truecolor = truecolor;
            theme.diff_added_marker_fallback = fallback;
        } else {
            theme.diff_removed_marker_truecolor = truecolor;
            theme.diff_removed_marker_fallback = fallback;
        }
        return;
    }
    if (std.mem.eql(u8, json_key, "surface_subtle_bg") or std.mem.eql(u8, json_key, "surface_code_bg")) {
        if (parseSupport(options) == .ansi16 or parseSupport(options) == .none) return;
        const bg = spec.bg orelse spec.fg orelse return error.InvalidTheme;
        assignSlotEscape(theme, json_key, try slotEscapeChecked(alloc, .{ .bg = bg }, slotDepth(options)));
        return;
    }
    assignSlotEscape(theme, json_key, try slotEscapeChecked(alloc, spec, slotDepth(options)));
}

fn parseNative(alloc: std.mem.Allocator, root: std.json.ObjectMap, options: ParseOptions) ParseError!Theme {
    var light = false;
    if (root.get("type")) |type_value| {
        const type_string = jsonString(type_value) orelse return error.InvalidTheme;
        if (std.ascii.eqlIgnoreCase(type_string, "light")) {
            light = true;
        } else if (!std.ascii.eqlIgnoreCase(type_string, "dark")) {
            return error.InvalidTheme;
        }
    }
    var theme = builtinFor(light, parseSupport(options));
    if (root.get("name")) |name_value| {
        const name = jsonString(name_value) orelse return error.InvalidTheme;
        if (name.len == 0) return error.InvalidTheme;
        theme.name = try mem_utils.dupe(alloc, name);
    }
    if (root.get("colors")) |colors_value| {
        if (colors_value != .object) return error.InvalidTheme;
        var it = colors_value.object.iterator();
        while (it.next()) |entry| {
            const spec = try parseSlotSpec(entry.value_ptr.*);
            try applySlot(&theme, alloc, entry.key_ptr.*, spec, options);
        }
    }
    if (root.get("syntax")) |syntax_value| {
        switch (syntax_value) {
            .object => |syntax_object| try applySyntax(&theme, alloc, syntax_object, options),
            .bool => |enabled| theme.syntax.enabled = enabled,
            else => return error.InvalidTheme,
        }
    }
    return theme;
}

fn applySyntax(theme: *Theme, alloc: std.mem.Allocator, syntax: std.json.ObjectMap, options: ParseOptions) ParseError!void {
    var it = syntax.iterator();
    while (it.next()) |entry| {
        const spec = try parseSlotSpec(entry.value_ptr.*);
        const resolved = try slotEscapeChecked(alloc, spec, slotDepth(options));
        if (std.mem.eql(u8, entry.key_ptr.*, "keyword")) {
            theme.syntax.keyword_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "string")) {
            theme.syntax.string_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "number")) {
            theme.syntax.number_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "comment")) {
            theme.syntax.comment_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "function")) {
            theme.syntax.function_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "variable")) {
            theme.syntax.variable_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "operator")) {
            theme.syntax.operator_style = resolved;
        }
    }
}

// --- VS Code theme schema ---

const VsCodeSlot = struct {
    key: []const u8,
    sources: []const []const u8,
    bold: bool = false,
};

/// Maps editor workbench colors onto reirin chrome slots. Unmapped slots inherit
/// the builtin variant, which keeps reirin's neutral layout under editor themes.
/// Choice slots stay foreground only: the editor's focus color becomes the
/// accent that marks the current choice, and a caret carries the selection.
const vscode_slot_map = [_]VsCodeSlot{
    .{ .key = "divider", .sources = &.{ "editorLineNumber.foreground", "panel.border" } },
    .{ .key = "hint", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "statusline", .sources = &.{ "statusBar.foreground", "editor.foreground", "foreground" } },
    .{ .key = "tag", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "subtitle", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "system_notice_label", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "system_notice_text", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "dim", .sources = &.{ "editorLineNumber.foreground", "editor.foreground", "foreground" } },
    // No foreground fallbacks: a link that matches body text stops reading as a link.
    .{ .key = "link", .sources = &.{"textLink.foreground"} },
    .{ .key = "warning", .sources = &.{ "editorWarning.foreground", "terminal.ansiYellow" } },
    .{ .key = "green", .sources = &.{"terminal.ansiGreen"} },
    .{ .key = "red", .sources = &.{"terminal.ansiRed"} },
    .{ .key = "diff_added", .sources = &.{ "editorGutter.addedBackground", "terminal.ansiGreen" } },
    .{ .key = "diff_removed", .sources = &.{ "editorGutter.deletedBackground", "terminal.ansiRed" } },
    .{ .key = "diff_added_marker", .sources = &.{ "editorGutter.addedBackground", "terminal.ansiGreen" } },
    .{ .key = "diff_removed_marker", .sources = &.{ "editorGutter.deletedBackground", "terminal.ansiRed" } },
    .{ .key = "approval_button_active", .sources = &.{ "focusBorder", "button.background", "terminal.ansiCyan" } },
    .{ .key = "approval_button_inactive", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "selected_completion", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "permission_auto", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "user_card_marker", .sources = &.{ "editorLineNumber.foreground", "editor.foreground", "foreground" } },
    .{ .key = "user_card_accent", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "inline_code", .sources = &.{ "terminal.ansiCyan", "editor.foreground", "foreground" } },
    .{ .key = "task_completed", .sources = &.{ "terminal.ansiGreen", "editor.foreground", "foreground" } },
    .{ .key = "tool_stdout", .sources = &.{ "terminal.foreground", "editor.foreground", "foreground" } },
    .{ .key = "tool_stderr", .sources = &.{ "editorWarning.foreground", "terminal.foreground", "editor.foreground" } },
};

const vscode_syntax_scopes = [_]struct { slot: []const u8, scope: []const u8 }{
    .{ .slot = "keyword", .scope = "keyword" },
    .{ .slot = "string", .scope = "string" },
    .{ .slot = "number", .scope = "constant.numeric" },
    .{ .slot = "comment", .scope = "comment" },
    .{ .slot = "function", .scope = "entity.name.function" },
    .{ .slot = "variable", .scope = "variable" },
    .{ .slot = "operator", .scope = "keyword.operator" },
};

fn vscodeColor(colors: ?std.json.ObjectMap, sources: []const []const u8, bg: Rgb) ?Rgb {
    const map = colors orelse return null;
    for (sources) |key| {
        if (map.get(key)) |value| {
            if (jsonString(value)) |s| {
                if (parseHexColor(s)) |parsed| return blendOver(parsed.rgb, parsed.alpha, bg);
            }
        }
    }
    return null;
}

const ScopeMatch = struct { rgb: Rgb, bold: bool, italic: bool };

/// Finds the best TextMate scope match for one of reirin's syntax slots. Exact
/// scope beats a dotted prefix match; on a tie the later entry wins, matching
/// VS Code's override order. Compound (space-separated) selectors are skipped.
fn tokenColorMatch(token_colors: []const std.json.Value, want: []const u8, bg: Rgb) ?ScopeMatch {
    var best_score: u8 = 0;
    var best: ?ScopeMatch = null;
    for (token_colors) |entry| {
        if (entry != .object) continue;
        const settings = switch (entry.object.get("settings") orelse continue) {
            .object => |object| object,
            else => continue,
        };
        const foreground = blk: {
            const value = settings.get("foreground") orelse break :blk null;
            const s = jsonString(value) orelse break :blk null;
            const parsed = parseHexColor(s) orelse break :blk null;
            break :blk blendOver(parsed.rgb, parsed.alpha, bg);
        } orelse continue;

        var score: u8 = 0;
        switch (entry.object.get("scope") orelse continue) {
            .string => |s| score = scopeAlternativesScore(s, want),
            .array => |items| {
                for (items.items) |item| {
                    const s = jsonString(item) orelse continue;
                    score = @max(score, scopeAlternativesScore(s, want));
                }
            },
            else => continue,
        }
        if (score == 0 or score < best_score) continue;

        var bold = false;
        var italic = false;
        if (settings.get("fontStyle")) |font_style| {
            if (jsonString(font_style)) |s| {
                bold = std.mem.find(u8, s, "bold") != null;
                italic = std.mem.find(u8, s, "italic") != null;
            }
        }
        best_score = score;
        best = .{ .rgb = foreground, .bold = bold, .italic = italic };
    }
    return best;
}

fn scopeAlternativesScore(scopes: []const u8, want: []const u8) u8 {
    var best: u8 = 0;
    var it = std.mem.splitScalar(u8, scopes, ',');
    while (it.next()) |part| {
        const alt = std.mem.trim(u8, part, " \t");
        if (std.mem.findScalar(u8, alt, ' ') != null) continue;
        if (std.mem.eql(u8, alt, want)) {
            best = @max(best, 2);
        } else if (std.mem.startsWith(u8, alt, want) and alt.len > want.len and alt[want.len] == '.') {
            best = @max(best, 1);
        }
    }
    return best;
}

fn parseVsCode(alloc: std.mem.Allocator, root: std.json.ObjectMap, options: ParseOptions) ParseError!Theme {
    const colors: ?std.json.ObjectMap = switch (root.get("colors") orelse .null) {
        .object => |object| object,
        else => null,
    };

    const declared_bg = vscodeColor(colors, &.{"editor.background"}, .{ .r = 0, .g = 0, .b = 0 });
    var light = false;
    if (root.get("type")) |type_value| {
        const type_string = jsonString(type_value) orelse return error.InvalidTheme;
        if (std.ascii.eqlIgnoreCase(type_string, "light") or std.ascii.eqlIgnoreCase(type_string, "hc-light")) {
            light = true;
        } else if (std.ascii.eqlIgnoreCase(type_string, "dark") or std.ascii.eqlIgnoreCase(type_string, "hc")) {
            light = false;
        } else {
            return error.InvalidTheme;
        }
    } else if (declared_bg) |bg| {
        const luminance = (@as(u32, bg.r) * 299 + @as(u32, bg.g) * 587 + @as(u32, bg.b) * 114) / 1000;
        light = luminance >= 128;
    }

    // Alpha-bearing workbench colors composite over the editor background,
    // matching how the editor itself renders them.
    const blend_bg = declared_bg orelse if (light) Rgb{ .r = 0xff, .g = 0xff, .b = 0xff } else Rgb{ .r = 0, .g = 0, .b = 0 };

    var theme = builtinFor(light, parseSupport(options));
    if (root.get("name")) |name_value| {
        if (jsonString(name_value)) |name| {
            if (name.len > 0) theme.name = try mem_utils.dupe(alloc, name);
        }
    }

    for (vscode_slot_map) |mapping| {
        const fg = vscodeColor(colors, mapping.sources, blend_bg) orelse continue;
        try applySlot(&theme, alloc, mapping.key, .{ .fg = fg, .bold = mapping.bold }, options);
    }

    if (root.get("tokenColors")) |token_colors| {
        if (token_colors == .array) {
            inline for (vscode_syntax_scopes) |target| {
                if (tokenColorMatch(token_colors.array.items, target.scope, blend_bg)) |match| {
                    const resolved = try slotEscapeChecked(alloc, .{ .fg = match.rgb, .bold = match.bold, .italic = match.italic }, slotDepth(options));
                    @field(theme.syntax, target.slot ++ "_style") = resolved;
                }
            }
        }
    }
    return theme;
}

// --- Loading from ~/.reirin/themes ---

pub const LoadError = error{ InvalidName, ThemeNotFound, InvalidTheme, OutOfMemory };

/// Returns the sibling variant name for the common `-dark` / `-light`
/// (or `_dark` / `_light`) file naming convention, so a pinned theme can
/// follow the terminal's detected mode: github-dark -> github-light.
/// Returns null when the name carries no recognizable variant suffix.
pub fn siblingName(alloc: std.mem.Allocator, name: []const u8, want_light: bool) !?[]const u8 {
    const suffixes = [_][]const u8{ "-dark", "-light", "_dark", "_light" };
    for (suffixes) |suffix| {
        if (name.len <= suffix.len) continue;
        const tail = name[name.len - suffix.len ..];
        if (!std.ascii.eqlIgnoreCase(tail, suffix)) continue;
        const is_light_suffix = std.mem.find(u8, suffix, "light") != null;
        if (is_light_suffix == want_light) return null;
        const base = name[0 .. name.len - suffix.len];
        // Preserve the suffix capitalization style: GitHub_Light -> GitHub_Dark.
        const replacement: []const u8 = if (std.ascii.isUpper(tail[1]))
            (if (want_light) "Light" else "Dark")
        else
            (if (want_light) "light" else "dark");
        return try std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ base, suffix[0..1], replacement });
    }
    return null;
}

/// Resolves the named theme for the terminal's detected mode: loads it, swaps
/// to a sibling variant file (github-dark <-> github-light) when the variant
/// mismatches, and returns null to signal the builtin variant when neither
/// file fits. Used both at startup and on live terminal theme notifications.
pub fn resolveNamed(alloc: std.mem.Allocator, name: []const u8, terminal_light: bool, options: ParseOptions) LoadError!?Theme {
    const theme = loadNamed(alloc, name, options) catch |err| {
        telemetry.log(.err, "theme", .{}, "custom_theme_load_failed name_bytes={d} err={s}", .{ name.len, @errorName(err) });
        return null;
    };
    if (theme.light == terminal_light) return theme;
    if (try siblingName(alloc, name, terminal_light)) |sibling| {
        if (loadNamed(alloc, sibling, options)) |swapped| {
            if (swapped.light == terminal_light) {
                telemetry.log(.info, "theme", .{}, "theme_variant_swapped from_bytes={d} to_bytes={d}", .{ name.len, sibling.len });
                return swapped;
            }
            // A sibling whose declared variant also mismatches is a user file
            // error; fall through to the builtin rather than trusting it.
            telemetry.log(.warn, "theme", .{}, "theme_sibling_variant_mismatch name_bytes={d}", .{sibling.len});
        } else |err| {
            telemetry.log(.err, "theme", .{}, "theme_sibling_load_failed name_bytes={d} err={s}", .{ sibling.len, @errorName(err) });
        }
    }
    telemetry.log(.warn, "theme", .{}, "theme_variant_fallback name_bytes={d} terminal_light={s}", .{ name.len, if (terminal_light) "true" else "false" });
    return null;
}

/// Loads `~/.reirin/themes/<name>.json` and resolves it for the terminal's color
/// capability. The returned Theme is process-lifetime state allocated from
/// `alloc`; the caller keeps the allocation alive.
pub fn loadNamed(alloc: std.mem.Allocator, name: []const u8, options: ParseOptions) LoadError!Theme {
    if (name.len == 0 or name.len > 64) return error.InvalidName;
    for (name) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.';
        if (!ok) return error.InvalidName;
    }
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidName;

    const home = io_mod.getenv("HOME") orelse return error.ThemeNotFound;
    const dir_path = try std.fmt.allocPrint(alloc, "{s}/.reirin/themes", .{home});
    defer mem_utils.free(alloc, dir_path);
    var dir = std.Io.Dir.openDirAbsolute(io_mod.getIo(), dir_path, .{}) catch return error.ThemeNotFound;
    defer dir.close(io_mod.getIo());

    const file_name = try std.fmt.allocPrint(alloc, "{s}.json", .{name});
    defer mem_utils.free(alloc, file_name);
    var file = io_mod.openExistingRegularFile(dir, file_name, .read_only) catch return error.ThemeNotFound;
    defer file.close(io_mod.getIo());
    const stat = file.stat(io_mod.getIo()) catch return error.ThemeNotFound;
    if (stat.size > max_theme_bytes) return error.InvalidTheme;
    const bytes = io_mod.readFileToEnd(alloc, &file, max_theme_bytes) catch return error.ThemeNotFound;
    defer mem_utils.free(alloc, bytes);

    return parse(alloc, bytes, options);
}

test "parseHexColor accepts the hex forms VS Code themes use" {
    const short = parseHexColor("#fff").?;
    try std.testing.expectEqual(@as(u8, 0xff), short.rgb.r);
    try std.testing.expectEqual(@as(u8, 0xff), short.alpha);

    const full = parseHexColor("#82D2CE").?;
    try std.testing.expectEqual(@as(u8, 0x82), full.rgb.r);
    try std.testing.expectEqual(@as(u8, 0xd2), full.rgb.g);
    try std.testing.expectEqual(@as(u8, 0xce), full.rgb.b);

    const alpha = parseHexColor("#F0F0F026").?;
    try std.testing.expectEqual(@as(u8, 0x26), alpha.alpha);

    try std.testing.expect(parseHexColor("fff") == null);
    try std.testing.expect(parseHexColor("#ff") == null);
    try std.testing.expect(parseHexColor("#fffff") == null);
    try std.testing.expect(parseHexColor("#gggggg") == null);
    try std.testing.expect(parseHexColor("") == null);
}

test "blendOver composites translucent colors onto a background" {
    const bg = Rgb{ .r = 0x18, .g = 0x18, .b = 0x18 };
    const solid = blendOver(.{ .r = 0xf0, .g = 0xf0, .b = 0xf0 }, 0xff, bg);
    try std.testing.expectEqual(@as(u8, 0xf0), solid.r);

    // 0x26/0xff of #F0F0F0 over #181818.
    const faint = blendOver(.{ .r = 0xf0, .g = 0xf0, .b = 0xf0 }, 0x26, bg);
    try std.testing.expect(faint.r > bg.r and faint.r < 0x40);
    try std.testing.expectEqual(faint.r, faint.g);
    try std.testing.expectEqual(faint.g, faint.b);
}

test "rgbToAnsi256 lands on the expected palette indexes" {
    try std.testing.expectEqual(@as(u8, 16), rgbToAnsi256(0, 0, 0));
    try std.testing.expectEqual(@as(u8, 231), rgbToAnsi256(255, 255, 255));
    try std.testing.expectEqual(@as(u8, 196), rgbToAnsi256(255, 0, 0));
    try std.testing.expectEqual(@as(u8, 46), rgbToAnsi256(0, 255, 0));
    try std.testing.expectEqual(@as(u8, 21), rgbToAnsi256(0, 0, 255));
    try std.testing.expectEqual(@as(u8, 244), rgbToAnsi256(0x80, 0x80, 0x80));
}

test "parse resolves a native theme overlay on the matching builtin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const doc =
        \\{
        \\  "name": "test-native",
        \\  "colors": {
        \\    "divider": "#ff0000",
        \\    "approval_button_active": { "fg": "#191c22", "bg": "#81a1c1", "bold": true },
        \\    "diff_added_marker": "#30a46c"
        \\  },
        \\  "syntax": { "keyword": "#82d2ce", "comment": { "fg": "#6a9955", "italic": true } }
        \\}
    ;
    const theme = try parse(alloc, doc, .{ .truecolor = true });
    try std.testing.expectEqualStrings("test-native", theme.name);
    try std.testing.expect(!theme.light);
    try std.testing.expectEqualStrings("\x1b[38;2;255;0;0m", theme.divider_style);
    try std.testing.expectEqualStrings("\x1b[1;38;2;25;28;34;48;2;129;161;193m", theme.approval_button_active_style);
    try std.testing.expectEqualStrings("\x1b[38;2;48;164;108m", theme.diff_added_marker_truecolor);
    try std.testing.expectEqualStrings(reirin_dark.diff_removed_marker_truecolor, theme.diff_removed_marker_truecolor);
    try std.testing.expectEqualStrings("\x1b[38;2;130;210;206m", theme.syntax.keyword_style);
    try std.testing.expectEqualStrings("\x1b[3;38;2;106;153;85m", theme.syntax.comment_style);
    // Untouched slots inherit the builtin variant.
    try std.testing.expectEqualStrings(reirin_dark.hint_style, theme.hint_style);
    try std.testing.expectEqualStrings(reirin_dark.syntax.string_style, theme.syntax.string_style);
}

test "parse honors native syntax switches, 256-color quantization, and an explicit VS Code type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const disabled = try parse(alloc, "{ \"name\": \"no-syntax\", \"syntax\": false }", .{ .truecolor = true });
    try std.testing.expect(!disabled.syntax.enabled);
    // Style slots keep the builtin defaults; the flag alone gates highlighting.
    try std.testing.expectEqualStrings(reirin_dark.syntax.keyword_style, disabled.syntax.keyword_style);
    const enabled = try parse(alloc, "{ \"name\": \"yes-syntax\", \"syntax\": true }", .{ .truecolor = true });
    try std.testing.expect(enabled.syntax.enabled);
    const object = try parse(alloc, "{ \"name\": \"obj-syntax\", \"syntax\": { \"keyword\": \"#ff0000\" } }", .{ .truecolor = true });
    try std.testing.expect(object.syntax.enabled);
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"syntax\": 3 }", .{ .truecolor = true }));

    const theme = try parse(alloc, "{ \"colors\": { \"divider\": \"#ff0000\", \"diff_added_marker\": \"#30a46c\" } }", .{ .truecolor = false });
    try std.testing.expectEqualStrings("\x1b[38;5;196m", theme.divider_style);
    try std.testing.expectEqualStrings("\x1b[38;2;48;164;108m", theme.diff_added_marker_truecolor);
    const fallback_n = rgbToAnsi256(0x30, 0xa4, 0x6c);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(alloc, "\x1b[38;5;{d}m", .{fallback_n}), theme.diff_added_marker_fallback);
    try std.testing.expectEqualStrings("\x1b[38;5;231m", theme.hint_style);
    try std.testing.expectEqualStrings("\x1b[48;5;236m", theme.surface_subtle_bg);

    // An explicit VS Code type field beats background luminance.
    const light = try parse(alloc, "{ \"type\": \"light\", \"colors\": { \"editor.background\": \"#181818\" } }", .{ .truecolor = true });
    try std.testing.expect(light.light);
    try std.testing.expectEqualStrings(reirin_light.dim_style, light.dim_style);
}

test "parse resolves a VS Code theme through the adapter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const doc =
        \\{
        \\  "name": "Test Dark",
        \\  "colors": {
        \\    "editor.background": "#181818",
        \\    "editor.foreground": "#F0F0F0",
        \\    "statusBar.foreground": "#F0F0F099",
        \\    "editorLineNumber.foreground": "#F0F0F05C",
        \\    "editorWarning.foreground": "#F1B467",
        \\    "terminal.ansiGreen": "#3FA266",
        \\    "terminal.ansiRed": "#FC6B83",
        \\    "button.background": "#81A1C1",
        \\    "button.foreground": "#191c22"
        \\  },
        \\  "tokenColors": [
        \\    { "scope": "keyword.operator", "settings": { "foreground": "#111111" } },
        \\    { "scope": "keyword", "settings": { "foreground": "#82D2CE" } },
        \\    { "scope": ["string", "markup"], "settings": { "foreground": "#A8CC7C" } },
        \\    { "scope": "comment markup.link", "settings": { "foreground": "#000000" } },
        \\    { "scope": "comment", "settings": { "foreground": "#6A9955", "fontStyle": "italic" } }
        \\  ]
        \\}
    ;
    const theme = try parse(alloc, doc, .{ .truecolor = true });
    try std.testing.expectEqualStrings("Test Dark", theme.name);
    try std.testing.expect(!theme.light); // inferred from editor.background, no type field
    try std.testing.expectEqualStrings("\x1b[38;2;240;240;240m", theme.hint_style);
    // Alpha colors blend over editor.background before resolution.
    const status_expected = blendOver(.{ .r = 0xf0, .g = 0xf0, .b = 0xf0 }, 0x99, .{ .r = 0x18, .g = 0x18, .b = 0x18 });
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(alloc, "\x1b[38;2;{d};{d};{d}m", .{ status_expected.r, status_expected.g, status_expected.b }), theme.statusline_style);
    try std.testing.expectEqualStrings("\x1b[38;2;241;180;103m", theme.warning_style);
    try std.testing.expectEqualStrings("\x1b[38;2;63;162;102m", theme.green_style);
    try std.testing.expectEqualStrings("\x1b[38;2;252;107;131m", theme.red_style);
    // The editor's button color becomes the foreground-only accent; the
    // inactive choice is plain editor text without a background.
    try std.testing.expectEqualStrings("\x1b[38;2;129;161;193m", theme.approval_button_active_style);
    try std.testing.expectEqualStrings("\x1b[38;2;240;240;240m", theme.approval_button_inactive_style);
    try std.testing.expectEqualStrings(theme.dim_style, theme.user_card_marker_style);
    const focused = try parse(alloc, "{ \"type\": \"dark\", \"colors\": { \"focusBorder\": \"#39C5CF\", \"button.background\": \"#81A1C1\" } }", .{ .truecolor = true });
    try std.testing.expectEqualStrings("\x1b[38;2;57;197;207m", focused.approval_button_active_style);
    // Exact scope beats prefix; later entries override at equal specificity;
    // compound selectors never fill a base slot.
    try std.testing.expectEqualStrings("\x1b[38;2;130;210;206m", theme.syntax.keyword_style);
    try std.testing.expectEqualStrings("\x1b[38;2;168;204;124m", theme.syntax.string_style);
    try std.testing.expectEqualStrings("\x1b[3;38;2;106;153;85m", theme.syntax.comment_style);
    // Unmapped scopes and slots inherit the builtin variant.
    try std.testing.expectEqualStrings(reirin_dark.syntax.number_style, theme.syntax.number_style);
}

test "parse rejects malformed themes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "not json", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "[]", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"type\": \"solarized\" }", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"colors\": { \"divider\": \"red\" } }", .{}));
    try std.testing.expectError(error.InvalidTheme, parse(alloc, "{ \"colors\": { \"divider\": { \"bold\": true } } }", .{}));
}

test "loadNamed validates the theme name before touching disk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var home: test_env.LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    for ([_][]const u8{ "", "../escape", "a/b", "..", ".", "a\\b", "x" ** 65 }) |name| {
        try std.testing.expectError(error.InvalidName, loadNamed(alloc, name, .{}));
    }
    try std.testing.expectError(error.ThemeNotFound, loadNamed(alloc, "missing-theme", .{}));
}

test "loadNamed resolves a theme from the isolated profile directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var home: test_env.LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    try test_env.writeTempFile(&home.tmp, ".reirin/themes/fixture.json", "{\"name\":\"Loaded fixture\",\"colors\":{\"divider\":\"#ff0000\"}}");
    const loaded = try loadNamed(arena.allocator(), "fixture", .{ .truecolor = true });
    try std.testing.expectEqualStrings("Loaded fixture", loaded.name);
    try std.testing.expectEqualStrings("\x1b[38;2;255;0;0m", loaded.divider_style);
}

test "siblingName maps variant suffixes for terminal-mode swaps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    try std.testing.expectEqualStrings("cursor-light", (try siblingName(alloc, "cursor-dark", true)).?);
    try std.testing.expectEqualStrings("cursor-dark", (try siblingName(alloc, "cursor-light", false)).?);
    try std.testing.expectEqualStrings("GitHub_Dark", (try siblingName(alloc, "GitHub_Light", false)).?);
    // Already on the wanted variant, or no recognizable suffix.
    try std.testing.expect((try siblingName(alloc, "cursor-dark", false)) == null);
    try std.testing.expect((try siblingName(alloc, "monokai", true)) == null);
    try std.testing.expect((try siblingName(alloc, "-dark", true)) == null);
}

test "sgrHasParam parses the parameter list exactly" {
    try std.testing.expect(sgrHasParam("\x1b[38;5;245m", "38"));
    try std.testing.expect(sgrHasParam("\x1b[1;38;2;1;2;3m", "38"));
    try std.testing.expect(sgrHasParam("\x1b[1;38;2;1;2;3m", "1"));
    try std.testing.expect(sgrHasParam("\x1b[3;48;5;240m", "48"));
    try std.testing.expect(sgrHasParam("\x1b[3;48;5;240m", "3"));
    // No prefix or substring confusion, and RGB triples are not attributes.
    try std.testing.expect(!sgrHasParam("\x1b[3;38;2;1;2;3m", "1"));
    try std.testing.expect(!sgrHasParam("\x1b[38;2;1;2;3m", "3"));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;245m", "3"));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;245m", "8"));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;245m", "48"));
    try std.testing.expect(!sgrHasParam("\x1b[39m", "38"));
    try std.testing.expect(!sgrHasParam("plain", "38"));
    try std.testing.expect(!sgrHasParam("\x1b[38;5;245", "38"));
}

test "closingFor resets exactly what the open set" {
    try std.testing.expectEqualStrings("\x1b[39m", closingFor(reirin_dark.hint_style));
    try std.testing.expectEqualStrings("\x1b[39m", closingFor(reirin_dark.inline_code_open));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[22m", closingFor(reirin_dark.tag_style));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[23m", closingFor("\x1b[3;38;2;1;2;3m"));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[22m\x1b[23m", closingFor("\x1b[1;3;38;2;1;2;3m"));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[49m\x1b[22m", closingFor("\x1b[1;38;5;235;48;5;255m"));
    try std.testing.expectEqualStrings("\x1b[39m\x1b[49m", closingFor("\x1b[48;5;239m\x1b[38;5;255m"));
    // Built-in choice styles are foreground only, so one escape closes them.
    try std.testing.expectEqualStrings("\x1b[39m", closingFor(reirin_dark.approval_button_active_style));
    try std.testing.expectEqualStrings("\x1b[39m", closingFor(reirin_light.approval_button_inactive_style));
}

test "classifyValue maps configured theme values" {
    try std.testing.expect(classifyValue("") == null);
    try std.testing.expect(classifyValue("light").? == .pin_light);
    try std.testing.expect(classifyValue("Dark").? == .pin_dark);
    try std.testing.expectEqualStrings("cursor-dark", classifyValue("cursor-dark").?.custom);
}

test "theme source copies the configured name and pin for live re-resolution" {
    defer setSource(null, false);

    // The donor buffer may be freed right after setSource; the source state
    // must not dangle (startup state is deinited before the event loop).
    const donated = try std.testing.allocator.dupe(u8, "cursor-dark");
    setSource(donated, false);
    std.testing.allocator.free(donated);
    try std.testing.expectEqualStrings("cursor-dark", sourceName().?);
    try std.testing.expect(!variantPinned());

    setSource(null, true);
    try std.testing.expect(sourceName() == null);
    try std.testing.expect(variantPinned());

    const too_long = "x" ** 65;
    setSource(too_long, false);
    try std.testing.expect(sourceName() == null);
}

test "parse maps the link color and split syntax scopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const vscode_doc =
        \\{
        \\  "type": "dark",
        \\  "colors": { "textLink.foreground": "#58A6FF" },
        \\  "tokenColors": [
        \\    { "scope": "keyword", "settings": { "foreground": "#82D2CE" } },
        \\    { "scope": "entity.name.function", "settings": { "foreground": "#D2A8FF" } },
        \\    { "scope": "variable.other", "settings": { "foreground": "#FFA657" } },
        \\    { "scope": "keyword.operator", "settings": { "foreground": "#FF7B72" } }
        \\  ]
        \\}
    ;
    const vscode = try parse(alloc, vscode_doc, .{ .truecolor = true });
    try std.testing.expectEqualStrings("\x1b[38;2;88;166;255m", vscode.link_style);
    try std.testing.expectEqualStrings("\x1b[38;2;210;168;255m", vscode.syntax.function_style);
    try std.testing.expectEqualStrings("\x1b[38;2;255;166;87m", vscode.syntax.variable_style);
    try std.testing.expectEqualStrings("\x1b[38;2;255;123;114m", vscode.syntax.operator_style);
    // Keyword keeps its own scope, not keyword.operator's.
    try std.testing.expectEqualStrings("\x1b[38;2;130;210;206m", vscode.syntax.keyword_style);

    const native = try parse(alloc, "{ \"colors\": { \"link\": \"#58A6FF\" }, \"syntax\": { \"function\": \"#D2A8FF\", \"variable\": \"#FFA657\", \"operator\": \"#FF7B72\" } }", .{ .truecolor = true });
    try std.testing.expectEqualStrings("\x1b[38;2;88;166;255m", native.link_style);
    try std.testing.expectEqualStrings("\x1b[38;2;210;168;255m", native.syntax.function_style);
    try std.testing.expectEqualStrings("\x1b[38;2;255;166;87m", native.syntax.variable_style);
    try std.testing.expectEqualStrings("\x1b[38;2;255;123;114m", native.syntax.operator_style);

    // A VS Code theme without textLink keeps the builtin link color.
    const no_link = try parse(alloc, "{ \"type\": \"dark\", \"colors\": {} }", .{ .truecolor = true });
    try std.testing.expectEqualStrings(reirin_dark.link_style, no_link.link_style);
}

test "ansi16 reduction maps RGB to system colors" {
    try std.testing.expectEqual(@as(u8, 0), rgbToAnsi16(0, 0, 0));
    try std.testing.expectEqual(@as(u8, 15), rgbToAnsi16(255, 255, 255));
    try std.testing.expectEqual(@as(u8, 9), rgbToAnsi16(255, 0, 0));
    try std.testing.expectEqual(@as(u8, 1), rgbToAnsi16(200, 10, 10));
    for (0..16) |i| {
        const rgb = ansi256ToRgb(@intCast(i));
        try std.testing.expectEqual(@as(u8, @intCast(i)), rgbToAnsi16(rgb.r, rgb.g, rgb.b));
    }
    try std.testing.expectEqualStrings("\x1b[31m", ansi16ForegroundStyle(1));
    try std.testing.expectEqualStrings("\x1b[96m", ansi16ForegroundStyle(14));
}

fn testHasExtendedColor(style: []const u8) bool {
    return sgrHasParam(style, "38") or sgrHasParam(style, "48");
}

test "the ansi16 switch quantizes parsed custom themes to basic colors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    defer setColorSupport(.full);
    setColorSupport(.ansi16);

    const native = try parse(alloc,
        \\{ "colors": { "divider": "#ff0000", "approval_button_active": { "fg": "#191c22", "bg": "#81a1c1", "bold": true }, "diff_added_marker": "#30a46c" },
        \\  "syntax": { "comment": { "fg": "#6a9955", "italic": true } } }
    , .{ .truecolor = true });
    try std.testing.expectEqualStrings("\x1b[91m", native.divider_style);
    try std.testing.expectEqualStrings("\x1b[1;30;100m", native.approval_button_active_style);
    try std.testing.expectEqualStrings("\x1b[39m\x1b[49m\x1b[22m", closingFor(native.approval_button_active_style));
    try std.testing.expectEqualStrings("\x1b[3;90m", native.syntax.comment_style);
    try std.testing.expectEqualStrings(native.diff_added_marker_truecolor, native.diff_added_marker_fallback);
    try std.testing.expect(!testHasExtendedColor(native.diff_added_marker_truecolor));
    // Untouched slots inherit the 16-color built-in.
    try std.testing.expectEqualStrings(reirin_dark_ansi16.hint_style, native.hint_style);

    // VS Code themes quantize their chrome to the same basic colors.
    const vscode = try parse(alloc, "{ \"type\": \"light\", \"colors\": { \"editor.foreground\": \"#1f2328\" } }", .{ .truecolor = false });
    try std.testing.expect(vscode.light);
    try std.testing.expectEqualStrings("\x1b[30m", vscode.hint_style);
}

test "paper palette resolves readable ink and quiet surfaces at each terminal depth" {
    const previous_theme = current();
    const previous_support = color_support;
    defer {
        activate(previous_theme);
        setColorSupport(previous_support);
    }
    for ([_]struct {
        light: bool,
        bg: Rgb,
        primary: Rgb,
        secondary: Rgb,
        tertiary: Rgb,
        accent: Rgb,
    }{
        .{ .light = false, .bg = .{ .r = 38, .g = 38, .b = 36 }, .primary = .{ .r = 250, .g = 249, .b = 245 }, .secondary = .{ .r = 194, .g = 192, .b = 182 }, .tertiary = .{ .r = 156, .g = 154, .b = 146 }, .accent = .{ .r = 220, .g = 129, .b = 99 } },
        .{ .light = true, .bg = .{ .r = 250, .g = 249, .b = 245 }, .primary = .{ .r = 20, .g = 20, .b = 19 }, .secondary = .{ .r = 61, .g = 61, .b = 58 }, .tertiary = .{ .r = 108, .g = 107, .b = 102 }, .accent = .{ .r = 168, .g = 82, .b = 54 } },
    }) |variant| {
        setColorSupport(.full);
        const theme = builtin(variant.light);
        activate(theme);
        try std.testing.expectEqual(variant.primary, sgrForegroundRgb(roleStyle(.primary)).?);
        try std.testing.expectEqual(variant.secondary, sgrForegroundRgb(roleStyle(.secondary)).?);
        try std.testing.expectEqual(variant.tertiary, sgrForegroundRgb(roleStyle(.tertiary)).?);
        try std.testing.expectEqual(variant.accent, sgrForegroundRgb(roleStyle(.accent)).?);
        try std.testing.expectEqualStrings(if (variant.light) "\x1b[38;2;75;117;71m" else "\x1b[38;2;141;179;131m", roleStyle(.success));
        try std.testing.expectEqualStrings(if (variant.light) "\x1b[38;2;143;92;14m" else "\x1b[38;2;216;162;74m", roleStyle(.warning));
        try std.testing.expectEqualStrings(if (variant.light) "\x1b[38;2;178;58;46m" else "\x1b[38;2;225;125;113m", roleStyle(.err));
        for ([_]Rgb{ variant.primary, variant.secondary, variant.tertiary, variant.accent }) |fg| {
            const a = relativeLuminance(fg);
            const b = relativeLuminance(variant.bg);
            try std.testing.expect((@max(a, b) + 0.05) / (@min(a, b) + 0.05) >= 4.5);
        }
        try std.testing.expectEqualStrings(roleStyle(.primary), roleStyle(.code));
        try std.testing.expectEqualStrings(roleStyle(.success), theme.syntax.string_style);
        try std.testing.expectEqualStrings(roleStyle(.warning), theme.syntax.number_style);
        try std.testing.expectEqualStrings(roleStyle(.accent), theme.syntax.keyword_style);
        try std.testing.expect(sgrHasParam(theme.syntax.comment_style, "3"));
        try std.testing.expect(std.mem.startsWith(u8, theme.surface_subtle_bg, "\x1b[48;2;"));
        try std.testing.expect(std.mem.startsWith(u8, theme.surface_code_bg, "\x1b[48;2;"));

        setColorSupport(.ansi256);
        const indexed = builtin(variant.light);
        try std.testing.expectEqualStrings(if (variant.light) "\x1b[38;5;233m" else "\x1b[38;5;231m", indexed.hint_style);
        try std.testing.expectEqualStrings(if (variant.light) "\x1b[38;5;130m" else "\x1b[38;5;173m", indexed.approval_button_active_style);
        try std.testing.expect(std.mem.startsWith(u8, indexed.surface_code_bg, "\x1b[48;5;"));

        setColorSupport(.ansi16);
        const basic = builtin(variant.light);
        try std.testing.expectEqualStrings(if (variant.light) "\x1b[31m" else "\x1b[33m", basic.approval_button_active_style);
        try std.testing.expect(!testHasExtendedColor(basic.syntax.comment_style));
        try std.testing.expectEqualStrings("", basic.surface_subtle_bg);
        try std.testing.expectEqualStrings("", basic.surface_code_bg);

        setColorSupport(.none);
        const plain = builtin(variant.light);
        try std.testing.expectEqualStrings("", plain.hint_style);
        try std.testing.expectEqualStrings("", plain.syntax.comment_style);
        try std.testing.expectEqualStrings("", plain.surface_subtle_bg);
        try std.testing.expectEqualStrings("", plain.surface_code_bg);
        try std.testing.expectEqualStrings("", roleStyle(.err));
    }
}

fn relativeLuminance(rgb: Rgb) f64 {
    const channels = [_]u8{ rgb.r, rgb.g, rgb.b };
    const weights = [_]f64{ 0.2126, 0.7152, 0.0722 };
    var luminance: f64 = 0;
    for (channels, weights) |channel, weight| {
        const value = @as(f64, @floatFromInt(channel)) / 255;
        luminance += weight * (if (value <= 0.04045) value / 12.92 else std.math.pow(f64, (value + 0.055) / 1.055, 2.4));
    }
    return luminance;
}
