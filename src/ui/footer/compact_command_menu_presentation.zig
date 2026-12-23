const footer_text = @import("../../core/i18n/messages/ui_footer_menu.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const std = @import("std");
const usage_report = @import("../../core/session/usage_report.zig");
const display_width = @import("../../core/shared/display_width.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const workspace_access = @import("../../core/workspace/workspace_access.zig");
const workspace_menu = @import("../../core/workspace/workspace_menu.zig");
const render_input = @import("render_input.zig");
const picker_presentation = @import("picker_presentation.zig");
const paper = @import("paper.zig");
const selection_motion = @import("selection_motion.zig");
const shared_theme = @import("../../core/shared/theme.zig");

const Allocator = std.mem.Allocator;
const CompactCommandMenuProjection = render_input.CompactCommandMenuProjection;

const column_gap: usize = 4;
const max_usage_model_rows: usize = 20;
const workspace_pinned_rows = 5;
/// Side-agent ledgers shown below the session totals, in row order.
const usage_origins = [_]usage_report.FeatureOrigin{ .planner, .review, .retro, .dream, .comic };

pub fn desiredRowCount(projection: CompactCommandMenuProjection, width: u16, locale: i18n.Locale) u16 {
    const count: usize = switch (projection) {
        .usage => |usage| usageDesiredRowCount(usage, width, locale),
        .workspace => |workspace| workspace_pinned_rows +
            workspace_menu.State.rowCount(workspace.entries),
    };
    return std.math.cast(u16, count) orelse std.math.maxInt(u16);
}

pub noinline fn composeCompactCommandMenuRow(
    alloc: Allocator,
    projection: CompactCommandMenuProjection,
    row_index: u16,
    visible_rows: u16,
    width: u16,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !std.ArrayList(u8) {
    const empty: std.ArrayList(u8) = .empty;
    if (width == 0 or row_index >= visible_rows) return empty;
    return switch (projection) {
        .usage => |usage| composeUsageRow(alloc, usage, row_index, visible_rows, width, locale, tint),
        .workspace => |workspace| composeWorkspaceRow(alloc, workspace, row_index, visible_rows, width, locale, tint),
    };
}

const UsageOverviewMode = enum {
    wide,
    medium,
    narrow,
};

const UsageLayout = struct {
    overview_mode: UsageOverviewMode,
    overview_start: usize,
    overview_rows: usize,
    origins_start: usize,
    activity_start: ?usize,
    models_header: usize,
    model_columns: ?usize,
    model_start: usize,
};

/// Models table geometry in display cells. A zero numeric width means that
/// column is dropped whole at this terminal width.
const UsageModelColumns = struct {
    slot: usize,
    name: usize,
    gap: usize,
    tokens: usize,
    share: usize,
    spend: usize,
    share_meter: usize = 0,
};

/// Model names keep this many cells before an optional column is shown.
const usage_model_name_floor: usize = 24;

const UsageOverviewColumns = struct {
    second: usize,
    third: usize,
};

fn usageDesiredRowCount(
    projection: render_input.UsageMenuProjection,
    width: u16,
    locale: i18n.Locale,
) usize {
    const snapshot = projection.snapshot orelse return 2;
    if (snapshot.totals == null) {
        const activity_rows: usize = if (snapshot.session_activity != null) 3 else 0;
        return 2 + usageOriginCount(snapshot.*) + activity_rows;
    }
    const model_rows = @min(snapshot.models.len, max_usage_model_rows) +
        @intFromBool(projection.expanded_model != null);
    return usageLayout(snapshot.*, width, locale).model_start + @max(model_rows, 1);
}

fn composeUsageRow(
    alloc: Allocator,
    projection: render_input.UsageMenuProjection,
    row_index: u16,
    visible_rows: u16,
    width: u16,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !std.ArrayList(u8) {
    const empty: std.ArrayList(u8) = .empty;
    if (visible_rows == 1) {
        return composeUsagePriorityRow(alloc, projection, width, locale, tint);
    }
    if (row_index == 0) {
        const position: ?picker_presentation.MenuPosition = blk: {
            if (visible_rows < 3 or visible_rows > 4) break :blk null;
            const snapshot = projection.snapshot orelse break :blk null;
            const start = usageModelAreaStart(snapshot.*, visible_rows, width, locale) orelse break :blk null;
            // A short window has no separate model folio.
            const window = usageModelWindow(projection, snapshot.models.len, visible_rows -| start);
            break :blk picker_presentation.menuPosition(window.start, window.end - window.start, snapshot.models.len);
        };
        return composeUsageHeaderRow(alloc, projection.scope, projection.panel_reveal, width, locale, visible_rows <= 2, position);
    }
    const snapshot = projection.snapshot orelse {
        if (row_index != 1) return empty;
        return picker_presentation.composeCallout(
            alloc,
            .{
                .text = if (projection.refresh_error != null)
                    footer_text.text(locale, .usage_unavailable_press_r_to_retry)
                else
                    footer_text.text(locale, .loading_usage),
                .tone = .info,
                .glyph_override = if (projection.refresh_error == null) projection.loading_spinner else null,
            },
            width,
        );
    };
    const totals = snapshot.totals orelse {
        if (row_index == 1) {
            return composeUsageStatusRow(alloc, projection, snapshot.*, width, locale);
        }
        var origin_row: usize = 2;
        for (usage_origins) |origin| {
            const aggregate = snapshot.origins.get(origin);
            if (!aggregate.hasUsage()) continue;
            if (row_index == origin_row) {
                return composeUsageOriginRow(alloc, origin, aggregate, width, locale);
            }
            origin_row += 1;
        }
        const activity = snapshot.session_activity orelse return empty;
        return (try composeCompactSessionActivityRow(
            alloc,
            activity,
            row_index,
            origin_row,
            width,
            locale,
        )) orelse empty;
    };
    _ = totals;
    const layout = usageLayout(snapshot.*, width, locale);
    if (visible_rows < layout.model_start + 1) {
        return composeConstrainedUsageRow(
            alloc,
            projection,
            snapshot.*,
            row_index,
            visible_rows,
            width,
            locale,
            tint,
        );
    }
    if (row_index == 1) return composeUsageStatusRow(alloc, projection, snapshot.*, width, locale);
    if (row_index >= layout.overview_start and
        row_index < layout.overview_start + layout.overview_rows)
    {
        return composeUsageOverviewRow(
            alloc,
            snapshot.*,
            layout.overview_mode,
            row_index - layout.overview_start,
            width,
            locale,
        );
    }
    var origin_row = layout.origins_start;
    for (usage_origins) |origin| {
        const aggregate = snapshot.origins.get(origin);
        if (!aggregate.hasUsage()) continue;
        if (row_index == origin_row) {
            return composeUsageOriginRow(alloc, origin, aggregate, width, locale);
        }
        origin_row += 1;
    }
    if (layout.activity_start) |activity_start| {
        if (try composeCompactSessionActivityRow(
            alloc,
            snapshot.session_activity.?,
            row_index,
            activity_start,
            width,
            locale,
        )) |row| return row;
    }

    if (row_index == layout.models_header) {
        const window = usageModelWindow(projection, snapshot.models.len, @as(usize, visible_rows) -| layout.model_start);
        const position = picker_presentation.menuPosition(window.start, window.end - window.start, snapshot.models.len);
        return composeUsageModelsHeader(alloc, snapshot.models.len, width, locale, position);
    }
    if (layout.model_columns) |column_row| {
        if (row_index == column_row) {
            return composeUsageModelColumnHeader(alloc, snapshot.*, width, locale);
        }
    }
    if (row_index < layout.model_start) return empty;
    if (snapshot.models.len == 0) {
        if (row_index != layout.model_start) return empty;
        return picker_presentation.composeMenuStateRow(
            alloc,
            footer_text.text(locale, .no_model_usage_in_this_scope),
            width,
        );
    }
    return composeUsageModelRow(
        alloc,
        projection,
        snapshot.*,
        @as(usize, row_index) - layout.model_start,
        @as(usize, visible_rows) -| layout.model_start,
        width,
        locale,
        tint,
    );
}

fn composeUsagePriorityRow(
    alloc: Allocator,
    projection: render_input.UsageMenuProjection,
    width: u16,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !std.ArrayList(u8) {
    const snapshot = projection.snapshot orelse return picker_presentation.composeMenuStateRow(
        alloc,
        if (projection.refresh_error != null)
            footer_text.text(locale, .usage_unavailable_press_r_to_retry)
        else
            footer_text.text(locale, .loading_usage),
        width,
    );
    if (snapshot.totals != null and snapshot.models.len > 0) {
        return composeUsageModelRow(
            alloc,
            projection,
            snapshot.*,
            0,
            1,
            width,
            locale,
            tint,
        );
    }
    return composeUsageStatusRow(alloc, projection, snapshot.*, width, locale);
}

fn composeUsageHeaderRow(
    alloc: Allocator,
    active_scope: usage_report.Scope,
    reveal: selection_motion.PanelReveal,
    width: u16,
    locale: i18n.Locale,
    cramped: bool,
    position: ?picker_presentation.MenuPosition,
) !std.ArrayList(u8) {
    const scopes = [_]usage_report.Scope{ .days_30, .days_7, .hours_24, .session };
    var labels: [scopes.len][]const u8 = undefined;
    var active: usize = 0;
    for (scopes, &labels, 0..) |scope, *label, index| {
        label.* = usageScopeLabel(scope, locale);
        if (scope == active_scope) active = index;
    }
    const title = footer_text.text(locale, .usage);
    var short_buf: [96]u8 = undefined;
    var pos_buf: [48]u8 = undefined;
    return picker_presentation.composeFolio(alloc, .{
        .title = if (cramped) std.fmt.bufPrint(&short_buf, "{s} · {s}", .{ title, labels[active] }) catch title else title,
        .tabs = &labels,
        .active_tab = active,
        .meta = picker_presentation.formatMenuPosition(&pos_buf, position),
        .reveal = reveal,
        .cramped = cramped,
    }, width);
}

fn composeConstrainedUsageRow(
    alloc: Allocator,
    projection: render_input.UsageMenuProjection,
    snapshot: usage_report.Snapshot,
    row_index: u16,
    visible_rows: u16,
    width: u16,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !std.ArrayList(u8) {
    const empty: std.ArrayList(u8) = .empty;
    const model_start = constrainedUsageModelStart(visible_rows);
    if (row_index == 1 and row_index < model_start) {
        return composeUsageStatusRow(alloc, projection, snapshot, width, locale);
    }
    if (row_index == 2 and row_index < model_start) {
        return composeUsageCompactSummaryRow(alloc, snapshot, width, locale);
    }
    if (row_index == 3 and row_index < model_start) {
        const window = usageModelWindow(projection, snapshot.models.len, visible_rows -| model_start);
        return composeUsageModelsHeader(alloc, snapshot.models.len, width, locale, picker_presentation.menuPosition(window.start, window.end - window.start, snapshot.models.len));
    }
    if (row_index < model_start) return empty;
    if (snapshot.models.len == 0) return composeUsageStatusRow(alloc, projection, snapshot, width, locale);
    return composeUsageModelRow(
        alloc,
        projection,
        snapshot,
        row_index - model_start,
        visible_rows - model_start,
        width,
        locale,
        tint,
    );
}

fn composeUsageCompactSummaryRow(
    alloc: Allocator,
    snapshot: usage_report.Snapshot,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const totals = snapshot.totals.?;
    var token_buf: [32]u8 = undefined;
    var spend_buf: [32]u8 = undefined;
    var buf: [96]u8 = undefined;
    const summary = try footer_text.bufPrint(
        &buf,
        locale,
        .s_tokens_s,
        .{
            formatCompactUnsigned(&token_buf, totals.total_tokens),
            formatMoney(&spend_buf, totals),
        },
    );
    return composeUsageFactRow(alloc, summary, width);
}

fn composeCompactSessionActivityRow(
    alloc: Allocator,
    activity: usage_report.SessionActivity,
    row_index: u16,
    activity_start: usize,
    width: u16,
    locale: i18n.Locale,
) !?std.ArrayList(u8) {
    if (row_index == activity_start) {
        return try picker_presentation.composeFolio(alloc, .{ .title = footer_text.text(locale, .session_activity) }, width);
    }
    var api_buf: [32]u8 = undefined;
    var wall_buf: [32]u8 = undefined;
    var row_buf: [128]u8 = undefined;
    if (row_index == activity_start + 1) {
        const text = try footer_text.bufPrint(
            &row_buf,
            locale,
            .api_s_wall_s,
            .{
                if (activity.api_duration_complete)
                    formatDuration(&api_buf, activity.api_duration_ms, locale)
                else
                    footer_text.text(locale, .unavailable),
                if (activity.wall_duration_complete)
                    formatDuration(&wall_buf, activity.wall_duration_ms, locale)
                else
                    footer_text.text(locale, .unavailable),
            },
        );
        return try composeUsageFactRow(alloc, text, width);
    }
    if (row_index == activity_start + 2) {
        const text = if (activity.code_complete)
            try footer_text.bufPrint(
                &row_buf,
                locale,
                .code_d_d,
                .{ activity.lines_added, activity.lines_removed },
            )
        else
            footer_text.text(locale, .code_activity_unavailable);
        return try composeUsageFactRow(alloc, text, width);
    }
    return null;
}

/// Facts under a usage section label sit two cells in, like the overview.
fn composeUsageFactRow(alloc: Allocator, text: []const u8, width: u16) !std.ArrayList(u8) {
    return composeStyledRow(alloc, text, width, .muted, paper.sheet_inset);
}

fn composeUsageStatusRow(
    alloc: Allocator,
    projection: render_input.UsageMenuProjection,
    snapshot: usage_report.Snapshot,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const status = if (projection.refresh_error != null)
        footer_text.text(locale, .refresh_failed_showing_previous_data)
    else if (snapshot.coverage == .not_started)
        footer_text.text(locale, .tracking_has_not_started)
    else if (snapshot.coverage == .partial or snapshot.completeness != .complete)
        if (width < 48) footer_text.text(locale, .partial_data) else footer_text.text(locale, .partial_data_some_usage_may_be_missing)
    else
        footer_text.text(locale, .local_reirin_activity);
    var status_buf: [512]u8 = undefined;
    const text = if (snapshot.history_turns) |turns| blk: {
        const copy = @import("../../core/i18n/messages/output.zig");
        var buf: [256]u8 = undefined;
        const count = try copy.bufPrint(&buf, locale, .usage_session_turns, .{turns});
        break :blk try std.fmt.bufPrint(&status_buf, "{s}  ·  {s}", .{ std.mem.trimEnd(u8, count, "\n"), status });
    } else status;
    const tone: paper.InlineCallout.Tone = if (projection.refresh_error != null) .warning else .muted;
    const context = projection.context orelse return picker_presentation.composeCallout(alloc, .{ .text = text, .tone = tone }, width);
    if (context.capacity == 0) return picker_presentation.composeCallout(alloc, .{ .text = text, .tone = tone }, width);

    var used_buf: [32]u8 = undefined;
    var total_buf: [32]u8 = undefined;
    var context_buf: [96]u8 = undefined;
    const label = try std.fmt.bufPrint(&context_buf, "{s} {s}/{s}", .{
        @import("../../core/i18n/messages/ui_picker_menus.zig").text(locale, .context),
        formatCompactUnsigned(&used_buf, context.used),
        formatCompactUnsigned(&total_buf, context.capacity),
    });
    const meter_cells = 8;
    const gap = picker_presentation.value_separator.len;
    const needed = paper.sheet_inset + paper.InlineCallout.glyph_cells + display_width.visibleWidth(text) + gap + meter_cells + gap + display_width.visibleWidth(label);
    if (needed >= width) return picker_presentation.composeCallout(alloc, .{ .text = text, .tone = tone }, width);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    try (paper.InlineCallout{ .text = text, .tone = tone }).write(&row);
    try row.padToColumn(row.edge() - meter_cells - gap - display_width.visibleWidth(label));
    try (paper.CompactMeter{
        .width = meter_cells,
        .filled_halves = scaledHalves(usageShareHalves(context.used, context.capacity, meter_cells), projection.bar_fill_permille),
    }).write(&row);
    try row.inset(gap);
    try row.appendRole(.muted, label);
    return out.toArrayList();
}

fn composeUsageModelRow(
    alloc: Allocator,
    projection: render_input.UsageMenuProjection,
    snapshot: usage_report.Snapshot,
    display_row: usize,
    visible_rows: usize,
    width: u16,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !std.ArrayList(u8) {
    const window = usageModelWindow(projection, snapshot.models.len, visible_rows);
    const selected = @min(projection.selected_model, snapshot.models.len -| 1);
    var logical_row: usize = 0;
    for (window.start..window.end) |model_index| {
        if (logical_row == display_row) {
            const model = snapshot.models[model_index];
            var encoded = try encodeIfNeeded(alloc, model.model);
            defer if (encoded) |*safe| safe.deinit(alloc);
            const choice: paper.SelectionRow = .{ .label = if (encoded) |safe| safe.bytes else model.model, .selected = model_index == selected, .row_index = model_index, .tint = tint };
            return composeUsageModelSummaryRow(
                alloc,
                snapshot,
                model,
                choice,
                projection.bar_fill_permille,
                width,
                locale,
            );
        }
        logical_row += 1;
        if (projection.expanded_model == model_index) {
            if (logical_row == display_row) {
                const totals = snapshot.models[model_index].totals;
                var detail_buf: [256]u8 = undefined;
                return composeUsageModelDetailRow(
                    alloc,
                    formatUsageModelDetail(&detail_buf, totals, locale),
                    width,
                );
            }
            logical_row += 1;
        }
        if (logical_row > display_row) return .empty;
    }
    return .empty;
}

fn usageModelWindow(projection: render_input.UsageMenuProjection, count: usize, visible_rows: usize) struct { start: usize, end: usize } {
    if (count == 0) return .{ .start = 0, .end = 0 };
    const selected = @min(projection.selected_model, count - 1);
    const visible = @min(count, max_usage_model_rows, @max(visible_rows -| @intFromBool(projection.expanded_model != null), 1));
    const start = @min(@max(@min(projection.model_window_start, selected), selected -| (visible - 1)), count - visible);
    return .{ .start = start, .end = start + visible };
}

pub fn usageVisibleModelItems(
    projection: render_input.UsageMenuProjection,
    visible_rows: u16,
    width: u16,
    locale: i18n.Locale,
) u16 {
    const snapshot = projection.snapshot orelse return 0;
    if (snapshot.models.len == 0) return 0;
    const model_start = usageModelAreaStart(snapshot.*, visible_rows, width, locale) orelse return 0;
    const model_area_rows = @as(usize, visible_rows) -| model_start;
    if (model_area_rows == 0) return 0;
    return @intCast(@min(
        snapshot.models.len,
        max_usage_model_rows,
        @max(
            model_area_rows -| @intFromBool(projection.expanded_model != null),
            1,
        ),
    ));
}

fn usageModelAreaStart(
    snapshot: usage_report.Snapshot,
    visible_rows: u16,
    width: u16,
    locale: i18n.Locale,
) ?usize {
    if (snapshot.totals == null) return null;
    if (visible_rows == 1) return 0;
    const natural = usageLayout(snapshot, width, locale).model_start;
    if (visible_rows < natural + 1) return constrainedUsageModelStart(visible_rows);
    return natural;
}

fn constrainedUsageModelStart(visible_rows: u16) usize {
    if (visible_rows <= 4) return visible_rows -| 1;
    return 4;
}

fn usageOriginCount(snapshot: usage_report.Snapshot) usize {
    var count: usize = 0;
    for (usage_origins) |origin| {
        count += @intFromBool(snapshot.origins.get(origin).hasUsage());
    }
    return count;
}

fn usageLayout(snapshot: usage_report.Snapshot, width: u16, locale: i18n.Locale) UsageLayout {
    const totals = snapshot.totals.?;
    const overview_mode: UsageOverviewMode = if (width >= 110 and usageOverviewColumns(totals, width, locale) != null)
        .wide
    else if (width >= 48)
        .medium
    else
        .narrow;
    const overview_start: usize = if (overview_mode == .narrow) 2 else 3;
    const overview_rows: usize = if (overview_mode == .narrow) 2 else 3;
    var cursor = overview_start + overview_rows;
    const origins_start = cursor;
    cursor += usageOriginCount(snapshot);
    var activity_start: ?usize = null;
    if (snapshot.session_activity != null) {
        if (overview_mode != .narrow) cursor += 1;
        activity_start = cursor;
        cursor += 3;
    }
    if (overview_mode != .narrow) cursor += 1;
    const models_header = cursor;
    cursor += 1;
    const model_columns = if (snapshot.models.len > 0 and usageModelColumns(snapshot, width, locale).spend > 0) blk: {
        const row = cursor;
        cursor += 1;
        break :blk row;
    } else null;
    return .{
        .overview_mode = overview_mode,
        .overview_start = overview_start,
        .overview_rows = overview_rows,
        .origins_start = origins_start,
        .activity_start = activity_start,
        .models_header = models_header,
        .model_columns = model_columns,
        .model_start = cursor,
    };
}

fn composeUsageOverviewRow(
    alloc: Allocator,
    snapshot: usage_report.Snapshot,
    mode: UsageOverviewMode,
    display_row: usize,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const totals = snapshot.totals.?;
    var first_buf: [64]u8 = undefined;
    var second_buf: [64]u8 = undefined;
    var third_buf: [64]u8 = undefined;
    const cells = usageOverviewCells(
        totals,
        mode,
        display_row,
        &first_buf,
        &second_buf,
        &third_buf,
        locale,
    );
    if (mode == .wide) {
        return composeUsageMetricColumns(
            alloc,
            cells,
            usageOverviewColumns(totals, width, locale).?,
            width,
        );
    }
    const gap = picker_presentation.value_separator;
    var row_buf: [192]u8 = undefined;
    const text = if (cells[2].len > 0)
        try std.fmt.bufPrint(&row_buf, "{s}" ++ gap ++ "{s}" ++ gap ++ "{s}", .{ cells[0], cells[1], cells[2] })
    else if (cells[1].len > 0)
        try std.fmt.bufPrint(&row_buf, "{s}" ++ gap ++ "{s}", .{ cells[0], cells[1] })
    else
        cells[0];
    return composeUsageFactRow(alloc, text, width);
}

/// Side agents retain their own ledgers, separate from session totals. Missing
/// measurements keep tokens unknown independently of missing pricing.
fn composeUsageOriginRow(
    alloc: Allocator,
    origin: usage_report.FeatureOrigin,
    aggregate: usage_report.OriginUsage,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const totals = try aggregate.totals();
    var token_buf: [64]u8 = undefined;
    var spend_buf: [64]u8 = undefined;
    var request_buf: [64]u8 = undefined;
    var row_buf: [256]u8 = undefined;
    const label = switch (origin) {
        .planner => footer_text.text(locale, .planner),
        .review => footer_text.text(locale, .review),
        .retro => footer_text.text(locale, .retro),
        .dream => i18n.app_commands.text(locale, .plan_label),
        .comic => i18n.app_commands.text(locale, .comic_label),
        else => unreachable,
    };
    const tokens_known = aggregate.invocation_count == aggregate.unbilled_count + aggregate.settled.request_count and
        (!aggregate.incomplete or aggregate.settled.request_count > 0 or aggregate.unbilled_count > 0);
    const tokens = if (tokens_known)
        formatTokenLabel(&token_buf, totals.total_tokens, footer_text.text(locale, .tokens), locale)
    else
        footer_text.text(locale, .tokens_unknown);
    const spend = if (aggregate.costComplete())
        formatMoneyLabel(&spend_buf, totals, footer_text.text(locale, .spent), locale)
    else
        footer_text.text(locale, .spend_unknown);
    const gap = picker_presentation.value_separator;
    const text = try (if (aggregate.incomplete)
        std.fmt.bufPrint(&row_buf, "{s}" ++ gap ++ "{s}" ++ gap ++ "{s}", .{ label, tokens, spend })
    else
        std.fmt.bufPrint(&row_buf, "{s}" ++ gap ++ "{s}" ++ gap ++ "{s}" ++ gap ++ "{s}", .{
            label,
            tokens,
            spend,
            formatRequestLabel(&request_buf, aggregate.invocation_count, locale),
        }));
    return composeUsageFactRow(alloc, text, width);
}

fn usageOverviewCells(
    totals: usage_report.Totals,
    mode: UsageOverviewMode,
    row: usize,
    first: *[64]u8,
    second: *[64]u8,
    third: *[64]u8,
    locale: i18n.Locale,
) [3][]const u8 {
    if (mode == .narrow) {
        return switch (row) {
            0 => .{
                formatTokenLabel(first, totals.total_tokens, footer_text.text(locale, .tokens), locale),
                formatMoney(second, totals),
                "",
            },
            else => .{
                formatRequestLabel(third, totals.request_count, locale),
                "",
                "",
            },
        };
    }
    return switch (row) {
        0 => .{
            formatTokenLabel(first, totals.total_tokens, footer_text.text(locale, .tokens), locale),
            formatMoneyLabel(second, totals, footer_text.text(locale, .spent), locale),
            formatRequestLabel(third, totals.request_count, locale),
        },
        1 => .{
            formatTokenLabel(first, totals.input_tokens, footer_text.text(locale, .input), locale),
            formatTokenLabel(second, totals.output_tokens, footer_text.text(locale, .output), locale),
            if (totals.reasoning_tokens) |value|
                formatTokenLabel(third, value, footer_text.text(locale, .reasoning), locale)
            else
                footer_text.text(locale, .reasoning_unavailable),
        },
        else => .{
            formatTokenLabel(first, totals.cache_read_tokens, footer_text.text(locale, .cache_read), locale),
            formatTokenLabel(second, totals.cache_write_tokens, footer_text.text(locale, .cache_write), locale),
            "",
        },
    };
}

fn usageOverviewColumns(
    totals: usage_report.Totals,
    width: u16,
    locale: i18n.Locale,
) ?UsageOverviewColumns {
    var first_width: usize = 0;
    var second_width: usize = 0;
    var third_width: usize = 0;
    for (0..3) |row| {
        var first: [64]u8 = undefined;
        var second: [64]u8 = undefined;
        var third: [64]u8 = undefined;
        const cells = usageOverviewCells(totals, .wide, row, &first, &second, &third, locale);
        first_width = @max(first_width, display_width.visibleWidth(cells[0]));
        second_width = @max(second_width, display_width.visibleWidth(cells[1]));
        third_width = @max(third_width, display_width.visibleWidth(cells[2]));
    }
    const indent: usize = if (width <= 2) 0 else 2;
    const second = indent + first_width + column_gap;
    const third = second + second_width + column_gap;
    if (third + third_width > @as(usize, width) -| @intFromBool(width > 1)) return null;
    return .{ .second = second, .third = third };
}

fn composeUsageMetricColumns(
    alloc: Allocator,
    cells: [3][]const u8,
    columns: UsageOverviewColumns,
    width: u16,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    try row.inset(paper.sheet_inset);
    try row.appendEllipsized(.muted, cells[0], columns.second -| row.column -| 1);
    try row.padToColumn(columns.second);
    try row.appendEllipsized(.muted, cells[1], columns.third -| columns.second -| 1);
    if (cells[2].len > 0) {
        try row.padToColumn(columns.third);
        try row.appendEllipsized(.muted, cells[2], row.remaining());
    }
    return out.toArrayList();
}

fn composeUsageModelsHeader(
    alloc: Allocator,
    model_count: usize,
    width: u16,
    locale: i18n.Locale,
    position: ?picker_presentation.MenuPosition,
) !std.ArrayList(u8) {
    var buf: [64]u8 = undefined;
    const text = if (width < 48)
        footer_text.text(locale, .models)
    else
        try footer_text.bufPrint(&buf, locale, .models_d, .{model_count});
    var pos_buf: [48]u8 = undefined;
    return picker_presentation.composeFolio(alloc, .{ .title = text, .meta = picker_presentation.formatMenuPosition(&pos_buf, position) }, width);
}

fn composeUsageModelColumnHeader(
    alloc: Allocator,
    snapshot: usage_report.Snapshot,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const columns = usageModelColumns(snapshot, width, locale);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    try row.inset(columns.slot);
    try row.appendEllipsized(.muted, footer_text.text(locale, .model), columns.name);
    try appendUsageNumericCells(&row, .{
        footer_text.text(locale, .tokens_57),
        footer_text.text(locale, .share),
        footer_text.text(locale, .spend),
    }, columns, null);
    return out.toArrayList();
}

fn composeUsageModelSummaryRow(
    alloc: Allocator,
    snapshot: usage_report.Snapshot,
    model: usage_report.ModelUsage,
    choice: paper.SelectionRow,
    bar_fill_permille: ?u16,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const columns = usageModelColumns(snapshot, width, locale);
    var token_buf: [32]u8 = undefined;
    var share_buf: [32]u8 = undefined;
    var spend_buf: [32]u8 = undefined;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    if (columns.slot > 0) try choice.writeLead(&row);
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    try row.appendEllipsizedRaw(choice.labelStyle(&style_buf), choice.label, columns.name);
    const total = snapshot.totals.?.total_tokens;
    const tokens = model.totals.total_tokens;
    try appendUsageNumericCells(&row, .{
        formatCompactUnsigned(&token_buf, tokens),
        formatUsageShare(&share_buf, tokens, total),
        formatMoney(&spend_buf, model.totals),
    }, columns, if (total > 0) scaledHalves(usageShareHalves(tokens, total, columns.share_meter), bar_fill_permille) else null);
    return out.toArrayList();
}

/// Tertiary numeric cells, each right-aligned to the end of its column.
fn appendUsageNumericCells(
    row: *paper.RowBuilder,
    cells: [3][]const u8,
    columns: UsageModelColumns,
    share_halves: ?usize,
) !void {
    const widths = [3]usize{ columns.tokens, columns.share, columns.spend };
    var column_end = columns.slot + columns.name;
    for (cells, widths, 0..) |cell, cell_width, index| {
        if (cell_width == 0) continue;
        column_end += columns.gap + cell_width;
        try row.padToColumn(column_end - display_width.visibleWidth(cell));
        try row.appendRole(.muted, cell);
        if (index == 1 and columns.share_meter > 0) {
            if (share_halves) |halves| {
                try row.padToColumn(column_end + columns.gap);
                try (paper.CompactMeter{ .width = columns.share_meter, .filled_halves = halves }).write(row);
            }
            column_end += columns.gap + columns.share_meter;
        }
    }
}

fn usageShareHalves(tokens: u64, total: u64, width: usize) usize {
    return @intCast((@as(u128, @min(tokens, total)) * width * 2 + total / 2) / total);
}

fn scaledHalves(target: usize, permille: ?u16) usize {
    const p = permille orelse return target;
    if (p >= 1000) return target;
    return @intCast((@as(u64, target) * p + 500) / 1000);
}

/// Expanded model facts are nested detail: four cells in, tertiary.
fn composeUsageModelDetailRow(alloc: Allocator, detail: []const u8, width: u16) !std.ArrayList(u8) {
    return composeStyledRow(alloc, detail, width, .muted, if (width > 8) 2 * paper.sheet_inset else 0);
}

/// Every column is measured over all models, so moving the selection or
/// scrolling never shifts one. Share drops first, then tokens; spend stays
/// longest because it answers what the scope cost. The value gap narrows
/// from four cells to two before any column drops.
fn usageModelColumns(
    snapshot: usage_report.Snapshot,
    width: u16,
    locale: i18n.Locale,
) UsageModelColumns {
    const total: usize = @as(usize, width) -| @intFromBool(width > 1);
    const slot: usize = if (total > paper.SelectionRow.caret_cells) paper.SelectionRow.caret_cells else 0;
    var longest_model = display_width.visibleWidth(footer_text.text(locale, .model));
    var token_width = display_width.visibleWidth(footer_text.text(locale, .tokens_57));
    var share_width = display_width.visibleWidth(footer_text.text(locale, .share));
    var spend_width = display_width.visibleWidth(footer_text.text(locale, .spend));
    for (snapshot.models) |model| {
        longest_model = @max(longest_model, text_utils.terminalSafeVisibleWidth(model.model));
        var token_buf: [32]u8 = undefined;
        var share_buf: [32]u8 = undefined;
        var spend_buf: [32]u8 = undefined;
        token_width = @max(token_width, display_width.visibleWidth(formatCompactUnsigned(&token_buf, model.totals.total_tokens)));
        share_width = @max(share_width, display_width.visibleWidth(formatUsageShare(&share_buf, model.totals.total_tokens, snapshot.totals.?.total_tokens)));
        spend_width = @max(spend_width, display_width.visibleWidth(formatMoney(&spend_buf, model.totals)));
    }
    const kept = [_][3]bool{ .{ true, true, true }, .{ true, false, true }, .{ false, false, true } };
    for (kept) |keep| {
        for ([_]usize{ column_gap, picker_presentation.value_separator.len }) |gap| {
            const tokens: usize = if (keep[0]) token_width else 0;
            const share: usize = if (keep[1]) share_width else 0;
            const spend: usize = if (keep[2]) spend_width else 0;
            const fixed = tokens + share + spend +
                gap * (@as(usize, @intFromBool(keep[0])) + @intFromBool(keep[1]) + @intFromBool(keep[2]));
            if (slot + @min(longest_model, usage_model_name_floor) + fixed > total) continue;
            const meter: usize = if (keep[1] and total >= slot + longest_model + fixed + gap + 8) 8 else 0;
            return .{
                .slot = slot,
                .name = @min(longest_model, total - slot - fixed),
                .gap = gap,
                .tokens = tokens,
                .share = share,
                .share_meter = meter,
                .spend = spend,
            };
        }
    }
    return .{ .slot = slot, .name = total -| slot, .gap = 0, .tokens = 0, .share = 0, .spend = 0 };
}

fn formatUsageModelDetail(
    buf: *[256]u8,
    totals: usage_report.Totals,
    locale: i18n.Locale,
) []const u8 {
    var input_buf: [32]u8 = undefined;
    var output_buf: [32]u8 = undefined;
    var read_buf: [32]u8 = undefined;
    var write_buf: [32]u8 = undefined;
    var reasoning_buf: [32]u8 = undefined;
    var request_buf: [32]u8 = undefined;
    var spend_buf: [32]u8 = undefined;
    return footer_text.bufPrint(
        buf,
        locale,
        .input_s_output_s_cache_s_s_reasoning_s_requests_s_s,
        .{
            formatCompactUnsigned(&input_buf, totals.input_tokens),
            formatCompactUnsigned(&output_buf, totals.output_tokens),
            formatCompactUnsigned(&read_buf, totals.cache_read_tokens),
            formatCompactUnsigned(&write_buf, totals.cache_write_tokens),
            if (totals.reasoning_tokens) |value| formatCompactUnsigned(&reasoning_buf, value) else footer_text.text(locale, .n_a),
            if (totals.request_count) |value| formatGroupedUnsigned(&request_buf, value) else footer_text.text(locale, .n_a),
            formatMoney(&spend_buf, totals),
        },
    ) catch footer_text.text(locale, .usage_details_unavailable);
}

fn formatTokenLabel(buf: *[64]u8, value: u64, label: []const u8, locale: i18n.Locale) []const u8 {
    var value_buf: [32]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s} {s}", .{ formatCompactUnsigned(&value_buf, value), label }) catch footer_text.text(locale, .unavailable);
}

fn formatMoneyLabel(buf: *[64]u8, totals: usage_report.Totals, label: []const u8, locale: i18n.Locale) []const u8 {
    var value_buf: [32]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s} {s}", .{ formatMoney(&value_buf, totals), label }) catch footer_text.text(locale, .unavailable);
}

fn formatRequestLabel(buf: *[64]u8, value: ?u64, locale: i18n.Locale) []const u8 {
    const requests = value orelse return footer_text.text(locale, .requests_unavailable);
    var value_buf: [32]u8 = undefined;
    return std.fmt.bufPrint(
        buf,
        "{s} {s}",
        .{
            formatGroupedUnsigned(&value_buf, requests),
            if (requests == 1) footer_text.text(locale, .request) else footer_text.text(locale, .requests),
        },
    ) catch footer_text.text(locale, .requests_unavailable);
}

fn formatCompactUnsigned(buf: *[32]u8, value: u64) []const u8 {
    const units = [_]struct { value: u64, suffix: []const u8 }{
        .{ .value = 1_000_000_000, .suffix = "B" },
        .{ .value = 1_000_000, .suffix = "M" },
        .{ .value = 1_000, .suffix = "K" },
    };
    for (units) |unit| {
        if (value < unit.value) continue;
        if (value % unit.value == 0) {
            return std.fmt.bufPrint(buf, "{d}{s}", .{ value / unit.value, unit.suffix }) catch unreachable;
        }
        return std.fmt.bufPrint(
            buf,
            "{d:.1}{s}",
            .{ @as(f64, @floatFromInt(value)) / @as(f64, @floatFromInt(unit.value)), unit.suffix },
        ) catch unreachable;
    }
    return std.fmt.bufPrint(buf, "{d}", .{value}) catch unreachable;
}

fn formatGroupedUnsigned(buf: *[32]u8, value: u64) []const u8 {
    var cursor = buf.len;
    var remaining = value;
    var digits: usize = 0;
    while (true) {
        if (digits > 0 and digits % 3 == 0) {
            cursor -= 1;
            buf[cursor] = ',';
        }
        cursor -= 1;
        buf[cursor] = @intCast('0' + remaining % 10);
        remaining /= 10;
        digits += 1;
        if (remaining == 0) break;
    }
    return buf[cursor..];
}

/// `~` marks spend that includes catalog-price estimates.
fn formatMoney(buf: anytype, totals: usage_report.Totals) []const u8 {
    const prefix = if (totals.cost_estimated) "~" else "";
    return std.fmt.bufPrint(buf, "{s}${d:.2}", .{ prefix, totals.total_cost }) catch "$?";
}

fn formatUsageShare(buf: *[32]u8, tokens: u64, total_tokens: u64) []const u8 {
    const share = if (total_tokens == 0)
        0.0
    else
        @as(f64, @floatFromInt(tokens)) * 100.0 / @as(f64, @floatFromInt(total_tokens));
    return std.fmt.bufPrint(buf, "{d:.1}%", .{share}) catch unreachable;
}

fn composeWorkspaceRow(
    alloc: Allocator,
    projection: render_input.WorkspaceMenuProjection,
    row_index: u16,
    visible_rows: u16,
    width: u16,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !std.ArrayList(u8) {
    const empty: std.ArrayList(u8) = .empty;
    const roomy = visible_rows >= workspace_pinned_rows + 1;
    const leading: u16 = if (roomy) workspace_pinned_rows else @intFromBool(visible_rows > 1);
    const choices = workspace_menu.State.rowCount(projection.entries);
    const visible = visible_rows -| leading;
    const window_start = workspaceWindowStart(projection.selected_row, choices, visible);
    if (leading > 0 and row_index == 0) {
        var buf: [48]u8 = undefined;
        const position = picker_presentation.menuPosition(window_start, visible, choices);
        return picker_presentation.composeFolio(alloc, .{
            .title = footer_text.text(locale, .workspace),
            .meta = picker_presentation.formatMenuPosition(&buf, position),
            .reveal = projection.panel_reveal,
            .cramped = visible_rows <= 2,
        }, width);
    }
    if (row_index >= leading) return composeWorkspaceChoiceRow(alloc, projection, window_start + row_index - leading, width, locale, tint);
    return switch (row_index) {
        1 => empty,
        2 => blk: {
            var encoded = try encodeIfNeeded(alloc, projection.primary_directory);
            defer if (encoded) |*safe| safe.deinit(alloc);
            const path = if (encoded) |safe| safe.bytes else projection.primary_directory;
            break :blk try composeLabelValueRow(
                alloc,
                footer_text.text(locale, .primary),
                path,
                workspaceSummaryValueColumn(width, locale),
                width,
            );
        },
        3 => blk: {
            var count_buf: [96]u8 = undefined;
            const count = if (projection.saved_suppressed)
                try footer_text.bufPrint(
                    &count_buf,
                    locale,
                    .d_d_saved_roots_suppressed,
                    .{ projection.entries.len, workspace_access.max_additional_directories },
                )
            else
                try std.fmt.bufPrint(
                    &count_buf,
                    "{d} / {d}",
                    .{ projection.entries.len, workspace_access.max_additional_directories },
                );
            break :blk try composeLabelValueRow(
                alloc,
                footer_text.text(locale, .additional_directories),
                count,
                workspaceSummaryValueColumn(width, locale),
                width,
            );
        },
        else => empty,
    };
}

fn workspaceWindowStart(selected: usize, total: usize, visible: usize) usize {
    return @min(selected -| (visible -| 1), total -| visible);
}

fn composeWorkspaceChoiceRow(
    alloc: Allocator,
    projection: render_input.WorkspaceMenuProjection,
    choice_index: usize,
    width: u16,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !std.ArrayList(u8) {
    if (choice_index >= workspace_menu.State.rowCount(projection.entries)) return .empty;
    const info_column = workspaceActionInfoColumn(projection, width, locale);
    var choice: paper.SelectionRow = .{ .selected = choice_index == projection.selected_row, .row_index = choice_index, .tint = tint, .description_column = info_column };

    if (choice_index == 0) {
        choice.label = footer_text.text(locale, .add_directory);
        if (info_column != null) choice.description = footer_text.text(locale, .grant_access_to_another_directory);
        return composeWorkspaceActionRow(alloc, choice, null, width);
    }
    if (choice_index <= projection.entries.len) {
        const entry = projection.entries[choice_index - 1];
        var encoded = try encodeIfNeeded(alloc, entry.path);
        defer if (encoded) |*safe| safe.deinit(alloc);
        choice.label = if (encoded) |safe| safe.bytes else entry.path;
        const status = workspaceEntryStatus(entry, locale);
        if (info_column == null) choice.meta = status.source;
        return composeWorkspaceActionRow(alloc, choice, status, width);
    }
    choice.label = footer_text.text(locale, .clear_saved_directories);
    if (info_column != null) choice.description = footer_text.text(locale, .remove_every_saved_additional_directory);
    return composeWorkspaceActionRow(alloc, choice, null, width);
}

fn encodeIfNeeded(alloc: Allocator, text: []const u8) !?text_utils.EncodedText {
    if (text_utils.isTerminalSafe(text)) return null;
    return try text_utils.encodeTerminalSafe(alloc, text, 4096);
}

const WorkspaceEntryStatus = struct { availability: []const u8, source: []const u8 };

fn workspaceEntryStatus(entry: workspace_access.Entry, locale: i18n.Locale) WorkspaceEntryStatus {
    const availability = if (!entry.available)
        footer_text.text(locale, .unavailable)
    else if (entry.active)
        footer_text.text(locale, .active)
    else
        footer_text.text(locale, .inactive);
    const source = if (entry.saved and entry.command_line)
        footer_text.text(locale, .saved_launch)
    else if (entry.saved)
        footer_text.text(locale, .saved)
    else if (entry.command_line)
        footer_text.text(locale, .launch_only)
    else
        footer_text.text(locale, .session);
    return .{ .availability = availability, .source = source };
}

/// One selectable action or model row: caret slot, the label in the name
/// tone, then tertiary facts at the shared info column.
fn composeWorkspaceActionRow(alloc: Allocator, choice: paper.SelectionRow, status: ?WorkspaceEntryStatus, width: u16) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    if (row.remaining() > paper.SelectionRow.caret_cells) {
        try choice.write(&row);
    } else {
        var buf: [selection_motion.Tint.buf_len]u8 = undefined;
        try row.appendEllipsizedRaw(choice.labelStyle(&buf), choice.label, row.remaining());
    }
    if (status) |entry| {
        if (choice.description_column) |col| {
            try row.padToColumn(col);
            try (paper.InlineBadge{ .kind = .tag, .text = entry.availability }).write(&row);
            try row.inset(picker_presentation.value_separator.len);
            try (paper.InlineBadge{ .kind = .tag, .text = entry.source }).write(&row);
        }
    }
    return out.toArrayList();
}

fn workspaceActionInfoColumn(
    projection: render_input.WorkspaceMenuProjection,
    width: u16,
    locale: i18n.Locale,
) ?usize {
    const content_width: usize = @as(usize, width) -| @intFromBool(width > 1);
    const indent: usize = if (content_width <= paper.SelectionRow.caret_cells) 0 else paper.SelectionRow.caret_cells;
    var longest_label = @max(
        display_width.visibleWidth(footer_text.text(locale, .add_directory)),
        display_width.visibleWidth(footer_text.text(locale, .clear_saved_directories)),
    );
    var widest_info = @max(
        display_width.visibleWidth(footer_text.text(locale, .grant_access_to_another_directory)),
        display_width.visibleWidth(footer_text.text(locale, .remove_every_saved_additional_directory)),
    );
    for (projection.entries) |entry| {
        longest_label = @max(longest_label, text_utils.terminalSafeVisibleWidth(entry.path));
        const status = workspaceEntryStatus(entry, locale);
        widest_info = @max(widest_info, display_width.visibleWidth(status.availability) + picker_presentation.value_separator.len + display_width.visibleWidth(status.source));
    }
    if (content_width < indent + 8 + column_gap + widest_info) return null;
    return @min(indent + longest_label + column_gap, content_width - widest_info);
}

fn workspaceSummaryValueColumn(width: u16, locale: i18n.Locale) usize {
    const indent: usize = if (width <= 2) 0 else 2;
    const longest_label = display_width.visibleWidth(footer_text.text(locale, .additional_directories));
    return @min(indent + longest_label + column_gap, width);
}

fn composeStyledRow(
    alloc: Allocator,
    text: []const u8,
    width: u16,
    role: shared_theme.Role,
    indent: usize,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    if (row.remaining() > indent + 2) try row.inset(indent);
    try row.appendEllipsized(role, text, row.remaining());
    return out.toArrayList();
}

/// Workspace summary fact: tertiary label, secondary value.
fn composeLabelValueRow(
    alloc: Allocator,
    label: []const u8,
    value: []const u8,
    value_column: usize,
    width: u16,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    if (row.remaining() > paper.sheet_inset + 2) try row.inset(paper.sheet_inset);
    const target = @min(@max(value_column, row.column + 2), row.edge());
    try row.appendEllipsized(.muted, label, target -| row.column -| 1);
    if (target < row.edge()) {
        try row.padToColumn(target);
        try row.appendEllipsized(.secondary, value, row.remaining());
    }
    return out.toArrayList();
}

fn formatDuration(buf: anytype, duration_ms: u64, locale: i18n.Locale) []const u8 {
    const total_seconds = duration_ms / 1000;
    const hours = total_seconds / 3600;
    const minutes = (total_seconds % 3600) / 60;
    const seconds = total_seconds % 60;
    if (hours > 0) {
        return footer_text.bufPrint(buf, locale, .d_h_d_m_d_s, .{ hours, minutes, seconds }) catch footer_text.text(locale, .unavailable);
    }
    if (minutes > 0) {
        return footer_text.bufPrint(buf, locale, .d_m_d_s, .{ minutes, seconds }) catch footer_text.text(locale, .unavailable);
    }
    return footer_text.bufPrint(buf, locale, .d_s, .{seconds}) catch footer_text.text(locale, .unavailable);
}

test "usage menu includes the dream ledger without changing session totals" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |with_totals| {
        const baseline: usage_report.Snapshot = .{
            .scope = .session,
            .snapshot_time_ms = 100,
            .window_start_ms = 0,
            .coverage_started_at_ms = 0,
            .coverage = .full,
            .completeness = .complete,
            .totals = if (with_totals) testUsageTotals(120, 0.5) else null,
            .models = &.{},
        };
        var snapshot = baseline;
        snapshot.origins.set(.dream, .{
            .invocation_count = 1,
            .settled = .{ .input_tokens = 8, .output_tokens = 2, .request_count = 1, .total_cost = 0.25 },
        });
        const baseline_projection: CompactCommandMenuProjection = .{ .usage = .{
            .active = true,
            .scope = .session,
            .snapshot = &baseline,
        } };
        const projection: CompactCommandMenuProjection = .{ .usage = .{
            .active = true,
            .scope = .session,
            .snapshot = &snapshot,
        } };
        for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
            for ([_]u16{ 40, 90, 160 }) |width| {
                const baseline_count = desiredRowCount(baseline_projection, width, locale);
                const count = desiredRowCount(projection, width, locale);
                try std.testing.expectEqual(baseline_count + 1, count);
                var dream_rows: usize = 0;
                for (0..count) |index| {
                    var row = try composeCompactCommandMenuRow(alloc, projection, @intCast(index), count, width, locale, .{});
                    defer row.deinit(alloc);
                    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
                    if (std.mem.find(u8, row.items, i18n.app_commands.text(locale, .plan_label)) == null) continue;
                    dream_rows += 1;
                    if (width == 160) {
                        var token_buf: [64]u8 = undefined;
                        var spend_buf: [64]u8 = undefined;
                        var request_buf: [64]u8 = undefined;
                        const tokens = formatTokenLabel(&token_buf, 10, footer_text.text(locale, .tokens), locale);
                        const spend = formatMoneyLabel(&spend_buf, testUsageTotals(10, 0.25), footer_text.text(locale, .spent), locale);
                        const requests = formatRequestLabel(&request_buf, 1, locale);
                        try std.testing.expect(std.mem.find(u8, row.items, tokens) != null);
                        try std.testing.expect(std.mem.find(u8, row.items, spend) != null);
                        try std.testing.expect(std.mem.find(u8, row.items, requests) != null);
                    }
                }
                try std.testing.expectEqual(@as(usize, 1), dream_rows);
            }
        }
    }
}

test "usage menu renders review retro dream and comic missing token measurements as unknown" {
    const alloc = std.testing.allocator;
    const cases = [_]usage_report.OriginUsage{
        // Scheduler has no usage field; side agents can return usage:null.
        .{ .invocation_count = 1, .incomplete = true },
        // Pending requests do not prove zero usage either.
        .{ .invocation_count = 1 },
        // Rolling windows can retain only an incident, without measured calls.
        .{ .incomplete = true },
        // A measured zero or nonzero call cannot complete a partially known total.
        .{ .invocation_count = 2, .settled = .{ .request_count = 1 }, .incomplete = true },
        .{ .invocation_count = 2, .settled = .{ .input_tokens = 8, .output_tokens = 2, .request_count = 1 }, .incomplete = true },
    };
    for ([_]usage_report.FeatureOrigin{ .review, .retro, .dream, .comic }) |origin| {
        for (cases) |aggregate| {
            for ([_]bool{ true, false }) |with_totals| {
                var snapshot: usage_report.Snapshot = .{
                    .scope = .session,
                    .snapshot_time_ms = 100,
                    .window_start_ms = 0,
                    .coverage_started_at_ms = 0,
                    .coverage = .full,
                    .completeness = .incomplete,
                    .totals = if (with_totals) testUsageTotals(120, 0.25) else null,
                    .models = &.{},
                };
                snapshot.origins.set(origin, aggregate);
                const projection: CompactCommandMenuProjection = .{ .usage = .{
                    .active = true,
                    .scope = .session,
                    .snapshot = &snapshot,
                } };
                for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
                    const label = switch (origin) {
                        .review => footer_text.text(locale, .review),
                        .retro => footer_text.text(locale, .retro),
                        .dream => i18n.app_commands.text(locale, .plan_label),
                        .comic => i18n.app_commands.text(locale, .comic_label),
                        else => unreachable,
                    };
                    const count = desiredRowCount(projection, 160, locale);
                    var found = false;
                    for (0..count) |index| {
                        var row = try composeCompactCommandMenuRow(alloc, projection, @intCast(index), count, 160, locale, .{});
                        defer row.deinit(alloc);
                        if (std.mem.find(u8, row.items, label) == null) continue;
                        found = true;
                        try std.testing.expect(std.mem.find(u8, row.items, footer_text.text(locale, .tokens_unknown)) != null);
                        try std.testing.expect(std.mem.find(u8, row.items, footer_text.text(locale, .spend_unknown)) != null);
                        var zero_buf: [64]u8 = undefined;
                        const zero = formatTokenLabel(&zero_buf, 0, footer_text.text(locale, .tokens), locale);
                        try std.testing.expect(std.mem.find(u8, row.items, zero) == null);
                    }
                    try std.testing.expect(found);
                }
            }
        }
    }
}

test "usage menu preserves measured zero and nonzero tokens when origin pricing is unknown" {
    const alloc = std.testing.allocator;
    for ([_]usage_report.FeatureOrigin{ .review, .retro, .dream, .comic }) |origin| {
        for ([_]u64{ 0, 10 }) |measured_tokens| {
            var snapshot: usage_report.Snapshot = .{
                .scope = .session,
                .snapshot_time_ms = 100,
                .window_start_ms = 0,
                .coverage_started_at_ms = 0,
                .coverage = .full,
                .completeness = .incomplete,
                .totals = null,
                .models = &.{},
            };
            snapshot.origins.set(origin, .{
                .invocation_count = 1,
                .settled = .{ .input_tokens = measured_tokens, .request_count = 1 },
                .incomplete = true,
            });
            const projection: CompactCommandMenuProjection = .{ .usage = .{
                .active = true,
                .scope = .session,
                .snapshot = &snapshot,
            } };
            for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
                const count = desiredRowCount(projection, 160, locale);
                // Without session totals, the first origin is the third row.
                var row = try composeCompactCommandMenuRow(alloc, projection, 2, count, 160, locale, .{});
                defer row.deinit(alloc);
                var token_buf: [64]u8 = undefined;
                const tokens = formatTokenLabel(&token_buf, measured_tokens, footer_text.text(locale, .tokens), locale);
                try std.testing.expect(std.mem.find(u8, row.items, tokens) != null);
                try std.testing.expect(std.mem.find(u8, row.items, footer_text.text(locale, .tokens_unknown)) == null);
                try std.testing.expect(std.mem.find(u8, row.items, footer_text.text(locale, .spend_unknown)) != null);
            }
        }
    }
}

test "usage menu adapts dashboard density without losing model columns" {
    var models = [_]usage_report.ModelUsage{
        .{
            .model = @constCast("openai/gpt-5.6-sol"),
            .totals = .{
                .total_tokens = 43_626_823,
                .input_tokens = 43_000_000,
                .output_tokens = 626_823,
                .cache_read_tokens = 30_000_000,
                .cache_write_tokens = 5_000_000,
                .reasoning_tokens = 200_000,
                .request_count = 1_000,
                .total_cost = 100.7886,
            },
        },
        .{
            .model = @constCast("provider/a-much-longer-model-name"),
            .totals = testUsageTotals(17_487_444, 16.4968),
        },
    };
    const snapshot = usage_report.Snapshot{
        .scope = .days_7,
        .snapshot_time_ms = 100,
        .window_start_ms = 0,
        .coverage_started_at_ms = 0,
        .coverage = .partial,
        .completeness = .incomplete,
        .totals = .{
            .total_tokens = 61_114_267,
            .input_tokens = 60_415_084,
            .output_tokens = 699_183,
            .cache_read_tokens = 42_920_431,
            .cache_write_tokens = 14_728_752,
            .reasoning_tokens = 253_917,
            .request_count = 1_464,
            .total_cost = 117.2854,
        },
        .models = &models,
    };
    const projection: CompactCommandMenuProjection = .{ .usage = .{
        .active = true,
        .scope = .days_7,
        .snapshot = &snapshot,
    } };

    var full_header = try composeCompactCommandMenuRow(std.testing.allocator, projection, 0, 7, 48, .en, .{});
    defer full_header.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, full_header.items, "30 days") != null);
    var small_header = try composeCompactCommandMenuRow(std.testing.allocator, projection, 0, 7, 26, .en, .{});
    defer small_header.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, small_header.items, "Usage") != null);
    try std.testing.expect(std.mem.find(u8, small_header.items, "7 days") != null);

    // Spend is right-aligned to one column end on every model row and under
    // its header; share drops whole at 44 columns instead of squeezing.
    for ([_]u16{ 44, 90, 160 }) |width| {
        const rows = desiredRowCount(projection, width, .en);
        var first_end: ?usize = null;
        var second_end: ?usize = null;
        var header_end: ?usize = null;
        for (0..rows) |row_index| {
            var row = try composeCompactCommandMenuRow(std.testing.allocator, projection, @intCast(row_index), rows, width, .en, .{});
            defer row.deinit(std.testing.allocator);
            if (std.mem.find(u8, row.items, "openai/gpt-5.6-sol") != null) {
                first_end = testCellEnd(row.items, "$100.79");
                try std.testing.expectEqual(width >= 90, std.mem.find(u8, row.items, "71.4%") != null);
                try std.testing.expect(std.mem.find(u8, row.items, "43.6M") != null);
                try std.testing.expectEqual(width >= 90, std.mem.find(u8, row.items, "━") != null and std.mem.find(u8, row.items, "░") != null);
            }
            if (std.mem.find(u8, row.items, "provider/a") != null) second_end = testCellEnd(row.items, "$16.50");
            if (std.mem.find(u8, row.items, "Spend") != null) header_end = testCellEnd(row.items, "Spend");
        }
        try std.testing.expect(first_end != null);
        try std.testing.expectEqual(first_end, second_end);
        try std.testing.expectEqual(first_end, header_end);
    }

    for ([_]u16{ 32, 44, 90, 160 }) |width| {
        const rows = desiredRowCount(projection, width, .en);
        for (0..rows) |row_index| {
            var row = try composeCompactCommandMenuRow(
                std.testing.allocator,
                projection,
                @intCast(row_index),
                rows,
                width,
                .en,
                .{},
            );
            defer row.deinit(std.testing.allocator);
            try std.testing.expect(std.mem.findScalar(u8, row.items, '\n') == null);
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
        }
    }
}

