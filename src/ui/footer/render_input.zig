const footer_text = @import("../../core/i18n/messages/ui_footer.zig");
const std = @import("std");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const approval_prompt = @import("../../core/permissions/approval_prompt.zig");
const activity_status = @import("../../core/output/activity_status.zig");
const menu_models = @import("../../core/output/menu_models.zig");
const mcp_health = @import("../../core/mcp/health.zig");
const mcp_menu_state = @import("../../core/mcp/menu_state.zig");
const mcp_runtime = @import("../../core/mcp/mcp_runtime.zig");
const picker_state = @import("../../core/input/picker_state.zig");
const session_catalog = @import("../../core/session/session_catalog.zig");
const session_store = @import("../../core/session/session_store.zig");
const usage_report = @import("../../core/session/usage_report.zig");
const command_specs = @import("../../core/slash_commands/command_specs.zig");
const settings_catalog = @import("../../core/config/settings_catalog.zig");
const i18n = @import("../../core/i18n/i18n.zig");
const skill_runtime = @import("../../core/skills/skill_runtime.zig");
const display_width = @import("../../core/shared/display_width.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const types = @import("../../core/shared/types.zig");
const workspace_access = @import("../../core/workspace/workspace_access.zig");
const file_index = @import("../../core/workspace/file_index.zig");
const workspace_menu = @import("../../core/workspace/workspace_menu.zig");
const activity_runtime = @import("../../core/output/activity_runtime.zig");
const transcript_presentation = @import("../../core/output/transcript_presentation.zig");
const usage_menu = @import("../../core/session/usage_menu.zig");
const core_input_runtime = @import("../../core/input/runtime.zig");
const ui_render = @import("../render.zig");
const transcript_runtime = @import("../transcript/runtime.zig");
const selection_motion = @import("selection_motion.zig");

const StreamState = types.StreamState;
const ActivityProjection = activity_runtime.ActivityProjection;
const InputRuntime = core_input_runtime.Runtime;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const shimmer_runtime = @import("../transcript/shimmer_runtime.zig");

pub const SkillsMenuProjection = struct {
    active: bool = false,
    items: []const skill_runtime.Skill = &.{},
    actual_indices: []const u32 = &.{},
    index_ready: bool = false,
    source_filter: skill_runtime.SkillMenuSourceFilter = .all,
    selected_index: usize = 0,
    window_start: usize = 0,
    query: []const u8 = "",
    /// Selection tween tint for the selected row this frame.
    selection_tint: selection_motion.Tint = .{},
    /// Header ink-wash reveal on panel open or filter switch.
    panel_reveal: selection_motion.PanelReveal = .{},

    pub fn itemCount(self: SkillsMenuProjection) usize {
        if (self.index_ready) return self.actual_indices.len;
        return skill_runtime.skillMenuFilterQueryCount(
            self.items,
            self.source_filter,
            self.query,
        );
    }

    pub fn itemAt(
        self: SkillsMenuProjection,
        display_index: usize,
    ) ?*const skill_runtime.Skill {
        if (!self.index_ready) {
            const actual_index = skill_runtime.skillMenuActualIndexAtQuery(
                self.items,
                self.source_filter,
                self.query,
                display_index,
            ) orelse return null;
            return &self.items[actual_index];
        }
        if (display_index >= self.actual_indices.len) return null;
        const actual_index: usize = self.actual_indices[display_index];
        return &self.items[actual_index];
    }
};

pub const ModelMenuProjection = struct {
    locale: i18n.Locale = .en,
    active: bool = false,
    load_state: menu_models.ModelMenuLoadState = .loading,
    loading: bool = false,
    catalog_state: menu_models.ModelMenuCatalogState = .{},
    items: []const menu_models.ModelMenuItem = &.{},
    /// The exact configured model for live footer projections. The item's
    /// `active` flag alone identifies the provider, not the applied model.
    current_model: ?[]const u8 = null,
    provider_index: usize = 0,
    selected_index: usize = 0,
    window_start: usize = 0,
    query: []const u8 = "",
    tabs: []const menu_models.ProviderTab = &.{},
    /// Optional model setting whose display index 0 is the Default row.
    default_row: ?menu_models.DefaultModelSetting = null,
    /// Selection tween tint for the selected row this frame.
    selection_tint: selection_motion.Tint = .{},
    /// Header ink-wash reveal on panel open or tab switch.
    panel_reveal: selection_motion.PanelReveal = .{},
    /// Live braille spinner frame when loading and spinner motion is active.
    loading_spinner: ?[]const u8 = null,

    pub fn providerFilter(self: ModelMenuProjection) ?[]const u8 {
        return menu_models.tabFilter(self.tabs, self.provider_index);
    }

    pub fn defaultRowVisible(self: ModelMenuProjection) bool {
        return menu_models.defaultRowMatches(self.default_row, self.providerFilter(), self.query, self.locale);
    }

    pub fn filteredItemCount(self: ModelMenuProjection) usize {
        return @intFromBool(self.defaultRowVisible()) +
            menu_models.modelMenuFilteredItemCount(self.items, self.providerFilter(), self.query);
    }

    /// Catalog row at `display_index`; null for the Default row.
    pub fn itemAt(self: ModelMenuProjection, display_index: usize) ?*const menu_models.ModelMenuItem {
        const default_visible = self.defaultRowVisible();
        if (default_visible and display_index == 0) return null;
        return menu_models.modelMenuItemAt(self.items, self.providerFilter(), self.query, display_index - @intFromBool(default_visible));
    }

    pub fn isCurrent(self: ModelMenuProjection, item: menu_models.ModelMenuItem) bool {
        const current = self.current_model orelse return item.active;
        if (current.len == 0) return false;
        if (item.active and std.mem.eql(u8, current, item.id)) return true;
        return item.provider.len > 0 and current.len > item.provider.len and
            current[item.provider.len] == '/' and std.mem.startsWith(u8, current, item.provider) and
            std.mem.eql(u8, current[item.provider.len + 1 ..], item.id);
    }
};

pub const McpMenuProjection = struct {
    state: mcp_menu_state.State = .{},
    servers: []const mcp_health.ServerSnapshot = &.{},
    tools: []const []const u8 = &.{},
    resources: []const mcp_runtime.ResourceSummary = &.{},
    resource_templates: []const mcp_runtime.ResourceSummary = &.{},
    prompts: []const mcp_runtime.PromptSummary = &.{},
    configuration_issues: []const mcp_health.ConfigurationIssue = &.{},
    preview: ?[]const u8 = null,
    feedback: ?[]const u8 = null,
    add_name: []const u8 = "",
    add_target: []const u8 = "",
    add_arguments: []const u8 = "",
    add_draft: []const u8 = "",
    arguments: []const menu_models.MenuArgumentField = &.{},
    argument_draft: []const u8 = "",
    /// Selection tween tint for the selected row this frame.
    selection_tint: selection_motion.Tint = .{},
    /// Header ink-wash reveal on panel open or tab switch.
    panel_reveal: selection_motion.PanelReveal = .{},
    /// Live braille spinner frame while loading.
    loading_spinner: ?[]const u8 = null,

    pub fn itemCount(self: McpMenuProjection) usize {
        return switch (self.state.section) {
            .servers => self.servers.len,
            .tools => countMatchingTools(self.tools, self.state.queryText()),
            .resources => countMatchingResources(
                self.resources,
                self.resource_templates,
                self.state.queryText(),
            ),
            .prompts => countMatchingPrompts(self.prompts, self.state.queryText()),
        };
    }

    pub fn selectedServer(self: McpMenuProjection) ?*const mcp_health.ServerSnapshot {
        if (self.state.selected_server_index >= self.servers.len) return null;
        return &self.servers[self.state.selected_server_index];
    }

    pub fn resourceAt(self: McpMenuProjection, index: usize) ?*const mcp_runtime.ResourceSummary {
        var matched: usize = 0;
        const query = self.state.queryText();
        for (self.resources) |*item| {
            if (!resourceMatches(item.*, query)) continue;
            if (matched == index) return item;
            matched += 1;
        }
        for (self.resource_templates) |*item| {
            if (!resourceMatches(item.*, query)) continue;
            if (matched == index) return item;
            matched += 1;
        }
        return null;
    }

    pub fn toolAt(self: McpMenuProjection, index: usize) ?[]const u8 {
        var matched: usize = 0;
        const query = self.state.queryText();
        for (self.tools) |item| {
            if (!matches(item, query)) continue;
            if (matched == index) return item;
            matched += 1;
        }
        return null;
    }

    pub fn promptAt(self: McpMenuProjection, index: usize) ?*const mcp_runtime.PromptSummary {
        var matched: usize = 0;
        const query = self.state.queryText();
        for (self.prompts) |*item| {
            if (!promptMatches(item.*, query)) continue;
            if (matched == index) return item;
            matched += 1;
        }
        return null;
    }
};

fn matches(text: []const u8, query: []const u8) bool {
    return mcp_menu_state.textMatchesQuery(text, query);
}

fn countMatchingTools(items: []const []const u8, query: []const u8) usize {
    var count: usize = 0;
    for (items) |item| count += @intFromBool(matches(item, query));
    return count;
}

fn resourceMatches(item: mcp_runtime.ResourceSummary, query: []const u8) bool {
    return matches(item.uri, query) or
        matches(item.name, query) or
        (item.title != null and matches(item.title.?, query)) or
        (item.description != null and matches(item.description.?, query));
}

fn countMatchingResources(
    resources: []const mcp_runtime.ResourceSummary,
    templates: []const mcp_runtime.ResourceSummary,
    query: []const u8,
) usize {
    var count: usize = 0;
    for (resources) |item| count += @intFromBool(resourceMatches(item, query));
    for (templates) |item| count += @intFromBool(resourceMatches(item, query));
    return count;
}

fn promptMatches(item: mcp_runtime.PromptSummary, query: []const u8) bool {
    return matches(item.name, query) or
        (item.title != null and matches(item.title.?, query)) or
        (item.description != null and matches(item.description.?, query));
}

fn countMatchingPrompts(items: []const mcp_runtime.PromptSummary, query: []const u8) usize {
    var count: usize = 0;
    for (items) |item| count += @intFromBool(promptMatches(item, query));
    return count;
}

pub const SessionMenuProjection = struct {
    active: bool = false,
    load_state: session_catalog.LoadState = .loading,
    summaries: []const session_store.SessionSummary = &.{},
    has_more: bool = false,
    loading_more: bool = false,
    scope: session_catalog.Scope = .current_workspace,
    selected_index: usize = 0,
    window_start: usize = 0,
    query: []const u8 = "",
    /// RPC results already match `query`; display it without filtering again.
    host_filtered: bool = false,
    now_ms: i64 = 0,
    selection_failure: ?session_catalog.ResumeFailure = null,
    /// Selection tween tint for the selected row this frame.
    selection_tint: selection_motion.Tint = .{},
    /// Header ink-wash reveal on panel open or tab switch.
    panel_reveal: selection_motion.PanelReveal = .{},
    /// Live braille spinner frame while loading.
    loading_spinner: ?[]const u8 = null,

    pub fn filteredItemCount(self: SessionMenuProjection) usize {
        if (self.host_filtered) return self.summaries.len;
        return session_catalog.filteredCount(self.summaries, self.query);
    }

    pub fn navigationItemCount(self: SessionMenuProjection) usize {
        return self.filteredItemCount() + @intFromBool(self.has_more);
    }

    pub fn isLoadMoreIndex(self: SessionMenuProjection, display_index: usize) bool {
        return self.has_more and display_index == self.filteredItemCount();
    }

    pub fn itemAt(self: SessionMenuProjection, display_index: usize) ?*const session_store.SessionSummary {
        if (self.host_filtered) return if (display_index < self.summaries.len) &self.summaries[display_index] else null;
        return session_catalog.summaryAt(self.summaries, self.query, display_index);
    }
};

pub const HelpMenuProjection = struct {
    locale: i18n.Locale = .en,
    active: bool = false,
    category: ?command_specs.SlashPresentationCategory = null,
    registry: command_specs.SlashRegistry = .{},
    selected_index: usize = 0,
    window_start: usize = 0,
    query: []const u8 = "",
    /// Selection tween tint for the selected row this frame.
    selection_tint: selection_motion.Tint = .{},
    /// Header ink-wash reveal on panel open or category switch.
    panel_reveal: selection_motion.PanelReveal = .{},

    pub fn filteredItemCount(self: HelpMenuProjection) usize {
        return command_specs.helpCatalogCountForCategory(self.registry, self.category, self.query, self.locale);
    }

    pub fn itemAt(self: HelpMenuProjection, display_index: usize) ?*const command_specs.SlashSpec {
        return command_specs.helpCatalogSpecAtForCategory(self.registry, self.category, self.query, display_index, self.locale);
    }
};

pub const SettingsMenuProjection = struct {
    active: bool = false,
    category: settings_catalog.Category = .all,
    selected_index: usize = 0,
    window_start: usize = 0,
    preview_option: ?usize = null,
    snapshot: settings_catalog.Snapshot = .{},
    query: []const u8 = "",
    models: ModelMenuProjection = .{},
    /// Selection tween tint for the selected row this frame.
    selection_tint: selection_motion.Tint = .{},
    /// Header ink-wash reveal on panel open or category switch.
    panel_reveal: selection_motion.PanelReveal = .{},

    pub fn filteredItemCount(self: SettingsMenuProjection) usize {
        return settings_catalog.filteredCount(self.snapshot, self.category, self.query);
    }

    pub fn itemAt(self: SettingsMenuProjection, display_index: usize) ?settings_catalog.Item {
        return settings_catalog.itemAt(self.snapshot, self.category, self.query, display_index);
    }

    pub fn selectedItem(self: SettingsMenuProjection) ?settings_catalog.Item {
        const count = self.filteredItemCount();
        if (!self.active or count == 0) return null;
        return self.itemAt(self.selected_index % count);
    }

    /// True when the selected row previews described options before applying.
    pub fn selectedHasDescribedOptions(self: SettingsMenuProjection) bool {
        const item = self.selectedItem() orelse return false;
        return settings_catalog.hasDescribedOptions(item.id);
    }
};

pub const UsageMenuProjection = struct {
    active: bool = false,
    scope: usage_report.Scope = .days_30,
    selected_model: usize = 0,
    expanded_model: ?usize = null,
    model_window_start: usize = 0,
    snapshot: ?*const usage_report.Snapshot = null,
    refresh_error: ?[]const u8 = null,
    context: ?struct { used: u64, capacity: u32 } = null,
    panel_reveal: selection_motion.PanelReveal = .{},
    loading_spinner: ?[]const u8 = null,
    bar_fill_permille: ?u16 = null,
};

pub fn usageMenuProjection(
    menu: *const usage_menu.State,
) UsageMenuProjection {
    return .{
        .active = menu.active,
        .scope = menu.scope(),
        .selected_model = menu.selected_model,
        .expanded_model = menu.expanded_model,
        .model_window_start = menu.model_window_start,
        .snapshot = if (menu.snapshot) |*snapshot| snapshot else null,
        .refresh_error = menu.refresh_error,
    };
}

pub const WorkspaceMenuProjection = struct {
    active: bool = false,
    selected_row: usize = 0,
    primary_directory: []const u8 = "",
    saved_suppressed: bool = false,
    entries: []const workspace_access.Entry = &.{},
    panel_reveal: selection_motion.PanelReveal = .{},
};

pub fn workspaceMenuProjection(
    menu: *const workspace_menu.State,
    primary_directory: []const u8,
    access: *const workspace_access.WorkspaceAccess,
) WorkspaceMenuProjection {
    return .{
        .active = menu.active,
        .selected_row = menu.selectedRow(access.entries) orelse 0,
        .primary_directory = primary_directory,
        .saved_suppressed = access.saved_suppressed,
        .entries = access.entries,
    };
}

pub const CompactCommandMenuProjection = union(enum) {
    usage: UsageMenuProjection,
    workspace: WorkspaceMenuProjection,
};

pub fn settingsMenuProjection(
    menu: *const settings_catalog.Menu,
    snapshot: settings_catalog.Snapshot,
    query: []const u8,
) SettingsMenuProjection {
    return .{
        .active = menu.active,
        .category = menu.category,
        .selected_index = menu.selected_index,
        .window_start = menu.window_start,
        .preview_option = menu.preview_option,
        .snapshot = snapshot,
        .query = query,
    };
}

pub fn helpMenuProjection(
    menu: *const command_specs.HelpMenu,
    registry: command_specs.SlashRegistry,
    query: []const u8,
    locale: i18n.Locale,
) HelpMenuProjection {
    return .{
        .locale = locale,
        .active = menu.active,
        .category = menu.category,
        .registry = registry,
        .selected_index = menu.selected_index,
        .window_start = menu.window_start,
        .query = query,
    };
}

pub fn skillsMenuProjection(skills: *const skill_runtime.Runtime) SkillsMenuProjection {
    return .{
        .active = skills.menuVisible(),
        .items = skills.items,
        .actual_indices = skills.menu_index.actual_indices.items,
        .index_ready = skills.menu_index_ready,
        .source_filter = skills.menu.source_filter,
        .selected_index = skills.menu.selected_index,
        .window_start = skills.menu.window_start,
        .query = skills.menu.query(),
    };
}

pub fn modelMenuProjection(menu: *const menu_models.ModelMenu, locale: i18n.Locale) ModelMenuProjection {
    return .{
        .active = menu.active,
        .load_state = menu.load_state,
        .loading = menu.loading,
        .catalog_state = menu.catalog_state,
        .items = menu.items.items,
        .provider_index = menu.provider_index,
        .selected_index = menu.selected_index,
        .window_start = menu.window_start,
        .query = menu.query(),
        .tabs = menu.tabs.items,
        .default_row = menu.default_row,
        .locale = locale,
    };
}

const max_static_status_activity_rows: u16 = 3;

pub const RenderContext = struct {
    slash_registry: command_specs.SlashRegistry = .{},
    stream: StreamState,
    compaction: @import("../../core/output/compaction_activity.zig").Snapshot = .{},
    pending_prompt_activity: bool = false,
    pending_prompt_correction: bool = false,
    pending_prompt_auth: bool = false,
    completed_assistant_presentation_tail: bool = false,
    // Pacer emitting visible text, including the post-finish tail drain.
    writing_response: bool = false,
    has_api_key: bool,
    model: []const u8,
    /// Presentation locale for translated footer chrome.
    locale: i18n.Locale = .en,
    pending_images: []const types.ImageAttachment = &.{},
    composer_visible: bool = true,
    permission_mode: types.PermissionMode = .ask,
    /// Queued same-turn steering, oldest first, delivered at the next model step.
    steering_messages: []const []const u8 = &.{},
    /// Queued after-turn messages, oldest first, delivered when the turn would end.
    follow_up_messages: []const []const u8 = &.{},
    /// Frame cache of both pending queues' layouts; recomputed when stale.
    pending_layouts: PendingLayouts = .{},
    /// Styled live progress panel rows, painted above the pending queue.
    progress_panel_rows: []const []const u8 = &.{},
    /// Running call or code-writing state and the planner step for the
    /// turn status row. Borrowed for one frame.
    turn_status: activity_status.TurnStatus = .{},
    fast_indicator_active: bool = false,
    effort: types.ReasoningEffort = .auto,
    model_supports_effort: bool = false,
    ctrl_c_pending: bool = false,
    now_ms: i64 = 0,
    model_query_active: bool = false,
    model_picker_stage: picker_state.ModelPickerStage = .model,
    model_completions_loading: bool = false,
    model_completions_failed: bool = false,
    model_completions: []const []const u8 = &.{},
    model_completion_index: usize = 0,
    model_completion_window_start: usize = 0,
    model_completion_anchor: usize = 0,
    provider_query_active: bool = false,
    provider_picker_completions: []const []const u8 = &.{},
    /// Parallel to `provider_picker_completions`; an empty entry renders no annotation.
    provider_picker_annotations: []const []const u8 = &.{},
    provider_picker_completion_index: usize = 0,
    provider_picker_completion_window_start: usize = 0,
    provider_picker_completion_anchor: usize = 0,
    file_query_active: bool = false,
    file_completions: []const file_index.SearchResult = &.{},
    file_completion_index: usize = 0,
    file_completion_has_selection: bool = true,
    file_completion_status: ?[]const u8 = null,
    file_completion_window_start: usize = 0,
    file_completion_anchor: usize = 0,
    file_completions_loading: bool = false,
    file_completions_failed: bool = false,
    inline_completion_suffix: []const u8 = "",
    skills_menu: SkillsMenuProjection = .{},
    mcp_menu: McpMenuProjection = .{},
    help_menu: HelpMenuProjection = .{},
    settings_menu: SettingsMenuProjection = .{},
    model_menu: ModelMenuProjection = .{},
    session_menu: SessionMenuProjection = .{},
    session_navigation: ?*const @import("../../core/session/session_navigation.zig").State = null,
    usage_menu: UsageMenuProjection = .{},
    workspace_menu: WorkspaceMenuProjection = .{},
    danger_status: []const u8 = "",
    danger_status_compact: []const u8 = "",
    esc_clear_armed: bool = false,
    esc_interrupt_armed: bool = false,
    question: ?question_prompt.Projection = null,
    statusline: ui_render.StatuslineItems = .{},
    activity: ActivityProjection = .none,
    transcript_depth: transcript_presentation.Depth = .inline_mode,
    /// Ctrl+O hint row: the live keys, a pending cancel confirmation, and
    /// the presented entry position.
    transcript_viewer: @import("transcript_viewer_presentation.zig").Hint = .{},
    /// Background work the footer advertises: root turns, running subagent
    /// children, and the active session review summed with their Ctrl+O
    /// entry, background terminals alone as a bare count.
    background: @import("../../core/terminal/ui_projection.zig").BackgroundStatus = .{},
    /// The hint row's background label carries the background ring, sampled
    /// from `selection.sample`. Set by the frame's motion states only while
    /// the root is idle and no decision owns the footer. The footer label is
    /// the ring's only surface; the status band keeps static glyphs.
    background_ring: bool = false,
    /// True when no higher-priority live indicator owns motion, allowing an
    /// active loading catalog picker to animate its braille spinner.
    picker_spinner_allowed: bool = false,
    input: *const InputRuntime,
    /// Selection tweens this frame paints; read once from the frame's sample.
    selection: selection_motion.Frame = .{},
};

pub fn activeCompactCommandMenu(ctx: RenderContext) ?CompactCommandMenuProjection {
    if (ctx.usage_menu.active) {
        var usage = ctx.usage_menu;
        if (usage.scope == .session) {
            if (ctx.statusline.context_total) |capacity| {
                if (capacity > 0) usage.context = .{ .used = ctx.statusline.context_used, .capacity = capacity };
            }
        }
        return .{ .usage = usage };
    }
    if (ctx.workspace_menu.active) return .{ .workspace = ctx.workspace_menu };
    return null;
}

pub const pending_composer_gap_rows: u16 = 1;
/// Separates the queue from live band or progress rows above it, so queued
/// messages never read as output of the running tool.
pub const pending_panel_gap_rows: u16 = 1;
pub const pending_group_header_rows: u16 = 1;
pub const max_pending_message_rows: u16 = 2;
/// The dotted rail every queued preview row starts with.
pub const pending_rail = "┋ ";
pub const pending_rail_cells: u16 = 2;

/// Pending queues in delivery order: steering joins the running turn at its
/// next model step; follow-ups join only when the turn would otherwise end.
pub const PendingGroup = enum { steering, follow_up };
pub const pending_groups = [_]PendingGroup{ .steering, .follow_up };

pub const PendingMessageLayout = struct {
    rows: [max_pending_message_rows][]const u8 = @splat(""),
    row_count: u16 = 0,
    /// One-based position within its group, painted as `N. ` on the first row.
    ordinal: usize = 1,
    content_width: u16,
    truncated: bool = false,
};

/// Layouts of both queues at `max_pending_message_rows`, borrowed for one
/// frame by reservation, measurement, and painting.
pub const PendingLayouts = struct {
    steering: []const []const u8 = &.{},
    follow_up: []const []const u8 = &.{},
    width: u16 = 0,
    /// Steering layouts followed by follow-up layouts.
    items: []const PendingMessageLayout = &.{},
};

pub fn pendingMessages(ctx: RenderContext, group: PendingGroup) []const []const u8 {
    return switch (group) {
        .steering => ctx.steering_messages,
        .follow_up => ctx.follow_up_messages,
    };
}

/// Cells of the `N. ` ordinal prefix; continuation rows indent by the same width.
fn pendingOrdinalCells(ordinal: usize) u16 {
    var cells: u16 = 2;
    var rest = ordinal;
    while (true) {
        cells += 1;
        rest /= 10;
        if (rest == 0) return cells;
    }
}

fn pending_unit_width(raw: []const u8) usize {
    var width: usize = 0;
    var safe_start: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        const rune = display_width.decodeNextRune(raw, index);
        const end = index + rune.len;
        if (!text_utils.isTerminalSafe(raw[index..end])) {
            width += display_width.visibleWidth(raw[safe_start..index]);
            width += text_utils.terminalSafeVisibleWidth(raw[index..end]);
            safe_start = end;
        }
        index = end;
    }
    return width + display_width.visibleWidth(raw[safe_start..]);
}

