const std = @import("std");
const pixel = @import("pixel.zig");
const art = @import("art.zig");
const model = @import("../../core/crew/model.zig");

pub const Point = struct { x: i32, y: i32 };
const Dimensions = struct { w: i32, h: i32 };
const rooms = std.enums.values(model.Room);
const Facility = struct { at: Point, door: Point };

pub fn size(scale: art.Scale) Dimensions {
    return switch (scale) {
        .full => .{ .w = 224, .h = 128 },
        .outpost => .{ .w = 96, .h = 44 },
    };
}

fn facility(scale: art.Scale, room: model.Room) Facility {
    return if (scale == .full) switch (room) {
        .library => .{ .at = .{ .x = 40, .y = 22 }, .door = .{ .x = 52, .y = 48 } },
        .planning_board => .{ .at = .{ .x = 100, .y = 22 }, .door = .{ .x = 112, .y = 48 } },
        .bullpen => .{ .at = .{ .x = 30, .y = 59 }, .door = .{ .x = 42, .y = 85 } },
        .workshop => .{ .at = .{ .x = 162, .y = 56 }, .door = .{ .x = 174, .y = 82 } },
        .terminal_lab => .{ .at = .{ .x = 162, .y = 84 }, .door = .{ .x = 174, .y = 110 } },
        .approval_desk => .{ .at = .{ .x = 100, .y = 98 }, .door = .{ .x = 112, .y = 123 } },
    } else switch (room) {
        .library => .{ .at = .{ .x = 16, .y = 6 }, .door = .{ .x = 22, .y = 18 } },
        .planning_board => .{ .at = .{ .x = 42, .y = 6 }, .door = .{ .x = 48, .y = 18 } },
        .bullpen => .{ .at = .{ .x = 12, .y = 22 }, .door = .{ .x = 18, .y = 32 } },
        .workshop => .{ .at = .{ .x = 78, .y = 17 }, .door = .{ .x = 84, .y = 27 } },
        .terminal_lab => .{ .at = .{ .x = 78, .y = 29 }, .door = .{ .x = 84, .y = 39 } },
        .approval_desk => .{ .at = .{ .x = 42, .y = 30 }, .door = .{ .x = 48, .y = 42 } },
    };
}

