//! The `selection` tween on pickers, footer menus, question choices, and
//! approval choices. A move transfers foreground ink from the formerly
//! selected row to the current one. The caret and emphasis belong to the
//! new row immediately; only its ink and the previous row's ink ease.

const std = @import("std");
const motion = @import("../motion.zig");
const render_request = @import("../render_request.zig");
const ui_render = @import("../render.zig");
const shimmer_runtime = @import("../transcript/shimmer_runtime.zig");
const theme = @import("../../core/shared/theme.zig");

/// One selection tween key per list kind.
pub const List = enum(u8) {
    slash,
    file,
    model_picker,
    provider_picker,
    settings,
    help,
    skills,
    sessions,
    mcp,
    models,
    question,
    approval,
    session_tree,
    workspace,
    usage,
    progress_focus,
};

const list_count = std.enums.values(List).len;

pub const panel_reveal_key: motion.effects.Key = .{ .surface = .panel, .id = 0 };
pub const usage_bar_key: motion.effects.Key = .{ .surface = .panel, .id = 1 };

fn key(list: List) motion.effects.Key {
    return .{ .surface = .selection, .id = @intFromEnum(list) };
}

/// Restarts the selection tween on `list` after its selected index moved.
/// Levels and color depths that do not schedule `selection` queue nothing,
/// so the move is instant.
pub fn queueMove(requests: *render_request.RenderRequestState, list: List) void {
    const effect = motion.spec.resolve(.selection, requests.motion_level, requests.color) orelse return;
    requests.effects.restart(effect, key(list));
}

/// Logical row position in a specific list instance, never a visible row.
pub const Cursor = struct {
    index: usize,
    /// Distinguishes replacements of a panel or prompt sharing one list kind.
    scope: u64 = 0,
};

pub const Indices = struct {
    items: [list_count]?Cursor = @splat(null),

    pub fn set(self: *Indices, list: List, cursor: Cursor) void {
        self.items[@intFromEnum(list)] = cursor;
    }

    /// Only rows a frame actually presented become the next move's origin.
    pub fn onlyShown(self: *const Indices, shown: Shown) Indices {
        var visible: Indices = .{};
        var it = shown.iterator();
        while (it.next()) |list| visible.items[@intFromEnum(list)] = self.items[@intFromEnum(list)];
        return visible;
    }
};

