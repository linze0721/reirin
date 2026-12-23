const footer_text = @import("../../core/i18n/messages/ui_picker_menus.zig");
const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const settings_catalog = @import("../../core/config/settings_catalog.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const menu_models = @import("../../core/output/menu_models.zig");
const picker_presentation = @import("picker_presentation.zig");
const render_input = @import("render_input.zig");
const paper = @import("paper.zig");
const selection_motion = @import("selection_motion.zig");
const shared_theme = @import("../../core/shared/theme.zig");

const Allocator = std.mem.Allocator;
const SettingsMenuProjection = render_input.SettingsMenuProjection;
const roomy_header_rows: u16 = 2;
const max_detail_rows: u16 = 6;
/// Header, one row per setting, one effective/source line per Project row, and
/// bounded wrapped details for the selection.
pub const max_inline_rows: u16 = roomy_header_rows + std.meta.fields(settings_catalog.SettingId).len +
    std.meta.fields(settings_catalog.ProjectKey).len + max_detail_rows;

fn inlineModelRowCount(projection: SettingsMenuProjection) u16 {
    if (projection.models.load_state != .ready or projection.models.filteredItemCount() == 0) {
        // Default stays listed above the catalog state so it can always be chosen.
        return if (projection.models.defaultRowVisible()) 2 else 1;
    }
    return @intCast(@min(projection.models.filteredItemCount(), 6));
}

/// The open picker belongs to its optional model setting, or the main Model row.
fn ownsInlineModels(projection: SettingsMenuProjection, id: settings_catalog.SettingId) bool {
    if (!projection.models.active) return false;
    const owner: settings_catalog.SettingId = if (projection.models.default_row) |setting| switch (setting) {
        .review_model => .review_model,
        .code_llm_model => .code_llm_model,
    } else .model;
    return id == owner;
}

const BodyRow = union(enum) {
    none,
    item: struct {
        item: settings_catalog.Item,
        selected: bool,
        index: usize,
    },
    model: struct {
        offset: usize,
        visible_count: u16,
    },
    detail: struct {
        item: settings_catalog.Item,
        line_index: u16,
        row_budget: u16,
    },
    /// Effective value and source under an unselected Project row.
    effective: settings_catalog.Item,
};

const Layout = struct {
    match_count: usize = 0,
    selected: usize = 0,
    first_item: usize = 0,
    visible_items: u16 = 0,
    /// Rows the visible items take, including their effective/source lines.
    item_rows: u16 = 0,
    body_start_row: u16 = 0,
    row_count: u16 = 0,
    model_only: bool = false,
    detail_rows: u16 = 0,
    model_rows: u16 = 0,
};

pub fn menuRowCount(projection: SettingsMenuProjection, width: u16, max_rows: u16) u16 {
    return buildBrowseLayout(projection, width, max_rows).row_count;
}

pub fn visibleNavigationItemsForBudget(
    projection: SettingsMenuProjection,
    width: u16,
    row_budget: u16,
) u16 {
    return @max(buildBrowseLayout(projection, width, row_budget).visible_items, 1);
}

pub fn visibleModelItemsForBudget(
    projection: SettingsMenuProjection,
    width: u16,
    row_budget: u16,
) u16 {
    return buildBrowseLayout(projection, width, row_budget).model_rows;
}

/// One frame's settings rows. The layout and value column depend only on the
/// projection, width, and row count, so a frame derives them once and every
/// row reads them instead of rebuilding them per row.
pub const MenuRows = struct {
    projection: SettingsMenuProjection,
    width: u16,
    row_count: u16,
    layout: Layout,
    value_col: usize,

    pub fn init(projection: SettingsMenuProjection, width: u16, row_count: u16) MenuRows {
        const layout = buildBrowseLayout(projection, width, row_count);
        return .{
            .projection = projection,
            .width = width,
            .row_count = row_count,
            .layout = layout,
            .value_col = if (layout.match_count == 0) 0 else valueColumn(projection, width),
        };
    }

    /// Caller owns the returned row.
    pub fn compose(self: MenuRows, alloc: Allocator, row_index: u16) !std.ArrayList(u8) {
        const empty: std.ArrayList(u8) = .empty;
        if (self.width == 0 or row_index >= self.row_count) return empty;
        const projection = self.projection;
        const width = self.width;
        const layout = self.layout;
        if (row_index < layout.body_start_row) {
            if (row_index == 0) return composeBrowseHeader(alloc, projection, layout, width);
            return empty;
        }
        if (layout.match_count == 0) return composeEmptyRow(alloc, projection.snapshot.locale, width);
        return switch (browseBodyRowAt(projection, layout, row_index - layout.body_start_row)) {
            .none => empty,
            .item => |body| composeItemRow(alloc, projection, body.item, body.index, body.selected, width, self.value_col),
            .model => |body| composeModelRow(alloc, projection, body.offset, body.visible_count, width, self.value_col),
            .detail => |body| composeDetailRow(alloc, projection, body.item, body.line_index, body.row_budget, width),
            .effective => |item| composeEffectiveRow(alloc, projection, item, width),
        };
    }
};

fn buildBrowseLayout(projection: SettingsMenuProjection, width: u16, max_rows: u16) Layout {
    if (width == 0 or max_rows == 0) return .{};
    const match_count = projection.filteredItemCount();
    const selected = if (match_count == 0) 0 else projection.selected_index % match_count;
    const body_start_row: u16 = if (max_rows > 2) roomy_header_rows else max_rows - 1;
    if (match_count == 0) {
        return .{
            .body_start_row = body_start_row,
            .row_count = @min(max_rows, body_start_row + 1),
        };
    }

    const body_budget = max_rows - body_start_row;
    const selected_item = projection.itemAt(selected).?;
    const model_only = projection.models.active and body_budget == 1;
    // The picker gets its usable rows before explanatory text claims any space.
    const model_rows = if (model_only)
        @as(u16, 1)
    else if (ownsInlineModels(projection, selected_item.id))
        @min(inlineModelRowCount(projection), body_budget - 1)
    else
        0;
    const detail_budget = if (model_only) 0 else @min(max_detail_rows, body_budget - 1 - model_rows);
    const detail_rows = detailRowCount(projection, selected_item, width, detail_budget);
    const item_budget = if (model_only) 1 else body_budget - model_rows - detail_rows;
    // Reserve the selected row and its details before deciding which neighbours
    // fit; unselected Project rows also need their effective/source line.
    var first_item = if (projection.models.active) selected else @min(projection.window_start, selected);
    // Drop leading neighbours one at a time; the running total keeps this
    // linear in the window instead of re-summing it for every candidate.
    var rows_to_selected = itemRowsBetween(projection, first_item, selected, selected);
    while (first_item < selected and rows_to_selected > item_budget) : (first_item += 1) {
        rows_to_selected -= itemRowCost(projection, first_item, selected);
    }
    var visible_items: u16 = 0;
    var item_rows: u16 = 0;
    var display_index = first_item;
    while (display_index < match_count) : (display_index += 1) {
        const cost = itemRowCost(projection, display_index, selected);
        if (item_rows + cost > item_budget) break;
        item_rows += cost;
        visible_items += 1;
    }
    return .{
        .match_count = match_count,
        .selected = selected,
        .first_item = first_item,
        .visible_items = visible_items,
        .item_rows = item_rows,
        .body_start_row = body_start_row,
        .model_only = model_only,
        .row_count = body_start_row + if (model_only) 1 else item_rows + detail_rows + model_rows,
        .detail_rows = detail_rows,
        .model_rows = model_rows,
    };
}

/// One row per setting, plus the effective/source line under an unselected
/// Project row; the selected row shows it among its details instead.
fn itemRowCost(projection: SettingsMenuProjection, display_index: usize, selected: usize) u16 {
    if (display_index == selected or projection.snapshot.project == null) return 1;
    const item = projection.itemAt(display_index) orelse return 1;
    return if (settings_catalog.projectEffectiveText(&projection.snapshot, item.id) != null) 2 else 1;
}

fn itemRowsBetween(projection: SettingsMenuProjection, first: usize, last: usize, selected: usize) u16 {
    var rows: u16 = 0;
    var index = first;
    while (index <= last) : (index += 1) rows += itemRowCost(projection, index, selected);
    return rows;
}

fn browseBodyRowAt(projection: SettingsMenuProjection, layout: Layout, target: u16) BodyRow {
    if (layout.model_only) return if (target == 0) .{ .model = .{ .offset = 0, .visible_count = 1 } } else .none;
    var row: u16 = 0;
    var offset: usize = 0;
    while (offset < layout.visible_items) : (offset += 1) {
        const display_index = layout.first_item + offset;
        const item = projection.itemAt(display_index).?;
        if (row == target) return .{ .item = .{
            .item = item,
            .selected = display_index == layout.selected,
            .index = display_index,
        } };
        row += 1;
        if (display_index != layout.selected and settings_catalog.projectEffectiveText(&projection.snapshot, item.id) != null) {
            if (row == target) return .{ .effective = item };
            row += 1;
        }
        if (display_index == layout.selected) {
            if (target >= row and target - row < layout.detail_rows) return .{ .detail = .{
                .item = item,
                .line_index = target - row,
                .row_budget = layout.detail_rows,
            } };
            row += layout.detail_rows;
        }
        if (ownsInlineModels(projection, item.id)) {
            var model_offset: u16 = 0;
            while (model_offset < layout.model_rows) : (model_offset += 1) {
                if (row == target) return .{ .model = .{ .offset = model_offset, .visible_count = layout.model_rows } };
                row += 1;
            }
        }
    }
    return .none;
}

const CategoryTabs = struct {
    count: usize = std.meta.fields(settings_catalog.Category).len,
    active: usize,
    locale: i18n.Locale,

    pub fn at(self: CategoryTabs, index: usize) picker_presentation.MenuTab {
        const category: settings_catalog.Category = @enumFromInt(index);
        return .{ .label = category.label(self.locale) };
    }
};

fn filterQuery(projection: SettingsMenuProjection) []const u8 {
    return if (projection.models.active and projection.models.query.len > 0) projection.models.query else projection.query;
}

fn composeBrowseHeader(alloc: Allocator, projection: SettingsMenuProjection, layout: Layout, width: u16) !std.ArrayList(u8) {
    const locale = projection.snapshot.locale;
    var buf: [64]u8 = undefined;
    var title: std.Io.Writer = .fixed(&buf);
    try i18n.settings.format(&title, locale, .title, .{projection.filteredItemCount()});
    const tabs: CategoryTabs = .{ .active = @intFromEnum(projection.category), .locale = locale };
    const position = picker_presentation.menuPosition(layout.first_item, layout.visible_items, layout.match_count);
    const query = filterQuery(projection);
    return picker_presentation.composeCatalogHeader(alloc, .{
        .title = title.buffered(),
        .filter_query = if (query.len > 0) query else null,
        .reveal = projection.panel_reveal,
        .cramped = layout.row_count <= 2,
    }, tabs, position, width);
}

/// Places a focus caret immediately before the label or nested value.
fn writeLead(row: *paper.RowBuilder, label_col: usize, choice: paper.SelectionRow) !void {
    if (label_col < paper.SelectionRow.caret_cells) return row.padToColumn(label_col);
    try row.padToColumn(label_col - paper.SelectionRow.caret_cells);
    try choice.writeLead(row);
}

fn composeItemRow(
    alloc: Allocator,
    projection: SettingsMenuProjection,
    item: settings_catalog.Item,
    index: usize,
    selected: bool,
    width: u16,
    value_col: usize,
) !std.ArrayList(u8) {
    const snapshot = projection.snapshot;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    const indent = rowIndent(item, width);
    // The nested picker owns the caret; its parent keeps text emphasis.
    const choice: paper.SelectionRow = .{ .selected = selected, .tint = projection.selection_tint, .row_index = index };
    var lead = choice;
    lead.selected = selected and !projection.models.active;
    try writeLead(&row, indent, lead);
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    const label_room = if (value_col >= row.edge()) row.remaining() else value_col -| indent -| 1;
    try row.appendEllipsizedRaw(choice.labelStyle(&style_buf), item.label, label_room);
    const option_count = if (item.unavailable == null) settings_catalog.optionCount(&snapshot, item.id) else 0;
    const opens_editor = item.unavailable == null and option_count == 0 and opensEditor(item.id);
    if (value_col >= row.edge()) return out.toArrayList();
    try row.padToColumn(if (option_count > 0 or opens_editor) value_col -| 1 else value_col);
    if (item.unavailable) |reason| {
        try row.appendEllipsized(.faint, item.display_value, row.remaining());
        if (row.remaining() > picker_presentation.value_separator.len + paper.InlineCallout.glyph_cells) {
            try row.inset(picker_presentation.value_separator.len);
            try (paper.InlineCallout{ .tone = .muted, .text = reason }).writeInline(&row);
        }
        return out.toArrayList();
    }
    if (option_count == 0) {
        var display_buf: [512]u8 = undefined;
        const value = switch (item.id) {
            .review_model => snapshot.reviewModelDisplay(&display_buf),
            .code_llm_model => snapshot.codeLlmModelDisplay(&display_buf),
            else => item.display_value,
        };
        // A value Enter can edit carries the current-value brackets, like an
        // option row; a read-only value is tertiary and bare.
        if (opens_editor) {
            _ = try picker_presentation.appendInlineOption(&row, value, .current);
        } else {
            try row.appendEllipsized(.muted, value, row.remaining());
        }
        return out.toArrayList();
    }

    // Each option keeps the text column it had with plain two-space gaps;
    // the cell before it carries the current-value bracket or the preview
    // mark, both distinct from the row caret.
    const preview: ?usize = if (selected and settings_catalog.hasDescribedOptions(item.id))
        projection.preview_option
    else
        null;
    const current_index = settings_catalog.selectedOptionIndex(&snapshot, item.id);
    if (item.id == .theme and current_index == null) {
        _ = try picker_presentation.appendInlineOption(&row, item.display_value, .current);
    }
    var option_index: usize = 0;
    while (option_index < option_count) : (option_index += 1) {
        const option = settings_catalog.optionLabel(&snapshot, item.id, option_index).?;
        const mark: picker_presentation.InlineOptionMark = if (preview == option_index)
            .preview
        else if (current_index == option_index)
            .current
        else
            .other;
        if (!try picker_presentation.appendInlineOption(&row, option, mark)) break;
    }
    return out.toArrayList();
}

/// Rows whose single value Enter edits in a picker or a prompt.
pub fn opensEditor(id: settings_catalog.SettingId) bool {
    return switch (id) {
        .model, .review_model, .code_llm_model, .compaction_trigger_k => true,
        else => false,
    };
}

/// A paragraph borrows its pieces so counting and painting use the same cuts
/// without assembling or allocating the full explanation.
const DetailParagraph = struct {
    parts: [3][]const u8 = .{ "", "", "" },

    fn next(self: *DetailParagraph, width: usize) ?[3][]const u8 {
        if (width == 0) return null;
        var line: [3][]const u8 = .{ "", "", "" };
        var used: usize = 0;
        for (&self.parts, 0..) |*part, index| {
            if (used == 0) part.* = display_width.trimBreakWhitespace(part.*);
            if (part.*.len == 0) continue;
            if (used == width) return line;
            const prefix = display_width.wrapCutIgnoringAnsi(part.*, width - used);
            if (prefix.len == 0) {
                if (used == 0) {
                    // A wide display unit cannot fit a one-cell terminal. Consume
                    // it as an ellipsis rather than splitting UTF-8 or stalling.
                    const unit = display_width.displayUnitAt(part.*, 0);
                    part.* = part.*[unit.byte_len..];
                    line[index] = "…";
                }
                return line;
            }
            line[index] = prefix;
            part.* = part.*[prefix.len..];
            used += display_width.visibleWidthIgnoringAnsi(prefix);
            if (part.*.len > 0) {
                part.* = display_width.trimBreakWhitespace(part.*);
                return line;
            }
        }
        return if (used > 0) line else null;
    }

    fn rowCount(self: DetailParagraph, width: usize, budget: u16) u16 {
        var remaining = self;
        var rows: u16 = 0;
        while (rows < budget and remaining.next(width) != null) : (rows += 1) {}
        return rows;
    }
};

const DetailText = struct {
    purpose: DetailParagraph,
    choice: DetailParagraph = .{},
};

fn detailText(projection: SettingsMenuProjection, item: settings_catalog.Item) DetailText {
    var text: DetailText = .{ .purpose = .{ .parts = .{ item.description, "", "" } } };
    const snapshot = &projection.snapshot;
    if (item.unavailable) |reason| {
        // The full precondition replaces choice meanings the row cannot take.
        text.choice.parts = .{ settings_catalog.blockedReason(snapshot.*, item.id) orelse reason, "", "" };
        return text;
    }
    if (settings_catalog.projectEffectiveText(snapshot, item.id)) |effective| {
        // Profile and environment layers can outrank the committed value.
        text.choice.parts = .{ effective, "", "" };
        return text;
    }
    const preview = if (settings_catalog.hasDescribedOptions(item.id)) projection.preview_option else null;
    const option_index = preview orelse settings_catalog.selectedOptionIndex(snapshot, item.id) orelse return text;
    const description = settings_catalog.optionDescription(snapshot, item.id, option_index) orelse return text;
    if (description.len == 0 or std.mem.eql(u8, description, item.description)) return text;
    const option = settings_catalog.optionLabel(snapshot, item.id, option_index) orelse return text;
    text.choice.parts = .{ option, ": ", description };
    return text;
}

const DetailRows = struct {
    purpose: u16,
    choice: u16,
};

fn detailRowCounts(text: DetailText, width: usize, row_budget: u16) DetailRows {
    const purpose_budget = if (text.choice.parts[0].len > 0 and row_budget > 1)
        @min(@as(u16, 3), row_budget - 1)
    else
        row_budget;
    const purpose_rows = text.purpose.rowCount(width, purpose_budget);
    return .{
        .purpose = purpose_rows,
        .choice = text.choice.rowCount(width, row_budget - purpose_rows),
    };
}

fn detailIndent(width: u16) usize {
    return if (width <= 8) 0 else 4;
}

fn detailRowCount(projection: SettingsMenuProjection, item: settings_catalog.Item, width: u16, row_budget: u16) u16 {
    const rows = detailRowCounts(detailText(projection, item), @as(usize, width) -| @intFromBool(width > 1) -| detailIndent(width), row_budget);
    return rows.purpose + rows.choice;
}

/// Purpose comes first, followed by the current or previewed choice meaning.
/// Model ids have no static choice metadata and therefore use purpose only.
fn composeDetailRow(
    alloc: Allocator,
    projection: SettingsMenuProjection,
    item: settings_catalog.Item,
    line_index: u16,
    row_budget: u16,
    width: u16,
) !std.ArrayList(u8) {
    const indent = detailIndent(width);
    const content_width = @as(usize, width) -| @intFromBool(width > 1) -| indent;
    const text = detailText(projection, item);
    const rows = detailRowCounts(text, content_width, row_budget);
    const is_purpose = line_index < rows.purpose;
    var paragraph = if (is_purpose) text.purpose else text.choice;
    const target = if (is_purpose) line_index else line_index - rows.purpose;
    const paragraph_rows = if (is_purpose) rows.purpose else rows.choice;
    var skipped: u16 = 0;
    while (skipped < target) : (skipped += 1) _ = paragraph.next(content_width);
    const line = paragraph.next(content_width).?;
    const truncated = target + 1 == paragraph_rows and paragraph.next(content_width) != null;
    const text_width = content_width - @intFromBool(truncated);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    try row.padToColumn(indent);
    row.right_margin += @intFromBool(truncated);
    for (line) |part| try row.appendRole(.muted, display_width.prefixByWidth(part, text_width -| (row.column - indent)));
    if (truncated) {
        row.right_margin -= 1;
        try row.appendRole(.muted, "…");
    }
    return out.toArrayList();
}

/// Dim `Effective: <value> (<source>)` line under an unselected Project row.
fn composeEffectiveRow(
    alloc: Allocator,
    projection: SettingsMenuProjection,
    item: settings_catalog.Item,
    width: u16,
) !std.ArrayList(u8) {
    const text = settings_catalog.projectEffectiveText(&projection.snapshot, item.id).?;
    const indent = detailIndent(width);
    return composeStyledText(alloc, text, width, .muted, indent);
}

fn composeModelRow(
    alloc: Allocator,
    projection: SettingsMenuProjection,
    visible_offset: usize,
    row_budget: u16,
    width: u16,
    value_col: usize,
) !std.ArrayList(u8) {
    const models = projection.models;
    if (models.load_state != .ready or models.filteredItemCount() == 0) {
        const default_visible = models.defaultRowVisible();
        if (default_visible and visible_offset == 0) return composeDefaultRow(alloc, 0, true, models.selection_tint, width, value_col, models.locale, models.default_row.?);
        const label = switch (models.load_state) {
            .loading => footer_text.text(projection.snapshot.locale, .loading_models),
            .ready => footer_text.text(projection.snapshot.locale, .no_models_found),
            .failed => footer_text.text(projection.snapshot.locale, .unable_to_load_models),
        };
        // The state sentence sits in the nested picker's name column.
        return composeStyledText(alloc, label, width, .secondary, value_col);
    }

    const match_count = models.filteredItemCount();
    const selected = models.selected_index % match_count;
    const visible_count: usize = @min(match_count, @max(row_budget, 1));
    var window_start = models.window_start;
    if (selected < window_start) window_start = selected;
    if (selected >= window_start + visible_count) window_start = selected + 1 - visible_count;
    window_start = @min(window_start, match_count - visible_count);
    const display_index = window_start + visible_offset;
    if (display_index >= match_count) return .empty;
    const model = models.itemAt(display_index) orelse
        return composeDefaultRow(alloc, display_index, display_index == selected, models.selection_tint, width, value_col, models.locale, models.default_row.?);

    return composeNestedRow(alloc, .{ .label = model.id, .selected = display_index == selected, .tint = models.selection_tint, .row_index = display_index, .active_mark = models.isCurrent(model.*) }, width, value_col);
}

/// `Default  <description>` leading an optional model setting picker.
fn composeDefaultRow(alloc: Allocator, index: usize, selected: bool, tint: selection_motion.Tint, width: u16, value_col: usize, locale: i18n.Locale, setting: menu_models.DefaultModelSetting) !std.ArrayList(u8) {
    return composeNestedRow(alloc, .{ .label = menu_models.defaultRowLabel(locale), .description = menu_models.defaultRowDescription(locale, setting), .selected = selected, .tint = tint, .row_index = index }, width, value_col);
}

fn composeNestedRow(alloc: Allocator, choice: paper.SelectionRow, width: u16, value_col: usize) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    const lead = @min(value_col -| paper.SelectionRow.caret_cells, row.edge() / 3);
    try row.padToColumn(lead);
    if (row.remaining() > paper.SelectionRow.caret_cells + @as(usize, if (choice.active_mark) 2 else 0)) {
        try choice.write(&row);
    } else {
        var buf: [selection_motion.Tint.buf_len]u8 = undefined;
        try row.appendEllipsizedRaw(choice.labelStyle(&buf), choice.label, row.remaining());
    }
    return out.toArrayList();
}

