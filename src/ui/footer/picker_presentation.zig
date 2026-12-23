const footer_text = @import("../../core/i18n/messages/ui_picker_menus.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const std = @import("std");
const picker_state = @import("../../core/input/picker_state.zig");
const command_specs = @import("../../core/slash_commands/command_specs.zig");
const display_width = @import("../../core/shared/display_width.zig");
const list_window = @import("../../core/shared/list_window.zig");
const skill_runtime = @import("../../core/skills/skill_runtime.zig");
const file_index = @import("../../core/workspace/file_index.zig");
const paper = @import("paper.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const input_presentation = @import("input_presentation.zig");
const selection_motion = @import("selection_motion.zig");

const Allocator = std.mem.Allocator;
pub const inline_picker_column_gap_width: usize = 4;

pub const selection_caret = paper.SelectionRow.caret;
pub const selection_slot_width = paper.SelectionRow.caret_cells;
/// Gap between independent values that share one menu row.
pub const value_separator = "  ";

/// How an inline option relates to its setting: the applied value, an
/// option previewed but not applied, or any other choice.
pub const InlineOptionMark = enum { other, current, preview };

/// Each option occupies its marker cell, text, and a trailing cell.
pub fn appendInlineOption(row: *paper.RowBuilder, option: []const u8, mark: InlineOptionMark) !bool {
    const room = row.remaining();
    if (room <= 2) return false;
    const cells = display_width.visibleWidth(option);
    if (mark == .other and cells + 2 > room) return false;
    switch (mark) {
        .other => {
            try row.inset(1);
            try (paper.InlineBadge{ .kind = .inactive_tab, .text = option }).write(row);
            try row.inset(1);
        },
        .current => if (cells + 2 <= room) {
            try (paper.InlineBadge{ .kind = .active_tab, .text = option }).write(row);
        } else {
            try row.appendRole(.accent, "[");
            try row.appendEllipsized(.accent, option, room - 2);
            try row.appendRole(.accent, "]");
        },
        .preview => {
            try row.appendRole(.accent, "›");
            try row.appendEllipsized(.primary, option, room - 2);
            try row.inset(1);
        },
    }
    return row.remaining() > 2;
}

pub fn menuRow(writer: *std.Io.Writer, width: usize) paper.RowBuilder {
    var row: paper.RowBuilder = .init(writer, width);
    row.right_margin = @intFromBool(width > 1);
    return row;
}

pub fn composeMenuStateRow(alloc: Allocator, text: []const u8, width: u16) !std.ArrayList(u8) {
    return composeCallout(alloc, .{ .text = text, .tone = .info }, width);
}

pub fn composeCallout(alloc: Allocator, callout: paper.InlineCallout, width: u16) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = menuRow(&out.writer, width);
    if (row.remaining() > paper.sheet_inset + paper.InlineCallout.glyph_cells)
        try callout.write(&row)
    else
        try row.appendEllipsized(if (callout.tone == .err) .err else .secondary, callout.text, row.remaining());
    return out.toArrayList();
}

pub fn composeFolio(alloc: Allocator, header: paper.FolioHeader, width: u16) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = menuRow(&out.writer, width);
    try row.inset(folioInset(row.edge()));
    try header.write(&row);
    return out.toArrayList();
}

fn folioInset(edge: usize) usize {
    return if (edge > paper.sheet_inset + 3) paper.sheet_inset else 0;
}

pub fn appendMiddleEllipsized(row: *paper.RowBuilder, sgr: []const u8, text: []const u8, max_cols: usize) !void {
    const limit = @min(row.remaining(), max_cols);
    if (limit == 0) return;
    if (display_width.visibleWidth(text) <= limit) return row.appendRawStyle(sgr, text);
    const prefix_cols = limit / 2;
    try row.appendRawStyle(sgr, display_width.prefixByWidth(text, prefix_cols));
    try row.appendRawStyle(sgr, "…");
    try row.appendRawStyle(sgr, displaySafeSuffixByWidth(text, limit - 1 - prefix_cols));
}

/// One header tab. The note, such as `(no key)`, stays inside the tab.
pub const MenuTab = struct {
    label: []const u8,
    note: ?[]const u8 = null,
};

/// The visible slice of a scrolling list: zero-based start, exclusive end.
pub const MenuPosition = struct {
    start: usize,
    end: usize,
};

/// The position a header shows, or null when every row is visible.
pub fn menuPosition(start: usize, visible: usize, total: usize) ?MenuPosition {
    if (visible == 0 or total <= visible) return null;
    return .{ .start = start, .end = @min(start + visible, total) };
}

/// A header without tabs.
pub const no_menu_tabs = struct {
    count: usize = 0,
    active: usize = 0,
    pub fn at(_: @This(), _: usize) MenuTab {
        unreachable;
    }
}{};

/// Adapts catalog-backed tabs to the paper header without allocating.
pub fn composeCatalogHeader(
    alloc: Allocator,
    header: paper.FolioHeader,
    tabs: anytype,
    position: ?MenuPosition,
    width: u16,
) !std.ArrayList(u8) {
    var folio = header;
    var position_buf: [48]u8 = undefined;
    folio.meta = formatMenuPosition(&position_buf, position);
    if (folio.cramped or tabs.count == 0) return composeFolio(alloc, folio, width);

    const max_tabs = 24;
    const base = @min(tabs.active -| (max_tabs / 2), tabs.count -| max_tabs);
    const count = @min(tabs.count - base, max_tabs);
    const active = tabs.active - base;
    var labels: [max_tabs][]const u8 = undefined;
    var notes: [max_tabs][128]u8 = undefined;
    var cells: [max_tabs]usize = undefined;
    const gap = value_separator.len;
    for (0..count) |offset| {
        const tab = tabs.at(base + offset);
        labels[offset] = if (tab.note) |note|
            std.fmt.bufPrint(&notes[offset], "{s} {s}", .{ tab.label, note }) catch tab.label
        else
            tab.label;
        cells[offset] = gap + display_width.visibleWidth(labels[offset]);
    }

    const edge = @as(usize, width) -| @intFromBool(width > 1);
    const query_cells = if (folio.filter_query) |query| gap + 1 + display_width.visibleWidth(query) else 0;
    var room = edge -| folioInset(edge) -| display_width.visibleWidth(folio.title) -| query_cells;
    var used = cells[active] + 2;
    var start = active;
    var end = active + 1;
    const min_tabs = used + hiddenTabCells(base + start, base + end, tabs.count);
    const position_cells = if (folio.meta.?.len > 0) gap + display_width.visibleWidth(folio.meta.?) else 0;
    if (min_tabs + position_cells <= room)
        room -= position_cells
    else
        folio.meta = null;
    while (true) {
        var grew = false;
        if (end < count and used + cells[end] + hiddenTabCells(base + start, base + end + 1, tabs.count) <= room) {
            used += cells[end];
            end += 1;
            grew = true;
        }
        if (start > 0 and used + cells[start - 1] + hiddenTabCells(base + start - 1, base + end, tabs.count) <= room) {
            start -= 1;
            used += cells[start];
            grew = true;
        }
        if (!grew) break;
    }

    var displayed: [max_tabs + 2][]const u8 = undefined;
    const left_marker: usize = @intFromBool(base + start > 0 and used + gap + 1 <= room);
    const right_marker: usize = @intFromBool(base + end < tabs.count and used + (left_marker + 1) * (gap + 1) <= room);
    if (left_marker != 0) displayed[0] = "…";
    @memcpy(displayed[left_marker..][0 .. end - start], labels[start..end]);
    if (right_marker != 0) displayed[left_marker + end - start] = "…";
    folio.tabs = displayed[0 .. left_marker + end - start + right_marker];
    folio.active_tab = left_marker + active - start;
    return composeFolio(alloc, folio, width);
}