/// Lays out one queued message as `┋ N. first row` plus an aligned second
/// row. Borrows at most two visible row slices; measurement and painting share
/// this layout.
pub fn pending_message_layout(
    message: []const u8,
    ordinal: usize,
    width: u16,
    row_limit: u16,
) PendingMessageLayout {
    var layout: PendingMessageLayout = .{
        .ordinal = ordinal,
        .content_width = width -| pending_rail_cells -| pendingOrdinalCells(ordinal),
    };
    const limit = @min(row_limit, max_pending_message_rows);
    var offset: usize = 0;
    while (layout.row_count < limit) {
        const start = offset;
        var cells: usize = 0;
        var ellipsis_end = start;
        var last_space: ?usize = null;
        while (offset < message.len and message[offset] != '\n' and message[offset] != '\r') {
            const unit = display_width.displayUnitAt(message, offset);
            const raw = message[offset .. offset + unit.byte_len];
            const unit_width = if (message[offset] == '\t')
                1
            else if (text_utils.isTerminalSafe(raw))
                unit.cell_width
            else
                pending_unit_width(raw);
            if (unit_width > layout.content_width - cells) break;
            if (message[offset] == ' ' or message[offset] == '\t') last_space = offset;
            cells += unit_width;
            offset += unit.byte_len;
            if (cells < layout.content_width) ellipsis_end = offset;
        }
        var end = offset;
        const soft_separator = offset < message.len and (message[offset] == ' ' or message[offset] == '\t');
        if (soft_separator) {
            while (offset < message.len and (message[offset] == ' ' or message[offset] == '\t')) offset += 1;
        }
        const hard_break = offset < message.len and (message[offset] == '\n' or message[offset] == '\r');
        if (hard_break) {
            const cr = message[offset] == '\r';
            offset += 1;
            if (cr and offset < message.len and message[offset] == '\n') offset += 1;
        } else if (!soft_separator and offset < message.len) {
            if (last_space) |space| {
                if (space > start) {
                    end = space;
                    offset = space + 1;
                }
            }
        }
        layout.rows[layout.row_count] = message[start..end];
        layout.row_count += 1;
        if (offset == message.len) break;
        if (layout.row_count == limit or (!hard_break and end == start)) {
            layout.rows[layout.row_count - 1] = message[start..@min(end, ellipsis_end)];
            layout.truncated = true;
            break;
        }
    }
    return layout;
}

