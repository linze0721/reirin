const i18n = @import("../../core/i18n/i18n.zig");
const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const list_window = @import("../../core/shared/list_window.zig");
const question_state = @import("../../core/agent/question_prompt.zig");
const telemetry = @import("../../core/telemetry/telemetry.zig");
const permission_request = @import("../../core/permissions/permission_request.zig");
const approval_prompt = @import("../../core/permissions/approval_prompt.zig");
const file_index = @import("../../core/workspace/file_index.zig");
const types = @import("../../core/shared/types.zig");
const menu_models = @import("../../core/output/menu_models.zig");
const visual_layout = @import("../input/visual_layout.zig");
const transcript_viewer_presentation = @import("transcript_viewer_presentation.zig");
const ui_render = @import("../render.zig");
const render_engine = @import("../render_engine.zig");
const transcript_runtime = @import("../transcript/runtime.zig");
const footer_viewport = @import("viewport.zig");
const approval_ui = @import("approval_ui.zig");
const compact_command_menu_presentation = @import("compact_command_menu_presentation.zig");
const input_presentation = @import("input_presentation.zig");
const picker_presentation = @import("picker_presentation.zig");
const model_menu_presentation = @import("model_menu_presentation.zig");
const skills_menu_presentation = @import("skills_menu_presentation.zig");
const help_menu_presentation = @import("help_menu_presentation.zig");
const settings_menu_presentation = @import("settings_menu_presentation.zig");
const mcp_menu_presentation = @import("mcp_menu_presentation.zig");
const resume_menu_presentation = @import("resume_menu_presentation.zig");
const session_tree_presentation = @import("session_tree_presentation.zig");
const question_ui = @import("question_ui.zig");
const render_input = @import("render_input.zig");
const row_text = @import("row_text.zig");
const selection_motion = @import("selection_motion.zig");
const paper = @import("paper.zig");
const shimmer_runtime = @import("../transcript/shimmer_runtime.zig");

const Allocator = std.mem.Allocator;
const engine_paint_plan = render_engine.paint_plan;
const viewport_selection = render_engine.viewport_selection;
const Layout = types.Layout;
const PaintPlan = engine_paint_plan.PaintPlan;
const ViewportSelection = viewport_selection.ViewportSelection;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const ApprovalProjection = approval_prompt.Projection;

pub const FooterTranscriptState = struct {
    selection: ViewportSelection,
};

pub const FooterPlannerInput = struct {
    ctx: render_input.RenderContext,
    input_visible: bool = true,
    composer_top_chrome_rows: u16 = 1,
    picker_rows: u16,
    approval: ?ApprovalProjection = null,
    input_summary: visual_layout.Summary = .{
        .total_rows = 1,
        .cursor = .{ .raw_offset = 0, .row_index = 0, .content_column = 0 },
        .anchor = null,
    },
    input_window: visual_layout.VisibleWindow = .{ .first_row = 0, .row_count = 1 },
    show_picker: bool = false,
    picker_kind: input_presentation.PickerKind = .model_stage,
    picker_items: []const []const u8 = &.{},
    picker_annotations: []const []const u8 = &.{},
    file_picker_items: []const file_index.SearchResult = &.{},
    picker_selection_index: usize = 0,
    picker_window_start: usize = 0,
    picker_loading: bool = false,
    picker_failed: bool = false,
    slash_menu_layout: ?picker_presentation.SlashMenuLayout = null,
    prepared_slash_menu: ?*const picker_presentation.PreparedSlashMenu = null,
    picker_start_col: u16 = 1,
};

pub noinline fn composerTopChromeRows() u16 {
    return 1;
}

pub fn appendFooterFrameInvalidation(
    invalidation: *engine_paint_plan.FrameInvalidationSet,
    range: engine_paint_plan.FrameInvalidationRange,
) void {
    if (invalidation.appendOrCollapse(range)) |collapsed| {
        telemetry.log(
            .debug,
            "frame_plan",
            .{},
            "footer_plan_invalidation_collapse incoming_reason={s} collapsed_reason={s} top={d} bottom={d}",
            .{ @tagName(range.reason), @tagName(collapsed.reason), collapsed.top, collapsed.bottom },
        );
    }
}

pub fn currentViewportSelection(shell: *const TranscriptRuntime) ViewportSelection {
    if (shell.last_viewport_selection) |selection| return clampViewportSelectionToLayout(selection, shell.layout);
    const top_row = @max(if (shell.viewport_top_row < 1) 1 else shell.viewport_top_row, shell.owned_top_row);
    return clampViewportSelectionToLayout(.{
        .top_row = top_row,
        .bottom_row = shell.layout.content_bottom,
        .start_line = shell.last_visible_transcript_start_line,
        .partial_skip_rows = shell.last_visible_transcript_partial_skip_rows,
        .line_count = 0,
        .last_visible_row = shell.last_visible_transcript_last_row,
        .last_visible_row_blank = shell.last_visible_transcript_last_row_blank,
        .tail_kind = shell.last_visible_transcript_tail_kind,
        .replaceable_start_row = shell.replaceable_row,
        .split_active = shell.last_visible_transcript_split_active,
        .split_prefix_lines = shell.last_visible_transcript_split_prefix_lines,
        .split_suffix_start_line = shell.last_visible_transcript_split_suffix_start_line,
    }, shell.layout);
}

