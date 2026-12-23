//! Declarative motion catalog: every effect's timing, easing, minimum motion
//! level, color needs, and static fallback live in `specs`.

const std = @import("std");

pub const Level = @import("../../core/config/motion_level.zig").MotionLevel;

/// Terminal color depth for animation color steps. `none` covers NO_COLOR and
/// TERM=dumb: glyph loops still run, color-only effects are never scheduled.
/// `ansi16` covers a TERM that advertises neither 256 colors nor direct
/// color without COLORTERM truecolor; an unset TERM keeps `ansi256`.
pub const ColorCapability = enum {
    none,
    ansi16,
    ansi256,
    truecolor,

    /// `truecolor` is `theme_protocol.truecolorSupportedForValues`, which
    /// already applies this TERM rule, so a 16-color TERM reaches `.ansi16`
    /// unless COLORTERM explicitly names truecolor or 24bit.
    pub fn detect(no_color: bool, term: ?[]const u8, truecolor: bool) ColorCapability {
        if (no_color) return .none;
        const value = term orelse return if (truecolor) .truecolor else .ansi256;
        if (std.mem.eql(u8, value, "dumb")) return .none;
        if (truecolor) return .truecolor;
        if (termNamesExtendedColor(value)) return .ansi256;
        return .ansi16;
    }

    /// A TERM naming `256color` or `direct` advertises more than the 16
    /// system colors; any other set TERM advertises only those.
    pub fn termNamesExtendedColor(term: []const u8) bool {
        return std.mem.find(u8, term, "256color") != null or std.mem.find(u8, term, "direct") != null;
    }
};

pub const EffectId = enum {
    spinner,
    breath,
    label_sweep,
    label_crossfade,
    marker_settle,
    marker_hold,
    duration_fade,
    tail_fade,
    bar_fill,
    node_appear,
    selection,
    wordmark_sweep,
    wordmark_reveal,
    panel_reveal,
    decision_pulse,
    decision_pulse_subtle,
    background_ring,
    background_ring_subtle,
    crew_pose,
    crew_ambient,
    crew_walk,
    crew_pan,
    crew_cheer,
};

/// Wake cadence while an effect is changing. `frame` and `smooth` wake on the
/// shared 60 Hz frame grid (`clock.frame_grid_hz`), so effects running
/// together share frames; `ms` gives their nominal interval.
pub const Cadence = enum {
    /// 80 ms: loops and static holds.
    idle,
    /// Every second grid instant, about 33 ms: continuous color loops, whose
    /// byte rate runs for a whole turn.
    smooth,
    /// Every grid instant, about 17 ms: short transitions that answer input or
    /// show a change. At `subtle` and without color they keep the former
    /// 33 ms step from the previous frame.
    frame,
    /// 40 ms: quantized transitions.
    stepped,

    pub fn ms(self: Cadence) i64 {
        return switch (self) {
            .idle => 80,
            .smooth => 33,
            .frame => 17,
            .stepped => 40,
        };
    }
};

/// Integer easing curves over permille progress (0..1000). Permille is finer
/// than any visible step: the widest tone fade moves 0.0003 OKLab per permille,
/// under a fiftieth of a just noticeable difference (about 0.02).
const Easing = enum {
    linear,
    ease_out_cubic,
    ease_in_out_cubic,
    /// Normalized exponential ease-out: half the distance in the first 14%.
    /// For responses to input; unlike `ease_out_cubic`, every 60 fps frame of a
    /// 100 to 400 ms transition still moves.
    ease_out_expo,
    /// Smoothstep (3p² − 2p³): eases both ends without the flat start of
    /// `ease_in_out_cubic`, so the first frame of a travel already moves.
    smoothstep,

    const expo_rate = 5.0;

    pub fn apply(self: Easing, permille: u16) u16 {
        const p: u64 = permille;
        return @intCast(switch (self) {
            .linear => p,
            .ease_out_cubic => 1000 - cube(1000 - p) / 1_000_000,
            .ease_in_out_cubic => if (p < 500)
                4 * cube(p) / 1_000_000
            else
                1000 - cube(2000 - 2 * p) / 2_000_000,
            .ease_out_expo => if (p >= 1000) 1000 else expo(p),
            .smoothstep => p * p * (3000 - 2 * p) / 1_000_000,
        });
    }

    fn cube(value: u64) u64 {
        return value * value * value;
    }

    fn expo(p: u64) u64 {
        const x = @as(f64, @floatFromInt(p)) / 1000;
        return @intFromFloat(@round(1000 * (1 - @exp(-expo_rate * x)) / (1 - @exp(-expo_rate))));
    }
};