/// Lays out both pending queues once per frame. Caller owns `items`.
pub fn pending_layouts_for_frame(
    alloc: std.mem.Allocator,
    steering: []const []const u8,
    follow_up: []const []const u8,
    width: u16,
) !PendingLayouts {
    if (steering.len == 0 and follow_up.len == 0) return .{};
    const items = try alloc.alloc(PendingMessageLayout, steering.len + follow_up.len);
    for (steering, items[0..steering.len], 1..) |message, *item, ordinal| {
        item.* = pending_message_layout(message, ordinal, width, max_pending_message_rows);
    }
    for (follow_up, items[steering.len..], 1..) |message, *item, ordinal| {
        item.* = pending_message_layout(message, ordinal, width, max_pending_message_rows);
    }
    return .{ .steering = steering, .follow_up = follow_up, .width = width, .items = items };
}

/// Layout of one queued message at `max_pending_message_rows`, reusing the
/// frame cache when it was built for these queues and width.
pub fn pending_message_layout_at(ctx: RenderContext, group: PendingGroup, index: usize, width: u16) PendingMessageLayout {
    const cached = ctx.pending_layouts;
    if (cached.width == width and
        cached.steering.ptr == ctx.steering_messages.ptr and
        cached.steering.len == ctx.steering_messages.len and
        cached.follow_up.ptr == ctx.follow_up_messages.ptr and
        cached.follow_up.len == ctx.follow_up_messages.len)
    {
        return cached.items[if (group == .follow_up) cached.steering.len + index else index];
    }
    return pending_message_layout(pendingMessages(ctx, group)[index], index + 1, width, max_pending_message_rows);
}