fn hiddenTabCells(start: usize, end: usize, count: usize) usize {
    return (@as(usize, @intFromBool(start > 0)) + @intFromBool(end < count)) * (value_separator.len + 1);
}

/// Formats a menu position, `start–end`, into `buf`.
pub fn formatMenuPosition(buf: []u8, position: ?MenuPosition) []const u8 {
    const value = position orelse return "";
    return std.fmt.bufPrint(buf, "{d}–{d}", .{ value.start + 1, value.end }) catch "";
}

pub const PickerRowPosition = struct {
    index: ?usize = null,
    scroll: ?MenuPosition = null,
};

fn reserveScroll(row: *paper.RowBuilder, position: ?MenuPosition, buf: []u8) []const u8 {
    const text = formatMenuPosition(buf, position);
    const cells = display_width.visibleWidth(text);
    if (cells == 0 or row.remaining() < cells + 8) return "";
    row.right_margin += cells + value_separator.len;
    return text;
}

fn writeScroll(row: *paper.RowBuilder, text: []const u8) !void {
    if (text.len == 0) return;
    row.right_margin -= display_width.visibleWidth(text) + value_separator.len;
    _ = try paper.KeyHintRail.writeRight(row, .{ .text = text });
}

pub fn activeListPickerReservedRows(terminal_rows: u16, input_extra: u16, banner_rows: u16) u16 {
    const fixed_rows: u16 = 5 +| input_extra +| banner_rows;
    const available_rows = terminal_rows -| fixed_rows;
    if (available_rows == 0) return 1;
    return @min(input_presentation.max_model_picker_rows, available_rows);
}

const PickerWindow = list_window.Window;
pub const SlashMenuLayout = struct {
    row_count: u16,
    selectable_rows: u16,
    show_header: bool,
    selected: usize,
    command_count: usize,
    result_count: usize,
    window: PickerWindow,
};

pub fn preparedSlashMenuLayout(
    prepared: *const PreparedSlashMenu,
    selection_index: usize,
    current_window_start: usize,
    terminal_rows: u16,
    input_extra: u16,
    banner_rows: u16,
) ?SlashMenuLayout {
    if (command_specs.argCompletionAnchor(prepared.prefix) != 0) return null;
    return slashMenuLayoutForCounts(
        prepared.commandCount(),
        prepared.resultCount(),
        selection_index,
        current_window_start,
        terminal_rows,
        input_extra,
        banner_rows,
    );
}

fn slashMenuLayoutForCounts(
    command_count: usize,
    result_count: usize,
    selection_index: usize,
    current_window_start: usize,
    terminal_rows: u16,
    input_extra: u16,
    banner_rows: u16,
) ?SlashMenuLayout {
    if (result_count == 0) return null;

    const row_budget = slashMenuRowBudget(terminal_rows, input_extra, banner_rows);
    const show_header = row_budget > 2;
    const header_rows: u16 = if (show_header) 2 else 0;
    // A short filtered result list does not keep empty rows inside the frame.
    const selectable_rows: u16 = @intCast(@min(@as(usize, row_budget - header_rows), result_count));
    const selected = selection_index % result_count;
    const window_start = list_window.updateEdgeStart(current_window_start, result_count, selected, selectable_rows);
    const window = list_window.edgeFromStart(result_count, window_start, selectable_rows);

    return .{
        .row_count = selectable_rows + header_rows,
        .selectable_rows = selectable_rows,
        .show_header = show_header,
        .selected = selected,
        .command_count = command_count,
        .result_count = result_count,
        .window = window,
    };
}

/// Most slash-menu rows (header included) the inline menu may take. Taller
/// terminals show more commands; short ones fall back to the shared budget.
const max_slash_menu_rows: u16 = 2 + 16;

fn slashMenuRowBudget(terminal_rows: u16, input_extra: u16, banner_rows: u16) u16 {
    return inlinePickerRowBudgetCapped(terminal_rows, input_extra, banner_rows, max_slash_menu_rows);
}

/// Selectable slash rows the footer can show at this height; navigation
/// scrolls against this so the selection never leaves the visible window.
pub fn slashMenuSelectableRows(terminal_rows: u16, input_extra: u16, banner_rows: u16) u16 {
    const row_budget = slashMenuRowBudget(terminal_rows, input_extra, banner_rows);
    return if (row_budget > 2) row_budget - 2 else row_budget;
}

pub fn inlinePickerRowBudget(terminal_rows: u16, input_extra: u16, banner_rows: u16) u16 {
    return inlinePickerRowBudgetCapped(
        terminal_rows,
        input_extra,
        banner_rows,
        input_presentation.max_model_picker_rows + 2,
    );
}

pub fn inlinePickerRowBudgetCapped(
    terminal_rows: u16,
    input_extra: u16,
    banner_rows: u16,
    max_picker_rows: u16,
) u16 {
    const fixed_rows: u16 = 5 +| input_extra +| banner_rows;
    const minimum_transcript_rows: u16 = 5;
    const available_picker_rows = (terminal_rows -| fixed_rows) -| minimum_transcript_rows;
    return @min(max_picker_rows, @max(available_picker_rows, 1));
}

pub fn composeAnchoredCallout(alloc: Allocator, start_col: u16, callout: paper.InlineCallout, width: u16) !std.ArrayList(u8) {
    if (start_col == 0 or start_col > width) return .empty;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = menuRow(&out.writer, width);
    try beginAnchoredRow(&row, start_col, .{});
    if (row.remaining() > paper.InlineCallout.glyph_cells)
        try callout.writeInline(&row)
    else
        try row.appendEllipsized(if (callout.tone == .err) .err else .secondary, callout.text, row.remaining());
    return out.toArrayList();
}