pub fn capacity(room: model.Room) u8 {
    return if (room == .bullpen) 4 else 2;
}
pub fn slot(scale: art.Scale, room: model.Room, index: u8) ?Point {
    if (index >= capacity(room)) return null;
    const p = door(scale, room);
    const spacing: i32 = if (scale == .full) 9 else 5;
    // The Barracks door sits beside the west palisade: its row of standing
    // slots starts just left of the door and extends east along the road, so
    // no character ever stands inside (or behind) the wall.
    if (room == .bullpen) return .{ .x = p.x - @divTrunc(spacing, 2) + @as(i32, index) * spacing, .y = p.y };
    return .{ .x = p.x + @divTrunc((@as(i32, index) * 2 + 1 - capacity(room)) * spacing, 2), .y = p.y };
}
pub fn door(scale: art.Scale, room: model.Room) Point {
    return facility(scale, room).door;
}
pub fn effectAnchor(scale: art.Scale, room: model.Room) Point {
    const f = facility(scale, room);
    return .{ .x = f.at.x + (if (scale == .full) @as(i32, 8) else 3), .y = f.at.y + (if (scale == .full) @as(i32, 9) else 3) };
}
pub fn labelAnchor(scale: art.Scale, room: model.Room) Point {
    const f = facility(scale, room);
    return .{ .x = f.at.x + (if (scale == .full) @as(i32, 12) else 6), .y = f.at.y - 2 };
}
pub fn overflow(scale: art.Scale, index: u8) Point {
    const n: i32 = index;
    if (scale == .full) return .{ .x = 86 + @mod(n, 6) * 9, .y = 68 + @divTrunc(n, 6) * 9 };
    const columns = [_]i32{ 28, 32, 66, 76 };
    return .{ .x = columns[@intCast(@mod(n, 4))], .y = 18 + @divTrunc(n, 4) * 4 };
}
fn plaza(scale: art.Scale) Point {
    return if (scale == .full) .{ .x = 112, .y = 70 } else .{ .x = 48, .y = 25 };
}
fn approach(scale: art.Scale, room: model.Room) [2]Point {
    const d = door(scale, room);
    const hub = plaza(scale);
    return switch (room) {
        .library, .planning_board => .{ .{ .x = d.x, .y = if (scale == .full) 52 else 20 }, .{ .x = hub.x, .y = if (scale == .full) 52 else 20 } },
        .bullpen => .{ .{ .x = if (scale == .full) 78 else 34, .y = d.y }, .{ .x = if (scale == .full) 78 else 34, .y = hub.y } },
        .workshop, .terminal_lab => .{ .{ .x = if (scale == .full) 140 else 61, .y = d.y }, .{ .x = if (scale == .full) 140 else 61, .y = hub.y } },
        .approval_desk => .{ .{ .x = hub.x, .y = if (scale == .full) 94 else 29 }, hub },
    };
}
fn same(a: Point, b: Point) bool {
    return a.x == b.x and a.y == b.y;
}
fn endpoint(scale: art.Scale, room: model.Room, at: Point) [4]Point {
    for (0..capacity(room)) |i| {
        if (same(at, slot(scale, room, @intCast(i)).?)) {
            const bends = approach(scale, room);
            return .{ at, door(scale, room), bends[0], bends[1] };
        }
    }
    const hub = plaza(scale);
    const lane: i32 = if (scale == .full) hub.x else (if (at.x < hub.x) @as(i32, 34) else 61);
    return .{ at, .{ .x = lane, .y = at.y }, .{ .x = lane, .y = hub.y }, hub };
}
pub fn path(scale: art.Scale, from: model.Room, from_slot: Point, to: model.Room, to_slot: Point, out: *[12]Point) []const Point {
    const a = endpoint(scale, from, from_slot);
    const b = endpoint(scale, to, to_slot);
    const points = [_]Point{ a[0], a[1], a[2], a[3], plaza(scale), b[3], b[2], b[1], b[0] };
    var len: usize = 0;
    for (points) |p| {
        if (len > 0 and same(out[len - 1], p)) continue;
        out[len] = p;
        len += 1;
    }
    return out[0..len];
}
const Along = struct { at: Point, facing: art.Facing };
fn distance(a: Point, b: Point) u64 {
    return @as(u64, @abs(b.x - a.x)) + @as(u64, @abs(b.y - a.y));
}
fn direction(a: Point, b: Point) art.Facing {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    return if (@abs(dx) > @abs(dy)) (if (dx < 0) .left else .right) else (if (dy < 0) .up else .down);
}
/// The road graph is orthogonal, so Manhattan distance is its exact arc length.
pub fn pointAlong(points: []const Point, permille: u16) Along {
    var total: u64 = 0;
    for (points[1..], points[0 .. points.len - 1]) |b, a| total += distance(a, b);
    var remaining = total * permille / 1000;
    for (points[1..], points[0 .. points.len - 1]) |b, a| {
        const len = distance(a, b);
        if (remaining <= len) return .{ .at = .{
            .x = a.x + @as(i32, @intCast(@divTrunc(@as(i64, b.x - a.x) * @as(i64, @intCast(remaining)), @as(i64, @intCast(len))))),
            .y = a.y + @as(i32, @intCast(@divTrunc(@as(i64, b.y - a.y) * @as(i64, @intCast(remaining)), @as(i64, @intCast(len))))),
        }, .facing = direction(a, b) };
        remaining -= len;
    }
    return .{ .at = points[points.len - 1], .facing = direction(points[points.len - 2], points[points.len - 1]) };
}
fn clampCamera(scale: art.Scale, cam: Point, view_w: i32, view_h: i32) Point {
    const s = size(scale);
    return .{ .x = if (view_w >= s.w) @divFloor(s.w - view_w, 2) else std.math.clamp(cam.x, 0, s.w - view_w), .y = if (view_h >= s.h) @divFloor(s.h - view_h, 2) else std.math.clamp(cam.y, 0, s.h - view_h) };
}
/// Half-rows at the bottom of the fortress viewport covered by the selected
/// character dialog (up to its detail height) and the footer.
const covered_bottom: i32 = 16;
pub fn cameraOver(scale: art.Scale, focus: Point, view_w: i32, view_h: i32) Point {
    return clampCameraOver(scale, .{ .x = focus.x - @divTrunc(view_w, 2), .y = focus.y - @divTrunc(view_h, 2) }, view_w, view_h);
}
pub fn clampCameraOver(scale: art.Scale, cam: Point, view_w: i32, view_h: i32) Point {
    const s = size(scale);
    const base = clampCamera(scale, cam, view_w, view_h);
    if (view_h >= s.h) return base;
    const max_y = s.h - (view_h - covered_bottom);
    return .{ .x = base.x, .y = std.math.clamp(cam.y, @min(0, max_y), max_y) };
}

const UnlockId = enum { palisade, banners, lanterns, west_tower, stone_walls, herb_garden, fountain, market, east_tower, spire };
const Unlock = struct { level: u16, id: UnlockId };
pub const unlocks: []const Unlock = &.{
    .{ .level = 1, .id = .palisade }, .{ .level = 2, .id = .banners }, .{ .level = 3, .id = .lanterns }, .{ .level = 4, .id = .west_tower }, .{ .level = 5, .id = .stone_walls }, .{ .level = 6, .id = .herb_garden }, .{ .level = 7, .id = .fountain }, .{ .level = 8, .id = .market }, .{ .level = 9, .id = .east_tower }, .{ .level = 10, .id = .spire },
};
comptime {
    for (unlocks[1..], unlocks[0 .. unlocks.len - 1]) |next, previous| {
        if (next.level < previous.level) @compileError("fortress unlocks must be non-decreasing");
    }
}
pub fn nextUnlock(level: u16) ?Unlock {
    for (unlocks) |unlock| {
        if (unlock.level > level) return unlock;
    }
    return null;
}