/// Child rows sit two columns deeper than their parent.
fn rowIndent(item: settings_catalog.Item, width: u16) usize {
    if (width <= 2) return 0;
    return if (item.child and width > 8) 4 else 2;
}

fn valueColumn(projection: SettingsMenuProjection, width: u16) usize {
    var widest: usize = 0;
    var display_index: usize = 0;
    while (projection.itemAt(display_index)) |item| : (display_index += 1) {
        widest = @max(widest, rowIndent(item, width) + display_width.visibleWidth(item.label));
    }
    return @min(widest + picker_presentation.inline_picker_column_gap_width, width);
}

fn composeEmptyRow(alloc: Allocator, locale: i18n.Locale, width: u16) !std.ArrayList(u8) {
    return picker_presentation.composeMenuStateRow(alloc, i18n.settings.text(locale, .empty), width);
}

fn composeStyledText(alloc: Allocator, text: []const u8, width: u16, role: shared_theme.Role, indent: usize) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    try row.padToColumn(@min(indent, row.edge() / 2));
    try row.appendEllipsized(role, text, row.remaining());
    return out.toArrayList();
}

const test_snapshot: settings_catalog.Snapshot = .{
    .model = "zai/glm-5.2",
    .effort = "default",
    .fast_mode = true,
    .permission_mode = "ask",
    .prompt_history = true,
    .sound_level = "on",
};

