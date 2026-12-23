const footer_text = @import("../../core/i18n/messages/ui_picker_menus.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const list_window = @import("../../core/shared/list_window.zig");
const picker_presentation = @import("picker_presentation.zig");
const session_catalog = @import("../../core/session/session_catalog.zig");
const session_store = @import("../../core/session/session_store.zig");
const session_display_metadata = @import("../../core/session/session_display_metadata.zig");
const paper = @import("paper.zig");
const render_input = @import("render_input.zig");
const selection_motion = @import("selection_motion.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;
const SessionMenuProjection = render_input.SessionMenuProjection;

const header_rows: u16 = 1;
const roomy_top_gap_rows: u16 = 1;
const max_visible_items: u16 = 20;
pub const max_inline_rows: u16 = header_rows + roomy_top_gap_rows + max_visible_items;
const minimum_title_column_width: usize = 12;

const SessionMenuLayout = struct {
    session_count: usize = 0,
    navigation_count: usize = 0,
    selected: usize = 0,
    visible_items: u16 = 0,
    visible_session_items: u16 = 0,
    first_item_row: u16 = header_rows,
    load_more_row: ?u16 = null,
    feedback_row: ?u16 = null,
    feedback_inline: bool = false,
    show_header: bool = true,
    row_count: u16 = 0,

    fn build(projection: SessionMenuProjection, row_budget: u16) SessionMenuLayout {
        if (row_budget == 0) return .{};

        const session_count = projection.filteredItemCount();
        const navigation_count = projection.navigationItemCount();
        const selected = if (navigation_count > 0) projection.selected_index % navigation_count else 0;
        if (projection.load_state != .ready or navigation_count == 0) {
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .show_header = row_budget > 1,
                .row_count = @min(row_budget, header_rows + roomy_top_gap_rows + 1),
            };
        }
        if (row_budget == 1) {
            const selected_load_more = selected >= session_count;
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 1,
                .visible_session_items = @intFromBool(!selected_load_more),
                .first_item_row = 0,
                .show_header = false,
                .load_more_row = if (selected_load_more) 0 else null,
                .row_count = 1,
            };
        }
        if (projection.selection_failure != null and row_budget == 2) {
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 1,
                .visible_session_items = 1,
                .first_item_row = 1,
                .feedback_inline = true,
                .row_count = 2,
            };
        }
        if (projection.selection_failure != null and row_budget == 3) {
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 1,
                .visible_session_items = 1,
                .first_item_row = 1,
                .feedback_row = 2,
                .row_count = 3,
            };
        }
        if (projection.selection_failure != null and projection.has_more and row_budget <= 5) {
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 2,
                .visible_session_items = 1,
                .first_item_row = 2,
                .load_more_row = row_budget - 1,
                .feedback_row = 1,
                .row_count = row_budget,
            };
        }
        if (projection.has_more) {
            var layout = buildPaged(session_count, navigation_count, selected, row_budget);
            if (projection.selection_failure != null) layout.feedback_row = 1;
            return layout;
        }
        if (row_budget == 2) {
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 1,
                .visible_session_items = 1,
                .first_item_row = 1,
                .row_count = 2,
            };
        }

        const first_item_row = header_rows + roomy_top_gap_rows;
        const item_budget = row_budget - first_item_row;
        const visible_items: u16 = @intCast(@min(session_count, item_budget, max_visible_items));
        return .{
            .session_count = session_count,
            .navigation_count = navigation_count,
            .selected = selected,
            .visible_items = visible_items,
            .visible_session_items = visible_items,
            .first_item_row = first_item_row,
            .feedback_row = if (projection.selection_failure != null) 1 else null,
            .row_count = first_item_row + visible_items,
        };
    }

    fn buildPaged(
        session_count: usize,
        navigation_count: usize,
        selected: usize,
        row_budget: u16,
    ) SessionMenuLayout {
        if (row_budget == 2) {
            const selected_load_more = selected >= session_count;
            return .{
                .session_count = session_count,
                .navigation_count = navigation_count,
                .selected = selected,
                .visible_items = 1,
                .visible_session_items = @intFromBool(!selected_load_more),
                .first_item_row = 1,
                .load_more_row = if (selected_load_more) 1 else null,
                .row_count = 2,
            };
        }

        const first_item_row = header_rows + roomy_top_gap_rows;
        const available_session_rows = row_budget -| first_item_row -| 1;
        const visible_sessions: u16 = @intCast(@min(session_count, available_session_rows, max_visible_items - 1));
        const load_more_row = first_item_row + visible_sessions;
        return .{
            .session_count = session_count,
            .navigation_count = navigation_count,
            .selected = selected,
            .visible_items = visible_sessions + 1,
            .visible_session_items = visible_sessions,
            .first_item_row = first_item_row,
            .load_more_row = load_more_row,
            .row_count = @min(row_budget, load_more_row + 1),
        };
    }
};