fn hash(x: i32, y: i32) u32 {
    var n = @as(u32, @bitCast(x)) *% 0x9e3779b9 ^ @as(u32, @bitCast(y)) *% 0x85ebca6b;
    n ^= n >> 16;
    return n *% 0xc2b2ae35;
}
fn onRoad(p: Point, a: Point, b: Point, radius: i32) bool {
    return p.x >= @min(a.x, b.x) - radius and p.x <= @max(a.x, b.x) + radius and p.y >= @min(a.y, b.y) - radius and p.y <= @max(a.y, b.y) + radius;
}
fn inPlaza(scale: art.Scale, p: Point) bool {
    const hub = plaza(scale);
    const dx = @abs(p.x - hub.x);
    const dy = @abs(p.y - hub.y);
    const rx: u32 = if (scale == .full) 20 else 10;
    const ry: u32 = if (scale == .full) 13 else 6;
    const corner: u32 = if (scale == .full) 3 else 2;
    if (dx > rx or dy > ry) return false;
    return (dx -| (rx - corner)) + (dy -| (ry - corner)) <= corner;
}
/// Paints every canvas sub-pixel. Roads, plaza, and facilities stay in world
/// columns; grass, water, and the edge fade gain sub-pixel texture.
pub fn paintGround(canvas: *pixel.Canvas, scale: art.Scale, cam: Point, ambient_frame: u16) void {
    const s = size(scale);
    const fade: i32 = if (scale == .full) 12 else 6;
    const hub = plaza(scale);
    const radius: i32 = if (scale == .full) 2 else 1;
    var roads: [rooms.len][3]Point = undefined;
    for (rooms, &roads) |room, *road| {
        const bends = approach(scale, room);
        road.* = .{ door(scale, room), bends[0], bends[1] };
    }
    var y: i32 = 0;
    while (y < canvas.height()) : (y += 1) {
        const world_y = y + cam.y;
        // Stream position in world sub-pixels.
        const stream_x: i32 = 2 * ((if (scale == .full) @as(i32, 12) else 4) + @divTrunc(world_y, if (scale == .full) @as(i32, 18) else 8));
        const stream_half: u32 = if (scale == .full) 7 else 3;
        var x: i32 = 0;
        while (x < canvas.width()) : (x += 1) {
            const sub_x = x + cam.x * 2;
            const p = Point{ .x = @divFloor(sub_x, 2), .y = world_y };
            if (p.x < 0 or p.y < 0 or p.x >= s.w or p.y >= s.h) {
                canvas.set(x, y, .void);
                continue;
            }
            const h = hash(sub_x, p.y);
            const edge = @min(@min(p.x, s.w - 1 - p.x), @min(p.y, s.h - 1 - p.y));
            if (edge < fade and @as(i32, @intCast(h % @as(u32, @intCast(fade)))) >= edge) {
                canvas.set(x, y, .void);
                continue;
            }
            var color: pixel.Slot = if (h % 61 == 0) .grass_light else if (h % 23 == 0) .grass_dark else .grass;
            // Tufts: a light blade above a dark root on alternating sub-columns.
            if (h % 97 == 1 and @mod(sub_x, 2) == 0) color = .grass_light;
            if (@abs(sub_x - stream_x) <= stream_half) {
                // Whole-row ripples (as in the half-block scene) keep each
                // animation step to a few long runs instead of scattered cells.
                const ripple = @mod(p.y + @as(i32, ambient_frame / 4), 7) == 0;
                const bank = @abs(sub_x - stream_x) == stream_half;
                color = if (bank) .grass_dark else if (ripple) .water_light else .water;
            }
            // Muted existing ground colors keep paving below the buildings;
            // isolated moss gaps suggest cobbles without drawing brick courses.
            if (inPlaza(scale, p)) color = if (@mod(p.x, 3) == 0 and @mod(p.y, 3) == 0 and hash(p.x, p.y) % 3 == 0) .grass_dark else .stone_dark;
            for (roads) |road| {
                if (onRoad(p, road[0], road[1], radius) or onRoad(p, road[1], road[2], radius) or onRoad(p, road[2], hub, radius)) {
                    color = if (h % 11 == 0) .dirt_dark else if (h % 19 == 0) .sand else .dirt;
                    break;
                }
            }
            // Soft contact shadows tie the tree line to the terrain, not a frame.
            if (p.x > s.w - (if (scale == .full) @as(i32, 29) else 13) and h % 3 != 0) color = .grass_dark;
            canvas.set(x, y, color);
        }
    }
}

