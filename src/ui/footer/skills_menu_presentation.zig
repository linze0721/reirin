const footer_text = @import("../../core/i18n/messages/ui_picker_menus.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const skill_runtime = @import("../../core/skills/skill_runtime.zig");
const list_window = @import("../../core/shared/list_window.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const paper = @import("paper.zig");
const picker_presentation = @import("picker_presentation.zig");
const render_input = @import("render_input.zig");
const selection_motion = @import("selection_motion.zig");

const Allocator = std.mem.Allocator;
const SkillsMenuProjection = render_input.SkillsMenuProjection;

const header_rows: u16 = 1;
const roomy_top_gap_rows: u16 = 1;

const SkillsMenuLayout = struct {
    match_count: usize = 0,
    selected: usize = 0,
    visible_items: u16 = 0,
    show_header: bool = true,
    first_item_row: u16 = header_rows,
    row_count: u16 = 0,

    fn buildInline(match_count: usize, selected_index: usize, row_budget: u16) SkillsMenuLayout {
        if (row_budget == 0) return .{};

        const selected = if (match_count > 0) selected_index % match_count else 0;
        const first_item_row: u16 = if (row_budget > 2) header_rows + roomy_top_gap_rows else row_budget - 1;
        const visible_items: u16 = @intCast(@min(match_count, row_budget - first_item_row));
        if (match_count == 0) return .{
            .show_header = first_item_row > 0,
            .first_item_row = first_item_row,
            .row_count = first_item_row + 1,
        };
        return .{
            .match_count = match_count,
            .selected = selected,
            .visible_items = visible_items,
            .show_header = first_item_row > 0,
            .first_item_row = first_item_row,
            .row_count = first_item_row + visible_items,
        };
    }
};

pub const PreparedSkillsMenu = struct {
    layout: SkillsMenuLayout,
    projection: SkillsMenuProjection,
    source_filter: skill_runtime.SkillMenuSourceFilter,
    catalog_empty: bool,
    window_start: usize,
    columns: Columns,

    pub fn rowCount(self: PreparedSkillsMenu) u16 {
        return self.layout.row_count;
    }
};

/// Widest name over every match, so the description column does not move
/// while scrolling; widest description and source in the visible window,
/// so the source column lines up and descriptions end before it.
const Columns = struct {
    name: usize = 0,
    description: usize = 0,
    source: usize = 0,
};

pub fn prepareInlineSkillsMenu(
    projection: SkillsMenuProjection,
    row_budget: u16,
    locale: i18n.Locale,
) PreparedSkillsMenu {
    const match_count = projection.itemCount();
    const layout = SkillsMenuLayout.buildInline(match_count, projection.selected_index, row_budget);
    const window_start = list_window.updateEdgeStart(
        projection.window_start,
        layout.match_count,
        layout.selected,
        layout.visible_items,
    );
    return .{
        .layout = layout,
        .projection = projection,
        .source_filter = projection.source_filter,
        .catalog_empty = projection.items.len == 0,
        .window_start = window_start,
        .columns = measureColumns(projection, window_start, layout.visible_items, locale),
    };
}

pub fn inlineVisibleNavigationRowsForBudget(
    projection: SkillsMenuProjection,
    row_budget: u16,
) u16 {
    return SkillsMenuLayout.buildInline(
        projection.itemCount(),
        projection.selected_index,
        row_budget,
    ).visible_items;
}

pub fn inlineMenuRowCount(
    projection: SkillsMenuProjection,
    row_budget: u16,
) u16 {
    return SkillsMenuLayout.buildInline(
        projection.itemCount(),
        projection.selected_index,
        row_budget,
    ).row_count;
}

pub fn composeSkillsMenuRow(
    alloc: Allocator,
    prepared: PreparedSkillsMenu,
    row_index: u16,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const row: std.ArrayList(u8) = .empty;
    if (width == 0 or row_index >= prepared.layout.row_count) return row;
    if (prepared.layout.show_header and row_index == 0) return composeHeaderRow(alloc, prepared, width, locale);

    const layout = prepared.layout;
    if (layout.match_count == 0) {
        if (row_index < layout.row_count -| 1) return row;
        return composeEmptyRow(alloc, prepared.catalog_empty, prepared.source_filter, width, locale);
    }
    if (row_index < layout.first_item_row) return row;

    const visible_offset = row_index - layout.first_item_row;
    if (visible_offset >= layout.visible_items) return row;

    const display_index = prepared.window_start + visible_offset;
    const skill = prepared.projection.itemAt(display_index).?.*;
    return composeSkillRow(
        alloc,
        skill,
        display_index,
        display_index == layout.selected,
        prepared.projection.selection_tint,
        prepared.columns,
        width,
        locale,
    );
}

fn measureColumns(projection: SkillsMenuProjection, window_start: usize, visible_items: u16, locale: i18n.Locale) Columns {
    var columns: Columns = .{};
    var display_index: usize = 0;
    while (projection.itemAt(display_index)) |skill| : (display_index += 1) {
        columns.name = @max(columns.name, display_width.visibleWidth(skill.name));
    }
    for (window_start..window_start + visible_items) |index| {
        const skill = projection.itemAt(index) orelse break;
        columns.description = @max(columns.description, text_utils.terminalSafeVisibleWidth(skillDescription(skill.description)));
        columns.source = @max(columns.source, display_width.visibleWidth(picker_presentation.skillSourceLabel(skill.source, locale)));
    }
    return columns;
}

/// The first line of a skill description; SKILL.md descriptions may wrap.
fn skillDescription(description: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, description, " \t\r\n");
    return trimmed[0 .. std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len];
}

const SourceTabs = struct {
    count: usize = skill_runtime.skill_menu_source_filters.len,
    active: usize,
    locale: i18n.Locale,

    pub fn at(self: SourceTabs, index: usize) picker_presentation.MenuTab {
        return .{ .label = skillFilterLabel(skill_runtime.skill_menu_source_filters[index], self.locale) };
    }
};

fn composeHeaderRow(alloc: Allocator, prepared: PreparedSkillsMenu, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    var title_buf: [48]u8 = undefined;
    const title = try footer_text.bufPrint(&title_buf, locale, .skills_d, .{prepared.layout.match_count});
    const active = std.mem.findScalar(skill_runtime.SkillMenuSourceFilter, &skill_runtime.skill_menu_source_filters, prepared.source_filter) orelse 0;
    const tabs: SourceTabs = .{ .active = active, .locale = locale };
    const position = picker_presentation.menuPosition(prepared.window_start, prepared.layout.visible_items, prepared.layout.match_count);
    return picker_presentation.composeCatalogHeader(alloc, .{
        .title = title,
        .filter_query = if (prepared.projection.query.len > 0) prepared.projection.query else null,
        .reveal = prepared.projection.panel_reveal,
        .cramped = prepared.layout.row_count <= 2,
    }, tabs, position, width);
}

/// `❯ name    description    reirin  Global`: the name column, the tertiary
/// description, then the tertiary source column, laid out by the shared
/// `picker_presentation.descriptionColumns` rule.
fn composeSkillRow(
    alloc: Allocator,
    skill: skill_runtime.Skill,
    index: usize,
    selected: bool,
    tint: selection_motion.Tint,
    columns: Columns,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    const choice: paper.SelectionRow = .{ .selected = selected, .tint = tint, .row_index = index };
    if (row.remaining() > paper.SelectionRow.caret_cells) try choice.writeLead(&row);
    const gap = picker_presentation.inline_picker_column_gap_width;
    const description_start = row.column + columns.name + gap;
    const name_budget = if (description_start < row.edge()) columns.name else row.remaining();
    var buf: [selection_motion.Tint.buf_len]u8 = undefined;
    try row.appendEllipsizedRaw(choice.labelStyle(&buf), skill.name, name_budget);
    const available = row.edge() -| description_start;
    if (available == 0) return out.toArrayList();

    const description = skillDescription(skill.description);
    const fit = picker_presentation.descriptionColumns(available, columns.description, columns.source);
    if (description.len > 0) {
        try row.padToColumn(description_start);
        if (text_utils.isTerminalSafe(description)) {
            try row.appendEllipsized(.muted, description, fit.description);
        } else {
            var safe = try text_utils.encodeTerminalSafeInline(alloc, description, 1024);
            defer safe.deinit(alloc);
            try row.appendEllipsized(.muted, safe.bytes, fit.description);
        }
    }
    if (fit.show_metadata) {
        try row.padToColumn(if (columns.description == 0) description_start else description_start + fit.description + gap);
        try (paper.InlineBadge{ .kind = .tag, .text = picker_presentation.skillSourceLabel(skill.source, locale) }).write(&row);
    }
    return out.toArrayList();
}

fn composeEmptyRow(
    alloc: Allocator,
    catalog_empty: bool,
    source_filter: skill_runtime.SkillMenuSourceFilter,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var buf: [96]u8 = undefined;
    const text = if (catalog_empty)
        footer_text.text(locale, .no_skills_available)
    else if (source_filter == .all)
        footer_text.text(locale, .no_skills_found)
    else
        try footer_text.bufPrint(
            &buf,
            locale,
            .no_s_skills_found,
            .{skillFilterLabel(source_filter, locale)},
        );
    return picker_presentation.composeMenuStateRow(alloc, text, width);
}

test "inline skills menu shows six roomy items and prioritizes selection when tiny" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{
        .{ .name = "one", .description = "", .path = "/tmp/one", .source = .global_reirin },
        .{ .name = "two", .description = "", .path = "/tmp/two", .source = .global_reirin },
        .{ .name = "three", .description = "", .path = "/tmp/three", .source = .global_reirin },
        .{ .name = "four", .description = "", .path = "/tmp/four", .source = .global_reirin },
        .{ .name = "five", .description = "", .path = "/tmp/five", .source = .global_reirin },
        .{ .name = "six", .description = "", .path = "/tmp/six", .source = .global_reirin },
        .{ .name = "seven", .description = "", .path = "/tmp/seven", .source = .global_reirin },
    };
    const projection: SkillsMenuProjection = .{
        .active = true,
        .items = &skills,
        .selected_index = 6,
    };

    const roomy = prepareInlineSkillsMenu(projection, 8, .en);
    try std.testing.expectEqual(@as(u16, 8), roomy.rowCount());
    try std.testing.expectEqual(@as(u16, 6), inlineVisibleNavigationRowsForBudget(projection, 8));
    try std.testing.expectEqual(@as(usize, 1), roomy.window_start);

    const tiny = prepareInlineSkillsMenu(projection, 1, .en);
    try std.testing.expectEqual(@as(u16, 1), tiny.rowCount());
    try std.testing.expectEqual(@as(u16, 1), inlineVisibleNavigationRowsForBudget(projection, 1));
    var tiny_row = try composeSkillsMenuRow(alloc, tiny, 0, 20, .en);
    defer tiny_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, tiny_row.items, "seven") != null);
    try std.testing.expect(std.mem.find(u8, tiny_row.items, "Skills") == null);
}