pub fn menuRowCount(projection: SessionMenuProjection, _: u16, max_rows: u16) u16 {
    return SessionMenuLayout.build(projection, max_rows).row_count;
}

pub fn visibleNavigationItemsForBudget(projection: SessionMenuProjection, row_budget: u16) u16 {
    return SessionMenuLayout.build(projection, row_budget).visible_items;
}

pub const PreparedSessionMenu = struct {
    projection: SessionMenuProjection,
    layout: SessionMenuLayout,
    window_start: usize,
    columns: MetadataColumns = .{},
    visible: [max_visible_items]?*const session_store.SessionSummary = @splat(null),
};

/// Computes layout, metadata column alignment, and visible row pointers in a
/// single O(N) pass so per-row composition runs in O(1).
pub fn prepareSessionMenu(
    projection: SessionMenuProjection,
    row_budget: u16,
    locale: i18n.Locale,
) PreparedSessionMenu {
    const layout = SessionMenuLayout.build(projection, row_budget);
    const window_start = if (layout.visible_session_items > 0) sessionWindowStart(projection, layout) else 0;
    var prepared: PreparedSessionMenu = .{
        .projection = projection,
        .layout = layout,
        .window_start = window_start,
    };
    if (projection.load_state != .ready or layout.session_count == 0) return prepared;

    const end = window_start + layout.visible_session_items;
    var match_idx: usize = 0;
    for (projection.summaries) |*summary_ptr| {
        if (!projection.host_filtered and !session_catalog.matchesQuery(summary_ptr.*, projection.query)) continue;
        const summary = summary_ptr.*;
        var age_buf: [32]u8 = undefined;
        const age = relativeActivityAgeCompact(&age_buf, summary.updated_at_ms, projection.now_ms, locale);
        var turns_buf: [32]u8 = undefined;
        const turns = sessionTurnsText(&turns_buf, summary.history_len, locale);
        prepared.columns.title = @max(prepared.columns.title, display_width.visibleWidth(sessionTitle(summary, locale)));
        if (summary.source == .omp) prepared.columns.source = omp_marker.len + 1;
        prepared.columns.workspace = @max(prepared.columns.workspace, display_width.visibleWidth(sessionWorkspaceLabel(summary, locale)));
        prepared.columns.age = @max(prepared.columns.age, display_width.visibleWidth(age));
        prepared.columns.turns = @max(prepared.columns.turns, display_width.visibleWidth(turns));
        if (match_idx >= window_start and match_idx < end) {
            prepared.visible[match_idx - window_start] = summary_ptr;
        }
        match_idx += 1;
    }
    return prepared;
}

pub fn composePreparedSessionMenuRow(
    alloc: Allocator,
    prepared: *const PreparedSessionMenu,
    row_index: u16,
    width: u16,
    row_budget: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const row: std.ArrayList(u8) = .empty;
    if (width == 0 or row_index >= row_budget) return row;

    const projection = prepared.projection;
    const layout = prepared.layout;
    if (row_index >= layout.row_count) return row;
    if (layout.show_header and row_index == 0) return composeHeaderRow(alloc, projection, layout, width, locale);
    if (layout.feedback_row == row_index) {
        return composeSelectionFailureRow(alloc, projection.selection_failure.?, width, locale);
    }
    if (projection.load_state != .ready or layout.navigation_count == 0) {
        if (row_index < layout.row_count -| 1) return row;
        return composeStateRow(alloc, projection, width, locale);
    }
    if (layout.load_more_row == row_index) {
        return composeLoadMoreRow(
            alloc,
            layout.session_count,
            projection.isLoadMoreIndex(layout.selected),
            projection.selection_tint,
            projection.loading_more,
            width,
            locale,
        );
    }
    if (row_index < layout.first_item_row) return row;

    const visible_offset = row_index - layout.first_item_row;
    if (visible_offset >= layout.visible_session_items) return row;
    const display_index = prepared.window_start + visible_offset;
    const summary = prepared.visible[visible_offset] orelse return row;

    return composeTitleRow(alloc, summary.*, display_index, display_index == layout.selected, projection.selection_tint, projection.now_ms, prepared.columns, width, locale, layout.feedback_inline);
}

