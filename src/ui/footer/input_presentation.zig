const footer_text = @import("../../core/i18n/messages/ui_footer.zig");
const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const image_attachments = @import("../../core/images/image_attachments.zig");
const mcp_menu_state = @import("../../core/mcp/menu_state.zig");
const command_specs = @import("../../core/slash_commands/command_specs.zig");
const session_navigation = @import("../../core/session/session_navigation.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const list_window = @import("../../core/shared/list_window.zig");
const types = @import("../../core/shared/types.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const core_input_runtime = @import("../../core/input/runtime.zig");
const workspace_menu = @import("../../core/workspace/workspace_menu.zig");
const visual_layout = @import("../input/visual_layout.zig");
const ui_render = @import("../render.zig");
const motion = @import("../motion.zig");
const picker_presentation = @import("picker_presentation.zig");
const paper = @import("paper.zig");
const question_ui = @import("question_ui.zig");
const render_input = @import("render_input.zig");
const row_text = @import("row_text.zig");
const status_band_presentation = @import("status_band_presentation.zig");

const Allocator = std.mem.Allocator;
const InputRuntime = core_input_runtime.Runtime;
const RenderContext = render_input.RenderContext;

const max_status_line_len: usize = 512;
pub const max_model_picker_rows: u16 = list_window.default_max_picker_rows;

pub const PickerKind = enum { model_stage, provider_stage, models, file, slash, skills, help, settings, sessions, session_navigation, mcp, retro };
const CappedInputRows = struct {
    row_limit: usize,
    total_lines: u16,
    input_extra: u16,
};

const RawInputGeometry = struct {
    summary: visual_layout.Summary,
    window: visual_layout.VisibleWindow,
    total_lines: u16,
    input_extra: u16,
    slash_completion_count: usize,
    show_slash_query: bool,
    picker_start_col: u16,
};

const ComposedInputRows = struct {
    rows: std.ArrayList(std.ArrayList(u8)) = .empty,

    pub fn deinit(self: *ComposedInputRows, alloc: Allocator) void {
        for (self.rows.items) |*row| row.deinit(alloc);
        self.rows.deinit(alloc);
    }
};

/// Paints a pending group header such as `Steering  2`, clipped to `width`.
/// Queued work is secondary: the running activity stays the primary element.
pub fn composePendingGroupHeader(
    alloc: Allocator,
    group: render_input.PendingGroup,
    count: usize,
    width: u16,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var label_buf: [96]u8 = undefined;
    const label = switch (group) {
        .steering => try footer_text.bufPrint(&label_buf, locale, .pending_steering_group, .{count}),
        .follow_up => try footer_text.bufPrint(&label_buf, locale, .pending_follow_up_group, .{count}),
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row: paper.RowBuilder = .init(&out.writer, width);
    try (paper.FolioHeader{ .title = label, .title_role = .secondary }).write(&row);
    return out.toArrayList();
}

/// Paints `layout`, which must come from `render_input.pending_message_layout`
/// with the same `width`: `│ N. ` before the first row, an aligned indent
/// before the second.
pub fn composePendingMessageRows(
    alloc: Allocator,
    layout: render_input.PendingMessageLayout,
    width: u16,
) !ComposedInputRows {
    var composed: ComposedInputRows = .{};
    try composed.rows.ensureUnusedCapacity(alloc, layout.row_count);
    errdefer composed.deinit(alloc);
    var ordinal_buf: [24]u8 = undefined;
    const ordinal = try std.fmt.bufPrint(&ordinal_buf, "{d}. ", .{layout.ordinal});
    const prefix_width = width -| render_input.pending_rail_cells;
    for (layout.rows[0..layout.row_count], 0..) |content, index| {
        const normalized = try mem_utils.dupe(alloc, content);
        defer mem_utils.free(alloc, normalized);
        for (normalized) |*byte| {
            if (byte.* == '\t') byte.* = ' ';
        }
        var safe = try text_utils.encodeTerminalSafe(alloc, normalized, std.math.maxInt(usize));
        defer safe.deinit(alloc);

        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        var row: paper.RowBuilder = .init(&out.writer, width);
        try row.appendRole(.border, "│ ");
        if (index == 0) {
            try row.appendRole(.muted, ordinal);
        } else {
            try row.inset(@min(ordinal.len, prefix_width));
        }
        const ellipsis = layout.truncated and index + 1 == layout.row_count and layout.content_width > 0;
        const content_budget = layout.content_width - @as(u16, @intFromBool(ellipsis));
        row.right_margin = row.remaining() -| content_budget;
        try row.appendRole(.muted, safe.bytes);
        row.right_margin = 0;
        if (ellipsis) try row.appendRole(.muted, "…");
        composed.rows.appendAssumeCapacity(out.toArrayList());
    }
    return composed;
}

fn composeTestPendingRows(message: []const u8, width: u16, row_limit: u16) !ComposedInputRows {
    const layout = render_input.pending_message_layout(message, 1, width, row_limit);
    return composePendingMessageRows(std.testing.allocator, layout, width);
}

test "pending preview keeps the leading rows aligned under the number" {
    const cases = [_]struct { message: []const u8, width: u16, rows: []const []const u8 }{
        .{ .message = "what is this\r\nLockfile\tfailed\nHIDDEN_TAIL", .width = 40, .rows = &.{ "│ 1. what is this", "│    Lockfile failed…" } },
        // Long paragraphs keep their beginning, not their end.
        .{ .message = "one two three four five six seven eight nine ten HIDDEN_END", .width = 21, .rows = &.{ "│ 1. one two three", "│    four five six…" } },
        .{ .message = "界海語", .width = 8, .rows = &.{ "│ 1. 界", "│    海…" } },
        .{ .message = "before\x1b[2Jafter", .width = 80, .rows = &.{"│ 1. before\\x1b[2Jafter"} },
    };
    for (cases) |case| {
        var rows = try composeTestPendingRows(case.message, case.width, 2);
        defer rows.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.rows.len, rows.rows.items.len);
        for (case.rows, rows.rows.items) |expected, row| {
            var plain: [512]u8 = undefined;
            try std.testing.expectEqualStrings(expected, try testPlainRow(row.items, &plain));
            try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= case.width);
        }
    }
}

test "pending preview layout and painted rows agree at narrow widths" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "", "first\nsecond\nthird", "alpha\tbeta", "界海語", "é\xff\x1b[2Jtail", "abc\n\ndef", "12\r\n34\r56", "\u{1f469}\u{200d}\u{2764}\u{fe0f}\u{200d}\u{1f48b}\u{200d}\u{1f469}" }) |message| {
        for ([_]u16{ 0, 1, 2, 3, 4, 5, 6, 8, 12, 31, 33, 80 }) |width| {
            for ([_]usize{ 1, 9, 10, 123 }) |ordinal| {
                for ([_]u16{ 0, 1, 2 }) |limit| {
                    const layout = render_input.pending_message_layout(message, ordinal, width, limit);
                    var rows = try composePendingMessageRows(alloc, layout, width);
                    defer rows.deinit(alloc);
                    try std.testing.expectEqual(@as(usize, layout.row_count), rows.rows.items.len);
                    try std.testing.expect(rows.rows.items.len <= limit);
                    for (rows.rows.items) |row| {
                        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
                        try std.testing.expect(std.unicode.utf8ValidateSlice(row.items));
                        try std.testing.expect(std.mem.find(u8, row.items, "\\x0a") == null);
                        try std.testing.expect(std.mem.find(u8, row.items, "\\x0d") == null);
                        try std.testing.expect(std.mem.find(u8, row.items, "\\x09") == null);
                        try std.testing.expect(std.mem.find(u8, row.items, "\x1b[2J") == null);
                    }
                }
            }
        }
    }
}