test "inline source column stays fixed to the widest matching skill across scroll windows" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{
        .{ .name = "one", .description = "", .path = "/tmp/one", .source = .global_opencode },
        .{ .name = "longest-skill-name", .description = "", .path = "/tmp/longest", .source = .global_opencode },
        .{ .name = "three", .description = "", .path = "/tmp/three", .source = .global_opencode },
        .{ .name = "four", .description = "", .path = "/tmp/four", .source = .global_opencode },
    };

    const first_window = prepareInlineSkillsMenu(.{
        .active = true,
        .items = &skills,
    }, 4, .en);
    var first_row = try composeSkillsMenuRow(alloc, first_window, 2, 80, .en);
    defer first_row.deinit(alloc);

    const second_window = prepareInlineSkillsMenu(.{
        .active = true,
        .items = &skills,
        .selected_index = 3,
    }, 4, .en);
    var second_row = try composeSkillsMenuRow(alloc, second_window, 2, 80, .en);
    defer second_row.deinit(alloc);

    const first_scope = std.mem.find(u8, first_row.items, "OpenCode  Global") orelse return error.MissingFirstScope;
    const second_scope = std.mem.find(u8, second_row.items, "OpenCode  Global") orelse return error.MissingSecondScope;
    try std.testing.expectEqual(
        @as(usize, 24),
        display_width.visibleWidthIgnoringAnsi(first_row.items[0..first_scope]),
    );
    try std.testing.expectEqual(
        @as(usize, 24),
        display_width.visibleWidthIgnoringAnsi(second_row.items[0..second_scope]),
    );
}