fn beginAnchoredRow(row: *paper.RowBuilder, start_col: u16, choice: paper.SelectionRow) !void {
    const label_col = @min(@as(usize, start_col -| 1), row.edge() -| 1);
    if (row.remaining() <= selection_slot_width + 1) return row.padToColumn(label_col);
    try row.padToColumn(label_col -| selection_slot_width);
    try choice.writeLead(row);
}

pub noinline fn composePickerOptionRowAnnotated(
    alloc: Allocator,
    start_col: u16,
    item: []const u8,
    annotation: []const u8,
    selected: bool,
    tint: selection_motion.Tint,
    width: u16,
    position: PickerRowPosition,
) !std.ArrayList(u8) {
    if (start_col == 0 or start_col > width) return .empty;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = menuRow(&out.writer, width);
    const choice: paper.SelectionRow = .{ .selected = selected, .tint = tint, .row_index = position.index };
    try beginAnchoredRow(&row, start_col, choice);
    var scroll_buf: [48]u8 = undefined;
    const scroll = reserveScroll(&row, position.scroll, &scroll_buf);
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    const base_style = choice.labelStyle(&style_buf);
    const annotation_width = display_width.visibleWidth(annotation);
    if (annotation_width > 0 and display_width.visibleWidth(item) + value_separator.len + annotation_width <= row.remaining()) {
        try row.appendRawStyle(base_style, item);
        try row.inset(value_separator.len);
        try (paper.InlineBadge{ .kind = .tag, .text = annotation }).write(&row);
    } else {
        try row.appendEllipsizedRaw(base_style, item, row.remaining());
    }
    try writeScroll(&row, scroll);
    return out.toArrayList();
}

pub fn composeFilePickerOptionRow(
    alloc: Allocator,
    start_col: u16,
    item: file_index.SearchResult,
    selected: bool,
    tint: selection_motion.Tint,
    width: u16,
    position: PickerRowPosition,
) !std.ArrayList(u8) {
    if (start_col == 0 or start_col > width) return .empty;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = menuRow(&out.writer, width);
    const choice: paper.SelectionRow = .{ .selected = selected, .tint = tint, .row_index = position.index };
    try beginAnchoredRow(&row, start_col, choice);
    var scroll_buf: [48]u8 = undefined;
    const scroll = reserveScroll(&row, position.scroll, &scroll_buf);
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    try appendFilePickerLabel(&row, item, row.remaining(), choice.labelStyle(&style_buf));
    try writeScroll(&row, scroll);
    return out.toArrayList();
}

pub fn composePickerStatusRow(
    alloc: Allocator,
    kind: input_presentation.PickerKind,
    model_stage: picker_state.ModelPickerStage,
    loading: bool,
    failed: bool,
    start_col: u16,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const label = switch (kind) {
        .model_stage => switch (model_stage) {
            .model => if (loading)
                footer_text.text(locale, .loading_models)
            else if (failed)
                footer_text.text(locale, .unable_to_load_models)
            else
                footer_text.text(locale, .no_matching_models),
            .effort => footer_text.text(locale, .no_matching_effort),
            .fast => footer_text.text(locale, .no_matching_mode),
        },
        .provider_stage => footer_text.text(locale, .no_matching_providers),
        .models => footer_text.text(locale, .no_models_available),
        .file => if (loading)
            footer_text.text(locale, .indexing_files)
        else if (failed)
            footer_text.text(locale, .unable_to_index_files)
        else
            footer_text.text(locale, .no_matching_files),
        .slash => unreachable,
        .skills => footer_text.text(locale, .no_matching_skills),
        .help => footer_text.text(locale, .no_matching_commands),
        .settings => footer_text.text(locale, .no_matching_settings),
        .sessions, .retro => footer_text.text(locale, .no_matching_sessions),
        .session_navigation => footer_text.text(locale, .no_matching_conversation_entries),
        .mcp => footer_text.text(locale, .no_mcp_items_available),
    };

    return composeAnchoredCallout(alloc, start_col, .{ .text = label, .tone = if (failed) .err else .info }, width);
}

fn appendFilePickerLabel(
    row: *paper.RowBuilder,
    item: file_index.SearchResult,
    width: usize,
    base_style: []const u8,
) !void {
    const path = item.path;
    const slash_width: usize = @intFromBool(item.kind == .directory);
    if (display_width.visibleWidth(path) + slash_width <= width) {
        try appendStyledPathRange(row, item, 0, path.len, base_style);
        if (item.kind == .directory) try row.appendRawStyle(base_style, "/");
        return;
    }

    const basename = std.fs.path.basename(path);
    const basename_start = @intFromPtr(basename.ptr) - @intFromPtr(path.ptr);
    const dirname = std.fs.path.dirname(path) orelse {
        try appendBasenameProjection(row, item, basename_start, width, base_style);
        return;
    };
    const separator = "/";
    const separator_width = display_width.visibleWidth(separator);
    const minimum_segmented_width = 8;
    if (width < minimum_segmented_width) {
        try appendBasenameProjection(row, item, basename_start, width, base_style);
        return;
    }

    const directory_budget = @min(display_width.visibleWidth(dirname), @min(@max(width / 3, 3), 12));
    const basename_budget = width - directory_budget - separator_width - slash_width;

    try appendStyledEllipsizedRange(row, item, 0, dirname.len, directory_budget, .middle, base_style);
    try row.appendRawStyle(base_style, separator);
    try appendStyledEllipsizedRange(row, item, basename_start, path.len, basename_budget, .prefix_biased, base_style);
    if (item.kind == .directory) try row.appendRawStyle(base_style, "/");
}

const FileEllipsisPlacement = enum { middle, prefix_biased };

fn appendBasenameProjection(
    row: *paper.RowBuilder,
    item: file_index.SearchResult,
    basename_start: usize,
    width: usize,
    base_style: []const u8,
) !void {
    if (item.kind == .directory) {
        if (width == 0) return;
        if (width > 1) {
            try appendStyledEllipsizedRange(row, item, basename_start, item.path.len, width - 1, .prefix_biased, base_style);
        }
        try row.appendRawStyle(base_style, "/");
        return;
    }
    try appendStyledEllipsizedRange(row, item, basename_start, item.path.len, width, .prefix_biased, base_style);
}

fn appendStyledEllipsizedRange(
    row: *paper.RowBuilder,
    item: file_index.SearchResult,
    source_start: usize,
    source_end: usize,
    width: usize,
    placement: FileEllipsisPlacement,
    base_style: []const u8,
) !void {
    if (width == 0 or source_start >= source_end) return;
    const source = item.path[source_start..source_end];
    if (display_width.visibleWidth(source) <= width) {
        try appendStyledPathRange(row, item, source_start, source_end, base_style);
        return;
    }
    if (width == 1) {
        try row.appendRawStyle(base_style, "…");
        return;
    }

    const content_width = width - 1;
    const prefix_width, const suffix_width = switch (placement) {
        .middle => .{ (content_width + 1) / 2, content_width / 2 },
        .prefix_biased => .{ content_width - content_width / 4, content_width / 4 },
    };
    const prefix = display_width.prefixByWidth(source, prefix_width);
    const suffix = displaySafeSuffixByWidth(source, suffix_width);
    try appendStyledPathRange(row, item, source_start, source_start + prefix.len, base_style);
    try row.appendRawStyle(base_style, "…");
    try appendStyledPathRange(row, item, source_end - suffix.len, source_end, base_style);
}