pub const Loop = struct {
    frame_ms: u16,
    frames: u16,
    /// Non-zero: the loop changes only during the first `active_ms` of each
    /// period and rests for the remainder.
    active_ms: u16 = 0,
    /// Explicit wall-clock period for cadences that do not divide it evenly.
    period_ms: u16 = 0,

    pub fn periodMs(self: Loop) i64 {
        return if (self.period_ms != 0) self.period_ms else @as(i64, self.frame_ms) * self.frames;
    }
};

pub const Tween = struct {
    duration_ms: u16,
    easing: Easing,
};

pub const Kind = union(enum) {
    /// Repeats forever while its surface is visible.
    loop: Loop,
    /// Runs once from its start time, then the effect is retired.
    tween: Tween,
};

pub const Spec = struct {
    kind: Kind,
    min_level: Level,
    /// Effect only changes color; skipped entirely without color.
    color_only: bool,
    /// Cadence while this effect is changing.
    cadence: Cadence,
    /// What `subtle` shows when the spec needs `full` (null: nothing).
    subtle_fallback: ?EffectId = null,
};

pub const specs = std.enums.EnumArray(EffectId, Spec).init(.{
    // 10-frame braille spinner (activity row, running code call, progress nodes).
    .spinner = .{ .kind = .{ .loop = .{ .frame_ms = 80, .frames = 10 } }, .min_level = .subtle, .color_only = false, .cadence = .idle },
    // Full samples a continuous 1600 ms pulse at 33 ms; subtle keeps ten steps.
    .breath = .{ .kind = .{ .loop = .{ .frame_ms = 160, .frames = 10 } }, .min_level = .subtle, .color_only = true, .cadence = .smooth },
    // A soft band crosses in 1200 ms, then rests off-screen for 2800 ms.
    .label_sweep = .{ .kind = .{ .loop = .{ .frame_ms = 33, .frames = 122, .active_ms = 1200, .period_ms = 4000 } }, .min_level = .full, .color_only = true, .cadence = .smooth },
    .label_crossfade = .{ .kind = .{ .tween = .{ .duration_ms = 180, .easing = .ease_out_expo } }, .min_level = .full, .color_only = true, .cadence = .smooth },
    // A paper seed resolves into the outcome glyph and absorbs its color.
    .marker_settle = .{ .kind = .{ .tween = .{ .duration_ms = 360, .easing = .ease_out_cubic } }, .min_level = .full, .color_only = false, .cadence = .smooth, .subtle_fallback = .marker_hold },
    // Static ✓/✗ for 160 ms, bold during the first half.
    .marker_hold = .{ .kind = .{ .tween = .{ .duration_ms = 160, .easing = .linear } }, .min_level = .subtle, .color_only = false, .cadence = .idle },
    // Passive color settles share the 30 Hz grid with other smooth effects.
    .duration_fade = .{ .kind = .{ .tween = .{ .duration_ms = 300, .easing = .linear } }, .min_level = .full, .color_only = true, .cadence = .smooth },
    // The nib also runs without color; trailing cells only change foreground.
    .tail_fade = .{ .kind = .{ .tween = .{ .duration_ms = 100, .easing = .linear } }, .min_level = .full, .color_only = false, .cadence = .smooth },
    .bar_fill = .{ .kind = .{ .tween = .{ .duration_ms = 280, .easing = .smoothstep } }, .min_level = .full, .color_only = false, .cadence = .frame },
    .node_appear = .{ .kind = .{ .tween = .{ .duration_ms = 200, .easing = .ease_out_expo } }, .min_level = .full, .color_only = true, .cadence = .smooth },
    .selection = .{ .kind = .{ .tween = .{ .duration_ms = 120, .easing = .ease_out_expo } }, .min_level = .full, .color_only = true, .cadence = .frame },
    .wordmark_sweep = .{ .kind = .{ .loop = .{ .frame_ms = 83, .frames = 49, .period_ms = 4000 } }, .min_level = .full, .color_only = true, .cadence = .idle },
    .wordmark_reveal = .{ .kind = .{ .tween = .{ .duration_ms = 240, .easing = .linear } }, .min_level = .full, .color_only = false, .cadence = .idle },
    .panel_reveal = .{ .kind = .{ .tween = .{ .duration_ms = 160, .easing = .ease_out_expo } }, .min_level = .full, .color_only = true, .cadence = .smooth },
    .decision_pulse = .{ .kind = .{ .loop = .{ .frame_ms = 33, .frames = 40, .period_ms = 1300 } }, .min_level = .full, .color_only = true, .cadence = .smooth, .subtle_fallback = .decision_pulse_subtle },
    .decision_pulse_subtle = .{ .kind = .{ .loop = .{ .frame_ms = 650, .frames = 2 } }, .min_level = .subtle, .color_only = true, .cadence = .idle },
    .background_ring = .{ .kind = .{ .loop = .{ .frame_ms = 264, .frames = 4 } }, .min_level = .full, .color_only = false, .cadence = .idle, .subtle_fallback = .background_ring_subtle },
    .background_ring_subtle = .{ .kind = .{ .loop = .{ .frame_ms = 528, .frames = 4 } }, .min_level = .subtle, .color_only = false, .cadence = .idle },
    // `/crew` sprite poses: one 8-step loop every employee maps onto its state.
    .crew_pose = .{ .kind = .{ .loop = .{ .frame_ms = 200, .frames = 8 } }, .min_level = .subtle, .color_only = false, .cadence = .idle },
    // `/crew` torches, work effects, and weather share one ambient loop.
    .crew_ambient = .{ .kind = .{ .loop = .{ .frame_ms = 120, .frames = 16 } }, .min_level = .subtle, .color_only = false, .cadence = .idle },
    // `/crew` walking follows facility roads after a room change.
    .crew_walk = .{ .kind = .{ .tween = .{ .duration_ms = 1600, .easing = .ease_in_out_cubic } }, .min_level = .full, .color_only = false, .cadence = .smooth },
    // `/crew` camera recenters in four linear steps; the view quantizes progress.
    .crew_pan = .{ .kind = .{ .tween = .{ .duration_ms = 160, .easing = .linear } }, .min_level = .full, .color_only = false, .cadence = .stepped },
    // `/crew` level-up or achievement banner sweep.
    .crew_cheer = .{ .kind = .{ .tween = .{ .duration_ms = 900, .easing = .ease_out_cubic } }, .min_level = .full, .color_only = false, .cadence = .smooth, .subtle_fallback = .marker_hold },
});

