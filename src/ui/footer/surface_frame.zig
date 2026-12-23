const std = @import("std");
const command_specs = @import("../../core/slash_commands/command_specs.zig");
const telemetry = @import("../../core/telemetry/telemetry.zig");
const approval_prompt = @import("../../core/permissions/approval_prompt.zig");
const permission_request = @import("../../core/permissions/permission_request.zig");
const file_index = @import("../../core/workspace/file_index.zig");
const types = @import("../../core/shared/types.zig");
const activity_runtime = @import("../../core/output/activity_runtime.zig");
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
const surface_invalidation = @import("surface_invalidation.zig");
const footer_paint_plan = @import("paint_plan.zig");
const core_input_runtime = @import("../../core/input/runtime.zig");
const visual_layout = @import("../input/visual_layout.zig");
const render_engine = @import("../render_engine.zig");
const transcript_runtime = @import("../transcript/runtime.zig");

const Allocator = std.mem.Allocator;
const activity_overlay = render_engine.activity_overlay;
const footer_layout = render_engine.footer_layout;
const paint_plan = render_engine.paint_plan;
const ActivityProjection = activity_runtime.ActivityProjection;
const ActivityPlacement = activity_overlay.ActivityPlacement;
const FooterRows = footer_layout.FooterRows;
const FrameInvalidationSet = paint_plan.FrameInvalidationSet;
const PaintPlan = paint_plan.PaintPlan;
const ApprovalPrompt = approval_prompt.ApprovalPrompt;
const ApprovalProjection = approval_prompt.Projection;
const InputRuntime = core_input_runtime.Runtime;
const PickerKind = input_presentation.PickerKind;
const RenderContext = render_input.RenderContext;
const FooterPlannerInput = footer_paint_plan.FooterPlannerInput;
const FooterTranscriptState = footer_paint_plan.FooterTranscriptState;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;

pub const SurfaceFooterFrame = struct {
    paint: PaintPlan,
    composed: footer_viewport.ComposedFooterFrame,
    activity_label: std.ArrayList(u8) = .empty,
    /// Origin of the visible elapsed counter (reduced-motion refresh clock).
    label_clock_origin_ms: ?i64 = null,
    trace_paint_frame: bool = false,

    pub fn deinit(self: *SurfaceFooterFrame, alloc: Allocator) void {
        self.composed.deinit(alloc);
        self.activity_label.deinit(alloc);
    }

    pub fn label(self: *const SurfaceFooterFrame) []const u8 {
        return self.activity_label.items;
    }
};

const FooterSurfaceProjection = struct {
    activity_projection: ActivityProjection,
    input_summary: visual_layout.Summary,
    input_window: visual_layout.VisibleWindow,
    input_extra: u16,
    input_visible: bool,
    composer_top_chrome_rows: u16,
    picker_rows: u16,
    top_gap_rows: u16,
    footer_gap_active: bool,
    banner_active: bool,
    banner_rows: u16,
    footer_extra: u16,
    total_lines: u16,
    show_picker: bool,
    picker_kind: PickerKind,
    picker_items: []const []const u8,
    picker_annotations: []const []const u8,
    file_picker_items: []const file_index.SearchResult,
    picker_selection_index: usize,
    picker_window_start: usize,
    picker_loading: bool,
    picker_failed: bool,
    slash_menu_layout: ?picker_presentation.SlashMenuLayout,
    prepared_slash_menu: picker_presentation.PreparedSlashMenu,
    picker_start_col: u16,
    file_approval_active: bool,

    fn deinit(self: *FooterSurfaceProjection, alloc: Allocator) void {
        self.prepared_slash_menu.deinit(alloc);
    }

    fn takePreparedSlashMenu(self: *FooterSurfaceProjection) picker_presentation.PreparedSlashMenu {
        const prepared = self.prepared_slash_menu;
        self.prepared_slash_menu = .{};
        return prepared;
    }
};

fn steeringBannerRowsForLayout(
    ctx: RenderContext,
    terminal_cols: u16,
    terminal_rows: u16,
    input_visible: bool,
    composer_top_chrome_rows: u16,
    input_extra: u16,
) u16 {
    const requested = render_input.pendingBannerRows(ctx, terminal_cols);
    return clampSteeringBannerRows(
        requested,
        terminal_rows,
        input_visible,
        composer_top_chrome_rows,
        input_extra,
    );
}

pub fn clampSteeringBannerRows(
    requested: u16,
    terminal_rows: u16,
    input_visible: bool,
    composer_top_chrome_rows: u16,
    input_extra: u16,
) u16 {
    if (requested == 0) return 0;
    const non_banner_rows: u16 = if (input_visible)
        footer_layout.reservedBaseRows(true, composer_top_chrome_rows) +| 1 +| input_extra
    else
        3;
    return @min(requested, terminal_rows -| non_banner_rows);
}

