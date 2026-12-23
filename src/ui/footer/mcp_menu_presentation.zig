const footer_text = @import("../../core/i18n/messages/ui_picker_menus.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const mcp_health = @import("../../core/mcp/health.zig");
const mcp_menu_state = @import("../../core/mcp/menu_state.zig");
const menu_models = @import("../../core/output/menu_models.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const render_input = @import("render_input.zig");
const paper = @import("paper.zig");
const picker_presentation = @import("picker_presentation.zig");
const selection_motion = @import("selection_motion.zig");
const shared_theme = @import("../../core/shared/theme.zig");

const Allocator = std.mem.Allocator;
const McpMenuProjection = render_input.McpMenuProjection;

const roomy_header_rows: u16 = 2;
pub const max_inline_rows: u16 = 12;
/// Config file locations named by the details Source row and the info screen.
const profile_config_path = "~/.reirin/mcp.json";
const project_config_file = ".mcp.json";

pub fn menuRowCount(projection: McpMenuProjection, width: u16, max_rows: u16) u16 {
    if (!projection.state.active or max_rows == 0) return 0;
    const header_rows = headerRows(max_rows);
    const body_budget = max_rows - header_rows;
    const body_rows: u16 = switch (projection.state.screen) {
        .browse => @intCast(@min(
            @max(projection.itemCount(), @as(usize, 1)),
            body_budget,
        )),
        .details => @min(if (projection.selectedServer()) |server|
            if (server.failure != null) @as(u16, 8) else 7
        else
            @as(u16, 1), body_budget),
        .preview => @min(previewVisualRowCount(projection.preview, width), body_budget),
        .add => @min(
            if (projection.state.add_transport == .local) @as(u16, 5) else @as(u16, 4),
            body_budget,
        ),
        .arguments => @intCast(@min(
            @max(projection.arguments.len, @as(usize, 1)),
            body_budget,
        )),
        .info => @min(@as(u16, 7), body_budget),
        .confirm => 1,
    };
    return header_rows + body_rows;
}

fn headerRows(budget: u16) u16 {
    return if (budget > 2) roomy_header_rows else budget -| 1;
}

pub fn visibleItemsForBudget(row_budget: u16) u16 {
    return @max(row_budget -| headerRows(row_budget), 1);
}

pub noinline fn composeMcpMenuRow(
    alloc: Allocator,
    projection: McpMenuProjection,
    row_index: u16,
    width: u16,
    row_count: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const empty: std.ArrayList(u8) = .empty;
    if (width == 0 or row_index >= row_count or !projection.state.active) return empty;
    const body_start = headerRows(row_count);
    if (body_start > 0 and row_index == 0) return composeHeader(alloc, projection, row_count, width, locale);
    const show_notes = body_start > 1;
    if (show_notes and row_index == 1 and projection.feedback != null) {
        return picker_presentation.composeCallout(alloc, .{ .text = projection.feedback.?, .tone = if (projection.state.load_state == .failed) .err else .muted }, width);
    }
    if (show_notes and row_index == 1 and
        projection.state.screen == .arguments and projection.state.load_state == .loading)
    {
        return picker_presentation.composeMenuStateRow(alloc, footer_text.text(locale, .completing_mcp_argument), width);
    }
    if (show_notes and row_index == 1 and
        projection.state.screen == .browse and
        projection.state.section == .servers and
        projection.configuration_issues.len > 0)
    {
        return composeConfigurationIssueRow(
            alloc,
            projection.configuration_issues,
            width,
            locale,
        );
    }
    if (show_notes and row_index == 1) {
        if (projection.state.section == .resources or projection.state.section == .prompts) {
            if (projection.selectedServer()) |server| return composeFactRow(alloc, footer_text.text(locale, .server), &.{server.configured_name}, false, width);
        } else if (projection.state.section == .tools) {
            return picker_presentation.composeMenuStateRow(alloc, footer_text.text(locale, .all_available_servers), width);
        }
    }
    if (row_index < body_start) return empty;
    const body_index = row_index - body_start;
    return switch (projection.state.screen) {
        .browse => composeBrowseRow(alloc, projection, body_index, width, row_count - body_start, show_notes, locale),
        .details => composeDetailsRow(alloc, projection, body_index, width, locale),
        .preview => composePreviewRow(
            alloc,
            projection,
            body_index,
            width,
            row_count - body_start,
            locale,
        ),
        .add => composeAddRow(alloc, projection, body_index, width, locale),
        .arguments => composeArgumentRow(alloc, projection, body_index, width),
        .info => composeInfoRow(alloc, body_index, width, locale),
        .confirm => picker_presentation.composeCallout(alloc, .{ .tone = .warning, .text = confirmationText(projection.state.confirmation_action, locale) }, width),
    };
}

fn composeArgumentRow(
    alloc: Allocator,
    projection: McpMenuProjection,
    row_index: u16,
    width: u16,
) !std.ArrayList(u8) {
    if (row_index >= projection.arguments.len) return .empty;
    const field = projection.arguments[row_index];
    const selected = row_index == projection.state.argument_index;
    var label_buf: [160]u8 = undefined;
    const label = std.fmt.bufPrint(
        &label_buf,
        "{s}{s}",
        .{ field.name, if (field.required) " *" else "" },
    ) catch field.name;
    const value = if (selected and projection.argument_draft.len > 0)
        projection.argument_draft
    else
        field.value.items;
    return composeFactRow(alloc, label, &.{value}, selected, width);
}

fn confirmationText(action: ?mcp_menu_state.Action, locale: i18n.Locale) []const u8 {
    return switch (action orelse return footer_text.text(locale, .confirm_this_mcp_action_before_continuing)) {
        .remove => footer_text.text(locale, .remove_this_profile_mcp_server_press_enter_to_confirm),
        .logout => footer_text.text(locale, .log_out_of_this_mcp_server_press_enter_to_confirm),
        .trust_reject => footer_text.text(locale, .reject_this_project_mcp_server_press_enter_to_confirm),
        .trust_approve_all => footer_text.text(locale, .approve_all_pending_project_mcp_servers_press_enter_to_confirm),
        .trust_reset => footer_text.text(locale, .reset_all_project_mcp_choices_press_enter_to_confirm),
        else => footer_text.text(locale, .confirm_this_mcp_action_before_continuing),
    };
}

const SectionTabs = struct {
    count: usize = std.meta.fields(mcp_menu_state.Section).len,
    active: usize,
    locale: i18n.Locale,

    pub fn at(self: SectionTabs, index: usize) picker_presentation.MenuTab {
        const section: mcp_menu_state.Section = @enumFromInt(index);
        return .{ .label = switch (section) {
            .servers => footer_text.text(self.locale, .servers),
            .tools => footer_text.text(self.locale, .tools),
            .resources => footer_text.text(self.locale, .resources),
            .prompts => footer_text.text(self.locale, .prompts),
        } };
    }
};

fn composeHeader(alloc: Allocator, projection: McpMenuProjection, row_count: u16, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    var title_buf: [48]u8 = undefined;
    const title = try footer_text.bufPrint(&title_buf, locale, .mcp_d, .{projection.servers.len});
    const tabs: SectionTabs = .{ .active = @intFromEnum(projection.state.section), .locale = locale };
    const position = if (projection.state.screen == .browse and row_count > roomy_header_rows) blk: {
        const count = projection.itemCount();
        if (count == 0) break :blk null;
        const visible = @min(@as(usize, row_count - roomy_header_rows), count);
        const start = visibleWindowStart(projection.state.window_start, projection.state.selected_index, count, visible);
        break :blk picker_presentation.menuPosition(start, visible, count);
    } else null;
    const query = projection.state.queryText();
    return picker_presentation.composeCatalogHeader(alloc, .{
        .title = title,
        .filter_query = if (query.len > 0) query else null,
        .reveal = projection.panel_reveal,
        .cramped = row_count <= 2,
    }, tabs, position, width);
}

fn composeBrowseRow(
    alloc: Allocator,
    projection: McpMenuProjection,
    body_index: u16,
    width: u16,
    visible_rows: u16,
    feedback_in_header: bool,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    if (projection.state.load_state == .loading and projection.state.section != .servers) {
        if (body_index > 0) return .empty;
        return picker_presentation.composeCallout(alloc, .{
            .text = footer_text.text(locale, .loading_mcp_catalog),
            .tone = .info,
            .glyph_override = projection.loading_spinner,
        }, width);
    }
    if (projection.state.load_state == .failed and projection.feedback != null and projection.state.section != .servers) {
        if (feedback_in_header) return .empty;
        if (body_index > 0) return .empty;
        return picker_presentation.composeCallout(alloc, .{ .tone = .err, .text = projection.feedback.? }, width);
    }
    const count = projection.itemCount();
    if (count == 0) {
        if (body_index > 0) return .empty;
        const text = if (projection.state.query_len > 0)
            footer_text.text(locale, .no_matching_mcp_items)
        else switch (projection.state.section) {
            .servers => if (projection.configuration_issues.len == 0)
                footer_text.text(locale, .no_mcp_servers_configured)
            else
                footer_text.text(locale, .no_mcp_servers_available_configuration_errors_need_attention),
            .tools => footer_text.text(locale, .no_mcp_tools_available),
            .resources => footer_text.text(locale, .no_mcp_resources_available),
            .prompts => footer_text.text(locale, .no_mcp_prompts_available),
        };
        return picker_presentation.composeMenuStateRow(alloc, text, width);
    }

    const visible = @max(@min(@as(usize, visible_rows), count), 1);
    const window_start = visibleWindowStart(
        projection.state.window_start,
        projection.state.selected_index,
        count,
        visible,
    );
    const display_index = window_start + body_index;
    if (display_index >= count) return .empty;
    const selected = display_index == projection.state.selected_index;
    const columns = measureBrowseColumns(projection, window_start, @min(window_start + visible, count), locale);
    if (projection.state.section == .servers) {
        return composeServerRow(alloc, projection.servers[display_index], display_index, selected, projection.selection_tint, columns, width, locale);
    }
    const entry = catalogEntry(projection, display_index, locale);
    return composeCatalogRow(alloc, entry.identity, entry.description, display_index, selected, projection.selection_tint, columns, width);
}

const CatalogEntry = struct { identity: []const u8, description: []const u8 };

fn catalogEntry(projection: McpMenuProjection, index: usize, locale: i18n.Locale) CatalogEntry {
    return switch (projection.state.section) {
        .servers => unreachable,
        .tools => .{ .identity = projection.toolAt(index).?, .description = footer_text.text(locale, .tool) },
        .resources => blk: {
            const resource = projection.resourceAt(index).?;
            break :blk .{
                .identity = resource.uri,
                .description = resource.title orelse resource.description orelse if (resource.is_template) footer_text.text(locale, .template) else resource.name,
            };
        },
        .prompts => blk: {
            const prompt = projection.promptAt(index).?;
            break :blk .{
                .identity = prompt.title orelse prompt.name,
                .description = prompt.description orelse footer_text.text(locale, .prompt),
            };
        },
    };
}

/// Column widths of the visible window, so every row's state, metadata or
/// description starts at one column.
const BrowseColumns = struct {
    name: usize = 0,
    state: usize = 0,
};

fn measureBrowseColumns(projection: McpMenuProjection, start: usize, end: usize, locale: i18n.Locale) BrowseColumns {
    var columns: BrowseColumns = .{};
    for (start..end) |index| {
        if (projection.state.section == .servers) {
            const server = projection.servers[index];
            columns.name = @max(columns.name, text_utils.terminalSafeVisibleWidth(server.configured_name));
            columns.state = @max(columns.state, display_width.visibleWidth(serverStateLabel(server, locale)));
        } else {
            columns.name = @max(columns.name, text_utils.terminalSafeVisibleWidth(catalogEntry(projection, index, locale).identity));
        }
    }
    return columns;
}

fn composeInfoRow(alloc: Allocator, row_index: u16, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    return switch (row_index) {
        0 => composeFactRow(alloc, footer_text.text(locale, .profile_config), &.{profile_config_path}, false, width),
        1 => composeFactRow(alloc, footer_text.text(locale, .project_config), &.{"<workspace>/" ++ project_config_file}, false, width),
        2...6 => composeInfoHint(alloc, switch (row_index) {
            2 => footer_text.text(locale, .servers_a_add_r_reload_enter_inspect),
            3 => footer_text.text(locale, .project_trust_p_approve_all_z_reset),
            4 => footer_text.text(locale, .details_enter_sign_in_l_logout_d_remove),
            5 => footer_text.text(locale, .project_details_a_approve_x_reject),
            else => footer_text.text(locale, .catalogs_filter_enter_open_i_insert_preview),
        }, width),
        else => .empty,
    };
}

fn composeInfoHint(alloc: Allocator, text: []const u8, width: u16) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    try row.inset(paper.sheet_inset);
    const colon = std.mem.findScalar(u8, text, ':');
    const keys = if (colon) |index| blk: {
        try row.appendRole(.secondary, text[0 .. index + 1]);
        try row.inset(1);
        break :blk text[index + 1 ..];
    } else text;
    var groups: [paper.KeyHintRail.max_groups]paper.KeyHintRail.KeyGroup = undefined;
    try (paper.KeyHintRail{ .groups = paper.KeyHintRail.parseGroups(keys, &groups) }).write(&row);
    return out.toArrayList();
}

fn visibleWindowStart(
    requested_start: usize,
    selected_index: usize,
    item_count: usize,
    visible_count: usize,
) usize {
    const visible = visible_count;
    const selected = @min(selected_index, item_count - 1);
    var start = @min(requested_start, item_count - visible);
    if (selected < start) start = selected;
    if (selected >= start + visible) start = selected - visible + 1;
    return start;
}

/// The name column keeps its widest name when the row has room for the
/// columns after it; otherwise it shrinks to this width and longer names
/// end in `…`, so the state or description keeps a readable share.
const min_name_column_width: usize = 24;

/// The name column for a row whose columns after the name need `rest`
/// cells: the widest name when everything fits, else the narrower of that
/// and whatever room is left, but at least `min_name_column_width`.
fn nameColumn(widest_name: usize, prefix: usize, rest: usize, content_width: usize) usize {
    const room = content_width -| prefix -| picker_presentation.inline_picker_column_gap_width -| rest;
    return @min(widest_name, @max(room, min_name_column_width));
}

/// Catalog row: the identity in the name tone, its description tertiary at
/// a shared column. Narrow rows drop the description whole before cutting
/// the identity.
fn composeCatalogRow(
    alloc: Allocator,
    identity: []const u8,
    description: []const u8,
    index: usize,
    selected: bool,
    tint: selection_motion.Tint,
    columns: BrowseColumns,
    width: u16,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    const choice: paper.SelectionRow = .{ .selected = selected, .tint = tint, .row_index = index };
    if (row.remaining() > paper.SelectionRow.caret_cells) try choice.writeLead(&row);
    const gap = picker_presentation.inline_picker_column_gap_width;
    const name_column = nameColumn(columns.name, row.column, minimum_description_width, row.edge());
    const description_start = row.column + name_column + gap;
    const show_description = description.len > 0 and description_start + minimum_description_width <= row.edge();
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    try appendTerminalSafeSingleLine(alloc, &row, choice.labelStyle(&style_buf), identity, if (show_description) name_column else row.remaining());
    if (show_description) {
        try row.padToColumn(description_start);
        try appendTerminalSafeSingleLine(alloc, &row, shared_theme.roleStyle(.muted), description, row.remaining());
    }
    return out.toArrayList();
}

/// Narrowest description worth showing beside a catalog name.
const minimum_description_width: usize = 12;

/// Server row: the name in the name tone; state is secondary and transport
/// and source tertiary, each at a shared column, and every value keeps its
/// word so the row reads the same in grayscale. Transport and source drop
/// whole first, then the state, before the name is cut.
fn composeServerRow(
    alloc: Allocator,
    server: mcp_health.ServerSnapshot,
    index: usize,
    selected: bool,
    tint: selection_motion.Tint,
    columns: BrowseColumns,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    const choice: paper.SelectionRow = .{ .selected = selected, .tint = tint, .row_index = index };
    if (row.remaining() > paper.SelectionRow.caret_cells) try choice.writeLead(&row);
    const gap = picker_presentation.inline_picker_column_gap_width;
    const name_column = nameColumn(columns.name, row.column, columns.state, row.edge());
    const state_start = row.column + name_column + gap;
    const meta = serverMetadata(server, locale);
    const meta_width = display_width.visibleWidth(meta[0]) + picker_presentation.value_separator.len + display_width.visibleWidth(meta[1]);
    const meta_start = state_start + columns.state + gap;
    const show_state = state_start + columns.state <= row.edge();
    const show_meta = show_state and meta_start + meta_width <= row.edge();
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    try appendTerminalSafeSingleLine(alloc, &row, choice.labelStyle(&style_buf), server.configured_name, if (show_state) name_column else row.remaining());
    if (show_state) {
        try row.padToColumn(state_start);
        try row.appendRole(serverStateRole(server), serverStateLabel(server, locale));
    }
    if (show_meta) {
        try row.padToColumn(meta_start);
        try (paper.InlineBadge{ .kind = .tag, .text = meta[0] }).write(&row);
        try row.inset(picker_presentation.value_separator.len);
        try (paper.InlineBadge{ .kind = .tag, .text = meta[1] }).write(&row);
    }
    return out.toArrayList();
}

fn serverStateLabel(server: mcp_health.ServerSnapshot, locale: i18n.Locale) []const u8 {
    if (server.reloading) return footer_text.text(locale, .reloading);
    if (server.workspace_admission == .pending) return footer_text.text(locale, .pending_trust);
    return switch (mcp_health.classify(server.connection, server.authentication, false)) {
        .needs_auth => footer_text.text(locale, .needs_authentication),
        .unavailable, .on_demand => footer_text.text(locale, .disconnected),
        .disabled => footer_text.text(locale, .disabled),
        .connecting => footer_text.text(locale, .connecting),
        .ready => footer_text.text(locale, .ready),
        .failed => footer_text.text(locale, .failed),
    };
}

fn serverStateRole(server: mcp_health.ServerSnapshot) shared_theme.Role {
    if (server.reloading) return .secondary;
    if (server.workspace_admission == .pending) return .warning;
    return switch (mcp_health.classify(server.connection, server.authentication, false)) {
        .needs_auth => .warning,
        .ready => .success,
        .failed => .err,
        .disabled, .unavailable, .on_demand => .muted,
        .connecting => .secondary,
    };
}

/// Transport and source, shown as separate values on a server row.
fn serverMetadata(server: mcp_health.ServerSnapshot, locale: i18n.Locale) [2][]const u8 {
    const source = switch (server.source) {
        .profile => footer_text.text(locale, .profile),
        .workspace => footer_text.text(locale, .project),
        .acp => "ACP",
    };
    return .{ transportLabel(server.transport), source };
}

fn transportLabel(transport: @FieldType(mcp_health.ServerSnapshot, "transport")) []const u8 {
    return switch (transport) {
        .stdio => "stdio",
        .http => "HTTP",
        .sse => "SSE",
    };
}

fn composeDetailsRow(
    alloc: Allocator,
    projection: McpMenuProjection,
    row_index: u16,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const server = projection.selectedServer() orelse return picker_presentation.composeCallout(alloc, .{ .tone = .warning, .text = footer_text.text(locale, .mcp_server_is_no_longer_available) }, width);
    if (row_index == 6) {
        // Each count is its own value so the joiner keeps the two-cell gaps
        // that terminal-safe encoding would collapse inside one value.
        var bufs: [4][48]u8 = undefined;
        const counts = server.counts;
        const values = [_][]const u8{
            countFact(&bufs[0], locale, .tools_count, counts.tools),
            countFact(&bufs[1], locale, .resources_count, counts.resources),
            countFact(&bufs[2], locale, .templates_count, counts.resource_templates),
            countFact(&bufs[3], locale, .prompts_count, counts.prompts),
        };
        return composeFactRow(alloc, footer_text.text(locale, .capabilities), &values, false, width);
    }
    // `file` names the config file beside the source, as a separate value.
    const pair: struct { label: []const u8, value: []const u8, file: ?[]const u8 = null } = switch (row_index) {
        0 => .{ .label = footer_text.text(locale, .server), .value = server.configured_name },
        1 => .{ .label = footer_text.text(locale, .state), .value = serverStateLabel(server.*, locale) },
        2 => switch (server.source) {
            .profile => .{ .label = footer_text.text(locale, .source), .value = footer_text.text(locale, .profile), .file = profile_config_path },
            .workspace => .{ .label = footer_text.text(locale, .source), .value = footer_text.text(locale, .project), .file = project_config_file },
            .acp => .{ .label = footer_text.text(locale, .source), .value = footer_text.text(locale, .acp_session) },
        },
        3 => .{ .label = footer_text.text(locale, .transport), .value = transportLabel(server.transport) },
        4 => .{ .label = footer_text.text(locale, .policy), .value = if (server.required) footer_text.text(locale, .required) else footer_text.text(locale, .optional) },
        5 => .{ .label = footer_text.text(locale, .protocol), .value = server.protocol_version orelse footer_text.text(locale, .unavailable) },
        7 => .{ .label = footer_text.text(locale, .error_label), .value = server.failure orelse return .empty },
        else => return .empty,
    };
    const values: [2][]const u8 = .{ pair.value, pair.file orelse "" };
    return composeFactRow(alloc, pair.label, values[0..if (pair.file != null) 2 else 1], false, width);
}

/// `3 tools`; a count the server has not reported reads `?`.
fn countFact(buf: []u8, locale: i18n.Locale, comptime msg: footer_text.Msg, value: ?usize) []const u8 {
    var count_buf: [24]u8 = undefined;
    const count = if (value) |n| std.fmt.bufPrint(&count_buf, "{d}", .{n}) catch "?" else "?";
    return footer_text.bufPrint(buf, locale, msg, .{count}) catch count;
}

fn composePreviewRow(
    alloc: Allocator,
    projection: McpMenuProjection,
    row_index: u16,
    width: u16,
    visible_rows: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const text = projection.preview orelse footer_text.text(locale, .loading_mcp_content);
    const total_rows = previewVisualRowCount(projection.preview, width);
    const max_start = total_rows -| @min(visible_rows, total_rows);
    const window_start: u16 = @intCast(@min(projection.state.window_start, max_start));
    const line = previewVisualRow(text, window_start +| row_index, width) orelse return .empty;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    try row.inset(previewInset(width));
    try appendTerminalSafeSingleLine(alloc, &row, shared_theme.roleStyle(.muted), line, row.remaining());
    return out.toArrayList();
}

pub fn previewVisualRowCount(preview: ?[]const u8, width: u16) u16 {
    const text = preview orelse return 1;
    const content_width = previewContentWidth(width);
    if (content_width == 0) return 1;
    var rows: PreviewRows = .init(text, content_width);
    var count: u16 = 0;
    while (rows.next()) |_| count +|= 1;
    return count;
}

fn previewVisualRow(text: []const u8, target_row: u16, width: u16) ?[]const u8 {
    const content_width = previewContentWidth(width);
    if (content_width == 0) return "";
    var rows: PreviewRows = .init(text, content_width);
    var visual_row: u16 = 0;
    while (rows.next()) |row| : (visual_row +|= 1) {
        if (visual_row == target_row) return row;
    }
    return null;
}

fn previewInset(width: u16) usize {
    return if (width <= 1) 0 else if (width <= 12) 1 else paper.sheet_inset;
}

fn previewContentWidth(width: u16) usize {
    return @as(usize, width) -| previewInset(width) -| @intFromBool(width > 1);
}

/// Visual rows of a preview: each hard line wrapped at `content_width`.
const PreviewRows = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    remaining: []const u8 = "",
    content_width: usize,

    fn init(text: []const u8, content_width: usize) PreviewRows {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n'), .content_width = content_width };
    }

    fn next(self: *PreviewRows) ?[]const u8 {
        if (self.remaining.len == 0) {
            const line = self.lines.next() orelse return null;
            if (line.len == 0) return "";
            self.remaining = line;
        }
        const chunk = previewChunk(self.remaining, self.content_width);
        self.remaining = display_width.trimBreakWhitespace(self.remaining[chunk.len..]);
        return chunk;
    }
};