const archive = art.sprite(&.{
    "...........mm...........", ".........wwwwww.........", ".......cccccccccc.......", ".....ccccccCccccccc.....", "...cccccccccccccccccc...", ".ccccccCccccccccccccccc.", "ccccccccccccCccccccccccc", "CCCCCCCCCCCCCCCCCCCCCCCC", ".SSFFFFFFFFFFFFFFFFFFSS.", ".SFFbFFFFFFFFFFFbFFFFFS.", ".SFFuuFFppppppppFFuuFFS.", ".SFFuuFFpWppppWpFFuuFFS.", ".SFFFFFpWppppWpFFFFFFFS.", ".SFFbFFppppppppFFbFFFFS.", ".SFFFFFFFFFWWFFFFFFFFFS.", ".SFFuuFFFFXWWXFFFFuuFFS.", ".SFFuuFFFFXW$XFFFFuuFFS.", ".SFFFFFFFFXWWXFFFFFFFFS.", ".SSSSSSSSSwwwwSSSSSSSSS.", "..hhhhhhhhhhhhhhhhhhhh..",
});
const war_room = art.sprite(&.{
    "...........$............", "..........aaa...........", "........aaaaaaa.........", "......aaaaaaaaaaa.......", "....aaaaAaaaaaaaaaa.....", "..aaaaaaaaaaaaAaaaaaa...", "aaaaaaaaaaaaaaaaaaaaaaa.", "AAAAAAAAAAAAAAAAAAAAAAAA", ".SSFFFFFFFFFFFFFFFFFFSS.", ".SFFbFFFFmmmmFFFFbFFFFS.", ".SFFuuFFFFmaamFFFFuuFFS.", ".SFFuuFFFFmaamFFFFuuFFS.", ".SFFFFFFFFmmmmFFFFFFFFS.", ".SFFbFFFFFFFFFFFFFbFFFS.", ".SFFFFFFFFFWWFFFFFFFFFS.", ".SFFuuFFFFXWWXFFFFuuFFS.", ".SFFuuFFFFXW$XFFFFuuFFS.", ".SFFFFFFFFXWWXFFFFFFFFS.", ".SSSSSSSSSwwwwSSSSSSSSS.", "..hhhhhhhhhhhhhhhhhhhh..",
});
const barracks = art.sprite(&.{
    "....m.............m.....", "....W.............W.....", "...aaaa.........aaaa....", ".aaaaaaaaaaaaaaaaaaaaaa.", "aaaaAaaaaaaaaaaaaaaaaaaa", "aaaaaaaaaaaaAaaaaaaaaaaa", "aaaaaaaaaaaaaaaaaaaaAaaa", "AAAAAAAAAAAAAAAAAAAAAAAA", ".XXwwwwwwwwwwwwwwwwwwXX.", ".XwwWwwwwWwwwwWwwwwWwwX.", ".XwwuuwwwwmmmmwwwwuuwwX.", ".XwwuuwwwwmaamwwwwuuwwX.", ".XwwwwwwwwmaamwwwwwwwwX.", ".XwwWwwwwWmmmmWwwwwWwwX.", ".XwwwwwwwwwWWwwwwwwwwwX.", ".XwwuuwwwwXWWXwwwwuuwwX.", ".XwwuuwwwwXW$XwwwwuuwwX.", ".XwwwwwwwwXWWXwwwwwwwwX.", ".XXXXXXXXXwwwwXXXXXXXXX.", "..hhhhhhhhhhhhhhhhhhhh..",
});
const forge = art.sprite(&.{
    "................mm......", "................mM......", ".......aaaaaaaaamM......", ".....aaaaaAaaaaamMaa....", "...aaaaaaaaaaaaamMaaaa..", ".aaaaaaaaAaaaaaaaaaaaaa.", "aaaaaaaaaaaaaaaaAaaaaaaa", "AAAAAAAAAAAAAAAAAAAAAAAA", ".SSbbbbbbbbbbbbbbbbbbSS.", ".SbbWbbbbbbbbbbbbbbWbbS.", ".SbbuuWWWWWWWWWWWWuubbS.", ".SbbuuWkkfHHffkkkWuubbS.", ".SbbbbWkkfHHHHfkkWbbbbS.", ".SbbWbWkkkfffHfkkWbWbbS.", ".SbbbbWWWWWWWWWWWWbbbbS.", ".SbbbbbbbmmMmmMmbbbbbbS.", ".SbbbbbbbMMMMMMMbbbbbbS.", ".SbbbbbbbbXXWXXbbbbbbbS.", ".SSSSSSSSSwwwwwSSSSSSSS.", "..hhhhhhhhhhhhhhhhhhhh..",
});
const alchemy = art.sprite(&.{
    "..........m.............", ".........mmm............", "........ccccc...........", "......ccccccccc.........", "....ccccCcccccccc.......", "..ccccccccccccccccc.....", "ccccccccccccCcccccccccc.", "CCCCCCCCCCCCCCCCCCCCCCCC", ".SSFFFFFFFFFFFFFFFFFFSS.", ".SFFbFFFFzzzzFFFFbFFFFS.", ".SFFuuFFFFzUzzFFFFuuFFS.", ".SFFuuFFFFzzUzFFFFuuFFS.", ".SFFFFFFFFzzzzFFFFFFFFS.", ".SFFbFFFFFFFFFFFFFbFFFS.", ".SFFFFFFFFFWWFFFFFFFFFS.", ".SFFuuFFFFXWWXFFFFuuFFS.", ".SFFuuFFFFXW$XFFFFuuFFS.", ".SFFFFFFFFXWWXFFFFFFFFS.", ".SSSSSSSSSwwwwSSSSSSSSS.", "..hhhhhhhhhhhhhhhhhhhh..",
});
const gatehouse = art.sprite(&.{
    "..TT..TT........TT..TT..", "..TTTTTT........TTTTTT..", "..FFFFFF........FFFFFF..", "..FFuuFFaaaaaaaaFFuuFF..", "..FFuuFFaaAaaaaaFFuuFF..", "..FFFFFFaaaaaaaaFFFFFF..", "..FFFFFFAAAAAAAAFFFFFF..", "..FFbFFFFFFFFFFFFFbFFF..", "..FFFFFFFTTTTTTFFFFFFF..", "..FFuuFFTTkkkkTTFFuuFF..", "..FFuuFFTkkkkkkTFFuuFF..", "..FFFFFFTkkkkkkTFFFFFF..", "..FFbFFFTkkkkkkTFFbFFF..", "..FFFFFFTkkkkkkTFFFFFF..", "..FFFFFFTkkkkkkTFFFFFF..", "..FFuuFFTkkkkkkTFFuuFF..", "..FFuuFFTkkkkkkTFFuuFF..", "..FFFFFFTkkkkkkTFFFFFF..", "..SSSSSSTddddddTSSSSSS..", "...hhhhhhddddddhhhhhh...",
});