fn displaySafeSuffixByWidth(source: []const u8, width: usize) []const u8 {
    const suffix = display_width.suffixByWidth(source, width);
    if (suffix.len == 0 or suffix.len == source.len) return suffix;

    var start: usize = 0;
    while (start < suffix.len) {
        const unit = display_width.displayUnitAt(suffix, start);
        if (unit.cell_width != 0) break;
        start += unit.byte_len;
    }
    return suffix[start..];
}

fn appendStyledPathRange(
    row: *paper.RowBuilder,
    item: file_index.SearchResult,
    source_start: usize,
    source_end: usize,
    base_style: []const u8,
) !void {
    var cursor = source_start;
    for (item.matched_spans) |span| {
        const match_start: usize = span.byte_start;
        const match_end: usize = span.byte_end;
        if (match_end <= source_start) continue;
        if (match_start >= source_end) break;

        const visible_start = @max(match_start, source_start);
        const visible_end = @min(match_end, source_end);
        if (cursor < visible_start) try row.appendRawStyle(base_style, item.path[cursor..visible_start]);
        var bold_buf: [selection_motion.Tint.buf_len + paper.bold_style.len]u8 = undefined;
        const bold = std.fmt.bufPrint(&bold_buf, "{s}{s}", .{ base_style, paper.bold_style }) catch paper.bold_style;
        try row.appendRawStyle(bold, item.path[visible_start..visible_end]);
        cursor = visible_end;
    }
    if (cursor < source_end) try row.appendRawStyle(base_style, item.path[cursor..source_end]);
}

const MixedSlashCompletionEntry = union(enum) {
    command: usize,
    skill: skill_runtime.Skill,
};

const PreparedSlashMenuEntry = union(enum) {
    command: usize,
    skill: *const skill_runtime.Skill,
};

pub const PreparedSlashMenu = struct {
    registry: command_specs.SlashRegistry = .{},
    prefix: []const u8 = "",
    command_count: usize = 0,
    skill_matches: std.ArrayList(*const skill_runtime.Skill) = .empty,

    pub fn deinit(self: *PreparedSlashMenu, alloc: Allocator) void {
        self.skill_matches.deinit(alloc);
        self.* = .{};
    }

    fn commandCount(self: *const PreparedSlashMenu) usize {
        return self.command_count;
    }

    pub fn resultCount(self: *const PreparedSlashMenu) usize {
        return self.command_count + self.skill_matches.items.len;
    }

    fn entryAt(self: *const PreparedSlashMenu, index: usize) ?PreparedSlashMenuEntry {
        if (index < self.command_count) return .{ .command = index };
        const skill_index = index - self.command_count;
        if (skill_index >= self.skill_matches.items.len) return null;
        return .{ .skill = self.skill_matches.items[skill_index] };
    }
};

pub fn prepareSlashMenu(
    alloc: Allocator,
    registry: command_specs.SlashRegistry,
    prefix: []const u8,
    skills: []const skill_runtime.Skill,
) !PreparedSlashMenu {
    var prepared = PreparedSlashMenu{
        .registry = registry,
        .prefix = prefix,
        .command_count = command_specs.slashCompletionCount(registry, prefix),
    };
    errdefer prepared.deinit(alloc);

    if (command_specs.argCompletionAnchor(prefix) != 0 or
        prefix.len == 0 or prefix[0] != '/' or skills.len == 0)
    {
        return prepared;
    }

    try prepared.skill_matches.resize(alloc, skills.len);
    const written = skill_runtime.fillSkillMenuRangeAtQuery(
        skills,
        .all,
        prefix[1..],
        0,
        prepared.skill_matches.items,
    );
    prepared.skill_matches.shrinkRetainingCapacity(written);
    return prepared;
}

pub fn mixedSlashCompletionCount(registry: command_specs.SlashRegistry, prefix: []const u8, skills: []const skill_runtime.Skill) usize {
    const command_count = command_specs.slashCompletionCount(registry, prefix);
    if (command_specs.argCompletionAnchor(prefix) != 0) return command_count;
    if (prefix.len == 0 or prefix[0] != '/') return command_count;
    return command_count + skill_runtime.skillMenuFilterQueryCount(skills, .all, prefix[1..]);
}

pub fn mixedSlashCompletionIsSkill(registry: command_specs.SlashRegistry, prefix: []const u8, skills: []const skill_runtime.Skill, n: usize) bool {
    return switch (mixedSlashCompletionEntry(registry, prefix, skills, n) orelse return false) {
        .command => false,
        .skill => true,
    };
}

pub fn nthMixedSlashCompletionSkill(registry: command_specs.SlashRegistry, prefix: []const u8, skills: []const skill_runtime.Skill, n: usize) ?skill_runtime.Skill {
    return switch (mixedSlashCompletionEntry(registry, prefix, skills, n) orelse return null) {
        .command => null,
        .skill => |skill| skill,
    };
}

pub fn nthMixedSlashCompletionText(registry: command_specs.SlashRegistry, prefix: []const u8, skills: []const skill_runtime.Skill, n: usize) ?[]const u8 {
    return switch (mixedSlashCompletionEntry(registry, prefix, skills, n) orelse return null) {
        .command => |match_idx| command_specs.nthSlashCompletion(registry, prefix, match_idx),
        .skill => |skill| skill.name,
    };
}

pub fn mixedSlashCompletionCommandColumnWidth(
    registry: command_specs.SlashRegistry,
    prefix: []const u8,
    skills: []const skill_runtime.Skill,
    window: PickerWindow,
) usize {
    var width: usize = 0;
    var match_idx = window.start;
    while (match_idx < window.end) : (match_idx += 1) {
        const label = mixedSlashCompletionLabel(registry, prefix, skills, match_idx) orelse continue;
        width = @max(width, display_width.visibleWidth(label));
    }
    return width + 2;
}

fn mixedSlashCompletionEntry(registry: command_specs.SlashRegistry, prefix: []const u8, skills: []const skill_runtime.Skill, n: usize) ?MixedSlashCompletionEntry {
    const command_count = command_specs.slashCompletionCount(registry, prefix);
    if (n < command_count) return .{ .command = n };
    if (command_specs.argCompletionAnchor(prefix) != 0) return null;
    if (prefix.len == 0 or prefix[0] != '/') return null;
    const skill = skill_runtime.skillMenuSkillAtQuery(skills, .all, prefix[1..], n - command_count) orelse return null;
    return .{ .skill = skill };
}

