const std = @import("std");
const test_tier = @import("test_tier");
const motion = @import("../motion.zig");
const render_engine = @import("../render_engine.zig");
const render_request = @import("../render_request.zig");
const shimmer_runtime = @import("shimmer_runtime.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const Metrics = @import("../../core/shared/types.zig").Metrics;

const paint_plan = render_engine.paint_plan;
const frame_surface = render_engine.frame_surface;
const terminal_diff = render_engine.terminal_diff;

// Cover at least five breath periods and two sweep periods at each surface's
// cadence. Commit the initial paint but exclude it from the steady-state budget.
const duration_ms: i64 = 8_250;
const bytes_per_second_limit: usize = 3_072;
const short_label = "• Thinking";
const long_label = "• Reviewing terminal rendering and animation scheduling  step 2/5  0:47  esc esc to interrupt";

const FrameSink = struct {
    bytes: usize = 0,

    fn frameSink(self: *FrameSink) terminal_diff.FrameSink {
        return .{ .ctx = self, .write_frame = writeFrame };
    }

    fn writeFrame(ctx: *anyopaque, metrics: *Metrics, bytes: []const u8) terminal_diff.FrameSinkWriteResult {
        const self: *FrameSink = @ptrCast(@alignCast(ctx));
        self.bytes += bytes.len;
        metrics.ansi_bytes += bytes.len;
        return .complete;
    }
};

const Scenario = union(enum) {
    thinking: []const u8,
    welcome,

    fn name(self: Scenario) []const u8 {
        return switch (self) {
            .thinking => |label| label,
            .welcome => "welcome glint",
        };
    }
};

fn budgetPlan(thinking: bool) paint_plan.PaintPlan {
    return .{
        .layout = .{
            .rows = 40,
            .cols = 120,
            .content_bottom = 37,
            .divider_top_row = 38,
            .input_row = 38,
            .divider_bottom_row = 39,
            .hint_row = 40,
        },
        .viewport = .{
            .top_row = 2,
            .bottom_row = if (thinking) 36 else 37,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 1,
            .last_visible_row = 2,
        },
        .footer = .{
            .top = 38,
            .top_divider = 38,
            .banner = 38,
            .banner_active = false,
            .input_base = 38,
            .picker_divider = 39,
            .picker_start = 40,
            .bottom_divider = 39,
            .hint = 40,
            .total_rows = 3,
        },
        .activity = if (thinking)
            .{ .transient_row = .{ .row = 37, .gap_above_rows = 0 } }
        else
            .none,
        .preserved_band = .{ .top = 1, .bottom = 1, .owner = .preserved_shell },
        .transcript_band = .{ .top = 2, .bottom = if (thinking) 36 else 37, .owner = .transcript },
        .activity_band = if (thinking)
            .{ .top = 37, .bottom = 37, .owner = .activity }
        else
            paint_plan.FrameBand.empty(.activity),
        .footer_band = .{ .top = 38, .bottom = 40, .owner = .footer },
        .invalidation = paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = 38, .col = 3, .visible = true },
        .bottom_reserved_rows = 0,
        .preserve_scrollback = true,
    };
}

