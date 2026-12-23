//! Local-clock lighting and deterministic screen-space weather for the fortress.

const io_mod = @import("../../core/shared/io.zig");
const pixel = @import("pixel.zig");

const LocalClock = io_mod.LocalClock;
const Phase = enum { dawn, day, dusk, night };
const Light = struct { tint: pixel.Tint, night: u16 };
pub const Weather = enum { clear, rain, snow };

/// Dawn and dusk interpolate between daylight and the theme's moonlight tint.
pub fn light(local: ?LocalClock, theme_light: bool) Light {
    const minutes = if (local) |clock| clock.minutes else 12 * 60;
    const phase: Phase = if (minutes < 5 * 60)
        .night
    else if (minutes < 7 * 60)
        .dawn
    else if (minutes < 17 * 60)
        .day
    else if (minutes < 19 * 60)
        .dusk
    else
        .night;
    const night: u16 = switch (phase) {
        .dawn => @intCast(@as(u32, 7 * 60 - minutes) * 1000 / 120),
        .day => 0,
        .dusk => @intCast(@as(u32, minutes - 17 * 60) * 1000 / 120),
        .night => 1000,
    };
    const moonlight: pixel.Tint = if (theme_light)
        .{ .r = 780, .g = 840, .b = 980 }
    else
        .{ .r = 470, .g = 550, .b = 760 };
    const daylight: u32 = @as(u32, 1000 - night) * 1000;
    return .{
        .night = night,
        .tint = .{
            .r = @intCast((daylight + @as(u32, moonlight.r) * night) / 1000),
            .g = @intCast((daylight + @as(u32, moonlight.g) * night) / 1000),
            .b = @intCast((daylight + @as(u32, moonlight.b) * night) / 1000),
        },
    };
}

/// The snow bucket becomes clear outside winter; rain remains a 20% bucket.
pub fn weather(local: ?LocalClock) Weather {
    const clock = local orelse return .clear;
    const seed = (@as(u32, clock.year) << 12) |
        (@as(u32, clock.yday) << 3) |
        @as(u32, clock.minutes / 180);
    const bucket = hash(seed) % 100;
    if (bucket < 70) return .clear;
    if (bucket < 90) return .rain;
    return if (clock.month == 12 or clock.month == 1 or clock.month == 2) .snow else .clear;
}

/// Screen-space precipitation, bounded by the caller's scale-specific budget.
/// Void pixels stay transparent so weather cannot outline the world edge.
pub fn paintWeather(canvas: *pixel.Canvas, kind: Weather, frame: u16, max_particles: u16) void {
    if (kind == .clear or max_particles == 0) return;
    const width = canvas.width();
    const height = canvas.height();
    if (width <= 0 or height <= 0) return;
    const w: u32 = @intCast(width);
    const h: u32 = @intCast(height);
    const tick: u32 = frame;
    for (0..@min(max_particles, 48)) |index| {
        const seed = hash(@as(u32, @intCast(index)) + 0x9e3779b9);
        const start_x = seed % w;
        const start_y = hash(seed) % h;
        const x: i32 = @intCast(switch (kind) {
            .rain => (start_x + tick) % w,
            .snow => (start_x + ((tick + seed % 16) % 16) / 4) % w,
            .clear => unreachable,
        });
        const y: i32 = @intCast((start_y + tick * @as(u32, if (kind == .rain) 3 else 1)) % h);
        const slot: pixel.Slot = if (kind == .rain) .rain else .snow;
        if (canvas.get(x, y) != .void) canvas.set(x, y, slot);
        if (kind == .rain and canvas.get(x - 1, y - 1) != .void) canvas.set(x - 1, y - 1, slot);
    }
}

fn hash(seed: u32) u32 {
    var value = seed;
    value ^= value >> 16;
    value *%= 0x7feb352d;
    value ^= value >> 15;
    value *%= 0x846ca68b;
    return value ^ (value >> 16);
}