fn buildFooterSurfaceProjection(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    approval: ?ApprovalProjection,
    ctx: RenderContext,
    activity: ActivityProjection,
) !FooterSurfaceProjection {
    const viewer_active = ctx.transcript_depth.active();
    const activity_projection: ActivityProjection = if (viewer_active) .none else activity;
    const approval_active = approval != null;
    const question_projection = if (!viewer_active and !approval_active) ctx.question else null;
    const compact_command_menu = if (!viewer_active and !approval_active and question_projection == null)
        render_input.activeCompactCommandMenu(ctx)
    else
        null;
    const compact_command_active = compact_command_menu != null;
    const modal_active = !viewer_active and (approval_active or question_projection != null or compact_command_active);
    const input_visible = ctx.composer_visible and !modal_active and !viewer_active;
    const composer_top_chrome_rows = footer_paint_plan.composerTopChromeRows();
    const catalog_free = !viewer_active and !modal_active;
    const show_settings_menu = catalog_free and ctx.settings_menu.active;
    const show_mcp_menu = catalog_free and !show_settings_menu and ctx.mcp_menu.state.active;
    const show_help_menu = catalog_free and !show_settings_menu and !show_mcp_menu and ctx.help_menu.active;
    const show_navigation = catalog_free and !show_settings_menu and !show_mcp_menu and !show_help_menu and (if (ctx.session_navigation) |state| state.active else false);
    const show_session_menu = catalog_free and !show_navigation and !show_settings_menu and !show_mcp_menu and !show_help_menu and ctx.session_menu.active;
    const show_models_menu = catalog_free and !show_navigation and !show_settings_menu and !show_mcp_menu and !show_help_menu and !show_session_menu and ctx.model_menu.active;
    const show_inline_catalog = show_navigation or show_settings_menu or show_mcp_menu or show_help_menu or show_session_menu or show_models_menu;
    const show_skills_query = !viewer_active and !show_inline_catalog and !modal_active and ctx.skills_menu.active;
    const show_model_query = !viewer_active and !show_inline_catalog and !show_skills_query and !modal_active and
        ctx.model_query_active;
    const show_provider_query = !viewer_active and !show_inline_catalog and !show_skills_query and !modal_active and !ctx.stream.active and
        ctx.provider_query_active and !show_model_query;
    const show_file_query = !viewer_active and !show_inline_catalog and !show_skills_query and !modal_active and ctx.file_query_active and !show_model_query and !show_provider_query;
    const prepared_slash_prefix = if (!show_inline_catalog and
        !show_skills_query)
        input_presentation.slashCompletionPickerPrefix(
            ctx,
            modal_active,
            show_model_query,
            show_provider_query or show_file_query,
        )
    else
        null;
    var prepared_slash_menu = if (prepared_slash_prefix) |prefix|
        try picker_presentation.prepareSlashMenu(
            alloc,
            ctx.slash_registry,
            prefix,
            ctx.skills_menu.items,
        )
    else
        picker_presentation.PreparedSlashMenu{};
    errdefer prepared_slash_menu.deinit(alloc);
    const geometry = input_presentation.measureRawInputGeometryPreparedWithProvider(
        ctx,
        shell.layout.cols,
        shell.layout.content_bottom,
        input_visible,
        modal_active,
        show_model_query,
        show_provider_query,
        show_file_query,
        if (prepared_slash_prefix != null) prepared_slash_menu.resultCount() else null,
    );
    const show_slash_query = prepared_slash_prefix != null and geometry.show_slash_query;
    const show_picker = show_inline_catalog or show_skills_query or show_model_query or show_provider_query or show_file_query or show_slash_query;
    const picker_items: []const []const u8 = if (show_model_query)
        ctx.model_completions
    else if (show_provider_query)
        ctx.provider_picker_completions
    else
        &.{};
    const picker_annotations: []const []const u8 = if (show_provider_query) ctx.provider_picker_annotations else &.{};
    const file_picker_items: []const file_index.SearchResult = if (show_file_query) ctx.file_completions else &.{};
    const picker_selection_index: usize = if (show_skills_query)
        ctx.skills_menu.selected_index
    else if (show_slash_query)
        ctx.input.picker.slash_completion_index
    else if (show_model_query)
        ctx.model_completion_index
    else if (show_provider_query)
        ctx.provider_picker_completion_index
    else if (show_file_query)
        ctx.file_completion_index
    else
        0;
    const picker_window_start: usize = if (show_skills_query)
        ctx.skills_menu.window_start
    else if (show_slash_query)
        ctx.input.picker.slash_completion_window_start
    else if (show_model_query)
        ctx.model_completion_window_start
    else if (show_provider_query)
        ctx.provider_picker_completion_window_start
    else if (show_file_query)
        ctx.file_completion_window_start
    else
        0;
    const picker_loading: bool = if (show_model_query)
        ctx.model_completions_loading
    else if (show_file_query)
        ctx.file_completions_loading
    else
        false;
    const picker_failed: bool = if (show_model_query)
        ctx.model_completions_failed
    else if (show_file_query)
        ctx.file_completions_failed
    else
        false;
    const picker_kind: PickerKind = if (show_skills_query)
        .skills
    else if (show_settings_menu)
        .settings
    else if (show_mcp_menu)
        .mcp
    else if (show_help_menu)
        .help
    else if (show_navigation)
        .session_navigation
    else if (show_session_menu)
        .sessions
    else if (show_models_menu)
        .models
    else if (show_slash_query)
        .slash
    else if (show_model_query)
        .model_stage
    else if (show_provider_query)
        .provider_stage
    else if (show_file_query)
        .file
    else
        .model_stage;
    const sizing_request = if (approval) |value| value.request else null;
    const file_request = if (sizing_request) |request| request.file else null;
    const banner_rows = if (viewer_active) 0 else steeringBannerRowsForLayout(
        ctx,
        shell.layout.cols,
        shell.layout.rows,
        input_visible,
        composer_top_chrome_rows,
        geometry.input_extra,
    );
    const banner_active = banner_rows > 0;
    const list_picker_rows = picker_presentation.activeListPickerReservedRows(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
    );
    const slash_menu_layout = if (show_slash_query)
        picker_presentation.preparedSlashMenuLayout(
            &prepared_slash_menu,
            picker_selection_index,
            picker_window_start,
            shell.layout.rows,
            geometry.input_extra,
            banner_rows,
        )
    else
        null;
    const inline_picker_row_budget = picker_presentation.inlinePickerRowBudget(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
    );
    const expanded_picker_row_budget = picker_presentation.inlinePickerRowBudgetCapped(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
        resume_menu_presentation.max_inline_rows,
    );
    const settings_picker_row_budget = picker_presentation.inlinePickerRowBudgetCapped(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
        settings_menu_presentation.max_inline_rows,
    );
    const models_picker_row_budget = picker_presentation.inlinePickerRowBudgetCapped(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
        model_menu_presentation.max_inline_rows,
    );
    const mcp_picker_row_budget = picker_presentation.inlinePickerRowBudgetCapped(
        shell.layout.rows,
        geometry.input_extra,
        banner_rows,
        mcp_menu_presentation.max_inline_rows,
    );
    const picker_rows: u16 = if (sizing_request) |request|
        if (request.file) |request_file|
            approval_ui.fileApprovalPickerRows(request_file)
        else
            try approval_ui.inlineApprovalPanelRows(alloc, request, shell.layout.cols, ctx.locale)
    else if (question_projection) |projection|
        question_ui.questionPanelRowCount(projection, shell.layout.cols, ctx.locale)
    else if (compact_command_menu) |menu|
        @min(
            compact_command_menu_presentation.desiredRowCount(
                menu,
                shell.layout.cols,
                ctx.locale,
            ),
            shell.layout.rows -| 3,
        )
    else if (show_settings_menu)
        settings_menu_presentation.menuRowCount(
            ctx.settings_menu,
            shell.layout.cols,
            settings_picker_row_budget,
        )
    else if (show_mcp_menu)
        mcp_menu_presentation.menuRowCount(
            ctx.mcp_menu,
            shell.layout.cols,
            mcp_picker_row_budget,
        )
    else if (show_help_menu)
        help_menu_presentation.menuRowCount(
            ctx.help_menu,
            shell.layout.cols,
            expanded_picker_row_budget,
        )
    else if (show_navigation)
        session_tree_presentation.menu_row_count(ctx.session_navigation.?, shell.layout.cols, expanded_picker_row_budget, ctx.locale)
    else if (show_session_menu)
        resume_menu_presentation.menuRowCount(
            ctx.session_menu,
            shell.layout.cols,
            expanded_picker_row_budget,
        )
    else if (show_models_menu)
        model_menu_presentation.menuRowCount(
            ctx.model_menu,
            shell.layout.cols,
            models_picker_row_budget,
        )
    else if (show_skills_query)
        skills_menu_presentation.inlineMenuRowCount(
            ctx.skills_menu,
            inline_picker_row_budget,
        )
    else if (slash_menu_layout) |layout|
        layout.row_count
    else if (show_picker)
        list_picker_rows
    else
        0;
    const picker_extra: u16 = if (modal_active) picker_rows else if (show_picker) picker_rows + 1 else 0;
    return .{
        .activity_projection = activity_projection,
        .input_summary = geometry.summary,
        .input_window = geometry.window,
        .input_extra = geometry.input_extra,
        .input_visible = input_visible,
        .composer_top_chrome_rows = composer_top_chrome_rows,
        .picker_rows = picker_rows,
        .top_gap_rows = if (modal_active) 1 else 0,
        .footer_gap_active = !viewer_active and (modal_active or ctx.steering_messages.len > 0 or ctx.follow_up_messages.len > 0 or ctx.progress_panel_rows.len > 0),
        .banner_active = banner_active,
        .banner_rows = banner_rows,
        .footer_extra = if (viewer_active and file_request == null) 0 else geometry.input_extra + banner_rows + picker_extra,
        .total_lines = geometry.total_lines,
        .show_picker = show_picker,
        .picker_kind = picker_kind,
        .picker_items = picker_items,
        .picker_annotations = picker_annotations,
        .file_picker_items = file_picker_items,
        .picker_selection_index = picker_selection_index,
        .picker_window_start = picker_window_start,
        .picker_loading = picker_loading,
        .picker_failed = picker_failed,
        .slash_menu_layout = slash_menu_layout,
        .prepared_slash_menu = prepared_slash_menu,
        .picker_start_col = geometry.picker_start_col,
        .file_approval_active = file_request != null,
    };
}