pub fn slashInputPrefix(registry: command_specs.SlashRegistry, items: []const u8) []const u8 {
    return command_specs.slashCompletionPrefix(registry, items) orelse "";
}

pub fn inputRowLimit(content_bottom: u16) usize {
    const max_extra: usize = if (content_bottom > 4) content_bottom / 2 else 0;
    return max_extra + 1;
}

pub fn cappedInputRows(total_rows: usize, content_bottom: u16, input_visible: bool) CappedInputRows {
    const row_limit = inputRowLimit(content_bottom);
    const visible_rows = @min(total_rows, row_limit);
    const total_lines: u16 = @intCast(visible_rows);
    const input_extra: u16 = if (input_visible and total_lines > 1) total_lines - 1 else 0;
    return .{
        .row_limit = row_limit,
        .total_lines = total_lines,
        .input_extra = input_extra,
    };
}

pub fn slashCompletionPickerPrefix(ctx: RenderContext, modal_active: bool, show_model_query: bool, show_file_query: bool) ?[]const u8 {
    if (ctx.input.picker.isInlinePickerSuppressed(.slash) or modal_active or show_model_query or show_file_query) return null;
    if (ctx.input.picker.inlinePickerTriggerKind(&ctx.input.edit_state) != .slash) return null;
    // Mid-turn bare `/model` owns the footer slot before the staged picker opens.
    if (ctx.stream.active and ctx.input.picker.isModelShapedInput(&ctx.input.edit_state)) return null;
    const prefix = slashInputPrefix(ctx.slash_registry, ctx.input.edit_state.input.items);
    return if (prefix.len > 0) prefix else null;
}

fn slashCompletionPickerActive(ctx: RenderContext, modal_active: bool, show_model_query: bool, show_file_query: bool) bool {
    return slashCompletionPickerPrefix(ctx, modal_active, show_model_query, show_file_query) != null;
}

fn slashCompletionPickerCount(ctx: RenderContext, modal_active: bool, show_model_query: bool, show_file_query: bool) usize {
    const prefix = slashCompletionPickerPrefix(ctx, modal_active, show_model_query, show_file_query) orelse return 0;
    return picker_presentation.mixedSlashCompletionCount(ctx.slash_registry, prefix, ctx.skills_menu.items);
}

fn slashRawAnchor(input_items: []const u8, prefix: []const u8) ?usize {
    const slash_anchor = command_specs.argCompletionAnchor(prefix);
    if (slash_anchor == 0 or prefix.len > input_items.len or slash_anchor > prefix.len) return null;
    const leading_ws = input_items.len - prefix.len;
    return leading_ws + slash_anchor;
}

pub fn measureRawInputGeometryPreparedWithProvider(
    ctx: RenderContext,
    terminal_cols: u16,
    content_bottom: u16,
    input_visible: bool,
    modal_active: bool,
    show_model_query: bool,
    show_provider_query: bool,
    show_file_query: bool,
    prepared_slash_completion_count: ?usize,
) RawInputGeometry {
    const display_input = ctx.input.edit_state.input.items;
    const display_cursor = ctx.input.edit_state.cursor;
    const display_images = ctx.pending_images;
    const display_pasted_blocks = ctx.input.entities.pasted_blocks.items;
    const display_image_tokens = ctx.input.entities.image_tokens.items;
    const display_skill_tokens = ctx.input.entities.skill_tokens.items;
    const slash_prefix = slashInputPrefix(ctx.slash_registry, ctx.input.edit_state.input.items);
    const raw_anchor: ?usize = if (show_model_query)
        ctx.model_completion_anchor
    else if (show_provider_query)
        ctx.provider_picker_completion_anchor
    else if (show_file_query)
        ctx.file_completion_anchor
    else
        slashRawAnchor(ctx.input.edit_state.input.items, slash_prefix);

    const summary = visual_layout.summarize(.{
        .locale = ctx.locale,
        .input = display_input,
        .cursor = display_cursor,
        .terminal_cols = terminal_cols,
        .images = display_images,
        .pasted_blocks = display_pasted_blocks,
        .image_tokens = display_image_tokens,
        .skill_tokens = display_skill_tokens,
    }, raw_anchor);
    const capped = cappedInputRows(summary.total_rows, content_bottom, input_visible);
    const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, capped.row_limit);
    const slash_query_active = slashCompletionPickerActive(ctx, modal_active, show_model_query, show_provider_query or show_file_query);
    const slash_completion_count = if (slash_query_active)
        prepared_slash_completion_count orelse
            slashCompletionPickerCount(ctx, modal_active, show_model_query, show_provider_query or show_file_query)
    else
        0;
    const show_slash_query = slash_query_active and slash_completion_count > 0;
    const picker_start_col = if (show_model_query or show_provider_query or show_file_query or show_slash_query)
        visual_layout.projectedAnchorColumn(summary, terminal_cols)
    else
        @as(u16, 1);

    return .{
        .summary = summary,
        .window = window,
        .total_lines = capped.total_lines,
        .input_extra = capped.input_extra,
        .slash_completion_count = slash_completion_count,
        .show_slash_query = show_slash_query,
        .picker_start_col = picker_start_col,
    };
}

/// What the composed hint row painted beyond its text.
pub const HintRowShown = struct {
    /// The background ring leads the row.
    ring: bool = false,
    /// The full-access notice is on the row.
    danger: bool = false,
};

/// Cells between the left status and right-aligned text.
const right_text_gap: usize = 2;

/// Right-aligned text for the current state, widest first, and the text that
/// owns the whole row when no variant fits beside the left side.
const RightText = struct {
    variants: [3][]const u8 = @splat(""),
    count: usize = 0,
    row_owner: ?[]const u8 = null,
    danger: bool = false,
};

fn rightTextFor(approval_active: bool, ctx: RenderContext, question_active: bool) RightText {
    // The armed interrupt cue guards an irreversible cancel of active work,
    // so it outranks the armed clear cue, which outranks the question
    // suppression: a freeform draft mid-question shares the double-Esc
    // contract of the composer.
    if (ctx.esc_interrupt_armed) return .{
        .variants = .{
            footer_text.text(ctx.locale, .esc_again_to_interrupt),
            footer_text.text(ctx.locale, .esc_esc_interrupt),
            "esc esc",
        },
        .count = 3,
        .row_owner = footer_text.text(ctx.locale, .esc_esc_to_interrupt),
    };
    if (ctx.esc_clear_armed) return .{
        .variants = .{ footer_text.text(ctx.locale, .esc_again_to_clear), "", "" },
        .count = 1,
        .row_owner = footer_text.text(ctx.locale, .esc_again_to_clear),
    };
    // Transient interaction hints own the row; the notice waits for them.
    if (approval_active or question_active or ctx.ctrl_c_pending) return .{};
    var right: RightText = .{ .danger = true };
    for ([_][]const u8{ ctx.danger_status, ctx.danger_status_compact }) |text| {
        if (text.len == 0) continue;
        right.variants[right.count] = text;
        right.count += 1;
    }
    return right;
}

/// Fits the left status into `limit` cells: the background label first, then
/// the status segments in the cells that remain.
fn fitStatusLeft(
    approval_active: bool,
    ctx: RenderContext,
    statusline: ui_render.StatuslineItems,
    limit: usize,
    status_buf: []u8,
    line_buf: []u8,
) BackgroundHint {
    const label = backgroundHintLine(line_buf, ctx, "");
    const label_width = display_width.visibleWidthIgnoringAnsi(label.line);
    const reserved = if (label_width > 0) label_width + display_width.visibleWidth(ui_render.statusline_separator) else 0;
    const status = ui_render.buildHintLine(
        approval_active,
        ctx.has_api_key,
        ctx.model,
        ctx.permission_mode,
        ctx.fast_indicator_active,
        ctx.effort,
        ctx.model_supports_effort,
        statusline,
        @intCast(@min(limit -| reserved, std.math.maxInt(u16))),
        status_buf,
    );
    return backgroundHintLine(line_buf, ctx, status);
}