fn previewChunk(remaining: []const u8, content_width: usize) []const u8 {
    const chunk = display_width.prefixByWidth(remaining, content_width);
    if (chunk.len == remaining.len) return chunk;

    var last_break: ?usize = null;
    var saw_content = false;
    var index: usize = 0;
    while (index < chunk.len) {
        const unit = display_width.displayUnitAt(chunk, index);
        if (chunk[index] == ' ' or chunk[index] == '\t') {
            if (saw_content) last_break = index;
        } else {
            saw_content = true;
        }
        index += unit.byte_len;
    }
    if (last_break) |break_index| return remaining[0..break_index];
    if (chunk.len > 0) return chunk;

    const sequence_len = std.unicode.utf8ByteSequenceLength(remaining[0]) catch 1;
    return remaining[0..@min(sequence_len, remaining.len)];
}

fn composeAddRow(
    alloc: Allocator,
    projection: McpMenuProjection,
    row_index: u16,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const field_index = projection.state.add_field_index;
    const local = projection.state.add_transport == .local;
    // The field being edited takes the caret; the others show their values.
    const row: struct { label: []const u8, value: []const u8, focused: bool = false } = switch (row_index) {
        0 => .{ .label = footer_text.text(locale, .transport), .value = if (local) footer_text.text(locale, .local) else "HTTP" },
        1 => .{
            .label = footer_text.text(locale, .name_103),
            .value = if (field_index == 0) projection.add_draft else projection.add_name,
            .focused = field_index == 0,
        },
        2 => .{
            .label = if (local) footer_text.text(locale, .command_105) else "URL",
            .value = if (field_index == 1) projection.add_draft else projection.add_target,
            .focused = field_index == 1,
        },
        3 => if (local) .{
            .label = footer_text.text(locale, .arguments_107),
            .value = if (field_index == 2) projection.add_draft else projection.add_arguments,
            .focused = field_index == 2,
        } else .{ .label = footer_text.text(locale, .scope), .value = footer_text.text(locale, .profile) },
        4 => if (local)
            .{ .label = footer_text.text(locale, .scope), .value = footer_text.text(locale, .profile) }
        else
            return .empty,
        else => return .empty,
    };
    return composeFactRow(alloc, row.label, &.{row.value}, row.focused, width);
}