test "settings model choices remain visible within the inline row budget" {
    const alloc = std.testing.allocator;
    const models = [_]menu_models.ModelMenuItem{
        .{ .id = @constCast("provider/one"), .provider = "provider", .capabilities = .{} },
        .{ .id = @constCast("provider/two"), .provider = "provider", .capabilities = .{} },
        .{ .id = @constCast("provider/three"), .provider = "provider", .capabilities = .{} },
    };
    var projection: render_input.SettingsMenuProjection = .{
        .active = true,
        .snapshot = test_snapshot,
        .models = .{
            .active = true,
            .load_state = .ready,
            .items = &models,
        },
    };
    while (projection.selectedItem().?.id != .model) projection.selected_index += 1;
    for ([_]u16{ 1, 2, 4, 5, 8 }) |row_budget| {
        const rows = menuRowCount(projection, 100, row_budget);
        const model_rows = visibleModelItemsForBudget(projection, 100, row_budget);
        try std.testing.expect(model_rows > 0);
        try std.testing.expect(rows <= row_budget);
        // Even a short window follows the currently selected model, not just its first row.
        projection.models.selected_index = models.len - 1;
        const menu = MenuRows.init(projection, 100, rows);
        var found_model = false;
        var row_index: u16 = 0;
        while (row_index < rows) : (row_index += 1) {
            var row = try menu.compose(alloc, row_index);
            defer row.deinit(alloc);
            if (std.mem.find(u8, row.items, models[models.len - 1].id) != null) found_model = true;
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 100);
        }
        try std.testing.expect(found_model);
    }
}