/// The bottom row: the status (or a transient hint) on the left and, when it
/// fits two cells beside the left side, one right-aligned text. The left side
/// keeps its fitted values; the right text yields to its compact form, then
/// drops whole. The workspace identity only fills width the right text
/// leaves, so it is never painted under it.
pub fn composeHintRowShowingRing(
    alloc: Allocator,
    approval_active: bool,
    ctx: RenderContext,
    width: u16,
    shown: *HintRowShown,
) !std.ArrayList(u8) {
    shown.* = .{};
    const width_usize: usize = width;
    const right = rightTextFor(approval_active, ctx, ctx.question != null);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row: paper.RowBuilder = .init(&out.writer, width);
    if (ctx.question) |projection| {
        if (right.row_owner == null) {
            try row.inset(paper.sheet_inset);
            try question_ui.writeInteractionHint(&row, projection, ctx.locale, true);
        } else {
            const cue = for (right.variants[0..right.count]) |candidate| {
                const cells = display_width.visibleWidth(candidate);
                if (question_ui.interactionHintMinimumWidth(ctx.locale) + right_text_gap + cells <= width_usize) break candidate;
            } else null;
            if (cue) |text| {
                try row.inset(paper.sheet_inset);
                row.right_margin = right_text_gap + display_width.visibleWidth(text);
                try question_ui.writeInteractionHint(&row, projection, ctx.locale, false);
                row.right_margin = 0;
                _ = try paper.KeyHintRail.writeRight(&row, .{ .text = text });
            } else try row.appendRole(.muted, right.row_owner.?);
        }
        return out.toArrayList();
    }
    const fixed_left = if (ctx.ctrl_c_pending) footer_text.text(ctx.locale, .press_ctrl_c_again_to_exit) else null;

    var statusline = ctx.statusline;
    statusline.locale = ctx.locale;
    var status_buf: [max_status_line_len]u8 = undefined;
    var line_buf: [max_status_line_len]u8 = undefined;

    // The narrowest left side: the transient hint, or the status without the
    // workspace identity that otherwise fills the remaining width.
    var core_width: usize = 0;
    if (fixed_left) |text| {
        core_width = display_width.visibleWidth(text);
    } else {
        var core_items = statusline;
        core_items.workspace_label = "";
        core_width = display_width.visibleWidthIgnoringAnsi(
            fitStatusLeft(approval_active, ctx, core_items, width_usize, &status_buf, &line_buf).line,
        );
    }

    var right_text: []const u8 = "";
    for (right.variants[0..right.count]) |candidate| {
        if (core_width + right_text_gap + display_width.visibleWidth(candidate) <= width_usize) {
            right_text = candidate;
            break;
        }
    }
    const right_width = display_width.visibleWidth(right_text);
    const left_limit = if (right_text.len > 0) width_usize - right_width - right_text_gap else width_usize;

    row.right_margin = width_usize - left_limit;
    var ring_visible = false;
    if (right_text.len == 0 and right.row_owner != null) {
        try row.appendRole(.muted, right.row_owner.?);
    } else if (fixed_left) |text| {
        try row.appendRole(.muted, text);
    } else {
        const fitted = fitStatusLeft(approval_active, ctx, statusline, left_limit, &status_buf, &line_buf);
        try row.appendAnsi(shared_theme.roleStyle(.muted), fitted.line);
        ring_visible = fitted.ring and row.column > 0;
    }
    row.right_margin = 0;
    const right_visible = try paper.KeyHintRail.writeRight(&row, .{
        .text = right_text,
        .kind = if (right.danger) .danger else .counter,
    });
    shown.* = .{
        .ring = ring_visible,
        .danger = right.danger and right_visible,
    };
    return out.toArrayList();
}

const BackgroundHint = struct {
    line: []const u8,
    ring: bool = false,
};

/// Leads the hint row with the running background count. Root turns,
/// subagent children, and the active session review are listed in Ctrl+O,
/// so their sum keeps its shortcut. Terminals, active Retro, and active Plan
/// show a bare count. With `ctx.background_ring`, the label starts with the
/// accent background ring sampled from the frame's shared clock.
fn backgroundHintLine(buf: []u8, ctx: RenderContext, base: []const u8) BackgroundHint {
    const background = ctx.background;
    const detail_visible = background.root_turns + background.subagents + background.review;
    const bare = background.terminal_sessions + background.retro + background.plan;
    if (detail_visible == 0 and bare == 0) return .{ .line = base };
    var writer: std.Io.Writer = .fixed(buf);
    if (ctx.background_ring) {
        const sample = ctx.selection.sample;
        const accent = if (sample.color == .none) "" else shared_theme.roleStyle(.accent);
        const resume_style = if (sample.color == .none) "" else shared_theme.roleStyle(.muted);
        writer.print("{s}{s}{s} ", .{ accent, status_band_presentation.backgroundRingGlyph(sample), resume_style }) catch return .{ .line = base };
    }
    if (detail_visible > 0)
        footer_text.Messages.format(&writer, ctx.locale, .background_turns_ctrl_o, .{detail_visible}) catch return .{ .line = base }
    else
        footer_text.Messages.format(&writer, ctx.locale, .background_count, .{bare}) catch return .{ .line = base };
    if (base.len > 0) {
        writer.writeAll(ui_render.statusline_separator) catch return .{ .line = writer.buffered(), .ring = ctx.background_ring };
        writer.writeAll(base) catch {};
    }
    return .{ .line = writer.buffered(), .ring = ctx.background_ring };
}

/// `selectable` is false when no row can be chosen (loading, empty, no
/// matches, failed); the hint then omits moving and choosing.
pub fn composeSkillsMenuHintRow(alloc: Allocator, width: u16, ctrl_c_pending: bool, selectable: bool, locale: i18n.Locale) !std.ArrayList(u8) {
    return composeCatalogMenuHintRow(alloc, width, ctrl_c_pending, .source, selectable, true, locale);
}

/// `provider_tabs_live` is true only when Tab can switch providers.
pub fn composeModelsMenuHintRow(alloc: Allocator, width: u16, ctrl_c_pending: bool, selectable: bool, provider_tabs_live: bool, locale: i18n.Locale) !std.ArrayList(u8) {
    return composeCatalogMenuHintRow(alloc, width, ctrl_c_pending, .provider, selectable, provider_tabs_live, locale);
}

pub fn composeResumeMenuHintRow(alloc: Allocator, width: u16, ctrl_c_pending: bool, selectable: bool, locale: i18n.Locale) !std.ArrayList(u8) {
    return composeCatalogMenuHintRow(alloc, width, ctrl_c_pending, .scope, selectable, true, locale);
}

fn composeCtrlCWarningRow(alloc: Allocator, width: u16, text: []const u8) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row: paper.RowBuilder = .init(&out.writer, width);
    try row.inset(paper.sheet_inset);
    try row.appendRole(.muted, text);
    return out.toArrayList();
}

const max_key_groups = paper.KeyHintRail.max_groups;

/// Paints the widest of `variants` that fits `width` in the hint tone.
fn composeHintRow(alloc: Allocator, width: u16, variants: []const []const u8) !std.ArrayList(u8) {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row: paper.RowBuilder = .init(&out.writer, width);
    try row.inset(paper.sheet_inset);
    try paper.KeyHintRail.writeVariants(&row, variants);
    return out.toArrayList();
}

