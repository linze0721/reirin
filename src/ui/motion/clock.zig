//! Pure motion sampling: loop frames and tween progress at a sample time, the
//! next visible change of each effect, and the adaptive frame deadline.
//! All times are awake-clock milliseconds.

const std = @import("std");
const spec = @import("spec.zig");

const EffectId = spec.EffectId;
const Spec = spec.Spec;

/// One frame attempt's view of motion. Captured once per attempt; every
/// painter in that frame reads the same sample, so painters stay
/// deterministic for a given sample.
pub const Sample = struct {
    now_ms: i64 = 0,
    level: spec.Level = .full,
    color: spec.ColorCapability = .ansi256,
    /// Shared origin of every loop; resets when tool focus changes.
    loop_origin_ms: i64 = 0,
    /// False while backpressure degrades `.smooth` cadence to `.idle`.
    smooth: bool = true,

    /// Whether `id` itself runs at this sample's level and color depth.
    pub fn runs(self: Sample, id: EffectId) bool {
        return spec.scheduled(id, self.level, self.color);
    }

    pub fn loopFrame(self: Sample, comptime id: EffectId) u16 {
        return loopFrameAt(comptime spec.specs.get(id).kind.loop, self.loop_origin_ms, self.now_ms);
    }

    /// Eased permille progress of a tween that started at `start_ms`.
    pub fn tweenProgress(self: Sample, comptime id: EffectId, start_ms: i64) u16 {
        return tweenProgressAt(comptime spec.specs.get(id).kind.tween, start_ms, self.now_ms);
    }

    pub fn tweenDone(self: Sample, comptime id: EffectId, start_ms: i64) bool {
        return tweenDoneAt(comptime spec.specs.get(id).kind.tween, start_ms, self.now_ms);
    }

    /// Next instant `id` visibly changes, anchored at the loop origin or the
    /// tween start; null once a tween has settled.
    fn nextChange(self: Sample, id: EffectId, anchor_ms: i64) ?i64 {
        var effect = spec.specs.get(id);
        if (id == .breath and self.level == .subtle) effect.cadence = .idle;
        // The grid frame rate is for full motion in color; elsewhere a frame
        // tween keeps the former fixed 33 ms step, so wakes never go up.
        if (effect.cadence == .frame and (self.level != .full or self.color == .none or self.color == .ansi16)) {
            return fixedStepTweenChange(effect.kind.tween, anchor_ms, self.now_ms, self.smooth);
        }
        return nextChangeAt(effect, anchor_ms, self.now_ms, self.smooth);
    }
};

/// Loop frame: `((now − origin) / frame_ms) mod frames`. A late sample skips
/// frames instead of slowing the loop.
fn loopFrameAt(loop: spec.Loop, origin_ms: i64, now_ms: i64) u16 {
    const elapsed = @max(now_ms - origin_ms, 0);
    return @intCast(@divFloor(@mod(elapsed, loop.periodMs()), loop.frame_ms));
}

/// Tween progress `clamp((now − start) / duration)`, eased, in permille.
fn tweenProgressAt(tween: spec.Tween, start_ms: i64, now_ms: i64) u16 {
    const elapsed = std.math.clamp(now_ms - start_ms, 0, tween.duration_ms);
    const linear: u16 = @intCast(@divFloor(elapsed * 1000, tween.duration_ms));
    return tween.easing.apply(linear);
}

pub fn tweenDoneAt(tween: spec.Tween, start_ms: i64, now_ms: i64) bool {
    return now_ms - start_ms >= tween.duration_ms;
}

/// A tween stepping `smooth` cadence from the previous frame, off the grid.
fn fixedStepTweenChange(tween: spec.Tween, anchor_ms: i64, now_ms: i64, smooth: bool) ?i64 {
    const end = anchor_ms + tween.duration_ms;
    if (now_ms >= end) return null;
    if (now_ms < anchor_ms) return anchor_ms;
    const step = if (smooth) spec.Cadence.smooth.ms() else spec.Cadence.idle.ms();
    return @min(end, now_ms + step);
}

/// Frame grid rate: grid instant `k` is `floor(k · 1000 / 60)` awake-clock
/// ms, fixed in absolute time, so a late frame never moves later instants
/// and every grid effect running at once wakes on the same instants.
pub const frame_grid_hz = 60;

/// Grid instants a cadence advances per wake; null for cadences that keep
/// their own fixed interval.
fn gridStride(cadence: spec.Cadence) ?i64 {
    return switch (cadence) {
        .frame => 1,
        .smooth => 2,
        .idle, .stepped => null,
    };
}