test "settings menu keeps the selected row and its explanation inside tight budgets" {
    const alloc = std.testing.allocator;
    var projection: render_input.SettingsMenuProjection = .{ .active = true, .snapshot = test_snapshot };
    while (projection.itemAt(projection.selected_index).?.id != .compaction) projection.selected_index += 1;
    const budget: u16 = 6;
    const rows = menuRowCount(projection, 100, budget);
    try std.testing.expect(rows <= budget);

    const selected_item = projection.selectedItem().?;
    const menu = MenuRows.init(projection, 100, rows);
    var saw_row = false;
    var detail_rows: usize = 0;
    var row_index: u16 = 0;
    while (row_index < rows) : (row_index += 1) {
        var row = try menu.compose(alloc, row_index);
        defer row.deinit(alloc);
        if (std.mem.find(u8, row.items, selected_item.label) != null) saw_row = true;
        if (std.mem.find(u8, row.items, selected_item.description) != null or
            std.mem.find(u8, row.items, settings_catalog.optionDescription(&projection.snapshot, selected_item.id, 0).?) != null)
        {
            detail_rows += 1;
        }
    }
    try std.testing.expect(saw_row);
    try std.testing.expect(detail_rows > 0);
    for ([_]u16{ 1, 2, 3 }) |tiny_budget| {
        const tiny_rows = menuRowCount(projection, 100, tiny_budget);
        var selected_row = try MenuRows.init(projection, 100, tiny_rows).compose(alloc, tiny_budget - 1);
        defer selected_row.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, selected_row.items, selected_item.label) != null);
        try std.testing.expect(tiny_rows <= tiny_budget);
    }
}