fn pendingGroupRows(messages: []const []const u8, width: u16) u16 {
    if (messages.len == 0) return 0;
    var rows: u16 = pending_group_header_rows;
    for (messages, 1..) |message, ordinal| {
        rows +|= pending_message_layout(message, ordinal, width, max_pending_message_rows).row_count;
    }
    return rows;
}

/// Uncached requested rows of the grouped pending area, including its
/// composer gap. Matches `pendingBannerRows` for the same queues.
pub fn pendingBannerRowsForMessages(
    steering: []const []const u8,
    follow_up: []const []const u8,
    width: u16,
) u16 {
    const rows = pendingGroupRows(steering, width) +| pendingGroupRows(follow_up, width);
    return if (rows == 0) 0 else rows +| pending_composer_gap_rows;
}

/// Rows above the composer: the live progress panel plus the grouped
/// pending area, sharing one trailing composer gap.
pub fn pendingBannerRows(ctx: RenderContext, width: u16) u16 {
    var pending_rows: u16 = 0;
    for (pending_groups) |group| {
        const messages = pendingMessages(ctx, group);
        if (messages.len == 0) continue;
        pending_rows +|= pending_group_header_rows;
        for (0..messages.len) |index| {
            pending_rows +|= pending_message_layout_at(ctx, group, index, width).row_count;
        }
    }
    if (pending_rows > 0) pending_rows +|= pending_composer_gap_rows;
    return progressPanelBannerRows(ctx.progress_panel_rows.len, pending_rows);
}