fn mixedSlashCompletionLabel(registry: command_specs.SlashRegistry, prefix: []const u8, skills: []const skill_runtime.Skill, n: usize) ?[]const u8 {
    return switch (mixedSlashCompletionEntry(registry, prefix, skills, n) orelse return null) {
        .command => |match_idx| command_specs.nthSlashCompletionLabel(registry, prefix, match_idx),
        .skill => |skill| skill.name,
    };
}

pub fn composeSlashMenuHeaderRow(
    alloc: Allocator,
    prefix: []const u8,
    layout: SlashMenuLayout,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var title_buf: [64]u8 = undefined;
    const title = if (layout.command_count == layout.result_count)
        try footer_text.bufPrint(&title_buf, locale, .commands_d, .{layout.result_count})
    else
        try footer_text.bufPrint(&title_buf, locale, .results_d, .{layout.result_count});
    const query = std.mem.trimStart(u8, prefix, "/");
    const position = menuPosition(layout.window.start, layout.window.end - layout.window.start, layout.result_count);
    return composeCatalogHeader(alloc, .{
        .title = title,
        .filter_query = if (query.len > 0) query else null,
        .badge = if (query.len == 0) .{ .kind = .tag, .text = footer_text.text(locale, .type_to_filter) } else null,
    }, no_menu_tabs, position, width);
}

const SlashMenuRowContent = struct {
    label: []const u8,
    description: []const u8,
    metadata: []const u8,
};

const SlashMenuColumnWidths = struct {
    label: usize,
    description: usize,
    metadata: usize,
};

fn slashMenuRowContent(
    registry: command_specs.SlashRegistry,
    prefix: []const u8,
    skills: []const skill_runtime.Skill,
    match_idx: usize,
    locale: i18n.Locale,
) ?SlashMenuRowContent {
    return switch (mixedSlashCompletionEntry(registry, prefix, skills, match_idx) orelse return null) {
        .command => |command_idx| .{
            .label = command_specs.nthSlashCompletionLabel(registry, prefix, command_idx) orelse return null,
            .description = command_specs.nthSlashCompletionDescription(registry, prefix, command_idx, locale) orelse "",
            .metadata = if (command_specs.nthSlashCompletionCategory(registry, prefix, command_idx)) |category| category.label_text(locale) else "",
        },
        .skill => |skill| .{
            .label = skill.name,
            .description = skill.description,
            .metadata = skillSourceLabel(skill.source, locale),
        },
    };
}

fn preparedSlashMenuRowContent(
    prepared: *const PreparedSlashMenu,
    match_idx: usize,
    locale: i18n.Locale,
) ?SlashMenuRowContent {
    return switch (prepared.entryAt(match_idx) orelse return null) {
        .command => |command_idx| .{
            .label = command_specs.nthSlashCompletionLabel(prepared.registry, prepared.prefix, command_idx) orelse return null,
            .description = command_specs.nthSlashCompletionDescription(prepared.registry, prepared.prefix, command_idx, locale) orelse "",
            .metadata = if (command_specs.nthSlashCompletionCategory(prepared.registry, prepared.prefix, command_idx)) |category| category.label_text(locale) else "",
        },
        .skill => |skill| .{
            .label = skill.name,
            .description = skill.description,
            .metadata = skillSourceLabel(skill.source, locale),
        },
    };
}

pub fn mixedSlashMenuColumnWidths(
    registry: command_specs.SlashRegistry,
    prefix: []const u8,
    skills: []const skill_runtime.Skill,
    window: PickerWindow,
    locale: i18n.Locale,
) SlashMenuColumnWidths {
    var widths: SlashMenuColumnWidths = .{ .label = 0, .description = 0, .metadata = 0 };
    var match_idx = window.start;
    while (match_idx < window.end) : (match_idx += 1) {
        const content = slashMenuRowContent(registry, prefix, skills, match_idx, locale) orelse continue;
        widths.label = @max(widths.label, display_width.visibleWidth(content.label));
        widths.description = @max(widths.description, display_width.visibleWidth(content.description));
        widths.metadata = @max(widths.metadata, display_width.visibleWidth(content.metadata));
    }
    return widths;
}

pub fn preparedSlashMenuColumnWidths(
    prepared: *const PreparedSlashMenu,
    window: PickerWindow,
    locale: i18n.Locale,
) SlashMenuColumnWidths {
    var widths: SlashMenuColumnWidths = .{ .label = 0, .description = 0, .metadata = 0 };
    var match_idx = window.start;
    while (match_idx < window.end) : (match_idx += 1) {
        const content = preparedSlashMenuRowContent(prepared, match_idx, locale) orelse continue;
        widths.label = @max(widths.label, display_width.visibleWidth(content.label));
        widths.description = @max(widths.description, display_width.visibleWidth(content.description));
        widths.metadata = @max(widths.metadata, display_width.visibleWidth(content.metadata));
    }
    return widths;
}

pub noinline fn composeSlashMenuOptionRow(
    alloc: Allocator,
    registry: command_specs.SlashRegistry,
    prefix: []const u8,
    skills: []const skill_runtime.Skill,
    match_idx: usize,
    selected: bool,
    tint: selection_motion.Tint,
    column_widths: SlashMenuColumnWidths,
    width: u16,
    locale: i18n.Locale,
    position: ?MenuPosition,
) !std.ArrayList(u8) {
    const content = slashMenuRowContent(registry, prefix, skills, match_idx, locale) orelse return .empty;
    return composeSlashMenuRow(alloc, content, match_idx, selected, tint, column_widths, width, position);
}

pub noinline fn composePreparedSlashMenuOptionRow(
    alloc: Allocator,
    prepared: *const PreparedSlashMenu,
    match_idx: usize,
    selected: bool,
    tint: selection_motion.Tint,
    column_widths: SlashMenuColumnWidths,
    width: u16,
    locale: i18n.Locale,
    position: ?MenuPosition,
) !std.ArrayList(u8) {
    const content = preparedSlashMenuRowContent(prepared, match_idx, locale) orelse return .empty;
    return composeSlashMenuRow(alloc, content, match_idx, selected, tint, column_widths, width, position);
}

