const footer_text = @import("../../core/i18n/messages/ui_picker_menus.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const list_window = @import("../../core/shared/list_window.zig");
const menu_models = @import("../../core/output/menu_models.zig");
const model_capabilities = @import("../../core/config/model_capabilities.zig");
const paper = @import("paper.zig");
const render_input = @import("render_input.zig");
const picker_presentation = @import("picker_presentation.zig");
const selection_motion = @import("selection_motion.zig");

const Allocator = std.mem.Allocator;
const ModelMenuProjection = render_input.ModelMenuProjection;

const header_rows: u16 = 1;
const roomy_top_gap_rows: u16 = 1;
const status_gap_rows: u16 = 1;
const max_visible_items: u16 = 20;
pub const max_inline_rows: u16 = header_rows + roomy_top_gap_rows + max_visible_items + status_gap_rows + 1;

const ModelMenuLayout = struct {
    match_count: usize = 0,
    selected: usize = 0,
    visible_items: u16 = 0,
    first_item_row: u16 = header_rows,
    show_header: bool = true,
    state_row: ?u16 = null,
    status_row: ?u16 = null,
    row_count: u16 = 0,

    fn build(projection: ModelMenuProjection, row_budget: u16) ModelMenuLayout {
        if (row_budget == 0) return .{};

        const match_count = projection.filteredItemCount();
        const selected = if (match_count > 0) projection.selected_index % match_count else 0;
        if (projection.load_state != .ready or match_count == 0) {
            const state_row: u16 = if (row_budget == 1)
                0
            else if (row_budget == 2)
                1
            else
                header_rows + roomy_top_gap_rows;
            var row_count = state_row + 1;
            const show_status = projection.load_state == .ready and
                hasCatalogStatus(projection.catalog_state) and
                row_budget >= row_count + status_gap_rows + 1;
            const status_row = if (show_status) row_count + status_gap_rows else null;
            if (status_row) |row| row_count = row + 1;
            return .{
                .match_count = match_count,
                .selected = selected,
                .show_header = row_budget > 1,
                .state_row = state_row,
                .status_row = status_row,
                .row_count = row_count,
            };
        }
        if (row_budget == 1) {
            return .{
                .match_count = match_count,
                .selected = selected,
                .visible_items = 1,
                .first_item_row = 0,
                .show_header = false,
                .row_count = 1,
            };
        }
        if (row_budget == 2) {
            return .{
                .match_count = match_count,
                .selected = selected,
                .visible_items = 1,
                .first_item_row = 1,
                .row_count = 2,
            };
        }
        const first_item_row = header_rows + roomy_top_gap_rows;
        const item_budget = row_budget - first_item_row;
        const visible_items: u16 = @intCast(@min(match_count, item_budget, max_visible_items));
        const show_status = hasCatalogStatus(projection.catalog_state) and item_budget - visible_items >= status_gap_rows + 1;
        const status_row = if (show_status) first_item_row + visible_items + status_gap_rows else null;
        return .{
            .match_count = match_count,
            .selected = selected,
            .visible_items = visible_items,
            .first_item_row = first_item_row,
            .status_row = status_row,
            .row_count = first_item_row + visible_items + @intFromBool(show_status) * (status_gap_rows + 1),
        };
    }
};

pub fn menuRowCount(projection: ModelMenuProjection, _: u16, max_rows: u16) u16 {
    return ModelMenuLayout.build(projection, max_rows).row_count;
}

pub fn visibleNavigationItemsForBudget(projection: ModelMenuProjection, row_budget: u16) u16 {
    return ModelMenuLayout.build(projection, row_budget).visible_items;
}

pub const PreparedModelMenu = struct {
    projection: ModelMenuProjection,
    layout: ModelMenuLayout,
    window_start: usize,
    facts_column: ?usize,
    visible: [max_visible_items]?*const menu_models.ModelMenuItem = @splat(null),
};

/// Precomputes layout, facts alignment, and visible item pointers once per frame
/// so row composition runs in O(1) per row.
pub fn prepareModelMenu(projection: ModelMenuProjection, width: u16, row_count: u16) PreparedModelMenu {
    const layout = ModelMenuLayout.build(projection, row_count);
    const window_start = if (layout.visible_items > 0) list_window.updateEdgeStart(
        projection.window_start,
        layout.match_count,
        layout.selected,
        layout.visible_items,
    ) else 0;
    var prepared: PreparedModelMenu = .{
        .projection = projection,
        .layout = layout,
        .window_start = window_start,
        .facts_column = if (layout.visible_items > 0) modelFactsColumn(projection, width) else null,
    };
    if (projection.load_state == .ready and layout.visible_items > 0) {
        const provider_filter = projection.providerFilter();
        var match_idx: usize = @intFromBool(projection.defaultRowVisible());
        const end = window_start + layout.visible_items;
        for (projection.items) |*item| {
            if (!menu_models.modelMenuItemMatches(item.*, provider_filter, projection.query)) continue;
            if (match_idx >= window_start and match_idx < end) {
                prepared.visible[match_idx - window_start] = item;
            }
            match_idx += 1;
            if (match_idx >= end) break;
        }
    }
    return prepared;
}

pub fn composePreparedModelMenuRow(
    alloc: Allocator,
    prepared: *const PreparedModelMenu,
    row_index: u16,
    width: u16,
    row_count: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const row: std.ArrayList(u8) = .empty;
    if (width == 0 or row_index >= row_count) return row;

    const projection = prepared.projection;
    const layout = prepared.layout;
    if (layout.show_header and row_index == 0) return composeHeaderRow(alloc, projection, layout, prepared.window_start, width, locale);
    if (projection.load_state != .ready or layout.match_count == 0) {
        if (layout.state_row == row_index) return composeStateRow(alloc, projection, width, locale);
        if (layout.status_row == row_index) return composeCatalogNoteRow(alloc, projection.catalog_state, width, locale);
        return row;
    }
    if (layout.status_row == row_index) return composeCatalogNoteRow(alloc, projection.catalog_state, width, locale);
    if (row_index < layout.first_item_row) return row;

    const visible_offset = row_index - layout.first_item_row;
    if (visible_offset >= layout.visible_items) return row;
    const display_index = prepared.window_start + visible_offset;
    const item = prepared.visible[visible_offset] orelse return row;

    return composeTitleRow(
        alloc,
        item.*,
        showsProviderPrefix(projection),
        .{ .row_index = display_index, .selected = display_index == layout.selected, .tint = projection.selection_tint, .active_mark = projection.isCurrent(item.*) },
        prepared.facts_column,
        width,
        locale,
    );
}

pub inline fn composeModelMenuRow(
    alloc: Allocator,
    projection: ModelMenuProjection,
    row_index: u16,
    width: u16,
    row_count: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    if (width == 0 or row_index >= row_count) return .empty;
    const prepared = prepareModelMenu(projection, width, row_count);
    return composePreparedModelMenuRow(alloc, &prepared, row_index, width, row_count, locale);
}

const ProviderTabs = struct {
    tabs: []const menu_models.ProviderTab,
    count: usize,
    active: usize,
    locale: i18n.Locale,

    /// Tab 0 is All; tab N is tabs[N - 1]. A provider with no usable key
    /// lists only its model_metadata models, which its note says.
    pub fn at(self: ProviderTabs, index: usize) picker_presentation.MenuTab {
        if (index == 0) return .{ .label = footer_text.text(self.locale, .all) };
        const tab = self.tabs[index - 1];
        return .{ .label = tab.label, .note = switch (tab.state) {
            .ready => null,
            .loading => footer_text.text(self.locale, .loading),
            .no_key => footer_text.text(self.locale, .no_key),
        } };
    }
};

fn composeHeaderRow(
    alloc: Allocator,
    projection: ModelMenuProjection,
    layout: ModelMenuLayout,
    window_start: usize,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var title_buf: [48]u8 = undefined;
    const title = try footer_text.bufPrint(&title_buf, locale, .models_d, .{layout.match_count});
    const position = picker_presentation.menuPosition(window_start, layout.visible_items, layout.match_count);
    const header: paper.FolioHeader = .{
        .title = title,
        .badge = if (projection.load_state == .ready and projection.loading)
            .{ .kind = .accent_chip, .text = projection.loading_spinner orelse "·" }
        else
            null,
        .filter_query = if (projection.query.len > 0) projection.query else null,
        .reveal = projection.panel_reveal,
        .cramped = layout.row_count <= 2,
    };
    if (!menu_models.tabsVisible(projection.tabs)) {
        return picker_presentation.composeCatalogHeader(alloc, header, picker_presentation.no_menu_tabs, position, width);
    }
    const tabs: ProviderTabs = .{
        .tabs = projection.tabs,
        .count = projection.tabs.len + 1,
        .active = @min(projection.provider_index, projection.tabs.len),
        .locale = locale,
    };
    return picker_presentation.composeCatalogHeader(alloc, header, tabs, position, width);
}

/// "All" across several providers names each row `provider/model`; a single
/// provider tab or a single-provider menu shows bare model ids.
fn showsProviderPrefix(projection: ModelMenuProjection) bool {
    return menu_models.tabsVisible(projection.tabs) and projection.providerFilter() == null;
}

fn itemNameWidth(item: menu_models.ModelMenuItem, prefixed: bool) usize {
    const prefix_width: usize = if (prefixed) display_width.visibleWidth(item.provider) + 1 else 0;
    return prefix_width + display_width.visibleWidth(item.id);
}

/// The facts column starts two cells after the widest name, so names are
/// never cut to make room for facts; rows that cannot fit a fact beside the
/// name show the name alone.
fn modelFactsColumn(projection: ModelMenuProjection, width: u16) ?usize {
    const indent_width: usize = if (width <= 2) 0 else picker_presentation.selection_slot_width;
    const prefixed = showsProviderPrefix(projection);
    var longest_name_width: usize = 0;
    var any_facts = false;
    for (projection.items) |item| {
        longest_name_width = @max(longest_name_width, itemNameWidth(item, prefixed) + @as(usize, if (projection.isCurrent(item)) 2 else 0));
        any_facts = any_facts or hasFacts(item.capabilities);
    }
    if (!any_facts) return null;
    const column = indent_width + longest_name_width + picker_presentation.value_separator.len;
    return if (column < width) column else null;
}

fn composeTitleRow(
    alloc: Allocator,
    item: menu_models.ModelMenuItem,
    prefixed: bool,
    choice: paper.SelectionRow,
    facts_column: ?usize,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    if (row.remaining() > paper.SelectionRow.caret_cells + @as(usize, if (choice.active_mark) 2 else 0)) {
        try choice.writeLead(&row);
    } else if (choice.active_mark and row.remaining() > 2) {
        try row.appendRole(.secondary, "● ");
    }
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    const sgr = choice.labelStyle(&style_buf);
    if (prefixed) {
        var name_buf: [512]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{s}/{s}", .{ item.provider, item.id }) catch item.id;
        try picker_presentation.appendMiddleEllipsized(&row, sgr, name, row.remaining());
    } else {
        try picker_presentation.appendMiddleEllipsized(&row, sgr, item.id, row.remaining());
    }

    // Each fact is atomic; do not reserve space at the model's expense.
    if (facts_column) |start| {
        var facts_buf: [160]u8 = undefined;
        const facts = compactFacts(&facts_buf, item.capabilities, row.edge() -| start, locale);
        if (facts.len > 0) {
            try row.padToColumn(start);
            try row.appendRole(.muted, facts);
        }
    }
    return out.toArrayList();
}

fn hasFacts(capabilities: model_capabilities.Capabilities) bool {
    return capabilities.context_window != null or capabilities.max_output_tokens != null or capabilities.supports_fast_mode;
}

/// `1M context  32K output  Fast`, keeping only the leading facts that fit
/// in `budget` cells. Borrows `buf`.
fn compactFacts(buf: []u8, capabilities: model_capabilities.Capabilities, budget: usize, locale: i18n.Locale) []const u8 {
    var facts: FactWriter = .{ .writer = .fixed(buf), .budget = budget };
    if (capabilities.context_window) |tokens| facts.addTokens(tokens, footer_text.text(locale, .context));
    if (capabilities.max_output_tokens) |tokens| facts.addTokens(tokens, footer_text.text(locale, .output));
    if (capabilities.supports_fast_mode) facts.add(footer_text.text(locale, .fast));
    return facts.writer.buffered();
}

/// Writes facts two cells apart until the first one that does not fit.
const FactWriter = struct {
    writer: std.Io.Writer,
    budget: usize,
    used: usize = 0,
    full: bool = false,

    fn addTokens(self: *FactWriter, tokens: u32, suffix: []const u8) void {
        var count_buf: [16]u8 = undefined;
        var fact_buf: [64]u8 = undefined;
        const count = formatTokenCount(&count_buf, tokens);
        self.add(std.fmt.bufPrint(&fact_buf, "{s} {s}", .{ count, suffix }) catch count);
    }

    fn add(self: *FactWriter, fact: []const u8) void {
        if (self.full) return;
        const gap: usize = if (self.used > 0) picker_presentation.value_separator.len else 0;
        const fact_width = display_width.visibleWidth(fact);
        if (self.used + gap + fact_width > self.budget) {
            self.full = true;
            return;
        }
        if (gap > 0) self.writer.writeAll(picker_presentation.value_separator) catch return;
        self.writer.writeAll(fact) catch return;
        self.used += gap + fact_width;
    }
};

/// One unit style for every token count in a row, matching `reirin models`:
/// 1000000 → `1M`, 1050000 → `1.05M`, 128000 → `128K`, 8192 → `8.19K`.
/// Counts under a thousand stay plain.
fn formatTokenCount(buf: []u8, count: u32) []const u8 {
    const units = [_]struct { scale: u32, suffix: []const u8 }{
        .{ .scale = 1_000_000, .suffix = "M" },
        .{ .scale = 1_000, .suffix = "K" },
    };
    for (units) |unit| {
        if (count < unit.scale) continue;
        const hundredths = @as(u64, count) * 100 / unit.scale;
        const whole = hundredths / 100;
        const fraction = hundredths % 100;
        return if (fraction == 0)
            std.fmt.bufPrint(buf, "{d}{s}", .{ whole, unit.suffix }) catch ""
        else if (fraction % 10 == 0)
            std.fmt.bufPrint(buf, "{d}.{d}{s}", .{ whole, fraction / 10, unit.suffix }) catch ""
        else
            std.fmt.bufPrint(buf, "{d}.{d:0>2}{s}", .{ whole, fraction, unit.suffix }) catch "";
    }
    return std.fmt.bufPrint(buf, "{d}", .{count}) catch "";
}

fn composeStateRow(alloc: Allocator, projection: ModelMenuProjection, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    const text = switch (projection.load_state) {
        .loading => footer_text.text(locale, .loading_models),
        .failed => retryableFailureText(projection.catalog_state.failure, locale) orelse footer_text.text(locale, .unable_to_load_models),
        .ready => if (projection.items.len == 0) footer_text.text(locale, .no_models_available) else footer_text.text(locale, .no_models_found),
    };
    return picker_presentation.composeCallout(alloc, .{
        .text = text,
        .tone = if (projection.load_state == .failed) .err else .info,
        .glyph_override = if (projection.load_state == .loading) projection.loading_spinner else null,
    }, width);
}

fn loadedCatalogStatusText(state: menu_models.ModelMenuCatalogState, locale: i18n.Locale) ?[]const u8 {
    if (retryableFailureText(state.failure, locale)) |text| return text;
    if (state.private_models_hidden) {
        const reason = state.public_only_reason orelse return footer_text.text(locale, .using_the_public_model_catalog);
        return switch (reason) {
            .no_credential => footer_text.text(locale, .provider_credential_unavailable),
            .credential_refresh_failed => footer_text.text(locale, .the_provider_credential_is_unavailable_using_the_public_model_catalog),
            .authenticated_credential_rejected => footer_text.text(locale, .the_provider_credential_was_rejected_using_the_public_model_catalog),
        };
    }
    if (state.access_level == .authenticated) {
        const source = state.source orelse return footer_text.text(locale, .using_an_authenticated_provider_catalog);
        return switch (source) {
            .host_managed => footer_text.text(locale, .catalog_authenticated_by_host),
            .configured => footer_text.text(locale, .catalog_from_profile_settings),
        };
    }
    return null;
}

fn retryableFailureText(failure: ?menu_models.ModelMenuCatalogState.Failure, locale: i18n.Locale) ?[]const u8 {
    const value = failure orelse return null;
    if (!value.retryable) return null;
    return switch (value.category) {
        .rate_limited => footer_text.text(locale, .the_provider_rate_limited_model_discovery_retry_model),
        .transport, .gateway_unavailable => footer_text.text(locale, .could_not_reach_the_provider_retry_model),
        else => footer_text.text(locale, .could_not_refresh_model_catalog_retry_model),
    };
}

/// The catalog footnote reads as a tertiary sentence about the list, at its
/// name column.
fn composeCatalogNoteRow(alloc: Allocator, state: menu_models.ModelMenuCatalogState, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    const text = loadedCatalogStatusText(state, locale).?;
    return picker_presentation.composeCallout(alloc, .{ .text = text, .tone = if (state.failure != null or state.private_models_hidden) .warning else .muted }, width);
}

test "model menu keeps the selected provider tab visible and omits unknown metadata" {
    const alloc = std.testing.allocator;
    const items = [_]menu_models.ModelMenuItem{
        .{
            .id = @constCast("model-with-a-very-long-name"),
            .provider = "private-team-provider",
            .active = false,
            .capabilities = .{},
        },
        .{ .id = @constCast("gpt"), .provider = "openai", .capabilities = .{} },
        .{ .id = @constCast("grok"), .provider = "xai", .active = false, .capabilities = .{} },
    };
    const tabs = [_]menu_models.ProviderTab{
        .{ .label = "openai" },
        .{ .label = "xai" },
        .{ .label = "private-team-provider" },
    };
    const projection: ModelMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .items = &items,
        .tabs = &tabs,
        .provider_index = 3,
    };

    const rows = menuRowCount(projection, 42, 5);
    var header = try composeModelMenuRow(alloc, projection, 0, 42, rows, .en);
    defer header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, header.items, "private-team-provider") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(header.items) <= 42);

    var title = try composeModelMenuRow(alloc, projection, 2, 24, rows, .en);
    defer title.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, title.items, "unknown") == null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(title.items) <= 24);
}

