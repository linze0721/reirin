// Activity rendering is surface-owned. The file has two painter sections:
// activity painters (status row, tool marker) and transcript overlay
// painters (stream caret, completion marker, code-call spinner).

const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const telemetry = @import("../../core/telemetry/telemetry.zig");
const display_width = @import("../../core/shared/display_width.zig");
const activity_status = @import("../../core/output/activity_status.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const render_request = @import("../render_request.zig");
const motion = @import("../motion.zig");
const ui_render = @import("../render.zig");
const render_engine = @import("../render_engine.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");
const transcript_runtime = @import("runtime.zig");
const transcript_painter = @import("painter.zig");
const code_action_presentation = @import("code_action_presentation.zig");

const frame_surface = render_engine.frame_surface;
const paint_plan = render_engine.paint_plan;
const ColorCapability = motion.ColorCapability;

const surface_shimmer_paint_trace_fmt = "shimmer_surface_paint row={d} visible={s} over_footer={s} label_bytes={d}";

pub const ActivityPaintInput = struct {
    label: []const u8,
    sample: motion.Sample = .{},
    style: ActivityPaintStyle = .thinking,
    /// Start of the visible activity text's `label_crossfade`, if one runs.
    crossfade_start_ms: ?i64 = null,
};

pub const ActivityPaintStyle = enum {
    thinking,
    neutral,
    warning,
    success,
    danger,
};

/// Braille spinner, one frame per `spinner` loop step.
const spinner_frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
pub const static_thinking_glyph = "·";
pub const static_tool_glyph = "▸";
/// Color pulse steps per half period; the `breath` loop rises then falls
/// over `2 * pulse_steps` frames.
const pulse_steps: u16 = 5;
/// How far the breath trough mixes the accent toward tertiary. It stops
/// halfway so the live activity never lands on the tone of its muted meta.
const pulse_depth_permille: u16 = 500;
/// Full-motion breath quantizes to 50 permille (15 tones across 0..700, ~0.3
/// JND per step in OKLab) so flat pulse crests skip redundant 30 Hz frames and
/// do not pull long-label sweep diffs back to column 1.
const full_breath_quant_permille: u16 = 50;

comptime {
    std.debug.assert(motion.spec.specs.get(.spinner).kind.loop.frames == spinner_frames.len);
    std.debug.assert(motion.spec.specs.get(.breath).kind.loop.frames == 2 * pulse_steps);
}

pub fn spinnerFrame(sample: motion.Sample) []const u8 {
    return spinner_frames[sample.loopFrame(.spinner)];
}

/// Triangle wave 0..pulse_steps..0 over the breath period, so the pulse
/// reads as a gentle breath rather than a flicker.
fn breathStep(sample: motion.Sample) u8 {
    const frame = sample.loopFrame(.breath);
    return @intCast(if (frame <= pulse_steps) frame else 2 * pulse_steps - frame);
}

/// Full motion uses a smooth, legible pulse; subtle preserves the ten steps.
/// Off and low-color terminals retain the static accent.
pub fn writePulseStyle(buf: []u8, sample: motion.Sample) []const u8 {
    const accent = shared_theme.roleStyle(.accent);
    if (!sample.runs(.breath)) return staticStyle(accent, sample.color);
    // The breath runs for the whole turn, so it keeps the cheaper sRGB mix.
    const toward_rest: u16 = if (sample.level != .full)
        @as(u16, breathStep(sample)) * pulse_depth_permille / pulse_steps
    else
        @as(u16, @intFromFloat(@round((1 - motion.curves.pulse(@max(sample.now_ms - sample.loop_origin_ms, 0), 1600, 0.3)) * @as(f64, 1000 / full_breath_quant_permille)))) * full_breath_quant_permille;
    return srgbMixStyle(buf, accent, shared_theme.roleStyle(.tertiary), toward_rest, sample.color);
}

/// Foreground-only SGR mixing `from_sgr`'s foreground toward `to_sgr`'s at
/// `permille` (0 = from, 1000 = to). Truecolor mixes in OKLab, so mid-fade
/// colors keep their lightness and grays stay gray; 256 colors walk an OKLab
/// `Ramp256`, so a forward fade never returns to a palette entry it left;
/// 16 colors keep the sRGB mix quantized to the system colors. Both endpoints
/// are the inputs exactly. Other attributes (bold, background) of either
/// style are not emitted; callers that need them write them alongside.
/// Empty without color. A style without a foreground takes the other's
/// color; when neither has one the endpoint style nearer `permille` is
/// returned unchanged.
pub fn mixStyle(buf: []u8, from_sgr: []const u8, to_sgr: []const u8, permille: u16, color: ColorCapability) []const u8 {
    if (color == .none) return "";
    const from_rgb = shared_theme.sgrForegroundRgb(from_sgr);
    const to_rgb = shared_theme.sgrForegroundRgb(to_sgr);
    const from = from_rgb orelse to_rgb orelse return if (permille < 500) from_sgr else to_sgr;
    const to = to_rgb orelse from;
    const amount = @as(f64, @floatFromInt(@min(permille, 1000))) / 1000;
    return switch (color) {
        .none => unreachable,
        .ansi16 => motion.curves.rgbStyle(buf, from, to, amount, color),
        .ansi256 => std.fmt.bufPrint(buf, "\x1b[38;5;{d}m", .{rampFor(from, to).at(amount)}) catch "",
        .truecolor => blk: {
            const rgb = motion.curves.mixOklab(from, to, amount);
            break :blk std.fmt.bufPrint(buf, "\x1b[38;2;{d};{d};{d}m", .{ rgb.r, rgb.g, rgb.b }) catch "";
        },
    };
}

/// Ramps the 256-color mix built most recently: painters mix one tone pair
/// across many cells and frames, so each ramp is built once per fade, not
/// per cell.
threadlocal var ramp_cache: [4]?struct { from: shared_theme.Rgb, to: shared_theme.Rgb, ramp: motion.curves.Ramp256 } = @splat(null);
threadlocal var ramp_cache_next: usize = 0;

fn rampFor(from: shared_theme.Rgb, to: shared_theme.Rgb) *const motion.curves.Ramp256 {
    for (&ramp_cache) |*slot| if (slot.*) |*cached| {
        if (std.meta.eql(cached.from, from) and std.meta.eql(cached.to, to)) return &cached.ramp;
    };
    const index = ramp_cache_next;
    ramp_cache_next = (index + 1) % ramp_cache.len;
    ramp_cache[index] = .{ .from = from, .to = to, .ramp = .init(from, to, motion.curves.Ramp256.max_steps) };
    return &ramp_cache[index].?.ramp;
}

/// The gamma-encoded sRGB mix. Loops that repaint for as long as a state
/// lasts (the breath, the label sweep, the decision caret) use it because
/// neighbouring samples share more colors, which costs fewer bytes per frame;
/// `subtle`'s stepped tones use it so their output stays as it was. One-shot
/// transitions use `mixStyle`.
pub fn srgbMixStyle(buf: []u8, from_sgr: []const u8, to_sgr: []const u8, permille: u16, color: ColorCapability) []const u8 {
    if (color == .none) return "";
    const from_rgb = shared_theme.sgrForegroundRgb(from_sgr);
    const to_rgb = shared_theme.sgrForegroundRgb(to_sgr);
    const from = from_rgb orelse to_rgb orelse return if (permille < 500) from_sgr else to_sgr;
    const to = to_rgb orelse from;
    return motion.curves.rgbStyle(buf, from, to, @as(f64, @floatFromInt(@min(permille, 1000))) / 1000, color);
}

fn staticStyle(style: []const u8, color: ColorCapability) []const u8 {
    return if (color == .none) "" else style;
}

// ---- Activity painters ----

/// Loops a painted activity row keeps visible.
pub fn activityLoops(deadline: *motion.clock.Deadline, sample: motion.Sample) void {
    // Smooth breath already repaints the spinner at most one cadence late;
    // an independent 80 ms deadline would raise the frame rate above 30 fps.
    if (sample.level != .full or !sample.runs(.breath)) deadline.loop(sample, .spinner);
    deadline.loop(sample, .breath);
}

test {
    _ = @import("motion_budget_tests.zig");
}

fn activityRowLabel(label: []const u8) []const u8 {
    var end = label.len;
    if (std.mem.findScalar(u8, label, '\n')) |idx| end = @min(end, idx);
    if (std.mem.findScalar(u8, label, '\r')) |idx| end = @min(end, idx);
    return label[0..end];
}

const ActivityLabelPreview = struct {
    bytes: []const u8,
    allocation: ?[]u8 = null,

    fn deinit(self: ActivityLabelPreview, alloc: std.mem.Allocator) void {
        if (self.allocation) |allocation| mem_utils.free(alloc, allocation);
    }
};

fn previewActivityRowLabel(alloc: std.mem.Allocator, label: []const u8, cols: u16) !ActivityLabelPreview {
    const row = activityRowLabel(label);
    if (display_width.visibleWidthIgnoringAnsi(row) <= cols) return .{ .bytes = row };

    const marker = render_engine.transcript_blocks.toolStatusOmissionMarker(cols);
    const prefix = display_width.prefixByWidthIgnoringAnsi(row, @as(usize, cols) - marker.len);
    const allocation = try alloc.alloc(u8, prefix.len + marker.len);
    @memcpy(allocation[0..prefix.len], prefix);
    @memcpy(allocation[prefix.len..], marker);
    return .{ .bytes = allocation, .allocation = allocation };
}

/// Walks a status label as wrapped rows: the marker prefix leads the first
/// row and continuations hang under it. The painter and the footer's row
/// count both cut through this so they agree on every column.
const StatusRows = struct {
    prefix: []const u8,
    prefix_width: usize,
    continuation_indent_width: usize,
    cols: usize,
    remaining: []const u8,
    first: bool = true,

    fn init(row: []const u8, cols: u16) StatusRows {
        const prefix_end = display_width.statusPrefixEnd(row);
        const prefix_width = display_width.visibleWidthIgnoringAnsi(row[0..prefix_end]);
        return .{
            .prefix = row[0..prefix_end],
            .prefix_width = prefix_width,
            .continuation_indent_width = @max(prefix_width, 1),
            .cols = @max(@as(usize, cols), 1),
            .remaining = row[prefix_end..],
        };
    }

    fn available(self: StatusRows) usize {
        const indent_width = if (self.first) self.prefix_width else self.continuation_indent_width;
        return if (self.cols > indent_width) self.cols - indent_width else 1;
    }

    /// The next row's text; never empty while text remains, so every call
    /// makes progress even when one display unit exceeds the width.
    fn next(self: *StatusRows) ?[]const u8 {
        if (self.remaining.len == 0) return null;
        var chunk = display_width.wrapCutIgnoringAnsi(self.remaining, self.available());
        if (chunk.len == 0) {
            const unit = display_width.displayUnitAt(self.remaining, 0);
            chunk = self.remaining[0..unit.byte_len];
        }
        self.remaining = display_width.trimBreakWhitespace(self.remaining[chunk.len..]);
        self.first = false;
        return chunk;
    }

    fn appendRow(self: StatusRows, alloc: std.mem.Allocator, out: *std.ArrayList(u8), chunk: []const u8, first: bool) !void {
        if (first) {
            try out.appendSlice(alloc, self.prefix);
        } else {
            try out.append(alloc, '\n');
            try out.appendNTimes(alloc, ' ', self.continuation_indent_width);
        }
        try out.appendSlice(alloc, chunk);
    }
};

/// Rows a status label wraps to, capped at `max_rows`.
pub fn statusRowCount(label: []const u8, cols: u16, max_rows: u16) u16 {
    if (cols == 0 or display_width.visibleWidthIgnoringAnsi(label) <= cols) return 1;
    var rows = StatusRows.init(label, cols);
    var count: u16 = 0;
    while (count < max_rows and rows.next() != null) count += 1;
    return @max(count, 1);
}

fn wrappedStaticActivityLabel(
    alloc: std.mem.Allocator,
    label: []const u8,
    cols: u16,
    max_rows: u16,
    preserve_trailing_context: bool,
) !ActivityLabelPreview {
    const row = activityRowLabel(label);
    if (max_rows <= 1 or display_width.visibleWidthIgnoringAnsi(row) <= cols) {
        return previewActivityRowLabel(alloc, row, cols);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var rows = StatusRows.init(row, cols);
    var row_count: u16 = 0;
    while (rows.remaining.len > 0 and row_count < max_rows) : (row_count += 1) {
        const first = rows.first;
        const available = rows.available();
        if (row_count + 1 == max_rows and display_width.visibleWidthIgnoringAnsi(rows.remaining) > available) {
            const marker = render_engine.transcript_blocks.toolStatusOmissionMarker(@intCast(@min(available, std.math.maxInt(u16))));
            const content_width = available -| marker.len;
            if (preserve_trailing_context) {
                try rows.appendRow(alloc, &out, marker, first);
                try out.appendSlice(alloc, display_width.suffixByWidthIgnoringAnsi(rows.remaining, content_width));
            } else {
                var chunk = display_width.wrapCutIgnoringAnsi(rows.remaining, content_width);
                if (chunk.len == 0 and content_width > 0) {
                    const unit = display_width.displayUnitAt(rows.remaining, 0);
                    chunk = rows.remaining[0..unit.byte_len];
                }
                try rows.appendRow(alloc, &out, chunk, first);
                try out.appendSlice(alloc, marker);
            }
            break;
        }
        // A break inside a two-space gap leaves no half gap at the row end.
        try rows.appendRow(alloc, &out, std.mem.trimEnd(u8, rows.next().?, " \t"), first);
    }

    const allocation = try out.toOwnedSlice(alloc);
    return .{ .bytes = allocation, .allocation = allocation };
}

pub fn paintActivityIntoSurface(
    surface: *frame_surface.FrameSurface,
    input: ActivityPaintInput,
) !paint_plan.ActivityPaintResult {
    return switch (surface.plan.activity) {
        .none => .{ .painted = false, .row = 0, .overlay = false },
        .transient_row => |activity| try paintPlannedActivityRow(surface, input, activity.row, false),
        .overlay_entry => |row| try paintPlannedActivityRow(surface, input, row, true),
    };
}

fn paintPlannedActivityRow(
    surface: *frame_surface.FrameSurface,
    input: ActivityPaintInput,
    row: u16,
    overlay: bool,
) !paint_plan.ActivityPaintResult {
    if (overlay) {
        if (!surface.plan.transcript_band.containsRow(row)) return error.WriteOutsideBand;
    } else {
        if (!surface.plan.activity_band.containsRow(row)) return error.WriteOutsideBand;
    }

    traceSurfaceShimmerPaint(surface, row, input.label);

    const max_rows = if (overlay)
        @as(u16, 1)
    else
        surface.plan.activity_band.bottom -| row +| 1;
    const static_status = switch (input.style) {
        .neutral, .warning, .success, .danger => true,
        .thinking => false,
    };
    const preserve_trailing_context = switch (input.style) {
        .warning, .danger => true,
        .thinking, .neutral, .success => false,
    };
    const preview = if (static_status)
        try wrappedStaticActivityLabel(
            surface.alloc,
            input.label,
            surface.cols,
            max_rows,
            preserve_trailing_context,
        )
    else
        try previewActivityRowLabel(surface.alloc, input.label, surface.cols);
    defer preview.deinit(surface.alloc);
    var buf: [4096]u8 = undefined;
    const text = switch (input.style) {
        .thinking => try writeThinkingText(&buf, preview.bytes, input),
        .neutral => try writeStaticStyledText(&buf, preview.bytes, staticStyle(ui_render.dim_style, input.sample.color)),
        .warning => try writeStaticStyledText(&buf, preview.bytes, ui_render.warning_style),
        .success => try writeStaticStyledText(&buf, preview.bytes, ui_render.green_style),
        .danger => try writeStaticStyledText(&buf, preview.bytes, ui_render.red_style),
    };
    const result = if (static_status and max_rows > 1)
        try surface.writeAnsiBandNoWrap(
            row,
            max_rows,
            text,
            .activity,
            if (overlay) .activity_over_transcript else .same_owner,
        )
    else
        try surface.writeAnsiBandNoWrap(
            row,
            1,
            text,
            .activity,
            if (overlay) .activity_over_transcript else .same_owner,
        );
    std.debug.assert(result.rows_touched <= max_rows);

    return .{
        .painted = true,
        .row = row,
        .overlay = overlay,
    };
}

const MotionStyles = struct {
    accent: []const u8,
    dim: []const u8,
    reset: []const u8,
    glyph_buf: [32]u8 = undefined,

    fn init(self: *MotionStyles, sample: motion.Sample) void {
        self.accent = writePulseStyle(&self.glyph_buf, sample);
        self.dim = staticStyle(shared_theme.roleStyle(.tertiary), sample.color);
        self.reset = if (sample.color == .none) "" else ui_render.reset_style;
    }
};

/// The status row's single indicator breathes; the activity label keeps its
/// resting accent beneath the full-motion sweep and crossfade. Subtle retains
/// its legacy shared stepped accent. Supporting metadata always stays muted.
fn writeThinkingText(out: []u8, label: []const u8, input: ActivityPaintInput) ![]const u8 {
    if (!std.mem.startsWith(u8, label, thinking_marker)) {
        return writeStaticStyledText(out, label, staticStyle(ui_render.dim_style, input.sample.color));
    }
    var styles: MotionStyles = undefined;
    styles.init(input.sample);
    const glyph = if (input.sample.runs(.spinner)) spinnerFrame(input.sample) else static_thinking_glyph;
    const rest = label[thinking_marker.len..];
    const meta = activity_status.metaStart(rest) orelse rest.len;
    const parts = splitActivity(rest[0..meta]);
    var w: std.Io.Writer = .fixed(out);
    try w.print("{s}{s}{s}", .{ styles.accent, glyph, parts.lead });
    const label_ink = if (input.sample.level == .full) staticStyle(shared_theme.roleStyle(.secondary), input.sample.color) else styles.accent;
    if (input.sample.level == .full) try w.writeAll(label_ink);
    try writeActivityText(&w, parts.text, label_ink, input);
    try w.writeAll(parts.tail);
    if (meta < rest.len) try w.print("{s}{s}", .{ styles.dim, rest[meta..] });
    try w.writeAll(styles.reset);
    return w.buffered();
}

const thinking_marker = "•";

const ActivityParts = struct {
    lead: []const u8,
    text: []const u8,
    tail: []const u8,
};

/// Splits the status text between `•` and any meta into its leading spaces,
/// the activity text, and a trailing elapsed suffix such as ` (5s)`.
fn splitActivity(head: []const u8) ActivityParts {
    const start = for (head, 0..) |byte, index| {
        if (byte != ' ') break index;
    } else head.len;
    var end = head.len;
    if (std.mem.endsWith(u8, head, ")")) {
        if (std.mem.findLast(u8, head, " (")) |open| {
            if (open >= start and open + 2 < head.len and std.ascii.isDigit(head[open + 2])) end = open;
        }
    }
    while (end > start and head[end - 1] == ' ') end -= 1;
    return .{ .lead = head[0..start], .text = head[start..end], .tail = head[end..] };
}

/// The activity text a thinking status label shows (`Running  pytest` in
/// `• Running  pytest  0:47`); null for labels the row paints statically.
pub fn thinkingActivityText(label: []const u8) ?[]const u8 {
    const row = activityRowLabel(label);
    if (!std.mem.startsWith(u8, row, thinking_marker)) return null;
    const rest = row[thinking_marker.len..];
    return splitActivity(rest[0 .. activity_status.metaStart(rest) orelse rest.len]).text;
}

/// The activity text the painted thinking row shows for this placement; null
/// when the row shows a tool, a static status, or nothing.
pub fn thinkingRowText(placement: render_engine.activity_overlay.ActivityPlacement, input: ActivityPaintInput) ?[]const u8 {
    if (input.style != .thinking or placement == .none) return null;
    return thinkingActivityText(input.label);
}

/// Identity of the visible activity text; a change starts `label_crossfade`.
pub fn activityTextHash(text: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(0, text));
}

/// Wall-clock center of a six-cell-half-width band, fully off-screen at
/// both ends of the 1200 ms pass. No color changes during the long rest.
fn sweepCenter(sample: motion.Sample, cells: usize) ?f64 {
    if (cells == 0 or !sample.runs(.label_sweep)) return null;
    const loop = motion.spec.specs.get(.label_sweep).kind.loop;
    const phase = @mod(@max(sample.now_ms - sample.loop_origin_ms, 0), loop.periodMs());
    if (phase >= loop.active_ms) return null;
    return -6 + @as(f64, @floatFromInt(phase)) / @as(f64, @floatFromInt(loop.active_ms)) * @as(f64, @floatFromInt(cells + 12));
}

/// Four diffuse ink tones bound the SGR runs on either side of the band.
fn sweepMix(distance: f64) u16 {
    const level: u16 = @intFromFloat(@round(4 * motion.curves.raisedCosine(distance, 6)));
    return level * 175;
}

/// Color-only raised-cosine highlight, never changing the activity geometry.
fn writeActivityText(w: *std.Io.Writer, text: []const u8, resting: []const u8, input: ActivityPaintInput) !void {
    const sample = input.sample;
    if (input.crossfade_start_ms) |start| {
        if (sample.runs(.label_crossfade) and !sample.tweenDone(.label_crossfade, start)) {
            var fade_buf: [32]u8 = undefined;
            const fade = mixStyle(&fade_buf, shared_theme.roleStyle(.tertiary), resting, sample.tweenProgress(.label_crossfade, start), sample.color);
            return w.print("{s}{s}{s}", .{ fade, text, resting });
        }
    }
    const center = sweepCenter(sample, display_width.visibleWidth(text)) orelse return w.writeAll(text);
    var style_buf: [32]u8 = undefined;
    // The continuously moving band uses short indexed escapes, even on an
    // RGB terminal. The localized marker still breathes in native RGB.
    const sweep_color: ColorCapability = if (sample.color == .truecolor) .ansi256 else sample.color;
    const accent = shared_theme.roleStyle(.accent);
    var current: u16 = 0;
    var col: i64 = 0;
    var index: usize = 0;
    while (index < text.len) {
        const unit = display_width.displayUnitAt(text, index);
        if (unit.byte_len == 0) break;
        const position = @as(f64, @floatFromInt(col)) + @as(f64, @floatFromInt(unit.cell_width -| 1)) / 2;
        const amount = sweepMix(position - center);
        if (amount != current) {
            try w.writeAll(if (amount == 0) resting else srgbMixStyle(&style_buf, resting, accent, amount, sweep_color));
            current = amount;
        }
        try w.writeAll(text[index .. index + unit.byte_len]);
        index += unit.byte_len;
        col += @intCast(unit.cell_width);
    }
    try w.writeAll(text[index..]);
    if (current != 0) try w.writeAll(resting);
}

test "label sweep and crossfade change only SGR, never the label text or width" {
    const label = "• Running  pytest  step 2/5  0:47";
    var plain_buf: [256]u8 = undefined;
    const plain = try writeThinkingText(&plain_buf, label, .{ .label = "", .sample = .{ .now_ms = 350, .level = .full, .color = .none } });
    for ([_]?i64{ null, 300 }) |crossfade| {
        var out: [512]u8 = undefined;
        const styled = try writeThinkingText(&out, label, .{
            .label = "",
            .sample = .{ .now_ms = 350, .level = .full, .color = .truecolor },
            .crossfade_start_ms = crossfade,
        });
        try std.testing.expect(styled.len > plain.len);
        var stripped: [256]u8 = undefined;
        var len: usize = 0;
        var index: usize = 0;
        while (index < styled.len) {
            if (styled[index] == 0x1b) {
                index = display_width.ansiSequenceEnd(styled, index);
                continue;
            }
            stripped[len] = styled[index];
            len += 1;
            index += 1;
        }
        try std.testing.expectEqualStrings(plain, stripped[0..len]);
        try std.testing.expectEqual(display_width.visibleWidth(plain), display_width.visibleWidthIgnoringAnsi(styled));
    }
}

fn writeStaticStyledText(out: []u8, label: []const u8, style: []const u8) ![]const u8 {
    const required = style.len + label.len + ui_render.reset_style.len;
    if (required > out.len) return error.WriteFailed;
    var end: usize = 0;
    @memcpy(out[end .. end + style.len], style);
    end += style.len;
    @memcpy(out[end .. end + label.len], label);
    end += label.len;
    @memcpy(out[end .. end + ui_render.reset_style.len], ui_render.reset_style);
    end += ui_render.reset_style.len;
    return out[0..end];
}

// ---- Transcript overlay painters (stream caret, completion marker, code-call spinner) ----

pub const caret_glyph: u21 = '▌';
const marker_success_glyph: u21 = '✓';
const marker_failure_glyph: u21 = '✗';

fn streamCaretColor(sample: motion.Sample) vt_emulator.Color {
    // The caret is secondary to the arriving ink. Reuse the breath loop's
    // discrete steps so full-color fade wakes don't redraw it for tiny RGB
    // changes. The activity indicator still samples the full pulse.
    var stepped = sample;
    if (sample.level == .full and sample.color == .truecolor and sample.now_ms >= sample.loop_origin_ms) {
        const step_ms = motion.spec.specs.get(.breath).kind.loop.frame_ms;
        stepped.now_ms -= @mod(sample.now_ms - sample.loop_origin_ms, step_ms);
    }
    var buf: [32]u8 = undefined;
    const sgr = writePulseStyle(&buf, stepped);
    const rgb = shared_theme.sgrForegroundRgb(sgr) orelse return .default;
    return switch (sample.color) {
        .none => .default,
        .truecolor => .{ .rgb = .{ .r = rgb.r, .g = rgb.g, .b = rgb.b } },
        .ansi256 => .{ .indexed = shared_theme.rgbToAnsi256(rgb.r, rgb.g, rgb.b) },
        .ansi16 => .{ .indexed = shared_theme.rgbToAnsi16(rgb.r, rgb.g, rgb.b) },
    };
}

fn styleColor(sgr: []const u8, color: ColorCapability) vt_emulator.Color {
    const rgb = shared_theme.sgrForegroundRgb(sgr) orelse return .default;
    return switch (color) {
        .none => .default,
        .truecolor => .{ .rgb = .{ .r = rgb.r, .g = rgb.g, .b = rgb.b } },
        .ansi256 => .{ .indexed = shared_theme.rgbToAnsi256(rgb.r, rgb.g, rgb.b) },
        .ansi16 => .{ .indexed = shared_theme.rgbToAnsi16(rgb.r, rgb.g, rgb.b) },
    };
}

/// Whether an overlay may own this cell: owned transcript text, one column,
/// no hyperlink.
fn overlayCell(surface: *const frame_surface.FrameSurface, row: u16, col: u16) ?frame_surface.FrameCell {
    if (!surface.plan.transcript_band.containsRow(row)) return null;
    const cell = surface.cellAt(row, col) orelse return null;
    if (cell.owner != .transcript or cell.width != 1 or cell.style.hyperlink_id != 0 or cell.combining_suffix_id != 0) return null;
    return cell;
}

/// Paints `glyph`/`style` over an owned transcript cell and returns the
/// overlay record that restores it. Style-only when the glyph is unchanged.
fn writeOverlay(
    surface: *frame_surface.FrameSurface,
    row: u16,
    col: u16,
    under: frame_surface.FrameCell,
    glyph: u21,
    style: vt_emulator.Style,
) !render_request.TransientCell {
    try surface.writeCell(row, col, .{
        .codepoint = glyph,
        .width = under.width,
        .style = style,
        .owner = .transcript,
    }, .same_owner);
    return .{
        .row = row,
        .col = col,
        .width = @intCast(under.width),
        .kind = if (glyph == under.codepoint) .style_only else .glyph_swap,
        .codepoint = glyph,
        .style = style,
        .restore_codepoint = under.codepoint,
        .restore_style = under.style,
    };
}

/// Paints the streaming caret on the blank cell right after the live text's
/// last visible character. Only an owned, blank transcript cell qualifies:
/// the tail outside the transcript band, a full row, or anything already
/// painted there (activity overlay, prompt preview) skips the caret. The
/// caret breathes in discrete steps and holds the accent when motion is off.
pub fn paintStreamCaret(
    surface: *frame_surface.FrameSurface,
    row: u16,
    col: u16,
    sample: motion.Sample,
) !?render_request.TransientCell {
    if (col <= 1) return null;
    const cell = overlayCell(surface, row, col) orelse return null;
    if (cell.codepoint != ' ') return null;
    const before = surface.cellAt(row, col - 1) orelse return null;
    if (before.owner != .transcript) return null;
    return try writeOverlay(surface, row, col, cell, caret_glyph, .{ .fg = streamCaretColor(sample) });
}

pub const StreamCaretTarget = struct { row: u16, col: u16 };

/// The cell right after the live assistant text, when the stream is writing
/// into the tail assistant entry and that endpoint is on a prepared row.
pub fn streamCaretTarget(
    shell: *const transcript_runtime.TranscriptRuntime,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    stream_active: bool,
) ?StreamCaretTarget {
    if (!stream_active or shell.entries.items.len == 0) return null;
    const tail = shell.entries.items[shell.entries.items.len - 1];
    const tail_id = switch (tail) {
        .assistant_turn => |turn| if (turn.segments.text.items.len > 0) turn.id else return null,
        else => return null,
    };
    const row = prepared.cursor.cursor_row;
    const col = prepared.cursor.cursor_col;
    if (col <= 1) return null;
    const source = prepared.rowProvenance(row) orelse return null;
    switch (source) {
        .entry => |entry| if (entry.entry_id != tail_id) return null,
        else => return null,
    }
    return .{ .row = row, .col = col };
}

/// What a settling marker reports: a tool's success or failure, or an
/// error / warning semantic notice (`notice_error`, `notice_warning`).
pub const MarkerOutcome = enum { succeeded, failed, notice_error, notice_warning };

/// Tone marker of an error or warning semantic notice entry.
fn noticeOutcome(shell: *const transcript_runtime.TranscriptRuntime, entry_id: u32) ?MarkerOutcome {
    for (shell.entries.items) |entry| switch (entry) {
        .semantic_notice => |notice| if (notice.id == entry_id) return switch (notice.tone) {
            .@"error" => .notice_error,
            .warning => .notice_warning,
            else => null,
        },
        else => {},
    };
    return null;
}

/// Terminal outcome of a tool entry that has settled; null while it runs,
/// when it was deferred, or when its completion was never reported.
fn settledOutcome(shell: *const transcript_runtime.TranscriptRuntime, entry_id: u32) ?MarkerOutcome {
    const detail = shell.toolDetailForEntry(entry_id) orelse return null;
    const outcome = detail.outcome orelse return null;
    if (detail.fallback_disposition != null or outcome == .deferred) return null;
    const process_succeeded = if (detail.command_process_presentation) |process| switch (process) {
        .exit_code => |code| code == 0,
        .signal, .timed_out, .output_capture_failed => false,
    } else true;
    return if (outcome == .completed and process_succeeded) .succeeded else .failed;
}

/// Entries the last committed frame showed running (the activity band's
/// tool and the spinning code call) that this frame no longer shows running
/// and that have settled: each starts completion feedback on its row.
pub fn settledSinceCommit(
    shell: *const transcript_runtime.TranscriptRuntime,
    committed: *const render_request.CommittedPresentation,
    current_tool_entry_id: ?u32,
    current_code_entry_id: ?u32,
    out: *[2]u32,
) []const u32 {
    var len: usize = 0;
    for ([_]?u32{ committed.tool_entry_id, committed.code_spinner_entry_id }) |maybe_id| {
        const id = maybe_id orelse continue;
        if (id == current_tool_entry_id or id == current_code_entry_id) continue;
        if (len == 1 and out[0] == id) continue;
        if (settledOutcome(shell, id) == null) continue;
        out[len] = id;
        len += 1;
    }
    return out[0..len];
}

/// A settled tool's row whose status cell completion feedback overlays.
pub const MarkerTarget = struct {
    entry_id: u32,
    row: u16,
    outcome: MarkerOutcome,
};

/// The first visible row of a settled tool entry. A progress summary belongs
/// to the group, not to its first call, so group headers never qualify.
pub fn markerTarget(
    shell: *const transcript_runtime.TranscriptRuntime,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    entry_id: u32,
) ?MarkerTarget {
    const outcome = settledOutcome(shell, entry_id) orelse noticeOutcome(shell, entry_id) orelse return null;
    var first_row: ?u16 = null;
    for (prepared.row_provenance.items) |item| switch (item.source) {
        .entry => |entry| if (entry.entry_id == entry_id and entry.projection_part != .group_header) {
            if (first_row == null or item.row < first_row.?) first_row = item.row;
        },
        else => {},
    };
    return .{ .entry_id = entry_id, .row = first_row orelse return null, .outcome = outcome };
}

/// Status cell of a settled row: a code call's ✓/✗ after the tree rail, an
/// inline tool row's leading `▸` marker, or a notice's leading tone glyph.
fn markerCell(surface: *const frame_surface.FrameSurface, row: u16, outcome: MarkerOutcome) ?struct { col: u16, cell: frame_surface.FrameCell } {
    switch (outcome) {
        .notice_error, .notice_warning => {
            const cell = overlayCell(surface, row, 1) orelse return null;
            return if (cell.codepoint == markerGlyph(outcome)) .{ .col = 1, .cell = cell } else null;
        },
        .succeeded, .failed => {},
    }
    if (overlayCell(surface, row, code_call_glyph_col)) |cell| switch (cell.codepoint) {
        marker_success_glyph, marker_failure_glyph => return .{ .col = code_call_glyph_col, .cell = cell },
        else => {},
    };
    const static_glyph = comptime std.unicode.utf8Decode(static_tool_glyph) catch unreachable;
    if (overlayCell(surface, row, 1)) |cell| {
        if (cell.codepoint == static_glyph) return .{ .col = 1, .cell = cell };
    }
    return null;
}

fn markerGlyph(outcome: MarkerOutcome) u21 {
    return switch (outcome) {
        .succeeded => marker_success_glyph,
        .failed, .notice_error => marker_failure_glyph,
        .notice_warning => '!',
    };
}

fn markerSgr(outcome: MarkerOutcome) []const u8 {
    return switch (outcome) {
        .succeeded => shared_theme.roleStyle(.success),
        .failed, .notice_error => shared_theme.roleStyle(.err),
        .notice_warning => shared_theme.roleStyle(.warning),
    };
}

/// `marker_hold`: the settled row's status cell shows a static ✓/✗ in the
/// outcome color for 160 ms, bold during the first half. Returns null once
/// the hold has ended or when the row has no status cell to overlay.
pub fn paintMarkerHold(
    surface: *frame_surface.FrameSurface,
    target: MarkerTarget,
    sample: motion.Sample,
    start_ms: i64,
) !?render_request.TransientCell {
    if (sample.tweenDone(.marker_hold, start_ms)) return null;
    const status = markerCell(surface, target.row, target.outcome) orelse return null;
    return try writeOverlay(surface, target.row, status.col, status.cell, markerGlyph(target.outcome), .{
        .fg = styleColor(markerSgr(target.outcome), sample.color),
        .flags = .{ .bold = sample.tweenProgress(.marker_hold, start_ms) < 500 },
    });
}

const marker_seed_ms = 120;

/// The paper seed holds for 120 ms, then the outcome absorbs its ink.
/// The underlay always retains its canonical glyph for scrollback.
pub fn paintMarkerSettle(
    surface: *frame_surface.FrameSurface,
    target: MarkerTarget,
    sample: motion.Sample,
    start_ms: i64,
) !?render_request.TransientCell {
    if (!sample.runs(.marker_settle) or sample.tweenDone(.marker_settle, start_ms)) return null;
    const status = markerCell(surface, target.row, target.outcome) orelse return null;
    const elapsed = @max(sample.now_ms - start_ms, 0);
    const seed = elapsed < marker_seed_ms;
    const tween = motion.spec.specs.get(.marker_settle).kind.tween;
    const progress: u16 = if (seed) 225 else tween.easing.apply(@intCast(@divFloor((elapsed - marker_seed_ms) * 1000, tween.duration_ms - marker_seed_ms)));
    var buf: [32]u8 = undefined;
    const sgr = mixStyle(&buf, shared_theme.roleStyle(.tertiary), if (seed) shared_theme.roleStyle(.accent) else markerSgr(target.outcome), progress, sample.color);
    var style = status.cell.style;
    style.fg = styleColor(sgr, sample.color);
    style.flags.bold = false;
    return try writeOverlay(surface, target.row, status.col, status.cell, if (seed) '◌' else markerGlyph(target.outcome), style);
}

/// The seed has no intermediate changes. Without color, the outcome also
/// stays still until the transient returns to its canonical glyph.
pub fn markerSettleDeadline(deadline: *motion.clock.Deadline, sample: motion.Sample, start_ms: i64) void {
    const seed_end = start_ms + marker_seed_ms;
    if (sample.now_ms < seed_end) return noteTweenWake(deadline, seed_end);
    if (sample.color == .none) {
        return noteTweenWake(deadline, start_ms + motion.spec.specs.get(.marker_settle).kind.tween.duration_ms);
    }
    deadline.tween(sample, .marker_settle, start_ms);
}

/// Foreground easing from `from_sgr`'s color to a cell's resting color at
/// `permille`. A default resting foreground has no known color; the theme's
/// primary ink stands in for it while the tween runs.
fn fadeColor(from_sgr: []const u8, resting: vt_emulator.Color, permille: u16, color: ColorCapability) vt_emulator.Color {
    var resting_buf: [32]u8 = undefined;
    const to_sgr = switch (resting) {
        .default => shared_theme.roleStyle(.primary),
        .indexed => |index| std.fmt.bufPrint(&resting_buf, "\x1b[38;5;{d}m", .{index}) catch unreachable,
        .rgb => |rgb| std.fmt.bufPrint(&resting_buf, "\x1b[38;2;{d};{d};{d}m", .{ rgb.r, rgb.g, rgb.b }) catch unreachable,
    };
    var mix_buf: [32]u8 = undefined;
    return styleColor(mixStyle(&mix_buf, from_sgr, to_sgr, permille, color), color);
}

const StippleNib = struct {
    seed: u32,
    phase: usize,
};

const stipple_ink = [_]u21{ '·', '∙', '░' };
const nib_max_cells = 5;
const nib_steps = 2;

fn stippleGlyph(seed: u32, ordinal: usize, phase: usize, resting: u21) u21 {
    const grain = (seed % stipple_ink.len + ordinal + phase) % stipple_ink.len;
    return if (stipple_ink[grain] != resting) stipple_ink[grain] else stipple_ink[(grain + 1) % stipple_ink.len];
}

fn isInkSpace(glyph: u21) bool {
    return switch (glyph) {
        0x9...0xd, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028...0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

/// Fades verified cells as one run. A nib crystallizes the first few
/// non-space cells without changing width. All or nothing if another
/// overlay already owns a cell: its transient glyph cannot be the underlay.
fn paintFadeCells(
    surface: *frame_surface.FrameSurface,
    cells: []const CellPos,
    from_sgr: []const u8,
    permille: u16,
    color: ColorCapability,
    overlays: *render_request.OverlayList,
    nib: ?StippleNib,
) !bool {
    if (cells.len == 0 or overlays.len + cells.len > render_request.OverlayList.capacity) return false;
    for (cells) |pos| for (overlays.slice()) |owned| {
        if (owned.row == pos.row and owned.col == pos.col) return false;
    };
    const color_fade = color == .truecolor or color == .ansi256;
    var clean: usize = 0;
    if (nib != null) {
        for (cells) |pos| clean += @intFromBool(!isInkSpace(surface.cellAt(pos.row, pos.col).?.codepoint));
    }
    const nib_len = @min(clean, nib_max_cells);
    var ordinal: usize = 0;
    var mixed: ?struct { resting: vt_emulator.Color, fg: vt_emulator.Color } = null;
    var wrote = false;
    // With a nib the stream walk supplied positions in display order, so
    // the release travels across the leading letters without touching spaces.
    for (cells) |pos| {
        const under = surface.cellAt(pos.row, pos.col).?;
        var glyph = under.codepoint;
        if (nib) |active| if (ordinal < nib_len and !isInkSpace(glyph)) {
            if (@divFloor(ordinal * nib_steps, nib_len) >= active.phase) glyph = stippleGlyph(active.seed, ordinal, active.phase, glyph);
            ordinal += 1;
        };
        var style = under.style;
        if (color_fade) {
            const fg = if (mixed) |last| if (last.resting.eql(style.fg)) last.fg else null else null;
            style.fg = fg orelse fadeColor(from_sgr, under.style.fg, permille, color);
            mixed = .{ .resting = under.style.fg, .fg = style.fg };
        }
        if (glyph == under.codepoint and style.fg.eql(under.style.fg)) continue;
        overlays.append(try writeOverlay(surface, pos.row, pos.col, under, glyph, style));
        wrote = true;
    }
    return wrote;
}

const CellPos = struct { row: u16, col: u16 };

/// Longest duration text `code_action_presentation` writes ("999m59s").
const duration_max_cells = 12;

/// The right-aligned duration of a settled code call row: the row's
/// trailing non-space run, after a ✓/✗ status cell and at least two
/// spaces, spelled like a duration ("0.4s", "1m02s"), every cell owned
/// one-column transcript text without a hyperlink. Null otherwise.
fn durationRun(surface: *const frame_surface.FrameSurface, row: u16, out: *[duration_max_cells]CellPos) ?[]const CellPos {
    const status = overlayCell(surface, row, code_call_glyph_col) orelse return null;
    if (status.codepoint != marker_success_glyph and status.codepoint != marker_failure_glyph) return null;
    // Target text sits between the status cell and the gap before the duration.
    const lowest_first = code_call_glyph_col + 4;
    var last = surface.cols;
    while (last >= lowest_first) : (last -= 1) {
        const cell = surface.cellAt(row, last) orelse return null;
        if (cell.codepoint != ' ') break;
    } else return null;
    var first = last;
    while (first > lowest_first) : (first -= 1) {
        const cell = surface.cellAt(row, first - 1) orelse return null;
        if (cell.codepoint == ' ') break;
    }
    if (last - first + 1 > duration_max_cells) return null;
    for ([_]u16{ first - 1, first - 2 }) |col| {
        const cell = surface.cellAt(row, col) orelse return null;
        if (cell.codepoint != ' ') return null;
    }
    var text: [duration_max_cells]u8 = undefined;
    const len = last - first + 1;
    for (0..len) |index| {
        const col: u16 = first + @as(u16, @intCast(index));
        const cell = overlayCell(surface, row, col) orelse return null;
        if (cell.codepoint > 0x7f) return null;
        text[index] = @intCast(cell.codepoint);
        out[index] = .{ .row = row, .col = col };
    }
    if (!isDuration(text[0..len])) return null;
    return out[0..len];
}

/// "<digits>.<digit>s" or "<digits>m<digits>s".
fn isDuration(text: []const u8) bool {
    if (text.len < 3 or text[text.len - 1] != 's') return false;
    const body = text[0 .. text.len - 1];
    const sep = std.mem.findAny(u8, body, ".m") orelse return false;
    const whole = body[0..sep];
    const part = body[sep + 1 ..];
    if (whole.len == 0 or part.len == 0) return false;
    if (body[sep] == '.' and part.len != 1) return false;
    for (whole) |byte| if (!std.ascii.isDigit(byte)) return false;
    for (part) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// `duration_fade`: a settled code call's right-aligned duration eases
/// from the accent to its resting dim color. Returns whether it painted;
/// rows without a verified duration run, a settled tween, or a full overlay
/// list paint nothing.
pub fn paintDurationFade(
    surface: *frame_surface.FrameSurface,
    row: u16,
    sample: motion.Sample,
    start_ms: i64,
    overlays: *render_request.OverlayList,
) !bool {
    if (!sample.runs(.duration_fade) or sample.tweenDone(.duration_fade, start_ms)) return false;
    var buf: [duration_max_cells]CellPos = undefined;
    const cells = durationRun(surface, row, &buf) orelse return false;
    return paintFadeCells(surface, cells, ui_render.permission_auto_style, sample.tweenProgress(.duration_fade, start_ms), sample.color, overlays, null);
}

/// At most five glyph swaps within one contiguous tint of up to 64 cells.
/// The last step is color-only: by then the new ink is fully legible.
const tail_fade_max_cells = 64;
/// The bounded source scan can look past newer text and through a long run
/// to reach its leading visible cells rather than fading unrelated text.
const tail_scan_codepoints = 512;
/// Three steps, one per smooth grid instant, before the canonical frame.
const tail_fade_steps = 3;

/// Add an anchored step without displacing an earlier visible tween.
fn noteTweenWake(deadline: *motion.clock.Deadline, next: i64) void {
    deadline.tweens_ms = @min(deadline.tweens_ms orelse next, next);
}

fn tailFadeStep(start_ms: i64, now_ms: i64) usize {
    const cadence = motion.spec.specs.get(.tail_fade).cadence.ms();
    return @intCast(@min(@divFloor(@max(now_ms - start_ms, 0), cadence), tail_fade_steps - 1));
}

fn tailFadeDeadline(deadline: *motion.clock.Deadline, sample: motion.Sample, start_ms: i64) void {
    const spec = motion.spec.specs.get(.tail_fade);
    const step = tailFadeStep(start_ms, sample.now_ms) + 1;
    const end = start_ms + spec.kind.tween.duration_ms;
    const next = if (step == tail_fade_steps) end else start_ms + @as(i64, @intCast(step)) * spec.cadence.ms();
    const pressure_floor = if (sample.smooth) sample.now_ms else sample.now_ms + motion.spec.Cadence.idle.ms();
    noteTweenWake(deadline, @min(end, @max(next, pressure_floor)));
}

/// The assistant entry the stream writes into: the transcript's tail entry
/// when it is assistant prose.
const StreamTailEntry = struct { id: u32, text: []const u8 };

fn streamTailEntry(shell: *const transcript_runtime.TranscriptRuntime) ?StreamTailEntry {
    if (shell.entries.items.len == 0) return null;
    return switch (shell.entries.items[shell.entries.items.len - 1]) {
        .assistant_turn => |turn| if (turn.inline_hidden) null else .{ .id = turn.id, .text = turn.segments.text.items },
        else => null,
    };
}

fn firstCodepoint(text: []const u8) u21 {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return std.unicode.replacement_character;
    if (len > text.len) return std.unicode.replacement_character;
    return std.unicode.utf8Decode(text[0..len]) catch std.unicode.replacement_character;
}

/// Steps one cell back through the entry's rows inside the transcript band.
fn stepBack(surface: *const frame_surface.FrameSurface, prepared: *const transcript_painter.PreparedTranscriptSurfacePaint, entry_id: u32, row: *u16, col: *u16) bool {
    if (col.* > 1) {
        col.* -= 1;
        return true;
    }
    if (row.* <= surface.plan.transcript_band.top) return false;
    if (!entryRow(surface, prepared, entry_id, row.* - 1)) return false;
    row.* -= 1;
    col.* = surface.cols;
    return true;
}

fn entryRow(surface: *const frame_surface.FrameSurface, prepared: *const transcript_painter.PreparedTranscriptSurfacePaint, entry_id: u32, row: u16) bool {
    if (!surface.plan.transcript_band.containsRow(row)) return false;
    return switch (prepared.rowProvenance(row) orelse return false) {
        .entry => |entry| entry.entry_id == entry_id,
        else => false,
    };
}

/// Screen cells of the entry text `[start_len, end_len)`, at most the 64
/// earliest verified cells. Walks back from the stream endpoint matching
/// the text against painted cells, skipping wrap gutters and row padding.
/// Wide cells, hyperlinks, combining marks, and other owners stop the walk.
/// Interior spaces join a run so one style spans a row instead of one per word.
fn tailRunCells(
    surface: *const frame_surface.FrameSurface,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    entry: StreamTailEntry,
    start_len: usize,
    end_len: usize,
    out: *[tail_fade_max_cells]CellPos,
) []const CellPos {
    const text = entry.text;
    if (start_len >= end_len or end_len > text.len) return out[0..0];
    // Visible codepoints from the run start to the endpoint, newest last.
    var ring: [tail_scan_codepoints]u21 = undefined;
    var total: usize = 0;
    var run_count: ?usize = null;
    var index = start_len;
    while (index < text.len) {
        if (run_count == null and index >= end_len) run_count = total;
        if (text[index] == 0x1b) {
            index = display_width.ansiSequenceEnd(text, index);
            continue;
        }
        const unit = display_width.displayUnitAt(text, index);
        if (unit.cell_width > 0) {
            ring[total % ring.len] = firstCodepoint(text[index..]);
            total += 1;
        }
        index += unit.byte_len;
    }
    const run_end = run_count orelse total;
    const lowest = total -| ring.len;
    if (run_end <= lowest) return out[0..0];

    var row = prepared.cursor.cursor_row;
    var col = prepared.cursor.cursor_col;
    // A trailing newline leaves the endpoint at the start of the next row.
    if (!entryRow(surface, prepared, entry.id, row)) col = 1;
    var budget: usize = 4 * ring.len;
    var len: usize = 0;
    var reuse = false;
    var i = total;
    walk: while (i > lowest) : (i -= 1) {
        const codepoint = ring[(i - 1) % ring.len];
        while (true) {
            if (!reuse) {
                if (budget == 0 or !stepBack(surface, prepared, entry.id, &row, &col)) break :walk;
                budget -= 1;
            }
            reuse = false;
            const cell = surface.cellAt(row, col) orelse break :walk;
            if (cell.owner != .transcript or cell.style.hyperlink_id != 0) break :walk;
            if (cell.width == 0) continue;
            if (cell.codepoint == codepoint) {
                if (i - 1 < run_end) {
                    if (cell.width != 1 or cell.combining_suffix_id != 0) break :walk;
                    out[len % out.len] = .{ .row = row, .col = col };
                    len += 1;
                }
                break;
            }
            // A space the wrap consumed has no cell: match this cell next.
            if (codepoint == ' ') {
                reuse = true;
                break;
            }
            // Wrap gutter, indentation, or row padding.
            if (cell.codepoint == ' ') continue;
            break :walk;
        }
    }
    if (len > out.len) std.mem.rotate(CellPos, out, len % out.len);
    const verified = out[0..@min(len, out.len)];
    const cells = interiorSpacesOnly(surface, verified);
    std.mem.reverse(CellPos, verified[0..cells.len]);
    return cells;
}

/// Keeps only spaces bordered by verified text on the same row. The
/// backward walk groups each row, so trim the two ends in one pass.
fn interiorSpacesOnly(surface: *const frame_surface.FrameSurface, cells: []CellPos) []const CellPos {
    var kept: usize = 0;
    var start: usize = 0;
    while (start < cells.len) {
        const row = cells[start].row;
        var after = start;
        var first_text: ?usize = null;
        var last_text = start;
        while (after < cells.len and cells[after].row == row) : (after += 1) {
            if (isInkSpace(surface.cellAt(row, cells[after].col).?.codepoint)) continue;
            if (first_text == null) first_text = after;
            last_text = after;
        }
        if (first_text) |first| {
            const len = last_text - first + 1;
            std.mem.copyForwards(CellPos, cells[kept..][0..len], cells[first .. last_text + 1]);
            kept += len;
        }
        start = after;
    }
    return cells[0..kept];
}

/// The newest run adds a short stipple nib to the foreground fade. On a
/// low-color terminal the nib alone runs; there is no quantized ink fade.
fn paintTailRun(
    surface: *frame_surface.FrameSurface,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
    entry: StreamTailEntry,
    run: render_request.StreamTail.Run,
    sample: motion.Sample,
    start_ms: i64,
    overlays: *render_request.OverlayList,
    newest: bool,
) !bool {
    if (!sample.runs(.tail_fade) or sample.tweenDone(.tail_fade, start_ms)) return false;
    if (!newest and (sample.color == .none or sample.color == .ansi16)) return false;
    const step = tailFadeStep(start_ms, sample.now_ms);
    var buf: [tail_fade_max_cells]CellPos = undefined;
    const cells = tailRunCells(surface, prepared, entry, run.start_len, run.end_len, &buf);
    const easing = motion.spec.specs.get(.tail_fade).kind.tween.easing;
    const progress = easing.apply(@intCast(step * 1000 / tail_fade_steps));
    const nib: ?StippleNib = if (newest and step < nib_steps) .{ .seed = run.seq, .phase = step } else null;
    return paintFadeCells(surface, cells, shared_theme.roleStyle(.tertiary), progress, sample.color, overlays, nib);
}

pub fn tailFadeKey(seq: u32) motion.effects.Key {
    return .{ .surface = .stream_tail, .id = seq };
}

/// The `tail_fade` runs one frame paints.
pub const TailFade = struct {
    entry: ?StreamTailEntry = null,
    runs: [render_request.StreamTail.max_runs]render_request.StreamTail.Run = undefined,
    starts: [render_request.StreamTail.max_runs]i64 = undefined,
    len: u8 = 0,

    /// Paints every run (after every other transcript overlay: the newest
    /// text is the most expendable) and reports what it painted.
    pub fn paint(
        self: *const TailFade,
        surface: *frame_surface.FrameSurface,
        prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
        sample: motion.Sample,
        overlays: *render_request.OverlayList,
        painted: *motion.effects.Painted,
        deadline: *motion.clock.Deadline,
    ) !void {
        const entry = self.entry orelse return;
        for (self.runs[0..self.len], self.starts[0..self.len], 0..) |run, start_ms, index| {
            if (!try paintTailRun(surface, prepared, entry, run, sample, start_ms, overlays, index == 0)) continue;
            painted.add(tailFadeKey(run.seq));
            tailFadeDeadline(deadline, sample, start_ms);
        }
    }
};

/// Records in `tail` the stream tail this frame shows and starts
/// `tail_fade` for the text appended since the last committed frame while
/// the stream is active. Runs whose effect retired (settled, or evicted
/// from the bounded active set by newer effects) are dropped, so their
/// cells keep their final style instead of sticking mid-fade.
pub fn queueTailFade(
    requests: *render_request.RenderRequestState,
    shell: *const transcript_runtime.TranscriptRuntime,
    sample: motion.Sample,
    stream_active: bool,
    tail: *render_request.StreamTail,
) TailFade {
    const committed = &requests.committed_presentation.stream_tail;
    tail.* = .{ .tracked = true, .next_seq = committed.next_seq };
    const entry = streamTailEntry(shell) orelse return .{};
    tail.entry_id = entry.id;
    tail.text_len = entry.text.len;
    const effect = motion.spec.resolve(.tail_fade, sample.level, sample.color) orelse return .{};
    const same_entry = committed.entry_id == entry.id;
    if (committed.tracked and stream_active) {
        const start_len = if (same_entry) committed.text_len else 0;
        if (entry.text.len > start_len) {
            tail.runs[0] = .{ .seq = tail.next_seq, .start_len = start_len, .end_len = entry.text.len };
            tail.run_count = 1;
            requests.effects.queue(effect, tailFadeKey(tail.next_seq));
            tail.next_seq +%= 1;
        }
    }
    if (same_entry and entry.text.len >= committed.text_len) {
        for (committed.slice()) |run| {
            if (tail.run_count == render_request.StreamTail.max_runs) break;
            const active = requests.effects.find(tailFadeKey(run.seq)) orelse continue;
            if (active.effect != effect) continue;
            tail.runs[tail.run_count] = run;
            tail.run_count += 1;
        }
    }
    var result: TailFade = .{ .entry = entry };
    for (tail.slice()) |run| {
        const active = requests.effects.find(tailFadeKey(run.seq)) orelse continue;
        result.runs[result.len] = run;
        result.starts[result.len] = active.startFor(sample);
        result.len += 1;
    }
    return result;
}

/// One-based display column of the code action summary's status glyph.
const code_call_glyph_col: u16 = code_action_presentation.glyph_col;

pub const CodeCallSpinnerTarget = struct { row: u16, entry_id: u32 };

/// The summary row of a running code action. Settled, recorded, and non-code
/// rows keep their static glyph.
pub fn codeCallSpinnerTarget(
    shell: *const transcript_runtime.TranscriptRuntime,
    prepared: *const transcript_painter.PreparedTranscriptSurfacePaint,
) ?CodeCallSpinnerTarget {
    var header: ?CodeCallSpinnerTarget = null;
    var last_entry_id: ?u32 = null;
    var last_running = false;
    for (prepared.row_provenance.items) |item| switch (item.source) {
        .entry => |entry| {
            if (entry.projection_part != .group_header) continue;
            if (last_entry_id != entry.entry_id) {
                last_entry_id = entry.entry_id;
                last_running = shell.codeActionCardRunning(entry.entry_id);
            }
            if (!last_running) continue;
            if (header == null or item.row < header.?.row) header = .{ .row = item.row, .entry_id = entry.entry_id };
        },
        else => {},
    };
    return header;
}

/// Swaps the running code action's static `▸` for the current spinner frame.
/// Returns the original cell for restore; anything else at that cell is left
/// alone so a stale target can never paint over unrelated text.
pub fn paintCodeCallSpinner(
    surface: *frame_surface.FrameSurface,
    target: CodeCallSpinnerTarget,
    sample: motion.Sample,
) !?render_request.TransientCell {
    if (!sample.runs(.spinner)) return null;
    const cell = overlayCell(surface, target.row, code_call_glyph_col) orelse return null;
    const static_glyph = comptime std.unicode.utf8Decode(static_tool_glyph) catch unreachable;
    if (cell.codepoint != static_glyph) return null;
    const glyph = std.unicode.utf8Decode(spinnerFrame(sample)) catch unreachable;
    return try writeOverlay(surface, target.row, code_call_glyph_col, cell, glyph, .{
        .fg = styleColor(shared_theme.roleStyle(.accent), sample.color),
    });
}

// ---- Welcome wordmark ----

const wordmark = "reirin";
/// The welcome line may be indented; anything further right is not it.
const wordmark_max_indent: u16 = 4;

/// The welcome entry's first prepared row: the wordmark line.
pub fn wordmarkRow(prepared: *const transcript_painter.PreparedTranscriptSurfacePaint) ?u16 {
    var first_row: ?u16 = null;
    for (prepared.row_provenance.items) |item| switch (item.source) {
        .entry => |entry| if (entry.entry_class == .welcome) {
            if (first_row == null or item.row < first_row.?) first_row = item.row;
        },
        else => {},
    };
    return first_row;
}

fn wordmarkStart(surface: *const frame_surface.FrameSurface, row: u16) ?u16 {
    var col: u16 = 1;
    while (col <= wordmark_max_indent) : (col += 1) {
        const cell = surface.cellAt(row, col) orelse return null;
        if (cell.codepoint != ' ') break;
    } else return null;
    for (wordmark, 0..) |expected, index| {
        const cell = overlayCell(surface, row, col + @as(u16, @intCast(index))) orelse return null;
        if (cell.codepoint != expected) return null;
    }
    return col;
}

/// The first welcome commit stipples the wordmark only, not the version or
/// prompt. At each 80 ms step two more letters take their resting shape.
pub fn paintWordmarkReveal(
    surface: *frame_surface.FrameSurface,
    row: u16,
    sample: motion.Sample,
    start_ms: i64,
    overlays: *render_request.OverlayList,
    deadline: *motion.clock.Deadline,
) !bool {
    if (!sample.runs(.wordmark_reveal) or sample.tweenDone(.wordmark_reveal, start_ms)) return false;
    const col = wordmarkStart(surface, row) orelse return false;
    if (render_request.OverlayList.capacity - overlays.len < wordmark.len) return false;
    const elapsed = @max(sample.now_ms - start_ms, 0);
    const cadence = motion.spec.specs.get(.wordmark_reveal).cadence.ms();
    const phase: usize = @intCast(@divFloor(elapsed, cadence));
    const color_fade = sample.color == .truecolor or sample.color == .ansi256;
    var buf: [32]u8 = undefined;
    const fg = if (color_fade) styleColor(mixStyle(&buf, shared_theme.roleStyle(.tertiary), shared_theme.roleStyle(.primary), @intCast(phase * 1000 / 3), sample.color), sample.color) else .default;
    for (wordmark, 0..) |_, index| {
        const target = col + @as(u16, @intCast(index));
        const under = overlayCell(surface, row, target).?;
        const glyph = if (index / 2 >= phase) stippleGlyph(0, index, phase, under.codepoint) else under.codepoint;
        var style = under.style;
        if (color_fade) style.fg = fg;
        if (glyph != under.codepoint or !style.fg.eql(under.style.fg)) overlays.append(try writeOverlay(surface, row, target, under, glyph, style));
    }
    // Keep the idle steps anchored to the first commit even if an unrelated
    // redraw occurred just before a step.
    const next = start_ms + (@as(i64, @intCast(phase)) + 1) * cadence;
    noteTweenWake(deadline, next);
    return true;
}

/// Repeating diagonal glint across the quiet brand and version, with a
/// subtle five-second breathing underneath. Geometry and glyphs stay canonical.
pub fn paintWordmarkSweep(
    surface: *frame_surface.FrameSurface,
    row: u16,
    sample: motion.Sample,
    start_ms: i64,
    overlays: *render_request.OverlayList,
) !bool {
    if (!sample.runs(.wordmark_sweep)) return false;
    const col = wordmarkStart(surface, row) orelse return false;
    const max_cells = 64;
    var letters: [max_cells]frame_surface.FrameCell = undefined;
    var len: usize = 0;
    while (len < max_cells and @as(usize, col) + len <= surface.cols) : (len += 1) {
        const cell = overlayCell(surface, row, col + @as(u16, @intCast(len))) orelse return false;
        if (cell.codepoint == ' ') {
            const next = surface.cellAt(row, col + @as(u16, @intCast(len)) + 1) orelse break;
            if (next.codepoint == ' ') break;
        }
        letters[len] = cell;
    }
    if (len < wordmark.len or len == max_cells or render_request.OverlayList.capacity - overlays.len < len) return false;
    const elapsed = @max(sample.now_ms - start_ms, 0);
    const phase = @mod(elapsed, 4000);
    const center = -0.18 + @as(f64, @floatFromInt(phase)) / 1200 * 1.36;
    const breathing = 0.04 * motion.curves.pulse(elapsed, 5000, 0);
    var buf: [32]u8 = undefined;
    for (letters[0..len], 0..) |letter, index| {
        const diagonal = @as(f64, @floatFromInt(index)) / @as(f64, @floatFromInt(len + 1));
        const glint = if (phase < 1200) 0.26 * motion.curves.raisedCosine(diagonal - center, 0.18) else 0;
        const amount: u16 = @intFromFloat(@round(1000 * (breathing + glint)));
        const accent = srgbMixStyle(&buf, shared_theme.roleStyle(.primary), shared_theme.roleStyle(.accent), amount, sample.color);
        var style = letter.style;
        style.fg = styleColor(accent, sample.color);
        overlays.append(try writeOverlay(surface, row, col + @as(u16, @intCast(index)), letter, letter.codepoint, style));
    }
    return true;
}

fn traceSurfaceShimmerPaint(surface: *const frame_surface.FrameSurface, row: u16, label: []const u8) void {
    telemetry.log(
        .debug,
        "paint",
        .{},
        surface_shimmer_paint_trace_fmt,
        .{
            row,
            if (row >= 1 and row <= surface.rows) "true" else "false",
            if (surface.plan.footer_band.containsRow(row)) "true" else "false",
            label.len,
        },
    );
}

fn testPlan(
    activity: render_engine.activity_overlay.ActivityPlacement,
    activity_band: paint_plan.FrameBand,
) paint_plan.PaintPlan {
    return .{
        .layout = .{
            .rows = 6,
            .cols = 32,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 5,
            .divider_bottom_row = 5,
            .hint_row = 6,
        },
        .viewport = .{
            .top_row = 2,
            .bottom_row = 4,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 1,
            .last_visible_row = 3,
        },
        .footer = .{
            .top = 5,
            .top_divider = 5,
            .banner = 5,
            .banner_active = false,
            .input_base = 5,
            .picker_divider = 5,
            .picker_start = 6,
            .bottom_divider = 5,
            .hint = 6,
            .total_rows = 2,
        },
        .activity = activity,
        .preserved_band = .{ .top = 1, .bottom = 1, .owner = .preserved_shell },
        .transcript_band = .{ .top = 2, .bottom = 4, .owner = .transcript },
        .activity_band = activity_band,
        .footer_band = .{ .top = 5, .bottom = 6, .owner = .footer },
        .invalidation = paint_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = 5, .col = 1, .visible = true },
        .bottom_reserved_rows = 0,
        .preserve_scrollback = true,
    };
}

fn testSurface(plan: paint_plan.PaintPlan) !struct {
    shadow: vt_emulator.Grid,
    surface: frame_surface.FrameSurface,
} {
    var shadow = try vt_emulator.Grid.init(std.testing.allocator, plan.layout.cols, plan.layout.rows);
    errdefer shadow.deinit();
    try shadow.feed("\x1b[1;1Hshell");

    var surface = try frame_surface.FrameSurface.initFromShadow(std.testing.allocator, plan, shadow);
    errdefer surface.deinit();
    return .{ .shadow = shadow, .surface = surface };
}

test "static status truncation preserves recovery action and attempt suffix" {
    const preview = try wrappedStaticActivityLabel(
        std.testing.allocator,
        "⚠ Provider unavailable  no_available_providers: No providers are currently available  retrying request in 4s  attempt 4/10",
        32,
        3,
        true,
    );
    defer preview.deinit(std.testing.allocator);

    // The title stays whole on the first row, with no half gap after it.
    try std.testing.expectEqualStrings("⚠ Provider unavailable", preview.bytes[0..std.mem.findScalar(u8, preview.bytes, '\n').?]);
    try std.testing.expect(std.mem.indexOf(u8, preview.bytes, "no_available_providers:") != null);
    try std.testing.expect(std.mem.indexOf(u8, preview.bytes, "...") != null);
    try std.testing.expect(std.mem.endsWith(u8, preview.bytes, "attempt 4/10"));
    // The last row keeps the retry action and the attempt count behind the
    // omission marker, grouped by two cells.
    const last_row = preview.bytes[std.mem.findScalarLast(u8, preview.bytes, '\n').? + 1 ..];
    try std.testing.expectEqualStrings("  ...request in 4s  attempt 4/10", last_row);

    var lines = std.mem.splitScalar(u8, preview.bytes, '\n');
    var line_count: usize = 0;
    while (lines.next()) |line| {
        line_count += 1;
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= 32);
        try std.testing.expect(!std.mem.endsWith(u8, line, " "));
    }
    try std.testing.expectEqual(@as(usize, 3), line_count);
}

test "static status truncation preserves leading context for non-error statuses" {
    const preview = try wrappedStaticActivityLabel(
        std.testing.allocator,
        "✓ Recovered  resumed after provider retry  later details are omitted",
        24,
        2,
        false,
    );
    defer preview.deinit(std.testing.allocator);

    try std.testing.expect(std.mem.startsWith(u8, preview.bytes, "✓ Recovered  resumed"));
    try std.testing.expect(std.mem.endsWith(u8, preview.bytes, "..."));
    try std.testing.expect(std.mem.indexOf(u8, preview.bytes, "later details") == null);
}

test "activity surface painter breaks static status rows at word boundaries" {
    var plan = testPlan(
        .{ .transient_row = .{ .row = 3, .row_count = 2, .gap_above_rows = 0 } },
        .{ .top = 3, .bottom = 4, .owner = .activity },
    );
    plan.layout.cols = 12;
    var fixtures = try testSurface(plan);
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();

    const result = try paintActivityIntoSurface(&fixtures.surface, .{
        .label = "⚠ aaaaaa bbbb",
        .style = .danger,
    });

    try std.testing.expect(result.painted);
    try std.testing.expectEqual(@as(u21, '⚠'), fixtures.surface.cellAt(3, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'a'), fixtures.surface.cellAt(3, 8).?.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(3, 10).?.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(4, 2).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'b'), fixtures.surface.cellAt(4, 3).?.codepoint);
    try std.testing.expectEqual(@as(u21, 'b'), fixtures.surface.cellAt(4, 6).?.codepoint);
    try fixtures.surface.validate();
}

test "activity surface painter uses width-fitting omission markers" {
    const Case = struct {
        cols: u16,
        marker: []const u8,
    };
    const cases = [_]Case{
        .{ .cols = 1, .marker = "." },
        .{ .cols = 2, .marker = ".." },
        .{ .cols = 3, .marker = "..." },
    };

    for (cases) |case| {
        var plan = testPlan(
            .{ .transient_row = .{ .row = 4, .gap_above_rows = 0 } },
            .{ .top = 4, .bottom = 4, .owner = .activity },
        );
        plan.layout.cols = case.cols;
        var fixtures = try testSurface(plan);
        defer fixtures.surface.deinit();
        defer fixtures.shadow.deinit();

        const result = try paintActivityIntoSurface(&fixtures.surface, .{
            .label = "\x1b[1mabcdefg\x1b[0m",
        });

        try std.testing.expect(result.painted);
        for (case.marker, 0..) |byte, index| {
            try std.testing.expectEqual(@as(u21, byte), fixtures.surface.cellAt(4, @intCast(index + 1)).?.codepoint);
        }
        try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(5, 1).?.codepoint);
        try std.testing.expectEqual(paint_plan.CellOwner.footer, fixtures.surface.cellAt(5, 1).?.owner);
        try fixtures.surface.validate();
    }
}

