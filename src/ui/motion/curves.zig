//! Shared continuous color curves. Inputs are wall-clock phase, never frame counts.
const std = @import("std");
const spec = @import("spec.zig");
const theme = @import("../../core/shared/theme.zig");

/// Sin-squared pulse in [floor, 1], with an exact resting endpoint.
pub fn pulse(elapsed_ms: i64, period_ms: i64, floor: f64) f64 {
    const phase = @as(f64, @floatFromInt(@mod(elapsed_ms, period_ms))) / @as(f64, @floatFromInt(period_ms));
    const wave = @sin(std.math.pi * phase);
    return floor + (1 - floor) * wave * wave;
}

/// Soft band: 1 at its center, 0 at and beyond either edge.
pub fn raisedCosine(distance: f64, half_width: f64) f64 {
    if (@abs(distance) >= half_width) return 0;
    return 0.5 * (1 + @cos(std.math.pi * distance / half_width));
}

fn lerpRgb(from: theme.Rgb, to: theme.Rgb, amount: f64) theme.Rgb {
    return .{ .r = channel(from.r, to.r, amount), .g = channel(from.g, to.g, amount), .b = channel(from.b, to.b, amount) };
}

fn channel(a: u8, b: u8, amount: f64) u8 {
    return @intFromFloat(@round(@as(f64, @floatFromInt(a)) * (1 - amount) + @as(f64, @floatFromInt(b)) * amount));
}

/// Foreground RGB lerp encoded for the terminal capability. No allocation.
pub fn rgbStyle(buf: []u8, from: theme.Rgb, to: theme.Rgb, amount: f64, color: spec.ColorCapability) []const u8 {
    const rgb = lerpRgb(from, to, amount);
    return switch (color) {
        .none => "",
        .truecolor => std.fmt.bufPrint(buf, "\x1b[38;2;{d};{d};{d}m", .{ rgb.r, rgb.g, rgb.b }) catch "",
        .ansi256 => std.fmt.bufPrint(buf, "\x1b[38;5;{d}m", .{theme.rgbToAnsi256(rgb.r, rgb.g, rgb.b)}) catch "",
        .ansi16 => theme.ansi16ForegroundStyle(@intCast(theme.rgbToAnsi16(rgb.r, rgb.g, rgb.b))),
    };
}