test "model menu keeps shared-prefix model ids distinguishable when narrow" {
    const alloc = std.testing.allocator;
    const alpha: menu_models.ModelMenuItem = .{
        .id = @constCast("provider/very-long-shared-family-production-reasoning-alpha"),
        .provider = "provider",
        .capabilities = .{},
    };
    const beta: menu_models.ModelMenuItem = .{
        .id = @constCast("provider/very-long-shared-family-production-reasoning-beta"),
        .provider = "provider",
        .capabilities = .{},
    };

    var alpha_row = try composeTitleRow(alloc, alpha, false, .{ .selected = true }, null, 40, .en);
    defer alpha_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, alpha_row.items, "provider/very-lo") != null);
    try std.testing.expect(std.mem.find(u8, alpha_row.items, "reasoning-alpha") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(alpha_row.items) <= 40);

    var beta_row = try composeTitleRow(alloc, beta, false, .{}, null, 40, .en);
    defer beta_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, beta_row.items, "provider/very-lo") != null);
    try std.testing.expect(std.mem.find(u8, beta_row.items, "reasoning-beta") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(beta_row.items) <= 40);
}

test "model menu caps inline browse at twenty and prioritizes tiny selection" {
    const alloc = std.testing.allocator;
    var items: [25]menu_models.ModelMenuItem = undefined;
    for (&items) |*item| {
        item.* = .{
            .id = @constCast("provider/model"),
            .provider = "provider",
            .capabilities = .{},
        };
    }
    items[items.len - 1].id = @constCast("provider/selected-model");
    const projection: ModelMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .items = &items,
        .selected_index = items.len - 1,
    };

    try std.testing.expectEqual(@as(u16, 20), visibleNavigationItemsForBudget(projection, 40));
    try std.testing.expectEqual(@as(u16, 22), menuRowCount(projection, 120, 40));

    var tiny = try composeModelMenuRow(alloc, projection, 0, 40, 1, .en);
    defer tiny.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, tiny.items, "selected-model") != null);
    try std.testing.expect(std.mem.find(u8, tiny.items, "Models") == null);
}