/// First grid instant after `now_ms` whose index is a multiple of `stride`.
fn nextGridInstant(now_ms: i64, stride: i64) i64 {
    // Smallest k with floor(k · 1000 / hz) > now, i.e. k ≥ (now + 1) · hz / 1000.
    const first = -@divFloor(-(now_ms + 1) * frame_grid_hz, 1000);
    const index = -@divFloor(-first, stride) * stride;
    return @divFloor(index * 1000, frame_grid_hz);
}

/// Loops report their next frame boundary (or the end of their active
/// window, then the next period start); grid loops report their next grid
/// instant instead of a boundary. Tweens report their next grid instant (or
/// one fixed cadence step) until their end time, which is the final settle
/// frame, and then null. Without `smooth`, grid effects step no faster than
/// the idle cadence.
fn nextChangeAt(effect: Spec, anchor_ms: i64, now_ms: i64, smooth: bool) ?i64 {
    const stride = gridStride(effect.cadence);
    const degraded = stride != null and !smooth;
    switch (effect.kind) {
        .loop => |loop| {
            if (now_ms < anchor_ms) return anchor_ms;
            const elapsed = now_ms - anchor_ms;
            var next = if (stride) |s| nextGridInstant(now_ms, s) else anchor_ms + (@divFloor(elapsed, loop.frame_ms) + 1) * loop.frame_ms;
            if (loop.active_ms != 0) {
                const period = loop.periodMs();
                const period_start = anchor_ms + @divFloor(elapsed, period) * period;
                const active_end = period_start + loop.active_ms;
                next = if (now_ms >= active_end) period_start + period else @min(next, active_end);
            }
            return if (degraded) @max(next, now_ms + spec.Cadence.idle.ms()) else next;
        },
        .tween => |tween| {
            const end = anchor_ms + tween.duration_ms;
            if (now_ms >= end) return null;
            if (now_ms < anchor_ms) return anchor_ms;
            const next = if (degraded)
                now_ms + spec.Cadence.idle.ms()
            else if (stride) |s|
                nextGridInstant(now_ms, s)
            else
                now_ms + effect.cadence.ms();
            return @min(end, next);
        },
    }
}

/// The adaptive frame deadline: the minimum next change over every visible
/// effect. Continuous loops and running tweens ask for smooth cadence. Loops
/// and tweens stay separate because eligibility is per effect: activity loops
/// pause during prompts while one-shot tweens still run to their end.
pub const Deadline = struct {
    loops_ms: ?i64 = null,
    tweens_ms: ?i64 = null,

    pub fn at(self: Deadline) ?i64 {
        return earliest(self.loops_ms, self.tweens_ms);
    }

    /// A visible loop; skipped when the sample does not run it.
    pub fn loop(self: *Deadline, sample: Sample, id: EffectId) void {
        if (sample.runs(id)) self.loops_ms = earliest(self.loops_ms, sample.nextChange(id, sample.loop_origin_ms));
    }

    /// A visible tween painted from `start_ms`.
    pub fn tween(self: *Deadline, sample: Sample, id: EffectId, start_ms: i64) void {
        if (sample.runs(id)) self.tweens_ms = earliest(self.tweens_ms, sample.nextChange(id, start_ms));
    }

    pub fn merge(self: *Deadline, other: Deadline) void {
        self.loops_ms = earliest(self.loops_ms, other.loops_ms);
        self.tweens_ms = earliest(self.tweens_ms, other.tweens_ms);
    }
};

fn earliest(a: ?i64, b: ?i64) ?i64 {
    const left = a orelse return b;
    const right = b orelse return left;
    return @min(left, right);
}

/// After an input-pending abort, or a commit whose terminal write exceeded
/// the frame byte budget, `.smooth` degrades to `.idle` for a short window.
pub const Backpressure = struct {
    until_ms: ?i64 = null,

    pub const window_ms: i64 = 500;
    const frame_byte_budget: usize = 4096;

    pub fn note(self: *Backpressure, now_ms: i64) void {
        self.until_ms = now_ms + window_ms;
    }

    pub fn noteCommit(self: *Backpressure, now_ms: i64, bytes_written: usize) void {
        if (bytes_written > frame_byte_budget) self.note(now_ms);
    }

    pub fn active(self: Backpressure, now_ms: i64) bool {
        const until = self.until_ms orelse return false;
        return now_ms < until;
    }
};

test "late sample skips loop frames instead of slowing the loop" {
    const sample: Sample = .{ .now_ms = 1_000 + 3 * 80 + 5, .loop_origin_ms = 1_000 };
    try std.testing.expectEqual(@as(u16, 3), sample.loopFrame(.spinner));
    try std.testing.expectEqual(@as(?i64, 1_000 + 4 * 80), sample.nextChange(.spinner, sample.loop_origin_ms));
}