pub fn progressPanelBannerRows(panel_rows: usize, pending_rows: u16) u16 {
    if (panel_rows == 0) return pending_rows;
    const panel: u16 = @intCast(@min(panel_rows, std.math.maxInt(u16) - 1));
    return panel +| if (pending_rows > 0) pending_panel_gap_rows +| pending_rows else pending_composer_gap_rows;
}

test "pending preview layout retains prefix slices at row boundaries" {
    const cases = [_]struct { text: []const u8, width: u16, first: []const u8, second: []const u8, truncated: bool }{
        .{ .text = "first\r\nsecond\nthird", .width = 20, .first = "first", .second = "second", .truncated = true },
        .{ .text = "abcdefghij", .width = 4, .first = "abcd", .second = "efg", .truncated = true },
        .{ .text = "abcd\nefgh", .width = 4, .first = "abcd", .second = "efgh", .truncated = false },
        .{ .text = "one two three", .width = 7, .first = "one two", .second = "three", .truncated = false },
        .{ .text = "abc \ndef", .width = 3, .first = "abc", .second = "def", .truncated = false },
        .{ .text = "界海語", .width = 3, .first = "界", .second = "海", .truncated = true },
        .{ .text = "first\n\nthird", .width = 20, .first = "first", .second = "", .truncated = true },
    };
    for (cases) |case| {
        // `┋ ` plus `1. ` take five cells ahead of the content.
        const layout = pending_message_layout(case.text, 1, case.width + 5, 2);
        try std.testing.expectEqual(case.width, layout.content_width);
        try std.testing.expectEqual(@as(u16, 2), layout.row_count);
        try std.testing.expectEqualStrings(case.first, layout.rows[0]);
        try std.testing.expectEqualStrings(case.second, layout.rows[1]);
        try std.testing.expectEqual(case.truncated, layout.truncated);
    }
    try std.testing.expectEqual(@as(u16, 3), pendingOrdinalCells(9));
    try std.testing.expectEqual(@as(u16, 4), pendingOrdinalCells(10));
    try std.testing.expectEqual(@as(u16, 14), pending_message_layout("x", 10, 20, 2).content_width);
}

