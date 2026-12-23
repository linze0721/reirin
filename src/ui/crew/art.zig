const std = @import("std");
const pixel = @import("pixel.zig");
const model = @import("../../core/crew/model.zig");

pub const Scale = enum { full, outpost };
pub const Class = enum { knight, mercenary, strategist, herald, ranger };
pub const Facing = enum { down, up, left, right };
pub const Pose = enum { idle0, idle1, think, work0, work1, raise, slump, cheer, walk0, walk1, walk2, walk3 };
pub const Bubble = enum { think, alert, storm };

const class_count = std.enums.values(Class).len;

// ASCII is an authoring alphabet, never terminal output. Lowercase cloth x/y
// is remapped at blit time; '.' is transparent. Geometry and unknown ink fail
// at comptime instead of producing malformed sprites at runtime.
fn ink(c: u8) pixel.Slot {
    return switch (c) {
        '.' => .clear,
        'g' => .grass,
        'G' => .grass_dark,
        'j' => .grass_light,
        'd' => .dirt,
        'D' => .dirt_dark,
        's' => .sand,
        '~' => .water,
        'v' => .water_light,
        'l' => .leaf,
        'L' => .leaf_dark,
        't' => .trunk,
        'T' => .stone_top,
        'F' => .stone_front,
        'S' => .stone_dark,
        'b' => .brick,
        'w' => .wood_light,
        'W' => .wood,
        'X' => .wood_dark,
        'a' => .roof_a_top,
        'A' => .roof_a_front,
        'e' => .roof_b_top,
        'E' => .roof_b_front,
        'c' => .roof_c_top,
        'C' => .roof_c_front,
        'm' => .metal,
        'M' => .metal_dark,
        '$' => .gold,
        '*' => .white,
        'k' => .black,
        'i' => .ink,
        'p' => .paper,
        'h' => .shadow,
        'n' => .skin,
        'N' => .skin_dark,
        'r' => .hair,
        'R' => .hair_light,
        'x' => .cloth,
        'y' => .cloth_dark,
        'f' => .fire,
        'H' => .fire_hot,
        'o' => .ember,
        'u' => .window_dark,
        'U' => .window_lit,
        '!' => .lantern,
        'z' => .magic,
        '+' => .spark,
        '1' => .ui_panel,
        '2' => .ui_panel_light,
        '3' => .ui_shadow,
        '4' => .ui_accent,
        '5' => .ui_text,
        '6' => .ui_text_dim,
        '7' => .ui_good,
        '8' => .ui_warn,
        '9' => .ui_bad,
        '0' => .ui_select,
        ',' => .rain,
        ':' => .snow,
        else => @compileError("unknown fortress sprite ink"),
    };
}
pub fn sprite(comptime rows: []const []const u8) pixel.Sprite {
    @setEvalBranchQuota(200_000);
    if (rows.len == 0 or rows[0].len == 0) @compileError("empty fortress sprite");
    const w = rows[0].len;
    const data = comptime blk: {
        var px: [w * rows.len]pixel.Slot = undefined;
        for (rows, 0..) |row, y| {
            if (row.len != w) @compileError("unequal fortress sprite row widths");
            for (row, 0..) |c, x| px[y * w + x] = ink(c);
        }
        break :blk px;
    };
    return .{ .w = w, .h = rows.len, .px = &data };
}