/// Selection tweens one frame attempt paints, read once from the active
/// effects at the attempt's sample.
pub const Frame = struct {
    sample: motion.Sample = .{},
    starts: [list_count]?i64 = @splat(null),
    prev_id: [list_count]?usize = @splat(null),
    panel_reveal_start: ?i64 = null,
    usage_bar_start: ?i64 = null,

    pub fn init(sample: motion.Sample, active: []const motion.effects.Active) Frame {
        var frame: Frame = .{ .sample = sample };
        for (active) |item| {
            if (item.effect == .selection and sample.runs(.selection) and item.key.surface == .selection and item.key.id < list_count) {
                frame.starts[item.key.id] = item.startFor(sample);
                frame.prev_id[item.key.id] = item.prev_index;
            } else if (item.effect == .panel_reveal and sample.runs(.panel_reveal) and item.key.eql(panel_reveal_key)) {
                frame.panel_reveal_start = item.startFor(sample);
            } else if (item.effect == .bar_fill and sample.runs(.bar_fill) and item.key.eql(usage_bar_key)) {
                frame.usage_bar_start = item.startFor(sample);
            }
        }
        return frame;
    }

    /// Starts or clears panel-level `panel_reveal` (catalog open / tab switch)
    /// and `/usage` `bar_fill` tweens by comparing against committed signatures.
    pub fn preparePanel(
        self: *Frame,
        sample: motion.Sample,
        requests: *render_request.RenderRequestState,
        panel_sig: ?u64,
        usage_sig: ?u64,
    ) void {
        const prev_panel = requests.committed_presentation.panel_signature;
        if (panel_sig) |sig| {
            if (prev_panel != sig and sample.runs(.panel_reveal)) {
                requests.effects.restart(.panel_reveal, panel_reveal_key);
            }
        } else {
            requests.effects.remove(panel_reveal_key);
        }

        const prev_usage = requests.committed_presentation.usage_bar_signature;
        if (usage_sig) |sig| {
            if (prev_usage != sig and sample.runs(.bar_fill)) {
                requests.effects.restart(.bar_fill, usage_bar_key);
            }
        } else {
            requests.effects.remove(usage_bar_key);
        }

        self.panel_reveal_start = if (sample.runs(.panel_reveal))
            if (requests.effects.find(panel_reveal_key)) |item| item.startFor(sample) else null
        else
            null;
        self.usage_bar_start = if (sample.runs(.bar_fill))
            if (requests.effects.find(usage_bar_key)) |item| item.startFor(sample) else null
        else
            null;
    }

    pub fn panelReveal(self: Frame) PanelReveal {
        const start = self.panel_reveal_start orelse return .{};
        if (self.sample.tweenDone(.panel_reveal, start)) return .{};
        return .{
            .permille = self.sample.tweenProgress(.panel_reveal, start),
            .color = self.sample.color,
        };
    }

    pub fn usageBarPermille(self: Frame) ?u16 {
        const start = self.usage_bar_start orelse return null;
        if (self.sample.tweenDone(.bar_fill, start)) return null;
        return self.sample.tweenProgress(.bar_fill, start);
    }

    pub fn notePanelPainted(
        self: Frame,
        panel_shown: bool,
        usage_bar_shown: bool,
        painted: *motion.effects.Painted,
        deadline: *motion.clock.Deadline,
    ) void {
        if (panel_shown) if (self.panel_reveal_start) |start| {
            painted.add(panel_reveal_key);
            deadline.tween(self.sample, .panel_reveal, start);
        };
        if (usage_bar_shown) if (self.usage_bar_start) |start| {
            painted.add(usage_bar_key);
            deadline.tween(self.sample, .bar_fill, start);
        };
    }

    /// Compares a proposed frame against what actually committed. Retries
    /// never animate a row that was only selected by an abandoned attempt.
    pub fn prepare(sample: motion.Sample, requests: *render_request.RenderRequestState, current: *const Indices) Frame {
        const previous = &requests.committed_presentation.selection_indices;
        for (std.enums.values(List)) |list| {
            const position = @intFromEnum(list);
            const current_row = current.items[position];
            const old_row = previous.items[position];
            const changed_surface = current_row == null or old_row == null or current_row.?.scope != old_row.?.scope;
            const list_key = key(list);
            if (!changed_surface and current_row.?.index != old_row.?.index and sample.runs(.selection)) {
                requests.effects.restartSelection(list_key, old_row.?.index);
            } else if (requests.effects.find(list_key)) |item| {
                if (item.prev_index != null and (changed_surface or item.start_ms == null)) requests.effects.remove(list_key);
            }
        }
        return init(sample, requests.effects.slice());
    }

    /// Tint for `list`'s selected row in this frame.
    pub fn tint(self: Frame, list: List) Tint {
        const start = self.starts[@intFromEnum(list)];
        return .{
            .permille = if (start) |value| self.sample.tweenProgress(.selection, value) else null,
            .prev_index = self.prev_id[@intFromEnum(list)],
            .color = self.sample.color,
            .decision_sample = if (list == .question or list == .approval) self.sample else null,
        };
    }

    /// Reports that the frame painted `list`: a committed frame stamps the
    /// tween's start and the deadline schedules its next step.
    pub fn notePainted(
        self: Frame,
        list: List,
        painted: *motion.effects.Painted,
        deadline: *motion.clock.Deadline,
    ) void {
        if (self.starts[@intFromEnum(list)]) |start| {
            painted.add(key(list));
            deadline.tween(self.sample, .selection, start);
            if (!self.sample.tweenDone(.selection, start)) return;
        }
        if (list == .question or list == .approval) {
            if (motion.spec.resolve(.decision_pulse, self.sample.level, self.sample.color)) |effect| deadline.loop(self.sample, effect);
        }
    }
};

/// Lists whose selected row one composed frame painted.
pub const Shown = std.EnumSet(List);

/// Reports every shown list's running tween with the painted frame.
pub fn report(frame: Frame, shown: Shown, painted: *motion.effects.Painted, deadline: *motion.clock.Deadline) void {
    var it = shown.iterator();
    while (it.next()) |list| frame.notePainted(list, painted, deadline);
}

/// Ink-wash reveal style for an inline catalog panel header on open or tab switch.
pub const PanelReveal = struct {
    permille: ?u16 = null,
    color: motion.ColorCapability = .none,

    pub fn style(self: PanelReveal, buf: *[Tint.buf_len]u8, target_sgr: []const u8) []const u8 {
        const permille = self.permille orelse return target_sgr;
        if (permille >= 1000) return target_sgr;
        var fg_buf: [32]u8 = undefined;
        const fg = shimmer_runtime.mixStyle(&fg_buf, theme.roleStyle(.tertiary), target_sgr, permille, self.color);
        if (fg.len == 0) return target_sgr;
        return std.fmt.bufPrint(buf, "{s}{s}", .{ target_sgr, fg }) catch target_sgr;
    }
};

