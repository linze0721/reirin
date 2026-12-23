const footer_text = @import("../../core/i18n/messages/ui_footer_menu.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const std = @import("std");
const navigation = @import("../../core/session/session_navigation.zig");
const list_window = @import("../../core/shared/list_window.zig");
const line_break = @import("../../core/shared/line_break.zig");
const display_width = @import("../../core/shared/display_width.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const picker_presentation = @import("picker_presentation.zig");
const paper = @import("paper.zig");
const selection_motion = @import("selection_motion.zig");
const shared_theme = @import("../../core/shared/theme.zig");

const Allocator = std.mem.Allocator;
pub const max_inline_rows: u16 = 22;

/// Title, two choices or warnings, the action, then feedback or a note.
const decision_line_count = 5;

pub fn menu_row_count(state: *const navigation.State, width: u16, budget: u16, locale: i18n.Locale) u16 {
    if (!state.active) return 0;
    const desired: usize = switch (state.phase) {
        .browse => 2 + @max(@min(state.count(), 20), 1),
        .choose_restore, .attest_writers, .confirm_restore => blk: {
            var count_buf: [256]u8 = undefined;
            var total: usize = 0;
            for (0..decision_line_count) |index| total += decisionLineRows(state, index, width, locale, &count_buf);
            break :blk total;
        },
    };
    return @intCast(@min(desired, budget));
}

pub fn visible_items(budget: u16) u16 {
    return @max(budget -| browseHeaderRows(budget), 1);
}

fn browseHeaderRows(budget: u16) u16 {
    return if (budget > 2) 2 else if (budget == 2) 1 else 0;
}

pub fn compose_tree_row(alloc: Allocator, state: *const navigation.State, row_index: u16, width: u16, budget: u16, locale: i18n.Locale, tint: selection_motion.Tint) !std.ArrayList(u8) {
    if (width == 0 or row_index >= menu_row_count(state, width, budget, locale)) return .empty;
    if (state.phase != .browse) return compose_decision_row(alloc, state, row_index, width, budget, locale);
    const header = browseHeaderRows(budget);
    const total = state.count();
    const visible = @min(total, visible_items(budget));
    const start = if (total > 0) list_window.updateEdgeStart(state.window_start, total, @min(state.selected, total - 1), visible) else 0;
    if (header > 0 and row_index == 0) return compose_title_row(alloc, state, width, locale, budget <= 2, picker_presentation.menuPosition(start, visible, total));
    if (header > 1 and row_index == 1) return compose_browse_hint(alloc, state, width, locale);
    if (total == 0) return picker_presentation.composeMenuStateRow(alloc, if (state.mode == .recover) footer_text.text(locale, .no_matching_recovery_backups) else footer_text.text(locale, .no_matching_conversation_entries), width);
    const index = start + row_index - header;
    const entry = state.entry_at(index) orelse return .empty;
    return compose_entry_row(alloc, state, entry, index, tint, width, locale);
}

fn compose_browse_hint(alloc: Allocator, state: *const navigation.State, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    if (state.feedback) |feedback| return picker_presentation.composeCallout(alloc, .{ .text = feedback, .tone = .info }, width);
    const hints = switch (state.mode) {
        .fork => footer_text.text(locale, .search_up_down_select_enter_fork_esc_cancel),
        .tree => footer_text.text(locale, .search_tab_filter_left_right_fold_enter_choose_esc_cancel),
        .recover => footer_text.text(locale, .search_backups_up_down_select_enter_recover_esc_cancel),
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    try row.inset(paper.sheet_inset);
    try paper.KeyHintRail.writeVariants(&row, &.{ hints, "Enter  Esc" });
    return out.toArrayList();
}

fn compose_title_row(alloc: Allocator, state: *const navigation.State, width: u16, locale: i18n.Locale, cramped: bool, position: ?picker_presentation.MenuPosition) !std.ArrayList(u8) {
    const title = switch (state.mode) {
        .recover => footer_text.text(locale, .workspace_recovery),
        .fork => footer_text.text(locale, .fork_session),
        .tree => footer_text.text(locale, .session_tree),
    };
    var head_buf: [48]u8 = undefined;
    var pos_buf: [48]u8 = undefined;
    const filters = [_][]const u8{filterLabel(state.filter, locale)};
    const head = if (state.mode == .recover) "" else footer_text.bufPrint(&head_buf, locale, .head_d, .{state.head_id}) catch "";
    return picker_presentation.composeFolio(alloc, .{
        .title = title,
        .tabs = if (state.mode == .recover) &.{} else &filters,
        .active_tab = if (state.mode == .recover) null else 0,
        .badge = if (head.len > 0) .{ .kind = .tag, .text = head } else null,
        .filter_query = if (state.query.items.len > 0) state.query.items else null,
        .meta = picker_presentation.formatMenuPosition(&pos_buf, position),
        .cramped = cramped,
    }, width);
}

/// Glyph for an entry on the path from the root to the head. The head itself
/// is filled; NO_COLOR and grayscale read the branch from these glyphs alone.
const head_marker = "●";
const path_marker = "│";
/// Two cells per branch level, capped so the entry stays readable at 60 cols.
const max_indent_levels: usize = 6;

/// Caret slot, path marker slot, then branch indentation, id, kind and text.
/// The caret and marker slots sit at fixed columns ahead of the indentation,
/// so neither moves with depth or with wide characters in the text.
fn compose_entry_row(alloc: Allocator, state: *const navigation.State, entry: *const navigation.Entry, index: usize, tint: selection_motion.Tint, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    const choice: paper.SelectionRow = .{ .selected = index == state.selected, .tint = tint, .row_index = index, .active_mark = entry.active };
    if (row.remaining() > 7) {
        try choice.writeLead(&row);
        if (!entry.active) {
            if (onActivePath(state, entry.id)) try row.appendRole(.muted, path_marker ++ " ") else try row.inset(2);
        }
    }
    const levels = @min(branchLevel(state, entry), max_indent_levels);
    try row.inset(@min(levels * 2, row.remaining() / 4));
    var id_buf: [24]u8 = undefined;
    const id = std.fmt.bufPrint(&id_buf, "{d} ", .{entry.id}) catch "";
    try row.appendRole(.muted, id);
    try row.appendRole(.muted, entryKindLabel(entry.kind, locale));
    if (row.remaining() > 1) try row.inset(1);
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    const sgr = choice.labelStyle(&style_buf);
    if (entry.label) |label| {
        try row.appendRawStyle(sgr, "[");
        const margin = row.right_margin;
        row.right_margin += @min(@as(usize, 2), row.remaining());
        try appendPreviewText(alloc, &row, sgr, label);
        row.right_margin = margin;
        try row.appendRawStyle(sgr, "] ");
    }
    try appendPreviewText(alloc, &row, sgr, entry.text);
    return out.toArrayList();
}

fn appendPreviewText(alloc: Allocator, row: *paper.RowBuilder, sgr: []const u8, text: []const u8) !void {
    if (row.remaining() == 0) return;
    if (text_utils.isTerminalSafe(text)) return row.appendEllipsizedRaw(sgr, text, row.remaining());
    var safe = try text_utils.encodeTerminalSafeInline(alloc, text, 4096);
    defer safe.deinit(alloc);
    try row.appendEllipsizedRaw(sgr, safe.bytes, row.remaining());
}

/// Whether `id` is an ancestor of the head (the entry marked active).
fn onActivePath(state: *const navigation.State, id: u64) bool {
    var current: ?u64 = for (state.entries.items) |item| {
        if (item.active) break item.parent_id;
    } else return false;
    while (current) |ancestor| {
        if (ancestor == id) return true;
        current = for (state.entries.items) |item| {
            if (item.id == ancestor) break item.parent_id;
        } else null;
    }
    return false;
}

/// Indentation level: the number of ancestors that have more than one
/// child. A linear conversation stays flush; each fork adds one level.
fn branchLevel(state: *const navigation.State, entry: *const navigation.Entry) usize {
    var level: usize = 0;
    var current = entry.parent_id;
    while (current) |ancestor| {
        var children: usize = 0;
        var parent: ?u64 = null;
        for (state.entries.items) |item| {
            if (item.parent_id == ancestor) children += 1;
            if (item.id == ancestor) parent = item.parent_id;
        }
        if (children > 1) level += 1;
        current = parent;
    }
    return level;
}

/// The text of one decision line. Restore safety sentences are never
/// clipped: they wrap, and lines drop whole by priority when rows run out.
fn decisionLineText(state: *const navigation.State, index: usize, locale: i18n.Locale, count_buf: *[256]u8) []const u8 {
    return switch (state.phase) {
        .browse => unreachable,
        .choose_restore => switch (index) {
            0 => footer_text.text(locale, .select_how_to_continue_no_files_changed),
            1 => footer_text.text(locale, .continue_conversation_only_keep_workspace_files),
            2 => if (state.target()) |entry| (if (entry.checkpoint_available) footer_text.text(locale, .restore_workspace_files_and_continue) else footer_text.text(locale, .workspace_restore_unavailable_at_this_entry)) else footer_text.text(locale, .entry_unavailable),
            3 => footer_text.text(locale, .restore_skips_git_ignored_hard_linked_and_oversized_paths_git_and_runtime_state),
            else => state.feedback orelse footer_text.text(locale, .up_down_choose_enter_continue_esc_back),
        },
        .attest_writers => switch (index) {
            0 => footer_text.text(locale, .stop_external_writers_before_preparing_a_restore_preview),
            1 => footer_text.text(locale, .stop_other_sessions_shells_and_editors_writing_this_workspace),
            2 => footer_text.text(locale, .no_new_restore_scan_starts_until_you_attest),
            3 => footer_text.text(locale, .type_stopped_to_attest_writers_are_stopped_and_prepare_a_preview),
            else => state.feedback orelse footer_text.text(locale, .esc_cancels_preparing_a_preview_does_not_overwrite_workspace_files),
        },
        .confirm_restore => switch (index) {
            0 => footer_text.text(locale, .confirm_workspace_restore),
            1 => footer_text.bufPrint(count_buf, locale, .d_workspace_entries_will_change_files_may_be_overwritten_or_removed, .{if (state.restore_plan) |plan| plan.changes.len else 0}) catch
                footer_text.text(locale, .existing_files_may_be_overwritten_or_removed),
            2 => footer_text.text(locale, .keep_other_sessions_shells_and_editors_stopped_until_restore_finishes),
            3 => footer_text.text(locale, .type_restore_to_replace_the_previewed_files_esc_cancels),
            else => state.feedback orelse footer_text.text(locale, .a_durable_backup_and_journal_are_required_before_any_overwrite),
        },
    };
}

/// Runtime feedback is untrusted text: it stays on one sanitized row.
fn decisionLineIsFeedback(state: *const navigation.State, index: usize) bool {
    return index == decision_line_count - 1 and state.feedback != null;
}

fn decisionLineIsChoice(state: *const navigation.State, index: usize) bool {
    return state.phase == .choose_restore and (index == 1 or index == 2);
}

fn decisionLineSelected(state: *const navigation.State, index: usize) bool {
    return decisionLineIsChoice(state, index) and (index == 2) == state.restore_choice;
}

/// The title starts at the edge; every other line starts at the name column
/// after the two-cell selection slot.
fn decisionLineIndent(index: usize, width: u16) usize {
    return if (index == 0 or width <= 4) 0 else picker_presentation.selection_slot_width;
}

fn decisionLineRows(state: *const navigation.State, index: usize, width: u16, locale: i18n.Locale, count_buf: *[256]u8) usize {
    if (decisionLineIsFeedback(state, index)) return 1;
    return wrappedRowCount(decisionLineText(state, index, locale, count_buf), decisionLineWidth(index, width));
}

fn decisionLineWidth(index: usize, width: u16) usize {
    return @as(usize, width) - @as(usize, @intFromBool(width > 1)) - decisionLineIndent(index, width);
}

fn wrappedRowCount(text: []const u8, cells: usize) usize {
    var rest = text;
    var rows: usize = 0;
    while (rest.len > 0) {
        const fitted = line_break.fit(rest, cells);
        rows += 1;
        // A display unit wider than the row is clipped on this last row.
        if (fitted.next == 0) break;
        rest = rest[fitted.next..];
    }
    return @max(rows, 1);
}

/// Rows each decision line gets within `budget`. Lines are admitted whole in
/// priority order (the action or the selected choice first), so a short
/// footer never shows half a warning. The first line always gets a row.
fn decisionRowAllocation(state: *const navigation.State, width: u16, budget: u16, locale: i18n.Locale) [decision_line_count]usize {
    const priority: [decision_line_count]usize = switch (state.phase) {
        .browse => unreachable,
        .choose_restore => if (state.restore_choice) .{ 2, 1, 0, 3, 4 } else .{ 1, 2, 0, 3, 4 },
        .attest_writers, .confirm_restore => .{ 3, 1, 0, 2, 4 },
    };
    var rows: [decision_line_count]usize = @splat(0);
    var remaining: usize = budget;
    var count_buf: [256]u8 = undefined;
    for (priority, 0..) |index, rank| {
        const needed = decisionLineRows(state, index, width, locale, &count_buf);
        if (needed <= remaining) {
            rows[index] = needed;
            remaining -= needed;
        } else if (rank == 0) {
            rows[index] = remaining;
            remaining = 0;
        }
    }
    return rows;
}

fn compose_decision_row(alloc: Allocator, state: *const navigation.State, row: u16, width: u16, budget: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    const allocation = decisionRowAllocation(state, width, budget, locale);
    var first_row: usize = 0;
    const index = for (allocation, 0..) |rows, index| {
        if (row < first_row + rows) break index;
        first_row += rows;
    } else return .empty;
    const segment_index = row - first_row;
    var count_buf: [256]u8 = undefined;
    const text = decisionLineText(state, index, locale, &count_buf);
    const indent = decisionLineIndent(index, width);
    const cells = decisionLineWidth(index, width);
    const choice: paper.SelectionRow = .{ .selected = decisionLineSelected(state, index) };
    const style = if (choice.selected or (index == 3 and state.phase != .choose_restore))
        shared_theme.current().selected_completion_style
    else
        shared_theme.roleStyle(if (index == 0) .primary else if (state.phase == .choose_restore and !decisionLineIsChoice(state, index)) .muted else .secondary);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var paper_row = picker_presentation.menuRow(&out.writer, width);
    if (indent > 0 and segment_index == 0 and decisionLineIsChoice(state, index))
        try choice.writeLead(&paper_row)
    else
        try paper_row.inset(indent);

    if (decisionLineIsFeedback(state, index)) {
        var safe = try text_utils.encodeTerminalSafeInline(alloc, text, 4096);
        defer safe.deinit(alloc);
        try (paper.InlineCallout{ .text = safe.bytes, .tone = .warning }).writeInline(&paper_row);
    } else {
        var rest = text;
        for (0..segment_index) |_| {
            const fitted = line_break.fit(rest, cells);
            if (fitted.next == 0) return out.toArrayList();
            rest = rest[fitted.next..];
        }
        const fitted = line_break.fit(rest, cells);
        const last_row = segment_index + 1 == allocation[index];
        if (fitted.next == 0 or (last_row and fitted.next < rest.len))
            try paper_row.appendEllipsizedRaw(style, rest, cells)
        else
            try paper_row.appendRawStyle(style, rest[0..fitted.end]);
    }
    return out.toArrayList();
}

test "session tree restore safety sentences wrap whole at narrow widths" {
    const alloc = std.testing.allocator;
    for ([_]navigation.Phase{ .choose_restore, .attest_writers, .confirm_restore }) |phase| {
        for ([_]i18n.Locale{ .en, .ja }) |locale| {
            var state: navigation.State = .{ .active = true, .phase = phase };
            defer state.deinit(alloc);
            for ([_]u16{ 24, 60, 120 }) |width| {
                const rows = menu_row_count(&state, width, 64, locale);
                var shown: std.ArrayList(u8) = .empty;
                defer shown.deinit(alloc);
                for (0..rows) |index| {
                    var row = try compose_tree_row(alloc, &state, @intCast(index), width, rows, locale, .{});
                    defer row.deinit(alloc);
                    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
                    try std.testing.expect(std.mem.find(u8, row.items, "…") == null);
                    try appendTestGlyphs(alloc, &shown, row.items);
                }
                // Every sentence reached the screen whole, across its rows.
                var count_buf: [256]u8 = undefined;
                for (0..decision_line_count) |line| {
                    var sentence: std.ArrayList(u8) = .empty;
                    defer sentence.deinit(alloc);
                    try appendTestGlyphs(alloc, &sentence, decisionLineText(&state, line, locale, &count_buf));
                    try std.testing.expect(std.mem.find(u8, shown.items, sentence.items) != null);
                }
            }
        }
    }
}

/// Visible text without SGR or spaces, so wrapped rows compare to one line.
fn appendTestGlyphs(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            index = display_width.ansiSequenceEnd(text, index);
            continue;
        }
        if (text[index] != ' ') try out.append(alloc, text[index]);
        index += 1;
    }
}

test "session tree restore steps keep the action when rows run out" {
    const alloc = std.testing.allocator;
    var state: navigation.State = .{ .active = true, .phase = .confirm_restore };
    defer state.deinit(alloc);
    const action = footer_text.text(.en, .type_restore_to_replace_the_previewed_files_esc_cancels);
    for ([_]u16{ 1, 2, 3 }) |budget| {
        var seen = false;
        for (0..budget) |index| {
            var row = try compose_tree_row(alloc, &state, @intCast(index), 60, budget, .en, .{});
            defer row.deinit(alloc);
            if (std.mem.find(u8, row.items, display_width.prefixByWidth(action, 20)) != null) seen = true;
        }
        try std.testing.expect(seen);
    }
}

test "session tree presentation keeps selected identity visible in narrow budgets" {
    const alloc = std.testing.allocator;
    var state: navigation.State = .{ .active = true };
    defer state.deinit(alloc);
    try state.append(alloc, .{ .id = 12, .kind = .user, .text = "long untrusted\x1b[2J message", .depth = 100 });
    for ([_]u16{ 1, 12, 40, 100 }) |width| {
        var row = try compose_tree_row(alloc, &state, 0, width, 1, .en, .{});
        defer row.deinit(alloc);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        try std.testing.expect(std.mem.find(u8, row.items, "\x1b[2J") == null);
        var glyphs: std.ArrayList(u8) = .empty;
        defer glyphs.deinit(alloc);
        try appendTestGlyphs(alloc, &glyphs, row.items);
        if (width >= 12) try std.testing.expect(std.mem.find(u8, glyphs.items, "12user") != null);
    }
}

test "session tree marks the selection and the current branch without color" {
    const alloc = std.testing.allocator;
    var state: navigation.State = .{ .active = true, .filter = .all };
    defer state.deinit(alloc);
    // 1 ─ 2 ─ 3 (left, three deep: 3 ─ 4 ─ 5) and 2 ─ 6 (right, head).
    try state.append(alloc, .{ .id = 1, .kind = .user, .text = "root" });
    try state.append(alloc, .{ .id = 2, .parent_id = 1, .depth = 1, .kind = .assistant, .text = "reply" });
    try state.append(alloc, .{ .id = 3, .parent_id = 2, .depth = 2, .kind = .user, .text = "left" });
    try state.append(alloc, .{ .id = 4, .parent_id = 3, .depth = 3, .kind = .assistant, .text = "left reply" });
    try state.append(alloc, .{ .id = 5, .parent_id = 4, .depth = 4, .kind = .user, .text = "left deep" });
    try state.append(alloc, .{ .id = 6, .parent_id = 2, .depth = 2, .kind = .user, .text = "右の枝：共有バジェット", .active = true });
    try state.order_preorder(alloc);
    state.selected = 2;
    for ([_]u16{ 60, 120 }) |width| {
        const rows = menu_row_count(&state, width, 22, .en);
        var carets: usize = 0;
        var text_column: ?usize = null;
        for (2..rows) |index| {
            var row = try compose_tree_row(alloc, &state, @intCast(index), width, rows, .en, .{});
            defer row.deinit(alloc);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
            const entry = state.entry_at(index - 2).?;
            if (std.mem.find(u8, row.items, picker_presentation.selection_caret) != null) carets += 1;
            // Marker slot: head filled, its ancestors ruled, other branches blank.
            const marker = display_width.prefixByWidthIgnoringAnsi(row.items[(std.mem.find(u8, row.items, " ") orelse 0)..], 3);
            const expect_head = entry.id == 6;
            const expect_path = entry.id == 1 or entry.id == 2;
            try std.testing.expectEqual(expect_head, std.mem.find(u8, marker, head_marker) != null);
            try std.testing.expectEqual(expect_path, std.mem.find(u8, marker, path_marker) != null);
            // Branch siblings 3 and 6 share one indentation; wide text in 6
            // does not move where its id starts.
            if (entry.id == 3 or entry.id == 6) {
                var id_buf: [8]u8 = undefined;
                const id = try std.fmt.bufPrint(&id_buf, "{d} ", .{entry.id});
                const column = display_width.visibleWidthIgnoringAnsi(row.items[0..std.mem.find(u8, row.items, id).?]);
                if (text_column) |expected| try std.testing.expectEqual(expected, column) else text_column = column;
            }
        }
        try std.testing.expectEqual(@as(usize, 1), carets);
    }
}

test "tree folio keeps the active query when cramped" {
    const alloc = std.testing.allocator;
    var state: navigation.State = .{ .active = true };
    defer state.deinit(alloc);
    try state.set_query(alloc, "branch name");
    var header = try compose_tree_row(alloc, &state, 0, 70, 2, .en, .{});
    defer header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, header.items, "branch name") != null);
}

fn filterLabel(filter: navigation.Filter, locale: i18n.Locale) []const u8 {
    return switch (filter) {
        .conversation => footer_text.text(locale, .filter_conversation),
        .users => footer_text.text(locale, .filter_users),
        .labeled => footer_text.text(locale, .filter_labeled),
        .all => footer_text.text(locale, .filter_all),
    };
}

fn entryKindLabel(kind: navigation.EntryKind, locale: i18n.Locale) []const u8 {
    return switch (kind) {
        .user => footer_text.text(locale, .entry_user),
        .assistant => footer_text.text(locale, .entry_assistant),
        .tool => footer_text.text(locale, .entry_tool),
        .checkpoint => footer_text.text(locale, .entry_checkpoint),
        .completed => footer_text.text(locale, .entry_completed),
        .summary => footer_text.text(locale, .entry_summary),
        .backup => footer_text.text(locale, .entry_backup),
    };
}