fn clampViewportSelectionToLayout(selection: ViewportSelection, layout: Layout) ViewportSelection {
    if (layout.rows == 0 or layout.content_bottom == 0) return selection;

    const max_row = @min(layout.content_bottom, layout.rows);
    var clamped = selection;
    if (clamped.top_row == 0) clamped.top_row = 1;
    if (clamped.top_row > max_row) clamped.top_row = max_row;
    if (clamped.bottom_row < clamped.top_row) clamped.bottom_row = clamped.top_row;
    if (clamped.bottom_row > max_row) clamped.bottom_row = max_row;
    if (clamped.last_visible_row > max_row) clamped.last_visible_row = max_row;
    if (clamped.last_visible_row != 0 and clamped.last_visible_row < clamped.top_row) clamped.last_visible_row = clamped.top_row;
    if (clamped.replaceable_start_row > max_row) clamped.replaceable_start_row = max_row;
    return clamped;
}

const InputCursorPlacement = struct {
    row: u16,
    col: u16,
};

fn pushBannerRows(
    alloc: Allocator,
    frame: *footer_viewport.ComposedFooterFrame,
    plan: PaintPlan,
    ctx: render_input.RenderContext,
    width: u16,
) !void {
    const pending_count = ctx.steering_messages.len + ctx.follow_up_messages.len;
    if ((pending_count == 0 and ctx.progress_panel_rows.len == 0) or
        !plan.footer.banner_active or
        plan.footer.banner_rows == 0) return;

    const gap_rows: u16 = @intFromBool(plan.footer.banner_rows > 1);
    const banner_row_budget = plan.footer.banner_rows -| gap_rows;
    var painted: u16 = 0;
    for (ctx.progress_panel_rows) |line| {
        if (painted >= banner_row_budget) break;
        var row = try row_text.cloneClipped(alloc, line, width);
        try pushFooterBandRow(alloc, frame, plan, plan.footer.banner +| painted, &row);
        painted +|= 1;
    }
    // One blank row keeps the queue apart from live rows above it, unless the
    // clamped budget needs that row for a queue header.
    if (painted > 0 and pending_count > 0 and
        banner_row_budget -| painted > render_input.pending_panel_gap_rows)
    {
        var panel_gap: std.ArrayList(u8) = .empty;
        try pushFooterBandRow(alloc, frame, plan, plan.footer.banner +| painted, &panel_gap);
        painted +|= render_input.pending_panel_gap_rows;
    }

    // Clamped budgets keep every nonempty queue's header (its count), then the
    // newest messages nearest the composer; the oldest visible one re-wraps.
    const GroupPlan = struct {
        header: bool = false,
        visible_start: usize = 0,
        oldest_row_limit: u16 = 0,
    };
    var plans: [render_input.pending_groups.len]GroupPlan = undefined;
    var remaining_rows = banner_row_budget -| painted;
    for (render_input.pending_groups, &plans) |group, *group_plan| {
        const messages = render_input.pendingMessages(ctx, group);
        group_plan.* = .{ .visible_start = messages.len };
        if (messages.len > 0 and remaining_rows > 0) {
            group_plan.header = true;
            remaining_rows -= render_input.pending_group_header_rows;
        }
    }
    var group_index = render_input.pending_groups.len;
    while (group_index > 0 and remaining_rows > 0) {
        group_index -= 1;
        const group = render_input.pending_groups[group_index];
        const group_plan = &plans[group_index];
        while (group_plan.visible_start > 0 and remaining_rows > 0) {
            const candidate = group_plan.visible_start - 1;
            const candidate_rows = render_input.pending_message_layout_at(ctx, group, candidate, width).row_count;
            group_plan.visible_start = candidate;
            group_plan.oldest_row_limit = @min(candidate_rows, remaining_rows);
            remaining_rows -= group_plan.oldest_row_limit;
        }
    }

    for (render_input.pending_groups, plans) |group, group_plan| {
        if (!group_plan.header or painted >= banner_row_budget) continue;
        const messages = render_input.pendingMessages(ctx, group);
        var header = try input_presentation.composePendingGroupHeader(alloc, group, messages.len, width, ctx.locale);
        try pushFooterBandRow(alloc, frame, plan, plan.footer.banner +| painted, &header);
        painted +|= 1;
        for (group_plan.visible_start..messages.len) |index| {
            if (painted >= banner_row_budget) break;
            var layout = render_input.pending_message_layout_at(ctx, group, index, width);
            // A full-height layout is final; only a clipped oldest message re-wraps.
            if (index == group_plan.visible_start and group_plan.oldest_row_limit < layout.row_count) {
                layout = render_input.pending_message_layout(
                    messages[index],
                    index + 1,
                    width,
                    group_plan.oldest_row_limit,
                );
            }
            var rows = try input_presentation.composePendingMessageRows(alloc, layout, width);
            defer rows.deinit(alloc);
            for (rows.rows.items) |*row| {
                if (painted >= banner_row_budget) break;
                try pushFooterBandRow(
                    alloc,
                    frame,
                    plan,
                    plan.footer.banner +| painted,
                    row,
                );
                painted +|= 1;
            }
        }
    }

    if (painted < plan.footer.banner_rows) {
        var gap: std.ArrayList(u8) = .empty;
        try pushFooterBandRow(
            alloc,
            frame,
            plan,
            plan.footer.banner +| painted,
            &gap,
        );
    }
}

