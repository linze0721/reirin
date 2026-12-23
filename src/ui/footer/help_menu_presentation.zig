const footer_text = @import("../../core/i18n/messages/ui_picker_menus.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const command_specs = @import("../../core/slash_commands/command_specs.zig");
const picker_presentation = @import("picker_presentation.zig");
const render_input = @import("render_input.zig");
const paper = @import("paper.zig");
const selection_motion = @import("selection_motion.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;
const HelpMenuProjection = render_input.HelpMenuProjection;

const roomy_header_rows: u16 = 2;
pub const max_visible_items: u16 = 20;
pub const max_inline_rows: u16 = roomy_header_rows + max_visible_items;

const BodyRow = union(enum) {
    none,
    item: struct {
        spec: *const command_specs.SlashSpec,
        selected: bool,
        index: usize,
    },
};

const Layout = struct {
    match_count: usize = 0,
    selected: usize = 0,
    first_item: usize = 0,
    visible_items: u16 = 0,
    body_start_row: u16 = 0,
    row_count: u16 = 0,
};

pub fn menuRowCount(projection: HelpMenuProjection, width: u16, max_rows: u16) u16 {
    return buildLayout(projection, width, max_rows).row_count;
}

pub fn visibleNavigationItemsForBudget(
    projection: HelpMenuProjection,
    width: u16,
    row_budget: u16,
) u16 {
    return @max(buildLayout(projection, width, row_budget).visible_items, 1);
}

pub fn composeHelpMenuRow(
    alloc: Allocator,
    projection: HelpMenuProjection,
    row_index: u16,
    width: u16,
    row_count: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const empty: std.ArrayList(u8) = .empty;
    if (width == 0 or row_index >= row_count) return empty;

    const layout = buildLayout(projection, width, row_count);
    if (row_index < layout.body_start_row) {
        if (row_index == 0) return composeHeaderRow(alloc, projection, layout, width, locale);
        return empty;
    }
    if (layout.match_count == 0) return composeEmptyRow(alloc, width, locale);

    const description_col = descriptionColumn(projection, width);
    return switch (bodyRowAt(projection, layout, row_index - layout.body_start_row)) {
        .none => empty,
        .item => |item| composeCommandRow(alloc, item.spec.*, item.index, item.selected, projection.selection_tint, width, description_col, locale),
    };
}

fn buildLayout(projection: HelpMenuProjection, width: u16, max_rows: u16) Layout {
    if (max_rows == 0) return .{};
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
    var first_item = @min(projection.window_start, match_count - 1);
    if (selected < first_item) first_item = selected;
    var body = measureBody(projection, width, first_item, body_budget);
    while (selected >= first_item + body.visible_items and first_item < selected) {
        first_item += 1;
        body = measureBody(projection, width, first_item, body_budget);
    }
    return .{
        .match_count = match_count,
        .selected = selected,
        .first_item = first_item,
        .visible_items = body.visible_items,
        .body_start_row = body_start_row,
        .row_count = body_start_row + body.rows,
    };
}

const BodyMeasurement = struct {
    visible_items: u16 = 0,
    rows: u16 = 0,
};

fn measureBody(projection: HelpMenuProjection, width: u16, first_item: usize, row_budget: u16) BodyMeasurement {
    var measurement: BodyMeasurement = .{};
    _ = width;
    var display_index = first_item;
    while (projection.itemAt(display_index) != null) : (display_index += 1) {
        const required: u16 = 1;
        if (measurement.rows + required > row_budget) break;
        measurement.rows += required;
        measurement.visible_items += 1;
        if (measurement.visible_items == max_visible_items) break;
    }
    return measurement;
}

fn bodyRowAt(projection: HelpMenuProjection, layout: Layout, target: u16) BodyRow {
    var row: u16 = 0;
    var offset: usize = 0;
    while (offset < layout.visible_items) : (offset += 1) {
        const display_index = layout.first_item + offset;
        const spec = projection.itemAt(display_index).?;
        if (row == target) return .{ .item = .{
            .spec = spec,
            .selected = display_index == layout.selected,
            .index = display_index,
        } };
        row += 1;
    }
    return .none;
}

const HelpTabs = struct {
    count: usize = std.meta.fields(command_specs.SlashPresentationCategory).len + 1,
    active: usize,
    locale: i18n.Locale,

    /// Tab 0 is All; tab N is category N - 1.
    pub fn at(self: HelpTabs, index: usize) picker_presentation.MenuTab {
        if (index == 0) return .{ .label = footer_text.text(self.locale, .all) };
        const category: command_specs.SlashPresentationCategory = @enumFromInt(index - 1);
        return .{ .label = category.label_text(self.locale) };
    }
};

fn composeHeaderRow(alloc: Allocator, projection: HelpMenuProjection, layout: Layout, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    var title_buf: [48]u8 = undefined;
    const title = try footer_text.bufPrint(&title_buf, locale, .commands_d, .{projection.filteredItemCount()});
    const tabs: HelpTabs = .{
        .active = if (projection.category) |value| @intFromEnum(value) + 1 else 0,
        .locale = locale,
    };
    const position = picker_presentation.menuPosition(layout.first_item, layout.visible_items, layout.match_count);
    return picker_presentation.composeCatalogHeader(alloc, .{
        .title = title,
        .filter_query = if (projection.query.len > 0) projection.query else null,
        .reveal = projection.panel_reveal,
        .cramped = layout.row_count <= 2,
    }, tabs, position, width);
}

fn composeCommandRow(
    alloc: Allocator,
    spec: command_specs.SlashSpec,
    index: usize,
    selected: bool,
    tint: selection_motion.Tint,
    width: u16,
    description_col: usize,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    const choice: paper.SelectionRow = .{ .selected = selected, .tint = tint, .row_index = index, .label = spec.command, .description = spec.description_text(locale) orelse "", .description_column = if (description_col < row.edge()) description_col else null };
    if (row.remaining() > paper.SelectionRow.caret_cells) {
        try choice.write(&row);
    } else {
        var buf: [selection_motion.Tint.buf_len]u8 = undefined;
        try row.appendEllipsizedRaw(choice.labelStyle(&buf), spec.command, row.remaining());
    }
    return out.toArrayList();
}

fn descriptionColumn(projection: HelpMenuProjection, width: u16) usize {
    const indent: usize = if (width <= 2) 0 else 2;
    var widest_command_width: usize = 0;
    var display_index: usize = 0;
    while (projection.itemAt(display_index)) |spec| : (display_index += 1) {
        widest_command_width = @max(
            widest_command_width,
            display_width.visibleWidth(spec.command),
        );
    }
    return @min(indent + widest_command_width + picker_presentation.inline_picker_column_gap_width, width);
}

fn composeEmptyRow(alloc: Allocator, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    return picker_presentation.composeMenuStateRow(alloc, footer_text.text(locale, .no_commands_found), width);
}

fn helpHeaderText(alloc: Allocator, projection: HelpMenuProjection, width: u16, text: *std.ArrayList(u8)) !void {
    var row = try composeHelpMenuRow(alloc, projection, 0, width, 8, .en);
    defer row.deinit(alloc);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) < width);
    var grid = try vt_emulator.Grid.init(alloc, width, 1);
    defer grid.deinit();
    try grid.feed(row.items);
    text.clearRetainingCapacity();
    try grid.rowTextTrimmed(1, text);
}