const FooterFrameTraceInput = struct {
    rows: FooterRows,
    activity: ActivityPlacement,
    footer_clean_allowed: bool,
    activity_projection: ActivityProjection,
    force_redraw: bool,
};

fn recordFooterFrameTrace(
    shell: *TranscriptRuntime,
    input: FooterFrameTraceInput,
) bool {
    const activity_kind_id: u8 = switch (input.activity) {
        .none => 0,
        .transient_row => 1,
        .overlay_entry => 2,
    };
    const trace_external_invalid = !input.footer_clean_allowed and
        shell.paint_trace.transcript_log_frame;
    const footer_trace_frame = !shell.paint_trace.footer_initialized or
        shell.paint_trace.footer_top != input.rows.top or
        shell.paint_trace.footer_input_base != input.rows.input_base or
        shell.paint_trace.footer_hint != input.rows.hint or
        shell.paint_trace.footer_activity_row != input.activity.row() or
        shell.paint_trace.footer_activity_reserved != input.activity.reservedFooterRows() or
        shell.paint_trace.footer_activity_kind != activity_kind_id or
        trace_external_invalid;
    shell.paint_trace.footer_initialized = true;
    shell.paint_trace.footer_top = input.rows.top;
    shell.paint_trace.footer_input_base = input.rows.input_base;
    shell.paint_trace.footer_hint = input.rows.hint;
    shell.paint_trace.footer_activity_row = input.activity.row();
    shell.paint_trace.footer_activity_reserved = input.activity.reservedFooterRows();
    shell.paint_trace.footer_activity_kind = activity_kind_id;

    if (footer_trace_frame) {
        const activity_kind: []const u8 = switch (input.activity) {
            .none => "none",
            .transient_row => "transient",
            .overlay_entry => "overlay_entry",
        };
        const label = render_input.activityFallbackLabel(input.activity_projection);
        telemetry.log(
            .debug,
            "frame_plan",
            .{},
            "footer_layout top={d} top_divider={d} input_base={d} bottom_divider={d} hint={d} activity_kind={s} activity_row={d} activity_reserved={d} force_redraw={s} external_invalid={s} cursor={d},{d} label_bytes={d}",
            .{
                input.rows.top,
                input.rows.top_divider,
                input.rows.input_base,
                input.rows.bottom_divider,
                input.rows.hint,
                activity_kind,
                input.activity.row() orelse 0,
                input.activity.reservedFooterRows(),
                if (input.force_redraw) "true" else "false",
                if (!input.footer_clean_allowed) "true" else "false",
                shell.cursor_row,
                shell.cursor_col,
                label.len,
            },
        );
    }

    return footer_trace_frame;
}