pub fn composeSessionMenuRow(
    alloc: Allocator,
    projection: SessionMenuProjection,
    row_index: u16,
    width: u16,
    row_budget: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    if (width == 0 or row_index >= row_budget) return .empty;
    const prepared = prepareSessionMenu(projection, row_budget, locale);
    return composePreparedSessionMenuRow(alloc, &prepared, row_index, width, row_budget, locale);
}

fn sessionWindowStart(projection: SessionMenuProjection, layout: SessionMenuLayout) usize {
    if (layout.selected >= layout.session_count) {
        return layout.session_count -| layout.visible_session_items;
    }
    return list_window.updateEdgeStart(
        projection.window_start,
        layout.session_count,
        layout.selected,
        layout.visible_session_items,
    );
}

const ScopeTabs = struct {
    count: usize = std.meta.fields(session_catalog.Scope).len,
    active: usize,
    locale: i18n.Locale,

    pub fn at(self: ScopeTabs, index: usize) picker_presentation.MenuTab {
        const scope: session_catalog.Scope = @enumFromInt(index);
        return .{ .label = switch (scope) {
            .current_workspace => footer_text.text(self.locale, .current_workspace),
            .all_workspaces => footer_text.text(self.locale, .all_workspaces),
        } };
    }
};

fn composeHeaderRow(alloc: Allocator, projection: SessionMenuProjection, layout: SessionMenuLayout, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    var title_buf: [48]u8 = undefined;
    const title = try footer_text.bufPrint(&title_buf, locale, .sessions_d, .{projection.filteredItemCount()});
    const tabs: ScopeTabs = .{ .active = @intFromEnum(projection.scope), .locale = locale };
    const position = if (projection.load_state == .ready and layout.visible_session_items > 0)
        picker_presentation.menuPosition(sessionWindowStart(projection, layout), layout.visible_session_items, layout.session_count)
    else
        null;
    return picker_presentation.composeCatalogHeader(alloc, .{
        .title = title,
        .filter_query = if (projection.query.len > 0) projection.query else null,
        .reveal = projection.panel_reveal,
        .cramped = layout.row_count <= 2,
    }, tabs, position, width);
}

// Measure every matching row so navigation never shifts a column.
const MetadataColumns = struct {
    source: usize = 0,
    title: usize = 0,
    workspace: usize = 0,
    age: usize = 0,
    turns: usize = 0,

    const separator_width: usize = picker_presentation.value_separator.len;
};

/// Leading marker of picker rows backed by an omp session file.
const omp_marker = "omp";

fn sessionWorkspaceLabel(summary: session_store.SessionSummary, locale: i18n.Locale) []const u8 {
    return if (summary.workspace_root orelse summary.origin_workspace_root) |path|
        std.fs.path.basename(path)
    else
        footer_text.text(locale, .unknown_workspace);
}

fn sessionTurnsText(buf: []u8, history_len: usize, locale: i18n.Locale) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "{d} {s}",
        .{ history_len, if (history_len == 1) footer_text.text(locale, .turn) else footer_text.text(locale, .turns) },
    ) catch "";
}