pub fn activityProjectionRows(projection: ActivityProjection, cols: u16) u16 {
    return switch (projection) {
        .turn_thinking => |thinking| if (thinking.tone == .thinking)
            1
        else
            shimmer_runtime.statusRowCount(thinking.label, cols, max_static_status_activity_rows),
        .none, .tool_slot => 1,
    };
}

pub fn frameOwnedActivityProjection(
    buf: []u8,
    shell: *TranscriptRuntime,
    ctx: RenderContext,
    approval: ?approval_prompt.Projection,
) ActivityProjection {
    if (approval != null or ctx.question != null) return .none;
    const compaction = activity_status.compactionProjection(buf, ctx.compaction, ctx.stream, ctx.now_ms, ctx.locale);
    if (compaction == .none and !ctx.stream.active and ctx.pending_prompt_auth) {
        return .{ .turn_thinking = .{ .label = footer_text.text(ctx.locale, .awaiting_auth), .tone = .neutral } };
    }
    if (compaction == .none and !ctx.stream.active and ctx.pending_prompt_activity) {
        return .{ .turn_thinking = .{ .label = if (ctx.pending_prompt_correction) footer_text.text(ctx.locale, .checking_prompt) else footer_text.text(ctx.locale, .thinking) } };
    }
    if (compaction == .none and shell.lifecycle_state.desktopControlActive()) {
        return .{ .turn_thinking = .{ .label = footer_text.text(ctx.locale, .controlling_desktop), .tone = .neutral } };
    }
    switch (ctx.activity) {
        .none, .tool_slot => {},
        .turn_thinking => |thinking| {
            if (thinking.tone != .thinking) return ctx.activity;
        },
    }
    if (compaction != .none) return compaction;
    return turnActivityProjection(buf, shell, ctx);
}