pub fn composeFooterFrame(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    input: FooterPlannerInput,
    plan: PaintPlan,
) !footer_viewport.ComposedFooterFrame {
    const rows = plan.footer;
    const ctx = input.ctx;
    const approval_active = input.approval != null;
    const question_projection = if (!approval_active) ctx.question else null;
    const question_active = question_projection != null;
    const compact_command_menu = if (!approval_active and !question_active)
        render_input.activeCompactCommandMenu(ctx)
    else
        null;
    const compact_command_active = compact_command_menu != null;

    if (approval_active) {
        if (input.approval.?.request.file) |file_request| {
            return composeFileApprovalFooterFrame(alloc, shell, input, plan, file_request);
        }
    }

    if (ctx.transcript_depth.active()) {
        return composeTranscriptViewerFooterFrame(alloc, shell, input, plan);
    }

    var frame = footer_viewport.ComposedFooterFrame{};
    errdefer frame.deinit(alloc);

    try pushBannerRows(alloc, &frame, plan, ctx, shell.layout.cols);

    const needs_top_divider = !input.input_visible or input.composer_top_chrome_rows > 0;
    if (needs_top_divider) {
        var top_divider_row = try (paper.QuietRule{ .width = shell.layout.cols }).compose(alloc);
        try pushFooterBandRow(alloc, &frame, plan, rows.top_divider, &top_divider_row);
    }

    const base_row = rows.input_base;
    var cursor_row: u16 = base_row;
    var cursor_col: u16 = 1;

    if (input.input_visible) {
        const standalone_selection: ?visual_layout.RawRange = if (ctx.input.edit_state.selectionRange()) |selection| .{
            .start = selection.start,
            .end = selection.end,
        } else null;
        const cursor = try composeAndPushVisibleInputRows(alloc, &frame, plan, base_row, input.input_summary, input.input_window, .{
            .locale = ctx.locale,
            .input = ctx.input.edit_state.input.items,
            .cursor = ctx.input.edit_state.cursor,
            .terminal_cols = shell.layout.cols,
            .images = ctx.pending_images,
            .pasted_blocks = ctx.input.entities.pasted_blocks.items,
            .image_tokens = ctx.input.entities.image_tokens.items,
            .skill_tokens = ctx.input.entities.skill_tokens.items,
            .selection = standalone_selection,
        }, ctx.inline_completion_suffix);
        cursor_row = cursor.row;
        cursor_col = cursor.col;
    }

    if (approval_active or question_active or compact_command_active or input.show_picker) {
        if (input.input_visible) {
            var picker_divider = try (paper.QuietRule{ .width = shell.layout.cols }).compose(alloc);
            try pushFooterBandRow(alloc, &frame, plan, rows.picker_divider, &picker_divider);
        }

        const panel_reveal = ctx.selection.panelReveal();
        const spinner_glyph: ?[]const u8 = if (ctx.picker_spinner_allowed and ctx.selection.sample.runs(.spinner))
            shimmer_runtime.spinnerFrame(ctx.selection.sample)
        else
            null;
        if (approval_active) {
            var panel = try approval_ui.ApprovalPanel.init(alloc, input.approval.?.request, shell.layout.cols, input.ctx.locale);
            defer panel.deinit(alloc);
            const tint = selectionTint(&frame, ctx, .approval);
            var approval_row_index: u16 = 0;
            while (approval_row_index < input.picker_rows) : (approval_row_index += 1) {
                var approval_row = try panel.compose(alloc, input.approval.?, approval_row_index, tint);
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + approval_row_index, &approval_row);
            }
        } else if (question_projection) |projection| {
            try pushQuestionPanelRows(alloc, &frame, plan, rows.picker_start, input.picker_rows, projection, shell.layout.cols, ctx.locale, selectionTint(&frame, ctx, .question));
        } else if (compact_command_menu) |raw_menu| {
            var menu = raw_menu;
            frame.panel_reveal_shown = true;
            switch (menu) {
                .usage => |*usage| {
                    usage.panel_reveal = panel_reveal;
                    usage.loading_spinner = spinner_glyph;
                    usage.bar_fill_permille = ctx.selection.usageBarPermille();
                    if (usage.snapshot != null) {
                        frame.usage_bar_shown = true;
                    } else if (usage.refresh_error == null and spinner_glyph != null) {
                        frame.picker_spinner_shown = true;
                    }
                },
                .workspace => |*workspace| {
                    workspace.panel_reveal = panel_reveal;
                },
            }
            const tint: selection_motion.Tint = switch (menu) {
                .usage => |usage| if (compact_command_menu_presentation.usageVisibleModelItems(usage, input.picker_rows, shell.layout.cols, ctx.locale) > 0)
                    selectionTint(&frame, ctx, .usage)
                else
                    .{},
                .workspace => selectionTint(&frame, ctx, .workspace),
            };
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try compact_command_menu_presentation.composeCompactCommandMenuRow(
                    alloc,
                    menu,
                    menu_row_index,
                    input.picker_rows,
                    shell.layout.cols,
                    input.ctx.locale,
                    tint,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .settings and ctx.settings_menu.active) {
            var settings = ctx.settings_menu;
            settings.selection_tint = selectionTint(&frame, ctx, .settings);
            settings.panel_reveal = panel_reveal;
            frame.panel_reveal_shown = true;
            if (settings.models.active) {
                settings.models.selection_tint = selectionTint(&frame, ctx, .models);
                settings.models.panel_reveal = panel_reveal;
                settings.models.loading_spinner = spinner_glyph;
                if ((settings.models.load_state == .loading or settings.models.loading) and spinner_glyph != null) {
                    frame.picker_spinner_shown = true;
                }
                settings.models.current_model = if (settings.models.default_row) |setting| switch (setting) {
                    .review_model => settings.snapshot.review_model orelse "",
                    .code_llm_model => settings.snapshot.code_llm_model orelse "",
                } else ctx.model;
            }
            const settings_rows = settings_menu_presentation.MenuRows.init(settings, shell.layout.cols, input.picker_rows);
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try settings_rows.compose(alloc, menu_row_index);
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .mcp and ctx.mcp_menu.state.active) {
            var mcp = ctx.mcp_menu;
            mcp.selection_tint = selectionTint(&frame, ctx, .mcp);
            mcp.panel_reveal = panel_reveal;
            mcp.loading_spinner = spinner_glyph;
            frame.panel_reveal_shown = true;
            if (mcp.state.load_state == .loading and mcp.state.section != .servers and spinner_glyph != null) {
                frame.picker_spinner_shown = true;
            }
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try mcp_menu_presentation.composeMcpMenuRow(
                    alloc,
                    mcp,
                    menu_row_index,
                    shell.layout.cols,
                    input.picker_rows,
                    input.ctx.locale,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .help and ctx.help_menu.active) {
            var help = ctx.help_menu;
            help.selection_tint = selectionTint(&frame, ctx, .help);
            help.panel_reveal = panel_reveal;
            frame.panel_reveal_shown = true;
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try help_menu_presentation.composeHelpMenuRow(
                    alloc,
                    help,
                    menu_row_index,
                    shell.layout.cols,
                    input.picker_rows,
                    input.ctx.locale,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .session_navigation and ctx.session_navigation != null) {
            const tree = ctx.session_navigation.?;
            const tint: selection_motion.Tint = if (tree.phase == .browse and tree.count() > 0) selectionTint(&frame, ctx, .session_tree) else .{};
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try session_tree_presentation.compose_tree_row(
                    alloc,
                    tree,
                    menu_row_index,
                    shell.layout.cols,
                    input.picker_rows,
                    input.ctx.locale,
                    tint,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .sessions and ctx.session_menu.active) {
            var sessions = ctx.session_menu;
            sessions.selection_tint = selectionTint(&frame, ctx, .sessions);
            sessions.panel_reveal = panel_reveal;
            sessions.loading_spinner = spinner_glyph;
            frame.panel_reveal_shown = true;
            if ((sessions.load_state == .loading or sessions.loading_more) and spinner_glyph != null) {
                frame.picker_spinner_shown = true;
            }
            const prepared = resume_menu_presentation.prepareSessionMenu(sessions, input.picker_rows, input.ctx.locale);
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try resume_menu_presentation.composePreparedSessionMenuRow(
                    alloc,
                    &prepared,
                    menu_row_index,
                    shell.layout.cols,
                    input.picker_rows,
                    input.ctx.locale,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .models and ctx.model_menu.active) {
            var models = ctx.model_menu;
            models.selection_tint = selectionTint(&frame, ctx, .models);
            models.panel_reveal = panel_reveal;
            models.loading_spinner = spinner_glyph;
            frame.panel_reveal_shown = true;
            if ((models.load_state == .loading or models.loading) and spinner_glyph != null) {
                frame.picker_spinner_shown = true;
            }
            models.current_model = ctx.model;
            const prepared = model_menu_presentation.prepareModelMenu(models, shell.layout.cols, input.picker_rows);
            var menu_row_index: u16 = 0;
            while (menu_row_index < input.picker_rows) : (menu_row_index += 1) {
                var menu_row = try model_menu_presentation.composePreparedModelMenuRow(
                    alloc,
                    &prepared,
                    menu_row_index,
                    shell.layout.cols,
                    input.picker_rows,
                    input.ctx.locale,
                );
                try pushFooterBandRow(alloc, &frame, plan, rows.picker_start + menu_row_index, &menu_row);
            }
        } else if (input.picker_kind == .skills and ctx.skills_menu.active) {
            var skills = ctx.skills_menu;
            skills.selection_tint = selectionTint(&frame, ctx, .skills);
            skills.panel_reveal = panel_reveal;
            frame.panel_reveal_shown = true;
            const prepared = skills_menu_presentation.prepareInlineSkillsMenu(
                skills,
                input.picker_rows,
                input.ctx.locale,
            );
            var menu_row_index: u16 = 0;
            while (menu_row_index < prepared.rowCount()) : (menu_row_index += 1) {
                var menu_row = try skills_menu_presentation.composeSkillsMenuRow(
                    alloc,
                    prepared,
                    menu_row_index,
                    shell.layout.cols,
                    input.ctx.locale,
                );
                try pushFooterBandRow(
                    alloc,
                    &frame,
                    plan,
                    rows.picker_start + menu_row_index,
                    &menu_row,
                );
            }
        } else if (input.picker_kind == .slash) {
            const slash_prefix = input_presentation.slashInputPrefix(ctx.slash_registry, ctx.input.edit_state.input.items);
            const count = if (input.prepared_slash_menu) |prepared|
                prepared.resultCount()
            else
                picker_presentation.mixedSlashCompletionCount(ctx.slash_registry, slash_prefix, ctx.skills_menu.items);
            if (count > 0) {
                if (input.slash_menu_layout) |layout| {
                    const tint = selectionTint(&frame, ctx, .slash);
                    var row = rows.picker_start;
                    if (layout.show_header) {
                        var header = try picker_presentation.composeSlashMenuHeaderRow(alloc, slash_prefix, layout, shell.layout.cols, input.ctx.locale);
                        try pushFooterBandRow(alloc, &frame, plan, row, &header);
                        row += 1;

                        var gap: std.ArrayList(u8) = .empty;
                        try pushFooterBandRow(alloc, &frame, plan, row, &gap);
                        row += 1;
                    }

                    const column_widths = if (input.prepared_slash_menu) |prepared|
                        picker_presentation.preparedSlashMenuColumnWidths(
                            prepared,
                            layout.window,
                            input.ctx.locale,
                        )
                    else
                        picker_presentation.mixedSlashMenuColumnWidths(
                            ctx.slash_registry,
                            slash_prefix,
                            ctx.skills_menu.items,
                            layout.window,
                            input.ctx.locale,
                        );
                    const scroll = if (layout.show_header) null else picker_presentation.menuPosition(layout.window.start, layout.window.end - layout.window.start, count);
                    var match_idx = layout.window.start;
                    while (match_idx < layout.window.end) : (match_idx += 1) {
                        const position = if (match_idx + 1 == layout.window.end) scroll else null;
                        var slash_row = if (input.prepared_slash_menu) |prepared|
                            try picker_presentation.composePreparedSlashMenuOptionRow(
                                alloc,
                                prepared,
                                match_idx,
                                match_idx == layout.selected,
                                tint,
                                column_widths,
                                shell.layout.cols,
                                input.ctx.locale,
                                position,
                            )
                        else
                            try picker_presentation.composeSlashMenuOptionRow(
                                alloc,
                                ctx.slash_registry,
                                slash_prefix,
                                ctx.skills_menu.items,
                                match_idx,
                                match_idx == layout.selected,
                                tint,
                                column_widths,
                                shell.layout.cols,
                                input.ctx.locale,
                                position,
                            );
                        try pushFooterBandRow(alloc, &frame, plan, row, &slash_row);
                        row += 1;
                    }
                } else {
                    const selected = input.picker_selection_index % count;
                    const tint = selectionTint(&frame, ctx, .slash);
                    const window_start = list_window.updateEdgeStart(input.picker_window_start, count, selected, input.picker_rows);
                    const window = list_window.edgeFromStart(count, window_start, input.picker_rows);
                    const position = picker_presentation.menuPosition(window.start, window.end - window.start, count);
                    const command_width = picker_presentation.mixedSlashCompletionCommandColumnWidth(ctx.slash_registry, slash_prefix, ctx.skills_menu.items, window);
                    var row = rows.picker_start;
                    var match_idx = window.start;
                    while (match_idx < window.end) : (match_idx += 1) {
                        var slash_row = try picker_presentation.composeMixedSlashCompletionOptionRow(alloc, ctx.slash_registry, slash_prefix, ctx.skills_menu.items, match_idx, match_idx == selected, tint, input.picker_start_col, command_width, shell.layout.cols, input.ctx.locale, if (match_idx + 1 == window.end) position else null);
                        try pushFooterBandRow(alloc, &frame, plan, row, &slash_row);
                        row += 1;
                    }
                }
            }
        } else if (input.picker_kind == .file and input.file_picker_items.len > 0) {
            const selected = input.picker_selection_index % input.file_picker_items.len;
            const tint: selection_motion.Tint = if (ctx.file_completion_has_selection) selectionTint(&frame, ctx, .file) else .{};
            var row = rows.picker_start;
            const status_rows: u16 = @intFromBool(ctx.file_completion_status != null and input.picker_rows > 1);
            if (status_rows > 0) {
                const status = ctx.file_completion_status.?;
                var status_row = try picker_presentation.composeAnchoredCallout(alloc, input.picker_start_col, .{ .text = status, .tone = .info }, shell.layout.cols);
                try pushFooterBandRow(alloc, &frame, plan, row, &status_row);
                row += 1;
            }
            const visible_rows = input.picker_rows -| status_rows;
            const window_start = list_window.updateEdgeStart(input.picker_window_start, input.file_picker_items.len, selected, visible_rows);
            const window = list_window.edgeFromStart(input.file_picker_items.len, window_start, visible_rows);
            const position = picker_presentation.menuPosition(window.start, window.end - window.start, input.file_picker_items.len);
            for (input.file_picker_items[window.start..window.end], window.start..) |item, i| {
                var picker_row = try picker_presentation.composeFilePickerOptionRow(alloc, input.picker_start_col, item, ctx.file_completion_has_selection and i == selected, tint, shell.layout.cols, .{
                    .index = i,
                    .scroll = if (i + 1 == window.end) position else null,
                });
                try pushFooterBandRow(alloc, &frame, plan, row, &picker_row);
                row += 1;
            }
        } else if (input.picker_items.len > 0) {
            const selected = input.picker_selection_index % input.picker_items.len;
            const tint: selection_motion.Tint = if (pickerList(input.picker_kind)) |list| selectionTint(&frame, ctx, list) else .{};
            const window_start = list_window.updateEdgeStart(input.picker_window_start, input.picker_items.len, selected, input.picker_rows);
            const window = list_window.edgeFromStart(input.picker_items.len, window_start, input.picker_rows);
            var row = rows.picker_start;
            for (input.picker_items[window.start..window.end], window.start..) |item, i| {
                const annotation = if (i < input.picker_annotations.len) input.picker_annotations[i] else "";
                var picker_row = try picker_presentation.composePickerOptionRowAnnotated(alloc, input.picker_start_col, item, annotation, i == selected, tint, shell.layout.cols, .{ .index = i });
                try pushFooterBandRow(alloc, &frame, plan, row, &picker_row);
                row += 1;
            }
        } else {
            var status_row = if (input.picker_kind == .file and ctx.file_completion_status != null)
                try picker_presentation.composeAnchoredCallout(alloc, input.picker_start_col, .{ .text = ctx.file_completion_status.?, .tone = if (input.picker_failed) .err else .info }, shell.layout.cols)
            else
                try picker_presentation.composePickerStatusRow(alloc, input.picker_kind, ctx.model_picker_stage, input.picker_loading, input.picker_failed, input.picker_start_col, shell.layout.cols, input.ctx.locale);
            try pushFooterBandRow(alloc, &frame, plan, rows.picker_start, &status_row);
        }
    }

    // The bottom boundary already has its own reserved row. Reuse it for
    // the composer and decision sheet without changing cursor geometry.
    var bottom_row = try (paper.QuietRule{ .width = shell.layout.cols }).compose(alloc);
    try pushFooterBandRow(alloc, &frame, plan, rows.bottom_divider, &bottom_row);

    var hint_shown: input_presentation.HintRowShown = .{};
    var hint_row = if (approval_active)
        try approval_ui.composeInlineApprovalHintRow(
            alloc,
            input.approval.?,
            shell.layout.cols,
            input.ctx.locale,
        )
    else if (compact_command_menu) |menu|
        try input_presentation.composeCompactCommandMenuHintRow(alloc, shell.layout.cols, menu, input.ctx.locale)
    else if (input.show_picker and input.picker_kind == .skills)
        try input_presentation.composeSkillsMenuHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending, ctx.skills_menu.itemCount() > 0, input.ctx.locale)
    else if (input.show_picker and input.picker_kind == .settings)
        try input_presentation.composeSettingsMenuHintRow(
            alloc,
            shell.layout.cols,
            ctx.locale,
            ctx.ctrl_c_pending,
            settingsMenuSelectable(ctx.settings_menu),
            settingsRowAction(ctx.settings_menu),
        )
    else if (input.show_picker and input.picker_kind == .mcp)
        try input_presentation.composeMcpMenuHintRow(
            alloc,
            shell.layout.cols,
            ctx.ctrl_c_pending,
            ctx.mcp_menu,
            input.ctx.locale,
        )
    else if (input.show_picker and input.picker_kind == .help)
        try input_presentation.composeHelpMenuHintRow(alloc, shell.layout.cols, ctx.ctrl_c_pending, ctx.help_menu.filteredItemCount() > 0, input.ctx.locale)
    else if (input.show_picker and input.picker_kind == .session_navigation)
        try input_presentation.composeSessionNavigationHintRow(alloc, shell.layout.cols, ctx.session_navigation.?, input.ctx.locale)
    else if (input.show_picker and input.picker_kind == .sessions)
        try input_presentation.composeResumeMenuHintRow(
            alloc,
            shell.layout.cols,
            ctx.ctrl_c_pending,
            ctx.session_menu.load_state == .ready and ctx.session_menu.navigationItemCount() > 0,
            input.ctx.locale,
        )
    else if (input.show_picker and input.picker_kind == .models)
        try input_presentation.composeModelsMenuHintRow(
            alloc,
            shell.layout.cols,
            ctx.ctrl_c_pending,
            modelMenuSelectable(ctx.model_menu),
            ctx.model_menu.load_state == .ready and menu_models.tabsVisible(ctx.model_menu.tabs),
            input.ctx.locale,
        )
    else if (input.show_picker and input.picker_kind == .slash and input.slash_menu_layout != null)
        try input_presentation.composeSlashMenuHintRow(alloc, shell.layout.cols, input.ctx.locale)
    else
        try input_presentation.composeHintRowShowingRing(
            alloc,
            approval_active,
            ctx,
            shell.layout.cols,
            &hint_shown,
        );
    frame.background_ring_shown = hint_shown.ring;
    frame.danger_status_visible = hint_shown.danger;
    try pushFooterBandRow(alloc, &frame, plan, rows.hint, &hint_row);

    frame.cursor = .{ .row = cursor_row, .col = cursor_col };
    if (!input.input_visible) frame.cursor_visible = false;
    if (approval_active or question_active) {
        const caret_visible = for (frame.rows.items) |row| {
            if (std.mem.find(u8, row.text.items, "❯") != null) break true;
        } else false;
        if (!caret_visible) {
            frame.selection_shown.remove(.approval);
            frame.selection_shown.remove(.question);
        }
    }
    return frame;
}

/// The Default row stays choosable while the catalog loads or fails; catalog
/// rows only once it is ready.
fn modelMenuSelectable(models: render_input.ModelMenuProjection) bool {
    return models.defaultRowVisible() or
        (models.load_state == .ready and models.filteredItemCount() > 0);
}

/// Settings rows, or the nested model picker's rows while it is open.
fn settingsMenuSelectable(settings: render_input.SettingsMenuProjection) bool {
    if (settings.models.active) return modelMenuSelectable(settings.models);
    return settings.filteredItemCount() > 0;
}

fn settingsRowAction(settings: render_input.SettingsMenuProjection) input_presentation.SettingsRowAction {
    // The nested model picker's rows choose with Enter like other options.
    if (settings.models.active) return .change;
    const item = settings.selectedItem() orelse return .change;
    if (settings_menu_presentation.opensEditor(item.id)) return .open_editor;
    return if (settings.selectedHasDescribedOptions()) .preview else .change;
}

/// The Ctrl+O viewer owns one bottom row: its key hints. The composer, its
/// rail and the status line stay hidden while the viewer is open; the
/// pinned header is painted at the top of the transcript band.
fn composeTranscriptViewerFooterFrame(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    input: FooterPlannerInput,
    plan: PaintPlan,
) !footer_viewport.ComposedFooterFrame {
    var frame = footer_viewport.ComposedFooterFrame{};
    errdefer frame.deinit(alloc);
    var hint_row = try transcript_viewer_presentation.composeHintRow(
        alloc,
        input.ctx.transcript_viewer,
        shell.layout.cols,
        input.ctx.locale,
    );
    try pushFooterBandRow(alloc, &frame, plan, plan.footer.hint, &hint_row);
    frame.cursor = .{ .row = plan.footer.hint, .col = 1 };
    frame.cursor_visible = false;
    return frame;
}

fn composeAndPushVisibleInputRows(
    alloc: Allocator,
    frame: *footer_viewport.ComposedFooterFrame,
    plan: PaintPlan,
    base_row: u16,
    summary: visual_layout.Summary,
    window: visual_layout.VisibleWindow,
    source: visual_layout.Source,
    inline_completion_suffix: []const u8,
) !InputCursorPlacement {
    const visible_count_u16: u16 = @intCast(@min(window.row_count, std.math.maxInt(u16)));
    var placement = InputCursorPlacement{ .row = base_row, .col = visual_layout.terminalColumn(summary.cursor, source.terminal_cols) };
    if (summary.cursor.row_index >= window.first_row and summary.cursor.row_index < window.first_row + window.row_count) {
        const cursor_index: u16 = @intCast(summary.cursor.row_index - window.first_row);
        placement.row = base_row - (visible_count_u16 - 1 - cursor_index);
    }

    var rows = try input_presentation.composeVisibleInputRows(alloc, source, window);
    defer rows.deinit(alloc);
    if (inline_completion_suffix.len > 0 and
        summary.cursor.row_index >= window.first_row and
        summary.cursor.row_index < window.first_row + window.row_count)
    {
        const cursor_index = summary.cursor.row_index - window.first_row;
        try input_presentation.appendInlineCompletionSuffix(
            alloc,
            &rows.rows.items[cursor_index],
            source.terminal_cols,
            inline_completion_suffix,
        );
    }

    var line_idx: u16 = 0;
    for (rows.rows.items) |*input_row| {
        const row = base_row - (visible_count_u16 - 1 - line_idx);
        try pushFooterBandRow(alloc, frame, plan, row, input_row);
        line_idx += 1;
    }
    return placement;
}

fn pushFooterBandRow(
    alloc: Allocator,
    frame: *footer_viewport.ComposedFooterFrame,
    plan: PaintPlan,
    row: u16,
    text: *std.ArrayList(u8),
) !void {
    if (!plan.footer_band.isEmpty() and !plan.footer_band.containsRow(row)) {
        text.deinit(alloc);
        text.* = .empty;
        return;
    }
    try frame.pushComposedRow(alloc, row, text);
}

fn composeFileApprovalFooterFrame(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    input: FooterPlannerInput,
    plan: PaintPlan,
    request: permission_request.FileApprovalRequest,
) !footer_viewport.ComposedFooterFrame {
    var frame = footer_viewport.ComposedFooterFrame{};
    errdefer frame.deinit(alloc);
    const tint = selectionTint(&frame, input.ctx, .approval);

    try pushBannerRows(alloc, &frame, plan, input.ctx, shell.layout.cols);

    const profile_top = plan.footer.top_divider;
    const allocated_rows = plan.footer.hint - profile_top + 1;
    const projection = approval_ui.projectFileApproval(request, input.approval.?.choice_index, shell.layout.cols, allocated_rows, input.ctx.locale);
    for (projection.slice(), 0..) |kind, row_index| {
        var row = try approval_ui.composeFileApprovalRow(
            alloc,
            request,
            &projection,
            input.approval.?.choice_index,
            input.approval,
            shell.layout.cols,
            kind,
            input.ctx.locale,
            tint,
        );
        try pushFooterBandRow(alloc, &frame, plan, profile_top + @as(u16, @intCast(row_index)), &row);
    }

    frame.cursor = .{ .row = plan.footer.hint, .col = 1 };
    frame.cursor_visible = false;
    return frame;
}

fn pushQuestionPanelRows(
    alloc: Allocator,
    frame: *footer_viewport.ComposedFooterFrame,
    plan: PaintPlan,
    start_row: u16,
    row_count: u16,
    projection: question_state.Projection,
    width: u16,
    locale: i18n.Locale,
    tint: selection_motion.Tint,
) !void {
    const text = try question_ui.composeQuestionPanelText(alloc, projection, width, locale, tint);
    defer mem_utils.free(alloc, text);

    var line_start: usize = 0;
    var row_index: u16 = 0;
    while (row_index < row_count) : (row_index += 1) {
        const line = question_ui.nextPanelLine(text, &line_start);
        var row: std.ArrayList(u8) = .empty;
        try row_text.appendClipped(alloc, &row, line, width);
        try row.appendSlice(alloc, ui_render.reset_style);
        try pushFooterBandRow(alloc, frame, plan, start_row + row_index, &row);
    }
}

/// Tint for `list`'s selected row; records that the frame shows `list`.
fn selectionTint(
    frame: *footer_viewport.ComposedFooterFrame,
    ctx: render_input.RenderContext,
    list: selection_motion.List,
) selection_motion.Tint {
    frame.selection_shown.insert(list);
    return ctx.selection.tint(list);
}

fn pickerList(kind: input_presentation.PickerKind) ?selection_motion.List {
    return switch (kind) {
        .model_stage => .model_picker,
        .provider_stage => .provider_picker,
        else => null,
    };
}