fn composeSlashMenuRow(
    alloc: Allocator,
    content: SlashMenuRowContent,
    match_idx: usize,
    selected: bool,
    tint: selection_motion.Tint,
    column_widths: SlashMenuColumnWidths,
    width: u16,
    position: ?MenuPosition,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = menuRow(&out.writer, width);
    const choice: paper.SelectionRow = .{ .selected = selected, .tint = tint, .row_index = match_idx };
    if (row.remaining() > selection_slot_width) try choice.writeLead(&row);
    var scroll_buf: [48]u8 = undefined;
    const scroll = reserveScroll(&row, position, &scroll_buf);
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    const description_start = row.column + column_widths.label + inline_picker_column_gap_width;
    try row.appendEllipsizedRaw(choice.labelStyle(&style_buf), content.label, row.remaining());

    const available = row.edge() -| description_start;
    const columns = descriptionColumns(available, column_widths.description, column_widths.metadata);
    if (content.description.len > 0 and available > 0) {
        try row.padToColumn(description_start);
        try row.appendEllipsized(.muted, content.description, columns.description);
    }
    if (columns.show_metadata and content.metadata.len > 0) {
        try row.padToColumn(description_start + columns.description + inline_picker_column_gap_width);
        try (paper.InlineBadge{ .kind = .tag, .text = content.metadata }).write(&row);
    }
    try writeScroll(&row, scroll);
    return out.toArrayList();
}

pub const DescriptionColumns = struct {
    description: usize,
    show_metadata: bool,
};

/// Shared rule for `name  description  metadata` rows, applied to the whole
/// visible window so the metadata column is one column or absent. Metadata
/// shows only when every description in the window fits beside it; it
/// drops whole before any description is cut, and only a description wider
/// than the row then ends in `…`.
pub fn descriptionColumns(available: usize, widest_description: usize, metadata_width: usize) DescriptionColumns {
    if (metadata_width > 0 and widest_description + inline_picker_column_gap_width + metadata_width <= available) {
        return .{ .description = widest_description, .show_metadata = true };
    }
    return .{ .description = available, .show_metadata = false };
}

/// One argument or skill completion anchored under the completed token.
fn composeAnchoredCompletionRow(
    alloc: Allocator,
    content: SlashMenuRowContent,
    choice: paper.SelectionRow,
    start_col: u16,
    command_width: usize,
    width: u16,
    position: ?MenuPosition,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = menuRow(&out.writer, width);
    try beginAnchoredRow(&row, start_col, choice);
    var scroll_buf: [48]u8 = undefined;
    const scroll = reserveScroll(&row, position, &scroll_buf);
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    const description_col = row.column + command_width;
    try row.appendEllipsizedRaw(choice.labelStyle(&style_buf), content.label, row.remaining());
    if (content.description.len > 0 and description_col < row.edge()) {
        try row.padToColumn(description_col);
        try row.appendEllipsized(.muted, content.description, row.remaining());
    }
    try writeScroll(&row, scroll);
    return out.toArrayList();
}

pub fn composeMixedSlashCompletionOptionRow(
    alloc: Allocator,
    registry: command_specs.SlashRegistry,
    prefix: []const u8,
    skills: []const skill_runtime.Skill,
    match_idx: usize,
    selected: bool,
    tint: selection_motion.Tint,
    start_col: u16,
    command_width: usize,
    width: u16,
    locale: i18n.Locale,
    scroll: ?MenuPosition,
) !std.ArrayList(u8) {
    const entry = mixedSlashCompletionEntry(registry, prefix, skills, match_idx) orelse return .empty;
    const content: SlashMenuRowContent = switch (entry) {
        .command => |index| .{
            .label = command_specs.nthSlashCompletionLabel(registry, prefix, index) orelse return .empty,
            .description = command_specs.nthSlashCompletionDescription(registry, prefix, index, locale) orelse "",
            .metadata = "",
        },
        .skill => |skill| .{ .label = skill.name, .description = skillSourceLabel(skill.source, locale), .metadata = "" },
    };
    return composeAnchoredCompletionRow(alloc, content, .{ .selected = selected, .tint = tint, .row_index = match_idx }, start_col, command_width, width, scroll);
}

const picker_test_slash_specs = [_]command_specs.SlashSpec{
    .{ .kind = .help, .command = "/help", .help_entry = "/help", .completion_description = "show available slash commands", .presentation_category = .general },
    .{ .kind = .new_session, .command = "/new", .help_entry = "/new", .completion_description = "start a fresh session", .presentation_category = .general },
    .{ .kind = .model, .command = "/model", .help_entry = "/model <id-or-query>", .completion_description = "choose what model and reasoning effort to use", .presentation_category = .model, .has_args = true },
    .{ .kind = .mcp, .command = "/mcp", .help_entry = "/mcp [list|resource|prompt|add|remove]", .completion_description = "manage MCP servers, resources, and prompts", .presentation_category = .extensions, .has_args = true },
    .{ .kind = .permissions, .command = "/permissions", .help_entry = "/permissions [ask|auto|remember|revoke|full-access|reset]", .completion_description = "choose permission behavior", .presentation_category = .security, .has_args = true },
    .{ .kind = .usage, .command = "/usage", .aliases = &.{"/cost"}, .help_entry = "/usage (/cost)", .completion_description = "show usage", .presentation_category = .account },
    .{ .kind = .settings, .command = "/settings", .help_entry = "/settings", .completion_description = "configure reirin", .presentation_category = .general },
};
const picker_test_slash_registry = command_specs.SlashRegistry{ .commands = picker_test_slash_specs[0..] };

fn testSlashLayout(prefix: []const u8, selection: usize, terminal_rows: u16) !?SlashMenuLayout {
    var prepared = try prepareSlashMenu(std.testing.allocator, picker_test_slash_registry, prefix, &.{});
    defer prepared.deinit(std.testing.allocator);
    return preparedSlashMenuLayout(&prepared, selection, 0, terminal_rows, 0, 0);
}

test "slash menu layout sizes to terminal and results, keeps the selection visible, and excludes arguments" {
    // 24 rows leave room for all seven commands, so nothing scrolls.
    const roomy = (try testSlashLayout("/", 0, 24)).?;
    try std.testing.expect(roomy.show_header);
    try std.testing.expectEqual(@as(u16, 9), roomy.row_count);
    try std.testing.expectEqual(@as(u16, 7), roomy.selectable_rows);
    try std.testing.expectEqual(@as(usize, 0), roomy.window.start);
    try std.testing.expectEqual(@as(usize, 7), roomy.window.end);

    // A 40-row terminal shows 16 of a long command list, not a fixed six.
    const tall = slashMenuLayoutForCounts(33, 33, 0, 0, 40, 0, 0).?;
    try std.testing.expectEqual(@as(u16, 16), tall.selectable_rows);
    try std.testing.expectEqual(@as(u16, 16), slashMenuSelectableRows(40, 0, 0));
    try std.testing.expectEqual(@as(usize, 16), tall.window.end);

    // A single filtered match keeps no blank rows inside the frame.
    const filtered = (try testSlashLayout("/mo", 0, 40)).?;
    try std.testing.expectEqual(@as(u16, 1), filtered.selectable_rows);
    try std.testing.expectEqual(@as(u16, 3), filtered.row_count);

    const scrolled = (try testSlashLayout("/", 6, 16)).?;
    try std.testing.expectEqual(@as(usize, 3), scrolled.window.start);
    try std.testing.expectEqual(@as(usize, 7), scrolled.window.end);

    const compact = (try testSlashLayout("/", 5, 16)).?;
    try std.testing.expect(compact.show_header);
    try std.testing.expectEqual(@as(u16, 6), compact.row_count);
    try std.testing.expectEqual(@as(u16, 4), compact.selectable_rows);
    try std.testing.expectEqual(@as(usize, 2), compact.window.start);
    try std.testing.expectEqual(@as(usize, 6), compact.window.end);

    const short = (try testSlashLayout("/", 4, 6)).?;
    try std.testing.expect(!short.show_header);
    try std.testing.expectEqual(@as(u16, 1), short.row_count);
    try std.testing.expectEqual(@as(u16, 1), short.selectable_rows);
    try std.testing.expectEqual(@as(usize, 4), short.window.start);
    try std.testing.expectEqual(@as(usize, 5), short.window.end);
    try std.testing.expect((try testSlashLayout("/permissions ", 0, 24)) == null);
}