/// Selected-row style at one point of the tween. The default is the settled,
/// static style.
pub const Tint = struct {
    /// Eased progress; null when no tween runs.
    permille: ?u16 = null,
    color: motion.ColorCapability = .none,
    prev_index: ?usize = null,
    decision_sample: ?motion.Sample = null,

    /// Only the leading caret breathes once selection feedback has settled.
    pub fn caretStyle(self: Tint, buf: *[32]u8) []const u8 {
        const accent = theme.roleStyle(.accent);
        const sample = self.decision_sample orelse return accent;
        if (self.permille) |progress| if (progress < 1000) return accent;
        const effect = motion.spec.resolve(.decision_pulse, sample.level, sample.color) orelse return accent;
        const elapsed = @max(sample.now_ms - sample.loop_origin_ms, 0);
        if (effect == .decision_pulse_subtle) {
            const amount: u16 = if (@mod(@divFloor(elapsed, 650), 2) == 0) 300 else 1000;
            return shimmer_runtime.srgbMixStyle(buf, ui_render.dim_style, accent, amount, sample.color);
        }
        // A loop for as long as the prompt waits: the cheaper sRGB mix, as the breath.
        const amount = motion.curves.pulse(elapsed, 1300, 0.3);
        return shimmer_runtime.srgbMixStyle(buf, ui_render.dim_style, accent, @intFromFloat(@round(amount * 1000)), sample.color);
    }

    pub const buf_len = 64;

    /// `selected_sgr`, with its foreground eased from the dim style while
    /// the tween runs. Unchanged once settled or without a tween.
    pub fn style(self: Tint, buf: *[buf_len]u8, selected_sgr: []const u8) []const u8 {
        const permille = self.permille orelse return selected_sgr;
        if (permille >= 1000) return selected_sgr;
        var fg_buf: [32]u8 = undefined;
        const fg = shimmer_runtime.mixStyle(&fg_buf, ui_render.dim_style, selected_sgr, permille, self.color);
        if (fg.len == 0) return selected_sgr;
        return std.fmt.bufPrint(buf, "{s}{s}", .{ selected_sgr, fg }) catch selected_sgr;
    }

    /// Releases the previously selected foreground toward the resting ink.
    /// Its caret, weight, and background have already returned to rest.
    pub fn departingStyle(self: Tint, buf: *[buf_len]u8, row_index: usize, selected_sgr: []const u8, resting_sgr: []const u8) []const u8 {
        const permille = self.permille orelse return resting_sgr;
        if (self.prev_index != row_index or permille >= 1000) return resting_sgr;
        var fg_buf: [32]u8 = undefined;
        const fg = shimmer_runtime.mixStyle(&fg_buf, selected_sgr, resting_sgr, permille, self.color);
        if (fg.len == 0) return resting_sgr;
        return std.fmt.bufPrint(buf, "{s}{s}", .{ resting_sgr, fg }) catch resting_sgr;
    }
};

/// Style of a list row label when the painter has no logical row index.
pub fn rowStyle(buf: *[Tint.buf_len]u8, selected: bool, tint: Tint, selected_sgr: []const u8) []const u8 {
    return if (selected) tint.style(buf, selected_sgr) else ui_render.system_notice_text_style;
}

/// Row styling for painters that can identify the departing row.
pub fn rowStyleAt(buf: *[Tint.buf_len]u8, row_index: usize, selected: bool, tint: Tint, selected_sgr: []const u8) []const u8 {
    return if (selected) tint.style(buf, selected_sgr) else tint.departingStyle(buf, row_index, selected_sgr, theme.roleStyle(.secondary));
}