test "activity surface painter treats multiline transient label as one row" {
    var plan = testPlan(
        .{ .transient_row = .{ .row = 4, .gap_above_rows = 0 } },
        .{ .top = 4, .bottom = 4, .owner = .activity },
    );
    plan.layout.cols = 12;
    var fixtures = try testSurface(plan);
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();

    const result = try paintActivityIntoSurface(&fixtures.surface, .{
        .label = "cat > ~/Desktop/hello-world.html <<'EOF'\n<html>\nEOF",
    });
    try std.testing.expect(result.painted);
    try std.testing.expectEqual(@as(u16, 4), result.row);
    try std.testing.expectEqual(@as(u21, 'c'), fixtures.surface.cellAt(4, 1).?.codepoint);
    try std.testing.expectEqual(@as(u21, '.'), fixtures.surface.cellAt(4, 12).?.codepoint);
    try std.testing.expectEqual(@as(u21, ' '), fixtures.surface.cellAt(5, 1).?.codepoint);
    try std.testing.expectEqual(paint_plan.CellOwner.footer, fixtures.surface.cellAt(5, 1).?.owner);
}

/// Theme tones as palette entries, both built-in themes: primary,
/// secondary, tertiary, accent.
const test_tones = [_][4]u8{ .{ 231, 250, 246, 173 }, .{ 233, 237, 242, 130 } };

