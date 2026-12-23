//! Turn-end transcript rows. Inline, a finished turn closes with one summary
//! row: an outcome glyph, the step count, and the turn duration. Ctrl+O keeps
//! the full checklist: a plain chain is one row per step; a checklist with
//! forks or merges is drawn as a dependency graph. Pure presentation over
//! session-owned data; rebuilt at the current width on every paint.
const std = @import("std");
const types = @import("../../core/shared/types.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const ChecklistGraph = @import("../../core/progress/plan_dag.zig").ChecklistGraph;
const i18n = @import("../../core/i18n/i18n.zig");
const plan_graph_layout = @import("../plan_graph_layout.zig");
const assistant_wrap = @import("assistant_wrap.zig");
const Allocator = std.mem.Allocator;

const reset = "\x1b[0m";
const checklist_indent = "  ";
const max_label_cells: usize = 72;

pub const Styles = struct {
    done: []const u8 = "",
    failed: []const u8 = "",
    dim: []const u8 = "",
    reset: []const u8 = "",

    /// Theme roles: outcome glyphs share the secondary tone (the glyph
    /// carries the meaning), pending work and connectors stay tertiary.
    pub fn current() Styles {
        return .{
            .done = shared_theme.roleStyle(.success),
            .failed = shared_theme.roleStyle(.err),
            .dim = shared_theme.roleStyle(.tertiary),
            .reset = reset,
        };
    }
};

fn stateGlyph(state: types.TurnChecklistState) []const u8 {
    return switch (state) {
        .done => "✓",
        .failed => "✗",
        .active => "▸",
        .pending => "○",
    };
}

fn stateStyle(state: types.TurnChecklistState, styles: Styles) []const u8 {
    return switch (state) {
        .done => styles.done,
        .failed => styles.failed,
        .active, .pending => styles.dim,
    };
}

/// Compact duration: `5s`, `1m48s`, `1h2m`.
pub fn formatDuration(buf: []u8, ms: u64) []const u8 {
    const seconds = ms / 1000;
    if (seconds < 60) return std.fmt.bufPrint(buf, "{d}s", .{seconds}) catch unreachable;
    if (seconds < 3600) return std.fmt.bufPrint(buf, "{d}m{d}s", .{ seconds / 60, seconds % 60 }) catch unreachable;
    return std.fmt.bufPrint(buf, "{d}h{d}m", .{ seconds / 3600, (seconds % 3600) / 60 }) catch unreachable;
}

/// The inline close of a turn: one row with an outcome glyph, the step count
/// (`6 steps`, or `4/6 steps  1 failed` when not every step is done), and the
/// total turn duration right-aligned. On wide terminals the duration ends at
/// the assistant prose measure edge rather than the terminal edge. No
/// trailing newline; fits `cols`. Caller owns the result.
pub fn renderSummary(
    alloc: Allocator,
    checklist: types.TurnChecklist,
    duration_ms: ?u64,
    cols: u16,
    styles: Styles,
    locale: i18n.Locale,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (cols == 0 or checklist.steps.len == 0) return out.toOwnedSlice(alloc);
    var done: usize = 0;
    var failed: usize = 0;
    for (checklist.steps) |step| switch (step.state) {
        .done => done += 1,
        .failed => failed += 1,
        .active, .pending => {},
    };
    const total = checklist.steps.len;
    const state: types.TurnChecklistState = if (failed > 0) .failed else if (done == total) .done else .pending;
    var label_buf: [128]u8 = undefined;
    var label: std.Io.Writer = .fixed(&label_buf);
    const messages = i18n.ui_transcript;
    if (state == .done) {
        if (total == 1) try messages.format(&label, locale, .outline_step_one, .{total}) else try messages.format(&label, locale, .outline_steps, .{total});
    } else {
        try messages.format(&label, locale, .outline_steps_partial, .{ done, total });
        if (failed > 0) {
            try label.writeAll("  ");
            try messages.format(&label, locale, .outline_failed, .{failed});
        }
    }
    var duration_buf: [24]u8 = undefined;
    const duration = if (duration_ms) |ms| formatDuration(&duration_buf, ms) else "";
    // Narrow terminals keep their own edge; wider ones stop at the prose measure.
    const measure_edge = @as(usize, assistant_wrap.gutterWidth(cols)) + assistant_wrap.readable_measure_cells;
    const row_cols: u16 = @intCast(@min(@as(usize, cols), measure_edge));
    try appendRow(alloc, &out, row_cols, state, label.buffered(), duration, styles);
    return out.toOwnedSlice(alloc);
}

/// The checklist with the total turn duration right-aligned on its last
/// row; no trailing newline. A plain chain is one row per step in plan
/// order; a graph uses `plan_graph_layout` (columns when they fit, lanes
/// otherwise). Every row fits `cols`. Caller owns the result.
pub fn renderChecklist(
    alloc: Allocator,
    checklist: types.TurnChecklist,
    duration_ms: ?u64,
    cols: u16,
    styles: Styles,
) ![]u8 {
    if (cols > 0 and checklist.steps.len > 1) {
        if (try renderGraph(alloc, checklist, duration_ms, cols, styles)) |bytes| return bytes;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (cols == 0 or checklist.steps.len == 0) return out.toOwnedSlice(alloc);
    var duration_buf: [24]u8 = undefined;
    const duration = if (duration_ms) |ms| formatDuration(&duration_buf, ms) else "";
    for (checklist.steps, 0..) |step, index| {
        if (index > 0) try out.append(alloc, '\n');
        const last = index + 1 == checklist.steps.len;
        try appendRow(alloc, &out, cols, step.state, step.label, if (last) duration else "", styles);
    }
    return out.toOwnedSlice(alloc);
}

/// One indented `<glyph> <label>` row clipped to `cols`, with `duration`
/// right-aligned when it fits beside the label.
fn appendRow(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    cols: u16,
    state: types.TurnChecklistState,
    label: []const u8,
    duration: []const u8,
    styles: Styles,
) !void {
    const width: usize = cols;
    var used: usize = 0;
    const indent = display_width.prefixByWidth(checklist_indent, width);
    try out.appendSlice(alloc, indent);
    used += indent.len;
    if (used + 1 > width) return;
    try out.appendSlice(alloc, stateStyle(state, styles));
    try out.appendSlice(alloc, stateGlyph(state));
    try out.appendSlice(alloc, styles.reset);
    used += 1;
    if (used + 2 > width) return;
    try out.append(alloc, ' ');
    used += 1;
    const reserve: usize = if (duration.len > 0 and width >= used + duration.len + 6) duration.len + 2 else 0;
    const room = @min(width - used - reserve, max_label_cells);
    const label_cells = display_width.visibleWidth(label);
    const label_style = if (state == .pending) styles.dim else "";
    try out.appendSlice(alloc, label_style);
    if (label_cells <= room) {
        try out.appendSlice(alloc, label);
        used += label_cells;
    } else if (room > 0) {
        const prefix = display_width.prefixByWidth(label, room - 1);
        try out.appendSlice(alloc, prefix);
        try out.appendSlice(alloc, "…");
        used += display_width.visibleWidth(prefix) + 1;
    }
    if (label_style.len > 0) try out.appendSlice(alloc, styles.reset);
    if (reserve > 0) {
        try out.appendNTimes(alloc, ' ', width - used - duration.len);
        try out.appendSlice(alloc, styles.dim);
        try out.appendSlice(alloc, duration);
        try out.appendSlice(alloc, styles.reset);
    }
}

/// Graph checklist as indented layout rows with state glyphs colored, and
/// the duration right-aligned on the last row when it fits. Null when the
/// checklist turns out to be a plain chain after dependency repair.
fn renderGraph(alloc: Allocator, checklist: types.TurnChecklist, duration_ms: ?u64, cols: u16, styles: Styles) !?[]u8 {
    var graph = try ChecklistGraph.init(alloc, checklist);
    defer graph.deinit();
    const steps = try alloc.alloc(plan_graph_layout.Step, checklist.steps.len);
    defer alloc.free(steps);
    for (steps, checklist.steps, 0..) |*out, step, index| out.* = .{
        .glyph = stateGlyph(step.state),
        .label = step.label,
        .deps = graph.deps[index],
        .layer = graph.layers[index],
    };
    if (plan_graph_layout.isChain(steps)) return null;
    const width: usize = cols;
    const inner = if (width > checklist_indent.len) width - checklist_indent.len else 1;
    const rows = try plan_graph_layout.layout(alloc, steps, inner);
    defer plan_graph_layout.freeRows(alloc, rows);

    var duration_buf: [24]u8 = undefined;
    const duration = if (duration_ms) |ms| formatDuration(&duration_buf, ms) else "";
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (rows, 0..) |row, index| {
        if (index > 0) try out.append(alloc, '\n');
        const indent = display_width.prefixByWidth(checklist_indent, width);
        try out.appendSlice(alloc, indent);
        const fitted = display_width.prefixByWidth(row, width - indent.len);
        try appendStyledGlyphs(alloc, &out, fitted, styles);
        const used = indent.len + display_width.visibleWidth(fitted);
        if (index + 1 == rows.len and duration.len > 0 and width >= used + duration.len + 2) {
            try out.appendNTimes(alloc, ' ', width - used - duration.len);
            try out.appendSlice(alloc, styles.dim);
            try out.appendSlice(alloc, duration);
            try out.appendSlice(alloc, styles.reset);
        }
    }
    return try out.toOwnedSlice(alloc);
}

/// Copies a layout row, coloring state glyphs and dimming connectors.
fn appendStyledGlyphs(alloc: Allocator, out: *std.ArrayList(u8), row: []const u8, styles: Styles) !void {
    var index: usize = 0;
    while (index < row.len) {
        const unit = display_width.displayUnitAt(row, index);
        const piece = row[index .. index + unit.byte_len];
        index += unit.byte_len;
        const style: []const u8 = if (std.mem.eql(u8, piece, "✓"))
            styles.done
        else if (std.mem.eql(u8, piece, "✗"))
            styles.failed
        else if (isConnector(piece))
            styles.dim
        else
            "";
        if (style.len > 0) try out.appendSlice(alloc, style);
        try out.appendSlice(alloc, piece);
        if (style.len > 0) try out.appendSlice(alloc, styles.reset);
    }
}

fn isConnector(piece: []const u8) bool {
    const connectors = [_][]const u8{ "─", "│", "╭", "╮", "╰", "╯", "├", "┤", "┬", "┴", "┼", "•" };
    for (connectors) |c| if (std.mem.eql(u8, piece, c)) return true;
    return false;
}

fn testChecklist() types.TurnChecklist {
    const steps = comptime [_]types.TurnChecklistStep{
        .{ .key = "inspect", .label = "检查代码", .state = .done },
        .{ .key = "run", .label = "Run the tests", .state = .done, .after = &.{"inspect"} },
        .{ .key = "fix", .label = "Fix the addition", .state = .failed, .after = &.{"run"} },
        .{ .key = "verify", .label = "Re-run the tests", .state = .pending, .after = &.{"fix"} },
    };
    return .{ .goal = "Fix calc", .steps = &steps };
}

test "turn summary is one row, never overflows, and right-aligns the intact elapsed time to the prose measure edge" {
    const alloc = std.testing.allocator;
    for ([_]u16{ 1, 3, 5, 9, 14 }) |cols| {
        const narrow = try renderSummary(alloc, testChecklist(), 3_720_000, cols, .{}, .ja);
        defer alloc.free(narrow);
        try std.testing.expect(std.mem.findScalar(u8, narrow, '\n') == null);
        try std.testing.expect(display_width.visibleWidth(narrow) <= cols);
        try std.testing.expect(std.unicode.utf8ValidateSlice(narrow));
    }
    for ([_]u16{ 60, 102, 170 }) |cols| {
        const row = try renderSummary(alloc, testChecklist(), 108_000, cols, .{}, .en);
        defer alloc.free(row);
        const measure_edge = @as(usize, assistant_wrap.gutterWidth(cols)) + assistant_wrap.readable_measure_cells;
        // The whole duration sits flush against min(terminal, measure) edge.
        try std.testing.expect(std.mem.endsWith(u8, row, " 1m48s"));
        try std.testing.expectEqual(@min(@as(usize, cols), measure_edge), display_width.visibleWidth(row));
    }
}

test "turn checklist clips labels at narrow widths and never overflows" {
    const alloc = std.testing.allocator;
    for ([_]u16{ 1, 3, 5, 12, 20 }) |cols| {
        const bytes = try renderChecklist(alloc, testChecklist(), 3_600_000 + 120_000, cols, .{});
        defer alloc.free(bytes);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        var count: usize = 0;
        while (lines.next()) |line| : (count += 1) {
            try std.testing.expect(display_width.visibleWidth(line) <= cols);
            try std.testing.expect(std.unicode.utf8ValidateSlice(line));
        }
        try std.testing.expectEqual(@as(usize, 4), count);
    }
    const narrow = try renderChecklist(alloc, testChecklist(), 5_000, 12, .{});
    defer alloc.free(narrow);
    try std.testing.expect(std.mem.find(u8, narrow, "  ✓ Run the…") != null);
}

test "turn checklist draws a dependency graph with forks and merges" {
    const alloc = std.testing.allocator;
    const steps = [_]types.TurnChecklistStep{
        .{ .key = "read", .label = "Read code", .state = .done },
        .{ .key = "flag", .label = "Add flag", .state = .done, .after = &.{"read"} },
        .{ .key = "config", .label = "Add config", .state = .done, .after = &.{"read"} },
        .{ .key = "test", .label = "Run tests", .state = .failed, .after = &.{ "flag", "config" } },
    };
    const checklist: types.TurnChecklist = .{ .goal = "g", .steps = &steps };
    const wide = try renderChecklist(alloc, checklist, 65_000, 80, .{});
    defer alloc.free(wide);
    var rows = std.mem.splitScalar(u8, wide, '\n');
    try std.testing.expectEqualStrings("  ✓ Read code ─┬─ ✓ Add flag ───┬─ ✗ Run tests", rows.next().?);
    try std.testing.expectEqualStrings("               │                │", rows.next().?);
    const last = rows.next().?;
    try std.testing.expect(std.mem.startsWith(u8, last, "               ╰─ ✓ Add config ─╯ "));
    // The turn duration ends at the right edge.
    try std.testing.expect(std.mem.endsWith(u8, last, " 1m5s"));
    try std.testing.expectEqual(@as(usize, 80), display_width.visibleWidth(last));
    try std.testing.expect(rows.next() == null);
    const narrow = try renderChecklist(alloc, checklist, 65_000, 30, .{});
    defer alloc.free(narrow);
    var lines = std.mem.splitScalar(u8, narrow, '\n');
    var count: usize = 0;
    while (lines.next()) |line| : (count += 1) try std.testing.expect(display_width.visibleWidth(line) <= 30);
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expect(std.mem.find(u8, narrow, "╯") != null);
}