/// Origin of the elapsed counter the frame's activity label shows; drives the
/// once-per-second refresh under reduced motion.
pub fn frameActivityClockOrigin(ctx: RenderContext) ?i64 {
    if (ctx.compaction.operation) |op| {
        if (op.active() and op.visible(ctx.now_ms)) {
            return activity_status.activityClockOrigin(activity_status.compactionClock(ctx.stream, op), ctx.now_ms);
        }
    }
    if (!ctx.stream.active) return null;
    return activity_status.activityClockOrigin(ctx.stream, ctx.now_ms);
}

fn turnActivityProjection(
    buf: []u8,
    shell: *TranscriptRuntime,
    ctx: RenderContext,
) ActivityProjection {
    if (!ctx.stream.active) {
        if (!ctx.writing_response and !ctx.completed_assistant_presentation_tail) return .none;
        return .{ .turn_thinking = .{
            .label = activity_status.completed_turn_label,
            .tone = .neutral,
        } };
    }

    var visible_stream = ctx.stream;
    visible_stream.last_activity_kind = null;
    var status = ctx.turn_status;
    status.locale = ctx.locale;
    // Once armed, the hint row asks for the confirming press instead.
    status.interrupt_hint = !ctx.esc_interrupt_armed;
    if (activity_status.buildTurnStatusLabel(buf, visible_stream, status, ctx.now_ms, shell.layout.cols)) |label| {
        return .{ .turn_thinking = .{ .label = label } };
    }
    return .{ .turn_thinking = .{
        .label = footer_text.text(ctx.locale, .thinking),
    } };
}

pub fn activityFallbackLabel(projection: ActivityProjection) []const u8 {
    return switch (projection) {
        .none, .tool_slot => "",
        .turn_thinking => |thinking| thinking.label,
    };
}

test "static turn status wraps at word boundaries" {
    const label = "⚠ aaaaaaaa bbbbbbbbbbb";
    const projection: ActivityProjection = .{ .turn_thinking = .{
        .label = label,
        .tone = .danger,
    } };

    try std.testing.expectEqual(@as(u16, 3), activityProjectionRows(projection, 12));
    try std.testing.expectEqual(@as(u16, 1), activityProjectionRows(projection, 30));
}