test "skills rows end descriptions before the source and drop the source before cutting them" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{
        .{ .name = "zig-best-practices", .description = "write robust Zig\nsecond line", .path = "/tmp/zig", .source = .global_codex },
        .{ .name = "managed-menu", .description = "managed menu skill", .path = "/tmp/managed", .source = .global_reirin },
    };
    // Two body rows: header and gap take two of the four rows. The menu may
    // order skills, so rows are found by their content.
    const prepared = prepareInlineSkillsMenu(.{ .active = true, .items = &skills }, 4, .en);
    var rows: [2]std.ArrayList(u8) = undefined;
    for (&rows, 2..) |*row, index| row.* = try composeSkillsMenuRow(alloc, prepared, @intCast(index), 120, .en);
    defer for (&rows) |*row| row.deinit(alloc);
    var source_columns: [2]usize = undefined;
    for (rows, &source_columns) |row, *column| {
        try std.testing.expect(std.mem.find(u8, row.items, "second line") == null);
        const source_label = if (std.mem.find(u8, row.items, "Codex  Global") != null) "Codex  Global" else "reirin  Global";
        const agent_start = std.mem.find(u8, row.items, source_label) orelse return error.MissingSource;
        column.* = display_width.visibleWidthIgnoringAnsi(row.items[0..agent_start]);
    }
    // Both sources share one column, four cells past the widest description.
    try std.testing.expectEqual(source_columns[0], source_columns[1]);
    try std.testing.expectEqual(2 + "zig-best-practices".len + 4 + "managed menu skill".len + 4, source_columns[0]);

    // 50 columns fit names and descriptions but not the source: the source
    // drops for every row and descriptions stay whole.
    for (2..4) |index| {
        var narrow = try composeSkillsMenuRow(alloc, prepared, @intCast(index), 50, .en);
        defer narrow.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, narrow.items, "Global") == null);
        try std.testing.expect(std.mem.find(u8, narrow.items, "…") == null);
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(narrow.items) < 50);
    }
}