/// The effect a surface actually runs for `id` at this level and color depth:
/// `id` itself, its subtle fallback, or null when nothing is scheduled.
pub fn resolve(id: EffectId, level: Level, color: ColorCapability) ?EffectId {
    const spec = specs.get(id);
    const effective = if (@intFromEnum(level) >= @intFromEnum(spec.min_level))
        id
    else if (level == .subtle)
        spec.subtle_fallback orelse return null
    else
        return null;
    if (specs.get(effective).color_only and (color == .none or color == .ansi16)) return null;
    return effective;
}

/// Whether `id` itself is scheduled (not a fallback).
pub fn scheduled(id: EffectId, level: Level, color: ColorCapability) bool {
    return resolve(id, level, color) == id;
}

test "easing endpoints are exact and every curve is monotonic" {
    for (std.enums.values(Easing)) |easing| {
        try std.testing.expectEqual(@as(u16, 0), easing.apply(0));
        try std.testing.expectEqual(@as(u16, 1000), easing.apply(1000));
        var previous: u16 = 0;
        var p: u16 = 0;
        while (p <= 1000) : (p += 1) {
            const value = easing.apply(p);
            try std.testing.expect(value >= previous);
            try std.testing.expect(value <= 1000);
            previous = value;
        }
    }
    try std.testing.expectEqual(@as(u16, 500), Easing.ease_in_out_cubic.apply(500));
    try std.testing.expect(Easing.ease_out_cubic.apply(250) > 250);
    try std.testing.expect(Easing.ease_in_out_cubic.apply(250) < 250);
}