const SurfaceFooterFrameAssembly = struct {
    paint: PaintPlan,
    planner_input: FooterPlannerInput,
    activity_projection: ActivityProjection,
    trace_paint_frame: bool,
};

fn assembleSurfaceFooterFrame(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    assembly: SurfaceFooterFrameAssembly,
) !SurfaceFooterFrame {
    var paint = assembly.paint;
    var composed = try footer_paint_plan.composeFooterFrame(
        alloc,
        shell,
        assembly.planner_input,
        paint,
    );
    errdefer composed.deinit(alloc);
    if (paint.cursor_target) |cursor| {
        paint.cursor_target = .{
            .row = composed.cursor.row,
            .col = composed.cursor.col,
            .visible = cursor.visible,
        };
    }
    try paint.validate();

    var activity_label: std.ArrayList(u8) = .empty;
    errdefer activity_label.deinit(alloc);
    try activity_label.appendSlice(alloc, render_input.activityFallbackLabel(assembly.activity_projection));

    return .{
        .paint = paint,
        .composed = composed,
        .activity_label = activity_label,
        .label_clock_origin_ms = render_input.frameActivityClockOrigin(assembly.planner_input.ctx),
        .trace_paint_frame = assembly.trace_paint_frame,
    };
}

pub fn retargetSurfaceFooterFrame(frame: *SurfaceFooterFrame, requested_plan: PaintPlan) void {
    var plan = requested_plan;
    const old_footer = frame.paint.footer;
    for (frame.composed.rows.items) |*row| {
        row.row = retargetFooterRow(row.row, old_footer, plan.footer);
    }
    frame.composed.cursor.row = retargetFooterRow(frame.composed.cursor.row, old_footer, plan.footer);
    if (plan.cursor_target) |cursor| {
        plan.cursor_target = .{
            .row = frame.composed.cursor.row,
            .col = frame.composed.cursor.col,
            .visible = cursor.visible,
        };
    }
    frame.paint = plan;
}

fn retargetFooterRow(row: u16, old_footer: footer_layout.FooterRows, new_footer: footer_layout.FooterRows) u16 {
    if (row < old_footer.top or row > old_footer.hint) return row;
    return new_footer.top + (row - old_footer.top);
}

