const std = @import("std");
const user_message_card = @import("../assistant/user_message_card.zig");
const ColorCapability = @import("../motion/spec.zig").ColorCapability;

pub const Rgb = user_message_card.Rgb;

pub const Background = struct {
    light: bool,
    rgb: Rgb,
};

pub fn parseOsc11Response(bytes: []const u8) ?Background {
    const prefix = "\x1b]11;rgb:";
    if (!std.mem.startsWith(u8, bytes, prefix)) return null;

    const rgb_end = if (std.mem.endsWith(u8, bytes, "\x1b\\"))
        bytes.len - 2
    else if (std.mem.endsWith(u8, bytes, "\x07"))
        bytes.len - 1
    else
        return null;
    if (rgb_end <= prefix.len) return null;

    var components: [3]u32 = undefined;
    var it = std.mem.splitScalar(u8, bytes[prefix.len..rgb_end], '/');
    for (&components) |*component| {
        const part = it.next() orelse return null;
        component.* = normalizeOsc11Component(part) orelse return null;
    }
    if (it.next() != null) return null;

    const luminance = (components[0] * 299 + components[1] * 587 + components[2] * 114) / 1000;
    return .{
        .light = luminance > 32768,
        .rgb = .{
            .r = @intCast(components[0] >> 8),
            .g = @intCast(components[1] >> 8),
            .b = @intCast(components[2] >> 8),
        },
    };
}

/// Whether 24-bit `38;2` colors render exactly. The rules apply in order:
/// 1. COLORTERM naming truecolor or 24bit is explicit evidence and wins.
/// 2. Terminal.app quantizes 38;2 colors itself, so its TERM_PROGRAM says no.
/// 3. A set TERM without `256color`/`direct` advertises only the 16 system
///    colors, so it says no; `ColorCapability.detect` then selects ansi16.
/// 4. Otherwise (TERM unset or naming 256color/direct) assume truecolor:
///    mainstream emulators render RGB exactly but often lose COLORTERM, e.g.
///    over SSH.
pub fn truecolorSupportedForValues(colorterm: ?[]const u8, term_program: ?[]const u8, term: ?[]const u8) bool {
    if (colorterm) |value| {
        if (std.mem.find(u8, value, "truecolor") != null) return true;
        if (std.mem.find(u8, value, "24bit") != null) return true;
    }
    if (term_program) |value| {
        if (std.mem.eql(u8, value, "Apple_Terminal")) return false;
    }
    if (term) |value| {
        if (!ColorCapability.termNamesExtendedColor(value)) return false;
    }
    return true;
}

test "truecolorSupportedForValues ranks COLORTERM, Apple Terminal, and TERM color depth" {
    const cases = [_]struct { colorterm: ?[]const u8, program: ?[]const u8, term: ?[]const u8, truecolor: bool }{
        // COLORTERM wins over program name and TERM.
        .{ .colorterm = "truecolor", .program = "Apple_Terminal", .term = null, .truecolor = true },
        .{ .colorterm = "truecolor", .program = null, .term = "xterm", .truecolor = true },
        .{ .colorterm = "24bit", .program = null, .term = "xterm", .truecolor = true },
        // Apple Terminal degrades without COLORTERM.
        .{ .colorterm = null, .program = "Apple_Terminal", .term = null, .truecolor = false },
        .{ .colorterm = null, .program = "Apple_Terminal", .term = "xterm-256color", .truecolor = false },
        // Unknown terminals default to truecolor.
        .{ .colorterm = null, .program = null, .term = null, .truecolor = true },
        .{ .colorterm = null, .program = "ghostty", .term = null, .truecolor = true },
        .{ .colorterm = null, .program = null, .term = "xterm-256color", .truecolor = true },
        .{ .colorterm = null, .program = null, .term = "xterm-direct", .truecolor = true },
        // A TERM advertising only 16 colors denies truecolor.
        .{ .colorterm = null, .program = null, .term = "xterm", .truecolor = false },
        .{ .colorterm = null, .program = null, .term = "linux", .truecolor = false },
        // A COLORTERM that names neither truecolor nor 24bit is not evidence.
        .{ .colorterm = "yes", .program = "ghostty", .term = "screen", .truecolor = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.truecolor, truecolorSupportedForValues(case.colorterm, case.program, case.term));
    }
}