fn hasCatalogStatus(state: menu_models.ModelMenuCatalogState) bool {
    return (if (state.failure) |failure| failure.retryable else false) or
        state.private_models_hidden or state.access_level == .authenticated;
}

test "i18n model menu measures localized capability columns" {
    const alloc = std.testing.allocator;
    const items = [_]menu_models.ModelMenuItem{.{
        .id = @constCast("provider/raw-model-id"),
        .provider = "provider",
        .capabilities = .{ .context_window = 1_000_000, .max_output_tokens = 32_000, .supports_fast_mode = true },
    }};
    const projection: ModelMenuProjection = .{ .active = true, .load_state = .ready, .items = &items };
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        var wide = try composeModelMenuRow(alloc, projection, 2, 160, 3, locale);
        defer wide.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, wide.items, "provider/raw-model-id") != null);
        try std.testing.expect(std.mem.find(u8, wide.items, footer_text.text(locale, .context)) != null);
        for ([_]u16{ 1, 9, 24, 48, 80 }) |width| {
            var row = try composeModelMenuRow(alloc, projection, 2, width, 3, locale);
            defer row.deinit(alloc);
            try std.testing.expect(std.unicode.utf8ValidateSlice(row.items));
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        }
    }
}

test "model menu rows use one token unit and drop facts whole before the name" {
    const alloc = std.testing.allocator;
    const items = [_]menu_models.ModelMenuItem{
        .{ .id = @constCast("openai/gpt-5"), .provider = "openai", .capabilities = .{ .context_window = 200_000, .max_output_tokens = 8192 } },
        .{ .id = @constCast("private-team/plain-model"), .provider = "private-team", .capabilities = .{ .context_window = 128_000, .max_output_tokens = 16_384 } },
    };
    const projection: ModelMenuProjection = .{ .active = true, .load_state = .ready, .items = &items };
    const rows = menuRowCount(projection, 120, 6);

    var wide = try composeModelMenuRow(alloc, projection, 2, 120, rows, .en);
    defer wide.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, wide.items, "200K context  8.19K output") != null);
    var second = try composeModelMenuRow(alloc, projection, 3, 120, rows, .en);
    defer second.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, second.items, "128K context  16.38K output") != null);
    // Both rows start their facts at one column, two cells after the widest name.
    try std.testing.expectEqual(
        display_width.visibleWidthIgnoringAnsi(wide.items[0..std.mem.find(u8, wide.items, "200K").?]),
        display_width.visibleWidthIgnoringAnsi(second.items[0..std.mem.find(u8, second.items, "128K").?]),
    );

    // Narrow rows keep the whole name and drop the output fact before
    // cutting the context fact, and never show a partial fact.
    var narrow = try composeModelMenuRow(alloc, projection, 2, 44, rows, .en);
    defer narrow.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, narrow.items, "openai/gpt-5") != null);
    try std.testing.expect(std.mem.find(u8, narrow.items, "200K context") != null);
    try std.testing.expect(std.mem.find(u8, narrow.items, "output") == null);
    try std.testing.expect(std.mem.find(u8, narrow.items, "…") == null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(narrow.items) < 44);
}

test "model menu shows the query and marks the active model independently from focus" {
    const alloc = std.testing.allocator;
    const items = [_]menu_models.ModelMenuItem{
        .{ .id = @constCast("model-a"), .provider = "local", .active = true, .capabilities = .{} },
        .{ .id = @constCast("model-b"), .provider = "local", .active = true, .capabilities = .{} },
    };
    const projection: ModelMenuProjection = .{ .active = true, .load_state = .ready, .items = &items, .current_model = "model-a", .query = "model", .selected_index = 1 };
    var header = try composeModelMenuRow(alloc, projection, 0, 80, 2, .en);
    defer header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, header.items, "model") != null);
    var active = try composeModelMenuRow(alloc, projection, 2, 80, 4, .en);
    defer active.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, active.items, "●") != null);
    try std.testing.expect(std.mem.find(u8, active.items, paper.SelectionRow.caret) == null);
    var focused = try composeModelMenuRow(alloc, projection, 3, 80, 4, .en);
    defer focused.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, focused.items, "●") == null);
    try std.testing.expect(std.mem.find(u8, focused.items, paper.SelectionRow.caret) != null);
}