test "easing for input and travel moves on every 60 fps frame of a 100 to 400 ms tween" {
    for ([_]Easing{ .ease_out_expo, .smoothstep }) |easing| {
        var duration_ms: u64 = 100;
        while (duration_ms <= 400) : (duration_ms += 1) {
            // Evenly spaced samples about 16.7 ms apart, quantized like
            // `clock.tweenProgressAt`.
            const frames = (duration_ms * 60 + 500) / 1000;
            var previous = easing.apply(0);
            var frame: u64 = 1;
            while (frame <= frames) : (frame += 1) {
                const elapsed_ms = (frame * duration_ms + frames / 2) / frames;
                const value = easing.apply(@intCast(elapsed_ms * 1000 / duration_ms));
                try std.testing.expect(value > previous);
                previous = value;
            }
        }
    }
    // Input response: half the distance within the first 14%.
    try std.testing.expectEqual(@as(u16, 507), Easing.ease_out_expo.apply(140));
    try std.testing.expectEqual(@as(u16, 500), Easing.smoothstep.apply(500));
}

test "color capability honors NO_COLOR, dumb, and 16-color terminals" {
    try std.testing.expectEqual(ColorCapability.none, ColorCapability.detect(true, "xterm-256color", true));
    try std.testing.expectEqual(ColorCapability.none, ColorCapability.detect(false, "dumb", true));
    try std.testing.expectEqual(ColorCapability.truecolor, ColorCapability.detect(false, "xterm-256color", true));
    try std.testing.expectEqual(ColorCapability.ansi256, ColorCapability.detect(false, null, false));
    try std.testing.expectEqual(ColorCapability.truecolor, ColorCapability.detect(false, null, true));
    try std.testing.expectEqual(ColorCapability.ansi256, ColorCapability.detect(false, "tmux-256color", false));
    try std.testing.expectEqual(ColorCapability.ansi256, ColorCapability.detect(false, "xterm-direct", false));
    try std.testing.expectEqual(ColorCapability.ansi16, ColorCapability.detect(false, "xterm", false));
    try std.testing.expectEqual(ColorCapability.ansi16, ColorCapability.detect(false, "linux", false));
    // COLORTERM truecolor outranks a TERM that lacks 256color.
    try std.testing.expectEqual(ColorCapability.truecolor, ColorCapability.detect(false, "xterm", true));
}

test "paper diffusion keeps glyph motion without enabling color-only effects" {
    try std.testing.expectEqual(EffectId.tail_fade, resolve(.tail_fade, .full, .none).?);
    try std.testing.expectEqual(EffectId.wordmark_reveal, resolve(.wordmark_reveal, .full, .none).?);
    try std.testing.expectEqual(EffectId.marker_hold, resolve(.marker_settle, .subtle, .none).?);
    try std.testing.expect(resolve(.tail_fade, .subtle, .truecolor) == null);
    try std.testing.expect(resolve(.wordmark_reveal, .off, .truecolor) == null);
    try std.testing.expect(resolve(.panel_reveal, .full, .ansi16) == null);
    try std.testing.expect(resolve(.panel_reveal, .full, .none) == null);
}