pub fn parseColorFgBgLight(colorfgbg: []const u8) bool {
    var last_semi: ?usize = null;
    for (colorfgbg, 0..) |byte, i| {
        if (byte == ';') last_semi = i;
    }
    const bg_str = if (last_semi) |pos| colorfgbg[pos + 1 ..] else return false;
    const bg = std.fmt.parseUnsigned(u8, bg_str, 10) catch return false;
    return bg >= 8;
}

fn normalizeOsc11Component(part: []const u8) ?u32 {
    if (part.len == 0 or part.len > 4) return null;
    const value = std.fmt.parseUnsigned(u32, part, 16) catch return null;
    const bits: u5 = @intCast(part.len * 4);
    const maximum = (@as(u32, 1) << bits) - 1;
    return @divTrunc(value * 0xffff, maximum);
}

test "COLORFGBG parser detects light terminal" {
    try std.testing.expect(parseColorFgBgLight("0;15"));
    try std.testing.expect(parseColorFgBgLight("0;8"));
    try std.testing.expect(parseColorFgBgLight("1;3;15"));
    try std.testing.expect(!parseColorFgBgLight("15;0"));
    try std.testing.expect(!parseColorFgBgLight("0;7"));
    try std.testing.expect(!parseColorFgBgLight(""));
    try std.testing.expect(!parseColorFgBgLight("garbage"));
}

test "OSC 11 parser classifies light and dark backgrounds at every RGB component width and terminator" {
    const cases = [_]struct { sample: []const u8, light: bool, red: u8 }{
        .{ .sample = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\", .light = true, .red = 0xff },
        .{ .sample = "\x1b]11;rgb:f0f0/f0f0/f0f0\x07", .light = true, .red = 0xf0 },
        .{ .sample = "\x1b]11;rgb:f/f/f\x07", .light = true, .red = 0xff },
        .{ .sample = "\x1b]11;rgb:ff/ff/ff\x07", .light = true, .red = 0xff },
        .{ .sample = "\x1b]11;rgb:fff/fff/fff\x07", .light = true, .red = 0xff },
        .{ .sample = "\x1b]11;rgb:0000/0000/0000\x1b\\", .light = false, .red = 0x00 },
        .{ .sample = "\x1b]11;rgb:1c1c/1c1c/1c1c\x1b\\", .light = false, .red = 0x1c },
        .{ .sample = "\x1b]11;rgb:4/4/4\x07", .light = false, .red = 0x44 },
        .{ .sample = "\x1b]11;rgb:44/44/44\x07", .light = false, .red = 0x44 },
        .{ .sample = "\x1b]11;rgb:444/444/444\x07", .light = false, .red = 0x44 },
        .{ .sample = "\x1b]11;rgb:4444/4444/4444\x07", .light = false, .red = 0x44 },
    };
    for (cases) |case| {
        const parsed = parseOsc11Response(case.sample).?;
        try std.testing.expectEqual(case.light, parsed.light);
        try std.testing.expectEqual(case.red, parsed.rgb.r);
    }
}

test "OSC 11 parser rejects non-OSC-11 envelopes" {
    const invalid = [_][]const u8{
        "rgb:ffff/ffff/ffff",
        "\x1b]10;rgb:ffff/ffff/ffff\x07",
        "\x1b]11;rgb:ffff/ffff/ffff",
        "\x1b]11;rgb:ffff/ffff/ffff/ffff\x07",
        "\x1b]11;rgb:ffff/ffff\x07",
        "\x1b]11;rgb:ffff/ffff/zzzz\x07",
        "\x1b]11;rgb:fffff/ffff/ffff\x07",
        "\x1b]11;rgb:ffff/ffff/ffff\x07tail",
    };

    for (invalid) |sample| {
        try std.testing.expect(parseOsc11Response(sample) == null);
    }
}