/// Label and values at a shared column. A focused field leads with the caret;
/// labels are tertiary and values carry the secondary tone, or the selected
/// style on the focused field. Several values share the row two cells apart.
fn composeFactRow(alloc: Allocator, label: []const u8, values: []const []const u8, focused: bool, width: u16) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    const choice: paper.SelectionRow = .{ .selected = focused };
    if (row.remaining() > paper.SelectionRow.caret_cells) try choice.writeLead(&row);
    const value_col = @min(22, row.edge() * 2 / 3);
    const label_room = if (value_col > row.column + 1) value_col - row.column - 1 else row.remaining();
    try appendTerminalSafeSingleLine(alloc, &row, shared_theme.roleStyle(.muted), label, label_room);
    try row.padToColumn(value_col);
    var style_buf: [selection_motion.Tint.buf_len]u8 = undefined;
    try appendTerminalSafeJoined(alloc, &row, choice.labelStyle(&style_buf), values);
    return out.toArrayList();
}

fn composeConfigurationIssueRow(
    alloc: Allocator,
    issues: []const mcp_health.ConfigurationIssue,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var summary_buf: [96]u8 = undefined;
    const summary = if (issues.len == 1)
        footer_text.text(locale, .count_1_project_mcp_configuration_error_run_reirin_mcp_list_for_details)
    else
        try footer_text.bufPrint(
            &summary_buf,
            locale,
            .d_project_mcp_configuration_errors_run_reirin_mcp_list_for_details,
            .{issues.len},
        );
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, width);
    if (row.remaining() > paper.sheet_inset + paper.InlineCallout.glyph_cells) {
        try (paper.InlineCallout{ .text = summary, .tone = .warning }).write(&row);
    } else {
        try row.appendEllipsized(.warning, summary, row.remaining());
    }
    if (row.remaining() > picker_presentation.value_separator.len) {
        const message = try issues[0].displayMessage(alloc, locale);
        defer alloc.free(message);
        try row.inset(picker_presentation.value_separator.len);
        try appendTerminalSafeSingleLine(alloc, &row, shared_theme.roleStyle(.warning), message, row.remaining());
    }
    return out.toArrayList();
}