/// Footprint of a sprite in world columns.
fn footprint(sprite: pixel.Sprite) i32 {
    return @divTrunc(@as(i32, sprite.w) + 1, 2);
}
/// Doubles an authored world-column sprite to quadrant sub-pixels. The left
/// sub-pixel always keeps the authored color; the right one adds material
/// detail: staggered planks, mortar courses, shingles, window mullions, and
/// leaf highlights. Deterministic and comptime only.
fn hd(comptime source: pixel.Sprite) pixel.Sprite {
    const w = source.w * 2;
    const h = source.h;
    const data = comptime blk: {
        @setEvalBranchQuota(400_000);
        var result: [w * h]pixel.Slot = undefined;
        for (0..h) |y| for (0..source.w) |x| {
            const here = source.px[y * source.w + x];
            const right = if (x + 1 < source.w) source.px[y * source.w + x + 1] else .clear;
            const below = if (y + 1 < h) source.px[(y + 1) * source.w + x] else .clear;
            result[y * w + x * 2] = here;
            result[y * w + x * 2 + 1] = switch (here) {
                .wood, .wood_light => if (right == here and (x + y / 2) % 3 == 0) .wood_dark else here,
                .stone_front => if (y % 3 == 2 and (x + y / 3) % 2 == 0) .stone_dark else here,
                .brick => if (y % 2 == 1 and (x + y / 2) % 2 == 0) .stone_dark else here,
                .stone_top => if (right == .clear) .stone_front else here,
                .roof_a_top => if ((x + y) % 3 == 0) .roof_a_front else here,
                .roof_b_top => if ((x + y) % 3 == 0) .roof_b_front else here,
                .roof_c_top => if ((x + y) % 3 == 0) .roof_c_front else here,
                .window_dark => if (right == .window_dark) .metal_dark else here,
                .leaf => if (below == .leaf and (x * 7 + y * 3) % 5 == 0) .grass_light else here,
                .leaf_dark => if ((x + y) % 4 == 0) .leaf else here,
                .water => if ((x + y) % 4 == 1) .water_light else here,
                else => here,
            };
        };
        break :blk result;
    };
    return .{ .w = w, .h = h, .px = &data };
}
/// Outpost props halve the authored height while keeping one sub-pixel per
/// authored column, so their footprint is half the full prop in world columns.
fn small(comptime source: pixel.Sprite) pixel.Sprite {
    const w = source.w;
    const h = (source.h + 1) / 2;
    const data = comptime blk: {
        var result: [w * h]pixel.Slot = undefined;
        for (0..h) |y| for (0..w) |x| {
            result[y * w + x] = source.px[@min(y * 2 + 1, source.h - 1) * source.w + x];
        };
        break :blk result;
    };
    return .{ .w = w, .h = h, .px = &data };
}
fn scaled(scale: art.Scale, comptime source: pixel.Sprite) pixel.Sprite {
    return if (scale == .full) hd(source) else small(source);
}
fn compactBuilding(comptime source: pixel.Sprite) pixel.Sprite {
    const data = comptime blk: {
        var result: [24 * 8]pixel.Slot = undefined;
        for (0..8) |y| for (0..24) |x| {
            result[y * 24 + x] = source.px[(y * source.h / 8) * source.w + x];
        };
        break :blk result;
    };
    return .{ .w = 24, .h = 8, .px = &data };
}
fn buildingAt(scale: art.Scale, room: model.Room) pixel.Sprite {
    return switch (room) {
        inline else => |r| if (scale == .full) hd(authored(r)) else compactBuilding(authored(r)),
    };
}
fn authored(comptime room: model.Room) pixel.Sprite {
    return switch (room) {
        .library => archive,
        .workshop => forge,
        .terminal_lab => alchemy,
        .approval_desk => gatehouse,
        .planning_board => war_room,
        .bullpen => barracks,
    };
}
const tree = art.sprite(&.{
    ".......ll.......", ".....llllll.....", "...llllllllll...", "..lllljlllllll..", ".llllllllllllll.", "lllllllLllllllll", ".llllllllllllll.", "..lllLllllLlll..", ".llllllllllllll.", "llllLlllllllllll", "lllLLLLLLLLLllll", ".LLLLLLLLLLLLLL.", "..LLLLLLLLLLLL..", ".....LttLL......", "......ttt.......", "......ttt.......", "......ttt.......", ".....tXttX......", "....hhhhhhhh....", "...hhhhhhhhhh...",
});
const wooden_wall = art.sprite(&.{ "..w..w..", ".wWwwWw.", ".WWWWWW.", ".WXWWXW.", ".WWWWWW.", ".WWWWWW.", ".XWWXWW.", ".WWWWWW.", ".XXXXXX.", "..hhhh.." });
const stone_wall = art.sprite(&.{ "TT..TT..", "TTTTTTTT", "FFFFFFFF", "FFbFFFbF", "FFFFFFFF", "bFFFbFFF", "FFFFFFFF", "FFbFFFbF", "SSSSSSSS", ".hhhhhh." });
const tower = art.sprite(&.{ "TT..TT..TT..TT..", "TTTTTTTTTTTTTTTT", ".FFFFFFFFFFFFFF.", ".FFbFFFFFFFbFFF.", ".FFFFuuuuFFFFFF.", ".FFFFuuuuFFFFFF.", ".FFFFuuuuFFFFFF.", ".FFbFFFFFFFbFFF.", ".FFFFFFFFFFFFFF.", ".FFFFFuuFFFFFFF.", ".FFFFFuuFFFFFFF.", ".FFFFFFFFFFFFFF.", ".FFFbFFFFFFbFFF.", ".FFFFFFFFFFFFFF.", ".FFFFFFFFFFFFFF.", ".FFFFFuuFFFFFFF.", ".FFFFFuuFFFFFFF.", ".FFFFFFFFFFFFFF.", ".FFbFFFFFFFbFFF.", ".FFFFFFFFFFFFFF.", ".FFFFFWWFFFFFFF.", ".FFFFXWWXFFFFFF.", ".FFFFXW$XFFFFFF.", ".SSSSSwwSSSSSSS.", "..hhhhhhhhhhhh..", "...hhhhhhhhhh..." });
const flag = art.sprite(&.{ ".m......", ".maaaaa.", ".maaaa..", ".maaaaa.", ".maaAaa.", ".maaaa..", ".m......", ".m......", ".m......", ".m......" });
const lantern = art.sprite(&.{ ".mm.", ".m..", ".mm.", "m!!m", "m!!m", ".mm.", ".m..", ".m..", ".m..", "hhhh" });
const fountain = art.sprite(&.{ ".......vv.......", "......v~~v......", ".......vv.......", "...TTTTvvTTTT...", ".TT~~~~TT~~~~TT.", "TT~v~v~TT~v~v~TT", "FF~~~~~~~~~~~~FF", ".FF~~~~~~~~~~FF.", "..FFFFFFFFFFFF..", "...SSSSSSSSSS...", "....hhhhhhhh....", ".....hhhhhh....." });
const market = art.sprite(&.{ "...aaaa***aaaa***...", "..aaaa***aaaa***a...", ".aaaa***aaaa***aaa..", "aaaa***aaaa***aaaa*.", "AAAA***AAAA***AAAA*.", ".W................W.", ".W..p..$..p..$....W.", ".WWWWWWWWWWWWWWWWWW.", ".WwwwwwwwwwwwwwwwwW.", ".WwWwwWwwWwwWwwWwwW.", ".XXXXXXXXXXXXXXXXXX.", "..hhhhhhhhhhhhhhhh.." });
const garden = art.sprite(&.{ "ssssssssssssssss", "sllsdllsdllsdlls", "sLtsdLtsdLtsdLts", "sddsdddsdddsddds", "sljsdljsdllsdlls", "sLtsdLtsdLtsdLts", "sddsdddsdddsddds", "ssssssssssssssss" });
const spire = art.sprite(&.{ "...$....", "...$....", "..$$$...", "..$*$...", ".$$$$$..", ".$$*$$..", ".$$$$$..", "$$$$$$$.", "..mmm...", "..mMm...", "..mMm...", "..mMm...", "..mMm...", "..mMm...", "..mMm...", "..mMm...", ".TTTTT..", ".FFFFF.." });
const bars_closed = art.sprite(&.{ "mmmmmm", "mkmkmk", "mmmmmm", "mkmkmk", "mmmmmm", "mkmkmk", "mmmmmm", "mkmkmk" });
const bars_raised = art.sprite(&.{ "mmmmmm", "mkmkmk", "mmmmmm", "mkmkmk", "......", "......", "......", "......" });