/// When no row can be chosen, the one useful action leads and optional
/// shortcuts yield before it. The action can shorten to its key.
fn composeEmptyMenuHintRow(alloc: Allocator, width: u16, action: []const u8, others: []const u8) !std.ArrayList(u8) {
    var others_buf: [max_key_groups]paper.KeyHintRail.KeyGroup = undefined;
    const other_groups = paper.KeyHintRail.parseGroups(others, &others_buf);
    var groups: [max_key_groups + 1]paper.KeyHintRail.KeyGroup = undefined;
    groups[0] = .fromText(action);
    @memcpy(groups[1..][0..other_groups.len], other_groups);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row: paper.RowBuilder = .init(&out.writer, width);
    try row.inset(paper.sheet_inset);
    try (paper.KeyHintRail{ .groups = groups[0 .. other_groups.len + 1] }).write(&row);
    return out.toArrayList();
}

pub fn composeMcpMenuHintRow(
    alloc: Allocator,
    width: u16,
    ctrl_c_pending: bool,
    projection: render_input.McpMenuProjection,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    const state = projection.state;
    if (ctrl_c_pending) return composeCtrlCWarningRow(alloc, width, footer_text.text(locale, .press_ctrl_c_again_to_exit));

    // Browse rows are selectable once they exist; catalog sections still
    // loading show the previous server's rows as unavailable.
    const selectable = projection.itemCount() > 0 and
        !(state.load_state == .loading and state.section != .servers);
    if (state.screen == .browse and !selectable) {
        return if (state.section == .servers)
            composeEmptyMenuHintRow(alloc, width, footer_text.text(locale, .esc_close), footer_text.text(locale, .tab_section_a_add_r_reload_c_help))
        else
            composeEmptyMenuHintRow(alloc, width, footer_text.text(locale, .esc_back), footer_text.text(locale, .tab_section_filter));
    }

    const root_variants = [_][]const u8{
        footer_text.text(locale, .move_tab_section_enter_inspect_a_add_r_reload_c_help_esc_close),
        footer_text.text(locale, .move_tab_section_enter_a_add_r_reload_c_help_esc),
        "tab enter a r c esc",
    };
    const catalog_variants = [_][]const u8{
        footer_text.text(locale, .navigate_tab_section_enter_open_filter_esc_back),
        footer_text.text(locale, .move_tab_section_enter_filter_esc),
        "tab enter / esc",
    };
    const preview_variants = [_][]const u8{
        footer_text.text(locale, .scroll_i_insert_esc_back),
        footer_text.text(locale, .scroll_i_insert_esc),
        "↑↓ i esc",
    };
    const add_variants = [_][]const u8{
        footer_text.text(locale, .type_field_enter_next_save_tab_transport_esc_cancel),
        footer_text.text(locale, .type_enter_next_save_tab_transport_esc),
        "enter tab esc",
    };
    const argument_variants = [_][]const u8{
        footer_text.text(locale, .type_value_enter_next_preview_tab_complete_esc_cancel),
        footer_text.text(locale, .type_enter_next_tab_complete_esc),
        "enter tab esc",
    };
    var details: std.ArrayList(u8) = .empty;
    defer details.deinit(alloc);
    if (projection.selectedServer()) |server| {
        const labels = [_]struct { action: mcp_menu_state.Action, label: []const u8 }{
            .{ .action = .authenticate, .label = footer_text.text(locale, .enter_sign_in) },
            .{ .action = .trust_approve, .label = footer_text.text(locale, .a_approve) },
            .{ .action = .trust_reject, .label = footer_text.text(locale, .x_reject) },
            .{ .action = .remove, .label = footer_text.text(locale, .d_remove) },
            .{ .action = .logout, .label = footer_text.text(locale, .l_logout) },
        };
        for (labels) |item| if (mcp_menu_state.serverActionAvailable(item.action, server)) try details.appendSlice(alloc, item.label);
    }
    try details.appendSlice(alloc, footer_text.text(locale, .c_help_esc_back));
    const details_variants = [_][]const u8{ details.items, footer_text.text(locale, .c_help_esc_back), "c esc" };
    const confirm_variants = [_][]const u8{
        footer_text.text(locale, .enter_confirm_esc_cancel),
        footer_text.text(locale, .enter_confirm_esc),
        "enter esc",
    };
    const info_variants = [_][]const u8{
        footer_text.text(locale, .esc_back),
        "esc",
        "esc",
    };
    const variants = switch (state.screen) {
        .browse => if (state.section == .servers) root_variants else catalog_variants,
        .preview => preview_variants,
        .add => add_variants,
        .arguments => argument_variants,
        .info => info_variants,
        .details => details_variants,
        .confirm => confirm_variants,
    };
    return composeHintRow(alloc, width, &variants);
}

pub fn composeHelpMenuHintRow(alloc: Allocator, width: u16, ctrl_c_pending: bool, selectable: bool, locale: i18n.Locale) !std.ArrayList(u8) {
    if (ctrl_c_pending) return composeCtrlCWarningRow(alloc, width, footer_text.text(locale, .press_ctrl_c_again_to_exit));
    if (!selectable) {
        return composeEmptyMenuHintRow(alloc, width, footer_text.text(locale, .esc_close), footer_text.text(locale, .tab_category));
    }

    const variants = [_][]const u8{
        footer_text.text(locale, .navigate_tab_category_enter_open_esc_close),
        footer_text.text(locale, .navigate_tab_category_enter_open_esc_close_33),
        footer_text.text(locale, .move_tab_category_enter_esc),
        footer_text.text(locale, .tab_category_enter_open_esc),
        "tab enter esc",
    };
    return composeHintRow(alloc, width, &variants);
}

/// What the selected settings row does with ←→ and Enter.
pub const SettingsRowAction = enum {
    /// ←→ cycles the value.
    change,
    /// ←→ previews described options; Enter applies.
    preview,
    /// Enter opens a picker or prompt for the value; ←→ does nothing.
    open_editor,
};

pub fn composeSettingsMenuHintRow(
    alloc: Allocator,
    width: u16,
    locale: i18n.Locale,
    ctrl_c_pending: bool,
    selectable: bool,
    action: SettingsRowAction,
) !std.ArrayList(u8) {
    const messages = i18n.settings;
    if (ctrl_c_pending) return composeCtrlCWarningRow(alloc, width, messages.text(locale, .exit_confirm));
    if (!selectable) {
        return composeEmptyMenuHintRow(alloc, width, footer_text.text(locale, .esc_close), footer_text.text(locale, .tab_category));
    }

    const change_variants = [_][]const u8{
        messages.text(locale, .hint_change_wide),
        messages.text(locale, .hint_change_medium),
        messages.text(locale, .hint_change_compact),
        messages.text(locale, .hint_change_short),
        messages.text(locale, .hint_change_minimal),
    };
    const preview_variants = [_][]const u8{
        messages.text(locale, .hint_preview_wide),
        messages.text(locale, .hint_preview_medium),
        messages.text(locale, .hint_preview_compact),
        messages.text(locale, .hint_preview_short),
        messages.text(locale, .hint_preview_minimal),
    };
    const open_variants = [_][]const u8{
        footer_text.text(locale, .navigate_tab_category_enter_open_esc_close),
        footer_text.text(locale, .move_tab_category_enter_esc),
        footer_text.text(locale, .tab_category_enter_open_esc),
        "tab enter esc",
    };
    return switch (action) {
        .change => composeHintRow(alloc, width, &change_variants),
        .preview => composeHintRow(alloc, width, &preview_variants),
        .open_editor => composeHintRow(alloc, width, &open_variants),
    };
}