fn composeTitleRow(
    alloc: Allocator,
    summary: session_store.SessionSummary,
    index: usize,
    selected: bool,
    tint: selection_motion.Tint,
    now_ms: i64,
    columns: MetadataColumns,
    width: u16,
    locale: i18n.Locale,
    show_retry: bool,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    const retry = if (show_retry) footer_text.text(locale, .retry) else "";
    const retry_width = display_width.visibleWidth(retry) + picker_presentation.value_separator.len + paper.InlineCallout.glyph_cells;
    const keep_retry = show_retry and row.remaining() >= retry_width + 8;
    if (keep_retry) row.right_margin += retry_width;
    const choice: paper.SelectionRow = .{ .selected = selected, .tint = tint, .row_index = index };
    if (row.remaining() > paper.SelectionRow.caret_cells) try choice.writeLead(&row);
    const source_end = row.column + columns.source;
    if (summary.source == .omp) try (paper.InlineBadge{ .kind = .tag, .text = omp_marker }).write(&row);
    try row.padToColumn(source_end);

    // Right cluster: "<workspace>  <age>  N turns", tertiary on every row,
    // laid out in fixed columns. @max with the row's own widths keeps it
    // self-sizing when no shared columns are supplied.
    var age_buf: [32]u8 = undefined;
    const age = relativeActivityAgeCompact(&age_buf, summary.updated_at_ms, now_ms, locale);
    const workspace = sessionWorkspaceLabel(summary, locale);
    var turns_buf: [32]u8 = undefined;
    const turns = sessionTurnsText(&turns_buf, summary.history_len, locale);
    const workspace_col = @max(columns.workspace, display_width.visibleWidth(workspace));
    const age_col = @max(columns.age, display_width.visibleWidth(age));
    const turns_col = @max(columns.turns, display_width.visibleWidth(turns));
    const metadata_width = workspace_col + MetadataColumns.separator_width + age_col + MetadataColumns.separator_width + turns_col;

    const prefix_width = row.column;
    const content_width = row.edge();
    const metadata_overhead = prefix_width + picker_presentation.inline_picker_column_gap_width + metadata_width;
    const available_title_width = content_width -| metadata_overhead;
    const title_width = display_width.visibleWidth(sessionTitle(summary, locale));
    // Metadata is optional: a row drops it whole before its title is cut.
    // Rows that keep it share the title column, so their metadata aligns.
    const show_metadata = metadata_width > 0 and
        available_title_width >= minimum_title_column_width and
        title_width <= available_title_width;
    const measured_title_width = @max(columns.title, title_width);
    const title_col = @min(measured_title_width, available_title_width);
    const metadata_start = prefix_width + title_col + picker_presentation.inline_picker_column_gap_width;
    const title_budget = if (show_metadata) title_col else row.remaining();
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    try picker_presentation.appendMiddleEllipsized(&row, choice.labelStyle(&style_buf), sessionTitle(summary, locale), title_budget);

    if (show_metadata) {
        try row.padToColumn(metadata_start);
        try row.appendRole(.muted, workspace);
        try row.padToColumn(metadata_start + workspace_col + MetadataColumns.separator_width + age_col - display_width.visibleWidth(age));
        try row.appendRole(.muted, age);
        try row.inset(MetadataColumns.separator_width);
        try row.appendRole(.muted, turns);
    }
    if (keep_retry) {
        row.right_margin -= retry_width;
        try row.inset(picker_presentation.value_separator.len);
        try (paper.InlineCallout{ .tone = .err, .text = retry }).writeInline(&row);
    }
    return out.toArrayList();
}

fn composeLoadMoreRow(
    alloc: Allocator,
    index: usize,
    selected: bool,
    tint: selection_motion.Tint,
    loading: bool,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    const choice: paper.SelectionRow = .{
        .label = if (loading) footer_text.text(locale, .loading_more) else footer_text.text(locale, .load_more),
        .selected = selected,
        .tint = tint,
        .row_index = index,
    };
    if (row.remaining() > paper.SelectionRow.caret_cells) {
        try choice.write(&row);
    } else {
        var buf: [selection_motion.Tint.buf_len]u8 = undefined;
        try row.appendEllipsizedRaw(choice.labelStyle(&buf), choice.label, row.remaining());
    }
    return out.toArrayList();
}

fn composeStateRow(alloc: Allocator, projection: SessionMenuProjection, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    const message = switch (projection.load_state) {
        .loading => footer_text.text(locale, .loading_sessions),
        .failed => footer_text.text(locale, .unable_to_load_sessions),
        .ready => footer_text.text(locale, .no_sessions_found),
    };
    return picker_presentation.composeCallout(alloc, .{
        .text = message,
        .tone = if (projection.load_state == .failed) .err else .info,
        .glyph_override = if (projection.load_state == .loading) projection.loading_spinner else null,
    }, width);
}