fn appendTerminalSafeSingleLine(alloc: Allocator, row: *paper.RowBuilder, sgr: []const u8, text: []const u8, width: usize) !void {
    if (width == 0 or text.len == 0) return;
    var encoded = try text_utils.encodeTerminalSafeInline(alloc, text, 4096);
    defer encoded.deinit(alloc);
    try row.appendEllipsizedRaw(sgr, encoded.bytes, width);
}

/// Each value is sanitized separately, so the paper separator stays visible.
fn appendTerminalSafeJoined(alloc: Allocator, row: *paper.RowBuilder, sgr: []const u8, values: []const []const u8) !void {
    for (values, 0..) |value, index| {
        if (index > 0) {
            if (row.remaining() <= picker_presentation.value_separator.len) break;
            try row.inset(picker_presentation.value_separator.len);
        }
        try appendTerminalSafeSingleLine(alloc, row, sgr, value, row.remaining());
    }
}

test "MCP menu catalog text is escaped and flattened into single-line rows" {
    const cases = [_]struct { tool: []const u8, present: []const u8, absent: []const []const u8 }{
        .{ .tool = "mcp_bad\x1b]0;owned\x07", .present = "\\x1b", .absent = &.{"\x1b]0;owned"} },
        .{ .tool = "mcp_multi\nline\tname", .present = "mcp_multi line name", .absent = &.{ "\\x0a", "\n" } },
    };
    for (cases) |case| {
        const tools = [_][]const u8{case.tool};
        const projection: McpMenuProjection = .{
            .state = .{
                .active = true,
                .section = .tools,
                .load_state = .ready,
            },
            .tools = &tools,
        };
        const rows = menuRowCount(projection, 100, 10);
        var row = try composeMcpMenuRow(std.testing.allocator, projection, 2, 100, rows, .en);
        defer row.deinit(std.testing.allocator);
        try std.testing.expect(std.mem.find(u8, row.items, case.present) != null);
        for (case.absent) |text| try std.testing.expect(std.mem.find(u8, row.items, text) == null);
    }
}