pub const SurfaceFooterMeasurement = struct {
    active_label: std.ArrayList(u8) = .empty,
    activity_projection: ActivityProjection = .none,
    input_summary: visual_layout.Summary = .{
        .total_rows = 1,
        .cursor = .{ .raw_offset = 0, .row_index = 0, .content_column = 0 },
        .anchor = null,
    },
    input_window: visual_layout.VisibleWindow = .{ .first_row = 0, .row_count = 1 },
    input_extra: u16 = 0,
    input_visible: bool = true,
    composer_top_chrome_rows: u16 = 1,
    picker_rows: u16 = 0,
    top_gap_rows: u16 = 0,
    footer_gap_active: bool = false,
    banner_active: bool = false,
    banner_rows: u16 = 0,
    footer_extra: u16 = 0,
    total_lines: u16 = 1,
    show_picker: bool = false,
    picker_kind: PickerKind = .model_stage,
    picker_items: []const []const u8 = &.{},
    picker_annotations: []const []const u8 = &.{},
    file_picker_items: []const file_index.SearchResult = &.{},
    picker_selection_index: usize = 0,
    picker_window_start: usize = 0,
    picker_loading: bool = false,
    picker_failed: bool = false,
    slash_menu_layout: ?picker_presentation.SlashMenuLayout = null,
    prepared_slash_menu: picker_presentation.PreparedSlashMenu = .{},
    picker_start_col: u16 = 1,
    file_approval_active: bool = false,
    /// The Ctrl+O viewer owns the footer: one hint row, no composer.
    viewer_active: bool = false,

    pub fn deinit(self: *SurfaceFooterMeasurement, alloc: Allocator) void {
        self.active_label.deinit(alloc);
        self.prepared_slash_menu.deinit(alloc);
    }

    pub fn changesFooterReservation(self: *const SurfaceFooterMeasurement, shell: *const TranscriptRuntime) bool {
        return self.footer_extra != shell.extra_input_rows or
            self.footerReservedBaseRows() != shell.footer_reserved_base_rows;
    }

    pub fn replaysDisplacedTranscriptHistory(
        self: *const SurfaceFooterMeasurement,
        shell: *const TranscriptRuntime,
    ) bool {
        const measured_rows = @as(u32, self.footer_extra) +
            @as(u32, self.footerReservedBaseRows());
        const committed_rows = @as(u32, shell.extra_input_rows) +
            @as(u32, shell.footer_reserved_base_rows);
        return measured_rows > committed_rows;
    }

    pub fn frameInvalidationUpdate(self: *const SurfaceFooterMeasurement) surface_invalidation.FooterExtraUpdate {
        return .{
            .footer_extra = self.footer_extra,
            .footer_reserved_base_rows = self.footerReservedBaseRows(),
            .input_extra = self.input_extra,
            .banner_active = self.banner_active,
            .picker_rows = self.picker_rows,
            .show_picker = self.show_picker,
        };
    }

    noinline fn footerReservedBaseRows(self: *const SurfaceFooterMeasurement) u16 {
        return footer_layout.reservedBaseRows(self.input_visible, self.composer_top_chrome_rows);
    }

    pub noinline fn frameLayoutMeasurement(self: *const SurfaceFooterMeasurement) render_engine.frame_layout.FooterMeasurement {
        if (self.viewer_active) return .{ .natural_rows = 1, .min_rows = 1, .max_rows = 1, .input_rows = 0 };
        const picker_block_rows: u16 = if (!self.input_visible)
            self.picker_rows
        else if (self.show_picker)
            self.picker_rows +| 1
        else
            0;
        const input_rows: u16 = if (self.input_visible)
            self.footerReservedBaseRows() +| 1 +| self.input_extra
        else
            3;
        const natural_rows = input_rows +| self.banner_rows +| picker_block_rows;
        return .{
            .natural_rows = natural_rows,
            .min_rows = 1,
            .max_rows = natural_rows,
            .top_gap_rows = self.top_gap_rows,
            .input_rows = if (self.input_visible) self.total_lines else 0,
            .picker_rows = self.picker_rows,
            .banner_rows = self.banner_rows,
        };
    }

    /// Rows a fixed-height footer occupies: a file approval's panel or the
    /// Ctrl+O viewer's single hint row. Null for the flowing composer.
    fn allocatedRows(self: *const SurfaceFooterMeasurement) ?u16 {
        if (self.viewer_active) return 1;
        if (self.file_approval_active) return self.frameLayoutMeasurement().natural_rows;
        return null;
    }

    pub noinline fn frameLayoutRows(self: *const SurfaceFooterMeasurement, terminal_rows: u16, top: u16) FooterRows {
        const available_rows = if (top > 0 and top <= terminal_rows)
            terminal_rows - top + 1
        else
            1;
        return footer_layout.resolve(.{
            .footer_top_for_extra = top,
            .terminal_rows = terminal_rows,
            .activity_offset = 0,
            .extra_input_rows = self.footer_extra,
            .input_extra = self.input_extra,
            .input_visible = self.input_visible,
            .composer_top_chrome_rows = self.composer_top_chrome_rows,
            .picker_rows = self.picker_rows,
            .banner_active = self.banner_active,
            .banner_rows = self.banner_rows,
            .allocated_rows = if (self.allocatedRows()) |rows| @min(rows, available_rows) else null,
        });
    }

    fn plannerInput(
        self: *const SurfaceFooterMeasurement,
        ctx: RenderContext,
        approval: ?ApprovalProjection,
    ) FooterPlannerInput {
        return .{
            .ctx = ctx,
            .input_visible = self.input_visible,
            .composer_top_chrome_rows = self.composer_top_chrome_rows,
            .picker_rows = self.picker_rows,
            .approval = approval,
            .input_summary = self.input_summary,
            .input_window = self.input_window,
            .show_picker = self.show_picker,
            .picker_kind = self.picker_kind,
            .picker_items = self.picker_items,
            .picker_annotations = self.picker_annotations,
            .file_picker_items = self.file_picker_items,
            .picker_selection_index = self.picker_selection_index,
            .picker_window_start = self.picker_window_start,
            .picker_loading = self.picker_loading,
            .picker_failed = self.picker_failed,
            .slash_menu_layout = self.slash_menu_layout,
            .prepared_slash_menu = if (self.picker_kind == .slash) &self.prepared_slash_menu else null,
            .picker_start_col = self.picker_start_col,
        };
    }
};