fn composeSelectionFailureRow(
    alloc: Allocator,
    failure: session_catalog.ResumeFailure,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const message = switch (failure) {
        .open_elsewhere => footer_text.text(locale, .this_session_is_open_in_another_reirin_close_it_there_then_press_enter_to_retry),
        .being_updated => footer_text.text(locale, .this_session_is_being_updated_wait_a_moment_then_press_enter_to_retry),
        .unavailable => footer_text.text(locale, .unable_to_resume_this_session),
    };
    return picker_presentation.composeCallout(alloc, .{ .tone = .err, .text = message }, width);
}

test "resume menu keeps selected title, retry feedback, and paginated action visible in compact layouts" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("one"),
        .workspace_root = @constCast("/workspace"),
        .title = @constCast("Selected session"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    }};
    const projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .selection_failure = .being_updated,
    };

    try std.testing.expectEqual(@as(u16, 1), visibleNavigationItemsForBudget(projection, 2));
    var two_row = try composeSessionMenuRow(alloc, projection, 1, 100, 2, .en);
    defer two_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, two_row.items, "Selected session") != null);
    try std.testing.expect(std.mem.find(u8, two_row.items, "retry") != null);

    try std.testing.expectEqual(@as(u16, 1), visibleNavigationItemsForBudget(projection, 3));
    var three_row_title = try composeSessionMenuRow(alloc, projection, 1, 100, 3, .en);
    defer three_row_title.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, three_row_title.items, "Selected session") != null);
    var three_row_feedback = try composeSessionMenuRow(alloc, projection, 2, 100, 3, .en);
    defer three_row_feedback.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, three_row_feedback.items, "press enter to retry") != null);

    var paged_projection = projection;
    paged_projection.has_more = true;
    for ([_]u16{ 4, 5 }) |row_budget| {
        try std.testing.expectEqual(
            @as(u16, 2),
            visibleNavigationItemsForBudget(paged_projection, row_budget),
        );
        var paged_feedback = try composeSessionMenuRow(
            alloc,
            paged_projection,
            1,
            100,
            row_budget,
            .en,
        );
        defer paged_feedback.deinit(alloc);
        try std.testing.expect(
            std.mem.find(u8, paged_feedback.items, "press enter to retry") != null,
        );
        var paged_title = try composeSessionMenuRow(
            alloc,
            paged_projection,
            2,
            100,
            row_budget,
            .en,
        );
        defer paged_title.deinit(alloc);
        try std.testing.expect(
            std.mem.find(u8, paged_title.items, "Selected session") != null,
        );
        var load_more = try composeSessionMenuRow(
            alloc,
            paged_projection,
            row_budget - 1,
            100,
            row_budget,
            .en,
        );
        defer load_more.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, load_more.items, "Load more") != null);
    }

    // Two rows with more pages and no failure: the selected session or the
    // selected action stays visible.
    var plain_paged = paged_projection;
    plain_paged.selection_failure = null;
    var selected_session = try composeSessionMenuRow(alloc, plain_paged, 1, 80, 2, .en);
    defer selected_session.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, selected_session.items, "Selected session") != null);
    try std.testing.expect(std.mem.find(u8, selected_session.items, "Load more") == null);

    plain_paged.selected_index = 1;
    var selected_load_more = try composeSessionMenuRow(alloc, plain_paged, 1, 80, 2, .en);
    defer selected_load_more.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, selected_load_more.items, "Load more") != null);
}