pub fn composeCompactCommandMenuHintRow(
    alloc: Allocator,
    width: u16,
    menu: render_input.CompactCommandMenuProjection,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    if (menu == .usage) {
        // Without model rows only the scope and a refresh remain live.
        const snapshot = menu.usage.snapshot;
        if (snapshot == null or snapshot.?.models.len == 0) {
            return composeEmptyMenuHintRow(alloc, width, footer_text.text(locale, .esc_close), footer_text.text(locale, .tab_scope_r_refresh));
        }
    }
    const variants = switch (menu) {
        .usage => [_][]const u8{
            footer_text.text(locale, .tab_scope_model_enter_expand_r_refresh_esc_close),
            footer_text.text(locale, .tab_scope_model_enter_expand_r_refresh_esc),
            "tab ↑↓  enter  r  esc",
        },
        // Add directory is always available; ↑↓ moves only between actions.
        .workspace => |workspace| if (workspace_menu.State.actionCount(workspace.entries) > 1) [_][]const u8{
            footer_text.text(locale, .navigate_enter_use_esc_close),
            footer_text.text(locale, .move_enter_use_esc),
            "enter esc",
        } else [_][]const u8{
            footer_text.text(locale, .enter_use_esc_close),
            "enter esc",
            "enter esc",
        },
    };
    return composeHintRow(alloc, width, &variants);
}

const CatalogTabKind = enum {
    source,
    provider,
    scope,
};

fn composeCatalogMenuHintRow(
    alloc: Allocator,
    width: u16,
    ctrl_c_pending: bool,
    tab_kind: CatalogTabKind,
    selectable: bool,
    tab_live: bool,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    if (ctrl_c_pending) return composeCtrlCWarningRow(alloc, width, footer_text.text(locale, .press_ctrl_c_again_to_exit));
    if (!selectable) {
        const tab: []const u8 = if (!tab_live) "" else switch (tab_kind) {
            .source => footer_text.text(locale, .tab_source),
            .provider => footer_text.text(locale, .tab_provider),
            .scope => footer_text.text(locale, .tab_scope),
        };
        return composeEmptyMenuHintRow(alloc, width, footer_text.text(locale, .esc_close), tab);
    }

    const source_variants = [_][]const u8{
        footer_text.text(locale, .navigate_tab_source_enter_use_esc_close),
        footer_text.text(locale, .navigate_tab_source_enter_use_esc_close_43),
        footer_text.text(locale, .move_tab_source_enter_esc),
        footer_text.text(locale, .enter_use_esc_close),
        "enter esc",
    };
    const provider_variants = [_][]const u8{
        footer_text.text(locale, .navigate_tab_provider_enter_use_esc_close),
        footer_text.text(locale, .navigate_tab_provider_enter_use_esc_close_47),
        footer_text.text(locale, .move_tab_provider_enter_esc),
        footer_text.text(locale, .enter_use_esc_close),
        "enter esc",
    };
    // A single provider has no tabs, so Tab is not advertised.
    const untabbed_variants = [_][]const u8{
        footer_text.text(locale, .navigate_enter_use_esc_close),
        footer_text.text(locale, .navigate_enter_use_esc_close_53),
        footer_text.text(locale, .move_enter_esc),
        footer_text.text(locale, .enter_use_esc_close),
        "enter esc",
    };
    const scope_variants = [_][]const u8{
        footer_text.text(locale, .navigate_tab_scope_enter_resume_esc_close),
        footer_text.text(locale, .navigate_tab_scope_enter_resume_esc_close_50),
        footer_text.text(locale, .move_tab_scope_enter_esc),
        footer_text.text(locale, .enter_resume_esc_close),
        "enter esc",
    };
    const variants = if (!tab_live) untabbed_variants else switch (tab_kind) {
        .source => source_variants,
        .provider => provider_variants,
        .scope => scope_variants,
    };
    return composeHintRow(alloc, width, &variants);
}

pub fn composeSlashMenuHintRow(alloc: Allocator, width: u16, locale: i18n.Locale) !std.ArrayList(u8) {
    const variants = [_][]const u8{
        footer_text.text(locale, .navigate_enter_use_esc_close),
        footer_text.text(locale, .navigate_enter_use_esc_close_53),
        footer_text.text(locale, .move_enter_esc),
        footer_text.text(locale, .enter_use_esc_close),
        "enter esc",
    };
    return composeHintRow(alloc, width, &variants);
}

/// `/tree`, fork and recover browse and decision phases. Leading groups drop
/// first; Enter and Esc stay.
pub fn composeSessionNavigationHintRow(
    alloc: Allocator,
    width: u16,
    state: *const session_navigation.State,
    locale: i18n.Locale,
) !std.ArrayList(u8) {
    var groups: [max_key_groups][]const u8 = undefined;
    var count: usize = 0;
    switch (state.phase) {
        .browse => {
            groups[count] = footer_text.text(locale, .hint_type_search);
            count += 1;
            groups[count] = footer_text.text(locale, .hint_select);
            count += 1;
            if (state.mode == .tree) {
                groups[count] = footer_text.text(locale, .hint_tab_filter);
                count += 1;
                groups[count] = footer_text.text(locale, .hint_fold);
                count += 1;
            }
            groups[count] = switch (state.mode) {
                .fork => footer_text.text(locale, .hint_enter_fork),
                .tree => footer_text.text(locale, .hint_enter_choose),
                .recover => footer_text.text(locale, .hint_enter_recover),
            };
            count += 1;
            groups[count] = footer_text.text(locale, .hint_esc_cancel);
            count += 1;
        },
        .choose_restore => {
            groups[count] = footer_text.text(locale, .hint_select);
            count += 1;
            groups[count] = footer_text.text(locale, .hint_enter_continue);
            count += 1;
            groups[count] = footer_text.text(locale, .esc_back);
            count += 1;
        },
        .attest_writers, .confirm_restore => {
            groups[count] = footer_text.text(locale, .hint_enter_confirm);
            count += 1;
            groups[count] = footer_text.text(locale, .hint_esc_cancel);
            count += 1;
        },
    }
    var key_groups: [max_key_groups]paper.KeyHintRail.KeyGroup = undefined;
    for (groups[0..count], key_groups[0..count]) |group, *key_group| key_group.* = .fromText(group);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var row: paper.RowBuilder = .init(&out.writer, width);
    try row.inset(paper.sheet_inset);
    try (paper.KeyHintRail{ .groups = key_groups[0..count], .drop_leading = true, .keep = 2 }).write(&row);
    return out.toArrayList();
}

pub fn composeVisibleInputRows(
    alloc: Allocator,
    source: visual_layout.Source,
    window: visual_layout.VisibleWindow,
) !ComposedInputRows {
    var result = ComposedInputRows{};
    errdefer result.deinit(alloc);
    if (window.row_count == 0) return result;

    const end_row = window.first_row + window.row_count;
    var current: std.ArrayList(u8) = .empty;
    errdefer current.deinit(alloc);
    var row_started = false;
    var remaining_cells: usize = 0;
    var omitted_positive_unit = false;

    var it = visual_layout.iterator(source);
    while (it.next()) |event| switch (event) {
        .unit => |unit| {
            if (unit.row_index < window.first_row) continue;
            if (unit.row_index >= end_row) break;
            try startComposedInputRow(
                alloc,
                &current,
                source.terminal_cols,
                unit.row_index,
                unit.row_index == window.first_row and window.first_row > 0,
                &row_started,
                &remaining_cells,
            );
            try appendLayoutUnit(alloc, &current, source, unit, &remaining_cells, &omitted_positive_unit);
        },
        .row_end => |row| {
            if (row.index < window.first_row) continue;
            if (row.index >= end_row) break;
            try startComposedInputRow(
                alloc,
                &current,
                source.terminal_cols,
                row.index,
                row.index == window.first_row and window.first_row > 0,
                &row_started,
                &remaining_cells,
            );
            try finishComposedInputRow(alloc, &current, source.terminal_cols);
            try result.rows.append(alloc, current);
            current = .empty;
            row_started = false;
            remaining_cells = 0;
            omitted_positive_unit = false;
            if (row.index + 1 >= end_row) break;
        },
    };

    return result;
}