fn add(list: *pixel.DrawList, sprite: pixel.Sprite, at: Point, base_y: i32, night: bool, order: u16) !void {
    const lit = &[_]pixel.Remap{.{ .from = .window_dark, .to = .window_lit }};
    try list.add(.{ .base_y = base_y, .x = at.x * 2, .y = at.y, .sprite = sprite, .options = .{ .remap = if (night) lit else &.{} }, .order = order });
}
fn prop(list: *pixel.DrawList, scale: art.Scale, comptime sprite: pixel.Sprite, x: i32, y: i32, night: bool) !void {
    const s = scaled(scale, sprite);
    try add(list, s, .{ .x = x, .y = y }, y + s.h, night, 1);
}
const WallRing = struct { left: i32, right: i32, north: i32, south: i32, step: i32, gap_west: i32, gap_east: i32 };
fn wallRing(scale: art.Scale) WallRing {
    return if (scale == .full)
        .{ .left = 24, .right = 198, .north = 14, .south = 116, .step = 7, .gap_west = 98, .gap_east = 122 }
    else
        .{ .left = 9, .right = 91, .north = 4, .south = 40, .step = 3, .gap_west = 41, .gap_east = 53 };
}
pub fn collect(list: *pixel.DrawList, scale: art.Scale, level: u16, night: bool, ambient_frame: u16, working: std.EnumSet(model.Room)) !void {
    const full = scale == .full;
    const ring = wallRing(scale);
    const wall = if (full) (if (level >= 5) hd(stone_wall) else hd(wooden_wall)) else (if (level >= 5) hd(art.sprite(&.{ "T.T.", "FFFF", "SSSS" })) else hd(art.sprite(&.{ ".ww.", "WWWW", "XXXX" })));
    var x = ring.left;
    while (x < ring.right) : (x += ring.step) {
        try add(list, wall, .{ .x = x, .y = ring.north }, ring.north + wall.h, night, 0);
        if (x < ring.gap_west or x > ring.gap_east) try add(list, wall, .{ .x = x, .y = ring.south }, ring.south + wall.h, night, 0);
    }
    var y = ring.north + ring.step;
    while (y < ring.south) : (y += ring.step) {
        try add(list, wall, .{ .x = ring.left, .y = y }, y + wall.h, night, 0);
        try add(list, wall, .{ .x = ring.right, .y = y }, y + wall.h, night, 0);
    }
    for (rooms) |room| {
        const f = facility(scale, room);
        const sprite = buildingAt(scale, room);
        try add(list, sprite, f.at, f.at.y + sprite.h, night, 1);
    }
    const gate = facility(scale, .approval_desk).at;
    const grate = if (working.contains(.approval_desk)) scaled(scale, bars_raised) else scaled(scale, bars_closed);
    try add(list, grate, .{ .x = gate.x + (if (full) @as(i32, 9) else 4), .y = gate.y + (if (full) @as(i32, 10) else 5) }, gate.y + (if (full) @as(i32, 20) else 10), night, 2);
    const tree_positions = if (full) &[_]Point{ .{ .x = 8, .y = 19 }, .{ .x = 5, .y = 53 }, .{ .x = 11, .y = 85 }, .{ .x = 199, .y = 22 }, .{ .x = 205, .y = 56 }, .{ .x = 199, .y = 90 }, .{ .x = 66, .y = 5 }, .{ .x = 132, .y = 4 } } else &[_]Point{ .{ .x = 1, .y = 8 }, .{ .x = 0, .y = 22 }, .{ .x = 88, .y = 8 }, .{ .x = 89, .y = 22 }, .{ .x = 29, .y = 0 }, .{ .x = 57, .y = 0 } };
    for (tree_positions) |p| try prop(list, scale, tree, p.x, p.y, night);
    if (level >= 2) {
        try prop(list, scale, flag, gate.x + (if (full) @as(i32, 2) else 1), gate.y + (if (full) @as(i32, 6) else 3), night);
        try prop(list, scale, flag, gate.x + (if (full) @as(i32, 18) else 9), gate.y + (if (full) @as(i32, 6) else 3), night);
    }
    if (level >= 3) {
        const points = if (full) &[_]Point{ .{ .x = 80, .y = 46 }, .{ .x = 136, .y = 46 }, .{ .x = 76, .y = 86 }, .{ .x = 140, .y = 86 } } else &[_]Point{ .{ .x = 33, .y = 15 }, .{ .x = 59, .y = 15 }, .{ .x = 33, .y = 29 }, .{ .x = 60, .y = 29 } };
        for (points) |p| {
            const s = scaled(scale, lantern);
            const dim = &[_]pixel.Remap{.{ .from = .lantern, .to = .gold }};
            const flicker = &[_]pixel.Remap{.{ .from = .lantern, .to = .fire_hot }};
            try list.add(.{ .base_y = p.y + s.h, .x = p.x * 2, .y = p.y, .sprite = s, .options = .{ .remap = if (!night) dim else if (ambient_frame % 4 == 1) flicker else &.{} }, .order = 2 });
        }
    }
    if (level >= 4) try prop(list, scale, tower, if (full) 20 else 6, if (full) 89 else 4, night);
    if (level >= 5) try prop(list, scale, flag, if (full) 112 else 48, if (full) 13 else 1, night);
    if (level >= 6) {
        if (full) try prop(list, scale, garden, 145, 95, night) else try add(list, hd(art.sprite(&.{ "slssls", "sLssLs", "ssssss" })), .{ .x = 69, .y = 32 }, 35, night, 1);
    }
    if (level >= 7) {
        if (full) try prop(list, scale, fountain, 118, 54, night) else try add(list, hd(art.sprite(&.{ ".TvvT.", "T~~~~T", ".FFFF." })), .{ .x = 39, .y = 21 }, 24, night, 1);
    }
    if (level >= 8) {
        if (full) {
            try prop(list, scale, market, 80, 56, night);
            try prop(list, scale, market, 126, 91, night);
        } else {
            const stall = hd(art.sprite(&.{ ".aa**.", "aaa***", ".WppW.", ".WWWW." }));
            try add(list, stall, .{ .x = 36, .y = 31 }, 35, night, 1);
            try add(list, stall, .{ .x = 53, .y = 32 }, 36, night, 1);
        }
    }
    if (level >= 9) try prop(list, scale, tower, if (full) 192 else 86, if (full) 78 else 0, night);
    if (level >= 10) try prop(list, scale, spire, if (full) 108 else 46, if (full) 5 else 0, night);
}