test "resume menu keeps shared-prefix session titles distinguishable when narrow" {
    const alloc = std.testing.allocator;
    const alpha = session_store.SessionSummary{
        .id = @constCast("alpha"),
        .workspace_root = @constCast("/workspace"),
        .title = @constCast("Shared production composer regression investigation session alpha"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    };
    const beta = session_store.SessionSummary{
        .id = @constCast("beta"),
        .workspace_root = @constCast("/workspace"),
        .title = @constCast("Shared production composer regression investigation session beta"),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = .literal("en"),
        .history_len = 1,
    };

    var alpha_row = try composeTitleRow(alloc, alpha, 0, true, .{}, 1, .{}, 64, .en, false);
    defer alpha_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, alpha_row.items, "Shared p") != null);
    try std.testing.expect(std.mem.find(u8, alpha_row.items, "n alpha") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(alpha_row.items) <= 64);

    var beta_row = try composeTitleRow(alloc, beta, 1, false, .{}, 1, .{}, 64, .en, false);
    defer beta_row.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, beta_row.items, "Shared p") != null);
    try std.testing.expect(std.mem.find(u8, beta_row.items, "on beta") != null);
    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(beta_row.items) <= 64);
}

test "resume menu metadata follows the widest matching title across windows" {
    const alloc = std.testing.allocator;
    const now_ms = 2 * std.time.ms_per_min;
    const summaries = [_]session_store.SessionSummary{
        .{
            .id = @constCast("alpha"),
            .workspace_root = @constCast("/workspace/alpha-worktree"),
            .title = @constCast("A"),
            .created_at_ms = 1,
            .updated_at_ms = std.time.ms_per_min,
            .conversation_language = .literal("en"),
            .history_len = 1,
        },
        .{
            .id = @constCast("long"),
            .workspace_root = @constCast("/workspace/long-worktree"),
            .title = @constCast("Longest title"),
            .created_at_ms = 1,
            .updated_at_ms = std.time.ms_per_min,
            .conversation_language = .literal("en"),
            .history_len = 100,
        },
    };
    const first_projection: SessionMenuProjection = .{
        .active = true,
        .load_state = .ready,
        .summaries = &summaries,
        .selected_index = 0,
        .now_ms = now_ms,
    };
    var first = try composeSessionMenuRow(alloc, first_projection, 2, 100, 3, .en);
    defer first.deinit(alloc);
    const first_workspace = std.mem.find(u8, first.items, "alpha-worktree") orelse
        return error.ExpectedFirstWorkspace;
    const first_turns = std.mem.find(u8, first.items, "1 turn") orelse
        return error.ExpectedFirstTurnCount;

    var second_projection = first_projection;
    second_projection.selected_index = 1;
    var second = try composeSessionMenuRow(alloc, second_projection, 2, 100, 3, .en);
    defer second.deinit(alloc);
    const second_workspace = std.mem.find(u8, second.items, "long-worktree") orelse
        return error.ExpectedSecondWorkspace;
    const second_turns = std.mem.find(u8, second.items, "100 turns") orelse
        return error.ExpectedSecondTurnCount;

    try std.testing.expectEqual(
        @as(usize, 19),
        display_width.visibleWidthIgnoringAnsi(first.items[0..first_workspace]),
    );
    try std.testing.expectEqual(
        display_width.visibleWidthIgnoringAnsi(first.items[0..first_workspace]),
        display_width.visibleWidthIgnoringAnsi(second.items[0..second_workspace]),
    );
    try std.testing.expectEqual(
        display_width.visibleWidthIgnoringAnsi(first.items[0..first_turns]),
        display_width.visibleWidthIgnoringAnsi(second.items[0..second_turns]),
    );
}