pub fn appendInlineCompletionSuffix(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    width: u16,
    suffix: []const u8,
) !void {
    if (suffix.len == 0) return;
    const used_cells = display_width.visibleWidthIgnoringAnsi(row.items);
    if (used_cells >= @as(usize, width)) return;

    var out = std.Io.Writer.Allocating.fromArrayList(alloc, row);
    defer row.* = out.toArrayList();
    var builder: paper.RowBuilder = .init(&out.writer, width);
    builder.column = used_cells;
    try builder.appendRole(.muted, suffix);
}

fn startComposedInputRow(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    width: u16,
    row_index: usize,
    hidden_above: bool,
    started: *bool,
    remaining_cells: *usize,
) !void {
    if (started.*) return;
    started.* = true;
    const prefix = visual_layout.inputPrefix(row_index);
    var out = std.Io.Writer.Allocating.fromArrayList(alloc, row);
    defer row.* = out.toArrayList();
    var builder: paper.RowBuilder = .init(&out.writer, width);
    try builder.appendRole(.border, if (hidden_above) "│↑" else "│ ");
    remaining_cells.* = @as(usize, width) -| prefix.cell_width;
}

fn appendLayoutUnit(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    source: visual_layout.Source,
    unit: visual_layout.Unit,
    remaining_cells: *usize,
    omitted_positive_unit: *bool,
) !void {
    if (remaining_cells.* == 0) return;

    const selected = if (source.selection) |selection|
        unit.raw_start < selection.end and unit.raw_end > selection.start
    else
        false;
    if (selected) try row.appendSlice(alloc, "\x1b[7m");
    try appendLayoutUnitContent(
        alloc,
        row,
        source,
        unit,
        remaining_cells,
        omitted_positive_unit,
    );
    if (selected) {
        try row.appendSlice(alloc, ui_render.reset_style);
    }
}

fn appendLayoutUnitContent(
    alloc: Allocator,
    row: *std.ArrayList(u8),
    source: visual_layout.Source,
    unit: visual_layout.Unit,
    remaining_cells: *usize,
    omitted_positive_unit: *bool,
) !void {
    switch (unit.kind) {
        .text => {
            if (unit.cell_width == 0) {
                if (!omitted_positive_unit.*) try row.appendSlice(alloc, source.input[unit.raw_start..unit.raw_end]);
                return;
            }
            if (unit.cell_width <= remaining_cells.*) {
                try row.appendSlice(alloc, source.input[unit.raw_start..unit.raw_end]);
                remaining_cells.* -= unit.cell_width;
                omitted_positive_unit.* = false;
            } else {
                omitted_positive_unit.* = true;
            }
        },
        .paste_placeholder => {
            const emit_cells = @min(unit.cell_width, remaining_cells.*);
            try row_text.appendClipped(
                alloc,
                row,
                source.input[unit.raw_start..unit.raw_end],
                @intCast(emit_cells),
            );
            remaining_cells.* -= emit_cells;
            omitted_positive_unit.* = emit_cells < unit.cell_width;
        },
        .tab => {
            if (unit.cell_width == 0) return;
            if (unit.cell_width <= remaining_cells.*) {
                try row.appendNTimes(alloc, ' ', unit.cell_width);
                remaining_cells.* -= unit.cell_width;
                omitted_positive_unit.* = false;
            } else {
                omitted_positive_unit.* = true;
            }
        },
        .skill_token => |token_index| {
            const token = source.skill_tokens[token_index];
            const emit_cells = @min(unit.cell_width, remaining_cells.*);
            if (emit_cells == 0) {
                omitted_positive_unit.* = unit.cell_width > 0;
                return;
            }
            var out = std.Io.Writer.Allocating.fromArrayList(alloc, row);
            defer row.* = out.toArrayList();
            var builder: paper.RowBuilder = .init(&out.writer, emit_cells);
            try builder.appendRawStyle(paper.InlineBadge.style(.tag), token.name);
            remaining_cells.* -= emit_cells;
            omitted_positive_unit.* = unit.cell_width > emit_cells;
        },
        .image_badge => |badge| {
            const emit_cells = @min(unit.cell_width, remaining_cells.*);
            if (emit_cells == 0) {
                omitted_positive_unit.* = unit.cell_width > 0;
                return;
            }
            var writer = std.Io.Writer.Allocating.fromArrayList(alloc, row);
            defer row.* = writer.toArrayList();
            const styled = shared_theme.colorEnabled();
            if (styled) try writer.writer.writeAll(paper.InlineBadge.style(.attachment));
            const badge_start = writer.written().len;
            const attachment = source.images[badge.attachment_index];
            try image_attachments.writeImageBadgeClipped(&writer.writer, attachment.id, attachment.path, emit_cells, source.locale);
            const written_cells = display_width.visibleWidthIgnoringAnsi(writer.written()[badge_start..]);
            if (styled) try writer.writer.writeAll(paper.reset_style);
            remaining_cells.* -= written_cells;
            omitted_positive_unit.* = unit.cell_width > written_cells;
        },
    }
}

fn finishComposedInputRow(alloc: Allocator, row: *std.ArrayList(u8), width: u16) !void {
    if (display_width.visibleWidthIgnoringAnsi(row.items) < @as(usize, width)) try row.appendSlice(alloc, "\x1b[K");
}

fn testRenderContext(input: *const InputRuntime) RenderContext {
    return .{
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = input,
    };
}

test "composeVisibleInputRows clears to eol only when input leaves cells free" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, clears: bool }{
        .{ .input = "12345", .clears = false },
        .{ .input = "1234", .clears = true },
    };
    for (cases) |case| {
        const source = visual_layout.Source{ .input = case.input, .cursor = case.input.len, .terminal_cols = 7 };
        const summary = visual_layout.summarize(source, null);
        const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, 1);
        var composed = try composeVisibleInputRows(alloc, source, window);
        defer composed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), composed.rows.items.len);
        try std.testing.expectEqual(case.clears, std.mem.indexOf(u8, composed.rows.items[0].items, "\x1b[K") != null);
    }
}

test "inline completion suffix uses dim style and clips to the current row" {
    const alloc = std.testing.allocator;
    var row: std.ArrayList(u8) = .empty;
    defer row.deinit(alloc);
    try row.appendSlice(alloc, "│ explain $man\x1b[K");
    const used = display_width.visibleWidthIgnoringAnsi(row.items);

    try appendInlineCompletionSuffix(
        alloc,
        &row,
        @intCast(used + 4),
        "aged-menu",
    );

    if (shared_theme.colorEnabled()) try std.testing.expect(std.mem.find(u8, row.items, shared_theme.roleStyle(.muted)) != null);
    try std.testing.expect(std.mem.find(u8, row.items, "aged") != null);
    try std.testing.expect(std.mem.find(u8, row.items, "aged-") == null);
    try std.testing.expectEqual(used + 4, display_width.visibleWidthIgnoringAnsi(row.items));

    var full_row: std.ArrayList(u8) = .empty;
    defer full_row.deinit(alloc);
    try full_row.appendSlice(alloc, "│ x $man");
    const full_width: u16 = @intCast(display_width.visibleWidthIgnoringAnsi(full_row.items));
    try appendInlineCompletionSuffix(
        alloc,
        &full_row,
        full_width,
        "aged-menu",
    );
    try std.testing.expect(std.mem.find(u8, full_row.items, shared_theme.roleStyle(.muted)) == null);
    try std.testing.expect(std.mem.find(u8, full_row.items, "aged") == null);
}