fn testToneSgr(buf: *[16]u8, entry: u8) []const u8 {
    return std.fmt.bufPrint(buf, "\x1b[38;5;{d}m", .{entry}) catch unreachable;
}

test "color mix lands exactly on both tone endpoints in every color depth" {
    for (test_tones) |tones| for (tones) |from| for (tones) |to| {
        var from_buf: [16]u8 = undefined;
        var to_buf: [16]u8 = undefined;
        const from_sgr = testToneSgr(&from_buf, from);
        const to_sgr = testToneSgr(&to_buf, to);
        for ([_]ColorCapability{ .truecolor, .ansi256, .ansi16 }) |color| {
            for ([_]struct { permille: u16, sgr: []const u8 }{ .{ .permille = 0, .sgr = from_sgr }, .{ .permille = 1000, .sgr = to_sgr } }) |end| {
                var buf: [32]u8 = undefined;
                const mixed = shared_theme.sgrForegroundRgb(mixStyle(&buf, from_sgr, to_sgr, end.permille, color)).?;
                const expected = shared_theme.sgrForegroundRgb(end.sgr).?;
                switch (color) {
                    .truecolor => try std.testing.expectEqual(expected, mixed),
                    .ansi256 => try std.testing.expectEqualStrings(end.sgr, mixStyle(&buf, from_sgr, to_sgr, end.permille, color)),
                    else => try std.testing.expectEqual(shared_theme.rgbToAnsi16(expected.r, expected.g, expected.b), shared_theme.rgbToAnsi16(mixed.r, mixed.g, mixed.b)),
                }
            }
        }
    };
}