// Each base is the original 8×12 half-block silhouette doubled horizontally,
// so its physical size and proportions match the half-block renderer exactly
// (a quadrant sub-pixel is half a column wide); the extra horizontal sub-pixels
// carry eyes, visors, buckles, and trim. Rows 0-3 head, 4-8 torso with arms on
// rows 5-6, 9-10 legs, 11 feet (moved up when the contact shadow is added).
const full_bases = [class_count]pixel.Sprite{
    sprite(&.{ "....mmmmmmmm....", "..mm*m**mmmm....", "..mminnninmm....", "....nnNNnn......", "..mmxx$$xxxxmm..", "mmxxxxxxxxxxxxmm", "mmMxyyyyyyxxxMmm", "..xxyyyyyyyyxx..", "....yyyyyyyy....", "....MMmmmmMM....", "....MM....MM....", "..XXXX....XXXX.." }),
    sprite(&.{ "....rrrrrrrr....", "..rrrrRRrrrrrr..", "..rrninnninnrr..", "....nnNNnnnn....", "..xxxxxxxxxxxx..", "nnxxxxxyyxxxxxnn", "nnxxyyyyyyxxxxnn", "..xxyyyyyyyyxx..", "....yyyyyyyy....", "....WWwXXwWW....", "....WW....WW....", "..XXXX....XXXX.." }),
    sprite(&.{ "......xxxx......", "....xxyxxxxx....", "..xxxyxxxxyy....", "....ninnninn....", "..xxxxxxxxxxxx..", "nnxxyyy$$yyyxxnn", "..xxyyyyyyyyxx..", "..xxyyyxyyyyxx..", "..xxyyyyxyyyxx..", "..xxyyyyyyyyxx..", "....yy....yy....", "..XXXX....XXXX.." }),
    sprite(&.{ "..........aa....", "....mmmmmma$aa..", "..mmninninmm....", "....nnnnnnnn....", "..xxxx$$xxxxxx..", "nnxxyyyyyyyyxxmm", "nnxxyyyyyyyyxxmm", "..xxyyyyyyyyxxmm", "....yyyyyyyymm..", "....WW$$wwWWmm..", "....WW....WWmm..", "..XXXX....XXXX.." }),
    sprite(&.{ "......llll......", "....llLllLll....", "..llllnnnnllll..", "..lllliNnillll..", "..llxxxxyyxxll..", "ttllxxyyyyxxlltt", "ttllxxyyyyxxlltt", "..llxxyyyyxxll..", "....yyyyyyyy....", "....WWwXXwWW....", "....WW....WW....", "..XXXX....XXXX.." }),
};
// Outpost bases: the original 4×6 silhouettes doubled horizontally. Row 0-1
// head, 2-3 torso with arms on row 3, 4 legs, 5 feet.
const small_bases = [class_count]pixel.Sprite{
    sprite(&.{ "..mmmm..", "mmninnmm", "xxxxxxxx", "xxyyyyxx", "..MMMM..", "XX....XX" }),
    sprite(&.{ "..rrrr..", "rrninnrr", "xxxxxxxx", "xxyyyyxx", "..WWWW..", "XX....XX" }),
    sprite(&.{ "....xx..", "..xxxxxx", "..ninn..", "xxyyyyxx", "xxyyyyxx", "..XXXX.." }),
    sprite(&.{ "......aa", "..mmmm$$", "..ninnmm", "xxyyyymm", "..WWWWmm", "XX..XXmm" }),
    sprite(&.{ "..llll..", "llninnll", "llxxxxll", "ttyyyytt", "..WWWW..", "XX....XX" }),
};
const pose_count = std.enums.values(Pose).len;
fn Bank(comptime scale: Scale) type {
    return [class_count][pose_count][4][if (scale == .full) 16 * 12 else 8 * 6]pixel.Slot;
}
/// Keeps the authored dimensions: the final row is reserved for the contact
/// shadow (feet move up into the row above), then only transparent neighbors
/// of the posed silhouette are inked.
fn finishCharacter(comptime w: usize, comptime h: usize, px: *[w * h]pixel.Slot, walking: bool) void {
    if (walking) {
        for (0..w) |x| if (px[(h - 2) * w + x] != .clear) {
            px[(h - 3) * w + x] = px[(h - 2) * w + x];
            px[(h - 2) * w + x] = .clear;
        };
    }
    for (0..w) |x| {
        if (px[(h - 1) * w + x] != .clear) px[(h - 2) * w + x] = px[(h - 1) * w + x];
        px[(h - 1) * w + x] = .clear;
    }
    // Small walking poses can cover the shoulder: retain one class-colored
    // highlight so the palette's night-light floor always has a visible pixel.
    if (std.mem.findScalar(pixel.Slot, px, .cloth) == null) {
        if (std.mem.findScalar(pixel.Slot, px, .cloth_dark)) |i| px[i] = .cloth;
    }
    const silhouette = px.*;
    // A two-row soft ellipse anchors every pose, including raised arms and steps.
    for (h - 2..h) |y| {
        const inset: usize = if (y == h - 2) w / 4 else w / 8;
        for (inset..w - inset) |x| {
            if (px[y * w + x] == .clear) px[y * w + x] = .shadow;
        }
    }
    // The outline is one terminal column (two sub-pixels) wide and one
    // sub-pixel tall, matching the half-block silhouette: edge cells stay
    // single-color halves instead of mixing outline and ground in one cell.
    for (0..h) |y| for (0..w) |x| {
        if (px[y * w + x] != .clear) continue;
        const neighboring = (x > 0 and silhouette[y * w + x - 1] != .clear) or
            (x > 1 and silhouette[y * w + x - 2] != .clear) or
            (x + 1 < w and silhouette[y * w + x + 1] != .clear) or
            (x + 2 < w and silhouette[y * w + x + 2] != .clear) or
            (y > 0 and silhouette[(y - 1) * w + x] != .clear) or
            (y + 1 < h and silhouette[(y + 1) * w + x] != .clear);
        if (neighboring) px[y * w + x] = .black;
    };
}
fn put(comptime w: usize, px: []pixel.Slot, x: usize, y: usize, slot: pixel.Slot) void {
    px[y * w + x] = slot;
}
/// Four-phase walk on the last two authored rows (legs and feet): contact,
/// passing, mirrored contact, mirrored passing. Only the legs move, so each
/// step repaints two rows. Positions are in sub-pixels, two per original pixel.
fn walkLegs(comptime scale: Scale, comptime w: usize, comptime h: usize, px: []pixel.Slot, pose: Pose) void {
    const phase: usize = @intFromEnum(pose) - @intFromEnum(Pose.walk0);
    const legs = h - 2;
    const feet = h - 1;
    @memset(px[legs * w ..], .clear);
    if (scale == .full) {
        switch (phase) {
            0, 2 => {
                // Wide stance: one boot forward (feet row), the other back (legs row).
                const front: usize = if (phase == 0) 2 else 10;
                const back: usize = if (phase == 0) 10 else 2;
                for (front..front + 4) |x| put(w, px, x, feet, .wood_dark);
                for (back..back + 4) |x| put(w, px, x, legs, .wood_dark);
                put(w, px, 4, legs, .metal_dark);
                put(w, px, 11, legs, .metal_dark);
            },
            else => {
                // Passing: legs together, one boot lifted half a step.
                const planted: usize = if (phase == 1) 8 else 4;
                const lifted: usize = if (phase == 1) 4 else 8;
                for (planted..planted + 4) |x| put(w, px, x, feet, .wood_dark);
                for (lifted..lifted + 4) |x| put(w, px, x, legs, .wood_dark);
            },
        }
    } else {
        const boots: []const usize = switch (phase) {
            0 => &.{ 0, 1, 6, 7 },
            1 => &.{ 4, 5 },
            2 => &.{ 1, 2, 5, 6 },
            else => &.{ 2, 3 },
        };
        for (boots) |x| put(w, px, x, feet, .wood_dark);
        put(w, px, if (phase % 2 == 0) 3 else 6, legs, .wood_dark);
    }
}
fn makeBank(comptime scale: Scale) Bank(scale) {
    @setEvalBranchQuota(4_000_000);
    const w: usize = if (scale == .full) 16 else 8;
    const h: usize = if (scale == .full) 12 else 6;
    const full = scale == .full;
    // Arm and head anchors in the authored bases.
    const hand_y: usize = if (full) 6 else 3;
    const left_hand: usize = 0;
    const right_hand: usize = w - 1;
    const head_rows: usize = if (full) 4 else 3;
    var bank: Bank(scale) = undefined;
    for (std.enums.values(Class), 0..) |class, ci| {
        const base = if (full) full_bases[ci] else small_bases[ci];
        for (std.enums.values(Pose), 0..) |pose, pi| {
            for (std.enums.values(Facing), 0..) |facing, fi| {
                var px: [w * h]pixel.Slot = undefined;
                @memcpy(&px, base.px);
                if (facing == .up) {
                    for (0..head_rows) |y| for (0..w) |x| {
                        const p = px[y * w + x];
                        if (p == .skin or p == .skin_dark or p == .ink) px[y * w + x] = switch (class) {
                            .knight => .metal_dark,
                            .mercenary => .hair,
                            .ranger => .leaf_dark,
                            else => .cloth_dark,
                        };
                    };
                } else if (facing == .left or facing == .right) {
                    // Right profile; left mirrors it below. The face shifts
                    // toward the facing side with one eye and a nose tip.
                    const eye_y: usize = if (full) 2 else 1;
                    for (0..w) |x| {
                        if (px[eye_y * w + x] == .ink) px[eye_y * w + x] = .skin;
                    }
                    if (full) {
                        put(w, &px, 10, 2, .ink);
                        put(w, &px, 12, 3, .skin);
                        put(w, &px, 4, 2, .hair);
                        put(w, &px, 5, 2, .hair);
                    } else {
                        put(w, &px, 5, 1, .ink);
                        put(w, &px, 6, 1, .skin);
                    }
                }
                const tool: pixel.Slot = if (class == .strategist) .paper else .metal;
                switch (pose) {
                    .idle0 => {},
                    .idle1 => {
                        // Breath: only the crown settles by one sub-pixel, so
                        // the face and its fine detail never repaint while idle.
                        const crown: usize = if (full) 2 else 1;
                        var y = crown;
                        while (y > 0) {
                            y -= 1;
                            for (0..w) |x| {
                                if (px[y * w + x] != .clear) px[(y + 1) * w + x] = px[y * w + x];
                            }
                        }
                        @memset(px[0..w], .clear);
                    },
                    .slump => {
                        // The head sinks two sub-pixels (one on the outpost).
                        const rows: usize = if (full) 4 else 2;
                        const drop: usize = if (full) 2 else 1;
                        var y = rows;
                        while (y > 0) {
                            y -= 1;
                            for (0..w) |x| px[(y + drop) * w + x] = px[y * w + x];
                        }
                        @memset(px[0 .. w * drop], .clear);
                    },
                    .think => {
                        // One hand rises to the chin.
                        put(w, &px, right_hand, hand_y, .clear);
                        put(w, &px, right_hand - 1, hand_y, .clear);
                        if (full) {
                            put(w, &px, 12, 4, .skin);
                            put(w, &px, 12, 3, .skin_dark);
                        } else put(w, &px, 6, 1, .skin);
                    },
                    .work0, .work1 => {
                        put(w, &px, left_hand, hand_y, .skin);
                        put(w, &px, right_hand, hand_y, .skin);
                        if (pose == .work0) {
                            put(w, &px, right_hand, hand_y - 1, tool);
                            if (full) put(w, &px, right_hand, hand_y - 2, tool);
                        } else {
                            const top: usize = if (full) 1 else 0;
                            put(w, &px, right_hand, top, tool);
                            if (full) {
                                put(w, &px, right_hand, top + 1, .wood);
                                put(w, &px, right_hand, top + 2, .wood);
                            }
                            put(w, &px, right_hand, hand_y - 1, .skin);
                        }
                    },
                    .raise, .cheer => {
                        const top: usize = 0;
                        for (top + 1..hand_y) |y| {
                            put(w, &px, right_hand, y, .skin);
                            if (pose == .cheer) put(w, &px, left_hand, y, .skin);
                        }
                        put(w, &px, right_hand, top, if (class == .ranger) .wood_light else .gold);
                        if (pose == .cheer) put(w, &px, left_hand, top, .spark);
                    },
                    .walk0, .walk1, .walk2, .walk3 => walkLegs(scale, w, h, &px, pose),
                }
                if (facing == .left) for (0..h) |y| {
                    for (0..w / 2) |x| std.mem.swap(pixel.Slot, &px[y * w + x], &px[y * w + w - 1 - x]);
                };
                finishCharacter(w, h, &px, pose == .walk0 or pose == .walk1 or pose == .walk2 or pose == .walk3);
                bank[ci][pi][fi] = px;
            }
        }
    }
    return bank;
}
const full_bank = makeBank(.full);
const small_bank = makeBank(.outpost);
pub fn character(scale: Scale, class: Class, pose: Pose, facing: Facing) pixel.Sprite {
    const c = @intFromEnum(class);
    const p = @intFromEnum(pose);
    const f = @intFromEnum(facing);
    return if (scale == .full) .{ .w = 16, .h = 12, .px = &full_bank[c][p][f] } else .{ .w = 8, .h = 6, .px = &small_bank[c][p][f] };
}
const cloth_colors = [_][2]pixel.Slot{ .{ .cloth_s0, .cloth_s0_dark }, .{ .cloth_s1, .cloth_s1_dark }, .{ .cloth_s2, .cloth_s2_dark }, .{ .cloth_s3, .cloth_s3_dark }, .{ .cloth_s4, .cloth_s4_dark }, .{ .cloth_s5, .cloth_s5_dark } };
const class_colors = [class_count][2]pixel.Slot{ .{ .knight_cloth, .knight_cloth_dark }, .{ .cloth_s0, .cloth_s0_dark }, .{ .strategist_cloth, .strategist_cloth_dark }, .{ .herald_cloth, .herald_cloth_dark }, .{ .ranger_cloth, .ranger_cloth_dark } };
const remaps = blk: {
    var result: [class_count][cloth_colors.len][2]pixel.Remap = undefined;
    for (0..class_count) |c| for (0..cloth_colors.len) |color| {
        const pair = if (c == @intFromEnum(Class.mercenary)) cloth_colors[color] else class_colors[c];
        result[c][color] = .{ .{ .from = .cloth, .to = pair[0] }, .{ .from = .cloth_dark, .to = pair[1] } };
    };
    break :blk result;
};
pub fn clothRemap(class: Class, color_slot: u8) []const pixel.Remap {
    return &remaps[@intFromEnum(class)][color_slot % cloth_colors.len];
}
/// Head and shoulders of the full base at 2× in both axes: 32×16 sub-pixels,
/// sixteen columns by eight rows.
const portraits = blk: {
    @setEvalBranchQuota(40_000);
    var result: [class_count][32 * 16]pixel.Slot = undefined;
    for (0..class_count) |c| for (0..16) |y| for (0..32) |x| {
        const color = full_bases[c].px[(y / 2) * 16 + x / 2];
        result[c][y * 32 + x] = if (color == .cloth) class_colors[c][0] else if (color == .cloth_dark) class_colors[c][1] else color;
    };
    break :blk result;
};
pub fn portrait(class: Class) pixel.Sprite {
    return .{ .w = 32, .h = 16, .px = &portraits[@intFromEnum(class)] };
}
fn reduced(comptime source: pixel.Sprite) pixel.Sprite {
    const w = (source.w + 1) / 2;
    const h = (source.h + 1) / 2;
    const data = comptime blk: {
        var px: [w * h]pixel.Slot = undefined;
        for (0..h) |y| for (0..w) |x| {
            const a = source.px[y * 2 * source.w + x * 2];
            const b = source.px[y * 2 * source.w + @min(x * 2 + 1, source.w - 1)];
            px[y * w + x] = if (a != .clear) a else b;
        };
        break :blk px;
    };
    return .{ .w = w, .h = h, .px = &data };
}
fn atScale(scale: Scale, comptime source: pixel.Sprite) pixel.Sprite {
    return if (scale == .full) source else reduced(source);
}
// Effects, bubbles, and markers are authored at full-scale sub-pixel width;
// the outpost halves both axes.
const think_a = sprite(&.{ "....pppppppppp....", "..pppppppppppppp..", ".ppppiipppiipppppp", "..pppppppppppppp..", "......pp..........", ".....p............" });
const think_b = sprite(&.{ "....pppppppppp....", "..pppppppppppppp..", ".pppppppiippppiipp", "..pppppppppppppp..", "......pp..........", ".....p............" });
const alert_a = sprite(&.{ "....pppppp....", "..ppppiipppp..", "..ppppiipppp..", "..ppppiipppp..", "..pppppppppp..", "..ppppiipppp..", "....pppppp...." });
const alert_b = sprite(&.{ "....$$$$$$....", "..$$$$ii$$$$..", "..$$$$ii$$$$..", "..$$$$ii$$$$..", "..$$$$$$$$$$..", "..$$$$ii$$$$..", "....$$$$$$...." });
const storm_a = sprite(&.{ "....SSSSSSSS......", "..SSSSFSSSSSSSS...", "SSSSSSSSSSFSSSSSS.", "...,...,...,......", "..,...,...,.......", "......,..........." });
const storm_b = sprite(&.{ "....SSSSSSSS......", "..SSSSSSSSFSSSS...", "SSSSFSSSSSSSSSSSS.", "..,...,...,.......", "...,...,...,......", "........,........." });
/// Two-frame effect: `a` for frames 0-1 and `b` for frames 2-3 of every four.
fn alternating(scale: Scale, comptime a: pixel.Sprite, comptime b: pixel.Sprite, frame: u16) pixel.Sprite {
    return if (frame % 4 >= 2) atScale(scale, b) else atScale(scale, a);
}
pub fn bubble(scale: Scale, kind: Bubble, frame: u16) pixel.Sprite {
    return switch (kind) {
        .think => alternating(scale, think_a, think_b, frame),
        .alert => alternating(scale, alert_a, alert_b, frame),
        .storm => alternating(scale, storm_a, storm_b, frame),
    };
}
const page_a = sprite(&.{ "....ppp....ppp......", "..ppppp....ppppp....", "pppiippppppiipppp...", "pppppppppppppppp....", "......WWWWWW........", "........WW.........." });
const page_b = sprite(&.{ "..ppp........ppp....", "ppiipp....ppiipp....", "..pppppppppppppp....", "....pppppppppp......", "......WWWWWW........", "........WW.........." });
const spark_a = sprite(&.{ "....+.........+.....", "........+...........", "..+.........+.......", "........mm..........", "....mmmmMMmmmm......", "......MMMMMM........" });
const spark_b = sprite(&.{ "........+...........", "..+...........+.....", "......+...+.........", "........mm..........", "....mmmmMMmmmm......", "......MMMMMM........" });
const brew_a = sprite(&.{ "......z.............", "..........zz........", "....z...............", "....mmzzzzzzmm......", "......MzzzzM........", "........MM.........." });
const brew_b = sprite(&.{ "............zz......", "....zz..............", "..........z.........", "....mmzzzzzzmm......", "......MzzzzM........", "........MM.........." });
const gate_a = sprite(&.{ "......mmmm..........", "....mm!!!!mm........", "....mm!!!!mm........", "......mmmm..........", "........mm..........", "........mm.........." });
const gate_b = sprite(&.{ "......mmmm..........", "....mmHHHHmm........", "....mmH!!Hmm........", "......mmmm..........", "........mm..........", "........mm.........." });
const map_a = sprite(&.{ "....................", "....pppppppppppp....", "....pp+ppppp$$pp....", "....pppp+ppppppp....", "....WWWWWWWWWWWW....", "......WW....WW......" });
const map_b = sprite(&.{ "....................", "....pppppppppppp....", "....pp$$ppppp+pp....", "....pppp$$pppppp....", "....WWWWWWWWWWWW....", "......WW....WW......" });
const banner_a = sprite(&.{ "..mmaaaaaaaaaa......", "..mmaaaaaaaa........", "..mmaaaaAAaaaa......", "..mmaaaaaaaaaa......", "..mm................", "..mm................" });
const banner_b = sprite(&.{ "..mm..aaaaaaaaaa....", "..mmaaaaaaaaaaaa....", "..mmaaAAaaaa........", "..mmaaaaaaaaaaaa....", "..mm................", "..mm................" });
pub fn workEffect(scale: Scale, room: model.Room, frame: u16) pixel.Sprite {
    return switch (room) {
        .library => alternating(scale, page_a, page_b, frame),
        .workshop => alternating(scale, spark_a, spark_b, frame),
        .terminal_lab => alternating(scale, brew_a, brew_b, frame),
        .approval_desk => alternating(scale, gate_a, gate_b, frame),
        .planning_board => alternating(scale, map_a, map_b, frame),
        .bullpen => alternating(scale, banner_a, banner_b, frame),
    };
}
// Two-tone rings: the accent half travels around the ellipse between frames.
const marker_a = sprite(&.{ "......44440000......", "..400..........044..", "......00004444......" });
const marker_b = sprite(&.{ "......00004444......", "..440..........004..", "......44440000......" });
const mini_marker_a = sprite(&.{ "...444000...", ".40......04.", "...000444..." });
const mini_marker_b = sprite(&.{ "...000444...", ".04......40.", "...444000..." });
pub fn selectionMarker(scale: Scale, frame: u16) pixel.Sprite {
    return if (scale == .full) (if (frame % 4 >= 2) marker_b else marker_a) else (if (frame % 4 >= 2) mini_marker_b else mini_marker_a);
}