test "selection releases the last committed row without carrying its emphasis" {
    var requests: render_request.RenderRequestState = .{ .color = .truecolor };
    const previous = &requests.committed_presentation.selection_indices;
    previous.set(.workspace, .{ .index = 2 });
    var next: Indices = .{};
    next.set(.workspace, .{ .index = 3 });
    const sample: motion.Sample = .{ .color = .truecolor };
    const arriving = Frame.prepare(sample, &requests, &next).tint(.workspace);
    try std.testing.expectEqual(@as(?usize, 2), arriving.prev_index);
    const selected = "\x1b[1;38;2;250;249;245m";
    const resting = "\x1b[38;2;194;192;182m";
    var buf: [Tint.buf_len]u8 = undefined;
    const departing = arriving.departingStyle(&buf, 2, selected, resting);
    try std.testing.expectEqual(theme.sgrForegroundRgb(selected), theme.sgrForegroundRgb(departing));
    try std.testing.expect(!theme.sgrHasParam(departing, "1"));
    try std.testing.expectEqualStrings(resting, arriving.departingStyle(&buf, 1, selected, resting));

    // The frame never committed and the cursor moves back to its original row.
    next.set(.workspace, .{ .index = 2 });
    const cancelled = Frame.prepare(sample, &requests, &next).tint(.workspace);
    try std.testing.expectEqual(@as(?usize, null), cancelled.prev_index);
    try std.testing.expectEqualStrings(resting, cancelled.departingStyle(&buf, 2, selected, resting));
}

test "motion decision caret byte budget keeps text and geometry invariant at 120x40" {
    const engine = @import("../render_engine.zig");
    const vt = @import("../../core/terminal/engine.zig");
    const Metrics = @import("../../core/shared/types.zig").Metrics;
    const alloc = std.testing.allocator;
    const Sink = struct {
        bytes: usize = 0,
        fn write(raw: *anyopaque, metrics: *Metrics, bytes: []const u8) engine.terminal_diff.FrameSinkWriteResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.bytes += bytes.len;
            metrics.ansi_bytes += bytes.len;
            return .complete;
        }
    };
    const plan: engine.paint_plan.PaintPlan = .{
        .layout = .{ .rows = 40, .cols = 120, .content_bottom = 37, .divider_top_row = 38, .input_row = 39, .divider_bottom_row = 39, .hint_row = 40 },
        .viewport = .{ .top_row = 2, .bottom_row = 37, .start_line = 0, .partial_skip_rows = 0, .line_count = 1, .last_visible_row = 2 },
        .footer = .{ .top = 38, .top_divider = 38, .banner = 38, .banner_active = false, .input_base = 39, .picker_divider = 39, .picker_start = 40, .bottom_divider = 39, .hint = 40, .total_rows = 3 },
        .activity = .none,
        .preserved_band = .{ .top = 1, .bottom = 1, .owner = .preserved_shell },
        .transcript_band = .{ .top = 2, .bottom = 37, .owner = .transcript },
        .activity_band = engine.paint_plan.FrameBand.empty(.activity),
        .footer_band = .{ .top = 38, .bottom = 40, .owner = .footer },
        .invalidation = engine.paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = 39, .col = 3, .visible = true },
        .bottom_reserved_rows = 0,
        .preserve_scrollback = true,
    };
    // The caret pulse repeats every period, so one whole period sampled at
    // the smooth cadence covers every phase a longer window repeats. Time is
    // virtual: each frame samples `now` directly.
    const cadence_ms = motion.spec.Cadence.smooth.ms();
    const period_ms = motion.spec.specs.get(.decision_pulse).kind.loop.periodMs();
    const window_ms = @divFloor(period_ms + cadence_ms - 1, cadence_ms) * cadence_ms;
    for ([_]motion.ColorCapability{ .truecolor, .ansi256 }) |color| {
        var previous = try vt.Grid.init(alloc, 120, 40);
        defer previous.deinit();
        var scratch: engine.terminal_diff.FrameScratch = .{};
        defer scratch.deinit(alloc);
        var sink: Sink = .{};
        var metrics: Metrics = .{};
        var measured: usize = 0;
        var changed_frames: usize = 0;
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        var shown_caret: [32]u8 = undefined;
        var shown_caret_len: ?usize = null;
        var now: i64 = 0;
        while (now <= window_ms) : (now += cadence_ms) {
            var caret_buf: [32]u8 = undefined;
            const tint = Frame.init(.{ .now_ms = now, .color = color }, &.{}).tint(.approval);
            const caret = tint.caretStyle(&caret_buf);
            // An unchanged row is a no-op frame, which terminal_diff proves
            // writes nothing; only frames whose caret changed reach the wire.
            if (shown_caret_len) |len| if (std.mem.eql(u8, shown_caret[0..len], caret)) continue;
            @memcpy(shown_caret[0..caret.len], caret);
            shown_caret_len = caret.len;
            var row_buf: [256]u8 = undefined;
            const row = try std.fmt.bufPrint(&row_buf, "  {s}❯{s} {s}Allow once{s}", .{ caret, ui_render.reset_style, ui_render.selected_completion_style, ui_render.reset_style });
            var movement = try engine.terminal_diff.prepareTerminalMovementWithScratch(alloc, &scratch, &previous, .{}, 0, 0, plan.layout.cols, plan.layout.rows, 0, .none, .none, &.{});
            defer movement.deinit(alloc);
            var surface = try engine.frame_surface.FrameSurface.initFromShadowReusing(alloc, plan, movement.post_movement, &scratch.surface_cells);
            defer surface.deinit();
            _ = try surface.writeAnsiBandNoWrap(40, 1, row, .footer, .same_owner);
            const before = sink.bytes;
            const result = try engine.terminal_diff.flushFrame(.{
                .previous = &previous,
                .surface = &surface,
                .repaint_window = engine.paint_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = false }),
                .synchronized_update = true,
                .scroll_plan = engine.frame_scroll_plan.FrameScrollPlan.none(40, 1),
                .prepared_movement = &movement,
                .sink = .{ .ctx = &sink, .write_frame = Sink.write },
                .metrics = &metrics,
                .scratch = &scratch,
            });
            try std.testing.expect(result.is_committed());
            if (now > 0) {
                measured += sink.bytes - before;
                if (result.changed_cells > 0) changed_frames += 1;
            }
            text.clearRetainingCapacity();
            try previous.rowTextTrimmed(40, &text);
            try std.testing.expectEqualStrings("  ❯ Allow once", text.items);
        }
        const window: usize = @intCast(window_ms);
        std.debug.print("decision pulse {s} 120x40: {d} B/s ({d} B / {d} ms)\n", .{ @tagName(color), measured * 1000 / window, measured, window });
        // A caret that never repaints would pass any byte budget.
        try std.testing.expect(changed_frames > 1);
        try std.testing.expect(measured * 1000 <= 3000 * window);
    }
}