test "256-color mix of every tone pair walks the palette forward only" {
    for (test_tones) |tones| for (tones) |from| for (tones) |to| {
        var from_buf: [16]u8 = undefined;
        var to_buf: [16]u8 = undefined;
        const from_sgr = testToneSgr(&from_buf, from);
        const to_sgr = testToneSgr(&to_buf, to);
        var seen: [64]u8 = undefined;
        var seen_len: usize = 0;
        var permille: u16 = 0;
        while (permille <= 1000) : (permille += 1) {
            var buf: [32]u8 = undefined;
            const sgr = mixStyle(&buf, from_sgr, to_sgr, permille, .ansi256);
            const entry = try std.fmt.parseInt(u8, sgr["\x1b[38;5;".len .. sgr.len - 1], 10);
            if (seen_len > 0 and seen[seen_len - 1] == entry) continue;
            try std.testing.expect(std.mem.findScalar(u8, seen[0..seen_len], entry) == null);
            seen[seen_len] = entry;
            seen_len += 1;
        }
        try std.testing.expectEqual(from, seen[0]);
        try std.testing.expectEqual(to, seen[seen_len - 1]);
    };
}

test "every grid sample of a color tween shows a new truecolor until it is a step from rest" {
    const Case = struct { id: motion.spec.EffectId, from: usize, to: usize };
    // Tones each painter mixes: selection dim → selected text, the activity
    // crossfade dim → accent, a new progress row dim → text, a settled
    // duration secondary → dim.
    const cases = [_]Case{
        .{ .id = .selection, .from = 2, .to = 0 },
        .{ .id = .label_crossfade, .from = 2, .to = 3 },
        .{ .id = .node_appear, .from = 2, .to = 0 },
        .{ .id = .duration_fade, .from = 1, .to = 2 },
    };
    inline for (cases) |case| {
        const duration = motion.spec.specs.get(case.id).kind.tween.duration_ms;
        for (test_tones) |tones| {
            var from_buf: [16]u8 = undefined;
            var to_buf: [16]u8 = undefined;
            const from_sgr = testToneSgr(&from_buf, tones[case.from]);
            const to_sgr = testToneSgr(&to_buf, tones[case.to]);
            const rest = shared_theme.sgrForegroundRgb(to_sgr).?;
            // Every position of the start against the 60 Hz grid.
            var start: i64 = 1_000;
            while (start < 1_017) : (start += 1) {
                var now = start;
                var previous: ?shared_theme.Rgb = null;
                while (true) {
                    const sample: motion.Sample = .{ .now_ms = now, .level = .full, .color = .truecolor };
                    var buf: [32]u8 = undefined;
                    const rgb = shared_theme.sgrForegroundRgb(mixStyle(&buf, from_sgr, to_sgr, sample.tweenProgress(case.id, start), .truecolor)).?;
                    if (previous) |last| {
                        const settling = @max(@abs(@as(i16, last.r) - rest.r), @abs(@as(i16, last.g) - rest.g), @abs(@as(i16, last.b) - rest.b)) <= 1;
                        // The first grid instant can fall a millisecond after the start.
                        if (!settling and now - start >= 1000 / motion.clock.frame_grid_hz) try std.testing.expect(!std.meta.eql(last, rgb));
                    }
                    previous = rgb;
                    var deadline: motion.clock.Deadline = .{};
                    deadline.tween(sample, case.id, start);
                    now = deadline.at() orelse break;
                }
                try std.testing.expectEqual(start + duration, now);
                try std.testing.expectEqual(rest, previous.?);
            }
        }
    }
}