test "help header shows the active category, live query, and visible range" {
    const alloc = std.testing.allocator;
    var specs: [37]command_specs.SlashSpec = undefined;
    for (&specs) |*spec| {
        spec.* = .{
            .kind = .help,
            .command = "/help",
            .help_entry = "/help",
            .completion_description = "show available slash commands",
            .presentation_category = .general,
        };
    }
    specs[specs.len - 1].presentation_category = .product;
    const registry = command_specs.SlashRegistry{ .commands = &specs };
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);

    try helpHeaderText(alloc, .{ .active = true, .registry = registry }, 100, &text);
    try std.testing.expect(std.mem.startsWith(u8, text.items, "  Commands 37  [All]  General  Session"));
    try std.testing.expect(std.mem.find(u8, text.items, "…") != null);
    try std.testing.expect(std.mem.endsWith(u8, text.items, "1–6"));

    try helpHeaderText(alloc, .{ .active = true, .registry = registry }, 60, &text);
    try std.testing.expect(std.mem.startsWith(u8, text.items, "  Commands 37  [All]"));
    try std.testing.expect(std.mem.find(u8, text.items, "…") != null);
    try std.testing.expect(std.mem.endsWith(u8, text.items, "1–6"));

    try helpHeaderText(alloc, .{ .active = true, .category = .product, .registry = registry }, 28, &text);
    try std.testing.expectEqualStrings("  Commands 1  …  [Product]", text.items);

    try helpHeaderText(alloc, .{ .active = true, .category = .product, .registry = registry, .query = "help" }, 100, &text);
    try std.testing.expect(std.mem.find(u8, text.items, "/help") != null);
    try std.testing.expect(std.mem.find(u8, text.items, "…") != null);
    try std.testing.expect(std.mem.endsWith(u8, text.items, "[Product]"));

    var compact = try composeHelpMenuRow(alloc, .{ .active = true, .registry = registry, .query = "help" }, 0, 60, 2, .en);
    defer compact.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, compact.items, "help") != null);
    try std.testing.expect(std.mem.find(u8, compact.items, "All") == null);
}