pub fn approvalFitsInline(
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    layout: types.Layout,
    banner_row_count: usize,
) !bool {
    const picker_rows = try approval_ui.approvalPanelRowsAnyLocale(alloc, request, layout.cols);
    const banner_rows: u16 = @intCast(@min(banner_row_count, std.math.maxInt(u16)));
    const measurement = SurfaceFooterMeasurement{
        .input_visible = false,
        .picker_rows = picker_rows,
        .banner_active = banner_rows > 0,
        .banner_rows = banner_rows,
    };
    return measurement.frameLayoutMeasurement().natural_rows <= layout.rows;
}

pub noinline fn measureSurfaceFooter(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    approval: ?ApprovalProjection,
    ctx: RenderContext,
) !SurfaceFooterMeasurement {
    var measurement = SurfaceFooterMeasurement{};
    errdefer measurement.deinit(alloc);

    var active_buf: [256]u8 = undefined;
    const activity = render_input.frameOwnedActivityProjection(&active_buf, shell, ctx, approval);
    var projection = try buildFooterSurfaceProjection(
        alloc,
        shell,
        approval,
        ctx,
        activity,
    );
    defer projection.deinit(alloc);
    switch (projection.activity_projection) {
        .none, .tool_slot => {},
        .turn_thinking => |thinking| {
            try measurement.active_label.appendSlice(alloc, thinking.label);
            measurement.activity_projection = .{ .turn_thinking = .{
                .label = measurement.active_label.items,
                .tone = thinking.tone,
            } };
        },
    }

    measurement.input_summary = projection.input_summary;
    measurement.input_window = projection.input_window;
    measurement.total_lines = projection.total_lines;
    measurement.input_extra = projection.input_extra;
    measurement.composer_top_chrome_rows = projection.composer_top_chrome_rows;
    measurement.slash_menu_layout = projection.slash_menu_layout;
    measurement.prepared_slash_menu = projection.takePreparedSlashMenu();
    measurement.input_visible = projection.input_visible;
    measurement.show_picker = projection.show_picker;
    measurement.picker_items = projection.picker_items;
    measurement.picker_annotations = projection.picker_annotations;
    measurement.file_picker_items = projection.file_picker_items;
    measurement.picker_selection_index = projection.picker_selection_index;
    measurement.picker_window_start = projection.picker_window_start;
    measurement.picker_loading = projection.picker_loading;
    measurement.picker_failed = projection.picker_failed;
    measurement.picker_kind = projection.picker_kind;
    measurement.picker_start_col = projection.picker_start_col;
    measurement.file_approval_active = projection.file_approval_active;
    // A file approval's panel outranks the viewer, as in `composeFooterFrame`.
    measurement.viewer_active = ctx.transcript_depth.active() and !projection.file_approval_active;
    measurement.picker_rows = projection.picker_rows;
    measurement.top_gap_rows = projection.top_gap_rows;
    measurement.footer_gap_active = projection.footer_gap_active;
    measurement.banner_active = projection.banner_active;
    measurement.banner_rows = projection.banner_rows;
    measurement.footer_extra = projection.footer_extra;

    return measurement;
}

pub noinline fn prepareMeasuredSurfaceFooterFrameForPlan(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    force_redraw: *bool,
    approval: ?ApprovalProjection,
    ctx: RenderContext,
    measurement: *const SurfaceFooterMeasurement,
    plan: PaintPlan,
    attempt_invalidations: FrameInvalidationSet,
) !SurfaceFooterFrame {
    var paint = plan;
    const footer_reservation_changed = measurement.changesFooterReservation(shell);
    try surface_invalidation.appendMeasuredFooterExtraInvalidation(
        shell,
        &paint,
        force_redraw,
        measurement.frameInvalidationUpdate(),
    );
    surface_invalidation.mergeAttemptInvalidations(attempt_invalidations, &paint);
    if (footer_reservation_changed) paint.footer_clean_allowed = false;
    try paint.validate();

    const footer_trace_frame = recordFooterFrameTrace(shell, .{
        .rows = paint.footer,
        .activity = paint.activity,
        .footer_clean_allowed = paint.footer_clean_allowed,
        .activity_projection = measurement.activity_projection,
        .force_redraw = force_redraw.*,
    });

    return assembleSurfaceFooterFrame(alloc, shell, .{
        .paint = paint,
        .planner_input = measurement.plannerInput(ctx, approval),
        .activity_projection = measurement.activity_projection,
        .trace_paint_frame = footer_trace_frame,
    });
}

pub fn commitSurfaceFooterFrame(
    alloc: Allocator,
    shell: *TranscriptRuntime,
    frame: *SurfaceFooterFrame,
    measurement: ?*const SurfaceFooterMeasurement,
) void {
    var geometry = footerGeometryForRows(frame.paint.footer, frame.paint.activity);
    if (measurement) |measured| {
        shell.extra_input_rows = measured.footer_extra;
        shell.footer_reserved_base_rows = measured.footerReservedBaseRows();
        const input_row_count: u16 = @intCast(@min(
            measured.input_window.row_count,
            std.math.maxInt(u16),
        ));
        if (measured.input_visible and
            input_row_count > 0 and
            geometry.input_base >= input_row_count)
        {
            geometry.input_first = geometry.input_base - (input_row_count - 1);
            geometry.input_window_first = measured.input_window.first_row;
        }
    }
    shell.footer_viewport.installComposedFrame(
        alloc,
        geometry,
        &frame.composed,
    );
    shell.footer_viewport.trace_paint_frame = frame.trace_paint_frame;
}