// Every standing point (facility slots and plaza overflow) must keep the
// character drawn there visible over the fully unlocked level-10 keep: the
// whole sprite stays inside the wall ring, off the ring's wall segments, and
// at least 90% of its inked sub-pixels survive the depth-sorted draw.
test "crew world every standing point leaves its character visible inside the walls" {
    const a = std.testing.allocator;
    for (std.enums.values(art.Scale)) |scale| {
        const s = size(scale);
        const ring = wallRing(scale);
        const figure = art.character(scale, .knight, .idle0, .down);
        const half = @divTrunc(@as(i32, figure.w), 4);
        var points: std.ArrayList(Point) = .empty;
        defer points.deinit(a);
        for (rooms) |room| for (0..capacity(room)) |i| try points.append(a, slot(scale, room, @intCast(i)).?);
        for (0..model.max_employees - capacity(.library)) |i| try points.append(a, overflow(scale, @intCast(i)));
        // The keep scene is identical for every point; collect it once and
        // copy it under each point's marker. Drawing it once stable-sorts the
        // shared prefix, so each copy re-sorts only the appended marker into
        // the same order a fresh collect would produce.
        var scene = pixel.DrawList.init(a);
        defer scene.deinit(a);
        try collect(&scene, scale, 10, false, 0, std.EnumSet(model.Room).initFull());
        var list = pixel.DrawList.init(a);
        defer list.deinit(a);
        var canvas = try pixel.Canvas.init(a, @intCast(s.w), @intCast(@divTrunc(s.h + 1, 2)));
        defer canvas.deinit(a);
        scene.draw(&canvas, 0, 0);
        const marker: pixel.Sprite = .{ .w = figure.w, .h = figure.h, .px = marker_px[0 .. @as(usize, figure.w) * figure.h] };
        for (points.items) |p| {
            // Horizontally clear of the west and east wall columns.
            const wall_cols: i32 = if (scale == .full) footprint(hd(wooden_wall)) else 4;
            try std.testing.expect(p.x - half >= ring.left + wall_cols);
            try std.testing.expect(p.x + half <= ring.right);
            try std.testing.expect(p.y - figure.h > ring.north);
            list.items.clearRetainingCapacity();
            try list.items.appendSlice(a, scene.items.items);
            try list.add(.{ .base_y = p.y, .x = p.x * 2 - @as(i32, figure.w / 2), .y = p.y - figure.h + 1, .sprite = marker, .order = 1 });
            @memset(canvas.pixels, .void);
            list.draw(&canvas, 0, 0);
            var visible: usize = 0;
            for (canvas.pixels) |slot_color| visible += @intFromBool(slot_color == .magic);
            if (visible * 10 < marker.px.len * 9) {
                std.debug.print("{s} point {d},{d}: {d}/{d} visible\n", .{ @tagName(scale), p.x, p.y, visible, marker.px.len });
                return error.TestCharacterOccluded;
            }
        }
    }
}
const marker_px = [_]pixel.Slot{.magic} ** (16 * 12);
test "crew world paths are connected orthogonal and reach every slot" {
    for (std.enums.values(art.Scale)) |scale| for (rooms) |from| for (rooms) |to| {
        for (0..capacity(from)) |i| for (0..capacity(to)) |j| {
            const a = slot(scale, from, @intCast(i)).?;
            const b = slot(scale, to, @intCast(j)).?;
            var storage: [12]Point = undefined;
            const points = path(scale, from, a, to, b, &storage);
            try std.testing.expectEqual(a, points[0]);
            try std.testing.expectEqual(b, points[points.len - 1]);
            for (points[1..], points[0 .. points.len - 1]) |next, previous| try std.testing.expect(next.x == previous.x or next.y == previous.y);
            try std.testing.expectEqual(a, pointAlong(points, 0).at);
            try std.testing.expectEqual(b, pointAlong(points, 1000).at);
        };
    };
}
test "crew world arc length advances monotonically" {
    const points = [_]Point{ .{ .x = 0, .y = 0 }, .{ .x = 100, .y = 0 }, .{ .x = 100, .y = 100 } };
    var previous: i32 = 0;
    for (0..1001) |i| {
        const p = pointAlong(&points, @intCast(i));
        const progress = p.at.x + p.at.y;
        try std.testing.expect(progress >= previous);
        previous = progress;
    }
    try std.testing.expectEqual(art.Facing.right, pointAlong(&points, 200).facing);
    try std.testing.expectEqual(art.Facing.down, pointAlong(&points, 800).facing);
}