test "next change per kind" {
    // Spinner: every 80 ms from the origin.
    try std.testing.expectEqual(@as(?i64, 80), nextChangeAt(spec.specs.get(.spinner), 0, 0, true));
    try std.testing.expectEqual(@as(?i64, 160), nextChangeAt(spec.specs.get(.spinner), 0, 80, true));
    // Full breath wakes on every second grid instant; subtle retains the ten
    // quantized steps.
    try std.testing.expectEqual(@as(?i64, 133), nextChangeAt(spec.specs.get(.breath), 0, 100, true));
    try std.testing.expectEqual(@as(?i64, 160), (Sample{ .now_ms = 100, .level = .subtle }).nextChange(.breath, 0));
    // Sweep: grid frames while active, then rest until the next period.
    const sweep = spec.specs.get(.label_sweep);
    try std.testing.expectEqual(@as(?i64, 33), nextChangeAt(sweep, 0, 0, true));
    try std.testing.expectEqual(@as(?i64, 1200), nextChangeAt(sweep, 0, 1190, true));
    try std.testing.expectEqual(@as(?i64, 4000), nextChangeAt(sweep, 0, 1200, true));
    try std.testing.expectEqual(@as(?i64, 4033), nextChangeAt(sweep, 0, 4000, true));
    // Smooth tween: every second grid instant, then a final settle frame.
    const fade = spec.specs.get(.label_crossfade);
    try std.testing.expectEqual(@as(?i64, 1_033), nextChangeAt(fade, 1_000, 1_000, true));
    try std.testing.expectEqual(@as(?i64, 1_166), nextChangeAt(fade, 1_000, 1_160, true));
    try std.testing.expectEqual(@as(?i64, 1_180), nextChangeAt(fade, 1_000, 1_166, true));
    try std.testing.expectEqual(@as(?i64, null), nextChangeAt(fade, 1_000, 1_180, true));
    try std.testing.expectEqual(@as(?i64, 1_000), nextChangeAt(fade, 1_000, 990, true));
    // Idle tween: marker_hold changes at its midpoint and settles at 160 ms.
    const hold = spec.specs.get(.marker_hold);
    try std.testing.expectEqual(@as(?i64, 80), nextChangeAt(hold, 0, 0, true));
    try std.testing.expectEqual(@as(?i64, 160), nextChangeAt(hold, 0, 80, true));
    try std.testing.expectEqual(@as(?i64, null), nextChangeAt(hold, 0, 160, true));
}

fn isGridInstant(ms: i64) bool {
    const index = -@divFloor(-ms * frame_grid_hz, 1000);
    return @divFloor(index * 1000, frame_grid_hz) == ms;
}

test "grid tween wakes on evenly spaced fixed instants and settles at its end" {
    const start: i64 = 12_345;
    const end = start + spec.specs.get(.selection).kind.tween.duration_ms;
    var now = start;
    var wakes: usize = 0;
    while (true) {
        const next = (Sample{ .now_ms = now }).nextChange(.selection, start) orelse break;
        try std.testing.expect(next > now);
        if (next == end) {
            try std.testing.expect(next - now <= 17);
        } else {
            try std.testing.expect(isGridInstant(next));
            if (now != start) try std.testing.expect(next - now == 16 or next - now == 17);
        }
        now = next;
        wakes += 1;
    }
    try std.testing.expectEqual(end, now);
    // 120 ms at 60 Hz: seven grid instants plus the settle frame.
    try std.testing.expectEqual(@as(usize, 8), wakes);
}

test "grid tween late sample does not shift later instants" {
    const start: i64 = 1_003;
    var on_time: [32]i64 = undefined;
    var count: usize = 0;
    var now = start;
    while ((Sample{ .now_ms = now }).nextChange(.marker_settle, start)) |next| : (count += 1) {
        on_time[count] = next;
        now = next;
    }
    // The fourth frame paints 9 ms late; the frame after it is the same
    // instant the on-time sequence asked for.
    const late = on_time[3] + 9;
    try std.testing.expectEqual(on_time[4], (Sample{ .now_ms = late }).nextChange(.marker_settle, start).?);
    try std.testing.expect(late < on_time[4]);
}

test "passive settles share every second grid instant with smooth loops" {
    const passive = [_]EffectId{ .label_crossfade, .duration_fade, .node_appear, .panel_reveal };
    const start_ms: i64 = 1_995;
    var now: i64 = 2_000;
    // All tweens are still active through the sample window.
    while (now < 2_100) : (now += 1) {
        const sample: Sample = .{ .now_ms = now, .loop_origin_ms = 1_500 };
        const loop = sample.nextChange(.breath, sample.loop_origin_ms).?;
        try std.testing.expect(isGridInstant(loop));
        var deadline: Deadline = .{};
        deadline.loop(sample, .breath);
        for (passive) |id| {
            try std.testing.expectEqual(loop, sample.nextChange(id, start_ms).?);
            deadline.tween(sample, id, start_ms);
        }
        try std.testing.expectEqual(loop, deadline.at().?);

        // A frame-rate input response can wake one grid instant sooner.
        const selection_start: i64 = 1_990;
        const first = sample.nextChange(.selection, selection_start).?;
        try std.testing.expect(loop == first or loop == (Sample{ .now_ms = first }).nextChange(.selection, selection_start).?);
        deadline.tween(sample, .selection, selection_start);
        try std.testing.expectEqual(first, deadline.at().?);
    }
}