test "resume menu drops metadata before cutting a title across VT widths" {
    const alloc = std.testing.allocator;
    const long_title = "Investigate an extremely long terminal rendering regression while preserving the session metadata columns at every supported width";
    const short_title = "Fix the retry loop backoff";
    const cases = [_]struct {
        title: []const u8,
        width: u16,
        expect_metadata: bool,
        expect_full_title: bool,
    }{
        .{ .title = long_title, .width = 40, .expect_metadata = false, .expect_full_title = false },
        .{ .title = long_title, .width = 120, .expect_metadata = false, .expect_full_title = false },
        .{ .title = long_title, .width = 220, .expect_metadata = true, .expect_full_title = true },
        .{ .title = short_title, .width = 70, .expect_metadata = true, .expect_full_title = true },
        .{ .title = short_title, .width = 40, .expect_metadata = false, .expect_full_title = true },
    };

    for (cases) |case| {
        const summaries = [_]session_store.SessionSummary{.{
            .id = @constCast("one"),
            .workspace_root = @constCast("/workspace/inline-core-menus"),
            .title = @constCast(case.title),
            .created_at_ms = 1,
            .updated_at_ms = std.time.ms_per_min,
            .conversation_language = .literal("en"),
            .history_len = 100,
        }};
        const projection: SessionMenuProjection = .{
            .active = true,
            .load_state = .ready,
            .summaries = &summaries,
            .now_ms = 2 * std.time.ms_per_min,
        };
        var row = try composeSessionMenuRow(alloc, projection, 2, case.width, 3, .en);
        defer row.deinit(alloc);
        var grid = try vt_emulator.Grid.init(alloc, case.width, 1);
        defer grid.deinit();
        try grid.feed(row.items);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(alloc);
        try grid.rowTextTrimmed(1, &text);
        // Workspace, age and turn count appear together or not at all.
        const has_workspace = std.mem.find(u8, text.items, "inline-core-menus") != null;
        try std.testing.expectEqual(case.expect_metadata, has_workspace);
        try std.testing.expectEqual(has_workspace, std.mem.find(u8, text.items, "100 turns") != null);
        try std.testing.expectEqual(case.expect_full_title, std.mem.find(u8, text.items, case.title) != null);
        if (!case.expect_full_title) try std.testing.expect(std.mem.find(u8, text.items, "…") != null);
    }
}

fn sessionTitle(summary: session_store.SessionSummary, locale: i18n.Locale) []const u8 {
    return session_display_metadata.displayTitle(locale, session_display_metadata.Title.fromOptional(summary.title));
}

fn relativeActivityAgeCompact(buf: []u8, updated_at_ms: i64, now_ms: i64, locale: i18n.Locale) []const u8 {
    const delta_ms = @max(0, now_ms - updated_at_ms);
    if (delta_ms < std.time.ms_per_min) return footer_text.text(locale, .now);
    if (delta_ms < std.time.ms_per_hour) return footer_text.bufPrint(buf, locale, .d_m, .{@divFloor(delta_ms, std.time.ms_per_min)}) catch footer_text.text(locale, .recently);
    if (delta_ms < std.time.ms_per_day) return footer_text.bufPrint(buf, locale, .d_h, .{@divFloor(delta_ms, std.time.ms_per_hour)}) catch footer_text.text(locale, .recently);
    return footer_text.bufPrint(buf, locale, .d_d, .{@divFloor(delta_ms, std.time.ms_per_day)}) catch footer_text.text(locale, .recently);
}

test "i18n resume metadata uses translated display widths and raw user titles" {
    const alloc = std.testing.allocator;
    const summaries = [_]session_store.SessionSummary{.{
        .id = @constCast("raw-session-id"),
        .workspace_root = @constCast("/tmp/raw-workspace"),
        .title = @constCast("Untitled session"),
        .created_at_ms = 1,
        .updated_at_ms = 1_000,
        .conversation_language = .literal("en"),
        .history_len = 12,
    }};
    const projection: SessionMenuProjection = .{ .active = true, .load_state = .ready, .summaries = &summaries, .now_ms = 1_000 + 8 * std.time.ms_per_min };
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        var wide = try composeSessionMenuRow(alloc, projection, 2, 160, 3, locale);
        defer wide.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, wide.items, "Untitled session") != null);
        var count_buf: [32]u8 = undefined;
        try std.testing.expect(std.mem.find(u8, wide.items, sessionTurnsText(&count_buf, 12, locale)) != null);
        for ([_]u16{ 1, 9, 24, 48, 80 }) |width| {
            var row = try composeSessionMenuRow(alloc, projection, 2, width, 3, locale);
            defer row.deinit(alloc);
            try std.testing.expect(std.unicode.utf8ValidateSlice(row.items));
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        }
    }
}

test "resume header exposes the live query above the compact empty state" {
    const alloc = std.testing.allocator;
    const projection: SessionMenuProjection = .{ .active = true, .load_state = .ready, .query = "absent" };
    var header = try composeSessionMenuRow(alloc, projection, 0, 80, 2, .en);
    defer header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, header.items, "absent") != null);
    try std.testing.expect(std.mem.find(u8, header.items, "Current workspace") == null);
}