test "crew world overflow stays unique outside facilities and walks orthogonally" {
    for (std.enums.values(art.Scale)) |scale| {
        const s = size(scale);
        for (0..model.max_employees - capacity(.library)) |i| {
            const p = overflow(scale, @intCast(i));
            try std.testing.expect(p.x >= 0 and p.y >= 0 and p.x < s.w and p.y < s.h);
            for (0..i) |j| try std.testing.expect(!same(p, overflow(scale, @intCast(j))));
            for (rooms) |room| {
                const f = facility(scale, room);
                const sprite = buildingAt(scale, room);
                try std.testing.expect(!(p.x >= f.at.x and p.x < f.at.x + footprint(sprite) and p.y >= f.at.y and p.y < f.at.y + sprite.h));
                var storage: [12]Point = undefined;
                const a = slot(scale, room, 0).?;
                const points = path(scale, room, a, room, p, &storage);
                for (points[1..], points[0 .. points.len - 1]) |next, previous| try std.testing.expect(next.x == previous.x or next.y == previous.y);
                try std.testing.expectEqual(a, pointAlong(points, 0).at);
                try std.testing.expectEqual(p, pointAlong(points, 1000).at);
            }
        }
    }
}

test "crew world roads avoid facility footprints except the gate passage" {
    for (std.enums.values(art.Scale)) |scale| {
        for (rooms) |room| {
            const bends = approach(scale, room);
            const points = [_]Point{ door(scale, room), bends[0], bends[1], plaza(scale) };
            for (points[1..], points[0 .. points.len - 1]) |b, a| {
                for (rooms) |other| {
                    if (other == .approval_desk) continue;
                    const f = facility(scale, other);
                    const sprite = buildingAt(scale, other);
                    const right = f.at.x + footprint(sprite) - 1;
                    const bottom = f.at.y + sprite.h - 1;
                    const intersects = if (a.x == b.x)
                        a.x >= f.at.x and a.x <= right and @max(a.y, b.y) >= f.at.y and @min(a.y, b.y) <= bottom
                    else
                        a.y >= f.at.y and a.y <= bottom and @max(a.x, b.x) >= f.at.x and @min(a.x, b.x) <= right;
                    try std.testing.expect(!intersects);
                }
            }
        }
    }
}