test "mixed slash completion ranks substring commands before skill metadata" {
    const specs = [_]command_specs.SlashSpec{
        .{ .kind = .rename_session, .command = "/rename", .help_entry = "/rename <title>", .completion_description = "rename session", .presentation_category = .session },
    };
    const registry = command_specs.SlashRegistry{ .commands = specs[0..] };
    const skills = [_]skill_runtime.Skill{.{
        .name = "workflow-helper",
        .description = "manage named workflows",
        .path = "/tmp/.codex/skills/workflow-helper",
        .source = .global_codex,
    }};

    try std.testing.expectEqual(@as(usize, 2), mixedSlashCompletionCount(registry, "/name", &skills));
    try std.testing.expectEqualStrings("/rename", nthMixedSlashCompletionText(registry, "/name", &skills, 0).?);
    try std.testing.expect(nthMixedSlashCompletionSkill(registry, "/name", &skills, 0) == null);
    try std.testing.expectEqualStrings(
        "workflow-helper",
        nthMixedSlashCompletionSkill(registry, "/name", &skills, 1).?.name,
    );
}

test "mixed slash completion keeps skills out of argument completions" {
    const skills = [_]skill_runtime.Skill{.{
        .name = "permissions-helper",
        .description = "permissions help",
        .path = "/tmp/.codex/skills/permissions-helper",
        .source = .global_codex,
    }};

    const command_count = command_specs.slashCompletionCount(picker_test_slash_registry, "/permissions ");
    try std.testing.expect(command_count > 0);
    try std.testing.expectEqual(command_count, mixedSlashCompletionCount(picker_test_slash_registry, "/permissions ", &skills));
    try std.testing.expect(!mixedSlashCompletionIsSkill(picker_test_slash_registry, "/permissions ", &skills, command_count));
    try std.testing.expect(nthMixedSlashCompletionSkill(picker_test_slash_registry, "/permissions ", &skills, command_count) == null);
    try std.testing.expectEqualStrings("/permissions ask", nthMixedSlashCompletionText(picker_test_slash_registry, "/permissions ", &skills, 0).?);
}

test "file picker rows retain directory identity for duplicate basenames when narrow" {
    const alloc = std.testing.allocator;
    const basename = "shared-component-id-with-a-very-long-name.zig";

    var first_out: std.Io.Writer.Allocating = .init(alloc);
    defer first_out.deinit();
    var first = menuRow(&first_out.writer, 39);
    try appendFilePickerLabel(&first, .{ .path = "first-distinguishing-parent-with-long-name/" ++ basename, .kind = .file, .matched_spans = &.{} }, 38, "");

    var second_out: std.Io.Writer.Allocating = .init(alloc);
    defer second_out.deinit();
    var second = menuRow(&second_out.writer, 39);
    try appendFilePickerLabel(&second, .{ .path = "second-distinguishing-parent-with-long-name/" ++ basename, .kind = .file, .matched_spans = &.{} }, 38, "");

    try std.testing.expectEqualStrings("first-…-name/shared-component-i…me.zig", first_out.written());
    try std.testing.expectEqualStrings("second…-name/shared-component-i…me.zig", second_out.written());
}

test "file picker tiny widths keep basename context and directory kind" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = menuRow(&out.writer, 5);
    try appendFilePickerLabel(&row, .{ .path = "first-distinguishing-parent/shared-component.zig", .kind = .file, .matched_spans = &.{} }, 4, "");
    try std.testing.expectEqualStrings("sha…", out.written());

    var directory = try composeFilePickerOptionRow(alloc, 1, .{
        .path = "deeply/nested",
        .kind = .directory,
        .matched_spans = &.{},
    }, false, .{}, 1, .{});
    defer directory.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), display_width.visibleWidthIgnoringAnsi(directory.items));
    try std.testing.expect(std.mem.find(u8, directory.items, "/") != null);
}

fn expectOrderedSubstrings(haystack: []const u8, needles: []const []const u8) !void {
    var offset: usize = 0;
    for (needles) |needle| {
        const relative = std.mem.find(u8, haystack[offset..], needle) orelse return error.TestUnexpectedResult;
        offset += relative + needle.len;
    }
}

test "typed file picker clipping maps spans to retained source segments" {
    const alloc = std.testing.allocator;
    const path = "first-distinguishing-parent/target-component-with-long-name.zig";
    const target_start = std.mem.find(u8, path, "target").?;
    const parent_span = [_]file_index.MatchSpan{.{ .byte_start = 0, .byte_end = 1 }};
    const basename_span = [_]file_index.MatchSpan{.{
        .byte_start = @intCast(target_start),
        .byte_end = @intCast(target_start + 1),
    }};

    var parent = try composeFilePickerOptionRow(alloc, 1, .{
        .path = path,
        .kind = .file,
        .matched_spans = &parent_span,
    }, false, .{}, 38, .{});
    defer parent.deinit(alloc);
    try expectOrderedSubstrings(parent.items, &.{ paper.bold_style, "f" });
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(parent.items) <= 38);

    var basename = try composeFilePickerOptionRow(alloc, 1, .{
        .path = path,
        .kind = .file,
        .matched_spans = &basename_span,
    }, false, .{}, 38, .{});
    defer basename.deinit(alloc);
    try expectOrderedSubstrings(basename.items, &.{ paper.bold_style, "t" });
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(basename.items) <= 38);
}