test "clipped composer row marks hidden input above, including a trailing empty row" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { input: []const u8, first_row: usize, cursor_col: u16, text: []const u8 }{
        .{ .input = "first line\nsecond line", .first_row = 1, .cursor_col = 14, .text = "second line" },
        // The trailing empty row still shows the marker rather than a blank row.
        .{ .input = "first line\nsecond line\n", .first_row = 2, .cursor_col = 3, .text = "" },
    };
    for (cases) |case| {
        const source = visual_layout.Source{
            .input = case.input,
            .cursor = case.input.len,
            .terminal_cols = 40,
        };
        const summary = visual_layout.summarize(source, null);
        const window = visual_layout.visibleWindow(summary.cursor.row_index, summary.total_rows, 1);
        var composed = try composeVisibleInputRows(alloc, source, window);
        defer composed.deinit(alloc);

        try std.testing.expectEqual(case.first_row, window.first_row);
        try std.testing.expectEqual(@as(usize, 1), composed.rows.items.len);
        try std.testing.expect(std.mem.find(u8, composed.rows.items[0].items, "│↑") != null);
        try std.testing.expect(std.mem.find(u8, composed.rows.items[0].items, case.text) != null);
        try std.testing.expectEqual(case.cursor_col, visual_layout.terminalColumn(summary.cursor, source.terminal_cols));
        try std.testing.expect(display_width.visibleWidthIgnoringAnsi(composed.rows.items[0].items) <= source.terminal_cols);
    }
}

test "bare background categories show a plain count while only Ctrl+O categories show the shortcut" {
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    var ctx = testRenderContext(&input);
    var buf: [256]u8 = undefined;

    const Background = @TypeOf(ctx.background);
    const cases = [_]struct { background: Background, line: []const u8 }{
        .{ .background = .{ .count = 1, .running = true, .retro = 1 }, .line = "1 background" },
        .{ .background = .{ .count = 2, .running = true, .terminal_sessions = 1, .retro = 1 }, .line = "2 background" },
        .{ .background = .{ .count = 1, .running = true, .plan = 1 }, .line = "1 background" },
        // Ctrl+O lists only its own categories, so the shortcut count leaves the bare ones out.
        .{ .background = .{ .count = 2, .running = true, .review = 1, .retro = 1 }, .line = "1 background  ctrl+o" },
        .{ .background = .{ .count = 2, .running = true, .review = 1, .plan = 1 }, .line = "1 background  ctrl+o" },
    };
    for (cases) |case| {
        ctx.background = case.background;
        try std.testing.expectEqualStrings(case.line, backgroundHintLine(&buf, ctx, "").line);
    }
}

test "hint row ring keeps ring-only frame deltas small at 120x40" {
    const alloc = std.testing.allocator;
    const render_engine = @import("../render_engine.zig");
    const vt_emulator = @import("../../core/terminal/engine.zig");
    const types_metrics = types.Metrics;
    const engine_plan = render_engine.paint_plan;
    const cols: u16 = 120;
    const rows: u16 = 40;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var ctx = testRenderContext(&input);
    ctx.background = .{ .count = 2, .running = true, .terminal_sessions = 1, .root_turns = 1 };
    ctx.background_ring = true;

    const Sink = struct {
        bytes: usize = 0,
        fn write(raw: *anyopaque, metrics: *types_metrics, bytes: []const u8) render_engine.terminal_diff.FrameSinkWriteResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.bytes += bytes.len;
            metrics.ansi_bytes += bytes.len;
            return .complete;
        }
    };
    const plan: engine_plan.PaintPlan = .{
        .layout = .{ .rows = rows, .cols = cols, .content_bottom = rows - 3, .divider_top_row = rows - 2, .input_row = rows - 1, .divider_bottom_row = rows - 1, .hint_row = rows },
        .viewport = .{ .top_row = 2, .bottom_row = rows - 3, .start_line = 0, .partial_skip_rows = 0, .line_count = 1, .last_visible_row = 2 },
        .footer = .{ .top = rows - 2, .top_divider = rows - 2, .banner = rows - 2, .banner_active = false, .input_base = rows - 1, .picker_divider = rows - 1, .picker_start = rows, .bottom_divider = rows - 1, .hint = rows, .total_rows = 3 },
        .activity = .none,
        .preserved_band = .{ .top = 1, .bottom = 1, .owner = .preserved_shell },
        .transcript_band = .{ .top = 2, .bottom = rows - 3, .owner = .transcript },
        .activity_band = engine_plan.FrameBand.empty(.activity),
        .footer_band = .{ .top = rows - 2, .bottom = rows, .owner = .footer },
        .invalidation = engine_plan.FrameInvalidationSet.empty(),
        .footer_clean_allowed = true,
        .synchronized_update = true,
        .cursor_target = .{ .row = rows - 1, .col = 3, .visible = true },
        .bottom_reserved_rows = 0,
        .preserve_scrollback = true,
    };
    var label: std.ArrayList(u8) = .empty;
    defer label.deinit(alloc);
    var row_text_buf: std.ArrayList(u8) = .empty;
    defer row_text_buf.deinit(alloc);

    // Every ring frame is a distinct transition and the loop repeats each
    // period, so three whole periods (including two wraparounds) cover every
    // step a longer virtual-time window repeats.
    const ring = motion.spec.specs.get(.background_ring).kind.loop;
    const steps: usize = 3 * @as(usize, ring.frames);
    for ([_]motion.ColorCapability{ .truecolor, .ansi256 }) |color| {
        var previous = try vt_emulator.Grid.init(alloc, cols, rows);
        defer previous.deinit();
        var scratch: render_engine.terminal_diff.FrameScratch = .{};
        defer scratch.deinit(alloc);
        var sink: Sink = .{};
        var metrics: types_metrics = .{};
        var changed_frames: usize = 0;
        var max_frame: usize = 0;
        var step: usize = 0;
        while (step <= steps) : (step += 1) {
            const now: i64 = @intCast(step * ring.frame_ms);
            ctx.selection = .{ .sample = .{ .now_ms = now, .level = .full, .color = color } };
            var shown: HintRowShown = .{};
            var hint = try composeHintRowShowingRing(alloc, false, ctx, cols, &shown);
            defer hint.deinit(alloc);
            try std.testing.expect(shown.ring);
            var movement = try render_engine.terminal_diff.prepareTerminalMovementWithScratch(alloc, &scratch, &previous, .{}, 0, 0, cols, rows, 0, .none, .none, &.{});
            defer movement.deinit(alloc);
            var surface = try render_engine.frame_surface.FrameSurface.initFromShadowReusing(alloc, plan, movement.post_movement, &scratch.surface_cells);
            defer surface.deinit();
            _ = try surface.writeAnsiBandNoWrap(rows, 1, hint.items, .footer, .same_owner);
            const before = sink.bytes;
            const result = try render_engine.terminal_diff.flushFrame(.{
                .previous = &previous,
                .surface = &surface,
                .repaint_window = engine_plan.FrameRepaintWindow.fromPlan(plan, .{ .include_transcript = false }),
                .synchronized_update = true,
                .scroll_plan = render_engine.frame_scroll_plan.FrameScrollPlan.none(rows, 1),
                .prepared_movement = &movement,
                .sink = .{ .ctx = &sink, .write_frame = Sink.write },
                .metrics = &metrics,
                .scratch = &scratch,
            });
            try std.testing.expect(result.shadow_state.is_committed());
            const frame_bytes = sink.bytes - before;
            // Everything after the ring cell stays identical frame to frame.
            row_text_buf.clearRetainingCapacity();
            try previous.rowTextTrimmed(rows, &row_text_buf);
            const after_ring = row_text_buf.items[std.unicode.utf8ByteSequenceLength(row_text_buf.items[0]) catch 1 ..];
            if (step == 0) {
                label.clearRetainingCapacity();
                try label.appendSlice(alloc, after_ring);
                continue;
            }
            try std.testing.expectEqualStrings(label.items, after_ring);
            max_frame = @max(max_frame, frame_bytes);
            if (frame_bytes > 0) changed_frames += 1;
        }
        // Each step rewrites one cell; a whole-row repaint would exceed this.
        try std.testing.expectEqual(steps, changed_frames);
        try std.testing.expect(max_frame <= 128);
    }
}