fn testCellEnd(row: []const u8, cell: []const u8) ?usize {
    const start = std.mem.find(u8, row, cell) orelse return null;
    return display_width.visibleWidthIgnoringAnsi(row[0 .. start + cell.len]);
}

test "usage menu keeps expanded model details visible at constrained height" {
    var models: [13]usage_report.ModelUsage = undefined;
    for (&models) |*model| {
        model.* = .{
            .model = @constCast("provider/model"),
            .totals = testUsageTotals(10, 0.001),
        };
    }
    const snapshot = usage_report.Snapshot{
        .scope = .days_30,
        .snapshot_time_ms = 100,
        .window_start_ms = 0,
        .coverage_started_at_ms = 0,
        .coverage = .full,
        .completeness = .complete,
        .totals = testUsageTotals(130, 0.013),
        .models = &models,
    };
    const projection: CompactCommandMenuProjection = .{ .usage = .{
        .active = true,
        .selected_model = 12,
        .expanded_model = 12,
        .model_window_start = 12,
        .snapshot = &snapshot,
    } };

    var details = try composeCompactCommandMenuRow(
        std.testing.allocator,
        projection,
        11,
        12,
        72,
        .en,
        .{},
    );
    defer details.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, details.items, "Input 10  Output 0") != null);
}

