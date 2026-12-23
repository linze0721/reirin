//! Ctrl+O viewer chrome: one pinned header row above the transcript and one
//! hint row at the bottom. Both stay a single row: optional metadata drops
//! whole, only the title truncates, and nothing is cut inside a glyph.
const std = @import("std");
const i18n = @import("../../core/i18n/i18n.zig");
const footer_text = @import("../../core/i18n/messages/ui_footer.zig");
const display_width = @import("../../core/shared/display_width.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const turn_outline = @import("../render_engine/turn_outline_presentation.zig");
const ansi = @import("../../core/agent/presentation/ansi.zig");
const footer_viewport = @import("viewport.zig");
const row_text = @import("row_text.zig");
const KeyHintRail = @import("paper.zig").KeyHintRail;

const Allocator = std.mem.Allocator;

/// Gap between independent header values.
const value_gap: usize = 2;
/// Keyboard group gaps: wide first, then narrow.
const group_gaps = [_]usize{ KeyHintRail.normal_gap, KeyHintRail.narrow_gap };
/// Cells the title keeps before right-side metadata drops.
const min_title_cells: usize = 12;
/// Bound on the encoded title; the header shows at most one row of it.
const max_title_bytes: usize = 512;

/// Global entry position of the presented viewport, 1-based.
pub const Position = struct {
    first_entry: usize,
    last_entry: usize,
    total_entries: usize,

    /// Share of entries up to and including the last visible one.
    pub fn percent(self: Position) usize {
        if (self.total_entries == 0) return 0;
        return @min(self.last_entry, self.total_entries) * 100 / self.total_entries;
    }
};

/// What the hint row advertises. Each flag is set only while its key acts.
pub const Hint = struct {
    /// A pending cancel confirmation replaces the key groups.
    confirmation: ?[]const u8 = null,
    /// A subagent or background detail is open; Esc goes back.
    detail: bool = false,
    /// Tab can select a subagent or background row.
    selectable: bool = false,
    /// Enter opens the selected row.
    open: bool = false,
    /// `x` cancels the selected or open running target.
    cancel: bool = false,
    position: ?Position = null,
};

pub const View = union(enum) {
    main,
    agent,
    turn: u64,
};

pub const Header = struct {
    view: View = .main,
    /// Session title, or the child or turn heading. Raw; encoded here.
    title: ?[]const u8 = null,
    /// Main view: turn ordinal of the first visible entry and the last one.
    turn: ?u64 = null,
    turn_total: ?u64 = null,
    /// Detail views: state glyph and word, and known elapsed time.
    state_glyph: ?[]const u8 = null,
    state_word: ?[]const u8 = null,
    elapsed_ms: ?u64 = null,
    position: ?Position = null,
};

/// Bold primary view name, secondary title, right-aligned tertiary
/// metadata. Metadata drops whole from the end before the title gives up
/// its last `min_title_cells`. Caller owns the row.
pub fn composeHeaderRow(alloc: Allocator, header: Header, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const width_cells: usize = width;
    if (width_cells == 0) return row;

    var name_buf: [64]u8 = undefined;
    const name = switch (header.view) {
        .main => footer_text.text(locale, .viewer_title),
        .agent => footer_text.text(locale, .viewer_agent),
        .turn => |id| try footer_text.bufPrint(&name_buf, locale, .viewer_turn, .{id}),
    };

    var segment_bufs: [3][64]u8 = undefined;
    var segments: [3][]const u8 = undefined;
    var segment_count: usize = 0;
    switch (header.view) {
        .main => if (header.turn) |turn| if (header.turn_total) |total| {
            segments[segment_count] = try footer_text.bufPrint(&segment_bufs[segment_count], locale, .viewer_turn_position, .{ turn, total });
            segment_count += 1;
        },
        .agent, .turn => {
            if (header.state_glyph) |glyph| if (header.state_word) |word| {
                segments[segment_count] = try std.fmt.bufPrint(&segment_bufs[segment_count], "{s} {s}", .{ glyph, word });
                segment_count += 1;
            };
            if (header.elapsed_ms) |elapsed| {
                const formatted = turn_outline.formatDuration(&segment_bufs[segment_count], elapsed);
                segments[segment_count] = formatted;
                segment_count += 1;
            }
        },
    }
    if (header.position) |position| {
        segments[segment_count] = try std.fmt.bufPrint(&segment_bufs[segment_count], "{d}%", .{position.percent()});
        segment_count += 1;
    }

    var encoded_title: ?text_utils.EncodedText = if (header.title) |raw|
        try text_utils.encodeTerminalSafeInline(alloc, raw, max_title_bytes)
    else
        null;
    defer if (encoded_title) |*value| value.deinit(alloc);
    const title: []const u8 = if (encoded_title) |value| value.bytes else "";

    const name_width = display_width.visibleWidth(name);
    const title_width = display_width.visibleWidth(title);
    const left_floor = name_width + (if (title_width > 0) value_gap + @min(title_width, min_title_cells) else 0);
    var kept = segment_count;
    while (kept > 0 and left_floor + value_gap + segmentsWidth(segments[0..kept]) > width_cells) kept -= 1;
    const right_width = segmentsWidth(segments[0..kept]);
    const right_reserve = if (kept > 0) right_width + value_gap else 0;

    const primary = shared_theme.roleStyle(.primary);
    try row.appendSlice(alloc, primary);
    try row.appendSlice(alloc, ansi.bold_open);
    try row_text.appendClipped(alloc, &row, name, width);
    try row.appendSlice(alloc, ansi.bold_close);
    if (primary.len > 0) try row.appendSlice(alloc, shared_theme.closingFor(primary));

    const title_budget = width_cells -| name_width -| value_gap -| right_reserve;
    if (title_width > 0 and title_budget > 0) {
        const secondary = shared_theme.roleStyle(.secondary);
        try row.appendNTimes(alloc, ' ', value_gap);
        try row.appendSlice(alloc, secondary);
        if (title_width <= title_budget) {
            try row.appendSlice(alloc, title);
        } else {
            try row.appendSlice(alloc, text_utils.prefixTerminalSafeByWidth(title, title_budget - 1));
            try row.appendSlice(alloc, "…");
        }
        if (secondary.len > 0) try row.appendSlice(alloc, shared_theme.closingFor(secondary));
    }

    if (kept > 0) {
        try row_text.appendSpacesToColumn(alloc, &row, width_cells - right_width);
        const muted = shared_theme.roleStyle(.muted);
        try row.appendSlice(alloc, muted);
        for (segments[0..kept], 0..) |segment, index| {
            if (index > 0) try row.appendNTimes(alloc, ' ', value_gap);
            try row.appendSlice(alloc, segment);
        }
        if (muted.len > 0) try row.appendSlice(alloc, shared_theme.closingFor(muted));
    }
    return row;
}

fn segmentsWidth(segments: []const []const u8) usize {
    var total: usize = 0;
    for (segments, 0..) |segment, index| {
        if (index > 0) total += value_gap;
        total += display_width.visibleWidth(segment);
    }
    return total;
}

const KeyGroup = struct {
    text: []const u8,
    /// 0 is always shown; larger values drop first when the row is narrow.
    drop_rank: u8,
};

const max_drop_rank: u8 = 3;

/// Tertiary key groups, five cells apart or two when narrow, with the
/// entry position right-aligned when it fits. Scroll and Esc always stay;
/// Tab, then `x`, then Enter drop whole before anything clips. A pending
/// confirmation owns the row. Caller owns the row.
pub fn composeHintRow(alloc: Allocator, hint: Hint, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    const width_cells: usize = width;
    if (width_cells == 0) return row;

    if (hint.confirmation) |prompt| {
        const secondary = shared_theme.roleStyle(.secondary);
        try row.appendSlice(alloc, secondary);
        try row_text.appendSingleLineEllipsized(alloc, &row, prompt, width_cells);
        if (secondary.len > 0) try row.appendSlice(alloc, shared_theme.closingFor(secondary));
        return row;
    }

    var groups: [5]KeyGroup = undefined;
    var count: usize = 0;
    groups[count] = .{ .text = footer_text.text(locale, .viewer_scroll), .drop_rank = 0 };
    count += 1;
    if (!hint.detail and hint.selectable) {
        groups[count] = .{ .text = footer_text.text(locale, .viewer_tab_select), .drop_rank = 3 };
        count += 1;
    }
    if (!hint.detail and hint.open) {
        groups[count] = .{ .text = footer_text.text(locale, .viewer_enter_open), .drop_rank = 1 };
        count += 1;
    }
    if (hint.cancel) {
        groups[count] = .{ .text = footer_text.text(locale, .viewer_x_cancel), .drop_rank = 2 };
        count += 1;
    }
    groups[count] = .{
        .text = if (hint.detail) footer_text.text(locale, .esc_back) else footer_text.text(locale, .esc_close),
        .drop_rank = 0,
    };
    count += 1;
    const shown = groups[0..count];

    var position_buf: [96]u8 = undefined;
    const position: ?[]const u8 = if (hint.position) |value|
        try footer_text.bufPrint(&position_buf, locale, .viewer_entries, .{ value.first_entry, value.last_entry, value.total_entries })
    else
        null;
    const position_reserve = if (position) |text| value_gap + display_width.visibleWidth(text) else 0;

    var gap: usize = group_gaps[group_gaps.len - 1];
    var keep: u8 = max_drop_rank;
    var with_position = false;
    choose: {
        for ([_]bool{ true, false }) |try_position| {
            if (try_position and position == null) continue;
            const reserve = if (try_position) position_reserve else 0;
            for (group_gaps) |candidate| {
                if (groupsWidth(shown, max_drop_rank, candidate) + reserve <= width_cells) {
                    gap = candidate;
                    with_position = try_position;
                    break :choose;
                }
            }
        }
        while (keep > 0 and groupsWidth(shown, keep, gap) > width_cells) keep -= 1;
    }
    // Too narrow for scroll and Esc together: Esc alone, else nothing.
    const esc_only = groupsWidth(shown, keep, gap) > width_cells;
    if (esc_only and display_width.visibleWidth(shown[shown.len - 1].text) > width_cells) return row;

    const secondary = shared_theme.roleStyle(.secondary);
    const muted = shared_theme.roleStyle(.muted);
    const secondary_close = if (secondary.len > 0) shared_theme.closingFor(secondary) else "";
    const muted_close = if (muted.len > 0) shared_theme.closingFor(muted) else "";
    var first = true;
    for (shown, 0..) |group, index| {
        if (group.drop_rank > keep) continue;
        if (esc_only and index + 1 != shown.len) continue;
        if (!first) try row.appendNTimes(alloc, ' ', gap);
        const key_end = std.mem.findScalar(u8, group.text, ' ') orelse group.text.len;
        try row.appendSlice(alloc, secondary);
        try row.appendSlice(alloc, group.text[0..key_end]);
        try row.appendSlice(alloc, secondary_close);
        try row.appendSlice(alloc, muted);
        try row.appendSlice(alloc, group.text[key_end..]);
        try row.appendSlice(alloc, muted_close);
        first = false;
    }
    if (with_position) {
        const text = position.?;
        try row_text.appendSpacesToColumn(alloc, &row, width_cells - display_width.visibleWidth(text));
        try row.appendSlice(alloc, muted);
        try row.appendSlice(alloc, text);
        try row.appendSlice(alloc, muted_close);
    }
    return row;
}

fn groupsWidth(groups: []const KeyGroup, keep: u8, gap: usize) usize {
    var total: usize = 0;
    var shown: usize = 0;
    for (groups) |group| {
        if (group.drop_rank > keep) continue;
        if (shown > 0) total += gap;
        total += display_width.visibleWidth(group.text);
        shown += 1;
    }
    return total;
}

/// Recomposes the hint row once the presented position is known. The
/// footer is composed before the transcript viewport is prepared.
pub fn replaceHintRow(
    alloc: Allocator,
    frame: *footer_viewport.ComposedFooterFrame,
    row_number: u16,
    hint: Hint,
    width: u16,
    locale: i18n.Locale,
) !void {
    for (frame.rows.items) |*row| {
        if (row.row != row_number) continue;
        const next = try composeHintRow(alloc, hint, width, locale);
        row.text.deinit(alloc);
        row.text = next;
        return;
    }
}

const vt_emulator = @import("../../core/terminal/engine.zig");

fn testRowText(alloc: Allocator, bytes: []const u8, width: u16, out: *std.ArrayList(u8)) !void {
    var grid = try vt_emulator.Grid.init(alloc, width, 1);
    defer grid.deinit();
    try grid.feed(bytes);
    try grid.rowTextTrimmed(1, out);
}

const test_widths = [_]u16{ 200, 110, 60, 40, 20, 8 };

test "viewer header pins name, truncates only the title, and drops metadata whole" {
    const alloc = std.testing.allocator;
    const header = Header{
        .title = "读 calc.py，加一个 sub 函数和对应的 pytest 测试，然后运行测试。",
        .turn = 3,
        .turn_total = 12,
        .position = .{ .first_entry = 121, .last_entry = 160, .total_entries = 900 },
    };
    var wide = try composeHeaderRow(alloc, header, 110, .en);
    defer wide.deinit(alloc);
    var wide_text: std.ArrayList(u8) = .empty;
    defer wide_text.deinit(alloc);
    try testRowText(alloc, wide.items, 110, &wide_text);
    try std.testing.expect(std.mem.startsWith(u8, wide_text.items, "Transcript  读 calc.py"));
    try std.testing.expect(std.mem.endsWith(u8, wide_text.items, "turn 3/12  17%"));

    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        for (test_widths) |width| {
            var row = try composeHeaderRow(alloc, header, width, locale);
            defer row.deinit(alloc);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
            var visible: std.ArrayList(u8) = .empty;
            defer visible.deinit(alloc);
            try testRowText(alloc, row.items, width, &visible);
            // The percent appears whole or not at all.
            if (std.mem.find(u8, visible.items, "%")) |_| {
                try std.testing.expect(std.mem.endsWith(u8, visible.items, "17%"));
            }
        }
    }

    var narrow = try composeHeaderRow(alloc, header, 40, .zh);
    defer narrow.deinit(alloc);
    var narrow_text: std.ArrayList(u8) = .empty;
    defer narrow_text.deinit(alloc);
    try testRowText(alloc, narrow.items, 40, &narrow_text);
    try std.testing.expect(std.mem.startsWith(u8, narrow_text.items, "完整记录  读 calc.py"));
    try std.testing.expect(std.mem.find(u8, narrow_text.items, "…") != null);
    try std.testing.expect(std.mem.find(u8, narrow_text.items, "第 3/12 轮") != null);
}

test "viewer detail header shows state glyph word elapsed and escapes control bytes" {
    const alloc = std.testing.allocator;
    var row = try composeHeaderRow(alloc, .{
        .view = .agent,
        .title = "auditor\n\x1b[2Jcheck",
        .state_glyph = "✓",
        .state_word = "completed",
        .elapsed_ms = 50_400,
        .position = .{ .first_entry = 1, .last_entry = 1, .total_entries = 1 },
    }, 110, .en);
    defer row.deinit(alloc);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    try testRowText(alloc, row.items, 110, &text);
    try std.testing.expect(std.mem.startsWith(u8, text.items, "Agent  auditor \\x1b[2Jcheck"));
}