test "settings menu keeps translated rows inside narrow terminals" {
    const alloc = std.testing.allocator;
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        var snapshot = test_snapshot;
        snapshot.locale = locale;
        var projection: SettingsMenuProjection = .{ .active = true, .snapshot = snapshot };
        while (projection.itemAt(projection.selected_index).?.id != .language) projection.selected_index += 1;
        for ([_]u16{ 80, 33, 17, 9, 3, 2, 1 }) |width| {
            const rows = menuRowCount(projection, width, 12);
            try std.testing.expect(rows <= 12);
            const menu = MenuRows.init(projection, width, rows);
            var row_index: u16 = 0;
            while (row_index < rows) : (row_index += 1) {
                var row = try menu.compose(alloc, row_index);
                defer row.deinit(alloc);
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
                try std.testing.expect(std.unicode.utf8ValidateSlice(row.items));
            }
        }
        // A purpose-only setting wraps without duplicating the model id or losing text.
        var auto = snapshot;
        auto.permission_mode = "auto";
        const model: SettingsMenuProjection = .{ .active = true, .snapshot = auto, .query = "review model", .selected_index = 1 };
        const wide_rows = menuRowCount(model, 512, 40);
        const wrapped_rows = menuRowCount(model, 33, 40);
        try std.testing.expect(wrapped_rows > wide_rows);
        var wrapped: std.ArrayList(u8) = .empty;
        defer wrapped.deinit(alloc);
        // Rows 2 and 3 are Permission mode and the selected Review model; its
        // wrapped details follow, then any later matches such as CoT review.
        try std.testing.expectEqual(settings_catalog.SettingId.review_model, model.selectedItem().?.id);
        const wrapped_menu = MenuRows.init(model, 33, wrapped_rows);
        const layout = wrapped_menu.layout;
        const detail_start = layout.body_start_row + 2;
        for (detail_start..detail_start + layout.detail_rows) |detail_index| {
            var detail_row = try wrapped_menu.compose(alloc, @intCast(detail_index));
            defer detail_row.deinit(alloc);
            var byte_index: usize = 0;
            while (byte_index < detail_row.items.len) {
                if (detail_row.items[byte_index] == 0x1b) {
                    byte_index = display_width.ansiSequenceEnd(detail_row.items, byte_index);
                    continue;
                }
                if (!std.ascii.isWhitespace(detail_row.items[byte_index])) try wrapped.append(alloc, detail_row.items[byte_index]);
                byte_index += 1;
            }
        }
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(alloc);
        for (model.selectedItem().?.description) |byte| {
            if (!std.ascii.isWhitespace(byte)) try expected.append(alloc, byte);
        }
        try std.testing.expectEqualStrings(expected.items, wrapped.items);
    }
}