test "MCP joined values keep the UI separator and still sanitize each value" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row = picker_presentation.menuRow(&out.writer, 80);
    try appendTerminalSafeJoined(alloc, &row, "", &.{ "Profile", "evil  \x1b]0;owned\x07\n name" });
    // The separator between values keeps two cells; whitespace runs inside
    // an untrusted value still collapse, and its control bytes are escaped.
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "Profile  evil "));
    try std.testing.expect(std.mem.find(u8, out.written(), "evil  ") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\x1b]0;owned") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\\x1b") != null);
    try std.testing.expect(std.mem.findScalar(u8, out.written(), '\n') == null);

    // A single value behaves exactly like the plain terminal-safe line.
    var single: std.Io.Writer.Allocating = .init(alloc);
    defer single.deinit();
    var single_row = picker_presentation.menuRow(&single.writer, 80);
    try appendTerminalSafeSingleLine(alloc, &single_row, "", "a  b", 80);
    try std.testing.expectEqualStrings("a b", single.written());
}

test "MCP menu keeps selection visible when the terminal has one body row" {
    const tools = [_][]const u8{
        "tool-0",
        "tool-1",
        "tool-2",
        "tool-3",
        "tool-4",
        "tool-5",
    };
    const projection: McpMenuProjection = .{
        .state = .{
            .active = true,
            .section = .tools,
            .selected_index = 5,
            .window_start = 0,
            .load_state = .ready,
        },
        .tools = &tools,
    };
    const rows = menuRowCount(projection, 40, 3);
    try std.testing.expectEqual(@as(u16, 3), rows);
    var row = try composeMcpMenuRow(std.testing.allocator, projection, 2, 40, rows, .en);
    defer row.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, row.items, "tool-5") != null);
}