fn skillFilterLabel(filter: skill_runtime.SkillMenuSourceFilter, locale: i18n.Locale) []const u8 {
    return switch (filter) {
        .all => footer_text.text(locale, .all),
        .workspace => footer_text.text(locale, .workspace),
        else => skill_runtime.skillMenuFilterLabel(filter),
    };
}

test "i18n skills menu aligns translated scopes and retains raw skill names" {
    const alloc = std.testing.allocator;
    const skills = [_]skill_runtime.Skill{.{ .name = "raw-skill-name", .description = "raw description", .path = "/tmp/SKILL.md", .source = .workspace_reirin }};
    const projection: SkillsMenuProjection = .{ .active = true, .items = &skills };
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        const prepared = prepareInlineSkillsMenu(projection, 3, locale);
        var wide = try composeSkillsMenuRow(alloc, prepared, 2, 120, locale);
        defer wide.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, wide.items, "raw-skill-name") != null);
        try std.testing.expect(std.mem.find(u8, wide.items, picker_presentation.skillSourceLabel(.workspace_reirin, locale)) != null);
        try std.testing.expectEqual(display_width.visibleWidth(picker_presentation.skillSourceLabel(.workspace_reirin, locale)), prepared.columns.source);
        for ([_]u16{ 1, 9, 24, 48 }) |width| {
            var row = try composeSkillsMenuRow(alloc, prepared, 2, width, locale);
            defer row.deinit(alloc);
            try std.testing.expect(std.unicode.utf8ValidateSlice(row.items));
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        }
    }
}

test "skills header keeps a live query when no matches fit" {
    const alloc = std.testing.allocator;
    const prepared = prepareInlineSkillsMenu(.{ .active = true, .query = "absent" }, 2, .en);
    try std.testing.expectEqual(@as(u16, 2), prepared.rowCount());
    var header = try composeSkillsMenuRow(alloc, prepared, 0, 80, .en);
    defer header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, header.items, "absent") != null);
}