test "panel reveal and usage bar_fill trigger on panel open and tab switch, clear on close, and stay static below full" {
    var requests: render_request.RenderRequestState = .{ .color = .truecolor };
    const sample_open: motion.Sample = .{ .now_ms = 1_000, .level = .full, .color = .truecolor };
    var frame: Frame = .{ .sample = sample_open };
    frame.preparePanel(sample_open, &requests, 0x40000, 1);
    try std.testing.expectEqual(@as(?u16, 0), frame.panelReveal().permille);
    try std.testing.expectEqual(@as(?u16, 0), frame.usageBarPermille());

    var painted: motion.effects.Painted = .{};
    var deadline: motion.clock.Deadline = .{};
    frame.notePanelPainted(true, true, &painted, &deadline);
    try std.testing.expect(painted.contains(panel_reveal_key));
    try std.testing.expect(painted.contains(usage_bar_key));
    try std.testing.expect(deadline.tweens_ms != null);

    // Stamp commit and sample mid-flight; same signature does not restart.
    requests.effects.commit(&painted, 1_000);
    requests.committed_presentation.panel_signature = 0x40000;
    requests.committed_presentation.usage_bar_signature = 1;
    const sample_mid: motion.Sample = .{ .now_ms = 1_080, .level = .full, .color = .truecolor };
    var mid: Frame = .{ .sample = sample_mid };
    mid.preparePanel(sample_mid, &requests, 0x40000, 1);
    const p = mid.panelReveal().permille.?;
    try std.testing.expect(p > 0 and p < 1000);
    const b = mid.usageBarPermille().?;
    try std.testing.expect(b > 0 and b < 1000);

    // Switching tab restarts panel_reveal from 0.
    var switched: Frame = .{ .sample = sample_mid };
    switched.preparePanel(sample_mid, &requests, 0x40001, 1);
    try std.testing.expectEqual(@as(?u16, 0), switched.panelReveal().permille);

    // Closing removes both active effects.
    var closed: Frame = .{ .sample = sample_mid };
    closed.preparePanel(sample_mid, &requests, null, null);
    try std.testing.expect(closed.panelReveal().permille == null);
    try std.testing.expect(closed.usageBarPermille() == null);

    // Subtle and NO_COLOR skip panel_reveal.
    const subtle_sample: motion.Sample = .{ .now_ms = 2_000, .level = .subtle, .color = .truecolor };
    var subtle_frame: Frame = .{ .sample = subtle_sample };
    subtle_frame.preparePanel(subtle_sample, &requests, 0x40002, 2);
    try std.testing.expect(subtle_frame.panelReveal().permille == null);
    try std.testing.expect(subtle_frame.usageBarPermille() == null);
}