test "MCP preview wraps long and wide-character lines across terminal rows" {
    const projection: McpMenuProjection = .{
        .state = .{
            .active = true,
            .section = .tools,
            .screen = .preview,
            .load_state = .ready,
        },
        .preview = "0123456789abcdefghijkl",
    };
    const rows = menuRowCount(projection, 12, 10);
    try std.testing.expectEqual(@as(u16, 5), rows);

    var first = try composeMcpMenuRow(std.testing.allocator, projection, 2, 12, rows, .en);
    defer first.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, first.items, "0123456789") != null);
    try std.testing.expect(std.mem.find(u8, first.items, "…") == null);

    var second = try composeMcpMenuRow(std.testing.allocator, projection, 3, 12, rows, .en);
    defer second.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, second.items, "abcdefghij") != null);

    var third = try composeMcpMenuRow(std.testing.allocator, projection, 4, 12, rows, .en);
    defer third.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, third.items, "kl") != null);

    const wide: McpMenuProjection = .{
        .state = .{
            .active = true,
            .section = .tools,
            .screen = .preview,
            .load_state = .ready,
        },
        .preview = "界界界界",
    };
    try std.testing.expectEqual(@as(u16, 6), menuRowCount(wide, 5, 10));
}

test "MCP preview keeps fitting words intact across visual rows" {
    const text = "alpha documentation beta";
    try std.testing.expectEqualStrings(
        "alpha",
        previewVisualRow(text, 0, 16).?,
    );
    try std.testing.expectEqualStrings(
        "documentation",
        previewVisualRow(text, 1, 16).?,
    );
    try std.testing.expectEqualStrings(
        "beta",
        previewVisualRow(text, 2, 16).?,
    );
}

test "MCP preview renders from its vertical window offset" {
    const projection: McpMenuProjection = .{
        .state = .{
            .active = true,
            .section = .tools,
            .screen = .preview,
            .window_start = 2,
            .load_state = .ready,
        },
        .preview = "0000000000111111111122222222223333333333",
    };
    const rows = menuRowCount(projection, 12, 4);
    try std.testing.expectEqual(@as(u16, 4), rows);
    var first = try composeMcpMenuRow(std.testing.allocator, projection, 2, 12, rows, .en);
    defer first.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, first.items, "2222222222") != null);
}

test "MCP folio shows an active filter in a two-row menu" {
    const alloc = std.testing.allocator;
    var projection: McpMenuProjection = .{ .state = .{ .active = true, .section = .tools, .load_state = .ready } };
    @memcpy(projection.state.query[0..4], "tool");
    projection.state.query_len = 4;
    const rows = menuRowCount(projection, 80, 2);
    var header = try composeMcpMenuRow(alloc, projection, 0, 80, rows, .en);
    defer header.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, header.items, "tool") != null);
    var empty = try composeMcpMenuRow(alloc, projection, 1, 80, rows, .en);
    defer empty.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, empty.items, "No matching MCP items") != null);
}