test "settle marker crystallizes without changing scrollback glyph or width" {
    var fixtures = try testSurface(testPlan(.none, paint_plan.FrameBand.empty(.activity)));
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();
    const target: MarkerTarget = .{ .entry_id = 1, .row = 2, .outcome = .succeeded };
    for ([_]struct { elapsed: i64, glyph: ?u21 }{
        .{ .elapsed = 0, .glyph = '◌' },
        .{ .elapsed = 119, .glyph = '◌' },
        .{ .elapsed = 120, .glyph = '✓' },
        .{ .elapsed = 359, .glyph = '✓' },
        .{ .elapsed = 360, .glyph = null },
    }) |frame| {
        _ = try fixtures.surface.writeAnsiBandNoWrap(2, 1, "▸ tool", .transcript, .same_owner);
        const overlay = try paintMarkerSettle(&fixtures.surface, target, .{ .now_ms = frame.elapsed, .color = .none }, 0);
        if (frame.glyph) |glyph| {
            try std.testing.expectEqual(glyph, overlay.?.codepoint);
            try std.testing.expectEqual(@as(u21, '▸'), overlay.?.restore_codepoint);
            try std.testing.expectEqual(@as(u2, 1), overlay.?.width);
            try std.testing.expect(!overlay.?.style.flags.bold);
        } else try std.testing.expect(overlay == null);
        try std.testing.expectEqual(@as(u21, 't'), fixtures.surface.cellAt(2, 3).?.codepoint);
    }
}