/// A color in OKLab: equal Euclidean distances look like equal color
/// differences, and mixing keeps mid-fade lightness and hue instead of
/// darkening through gamma-encoded sRGB. Convert fade endpoints once; `lerp`
/// plus `toRgb` is the per-cell cost.
const Oklab = struct {
    l: f64,
    a: f64,
    b: f64,

    /// Below this chroma a color is gray: 8-bit grays measure under 1e-7 and
    /// the least chromatic non-gray 8-bit color about 1e-3.
    const gray_chroma = 1e-5;

    pub fn fromRgb(rgb: theme.Rgb) Oklab {
        const r = decode(rgb.r);
        const g = decode(rgb.g);
        const b = decode(rgb.b);
        const l = std.math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
        const m = std.math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
        const s = std.math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
        return .{
            .l = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
            .a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            .b = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
        };
    }

    /// Nearest 8-bit sRGB, clipped to the gamut. Round-trips every 8-bit color.
    pub fn toRgb(self: Oklab) theme.Rgb {
        if (@abs(self.a) < gray_chroma and @abs(self.b) < gray_chroma) {
            const gray = encode(self.l * self.l * self.l);
            return .{ .r = gray, .g = gray, .b = gray };
        }
        const l = cube(self.l + 0.3963377774 * self.a + 0.2158037573 * self.b);
        const m = cube(self.l - 0.1055613458 * self.a - 0.0638541728 * self.b);
        const s = cube(self.l - 0.0894841775 * self.a - 1.2914855480 * self.b);
        return .{
            .r = encode(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
            .g = encode(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
            .b = encode(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s),
        };
    }

    pub fn lerp(from: Oklab, to: Oklab, amount: f64) Oklab {
        // Weighted form: exactly `from` at 0 and exactly `to` at 1.
        const t = std.math.clamp(amount, 0, 1);
        return .{ .l = from.l * (1 - t) + to.l * t, .a = from.a * (1 - t) + to.a * t, .b = from.b * (1 - t) + to.b * t };
    }

    pub fn distance(self: Oklab, other: Oklab) f64 {
        return @sqrt((self.l - other.l) * (self.l - other.l) + (self.a - other.a) * (self.a - other.a) + (self.b - other.b) * (self.b - other.b));
    }

    fn cube(value: f64) f64 {
        return value * value * value;
    }

    fn decode(channel_value: u8) f64 {
        const v = @as(f64, @floatFromInt(channel_value)) / 255;
        return if (v <= 0.04045) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
    }

    fn encode(linear: f64) u8 {
        const x = std.math.clamp(linear, 0, 1);
        const v = if (x <= 0.0031308) 12.92 * x else 1.055 * std.math.pow(f64, x, 1.0 / 2.4) - 0.055;
        return @intFromFloat(@floor(v * 255 + 0.5));
    }
};

/// Perceptual mix of two colors; `amount` is clamped to [0, 1] and the
/// endpoints return the inputs exactly.
pub fn mixOklab(from: theme.Rgb, to: theme.Rgb, amount: f64) theme.Rgb {
    return Oklab.lerp(.fromRgb(from), .fromRgb(to), amount).toRgb();
}

/// Palette steps of an OKLab fade on a 256-color terminal. Each of
/// `steps + 1` evenly spaced samples is quantized; a sample that lands on an
/// entry already passed cuts the ramp back to that entry, so the entries are
/// distinct and a forward fade never returns to an entry it left. `len` is
/// the number of visible steps. Build once per fade; `at` is the per-cell cost.
pub const Ramp256 = struct {
    pub const max_steps = 64;

    entries: [max_steps + 1]u8,
    /// Sample index at which each entry begins.
    starts: [max_steps + 1]u8,
    len: u8,
    steps: u8,

    pub fn init(from: theme.Rgb, to: theme.Rgb, steps: u8) Ramp256 {
        std.debug.assert(steps >= 1 and steps <= max_steps);
        const start = Oklab.fromRgb(from);
        const end = Oklab.fromRgb(to);
        var ramp: Ramp256 = .{ .entries = undefined, .starts = undefined, .len = 0, .steps = steps };
        var sample: u8 = 0;
        while (sample <= steps) : (sample += 1) {
            const amount = @as(f64, @floatFromInt(sample)) / @as(f64, @floatFromInt(steps));
            const rgb = if (sample == steps) to else start.lerp(end, amount).toRgb();
            const entry = theme.rgbToAnsi256(rgb.r, rgb.g, rgb.b);
            if (std.mem.findScalar(u8, ramp.entries[0..ramp.len], entry)) |seen| {
                ramp.len = @intCast(seen + 1);
            } else {
                ramp.entries[ramp.len] = entry;
                ramp.starts[ramp.len] = sample;
                ramp.len += 1;
            }
        }
        return ramp;
    }

    /// Palette entry at `amount` (clamped to [0, 1]): the entry of the nearest
    /// sample. Non-decreasing `amount` walks `entries` forward only.
    pub fn at(self: *const Ramp256, amount: f64) u8 {
        const sample = @round(std.math.clamp(amount, 0, 1) * @as(f64, @floatFromInt(self.steps)));
        var index: usize = self.len - 1;
        while (@as(f64, @floatFromInt(self.starts[index])) > sample) index -= 1;
        return self.entries[index];
    }
};

/// Theme tone pairs as palette indices: dark tertiary 245, accent 73,
/// primary 255; light tertiary 243, accent 30, primary 235.
const tone_pairs = [_][2]u8{ .{ 245, 255 }, .{ 245, 73 }, .{ 73, 255 }, .{ 243, 235 }, .{ 243, 30 }, .{ 30, 235 } };

test "oklab round-trips 8-bit colors and keeps a fade between grays gray" {
    var r: u16 = 0;
    while (r <= 255) : (r += 15) {
        var g: u16 = 0;
        while (g <= 255) : (g += 15) {
            var b: u16 = 0;
            while (b <= 255) : (b += 15) {
                const rgb: theme.Rgb = .{ .r = @intCast(r), .g = @intCast(g), .b = @intCast(b) };
                try std.testing.expectEqual(rgb, Oklab.fromRgb(rgb).toRgb());
            }
        }
    }
    for (0..256) |index| {
        const rgb = theme.ansi256ToRgb(@intCast(index));
        try std.testing.expectEqual(rgb, Oklab.fromRgb(rgb).toRgb());
    }
    for (0..256) |from| {
        for ([_]u8{ 0, 37, 128, 200, 255 }) |to| {
            for (0..33) |step| {
                const gray = mixOklab(.{ .r = @intCast(from), .g = @intCast(from), .b = @intCast(from) }, .{ .r = to, .g = to, .b = to }, @as(f64, @floatFromInt(step)) / 32);
                try std.testing.expect(gray.r == gray.g and gray.g == gray.b);
            }
        }
    }
    const from = theme.ansi256ToRgb(245);
    const to = theme.ansi256ToRgb(73);
    try std.testing.expectEqual(from, mixOklab(from, to, 0));
    try std.testing.expectEqual(to, mixOklab(from, to, 1));
    try std.testing.expectEqual(to, mixOklab(from, to, 1.5));
}

test "oklab fade of every tone pair takes perceptually even steps" {
    // Twelve equal time steps. Each emitted color is rounded to 8 bits, which
    // moves it by up to about 0.002 OKLab, so a step may differ from the mean
    // by two roundings; 0.004 is a fifth of a just noticeable difference.
    const steps = 12;
    for (tone_pairs) |pair| {
        const from = theme.ansi256ToRgb(pair[0]);
        const to = theme.ansi256ToRgb(pair[1]);
        const mean = Oklab.fromRgb(from).distance(.fromRgb(to)) / steps;
        var previous = Oklab.fromRgb(from);
        for (1..steps + 1) |step| {
            const current = Oklab.fromRgb(mixOklab(from, to, @as(f64, @floatFromInt(step)) / steps));
            try std.testing.expectApproxEqAbs(mean, previous.distance(current), 0.004);
            previous = current;
        }
    }
}

test "256-color ramp of every tone pair never revisits an entry" {
    const expected_len = [_]u8{ 13, 3, 9, 10, 4, 7 };
    for (tone_pairs, expected_len) |pair, len| {
        for ([_]u8{ 16, 32, Ramp256.max_steps }) |steps| {
            const ramp: Ramp256 = .init(theme.ansi256ToRgb(pair[0]), theme.ansi256ToRgb(pair[1]), steps);
            if (steps == 32) try std.testing.expectEqual(len, ramp.len);
            try std.testing.expectEqual(pair[0], ramp.entries[0]);
            try std.testing.expectEqual(pair[1], ramp.entries[ramp.len - 1]);
            for (ramp.entries[0..ramp.len], 0..) |entry, index| {
                try std.testing.expect(std.mem.findScalar(u8, ramp.entries[index + 1 .. ramp.len], entry) == null);
            }
            // Sweeping the fade walks the entries forward one by one.
            var position: usize = 0;
            for (0..1001) |permille| {
                const entry = ramp.at(@as(f64, @floatFromInt(permille)) / 1000);
                if (entry != ramp.entries[position]) {
                    position += 1;
                    try std.testing.expectEqual(ramp.entries[position], entry);
                }
            }
            try std.testing.expectEqual(ramp.len - 1, position);
        }
    }
}