test "settings menu shows effective value and source under every visible Project row" {
    const alloc = std.testing.allocator;
    var view: settings_catalog.ProjectView = .{};
    view.init(.en, .{ .max_agent_steps = 73 }, .{ .max_agent_steps = 200, .context = false }, .{
        .max_agent_steps = .profile_workspace,
        .context = .profile,
    });
    var snapshot = test_snapshot;
    snapshot.project = &view;
    const projection: SettingsMenuProjection = .{ .active = true, .snapshot = snapshot, .category = .project };
    const expected = [_][]const u8{
        "Effective: 200 (from profile workspace settings; overrides project)",
        "Effective: 64 KiB (built-in default)",
        "Effective: off (from profile settings)",
    };
    const rows = menuRowCount(projection, 120, 40);
    try std.testing.expect(rows <= 40);
    var found = [_]bool{false} ** expected.len;
    const menu = MenuRows.init(projection, 120, rows);
    var row_index: u16 = 0;
    while (row_index < rows) : (row_index += 1) {
        var row = try menu.compose(alloc, row_index);
        defer row.deinit(alloc);
        for (expected, 0..) |text, index| {
            if (std.mem.find(u8, row.items, text) != null) found[index] = true;
        }
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= 120);
    }
    for (found) |seen| try std.testing.expect(seen);
    // Tight budgets keep the selection and never overflow the row budget.
    for ([_]u16{ 1, 2, 3, 4, 5, 6 }) |budget| try std.testing.expect(menuRowCount(projection, 120, budget) <= budget);
}

test "settings exposes the active query at cramped heights" {
    const alloc = std.testing.allocator;
    const projection: SettingsMenuProjection = .{ .active = true, .snapshot = test_snapshot, .query = "language" };
    var header = try MenuRows.init(projection, 80, 2).compose(alloc, 0);
    defer header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, header.items, "language") != null);
}