test "welcome reveal crystallizes the name in three steps without color" {
    var fixtures = try testSurface(testPlan(.none, paint_plan.FrameBand.empty(.activity)));
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();
    for ([_]i64{ 0, 80, 160, 240 }, [_]u8{ 6, 4, 2, 0 }) |elapsed, visible_stipple| {
        _ = try fixtures.surface.writeAnsiBandNoWrap(2, 1, "reirin 1.2.3", .transcript, .same_owner);
        var overlays: render_request.OverlayList = .{};
        var deadline: motion.clock.Deadline = .{};
        const painted = try paintWordmarkReveal(&fixtures.surface, 2, .{ .now_ms = elapsed, .color = .none }, 0, &overlays, &deadline);
        try std.testing.expectEqual(visible_stipple != 0, painted);
        try std.testing.expectEqual(visible_stipple, overlays.len);
        try std.testing.expectEqual(if (painted) elapsed + 80 else null, deadline.tweens_ms);
        for (overlays.slice()) |cell| {
            try std.testing.expectEqual(render_request.TransientCell.Kind.glyph_swap, cell.kind);
            try std.testing.expectEqual(@as(u21, wordmark[cell.col - 1]), cell.restore_codepoint);
        }
        try std.testing.expectEqual(@as(u21, '1'), fixtures.surface.cellAt(2, 8).?.codepoint);
    }
}