fn testUsageTotals(tokens: u64, cost: f64) usage_report.Totals {
    return .{
        .total_tokens = tokens,
        .input_tokens = tokens,
        .output_tokens = 0,
        .cache_read_tokens = 0,
        .cache_write_tokens = 0,
        .reasoning_tokens = null,
        .request_count = 1,
        .total_cost = cost,
    };
}

fn usageScopeLabel(scope: usage_report.Scope, locale: i18n.Locale) []const u8 {
    return switch (scope) {
        .days_30 => footer_text.text(locale, .count_30_days),
        .days_7 => footer_text.text(locale, .count_7_days),
        .hours_24 => footer_text.text(locale, .count_24_hours),
        .session => footer_text.text(locale, .session),
    };
}

test "i18n compact menus translate scope tabs and fit narrow CJK widths" {
    const alloc = std.testing.allocator;
    for ([_]i18n.Locale{ .zh, .ja }) |locale| {
        const usage: CompactCommandMenuProjection = .{ .usage = .{ .active = true, .scope = .days_7 } };
        var header = try composeCompactCommandMenuRow(alloc, usage, 0, 2, 120, locale, .{});
        defer header.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, header.items, usageScopeLabel(.days_7, locale)) != null);
        const workspace: CompactCommandMenuProjection = .{ .workspace = .{ .active = true, .primary_directory = "/tmp/raw-path" } };
        for ([_]u16{ 1, 9, 24, 48, 120 }) |width| {
            inline for (.{ usage, workspace }) |projection| {
                const rows = desiredRowCount(projection, width, locale);
                for (0..rows) |index| {
                    var row = try composeCompactCommandMenuRow(alloc, projection, @intCast(index), rows, width, locale, .{});
                    defer row.deinit(alloc);
                    try std.testing.expect(std.unicode.utf8ValidateSlice(row.items));
                    try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
                }
            }
        }
    }
}