pub noinline fn currentSurfaceFooterTranscriptState(shell: *const TranscriptRuntime) FooterTranscriptState {
    return .{
        .selection = footer_paint_plan.currentViewportSelection(shell),
    };
}

fn footerGeometryForRows(rows: FooterRows, activity: ActivityPlacement) footer_viewport.Geometry {
    return .{
        .top = rows.top,
        .top_divider = rows.top_divider,
        .input_base = rows.input_base,
        .bottom_divider = rows.bottom_divider,
        .hint = rows.hint,
        .activity_row = activity.row(),
    };
}

const surface_test_slash_specs = [_]command_specs.SlashSpec{
    .{ .kind = .help, .command = "/help", .help_entry = "/help", .completion_description = "show available slash commands", .presentation_category = .general },
    .{ .kind = .trace, .command = "/trace", .help_entry = "/trace", .completion_description = "copy a private diagnostic trace", .presentation_category = .product },
};
const surface_test_slash_registry = command_specs.SlashRegistry{ .commands = surface_test_slash_specs[0..] };

fn surfaceTestContext(input: *InputRuntime) RenderContext {
    return .{
        .slash_registry = surface_test_slash_registry,
        .stream = .{},
        .has_api_key = true,
        .model = "gpt-5.1",
        .input = input,
    };
}

fn surfaceTestShell(rows: u16, cols: u16) TranscriptRuntime {
    return .{
        .stdout_file = std.Io.File.stdout(),
        .layout = .{
            .rows = rows,
            .cols = cols,
            .content_bottom = rows -| 4,
            .divider_top_row = rows -| 3,
            .input_row = rows -| 2,
            .divider_bottom_row = rows -| 1,
            .hint_row = rows,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 10,
        .cursor_col = 1,
    };
}

test "surface footer measurement caps active picker reservation in tiny terminals" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "/");
    input.edit_state.cursor = input.edit_state.input.items.len;

    var approval = ApprovalPrompt{};
    defer approval.deinit(alloc);
    var shell = surfaceTestShell(8, 80);
    defer shell.deinit(alloc);

    var measurement = try measureSurfaceFooter(alloc, &shell, approval.projection(), surfaceTestContext(&input));
    defer measurement.deinit(alloc);

    try std.testing.expect(measurement.show_picker);
    try std.testing.expectEqual(PickerKind.slash, measurement.picker_kind);
    try std.testing.expect(measurement.picker_rows < input_presentation.max_model_picker_rows);
    try std.testing.expectEqual(@as(u16, 1), measurement.picker_rows);
    try std.testing.expect(!measurement.slash_menu_layout.?.show_header);
    try std.testing.expect(measurement.frameLayoutMeasurement().natural_rows <= shell.layout.rows);

    const rows = measurement.frameLayoutRows(shell.layout.rows, 1);
    try std.testing.expect(rows.hint <= shell.layout.rows);
}

/// Prepares the measured footer for a shell whose previous footer frame sat at
/// `stale_top`, over a 6x8 terminal that grew a composer row.
fn prepareWithStaleFooter(alloc: std.mem.Allocator, stale_top: u16, shell: *TranscriptRuntime, force_redraw: *bool) !SurfaceFooterFrame {
    var input = InputRuntime{};
    defer input.deinit(alloc);
    try input.edit_state.input.appendSlice(alloc, "a\nb");
    input.edit_state.cursor = input.edit_state.input.items.len;

    const approval = ApprovalPrompt{};
    shell.* = .{
        .stdout_file = std.Io.File.stdout(),
        .layout = .{
            .rows = 6,
            .cols = 8,
            .content_bottom = 2,
            .divider_top_row = 3,
            .input_row = 4,
            .divider_bottom_row = 5,
            .hint_row = 6,
        },
        .owned_top_row = 1,
        .viewport_top_row = 1,
        .cursor_row = 1,
        .cursor_col = 1,
        .extra_input_rows = 1,
    };
    shell.footer_viewport.has_frame = true;
    shell.footer_viewport.geometry.top = stale_top;

    const ctx = surfaceTestContext(&input);
    var measurement = try measureSurfaceFooter(alloc, shell, approval.projection(), ctx);
    defer measurement.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 0), measurement.footer_extra);
    // Two rows below the composer, plus its top hairline.
    try std.testing.expectEqual(@as(u16, 3), measurement.footerReservedBaseRows());

    const solved = render_engine.frame_layout.solve(.{
        .terminal = shell.layout,
        .owned_top = shell.owned_top_row,
        .footer = measurement.frameLayoutMeasurement(),
        .transcript = .{ .natural_visual_rows = 0 },
    });
    const footer_rows = measurement.frameLayoutRows(shell.layout.rows, solved.footer_area.top);
    const plan = solved.toPaintPlan(.{
        .footer_rows = footer_rows,
        .viewport = currentSurfaceFooterTranscriptState(shell).selection,
        .activity = .none,
        .cursor_target = .{ .row = footer_rows.input_base, .col = 1, .visible = true },
    });
    return try prepareMeasuredSurfaceFooterFrameForPlan(
        alloc,
        shell,
        force_redraw,
        approval.projection(),
        ctx,
        &measurement,
        plan,
        FrameInvalidationSet.empty(),
    );
}