test "tail nib crystallizes the first five letters without swapping spaces in no color" {
    var fixtures = try testSurface(testPlan(.none, paint_plan.FrameBand.empty(.activity)));
    defer fixtures.surface.deinit();
    defer fixtures.shadow.deinit();
    const text = "abcd efghij";
    var positions: [text.len]CellPos = undefined;
    for (&positions, 1..) |*position, col| position.* = .{ .row = 2, .col = @intCast(col) };
    const start = 107;
    for ([_]i64{ 0, 33, 66 }, [_]u8{ 5, 2, 0 }, [_]?i64{ start + 33, start + 66, null }) |elapsed, swaps, wake| {
        _ = try fixtures.surface.writeAnsiBandNoWrap(2, 1, text, .transcript, .same_owner);
        const sample: motion.Sample = .{ .now_ms = start + elapsed, .color = .none };
        const phase = tailFadeStep(start, sample.now_ms);
        var overlays: render_request.OverlayList = .{};
        const painted = try paintFadeCells(&fixtures.surface, &positions, "", 0, sample.color, &overlays, .{ .seed = 1, .phase = phase });
        try std.testing.expectEqual(swaps != 0, painted);
        try std.testing.expectEqual(swaps, overlays.len);
        for (overlays.slice()) |cell| {
            try std.testing.expect(cell.col <= 6 and cell.col != 5);
            try std.testing.expectEqual(render_request.TransientCell.Kind.glyph_swap, cell.kind);
            try std.testing.expectEqual(@as(u21, text[cell.col - 1]), cell.restore_codepoint);
            try std.testing.expect(cell.style.eql(cell.restore_style));
            var bytes: [4]u8 = undefined;
            const len = try std.unicode.utf8Encode(cell.codepoint, &bytes);
            try std.testing.expectEqual(@as(usize, 1), display_width.visibleWidth(bytes[0..len]));
        }
        var deadline: motion.clock.Deadline = .{};
        if (painted) tailFadeDeadline(&deadline, sample, start);
        try std.testing.expectEqual(wake, deadline.tweens_ms);
        if (!painted) {
            for (text, 1..) |letter, col| {
                try std.testing.expectEqual(@as(u21, letter), fixtures.surface.cellAt(2, @intCast(col)).?.codepoint);
            }
        }
    }
}