test "wordmark reveal wakes in three steps without terminal color" {
    const start_ms: i64 = 1_003;
    var now = start_ms;
    for ([_]i64{ 1_083, 1_163, 1_243 }) |expected| {
        var deadline: Deadline = .{};
        deadline.tween(.{ .now_ms = now, .color = .none }, .wordmark_reveal, start_ms);
        try std.testing.expectEqual(@as(?i64, expected), deadline.at());
        now = expected;
    }
    var settled: Deadline = .{};
    settled.tween(.{ .now_ms = now, .color = .none }, .wordmark_reveal, start_ms);
    try std.testing.expectEqual(@as(?i64, null), settled.at());
}

/// Wakes over the first second of `tweens` started at 0 plus `loops`.
fn wakesInFirstSecond(level: spec.Level, color: spec.ColorCapability, tweens: []const EffectId, loops: []const EffectId) usize {
    var now: i64 = 0;
    var wakes: usize = 0;
    while (true) {
        const sample: Sample = .{ .now_ms = now, .level = level, .color = color };
        var deadline: Deadline = .{};
        for (tweens) |id| deadline.tween(sample, id, 0);
        for (loops) |id| deadline.loop(sample, id);
        const next = deadline.at() orelse return wakes;
        if (next > 1_000) return wakes;
        now = next;
        wakes += 1;
    }
}

test "grid frame rate applies only to full motion in color" {
    const grid_tweens = [_]EffectId{ .selection, .label_crossfade, .node_appear, .bar_fill, .duration_fade };
    const loops = [_]EffectId{ .spinner, .breath };
    // Base rule without color: bar_fill steps 33 ms from each frame to 264
    // and settles at 280.
    try std.testing.expectEqual(@as(usize, 9), wakesInFirstSecond(.full, .none, &grid_tweens, &.{}));
    try std.testing.expectEqual(@as(usize, 9), wakesInFirstSecond(.full, .ansi16, &grid_tweens, &.{}));
    // Subtle: no grid tween runs; the spinner and stepped breath share 80 ms.
    try std.testing.expectEqual(@as(usize, 12), wakesInFirstSecond(.subtle, .ansi256, &grid_tweens, &loops));
    try std.testing.expectEqual(@as(usize, 0), wakesInFirstSecond(.off, .truecolor, &grid_tweens, &loops));
    // Full in color: the smooth tweens wake on every second grid instant.
    // The 360 ms marker_settle runs on every tool outcome and notice (ten
    // instants, then its settle); tail_fade wakes once per step (33, 66,
    // settle 100).
    try std.testing.expectEqual(@as(usize, 11), wakesInFirstSecond(.full, .ansi256, &.{.marker_settle}, &.{}));
    try std.testing.expectEqual(@as(usize, 3), wakesInFirstSecond(.full, .truecolor, &.{.tail_fade}, &.{}));
    try std.testing.expectEqual(@as(usize, 5), wakesInFirstSecond(.full, .truecolor, &.{.panel_reveal}, &.{}));
    try std.testing.expectEqual(@as(usize, 0), wakesInFirstSecond(.full, .ansi16, &.{.panel_reveal}, &.{}));
}

test "backpressure window degrades smooth cadence to idle for 500 ms" {
    var pressure: Backpressure = .{};
    try std.testing.expect(!pressure.active(0));
    pressure.noteCommit(1_000, Backpressure.frame_byte_budget);
    try std.testing.expect(!pressure.active(1_000));
    pressure.noteCommit(1_000, Backpressure.frame_byte_budget + 1);
    try std.testing.expect(pressure.active(1_000));
    try std.testing.expect(pressure.active(1_499));
    try std.testing.expect(!pressure.active(1_500));

    const degraded: Sample = .{ .now_ms = 1_000, .smooth = false };
    try std.testing.expectEqual(@as(?i64, 1_080), degraded.nextChange(.label_crossfade, 1_000));
    try std.testing.expectEqual(@as(?i64, 1_080), degraded.nextChange(.label_sweep, 1_000));
    // Idle loops keep their own boundaries.
    try std.testing.expectEqual(@as(?i64, 1_080), degraded.nextChange(.spinner, 1_000));
    try std.testing.expectEqual(@as(?i64, 1_050), (Sample{ .now_ms = 1_010, .smooth = false }).nextChange(.spinner, 970));
}