test "measured footer preparation skips an off-screen stale frame and rejects invalid zero geometry" {
    const alloc = std.testing.allocator;
    var shell: TranscriptRuntime = .{ .stdout_file = std.Io.File.stdout() };
    defer shell.deinit(alloc);
    var force_redraw = false;
    var frame = try prepareWithStaleFooter(alloc, 9, &shell, &force_redraw);
    defer frame.deinit(alloc);
    try std.testing.expect(frame.paint.invalidation.isEmpty());
    try std.testing.expect(!frame.paint.footer_clean_allowed);
    try std.testing.expectEqual(@as(u16, 3), shell.footer_reserved_base_rows);
    try std.testing.expect(force_redraw);

    var zero_shell: TranscriptRuntime = .{ .stdout_file = std.Io.File.stdout() };
    defer zero_shell.deinit(alloc);
    var zero_force_redraw = false;
    try std.testing.expectError(
        error.InvalidFooterInvalidationGeometry,
        prepareWithStaleFooter(alloc, 0, &zero_shell, &zero_force_redraw),
    );
    try std.testing.expectEqual(@as(u16, 1), zero_shell.extra_input_rows);
    try std.testing.expectEqual(@as(u16, 3), zero_shell.footer_reserved_base_rows);
    try std.testing.expect(zero_shell.render_requests.pendingInvalidations().isEmpty());
    try std.testing.expect(!zero_force_redraw);
}

test "command approval fit includes the steering banner" {
    const request: permission_request.PermissionRequest = .{ .label = "shell.run 12345678901234567" };
    const panel_rows = try approval_ui.approvalPanelRowsAnyLocale(std.testing.allocator, request, 20);
    // Exactly the rows the panel and its three chrome rows need.
    const rows = panel_rows + 3;
    const layout: types.Layout = .{
        .rows = rows,
        .cols = 20,
        .content_bottom = rows - 4,
        .divider_top_row = rows - 3,
        .input_row = rows - 2,
        .divider_bottom_row = rows - 1,
        .hint_row = rows,
    };

    try std.testing.expect(try approvalFitsInline(std.testing.allocator, request, layout, 0));
    try std.testing.expect(!try approvalFitsInline(std.testing.allocator, request, layout, 1));
}

test "current footer transcript state clamps stale viewport selection after shrink" {
    var shell = TranscriptRuntime{
        .stdout_file = std.Io.File.stdout(),
        .layout = .{
            .rows = 8,
            .cols = 80,
            .content_bottom = 4,
            .divider_top_row = 5,
            .input_row = 6,
            .divider_bottom_row = 7,
            .hint_row = 8,
        },
        .viewport_top_row = 1,
        .owned_top_row = 1,
        .last_visible_transcript_top_row = 1,
        .last_visible_transcript_last_row = 21,
        .last_viewport_selection = .{
            .top_row = 1,
            .bottom_row = 21,
            .start_line = 0,
            .partial_skip_rows = 0,
            .line_count = 3,
            .last_visible_row = 21,
        },
    };
    defer shell.deinit(std.testing.allocator);

    const state = currentSurfaceFooterTranscriptState(&shell);

    try std.testing.expectEqual(@as(u16, 1), state.selection.top_row);
    try std.testing.expectEqual(@as(u16, 4), state.selection.bottom_row);
    try std.testing.expectEqual(@as(u16, 4), state.selection.last_visible_row);
}

test "transcript viewer measures one footer row with no gap at every size" {
    const alloc = std.testing.allocator;
    var input = InputRuntime{};
    defer input.deinit(alloc);
    var prompt = ApprovalPrompt{};
    defer prompt.deinit(alloc);
    for ([_]u16{ 200, 110, 60, 40 }) |cols| {
        for ([_]u16{ 24, 6, 4 }) |rows| {
            var shell = TranscriptRuntime{
                .stdout_file = std.Io.File.stdout(),
                .layout = .{
                    .rows = rows,
                    .cols = cols,
                    .content_bottom = rows - 1,
                    .divider_top_row = rows,
                    .input_row = rows,
                    .divider_bottom_row = rows,
                    .hint_row = rows,
                },
                .owned_top_row = 1,
                .viewport_top_row = 1,
                .cursor_row = rows - 1,
                .cursor_col = 1,
            };
            defer shell.deinit(alloc);
            // A draft or steering queue must not grow the viewer footer.
            var ctx = surfaceTestContext(&input);
            ctx.transcript_depth = .full;
            ctx.steering_messages = &.{"queued"};
            var full = try measureSurfaceFooter(alloc, &shell, prompt.projection(), ctx);
            defer full.deinit(alloc);
            const measured = full.frameLayoutMeasurement();
            try std.testing.expectEqual(@as(u16, 0), measured.top_gap_rows);
            try std.testing.expectEqual(@as(u16, 1), measured.natural_rows);
            try std.testing.expectEqual(@as(u16, 0), full.footer_extra);
            const footer_rows = full.frameLayoutRows(rows, rows);
            try std.testing.expectEqual(rows, footer_rows.top);
            try std.testing.expectEqual(rows, footer_rows.hint);
            try std.testing.expectEqual(@as(u16, 1), footer_rows.total_rows);
        }
    }
}