test "typed file picker highlighting preserves Unicode display clusters" {
    const alloc = std.testing.allocator;
    const path = "docs/Cafe\u{0301}.txt";
    const cluster_start = std.mem.find(u8, path, "e").?;
    const spans = [_]file_index.MatchSpan{.{
        .byte_start = @intCast(cluster_start),
        .byte_end = @intCast(cluster_start + "e\u{0301}".len),
    }};
    var row = try composeFilePickerOptionRow(alloc, 1, .{
        .path = path,
        .kind = .file,
        .matched_spans = &spans,
    }, false, .{}, 40, .{});
    defer row.deinit(alloc);

    try expectOrderedSubstrings(row.items, &.{ paper.bold_style, "e\u{0301}", paper.reset_style, shared_theme.roleStyle(.secondary) });
    try std.testing.expect(std.unicode.utf8ValidateSlice(row.items));
    try std.testing.expectEqual(selection_slot_width + display_width.visibleWidth(path), display_width.visibleWidthIgnoringAnsi(row.items));
}

test "typed file picker basename clipping does not detach combining continuations" {
    const alloc = std.testing.allocator;

    var clipped: std.Io.Writer.Allocating = .init(alloc);
    defer clipped.deinit();
    var clipped_row = menuRow(&clipped.writer, 7);
    try appendFilePickerLabel(&clipped_row, .{ .path = "zzabcd\u{0301}e", .kind = .file, .matched_spans = &.{} }, 6, "");

    try std.testing.expectEqualStrings("zzab…e", clipped.written());
    try std.testing.expect(std.mem.find(u8, clipped.written(), "…\u{0301}") == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(clipped.written()));
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(clipped.written()) <= 6);

    const highlighted_path = "xlongabcd\u{0301}e";
    const cluster_start = std.mem.find(u8, highlighted_path, "d").?;
    const spans = [_]file_index.MatchSpan{.{
        .byte_start = @intCast(cluster_start),
        .byte_end = @intCast(cluster_start + "d\u{0301}".len),
    }};
    var highlighted: std.Io.Writer.Allocating = .init(alloc);
    defer highlighted.deinit();
    var highlighted_row = menuRow(&highlighted.writer, 10);
    try appendFilePickerLabel(&highlighted_row, .{ .path = highlighted_path, .kind = .file, .matched_spans = &spans }, 9, shared_theme.roleStyle(.muted));

    try expectOrderedSubstrings(highlighted.written(), &.{
        "xlonga",
        "…",
        paper.bold_style,
        "d\u{0301}",
        paper.reset_style,
        shared_theme.roleStyle(.muted),
        "e",
    });
    try std.testing.expect(std.unicode.utf8ValidateSlice(highlighted.written()));
    try std.testing.expectEqual(@as(usize, 9), display_width.visibleWidthIgnoringAnsi(highlighted.written()));
}

test "typed file picker parent directory clipping does not detach combining continuations" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = menuRow(&out.writer, 9);
    try appendFilePickerLabel(&row, .{ .path = "abcd\u{0301}e/target", .kind = .directory, .matched_spans = &.{} }, 8, "");

    try std.testing.expectEqualStrings("a…e/ta…/", out.written());
    try std.testing.expect(std.mem.find(u8, out.written(), "…\u{0301}") == null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.written()));
    try std.testing.expectEqual(@as(usize, 8), display_width.visibleWidthIgnoringAnsi(out.written()));
}

test "i18n slash picker descriptions and categories preserve display columns" {
    const registry = command_specs.testSlashRegistry();
    const help = registry.lookup("/help").?;
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        const window: PickerWindow = .{ .start = 0, .end = 1 };
        const widths = mixedSlashMenuColumnWidths(registry, "/he", &.{}, window, locale);
        var row = try composeSlashMenuOptionRow(std.testing.allocator, registry, "/he", &.{}, 0, true, .{}, widths, 100, locale, null);
        defer row.deinit(std.testing.allocator);
        const description_offset = std.mem.find(u8, row.items, help.description_text(locale).?) orelse return error.TestExpectedDescription;
        try std.testing.expectEqual(selection_slot_width + widths.label + inline_picker_column_gap_width, display_width.visibleWidthIgnoringAnsi(row.items[0..description_offset]));
        try std.testing.expect(std.mem.find(u8, row.items, help.presentation_category.?.label_text(locale)) != null);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 100);
        var prepared = try prepareSlashMenu(std.testing.allocator, registry, "/he", &.{});
        defer prepared.deinit(std.testing.allocator);
        const prepared_widths = preparedSlashMenuColumnWidths(&prepared, window, locale);
        var prepared_row = try composePreparedSlashMenuOptionRow(std.testing.allocator, &prepared, 0, true, .{}, prepared_widths, 100, locale, null);
        defer prepared_row.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(row.items, prepared_row.items);
        var compact = try composeMixedSlashCompletionOptionRow(std.testing.allocator, registry, "/he", &.{}, 0, true, .{}, 1, widths.label, 100, locale, .{ .start = 2, .end = 4 });
        defer compact.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.find(u8, compact.items, help.description_text(locale).?) != null);
        try std.testing.expect(std.mem.find(u8, compact.items, "3–4") != null);
    }
}

test "anchored file options keep their label and an overflowing window counter" {
    const alloc = std.testing.allocator;
    var row = try composeFilePickerOptionRow(alloc, 12, .{ .path = "directory/results.zig", .kind = .file, .matched_spans = &.{} }, true, .{}, 60, .{ .index = 11, .scroll = .{ .start = 8, .end = 12 } });
    defer row.deinit(alloc);
    const label = std.mem.find(u8, row.items, "directory/results.zig") orelse return error.TestExpectedLabel;
    try std.testing.expectEqual(@as(usize, 11), display_width.visibleWidthIgnoringAnsi(row.items[0..label]));
    try std.testing.expect(std.mem.find(u8, row.items, "9–12") != null);
    try std.testing.expectEqual(@as(usize, 59), display_width.visibleWidthIgnoringAnsi(row.items));
}

/// `Codex  Global`: the agent that owns a skill, then its scope. The slash
/// menu and `/skills` name a source the same way.
pub fn skillSourceLabel(source: skill_runtime.SkillSource, locale: i18n.Locale) []const u8 {
    return switch (locale) {
        inline else => |comptime_locale| switch (source) {
            inline else => |comptime_source| comptime skillSourceLabelFor(comptime_locale, comptime_source),
        },
    };
}

fn skillSourceLabelFor(comptime locale: i18n.Locale, comptime source: skill_runtime.SkillSource) []const u8 {
    const agent = switch (source) {
        .workspace_reirin, .workspace_shared, .global_reirin => "reirin",
        .workspace_opencode, .global_opencode => "OpenCode",
        .workspace_codex, .global_codex => "Codex",
        .workspace_claude, .global_claude => "Claude",
        .workspace_agents, .global_agents => "Agents",
        .workspace_claw, .global_claw => "Claw",
    };
    const scope = switch (source) {
        .global_reirin, .global_opencode, .global_codex, .global_claude, .global_agents, .global_claw => footer_text.text(locale, .source_global),
        else => footer_text.text(locale, .workspace),
    };
    return agent ++ value_separator ++ scope;
}