/// The row as a terminal shows it, with ANSI style changes removed.
fn testPlainRow(row: []const u8, out: []u8) ![]const u8 {
    const vt_emulator = @import("../../core/terminal/engine.zig");
    var grid = try vt_emulator.Grid.init(std.testing.allocator, 240, 1);
    defer grid.deinit();
    try grid.feed(row);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    try grid.rowTextTrimmed(1, &text);
    @memcpy(out[0..text.items.len], text.items);
    return out[0..text.items.len];
}

test "status row never paints the full-access notice over the status at any width" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var ctx = testRenderContext(&input);
    ctx.model = "openai/gpt-5";
    ctx.permission_mode = .full_access;
    ctx.danger_status = "⚠ permission checks off";
    ctx.danger_status_compact = "⚠ checks off";
    ctx.statusline = .{
        .workspace_label = "~/projects/acme-service/workspace-with-a-long-name",
        .git_branch = "feature/row-1",
        .context_used = 43_000,
        .context_total = 1_000_000,
    };
    for ([_]bool{ false, true }) |background| {
        ctx.background = if (background) .{ .count = 1, .running = true, .root_turns = 1 } else .{};
        var width: u16 = 40;
        while (width <= 200) : (width += 1) {
            var shown: HintRowShown = .{};
            var row = try composeHintRowShowingRing(alloc, false, ctx, width, &shown);
            defer row.deinit(alloc);
            var plain_buf: [512]u8 = undefined;
            const plain = try testPlainRow(row.items, &plain_buf);
            try std.testing.expect(display_width.visibleWidth(plain) <= width);
            // The mode and model stay whole on the left at every width.
            try std.testing.expect(std.mem.find(u8, plain, "full access  gpt-5") != null);
            if (!shown.danger) continue;
            // The notice sits at the right edge, whole, two cells clear of the status.
            const notice: []const u8 = if (std.mem.endsWith(u8, plain, ctx.danger_status)) ctx.danger_status else ctx.danger_status_compact;
            try std.testing.expect(std.mem.endsWith(u8, plain, notice));
            const left = plain[0 .. plain.len - notice.len];
            try std.testing.expect(std.mem.endsWith(u8, left, "  "));
            try std.testing.expectEqual(@as(usize, width), display_width.visibleWidth(plain));
        }
    }
    // At 60 columns the notice used to start over the mode label.
    var shown: HintRowShown = .{};
    var narrow = try composeHintRowShowingRing(alloc, false, ctx, 60, &shown);
    defer narrow.deinit(alloc);
    var plain_buf: [512]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, try testPlainRow(narrow.items, &plain_buf), "1 background  ctrl+o  full access  gpt-5"));
}

/// Gaps between non-space runs of `row`'s visible text, in cells.
fn testGapWidths(row: []const u8, out: []usize) ![]usize {
    var plain_buf: [512]u8 = undefined;
    const plain = try testPlainRow(row, &plain_buf);
    var count: usize = 0;
    var index: usize = 0;
    while (index < plain.len) {
        if (plain[index] != ' ') {
            index += 1;
            continue;
        }
        const start = index;
        while (index < plain.len and plain[index] == ' ') index += 1;
        // Single spaces join a key and its action inside one group.
        if (index - start > 1 and start > 0 and index < plain.len) {
            out[count] = index - start;
            count += 1;
        }
    }
    return out[0..count];
}

test "menu hint rows use one group gap per row, five cells or two when narrow" {
    const alloc = std.testing.allocator;
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        for ([_]u16{ 200, 120, 80, 60, 50, 40, 30 }) |width| {
            var rows = [_]std.ArrayList(u8){
                try composeSlashMenuHintRow(alloc, width, locale),
                try composeHelpMenuHintRow(alloc, width, false, true, locale),
                try composeHelpMenuHintRow(alloc, width, false, false, locale),
                try composeResumeMenuHintRow(alloc, width, false, true, locale),
                try composeSettingsMenuHintRow(alloc, width, locale, false, true, .preview),
                try composeSettingsMenuHintRow(alloc, width, locale, false, true, .open_editor),
                try composeMcpMenuHintRow(alloc, width, false, .{}, locale),
            };
            defer for (&rows) |*row| row.deinit(alloc);
            for (rows) |row| {
                try std.testing.expect(display_width.visibleWidthIgnoringAnsi(row.items) <= width);
                var gaps_buf: [16]usize = undefined;
                const gaps = try testGapWidths(row.items, &gaps_buf);
                for (gaps) |gap| {
                    try std.testing.expect(gap == 5 or gap == 2);
                    try std.testing.expectEqual(gaps[0], gap);
                }
            }
        }
    }
}

test "settings hint offers enter on rows that open an editor" {
    const alloc = std.testing.allocator;
    for ([_]u16{ 120, 60, 40 }) |width| {
        var row = try composeSettingsMenuHintRow(alloc, width, .en, false, true, .open_editor);
        defer row.deinit(alloc);
        try std.testing.expect(std.mem.find(u8, row.items, "enter") != null);
        try std.testing.expect(std.mem.find(u8, row.items, "←→") == null);
    }
    var option_row = try composeSettingsMenuHintRow(alloc, 120, .en, false, true, .change);
    defer option_row.deinit(alloc);
    var plain: [512]u8 = undefined;
    try std.testing.expect(std.mem.find(u8, try testPlainRow(option_row.items, &plain), "←→ change") != null);
}

test "question hint advertises tab only between several questions and keeps answer and cancel" {
    const options = [_]question_prompt.OwnedQuestionOption{ .{ .label = "Thorough" }, .{ .label = "Focused" }, .{ .label = "Other", .is_freeform_slot = true } };
    for ([_]usize{ 1, 3 }) |entry_count| {
        for ([_]usize{ 0, 2 }) |choice| {
            const projection: question_prompt.Projection = .{
                .current_entry = .{ .question = "Depth?", .options = &options, .choice_index = choice, .freeform_buffer = "", .freeform_cursor = 0 },
                .current_index = 0,
                .entry_count = entry_count,
            };
            for ([_]u16{ 120, 60, 40, 26 }) |width| {
                var buf: [512]u8 = undefined;
                var out: std.Io.Writer = .fixed(&buf);
                var row: paper.RowBuilder = .init(&out, width);
                row.color = false;
                try question_ui.writeInteractionHint(&row, projection, .en, true);
                const hint = out.buffered();
                try std.testing.expect(display_width.visibleWidth(hint) <= width);
                try std.testing.expect(std.mem.find(u8, hint, "enter ") != null);
                try std.testing.expect(std.mem.find(u8, hint, "esc ") != null);
                if (entry_count == 1) try std.testing.expect(std.mem.find(u8, hint, "tab ") == null);
            }
            var wide_buf: [512]u8 = undefined;
            var out: std.Io.Writer = .fixed(&wide_buf);
            var row: paper.RowBuilder = .init(&out, 120);
            row.color = false;
            try question_ui.writeInteractionHint(&row, projection, .en, true);
            try std.testing.expectEqual(entry_count > 1, std.mem.find(u8, out.buffered(), "tab ") != null);
        }
    }
}