test "workspace focuses a session-only directory independently from saved status" {
    const alloc = std.testing.allocator;
    const entries = [_]workspace_access.Entry{ .{ .path = @constCast("/tmp/session-only"), .saved = false, .command_line = false, .available = true, .active = true }, .{ .path = @constCast("/tmp/saved"), .saved = true, .command_line = false, .available = true, .active = true } };
    const projection: CompactCommandMenuProjection = .{ .workspace = .{ .active = true, .entries = &entries, .selected_row = 1 } };
    const rows = desiredRowCount(projection, 120, .en);
    var focused = try composeCompactCommandMenuRow(alloc, projection, 6, rows, 120, .en, .{});
    defer focused.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, focused.items, paper.SelectionRow.caret) != null);
    try std.testing.expect(std.mem.find(u8, focused.items, "/tmp/session-only") != null);
    try std.testing.expect(std.mem.find(u8, focused.items, footer_text.text(.en, .session)) != null);
    var saved = try composeCompactCommandMenuRow(alloc, projection, 7, rows, 120, .en, .{});
    defer saved.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, saved.items, paper.SelectionRow.caret) == null);
    try std.testing.expect(std.mem.find(u8, saved.items, footer_text.text(.en, .saved)) != null);
}

test "current-session usage shows known context fill without displacing status" {
    const alloc = std.testing.allocator;
    const snapshot: usage_report.Snapshot = .{ .scope = .session, .snapshot_time_ms = 100, .window_start_ms = 0, .coverage_started_at_ms = 0, .coverage = .full, .completeness = .complete, .totals = null, .models = &.{} };
    const projection: CompactCommandMenuProjection = .{ .usage = .{ .active = true, .scope = .session, .snapshot = &snapshot, .context = .{ .used = 50_000, .capacity = 100_000 } } };
    var wide = try composeCompactCommandMenuRow(alloc, projection, 1, 2, 100, .en, .{});
    defer wide.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, wide.items, "50K/100K") != null);
    try std.testing.expect(std.mem.find(u8, wide.items, "━━━━") != null);
    try std.testing.expect(std.mem.find(u8, wide.items, "░░░░") != null);
    var narrow = try composeCompactCommandMenuRow(alloc, projection, 1, 2, 30, .en, .{});
    defer narrow.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, narrow.items, "Local reirin activity") != null);
    try std.testing.expect(std.mem.find(u8, narrow.items, "━") == null);
}
