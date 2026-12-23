//! Pure-Zig PNG renderer for Prototype Canvas snapshots.
//! Renders the device Artboard, wireframe placeholders, realized UI visual blocks,
//! `#N` region badges, and hand-drawn user pen strokes so the coding agent sees
//! the exact visual layout + freehand annotations.

const std = @import("std");
const state = @import("state.zig");
const visual_raster = @import("../visual/raster.zig");
const Allocator = std.mem.Allocator;

const Framebuffer = visual_raster.Framebuffer;
const Palette = visual_raster.Palette;
const Rgba = visual_raster.Rgba;

pub const default_png_width: u32 = 1280;
pub const default_png_height: u32 = 820;

pub fn renderBlueprintPng(
    alloc: Allocator,
    board: *const state.WhiteboardStore,
    width: u32,
    height: u32,
    theme: visual_raster.Theme,
) ![]u8 {
    var fb = try Framebuffer.init(alloc, width, height);
    defer fb.deinit(alloc);
    fb.text_scale = 1;
    const pal = Palette.of(theme);
    fb.clear(pal.paper);

    // Subtle dot grid outside the artboard.
    var gy: i32 = 16;
    while (gy < @as(i32, @intCast(height))) : (gy += 24) {
        var gx: i32 = 16;
        while (gx < @as(i32, @intCast(width))) : (gx += 24) {
            fb.fillRect(gx, gy, 2, 2, pal.grid);
        }
    }

    const margin: f32 = 36.0;
    const chrome_h: f32 = 34.0;
    const ab_w = @max(320.0, board.artboard.width);
    const ab_h = @max(400.0, board.artboard.height);
    const avail_w = @as(f32, @floatFromInt(width)) - margin * 2.0;
    const avail_h = @as(f32, @floatFromInt(height)) - margin * 2.0 - chrome_h;
    const scale = @min(1.2, @min(avail_w / ab_w, avail_h / ab_h));
    const draw_w = ab_w * scale;
    const draw_h = ab_h * scale;
    const origin_x = (@as(f32, @floatFromInt(width)) - draw_w) * 0.5;
    const origin_y = margin + chrome_h + (avail_h - draw_h) * 0.5;

    // Artboard window frame + browser/app chrome bar.
    fb.fillRoundedRect(origin_x, origin_y - chrome_h, draw_w, draw_h + chrome_h, 12.0, pal.surface);
    fb.strokeRoundedRect(origin_x, origin_y - chrome_h, draw_w, draw_h + chrome_h, 12.0, 1.5, pal.border);
    fb.fillRect(@intFromFloat(origin_x), @intFromFloat(origin_y - 1), @intFromFloat(draw_w), 1, pal.border);
    fb.fillCircle(origin_x + 16, origin_y - chrome_h * 0.5, 4.0, pal.bad.withAlpha(180));
    fb.fillCircle(origin_x + 30, origin_y - chrome_h * 0.5, 4.0, pal.warn.withAlpha(180));
    fb.fillCircle(origin_x + 44, origin_y - chrome_h * 0.5, 4.0, pal.good.withAlpha(180));
    _ = try fb.drawText(alloc, @intFromFloat(origin_x + draw_w * 0.5), @intFromFloat(origin_y - chrome_h + 9), board.artboard.routeText(), pal.secondary, .center, @intFromFloat(draw_w - 140));

    // Render regions sorted by area descending so nested UI sits on top.
    const order = try alloc.alloc(usize, board.boxes.items.len);
    defer alloc.free(order);
    for (order, 0..) |*slot, i| slot.* = i;
    const SortCtx = struct {
        boxes: []const state.Box,
        fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return ctx.boxes[a].area() > ctx.boxes[b].area();
        }
    };
    std.mem.sort(usize, order, SortCtx{ .boxes = board.boxes.items }, SortCtx.lessThan);

    for (order) |idx| {
        const box = &board.boxes.items[idx];
        const rx = origin_x + box.x * scale;
        const ry = origin_y + box.y * scale;
        const rw = @max(40.0, box.w * scale);
        const rh = @max(30.0, box.h * scale);

        if (box.fidelity == .wireframe) {
            fb.fillRoundedRect(rx, ry, rw, rh, 8.0, pal.paper.mix(pal.surface, 0.5));
            fb.drawDashedLine(rx + 2, ry + 2, rx + rw - 2, ry + 2, 1.5, 6.0, pal.secondary);
            fb.drawDashedLine(rx + rw - 2, ry + 2, rx + rw - 2, ry + rh - 2, 1.5, 6.0, pal.secondary);
            fb.drawDashedLine(rx + rw - 2, ry + rh - 2, rx + 2, ry + rh - 2, 1.5, 6.0, pal.secondary);
            fb.drawDashedLine(rx + 2, ry + rh - 2, rx + 2, ry + 2, 1.5, 6.0, pal.secondary);
        } else {
            const fill = switch (box.ui_kind) {
                .sidebar, .navbar => pal.paper,
                .hero => pal.surface.mix(pal.accent, 0.06),
                .modal => pal.surface,
                else => pal.surface,
            };
            fb.fillRoundedRect(rx, ry, rw, rh, 8.0, fill);
            fb.strokeRoundedRect(rx, ry, rw, rh, 8.0, 1.5, pal.border);
        }

        // Numbered badge pill (#1, #2...) for unambiguous coding-agent grounding.
        var num_buf: [16]u8 = undefined;
        const num_str = std.fmt.bufPrint(&num_buf, "#{d}", .{box.num}) catch "#";
        const badge_w: f32 = @floatFromInt(@max(26, @as(i32, @intCast(num_str.len)) * 9 + 10));
        fb.fillRoundedRect(rx + 8, ry + 8, badge_w, 19, 4.0, pal.accent);
        _ = try fb.drawText(alloc, @intFromFloat(rx + 8 + badge_w * 0.5), @intFromFloat(ry + 9), num_str, pal.paper, .center, null);

        const label_x: i32 = @intFromFloat(rx + 14 + badge_w);
        const label_max: i32 = @max(20, @as(i32, @intFromFloat(rw - badge_w - 22)));
        _ = try fb.drawText(alloc, label_x, @intFromFloat(ry + 10), box.title, pal.primary, .left, label_max);

        // Subtle visual skeleton/archetype lines inside the region.
        if (rh > 56) {
            const inner_y = ry + 36;
            const inner_w = @max(20.0, rw - 20.0);
            switch (box.ui_kind) {
                .kpi_row => {
                    const cw = (inner_w - 16) / 3.0;
                    for (0..3) |ci| {
                        const cx = rx + 10 + @as(f32, @floatFromInt(ci)) * (cw + 8);
                        fb.fillRoundedRect(cx, inner_y, cw, @max(18.0, rh - 46), 6.0, pal.paper);
                        fb.strokeRoundedRect(cx, inner_y, cw, @max(18.0, rh - 46), 6.0, 1.0, pal.border);
                    }
                },
                .chart => {
                    fb.drawThickLine(rx + 14, ry + rh - 18, rx + rw - 14, ry + rh - 18, 1.5, pal.border);
                    fb.drawThickLine(rx + 18, ry + rh - 26, rx + rw * 0.38, ry + rh * 0.52, 2.2, pal.accent);
                    fb.drawThickLine(rx + rw * 0.38, ry + rh * 0.52, rx + rw * 0.68, ry + rh * 0.64, 2.2, pal.accent);
                    fb.drawThickLine(rx + rw * 0.68, ry + rh * 0.64, rx + rw - 18, inner_y + 10, 2.2, pal.accent);
                },
                else => {
                    _ = try fb.drawText(alloc, @intFromFloat(rx + 10), @intFromFloat(inner_y), @tagName(box.ui_kind), pal.muted, .left, @intFromFloat(inner_w));
                },
            }
        }
    }

    // Render hand-drawn user pen strokes on top of the artboard.
    for (board.strokes.items) |st| {
        if (st.points.len < 2) continue;
        const col = if (std.mem.eql(u8, st.color, "ink")) pal.primary else pal.accent;
        for (st.points[0 .. st.points.len - 1], st.points[1..]) |a, b| {
            fb.drawThickLine(
                origin_x + a[0] * scale,
                origin_y + a[1] * scale,
                origin_x + b[0] * scale,
                origin_y + b[1] * scale,
                st.width * scale,
                col,
            );
        }
    }

    if (board.user_pointer.active) {
        const px = origin_x + board.user_pointer.x * scale;
        const py = origin_y + board.user_pointer.y * scale;
        fb.strokeCircle(px, py, 12.0, 2.0, pal.accent);
        fb.fillCircle(px, py, 4.0, pal.accent);
    }

    return visual_raster.encodePngRgba(alloc, &fb);
}

const testing = std.testing;

test "whiteboard prototype raster renders artboard, realized UI, and pen strokes to PNG" {
    const alloc = testing.allocator;
    var store = state.WhiteboardStore.init(alloc);
    defer store.deinit();

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc,
        \\{"ops":[
        \\  {"op":"set_title","title":"Prototype PNG"},
        \\  {"op":"upsert_box","id":"nav","title":"Top Bar","ui_kind":"navbar","x":16,"y":16,"w":1088,"h":56},
        \\  {"op":"upsert_box","id":"chart","title":"Revenue Trend","ui_kind":"chart","x":240,"y":220,"w":640,"h":240},
        \\  {"op":"add_stroke","color":"accent","points":[[250,240],[340,250],[360,310]]}
        \\]}
    , .{});
    defer parsed.deinit();
    _ = try store.applyOps(parsed.value.object.get("ops").?.array.items, .user, 100);

    const png = try renderBlueprintPng(alloc, &store, 640, 420, .light);
    defer alloc.free(png);
    try testing.expect(png.len > 100);
    try testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
}