fn expectMotionBudget(scenario: Scenario, color: motion.ColorCapability) !void {
    const alloc = std.testing.allocator;
    const plan = budgetPlan(scenario == .thinking);
    var previous = try vt_emulator.Grid.init(alloc, plan.layout.cols, plan.layout.rows);
    defer previous.deinit();
    var scratch: terminal_diff.FrameScratch = .{};
    defer scratch.deinit(alloc);
    var sink: FrameSink = .{};
    var metrics: Metrics = .{};
    var first_frame_bytes: usize = 0;
    var changed_frames: usize = 0;
    const frame_ms: i64 = switch (scenario) {
        .thinking => 33,
        .welcome => motion.spec.specs.get(.wordmark_sweep).kind.loop.frame_ms,
    };
    var elapsed_ms: i64 = 0;
    var now_ms: i64 = 0;
    while (now_ms <= duration_ms) : (now_ms += frame_ms) {
        var surface = try frame_surface.FrameSurface.initFromShadowReusing(
            alloc,
            plan,
            previous,
            &scratch.surface_cells,
        );
        defer surface.deinit();
        const sample: motion.Sample = .{
            .now_ms = now_ms,
            .level = .full,
            .color = color,
            .loop_origin_ms = 0,
            .smooth = true,
        };
        elapsed_ms = now_ms;
        switch (scenario) {
            .thinking => |label| {
                const painted = try shimmer_runtime.paintActivityIntoSurface(&surface, .{
                    .label = label,
                    .sample = sample,
                    .style = .thinking,
                });
                try std.testing.expect(painted.painted);
                // Reject a static-label fallback masquerading as a cheap loop.
                try std.testing.expectEqual(
                    try std.unicode.utf8Decode(shimmer_runtime.spinnerFrame(sample)),
                    surface.cellAt(37, 1).?.codepoint,
                );
            },
            .welcome => {
                // Repaint the canonical underlay, never the previous overlay.
                _ = try surface.writeAnsiBand(
                    2,
                    1,
                    "\x1b[38;5;245mreirin 0123456789ab\x1b[0m  \x1b[1;38;5;255mType a request.\x1b[0m",
                    .transcript,
                    .same_owner,
                );
                var overlays: render_request.OverlayList = .{};
                try std.testing.expect(try shimmer_runtime.paintWordmarkSweep(&surface, 2, sample, 0, &overlays));
                try std.testing.expect(overlays.len >= "reirin".len);
            },
        }
        const before = sink.bytes;
        const result = try terminal_diff.flushFrame(.{
            .previous = &previous,
            .surface = &surface,
            .repaint_window = paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = true }),
            .synchronized_update = plan.synchronized_update,
            .scroll_plan = render_engine.frame_scroll_plan.FrameScrollPlan.none(plan.layout.rows, 2),
            .sink = sink.frameSink(),
            .metrics = &metrics,
            .scratch = &scratch,
        });
        try std.testing.expect(result.is_committed());
        try std.testing.expectEqual(result.bytes_written, sink.bytes - before);
        if (now_ms == 0) {
            first_frame_bytes = sink.bytes;
        } else if (result.changed_cells > 0) {
            changed_frames += 1;
        }
    }
    const measured_bytes = sink.bytes - first_frame_bytes;
    const measured_ms: usize = @intCast(elapsed_ms);
    const average = @as(f64, @floatFromInt(measured_bytes)) * 1000 / @as(f64, @floatFromInt(measured_ms));
    std.debug.print("\nmotion budget 120x40 full {s} {s}: {d:.2} B/s ({d} bytes / {d} ms, first frame excluded)\n", .{
        @tagName(color),
        scenario.name(),
        average,
        measured_bytes,
        measured_ms,
    });
    try std.testing.expect(measured_ms >= 8_000);
    try std.testing.expect(changed_frames > 1);
    try std.testing.expect(measured_bytes > 0);
    // Compare the exact rate; rounding the printed average cannot hide excess.
    try std.testing.expect(measured_bytes * 1000 <= bytes_per_second_limit * measured_ms);
}

test "motion budget at 120x40 stays within 3072 B/s for every scenario and color mode" {
    try test_tier.requireSlow();
    const scenarios = [_]Scenario{ .{ .thinking = short_label }, .{ .thinking = long_label }, .welcome };
    for (scenarios) |scenario| {
        for ([_]motion.ColorCapability{ .truecolor, .ansi256 }) |color| {
            try expectMotionBudget(scenario, color);
        }
    }
}

test "activity motion preserves label cells while advancing the spinner in both color modes" {
    const alloc = std.testing.allocator;
    const plan = budgetPlan(true);
    var previous = try vt_emulator.Grid.init(alloc, plan.layout.cols, plan.layout.rows);
    defer previous.deinit();
    for ([_]motion.ColorCapability{ .truecolor, .ansi256 }) |color| {
        for ([_]struct { now_ms: i64, glyph: u21 }{
            .{ .now_ms = 0, .glyph = '⠋' },
            .{ .now_ms = 132, .glyph = '⠙' },
        }) |frame| {
            var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, previous);
            defer surface.deinit();
            const result = try shimmer_runtime.paintActivityIntoSurface(&surface, .{
                .label = long_label,
                .sample = .{ .now_ms = frame.now_ms, .level = .full, .color = color, .loop_origin_ms = 0, .smooth = true },
            });
            try std.testing.expect(result.painted);
            try std.testing.expectEqual(@as(u16, 37), result.row);
            try std.testing.expectEqual(frame.glyph, surface.cellAt(37, 1).?.codepoint);
            try std.testing.expectEqual(@as(u21, 'R'), surface.cellAt(37, 3).?.codepoint);
            try std.testing.expectEqual(@as(u21, ' '), surface.cellAt(38, 1).?.codepoint);
        }
    }
}

test "welcome sweep retains wordmark characters and stays on its transcript row" {
    const alloc = std.testing.allocator;
    const plan = budgetPlan(false);
    var previous = try vt_emulator.Grid.init(alloc, plan.layout.cols, plan.layout.rows);
    defer previous.deinit();
    for ([_]motion.ColorCapability{ .truecolor, .ansi256 }) |color| {
        var surface = try frame_surface.FrameSurface.initFromShadow(alloc, plan, previous);
        defer surface.deinit();
        _ = try surface.writeAnsiBand(2, 1, "reirin 0123456789ab", .transcript, .same_owner);
        var overlays: render_request.OverlayList = .{};
        try std.testing.expect(try shimmer_runtime.paintWordmarkSweep(&surface, 2, .{
            .now_ms = 132,
            .level = .full,
            .color = color,
            .loop_origin_ms = 0,
            .smooth = true,
        }, 0, &overlays));
        for ("reirin", 1..) |letter, col| {
            try std.testing.expectEqual(@as(u21, letter), surface.cellAt(2, @intCast(col)).?.codepoint);
        }
        try std.testing.expectEqual(@as(u21, ' '), surface.cellAt(3, 1).?.codepoint);
    }
}
