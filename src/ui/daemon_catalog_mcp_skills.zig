//! `/mcp` and `/skills` catalog surfaces over host-owned MCP and skills state.
//! Navigation, filters, and form drafts are client-local; catalogs, previews,
//! completions, and every mutation come from `_reirin/mcp/*` and
//! `_reirin/skills/list`. Keys follow the in-process menus exactly.
const std = @import("std");
const input_action = @import("../core/input/input_action.zig");
const input_limits = @import("../core/input/paste_framing.zig").default_input_limits;
const mcp_menu_state = @import("../core/mcp/menu_state.zig");
const mcp_health = @import("../core/mcp/health.zig");
const mcp_runtime = @import("../core/mcp/mcp_runtime.zig");
const resource_template = @import("../core/mcp/resource_template.zig");
const menu_models = @import("../core/output/menu_models.zig");
const skill_runtime = @import("../core/skills/skill_runtime.zig");
const list_window = @import("../core/shared/list_window.zig");
const auth_messages = @import("../core/i18n/messages/app_auth.zig");
const input_messages = @import("../core/i18n/messages/app_input.zig");
const app_locale = @import("../core/app/app_locale.zig");
const render_input = @import("footer/render_input.zig");
const mcp_menu_presentation = @import("footer/mcp_menu_presentation.zig");
const skills_menu_presentation = @import("footer/skills_menu_presentation.zig");
const catalogs = @import("daemon_catalogs.zig");
const io_mod = @import("../core/shared/io.zig");
const telemetry = @import("../core/telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Owned = std.json.Parsed(Value);

/// Long-poll bound for live server health while the MCP menu is open.
const health_wait_ms: u64 = 1000;

pub const Surface = enum { mcp, skills };

// ---------------------------------------------------------------------------
// Skills

/// Host skills catalog. Survives menu close so inline `$`/`/` completion can
/// project it without opening a surface.
const SkillCatalog = struct {
    arena: ?std.heap.ArenaAllocator = null,
    items: []skill_runtime.Skill = &.{},

    fn deinit(self: *SkillCatalog) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    /// Replaces the catalog from `{skills:[{name,description,path,source}]}`.
    /// Entries with an unknown source are skipped rather than mislabelled.
    fn install(self: *SkillCatalog, alloc: Allocator, result: Value) !void {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        const list = array(field(result, "skills")) orelse &.{};
        var items: std.ArrayList(skill_runtime.Skill) = .empty;
        try items.ensureTotalCapacity(a, list.len);
        for (list) |entry| {
            const name = string(field(entry, "name")) orelse continue;
            const source = std.meta.stringToEnum(skill_runtime.SkillSource, string(field(entry, "source")) orelse "") orelse continue;
            items.appendAssumeCapacity(.{
                .name = try a.dupe(u8, name),
                .description = try a.dupe(u8, string(field(entry, "description")) orelse ""),
                .path = try a.dupe(u8, string(field(entry, "path")) orelse ""),
                .source = source,
            });
        }
        self.deinit();
        self.arena = arena;
        self.items = items.items;
    }
};

/// `/skills` selection state; the borrowed composer is the query.
const SkillMenu = struct {
    source_filter: skill_runtime.SkillMenuSourceFilter = .all,
    selected_index: usize = 0,
    window_start: usize = 0,
    query_hash: u64 = 0,

    fn count(self: SkillMenu, items: []const skill_runtime.Skill, query: []const u8) usize {
        return skill_runtime.skillMenuFilterQueryCount(items, self.source_filter, query);
    }

    /// Clamps at both ends, like the in-process menu.
    fn move(self: *SkillMenu, item_count: usize, delta: i32, visible_rows: u16) void {
        if (item_count == 0) return;
        const current: i64 = @intCast(self.selected_index % item_count);
        const next = std.math.clamp(current + delta, 0, @as(i64, @intCast(item_count)) - 1);
        self.selected_index = @intCast(next);
        self.window_start = list_window.updateEdgeStart(self.window_start, item_count, self.selected_index, @max(visible_rows, 1));
    }

    /// Tab order wraps over `skill_menu_source_filters`.
    fn cycle(self: *SkillMenu, delta: i32) void {
        const filters = skill_runtime.skill_menu_source_filters;
        const current = for (filters, 0..) |filter, index| {
            if (filter == self.source_filter) break index;
        } else 0;
        const n: i64 = filters.len;
        const next = @mod(@as(i64, @intCast(current)) + delta, n);
        self.source_filter = filters[@intCast(next)];
        self.selected_index = 0;
        self.window_start = 0;
    }

    /// A changed query restarts selection at the best match.
    fn sync_query(self: *SkillMenu, query: []const u8) void {
        const hash = std.hash.Wyhash.hash(0, query);
        if (hash == self.query_hash) return;
        self.query_hash = hash;
        self.selected_index = 0;
        self.window_start = 0;
    }
};

// ---------------------------------------------------------------------------
// MCP

/// One host response with the typed slices derived from it in its arena.
const Catalog = struct {
    owned: ?Owned = null,

    fn arena(self: *Catalog) Allocator {
        return self.owned.?.arena.allocator();
    }

    fn reset(self: *Catalog) void {
        if (self.owned) |*owned| owned.deinit();
        self.* = .{};
    }

    fn adopt(self: *Catalog, alloc: Allocator, value: Value) !void {
        const next = try own(alloc, value);
        self.reset();
        self.owned = next;
    }
};

const Servers = struct {
    catalog: Catalog = .{},
    items: []mcp_health.ServerSnapshot = &.{},
    issues: []mcp_health.ConfigurationIssue = &.{},
    revision: ?[]const u8 = null,

    fn deinit(self: *Servers) void {
        self.catalog.reset();
        self.* = .{};
    }
};

const Effect = enum { catalog, preview, completion, action };

const Pending = struct {
    id: u64,
    generation: u64,
    effect: Effect,
    section: mcp_menu_state.Section = .servers,
    argument_index: usize = 0,
    action: ?mcp_menu_state.Action = null,
};

/// The host's startup trust choice for one pending project server, shown as
/// main's inline `[1] approve  [2] approve all  [3] reject  [esc]` prompt.
/// It owns input only while no other surface does.
const ProjectPrompt = struct {
    interaction: []u8,
    server: []u8,
    presented: bool = false,

    fn deinit(self: *ProjectPrompt, alloc: Allocator) void {
        alloc.free(self.interaction);
        alloc.free(self.server);
    }
};

/// A confirm-set action this menu sent. The host echoes `token` (the
/// action's `intent_id`) as the confirmation's `menu_intent_id`, so the menu
/// recognises its own confirmation even when the interaction reaches the
/// snapshot before the action reply. Lives until the reply names no
/// confirmation, the request fails, the next confirm-set action replaces it,
/// or the menu closes; a stale token never matches another interaction.
const Intent = struct {
    token: [32]u8,
    /// The action request until its reply arrives.
    request: ?u64 = null,
    /// The confirmation is shown, answered, or declined; never adopted twice.
    adopted: bool = false,
};

const AddForm = struct {
    name: std.ArrayList(u8) = .empty,
    target: std.ArrayList(u8) = .empty,
    arguments: std.ArrayList(u8) = .empty,

    fn deinit(self: *AddForm, alloc: Allocator) void {
        self.name.deinit(alloc);
        self.target.deinit(alloc);
        self.arguments.deinit(alloc);
        self.* = .{};
    }

    fn set(self: *AddForm, alloc: Allocator, index: usize, bytes: []const u8) !void {
        const target = switch (index) {
            0 => &self.name,
            1 => &self.target,
            2 => &self.arguments,
            else => return error.McpMenuInvalidField,
        };
        target.clearRetainingCapacity();
        try target.appendSlice(alloc, bytes);
    }
};

const McpMenu = struct {
    menu: mcp_menu_state.State = .{},
    servers: Servers = .{},
    tools: Catalog = .{},
    tool_items: []const []const u8 = &.{},
    resources: Catalog = .{},
    resource_items: []mcp_runtime.ResourceSummary = &.{},
    template_items: []mcp_runtime.ResourceSummary = &.{},
    prompts: Catalog = .{},
    prompt_items: []mcp_runtime.PromptSummary = &.{},
    preview: Catalog = .{},
    preview_display: ?[]const u8 = null,
    preview_insert: ?[]const u8 = null,
    feedback: ?[]u8 = null,
    add_form: AddForm = .{},
    arguments: []menu_models.MenuArgumentField = &.{},
    pending: ?Pending = null,
    health_request: ?u64 = null,
    /// Host confirmation the menu's confirm screen answers.
    confirmation: ?[]u8 = null,
    intent: ?Intent = null,

    fn deinit(self: *McpMenu, alloc: Allocator) void {
        self.servers.deinit();
        self.tools.reset();
        self.resources.reset();
        self.prompts.reset();
        self.preview.reset();
        if (self.feedback) |text| alloc.free(text);
        if (self.confirmation) |id| alloc.free(id);
        self.add_form.deinit(alloc);
        free_arguments(alloc, self.arguments);
        self.* = .{};
    }

    fn set_feedback(self: *McpMenu, alloc: Allocator, text: ?[]const u8) !void {
        const owned = if (text) |value| try alloc.dupe(u8, value) else null;
        if (self.feedback) |previous| alloc.free(previous);
        self.feedback = owned;
    }

    fn projection(self: *const McpMenu, draft: []const u8) render_input.McpMenuProjection {
        return .{
            .state = self.menu,
            .servers = self.servers.items,
            .tools = self.tool_items,
            .resources = self.resource_items,
            .resource_templates = self.template_items,
            .prompts = self.prompt_items,
            .configuration_issues = self.servers.issues,
            .preview = self.preview_display,
            .feedback = self.feedback,
            .add_name = self.add_form.name.items,
            .add_target = self.add_form.target.items,
            .add_arguments = self.add_form.arguments.items,
            .add_draft = draft,
            .arguments = self.arguments,
            .argument_draft = draft,
        };
    }

    fn selected_server_name(self: *const McpMenu) ?[]const u8 {
        if (self.menu.selected_server_index >= self.servers.items.len) return null;
        return self.servers.items[self.menu.selected_server_index].identity();
    }

    fn return_to_servers(self: *McpMenu) void {
        self.menu.section = .servers;
        self.menu.screen = .browse;
        self.menu.selected_index = self.menu.selected_server_index;
        self.menu.window_start = 0;
        self.menu.confirmation_action = null;
        self.menu.filter_active = false;
        self.menu.query_len = 0;
    }

    /// Installs `{servers:[...], configuration_issues:[string], revision}`
    /// and keeps the selected server by identity, as the in-process menu did.
    fn install_servers(self: *McpMenu, alloc: Allocator, result: Value) !void {
        var next: Servers = .{};
        errdefer next.deinit();
        try next.catalog.adopt(alloc, result);
        const a = next.catalog.arena();
        const value = next.catalog.owned.?.value;
        const list = array(field(value, "servers")) orelse &.{};
        var servers: std.ArrayList(mcp_health.ServerSnapshot) = .empty;
        try servers.ensureTotalCapacity(a, list.len);
        for (list) |entry| {
            if (try parse_server(a, entry)) |server| servers.appendAssumeCapacity(server);
        }
        const issue_list = array(field(value, "configuration_issues")) orelse &.{};
        var issues: std.ArrayList(mcp_health.ConfigurationIssue) = .empty;
        try issues.ensureTotalCapacity(a, issue_list.len);
        for (issue_list) |issue| {
            const message = string(issue) orelse string(field(issue, "message")) orelse continue;
            issues.appendAssumeCapacity(.{ .message = try a.dupe(u8, message) });
        }
        next.items = servers.items;
        next.issues = issues.items;
        next.revision = string(field(value, "revision"));

        if (self.menu.selected_server_index < self.servers.items.len) {
            const previous = &self.servers.items[self.menu.selected_server_index];
            const selected = for (next.items, 0..) |server, index| {
                if (server.source == previous.source and server.scope == previous.scope and
                    std.mem.eql(u8, server.identity(), previous.identity())) break index;
            } else null;
            self.menu.selected_server_index = selected orelse 0;
            if (self.menu.section == .servers) self.menu.selected_index = self.menu.selected_server_index;
            if (selected == null and self.menu.screen != .add) {
                // The server bound to a details, preview, or form screen is gone.
                self.menu.pending_generation = null;
                self.pending = null;
                self.return_to_servers();
                self.menu.load_state = .ready;
            }
        } else if (self.menu.section == .servers) {
            self.menu.selected_server_index = @min(self.menu.selected_server_index, next.items.len -| 1);
            self.menu.selected_index = self.menu.selected_server_index;
        }
        self.servers.deinit();
        self.servers = next;
    }

    fn install_catalog(self: *McpMenu, alloc: Allocator, section: mcp_menu_state.Section, result: Value) !usize {
        switch (section) {
            .servers => {
                try self.install_servers(alloc, result);
                return self.servers.items.len;
            },
            .tools => {
                var next: Catalog = .{};
                errdefer next.reset();
                try next.adopt(alloc, result);
                const a = next.arena();
                const list = array(field(next.owned.?.value, "tools")) orelse &.{};
                var items: std.ArrayList([]const u8) = .empty;
                try items.ensureTotalCapacity(a, list.len);
                for (list) |entry| if (string(entry)) |name| items.appendAssumeCapacity(name);
                self.tools.reset();
                self.tools = next;
                self.tool_items = items.items;
                return items.items.len;
            },
            .resources => {
                var next: Catalog = .{};
                errdefer next.reset();
                try next.adopt(alloc, result);
                const a = next.arena();
                const resources = try parse_resources(a, array(field(next.owned.?.value, "resources")) orelse &.{}, false);
                const templates = try parse_resources(a, array(field(next.owned.?.value, "templates")) orelse &.{}, true);
                self.resources.reset();
                self.resources = next;
                self.resource_items = resources;
                self.template_items = templates;
                return resources.len + templates.len;
            },
            .prompts => {
                var next: Catalog = .{};
                errdefer next.reset();
                try next.adopt(alloc, result);
                const prompts = try parse_prompts(next.arena(), array(field(next.owned.?.value, "prompts")) orelse &.{});
                self.prompts.reset();
                self.prompts = next;
                self.prompt_items = prompts;
                return prompts.len;
            },
        }
    }

    fn clear_section(self: *McpMenu, section: mcp_menu_state.Section) void {
        switch (section) {
            .servers => {},
            .tools => {
                self.tools.reset();
                self.tool_items = &.{};
            },
            .resources => {
                self.resources.reset();
                self.resource_items = &.{};
                self.template_items = &.{};
            },
            .prompts => {
                self.prompts.reset();
                self.prompt_items = &.{};
            },
        }
    }

    fn arguments_valid(self: *const McpMenu) bool {
        for (self.arguments) |item| if (item.required and item.value.items.len == 0) return false;
        return true;
    }

    fn replace_arguments(self: *McpMenu, alloc: Allocator, fields: []menu_models.MenuArgumentField) void {
        free_arguments(alloc, self.arguments);
        self.arguments = fields;
    }

    fn set_argument(self: *McpMenu, alloc: Allocator, index: usize, bytes: []const u8) !void {
        if (index >= self.arguments.len) return error.McpMenuInvalidField;
        const value = &self.arguments[index].value;
        value.clearRetainingCapacity();
        try value.appendSlice(alloc, bytes);
    }
};

fn free_arguments(alloc: Allocator, fields: []menu_models.MenuArgumentField) void {
    for (fields) |*item| {
        alloc.free(item.name);
        item.value.deinit(alloc);
    }
    if (fields.len > 0) alloc.free(fields);
}

fn parse_enum(comptime E: type, value: ?Value) ?E {
    return std.meta.stringToEnum(E, string(value) orelse return null);
}

fn optional_dupe(a: Allocator, value: ?Value) !?[]u8 {
    return if (string(value)) |text| try a.dupe(u8, text) else null;
}

/// Wire `McpServer` → the shared health row the footer renders.
fn parse_server(a: Allocator, entry: Value) !?mcp_health.ServerSnapshot {
    const S = mcp_health.ServerSnapshot;
    const name = string(field(entry, "name")) orelse return null;
    const counts_value = field(entry, "counts");
    var counts: mcp_health.CapabilityCounts = .{};
    inline for (std.meta.fields(mcp_health.CapabilityCounts)) |count_field| {
        if (unsigned(field(counts_value orelse .null, count_field.name))) |n| @field(counts, count_field.name) = @intCast(n);
    }
    const Admission = @typeInfo(@FieldType(S, "workspace_admission")).optional.child;
    return .{
        .configured_name = try a.dupe(u8, name),
        .identity_name = try optional_dupe(a, field(entry, "identity")),
        .negotiated_name = null,
        .negotiated_version = null,
        .source = parse_enum(@FieldType(S, "source"), field(entry, "source")) orelse return null,
        .scope = parse_enum(@FieldType(S, "scope"), field(entry, "scope")) orelse return null,
        .workspace_admission = parse_enum(Admission, field(entry, "workspace_admission")),
        .required = boolean(field(entry, "required")) orelse false,
        .transport = parse_enum(@FieldType(S, "transport"), field(entry, "transport")) orelse return null,
        .protocol_version = try optional_dupe(a, field(entry, "protocol_version")),
        .connection = parse_enum(mcp_health.ConnectionState, field(entry, "connection")) orelse return null,
        .reloading = boolean(field(entry, "reloading")) orelse false,
        .authentication = parse_enum(mcp_health.AuthenticationState, field(entry, "authentication")) orelse .none,
        .counts = counts,
        .cache_freshness = .unavailable,
        .subscription = .unavailable,
        .runtime_generation = 0,
        .catalog_generation = 0,
        .retry_attempt = 0,
        .retry_in_ms = null,
        .last_successful_discovery_ms = null,
        .failure = try optional_dupe(a, field(entry, "failure")),
    };
}

fn parse_resources(a: Allocator, list: []const Value, templates: bool) ![]mcp_runtime.ResourceSummary {
    var items: std.ArrayList(mcp_runtime.ResourceSummary) = .empty;
    try items.ensureTotalCapacity(a, list.len);
    for (list) |entry| {
        const uri = string(field(entry, "uri")) orelse continue;
        items.appendAssumeCapacity(.{
            .server_name = try a.dupe(u8, string(field(entry, "server_name")) orelse ""),
            .uri = try a.dupe(u8, uri),
            .name = try a.dupe(u8, string(field(entry, "name")) orelse uri),
            .title = try optional_dupe(a, field(entry, "title")),
            .description = try optional_dupe(a, field(entry, "description")),
            .mime_type = try optional_dupe(a, field(entry, "mime_type")),
            .is_template = templates,
        });
    }
    return items.items;
}

fn parse_prompts(a: Allocator, list: []const Value) ![]mcp_runtime.PromptSummary {
    const Argument = std.meta.Child(@FieldType(mcp_runtime.PromptSummary, "arguments"));
    var items: std.ArrayList(mcp_runtime.PromptSummary) = .empty;
    try items.ensureTotalCapacity(a, list.len);
    for (list) |entry| {
        const name = string(field(entry, "name")) orelse continue;
        const argument_list = array(field(entry, "arguments")) orelse &.{};
        var arguments: std.ArrayList(Argument) = .empty;
        try arguments.ensureTotalCapacity(a, argument_list.len);
        for (argument_list) |argument| {
            const argument_name = string(field(argument, "name")) orelse continue;
            arguments.appendAssumeCapacity(std.mem.zeroInit(Argument, .{
                .name = try a.dupe(u8, argument_name),
                .required = boolean(field(argument, "required")) orelse false,
            }));
        }
        items.appendAssumeCapacity(.{
            .server_name = try a.dupe(u8, string(field(entry, "server_name")) orelse ""),
            .name = try a.dupe(u8, name),
            .title = try optional_dupe(a, field(entry, "title")),
            .description = try optional_dupe(a, field(entry, "description")),
            .arguments = arguments.items,
        });
    }
    return items.items;
}

// ---------------------------------------------------------------------------
// State

pub const State = struct {
    active: bool = false,
    surface: Surface = .mcp,
    mcp: McpMenu = .{},
    skill_menu: SkillMenu = .{},
    skills: SkillCatalog = .{},
    skills_request: ?u64 = null,
    /// `/skills show <name>`: the row to select once the refreshed catalog lands.
    skill_focus: ?[]u8 = null,
    /// Outlives the menu: closing it reveals a pending prompt.
    project_prompt: ?ProjectPrompt = null,
    project_request: ?u64 = null,

    /// Closes the surface. The host skills catalog stays cached for inline
    /// completion; MCP data is surface-scoped and released.
    pub fn close(self: *State, alloc: Allocator) void {
        self.mcp.deinit(alloc);
        self.active = false;
        self.surface = .mcp;
        self.skill_menu = .{};
        if (self.skill_focus) |name| alloc.free(name);
        self.skill_focus = null;
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.mcp.deinit(alloc);
        self.skills.deinit();
        if (self.skill_focus) |name| alloc.free(name);
        if (self.project_prompt) |*prompt| prompt.deinit(alloc);
        self.* = .{};
    }
};

// ---------------------------------------------------------------------------
// Runtime

pub fn Runtime(comptime App: type) type {
    return struct {
        const Catalogs = catalogs.Runtime(App);

        fn state(app: *App) *State {
            return &app.surfaces.catalogs.extras;
        }

        // -- public hooks --------------------------------------------------

        /// Cached host skills; empty until the first `request_skills` reply.
        pub fn skills(app: *const App) []const skill_runtime.Skill {
            return app.surfaces.catalogs.extras.skills.items;
        }

        /// True for a host confirmation this menu started, matched by the
        /// `menu_intent_id` echoing its action's `intent_id` or by the id the
        /// action replied with. The generic decision prompt must skip it; the
        /// first sighting becomes the menu's own confirm screen. The startup
        /// project trust choice is likewise this surface's inline prompt.
        pub fn owns_interaction(app: *App, item: Value) !bool {
            const self = state(app);
            const id = string(field(item, "interaction_id")) orelse return false;
            if (string(field(item, "project_mcp_server"))) |server| {
                try adopt_project_prompt(app, id, server);
                return true;
            }
            if (!self.active or self.surface != .mcp) return false;
            if (self.mcp.confirmation) |current| if (std.mem.eql(u8, current, id)) return true;
            const intent = self.mcp.intent orelse return false;
            const echoed = string(field(item, "menu_intent_id")) orelse return false;
            if (!std.mem.eql(u8, echoed, &intent.token)) return false;
            if (!intent.adopted) try adopt_confirmation(app, id);
            return true;
        }

        // -- project MCP trust prompt -------------------------------------

        /// Every snapshot sync re-offers the prompt, so it appears once the
        /// decision or menu that held input is gone.
        fn adopt_project_prompt(app: *App, id: []const u8, server: []const u8) !void {
            const self = state(app);
            const known = if (self.project_prompt) |current| std.mem.eql(u8, current.interaction, id) else false;
            if (!known) {
                const interaction = try app.alloc.dupe(u8, id);
                errdefer app.alloc.free(interaction);
                const name = try app.alloc.dupe(u8, server);
                if (self.project_prompt) |*previous| previous.deinit(app.alloc);
                self.project_prompt = .{ .interaction = interaction, .server = name };
            }
            try reveal_project_prompt(app);
        }

        /// Main wrote the prompt into the transcript once it owned input: at
        /// startup, after a reload, and when the MCP menu closed over it.
        fn reveal_project_prompt(app: *App) !void {
            const prompt = if (state(app).project_prompt) |*value| value else return;
            if (prompt.presented or !project_prompt_owns_input(app)) return;
            prompt.presented = true;
            const text = try app_locale.alloc_format(app.alloc, app.locale, auth_messages.Messages, .project_mcp_approval, .{prompt.server});
            defer app.alloc.free(text);
            try app.writeDomainNotice(.{ .topic = "mcp", .tone = .neutral, .body = .{ .literal = std.mem.trimEnd(u8, text, "\n") } }, true);
        }

        /// The prompt owns input only while it is still pending on the host
        /// and no menu or decision prompt does.
        fn project_prompt_owns_input(app: *App) bool {
            const self = state(app);
            const prompt = self.project_prompt orelse return false;
            if (app.surfaces.interaction != null or app.surfaces.catalogs.active()) return false;
            const live = for (array(field(app.snapshot(), "interactions")) orelse &.{}) |item| {
                if (std.mem.eql(u8, string(field(item, "interaction_id")) orelse "", prompt.interaction)) break true;
            } else false;
            if (!live) {
                // The host retracted it; a later offer is a new interaction.
                self.project_prompt.?.deinit(app.alloc);
                self.project_prompt = null;
            }
            return live;
        }

        /// Main's keys: 1 approve, 2 approve all, 3 reject, Esc dismisses the
        /// remaining prompts for this process. Other typed bytes are held.
        pub fn route_project_prompt(app: *App, event: input_action.TerminalInputEvent) !bool {
            const self = state(app);
            if (self.project_prompt == null) return false;
            const escape = event == .action and event.action.action == .escape;
            if (event != .raw and !escape) return false;
            const owns_input = project_prompt_owns_input(app);
            if (event == .raw) telemetry.log(.debug, "mcp", .{}, "project prompt input bytes=1 owns_input={s}", .{if (owns_input) "true" else "false"});
            if (!owns_input) return false;
            const prompt = self.project_prompt.?;
            const session = app.session_id() orelse return true;
            if (escape) {
                self.project_request = try app.send("_reirin/interaction/cancel", .{ .session_id = session, .interaction_id = prompt.interaction });
            } else {
                const selected: []const u8 = switch (event.raw.byte) {
                    '1' => "approve",
                    '2' => "approve_all",
                    '3' => "reject",
                    3 => return false,
                    else => return true,
                };
                self.project_request = try app.send("_reirin/interaction/respond", .{
                    .session_id = session,
                    .interaction_id = prompt.interaction,
                    .value = .{ .selected = &[_][]const u8{selected} },
                });
            }
            self.project_prompt.?.deinit(app.alloc);
            self.project_prompt = null;
            return true;
        }

        /// Refreshes the cached host skills catalog without opening a surface.
        pub fn request_skills(app: *App) !void {
            const self = state(app);
            if (self.skills_request != null) return;
            const session = app.session_id() orelse return;
            self.skills_request = try app.send("_reirin/skills/list", .{ .session_id = session });
        }

        pub fn open(app: *App, target: []const u8) !bool {
            const self = state(app);
            if (std.mem.eql(u8, target, "skills")) {
                self.active = true;
                self.surface = .skills;
                self.skill_menu = .{ .query_hash = std.hash.Wyhash.hash(0, "") };
                try request_skills(app);
                return true;
            }
            if (!std.mem.eql(u8, target, "mcp")) return false;
            self.mcp.deinit(app.alloc);
            self.active = true;
            self.surface = .mcp;
            _ = mcp_menu_state.apply(&self.mcp.menu, .{ .open = 0 });
            try request_health(app, null);
            return true;
        }

        /// `{kind:"open",open:"skills",focus}` from `/skills show <name>`
        /// opens the menu on that skill, as main's focused menu did.
        pub fn apply_command_result(app: *App, result: Value) !bool {
            const name = string(field(result, "focus")) orelse return false;
            if (!std.mem.eql(u8, string(field(result, "open")) orelse "", "skills")) return false;
            _ = try Catalogs.open(app, "skills");
            try begin_focus(app, name);
            return true;
        }

        /// The opened skills menu selects `name` now and again when its
        /// refreshed catalog lands.
        fn begin_focus(app: *App, name: []const u8) !void {
            const self = state(app);
            const owned = try app.alloc.dupe(u8, name);
            if (self.skill_focus) |previous| app.alloc.free(previous);
            self.skill_focus = owned;
            focus_skill(app);
            clamp_skills(app);
        }

        pub fn apply_response(app: *App, id: u64, method: []const u8, result: Value) !bool {
            _ = method;
            const self = state(app);
            if (self.project_request == id) {
                self.project_request = null;
                return true;
            }
            if (self.skills_request == id) {
                self.skills_request = null;
                try self.skills.install(app.alloc, result);
                if (self.active and self.surface == .skills) {
                    focus_skill(app);
                    if (self.skill_focus) |name| app.alloc.free(name);
                    self.skill_focus = null;
                    clamp_skills(app);
                }
                Catalogs.changed(app);
                return true;
            }
            const mcp = &self.mcp;
            if (mcp.health_request == id) {
                mcp.health_request = null;
                if (!self.active or self.surface != .mcp) return true;
                try mcp.install_servers(app.alloc, result);
                if (mcp.menu.load_state == .idle) mcp.menu.load_state = .ready;
                try request_health(app, mcp.servers.revision);
                Catalogs.changed(app);
                return true;
            }
            const claimed = try settle_intent(app, id, result);
            const pending = mcp.pending orelse {
                if (claimed) Catalogs.changed(app);
                return claimed;
            };
            if (pending.id != id) {
                if (claimed) Catalogs.changed(app);
                return claimed;
            }
            mcp.pending = null;
            if (!self.active or mcp.menu.pending_generation != pending.generation) return true;
            try mcp.set_feedback(app.alloc, null);
            switch (pending.effect) {
                .catalog => {
                    const count = try mcp.install_catalog(app.alloc, pending.section, result);
                    _ = mcp_menu_state.apply(&mcp.menu, .{ .catalog_loaded = .{ .generation = pending.generation, .item_count = count } });
                },
                .preview => {
                    try mcp.preview.adopt(app.alloc, result);
                    const value = mcp.preview.owned.?.value;
                    mcp.preview_display = string(field(value, "display"));
                    mcp.preview_insert = string(field(value, "insert"));
                    _ = mcp_menu_state.apply(&mcp.menu, .{ .preview_loaded = pending.generation });
                },
                .completion => {
                    const values = array(field(result, "values")) orelse &.{};
                    const first = if (values.len > 0) string(values[0]) else null;
                    if (first) |text| {
                        try mcp.set_argument(app.alloc, pending.argument_index, text);
                        _ = mcp_menu_state.apply(&mcp.menu, .{ .completion_loaded = pending.generation });
                    } else try fail_format(app, pending.generation, .mcp_completion_failed, @errorName(error.McpCompletionEmpty));
                },
                .action => {
                    if (string(field(result, "interaction_id")) != null) {
                        // `settle_intent` adopted the host confirmation. The
                        // confirm screen keeps its action for Enter to answer.
                        mcp.menu.pending_generation = null;
                        mcp.menu.load_state = .ready;
                        Catalogs.changed(app);
                        return true;
                    }
                    if (field(result, "servers") != null) try mcp.install_servers(app.alloc, result);
                    try mcp.set_feedback(app.alloc, string(field(result, "feedback")));
                    // Main's sign-in kept the server's details on screen.
                    if (pending.action != .authenticate) mcp.return_to_servers();
                    const failed = boolean(field(result, "failed")) orelse false;
                    _ = mcp_menu_state.apply(&mcp.menu, if (failed) .{ .effect_failed = pending.generation } else .{ .action_succeeded = pending.generation });
                },
            }
            Catalogs.changed(app);
            return true;
        }

        pub fn apply_request_failed(app: *App, id: u64, message: ?[]const u8) !bool {
            const self = state(app);
            if (self.project_request == id) {
                self.project_request = null;
                return true;
            }
            if (self.skills_request == id) {
                self.skills_request = null;
                if (self.active and self.surface == .skills) try app.notice("error", message orelse "Skills request failed.");
                return true;
            }
            const mcp = &self.mcp;
            if (mcp.health_request == id) {
                // Live health stops on failure; the next open or action resumes it.
                mcp.health_request = null;
                return true;
            }
            if (mcp.intent) |intent| if (intent.request == id) {
                mcp.intent = null;
            };
            const pending = mcp.pending orelse return false;
            if (pending.id != id) return false;
            mcp.pending = null;
            if (!self.active) return true;
            const detail = message orelse @errorName(error.McpRequestFailed);
            switch (pending.effect) {
                .catalog => try fail_format(app, pending.generation, .mcp_catalog_failed, detail),
                .preview => try fail_format(app, pending.generation, .mcp_preview_failed, detail),
                .completion => try fail_format(app, pending.generation, .mcp_completion_failed, detail),
                .action => try fail_format(app, pending.generation, .mcp_action_failed, detail),
            }
            Catalogs.changed(app);
            return true;
        }

        pub fn route_input(app: *App, event: input_action.TerminalInputEvent) !bool {
            const self = state(app);
            if (!self.active) return false;
            if (event == .action) switch (event.action.action) {
                .toggle_full_transcript, .paste_start, .paste_end => return false,
                else => {},
            };
            const handled = switch (self.surface) {
                .skills => try route_skills(app, event),
                .mcp => try route_mcp(app, event),
            };
            Catalogs.changed(app);
            return handled;
        }

        pub fn fill_footer(app: *App, ctx: *render_input.RenderContext) void {
            const self = state(app);
            if (!self.active) return;
            const draft = app.input_runtime.edit_state.input.items;
            switch (self.surface) {
                .mcp => ctx.mcp_menu = self.mcp.projection(draft),
                .skills => ctx.skills_menu = skills_projection(app),
            }
        }

        // -- skills --------------------------------------------------------

        fn skills_projection(app: *App) render_input.SkillsMenuProjection {
            const self = state(app);
            return .{
                .active = true,
                .items = self.skills.items,
                .source_filter = self.skill_menu.source_filter,
                .selected_index = self.skill_menu.selected_index,
                .window_start = self.skill_menu.window_start,
                .query = app.input_runtime.edit_state.input.items,
            };
        }

        /// Scrolls against the exact row budget the footer laid the inline
        /// menu out in, so the window only moves once the caret hits an edge.
        fn skills_visible_rows(app: *App) u16 {
            return skills_menu_presentation.inlineVisibleNavigationRowsForBudget(skills_projection(app), app.input.skills_picker_budget);
        }

        fn clamp_skills(app: *App) void {
            const self = state(app);
            const query = app.input_runtime.edit_state.input.items;
            const total = self.skill_menu.count(self.skills.items, query);
            if (total == 0) {
                self.skill_menu.selected_index = 0;
                self.skill_menu.window_start = 0;
                return;
            }
            self.skill_menu.move(total, 0, skills_visible_rows(app));
        }

        /// Selects the pending focus in its own source tab; an unknown or
        /// ambiguous name keeps the default selection.
        fn focus_skill(app: *App) void {
            const self = state(app);
            const name = self.skill_focus orelse return;
            const focus = skill_runtime.skillMenuFocus(self.skills.items, name) orelse return;
            self.skill_menu.source_filter = focus.filter;
            self.skill_menu.selected_index = focus.display_index;
            self.skill_menu.window_start = 0;
        }

        fn move_skills(app: *App, delta: i32) void {
            const self = state(app);
            const total = self.skill_menu.count(self.skills.items, app.input_runtime.edit_state.input.items);
            self.skill_menu.move(total, delta, skills_visible_rows(app));
        }

        fn route_skills(app: *App, event: input_action.TerminalInputEvent) !bool {
            const self = state(app);
            switch (event) {
                .paste_byte => {},
                .raw => |raw| switch (raw.byte) {
                    3 => {
                        try Catalogs.close(app);
                        return true;
                    },
                    '\r', '\n' => {
                        try submit_skill(app);
                        return true;
                    },
                    '\t' => self.skill_menu.cycle(1),
                    else => _ = try Catalogs.edit_query(app, event),
                },
                .action => |decoded| switch (decoded.action) {
                    .escape => {
                        try Catalogs.close(app);
                        return true;
                    },
                    .toggle_permission_mode => self.skill_menu.cycle(-1),
                    .cursor_up, .history_up => move_skills(app, -1),
                    .cursor_down, .history_down => move_skills(app, 1),
                    .page_up => move_skills(app, -@as(i32, skills_visible_rows(app))),
                    .page_down => move_skills(app, skills_visible_rows(app)),
                    .mouse_wheel => |scroll| move_skills(app, if (scroll.direction == .up) -1 else 1),
                    else => _ = try Catalogs.edit_query(app, event),
                },
            }
            // Typing and pasting both land here; either restarts selection.
            self.skill_menu.sync_query(app.input_runtime.edit_state.input.items);
            return true;
        }

        /// Binds the selected skill at the restored composer cursor; the
        /// shared draft carries it in `skills`, never as synthetic text.
        fn submit_skill(app: *App) !void {
            const self = state(app);
            const query = app.input_runtime.edit_state.input.items;
            const total = self.skill_menu.count(self.skills.items, query);
            if (total == 0) return;
            const skill = skill_runtime.skillMenuSkillAtQuery(self.skills.items, self.skill_menu.source_filter, query, self.skill_menu.selected_index % total) orelse return;
            const name = try app.alloc.dupe(u8, skill.name);
            defer app.alloc.free(name);
            const path = try app.alloc.dupe(u8, skill.path);
            defer app.alloc.free(path);
            const source = skill_runtime.skillDisplaySource(self.skills.items, skill);
            try Catalogs.close(app);
            const cursor = app.input_runtime.edit_state.cursor;
            try app.input_runtime.skillBindingState().bindSkillToken(app.alloc, cursor, cursor, name, path, source);
            if (source != null) app.input_runtime.entities.markSkillPathSelected(cursor);
            try app.draft_changed();
        }

        // -- mcp: requests -------------------------------------------------

        fn request_health(app: *App, since: ?[]const u8) !void {
            const mcp = &state(app).mcp;
            if (mcp.health_request != null) return;
            const session = app.session_id() orelse return;
            mcp.health_request = try app.send("_reirin/mcp/catalog", .{
                .session_id = session,
                .section = "servers",
                .since = since,
                .wait_ms = if (since != null) health_wait_ms else 0,
            });
        }

        fn fail(app: *App, generation: u64, text: []const u8) !void {
            const mcp = &state(app).mcp;
            if (!mcp.menu.active or mcp.menu.pending_generation != generation) return;
            try mcp.set_feedback(app.alloc, text);
            _ = mcp_menu_state.apply(&mcp.menu, .{ .effect_failed = generation });
        }

        /// Formats one of main's `{s}`-shaped MCP failure messages.
        fn fail_format(app: *App, generation: u64, comptime msg: auth_messages.Msg, detail: []const u8) !void {
            const text = try app_locale.alloc_format(app.alloc, app.locale, auth_messages.Messages, msg, .{detail});
            defer app.alloc.free(text);
            try fail(app, generation, text);
        }

        fn record_failure(app: *App, generation: u64, err: anyerror) !void {
            try fail_format(app, generation, .mcp_operation_failed, @errorName(err));
        }

        fn begin(app: *App, effect: mcp_menu_state.Effect) !void {
            const mcp = &state(app).mcp;
            switch (effect) {
                .cancel => mcp.pending = null,
                .load_catalog => |request| send_catalog(app, request) catch |err| try record_failure(app, request.generation, err),
                .load_preview => |request| send_preview(app, request) catch |err| try record_failure(app, request.generation, err),
                .complete_argument => |request| send_completion(app, request) catch |err| try record_failure(app, request.generation, err),
                .action => |request| send_action(app, request) catch |err| try record_failure(app, request.generation, err),
            }
        }

        fn send_catalog(app: *App, request: mcp_menu_state.Request) !void {
            const mcp = &state(app).mcp;
            try mcp.set_feedback(app.alloc, null);
            const server: ?[]const u8 = switch (request.section) {
                .servers, .tools => null,
                .resources, .prompts => mcp.selected_server_name() orelse {
                    // No server to browse: an empty catalog, not a failure.
                    mcp.clear_section(request.section);
                    _ = mcp_menu_state.apply(&mcp.menu, .{ .catalog_loaded = .{ .generation = request.generation, .item_count = 0 } });
                    return;
                },
            };
            const id = try app.send("_reirin/mcp/catalog", .{
                .session_id = app.session_id(),
                .section = @tagName(request.section),
                .server = server,
            });
            mcp.pending = .{ .id = id, .generation = request.generation, .effect = .catalog, .section = request.section };
        }

        const Selection = struct { identity: []const u8, template: bool = false };

        fn selection(mcp: *const McpMenu, section: mcp_menu_state.Section, index: usize) ?Selection {
            const projection = mcp.projection("");
            return switch (section) {
                .servers => null,
                .tools => .{ .identity = projection.toolAt(index) orelse return null },
                .resources => blk: {
                    const item = projection.resourceAt(index) orelse return null;
                    break :blk .{ .identity = item.uri, .template = item.is_template };
                },
                .prompts => .{ .identity = (projection.promptAt(index) orelse return null).name },
            };
        }

        const WireArgument = struct { name: []const u8, value: []const u8 };

        fn wire_arguments(a: Allocator, fields: []const menu_models.MenuArgumentField, skip: ?usize) ![]WireArgument {
            var out: std.ArrayList(WireArgument) = .empty;
            for (fields, 0..) |item, index| {
                if (skip == index) continue;
                try out.append(a, .{ .name = item.name, .value = item.value.items });
            }
            return out.items;
        }

        fn send_preview(app: *App, request: mcp_menu_state.Request) !void {
            const mcp = &state(app).mcp;
            const selected = selection(mcp, request.section, request.selected_index) orelse return error.McpMenuSelectionChanged;
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const id = try app.send("_reirin/mcp/preview", .{
                .session_id = app.session_id(),
                .section = @tagName(request.section),
                .server = if (request.section == .tools) null else mcp.selected_server_name(),
                .identity = selected.identity,
                .template = selected.template,
                .arguments = try wire_arguments(arena.allocator(), mcp.arguments, null),
            });
            mcp.preview.reset();
            mcp.preview_display = null;
            mcp.preview_insert = null;
            mcp.pending = .{ .id = id, .generation = request.generation, .effect = .preview, .section = request.section };
        }

        fn send_completion(app: *App, request: mcp_menu_state.Request) !void {
            const mcp = &state(app).mcp;
            const index = mcp.menu.argument_index;
            if (index >= mcp.arguments.len) return error.McpMenuInvalidField;
            const selected = selection(mcp, request.section, request.selected_index) orelse return error.McpMenuSelectionChanged;
            var arena = std.heap.ArenaAllocator.init(app.alloc);
            defer arena.deinit();
            const current = mcp.arguments[index];
            const id = try app.send("_reirin/mcp/complete", .{
                .session_id = app.session_id(),
                .section = @tagName(request.section),
                .server = mcp.selected_server_name(),
                .identity = selected.identity,
                .argument = WireArgument{ .name = current.name, .value = current.value.items },
                .context = try wire_arguments(arena.allocator(), mcp.arguments, index),
            });
            mcp.pending = .{ .id = id, .generation = request.generation, .effect = .completion, .section = request.section, .argument_index = index };
        }

        fn send_action(app: *App, request: mcp_menu_state.ActionRequest) !void {
            const mcp = &state(app).mcp;
            const name: []const u8 = switch (request.action) {
                .refresh => "reload",
                .add_local, .add_http => "add",
                .insert_preview => return,
                else => @tagName(request.action),
            };
            const server_bound = switch (request.action) {
                .authenticate, .logout, .remove, .trust_approve, .trust_reject => true,
                else => false,
            };
            const server = if (server_bound) mcp.selected_server_name() orelse return error.McpServerNotFound else null;
            const adding = request.action == .add_local or request.action == .add_http;
            const confirmed = switch (request.action) {
                .logout, .remove, .trust_reject, .trust_approve_all, .trust_reset => true,
                else => false,
            };
            var token: [32]u8 = undefined;
            if (confirmed) {
                var random: [16]u8 = undefined;
                io_mod.getIo().random(&random);
                token = std.fmt.bytesToHex(random, .lower);
            }
            const id = try app.send("_reirin/mcp/action", .{
                .session_id = app.session_id(),
                .action = name,
                .server = server,
                .transport = if (adding) @as(?[]const u8, if (request.action == .add_local) "local" else "http") else null,
                .name = if (adding) @as(?[]const u8, mcp.add_form.name.items) else null,
                .target = if (adding) @as(?[]const u8, mcp.add_form.target.items) else null,
                .arguments = if (request.action == .add_local) @as(?[]const u8, mcp.add_form.arguments.items) else null,
                .intent_id = if (confirmed) @as(?[]const u8, &token) else null,
            });
            mcp.pending = .{ .id = id, .generation = request.generation, .effect = .action, .action = request.action };
            // A newer confirm-set action supersedes any earlier intent.
            if (confirmed) mcp.intent = .{ .token = token, .request = id };
        }

        /// Shows a host confirmation this menu started on its confirm screen,
        /// once. Backed out before it opened: decline it rather than strand it.
        fn adopt_confirmation(app: *App, interaction: []const u8) !void {
            const mcp = &state(app).mcp;
            mcp.intent.?.adopted = true;
            const owned = try app.alloc.dupe(u8, interaction);
            if (mcp.confirmation) |old| app.alloc.free(old);
            mcp.confirmation = owned;
            if (mcp.menu.screen != .confirm) try answer_confirmation(app, false);
            Catalogs.changed(app);
        }

        /// Claims the reply to the pending confirm-set action request. A reply
        /// naming a confirmation adopts it unless the snapshot already did; any
        /// other reply means no confirmation opened, so the intent ends.
        fn settle_intent(app: *App, id: u64, result: Value) !bool {
            const self = state(app);
            const intent = if (self.mcp.intent) |*value| value else return false;
            if (intent.request != id) return false;
            intent.request = null;
            const interaction = string(field(result, "interaction_id")) orelse {
                self.mcp.intent = null;
                return true;
            };
            if (!intent.adopted and self.active and self.surface == .mcp) try adopt_confirmation(app, interaction);
            return true;
        }

        // -- mcp: keys -----------------------------------------------------

        fn apply(app: *App, event: mcp_menu_state.Event) ?mcp_menu_state.Effect {
            return mcp_menu_state.apply(&state(app).mcp.menu, event);
        }

        fn route_mcp(app: *App, event: input_action.TerminalInputEvent) !bool {
            const mcp = &state(app).mcp;
            switch (event) {
                .paste_byte => return true,
                .raw => |raw| try mcp_byte(app, raw.byte, event),
                .action => |decoded| {
                    if (decoded.action == .ignore) {
                        try absorb_paste(app);
                        return true;
                    }
                    if (decoded.action == .escape) {
                        try cancel(app);
                        return true;
                    }
                    if (mcp.menu.screen == .add or mcp.menu.screen == .arguments) {
                        if (mcp.menu.screen == .arguments and mcp.menu.pending_generation != null) return true;
                        _ = try Catalogs.edit_query(app, event);
                        return true;
                    }
                    if (mcp.menu.filter_active) {
                        if (decoded.action == .composer_shortcut) switch (decoded.action.composer_shortcut) {
                            .delete_backward => {
                                _ = apply(app, .delete_filter_byte);
                                return true;
                            },
                            .delete_word_left, .delete_whitespace_word_left, .delete_to_line_start => {
                                _ = apply(app, .clear_filter_text);
                                return true;
                            },
                            else => {},
                        };
                    }
                    switch (decoded.action) {
                        .cursor_up, .history_up => move(app, -1),
                        .cursor_down, .history_down => move(app, 1),
                        .cursor_left => try cycle_section(app, -1),
                        .cursor_right => try cycle_section(app, 1),
                        .mouse_wheel => |scroll| move(app, if (scroll.direction == .up) -1 else 1),
                        else => {},
                    }
                },
            }
            return true;
        }

        /// Pasted text lands in the borrowed composer. Forms keep it as their
        /// draft; an active filter takes its printable bytes; browse drops it.
        fn absorb_paste(app: *App) !void {
            const mcp = &state(app).mcp;
            if (mcp.menu.screen == .add or mcp.menu.screen == .arguments) return;
            if (mcp.menu.filter_active) {
                for (app.input_runtime.edit_state.input.items) |byte| _ = apply(app, .{ .append_filter_byte = byte });
            }
            Catalogs.clear_query(app);
        }

        fn mcp_byte(app: *App, byte: u8, event: input_action.TerminalInputEvent) !void {
            const mcp = &state(app).mcp;
            if (byte == 3) return Catalogs.close(app);
            switch (mcp.menu.screen) {
                .add => return add_input(app, byte, event),
                .arguments => return argument_input(app, byte, event),
                else => {},
            }
            if (mcp.menu.filter_active) {
                if (byte == 0x7f or byte == 8) {
                    _ = apply(app, .delete_filter_byte);
                    return;
                }
                if (byte >= 0x20 and byte < 0x7f) {
                    _ = apply(app, .{ .append_filter_byte = byte });
                    return;
                }
            }
            switch (byte) {
                '\t' => try cycle_section(app, 1),
                '\r' => try submit(app),
                'a', 'A' => try primary(app),
                'd', 'D' => try confirm(app, .remove),
                'l', 'L' => try confirm(app, .logout),
                'x', 'X' => try confirm(app, .trust_reject),
                'p', 'P' => try confirm(app, .trust_approve_all),
                'z', 'Z' => try confirm(app, .trust_reset),
                'c', 'C' => _ = apply(app, .show_info),
                'r', 'R' => try refresh(app),
                'i', 'I' => try insert_preview(app),
                '/' => _ = apply(app, .begin_filter),
                10 => move(app, 1),
                11 => move(app, -1),
                else => {},
            }
        }

        fn move(app: *App, delta: i8) void {
            const mcp = &state(app).mcp;
            const projection = mcp.projection("");
            if (mcp.menu.screen == .preview) {
                _ = apply(app, .{ .scroll_preview = .{
                    .delta = delta,
                    .row_count = mcp_menu_presentation.previewVisualRowCount(projection.preview, app.shell.layout.cols),
                } });
                return;
            }
            _ = apply(app, .{ .move = .{
                .delta = delta,
                .item_count = projection.itemCount(),
                .visible_count = mcp_menu_presentation.visibleItemsForBudget(mcp_menu_presentation.max_inline_rows),
            } });
        }

        fn cycle_section(app: *App, delta: i8) !void {
            if (apply(app, .{ .cycle_section = delta })) |effect| try begin(app, effect);
        }

        fn submit(app: *App) !void {
            const mcp = &state(app).mcp;
            const menu = mcp.menu;
            const count = mcp.projection("").itemCount();
            if (menu.screen == .browse and menu.section == .servers and count > 0) {
                _ = apply(app, .show_details);
            } else if (menu.screen == .browse and menu.section != .servers and count > 0) {
                if (try prepare_arguments(app)) {
                    Catalogs.clear_query(app);
                } else if (apply(app, .begin_preview)) |effect| try begin(app, effect);
            } else if (menu.screen == .details) {
                const server = mcp.projection("").selectedServer() orelse return;
                if (mcp_menu_state.serverActionAvailable(.authenticate, server)) try request_action(app, .authenticate);
            } else if (menu.screen == .confirm) {
                if (menu.confirmation_action) |action| {
                    if (mcp.confirmation != null) try answer_confirmation(app, true) else try request_action(app, action);
                }
            }
        }

        fn request_action(app: *App, action: mcp_menu_state.Action) !void {
            const effect = apply(app, .{ .request_action = action }) orelse return;
            switch (effect) {
                .action => try begin(app, effect),
                .load_catalog, .load_preview, .complete_argument, .cancel => {},
            }
        }

        /// Opens the argument form for a prompt with arguments or a resource
        /// template; false when the selection previews directly.
        fn prepare_arguments(app: *App) !bool {
            const mcp = &state(app).mcp;
            var fields: std.ArrayList(menu_models.MenuArgumentField) = .empty;
            errdefer free_arguments(app.alloc, fields.items);
            defer fields.deinit(app.alloc);
            const projection = mcp.projection("");
            switch (mcp.menu.section) {
                .servers, .tools => return false,
                .resources => {
                    const item = projection.resourceAt(mcp.menu.selected_index) orelse return false;
                    if (!item.is_template) return false;
                    const variables = try resource_template.variables(app.alloc, item.uri);
                    defer resource_template.freeVariables(app.alloc, variables);
                    for (variables) |variable| try append_field(app.alloc, &fields, variable, true);
                },
                .prompts => {
                    const prompt = projection.promptAt(mcp.menu.selected_index) orelse return false;
                    for (prompt.arguments) |argument| try append_field(app.alloc, &fields, argument.name, argument.required);
                },
            }
            if (fields.items.len == 0) return false;
            const owned = try fields.toOwnedSlice(app.alloc);
            mcp.replace_arguments(app.alloc, owned);
            _ = apply(app, .{ .show_arguments = owned.len });
            return true;
        }

        fn append_field(alloc: Allocator, fields: *std.ArrayList(menu_models.MenuArgumentField), name: []const u8, required: bool) !void {
            try fields.ensureUnusedCapacity(alloc, 1);
            fields.appendAssumeCapacity(.{ .name = try alloc.dupe(u8, name), .required = required });
        }

        fn primary(app: *App) !void {
            const mcp = &state(app).mcp;
            if (mcp.menu.screen == .details) {
                const server = mcp.projection("").selectedServer() orelse return;
                if (mcp_menu_state.serverActionAvailable(.trust_approve, server)) try request_action(app, .trust_approve);
                return;
            }
            if (mcp.menu.screen == .browse and mcp.menu.section == .servers) {
                _ = apply(app, .show_add);
                Catalogs.clear_query(app);
            }
        }

        /// Asks the host to open its confirmation; the menu's confirm screen
        /// shows it once the interaction id arrives. Nothing changes yet.
        fn confirm(app: *App, action: mcp_menu_state.Action) !void {
            const mcp = &state(app).mcp;
            const bulk = action == .trust_approve_all or action == .trust_reset;
            if (mcp.menu.screen != .details and !(mcp.menu.screen == .browse and mcp.menu.section == .servers and bulk)) return;
            if (mcp.menu.screen == .details) {
                const server = mcp.projection("").selectedServer() orelse return;
                if (!mcp_menu_state.serverActionAvailable(action, server)) return;
            }
            if (mcp.confirmation) |old| app.alloc.free(old);
            mcp.confirmation = null;
            _ = apply(app, .{ .show_confirmation = action });
            try request_action(app, action);
        }

        /// Enter accepts, Esc declines; the reply carries the action result.
        fn answer_confirmation(app: *App, accepted: bool) !void {
            const mcp = &state(app).mcp;
            const id = mcp.confirmation orelse return;
            mcp.confirmation = null;
            defer app.alloc.free(id);
            const generation = mcp.menu.next_generation;
            mcp.menu.next_generation +%= 1;
            if (mcp.menu.next_generation == 0) mcp.menu.next_generation = 1;
            if (accepted) {
                mcp.menu.pending_generation = generation;
                mcp.menu.load_state = .loading;
            }
            const request = try app.send("_reirin/mcp/confirm", .{ .session_id = app.session_id(), .interaction_id = id, .confirmed = accepted });
            if (accepted) mcp.pending = .{ .id = request, .generation = generation, .effect = .action };
        }

        fn refresh(app: *App) !void {
            const mcp = &state(app).mcp;
            if (mcp.menu.screen != .browse or mcp.menu.section != .servers) return;
            try request_action(app, .refresh);
        }

        /// Closes the menu and inserts the previewed content into the restored
        /// composer without submitting it.
        fn insert_preview(app: *App) !void {
            const mcp = &state(app).mcp;
            const insert = mcp.preview_insert orelse return;
            const effect = apply(app, .{ .request_action = .insert_preview }) orelse return;
            if (effect != .action) return;
            const text = try app.alloc.dupe(u8, insert);
            defer app.alloc.free(text);
            try Catalogs.close(app);
            switch (try app.input_runtime.insertionState().insertSliceBounded(app.alloc, text, input_limits.composer_bytes, .preserve)) {
                .inserted => {},
                .inactive, .limit_exceeded => {
                    try app.notice("warning", input_messages.text(app.locale, .prompt_limit));
                    return;
                },
            }
            try app.draft_changed();
            try reveal_project_prompt(app);
        }

        fn add_input(app: *App, byte: u8, event: input_action.TerminalInputEvent) !void {
            const mcp = &state(app).mcp;
            switch (byte) {
                '\t' => {
                    try commit_add_draft(app);
                    _ = apply(app, .cycle_add_transport);
                    Catalogs.clear_query(app);
                },
                '\r' => {
                    try commit_add_draft(app);
                    Catalogs.clear_query(app);
                    const field_count: usize = if (mcp.menu.add_transport == .local) 3 else 2;
                    if (mcp.menu.add_field_index + 1 < field_count) {
                        _ = apply(app, .{ .move_add_field = .{ .delta = 1, .field_count = field_count } });
                    } else {
                        try request_action(app, if (mcp.menu.add_transport == .local) .add_local else .add_http);
                    }
                },
                else => _ = try Catalogs.edit_query(app, event),
            }
        }

        fn commit_add_draft(app: *App) !void {
            const mcp = &state(app).mcp;
            try mcp.add_form.set(app.alloc, mcp.menu.add_field_index, app.input_runtime.edit_state.input.items);
        }

        fn argument_input(app: *App, byte: u8, event: input_action.TerminalInputEvent) !void {
            const mcp = &state(app).mcp;
            if (mcp.menu.pending_generation != null) return;
            switch (byte) {
                '\t' => {
                    try commit_argument_draft(app);
                    Catalogs.clear_query(app);
                    if (apply(app, .request_completion)) |effect| try begin(app, effect);
                },
                '\r' => {
                    try commit_argument_draft(app);
                    Catalogs.clear_query(app);
                    const field_count = mcp.arguments.len;
                    if (mcp.menu.argument_index + 1 < field_count) {
                        _ = apply(app, .{ .move_argument = .{ .delta = 1, .field_count = field_count } });
                    } else if (!mcp.arguments_valid()) {
                        try mcp.set_feedback(app.alloc, auth_messages.text(app.locale, .mcp_arguments_required));
                    } else if (apply(app, .begin_preview)) |effect| try begin(app, effect);
                },
                else => _ = try Catalogs.edit_query(app, event),
            }
        }

        /// An empty draft keeps a completed or previously entered value.
        fn commit_argument_draft(app: *App) !void {
            const mcp = &state(app).mcp;
            const draft = app.input_runtime.edit_state.input.items;
            const index = mcp.menu.argument_index;
            if (index >= mcp.arguments.len) return;
            if (draft.len == 0 and mcp.arguments[index].value.items.len > 0) return;
            try mcp.set_argument(app.alloc, index, draft);
        }

        /// Esc: filter, then sub-screen, then the menu.
        fn cancel(app: *App) !void {
            const mcp = &state(app).mcp;
            if (mcp.menu.filter_active) {
                _ = apply(app, .clear_filter);
                return;
            }
            if (mcp.menu.screen != .browse) {
                if (mcp.menu.screen == .add or mcp.menu.screen == .arguments) Catalogs.clear_query(app);
                if (mcp.menu.screen == .confirm and mcp.confirmation != null) try answer_confirmation(app, false);
                if (apply(app, .back)) |effect| if (effect == .cancel) {
                    mcp.pending = null;
                };
                return;
            }
            try Catalogs.close(app);
            try reveal_project_prompt(app);
        }
    };
}

// ---------------------------------------------------------------------------
// JSON helpers

/// Deep copy: parsed `Value`s borrow their source message.
fn own(alloc: Allocator, value: Value) !Owned {
    const bytes = try std.json.Stringify.valueAlloc(alloc, value, .{});
    defer alloc.free(bytes);
    return std.json.parseFromSlice(Value, alloc, bytes, .{ .allocate = .alloc_always });
}

fn field(value: ?Value, name: []const u8) ?Value {
    const object = value orelse return null;
    if (object != .object) return null;
    return object.object.get(name);
}

fn string(value: ?Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}

fn array(value: ?Value) ?[]const Value {
    const v = value orelse return null;
    return if (v == .array) v.array.items else null;
}

fn boolean(value: ?Value) ?bool {
    const v = value orelse return null;
    return if (v == .bool) v.bool else null;
}

fn unsigned(value: ?Value) ?u64 {
    const v = value orelse return null;
    return if (v == .integer and v.integer >= 0) @intCast(v.integer) else null;
}

// ---------------------------------------------------------------------------
// Tests

fn parse_test_value(alloc: Allocator, json: []const u8) !Owned {
    return std.json.parseFromSlice(Value, alloc, json, .{});
}

test "skills show focus selects the named skill once the refreshed catalog lands" {
    const alloc = std.testing.allocator;
    var app: McpTestApp = .{ .alloc = alloc };
    defer app.deinit();
    try std.testing.expect(try McpTestApp.R.open(&app, "skills"));
    try McpTestApp.R.begin_focus(&app, "global-skill");
    const state = &app.surfaces.catalogs.extras;
    try std.testing.expect(app.contains("_reirin/skills/list"));
    try std.testing.expect(try app.respond(state.skills_request.?,
        \\{"skills":[{"name":"local","description":"","path":"/w/local","source":"workspace_agents"},
        \\{"name":"other","description":"","path":"/w/other","source":"workspace_reirin"},
        \\{"name":"global-skill","description":"","path":"/h/global","source":"global_agents"}]}
    ));
    try std.testing.expectEqual(skill_runtime.SkillMenuSourceFilter.agents, state.skill_menu.source_filter);
    try std.testing.expectEqualStrings("global-skill", skill_runtime.skillMenuSkillAtQuery(state.skills.items, state.skill_menu.source_filter, "", state.skill_menu.selected_index).?.name);
    try std.testing.expect(state.skill_focus == null);

    // A cached catalog focuses at once; an unknown name keeps the default row.
    try McpTestApp.R.begin_focus(&app, "other");
    try std.testing.expectEqual(skill_runtime.SkillMenuSourceFilter.reirin, state.skill_menu.source_filter);
    state.skill_menu = .{};
    try McpTestApp.R.begin_focus(&app, "missing");
    try std.testing.expectEqual(skill_runtime.SkillMenuSourceFilter.all, state.skill_menu.source_filter);
    try std.testing.expectEqual(@as(usize, 0), state.skill_menu.selected_index);
}

test "skills catalog installs owned entries and skips unknown sources" {
    const alloc = std.testing.allocator;
    var catalog: SkillCatalog = .{};
    defer catalog.deinit();
    {
        var parsed = try parse_test_value(alloc,
            \\{"skills":[{"name":"review","description":"Review code","path":"/s/review/SKILL.md","source":"global_reirin"},
            \\{"name":"ghost","source":"nowhere"}]}
        );
        defer parsed.deinit();
        try catalog.install(alloc, parsed.value);
    }
    // The source message is gone; the catalog owns its bytes.
    try std.testing.expectEqual(@as(usize, 1), catalog.items.len);
    try std.testing.expectEqualStrings("review", catalog.items[0].name);
    try std.testing.expectEqualStrings("/s/review/SKILL.md", catalog.items[0].path);
    var empty = try parse_test_value(alloc, "{}");
    defer empty.deinit();
    try catalog.install(alloc, empty.value);
    try std.testing.expectEqual(@as(usize, 0), catalog.items.len);
}

test "skills menu clamps, cycles sources, and resets on query change" {
    var menu: SkillMenu = .{};
    menu.move(3, -1, 10);
    try std.testing.expectEqual(@as(usize, 0), menu.selected_index);
    menu.move(3, 5, 10);
    try std.testing.expectEqual(@as(usize, 2), menu.selected_index);
    menu.move(3, 0, 1);
    try std.testing.expectEqual(@as(usize, 2), menu.window_start);
    menu.cycle(1);
    try std.testing.expectEqual(skill_runtime.skill_menu_source_filters[1], menu.source_filter);
    try std.testing.expectEqual(@as(usize, 0), menu.selected_index);
    menu.cycle(-2);
    try std.testing.expectEqual(skill_runtime.skill_menu_source_filters[skill_runtime.skill_menu_source_filters.len - 1], menu.source_filter);
    menu.selected_index = 2;
    menu.sync_query("rev");
    try std.testing.expectEqual(@as(usize, 0), menu.selected_index);
    menu.selected_index = 1;
    menu.sync_query("rev");
    try std.testing.expectEqual(@as(usize, 1), menu.selected_index);
}

test "mcp server refresh keeps the selected identity and leaves stale screens" {
    const alloc = std.testing.allocator;
    var mcp: McpMenu = .{};
    defer mcp.deinit(alloc);
    _ = mcp_menu_state.apply(&mcp.menu, .{ .open = 0 });
    const server =
        \\{"name":"%s","source":"profile","scope":"profile","transport":"stdio","connection":"%s","authentication":"none","required":false,"counts":{"tools":2}}
    ;
    _ = server;
    {
        var parsed = try parse_test_value(alloc,
            \\{"revision":"r1","configuration_issues":["bad entry"],"servers":[
            \\{"name":"alpha","source":"profile","scope":"profile","transport":"stdio","connection":"connecting","authentication":"none","required":false,"counts":{"tools":2}},
            \\{"name":"beta","source":"profile","scope":"profile","transport":"http","connection":"ready","authentication":"none","required":true}]}
        );
        defer parsed.deinit();
        try mcp.install_servers(alloc, parsed.value);
    }
    try std.testing.expectEqual(@as(usize, 2), mcp.servers.items.len);
    try std.testing.expectEqual(mcp_health.ConnectionState.connecting, mcp.servers.items[0].connection);
    try std.testing.expectEqualStrings("bad entry", mcp.servers.issues[0].message);
    try std.testing.expectEqualStrings("r1", mcp.servers.revision.?);
    _ = mcp_menu_state.apply(&mcp.menu, .{ .move = .{ .delta = 1, .item_count = 2, .visible_count = 2 } });
    _ = mcp_menu_state.apply(&mcp.menu, .show_details);
    {
        // beta moves to index 0 and stays selected.
        var parsed = try parse_test_value(alloc,
            \\{"servers":[{"name":"beta","source":"profile","scope":"profile","transport":"http","connection":"ready","authentication":"none"},
            \\{"name":"alpha","source":"profile","scope":"profile","transport":"stdio","connection":"ready","authentication":"none"}]}
        );
        defer parsed.deinit();
        try mcp.install_servers(alloc, parsed.value);
    }
    try std.testing.expectEqual(@as(usize, 0), mcp.menu.selected_server_index);
    try std.testing.expectEqualStrings("beta", mcp.selected_server_name().?);
    try std.testing.expectEqual(mcp_menu_state.Screen.details, mcp.menu.screen);
    {
        // The selected server disappears: details closes back to servers.
        var parsed = try parse_test_value(alloc,
            \\{"servers":[{"name":"alpha","source":"profile","scope":"profile","transport":"stdio","connection":"ready","authentication":"none"}]}
        );
        defer parsed.deinit();
        try mcp.install_servers(alloc, parsed.value);
    }
    try std.testing.expectEqual(mcp_menu_state.Screen.browse, mcp.menu.screen);
    try std.testing.expectEqual(mcp_menu_state.Section.servers, mcp.menu.section);
    try std.testing.expectEqualStrings("alpha", mcp.selected_server_name().?);
}

test "mcp catalogs parse tools resources and prompts into the shared projection" {
    const alloc = std.testing.allocator;
    var mcp: McpMenu = .{};
    defer mcp.deinit(alloc);
    _ = mcp_menu_state.apply(&mcp.menu, .{ .open = 0 });
    {
        var parsed = try parse_test_value(alloc,
            \\{"tools":["mcp_fixture_echo","mcp_fixture_sum"]}
        );
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 2), try mcp.install_catalog(alloc, .tools, parsed.value));
    }
    {
        var parsed = try parse_test_value(alloc,
            \\{"resources":[{"server_name":"fixture","uri":"custom://alpha","name":"alpha"}],
            \\"templates":[{"server_name":"fixture","uri":"custom://project/{path}","name":"project"}]}
        );
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 2), try mcp.install_catalog(alloc, .resources, parsed.value));
    }
    {
        var parsed = try parse_test_value(alloc,
            \\{"prompts":[{"server_name":"fixture","name":"review","title":"Review prompt","arguments":[{"name":"topic","required":true},{"name":"tone"}]}]}
        );
        defer parsed.deinit();
        try std.testing.expectEqual(@as(usize, 1), try mcp.install_catalog(alloc, .prompts, parsed.value));
    }
    mcp.menu.section = .resources;
    const projection = mcp.projection("");
    try std.testing.expectEqual(@as(usize, 2), projection.itemCount());
    try std.testing.expect(projection.resourceAt(1).?.is_template);
    try std.testing.expectEqualStrings("mcp_fixture_sum", projection.toolAt(1).?);
    const prompt = projection.promptAt(0).?;
    try std.testing.expectEqualStrings("Review prompt", prompt.title.?);
    try std.testing.expectEqual(@as(usize, 2), prompt.arguments.len);
    try std.testing.expect(prompt.arguments[0].required);
    try std.testing.expect(!prompt.arguments[1].required);
}

test "mcp add form and argument values are owned across transitions" {
    const alloc = std.testing.allocator;
    var mcp: McpMenu = .{};
    defer mcp.deinit(alloc);
    try mcp.add_form.set(alloc, 0, "menu_http");
    try mcp.add_form.set(alloc, 1, "http://127.0.0.1/mcp");
    try std.testing.expectError(error.McpMenuInvalidField, mcp.add_form.set(alloc, 3, "x"));
    try std.testing.expectEqualStrings("menu_http", mcp.projection("").add_name);
    const fields = try alloc.alloc(menu_models.MenuArgumentField, 2);
    fields[0] = .{ .name = try alloc.dupe(u8, "topic"), .required = true };
    fields[1] = .{ .name = try alloc.dupe(u8, "tone"), .required = false };
    mcp.replace_arguments(alloc, fields);
    try std.testing.expect(!mcp.arguments_valid());
    try mcp.set_argument(alloc, 0, "alpha");
    try std.testing.expect(mcp.arguments_valid());
    try mcp.set_feedback(alloc, "saved");
    try mcp.set_feedback(alloc, null);
    try std.testing.expect(mcp.feedback == null);
}

test "closing the surface keeps the cached skills catalog" {
    const alloc = std.testing.allocator;
    var state: State = .{ .active = true, .surface = .skills };
    defer state.deinit(alloc);
    var parsed = try parse_test_value(alloc,
        \\{"skills":[{"name":"review","description":"","path":"/r","source":"global_reirin"}]}
    );
    defer parsed.deinit();
    try state.skills.install(alloc, parsed.value);
    try state.mcp.set_feedback(alloc, "transient");
    state.close(alloc);
    try std.testing.expect(!state.active);
    try std.testing.expect(state.mcp.feedback == null);
    try std.testing.expectEqual(@as(usize, 1), state.skills.items.len);
}

const McpTestApp = struct {
    const catalogs_mod = @import("daemon_catalogs.zig");
    const R = Runtime(McpTestApp);
    alloc: Allocator,
    locale: @import("../core/i18n/i18n.zig").Locale = .en,
    shell: struct {
        layout: @import("../core/shared/types.zig").Layout = .{ .rows = 36, .cols = 110, .content_bottom = 0, .divider_top_row = 0, .input_row = 0, .divider_bottom_row = 0, .hint_row = 0 },
        render_requests: @import("render_request.zig").RenderRequestState = .{},
    } = .{},
    input: struct { skills_picker_budget: u16 = 1 } = .{},
    input_runtime: @import("../core/input/runtime.zig").Runtime = .{},
    surfaces: struct {
        catalogs: catalogs_mod.State = .{},
        composer: ?@import("../core/input/composer_stash.zig").State = null,
        deferred_draft: ?std.json.Parsed(Value) = null,
        interaction: ?u8 = null,
    } = .{},
    draft_dirty: bool = false,
    draft_inflight: ?u64 = null,
    submit_inflight: ?u64 = null,
    next_id: u64 = 0,
    sent: std.ArrayList([]u8) = .empty,
    pending_snapshot: ?Owned = null,
    notices: std.ArrayList([]u8) = .empty,

    fn deinit(self: *McpTestApp) void {
        self.surfaces.catalogs.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        for (self.sent.items) |line| self.alloc.free(line);
        self.sent.deinit(self.alloc);
        if (self.pending_snapshot) |*owned| owned.deinit();
        for (self.notices.items) |line| self.alloc.free(line);
        self.notices.deinit(self.alloc);
    }
    pub fn send(self: *McpTestApp, method: []const u8, params: anytype) !u64 {
        const line = try std.json.Stringify.valueAlloc(self.alloc, .{ .method = method, .params = params }, .{});
        errdefer self.alloc.free(line);
        try self.sent.append(self.alloc, line);
        self.next_id += 1;
        return self.next_id;
    }
    pub fn session_id(_: *const McpTestApp) ?[]const u8 {
        return "session-1";
    }
    pub fn snapshot(self: *const McpTestApp) ?Value {
        return if (self.pending_snapshot) |owned| owned.value else null;
    }
    pub fn notice(_: *McpTestApp, _: []const u8, _: []const u8) !void {}
    pub fn writeDomainNotice(self: *McpTestApp, value: @import("../core/shared/types.zig").SemanticNotice, _: bool) !void {
        try self.notices.append(self.alloc, try value.body.render(self.alloc, self.locale));
    }
    pub fn draft_changed(_: *McpTestApp) !void {}
    pub fn install_draft(_: *McpTestApp, _: Value) !void {}

    fn mcp(self: *McpTestApp) *McpMenu {
        return &self.surfaces.catalogs.extras.mcp;
    }
    fn key(self: *McpTestApp, byte: u8) !void {
        try std.testing.expect(try R.route_input(self, .{ .raw = .{ .byte = byte } }));
    }
    fn respond(self: *McpTestApp, id: u64, json: []const u8) !bool {
        var parsed = try parse_test_value(self.alloc, json);
        defer parsed.deinit();
        return R.apply_response(self, id, "", parsed.value);
    }
    /// What central interaction sync asks for each pending host interaction.
    fn owns(self: *McpTestApp, json: []const u8) !bool {
        var parsed = try parse_test_value(self.alloc, json);
        defer parsed.deinit();
        return R.owns_interaction(self, parsed.value);
    }
    fn last(self: *const McpTestApp) []const u8 {
        return self.sent.items[self.sent.items.len - 1];
    }
    fn contains(self: *const McpTestApp, needle: []const u8) bool {
        return std.mem.find(u8, self.last(), needle) != null;
    }
    /// The `intent_id` the last `_reirin/mcp/action` carried.
    fn intent(self: *const McpTestApp, buffer: *[32]u8) ![]const u8 {
        var parsed = try parse_test_value(self.alloc, self.last());
        defer parsed.deinit();
        try std.testing.expectEqualStrings("_reirin/mcp/action", string(field(parsed.value, "method")).?);
        const token = string(field(field(parsed.value, "params"), "intent_id")) orelse return error.TestExpectedIntent;
        try std.testing.expectEqual(@as(usize, 32), token.len);
        @memcpy(buffer, token);
        return buffer;
    }
    fn confirmation_item(alloc: Allocator, id: []const u8, token: []const u8) ![]u8 {
        return std.fmt.allocPrint(alloc,
            \\{{"interaction_id":"{s}","kind":"confirm","menu":true,"menu_intent_id":"{s}","title":"MCP server","detail":"menu_http","origin":{{"kind":"root"}}}}
        , .{ id, token });
    }
};

test "project MCP trust choice is main's inline prompt and waits for the menu to close" {
    const alloc = std.testing.allocator;
    var app: McpTestApp = .{ .alloc = alloc };
    defer app.deinit();
    const item_json =
        \\{"interaction_id":"trust-1","kind":"choice","project_mcp_server":"fixture","prompt":"Project MCP server 'fixture' is defined in .mcp.json.","options":[]}
    ;
    app.pending_snapshot = try parse_test_value(alloc, "{\"interactions\":[" ++ item_json ++ "]}");
    try std.testing.expect(try McpTestApp.R.open(&app, "mcp"));
    try std.testing.expect(try app.owns(item_json));
    // The open menu owns input: nothing is written and keys stay with it.
    try std.testing.expectEqual(@as(usize, 0), app.notices.items.len);
    try std.testing.expect(!try McpTestApp.R.route_project_prompt(&app, .{ .raw = .{ .byte = '3' } }));
    app.surfaces.catalogs.close(alloc);
    try std.testing.expect(try app.owns(item_json));
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expect(std.mem.find(u8, app.notices.items[0], "[1] approve  [2] approve all  [3] reject  [esc] dismiss remaining prompts") != null);
    // Re-offering the same interaction never writes it twice.
    try std.testing.expect(try app.owns(item_json));
    try std.testing.expectEqual(@as(usize, 1), app.notices.items.len);
    try std.testing.expect(try McpTestApp.R.route_project_prompt(&app, .{ .raw = .{ .byte = 'x' } }));
    try std.testing.expect(try McpTestApp.R.route_project_prompt(&app, .{ .raw = .{ .byte = '3' } }));
    try std.testing.expect(app.contains("\"_reirin/interaction/respond\""));
    try std.testing.expect(app.contains("\"selected\":[\"reject\"]"));
    try std.testing.expect(app.surfaces.catalogs.extras.project_prompt == null);
}

test "mcp menu owns its confirmation before the action reply and answers it inline" {
    const alloc = std.testing.allocator;
    var app: McpTestApp = .{ .alloc = alloc };
    defer app.deinit();
    try std.testing.expect(try McpTestApp.R.open(&app, "mcp"));
    try std.testing.expect(try app.respond(app.next_id,
        \\{"servers":[{"name":"menu_http","source":"profile","scope":"profile","transport":"http","connection":"ready","authentication":"none"}]}
    ));
    try app.key('\r');
    try app.key('D');
    const action = app.next_id;
    var buffer: [32]u8 = undefined;
    const token = try app.intent(&buffer);
    // A menu confirmation for some other request is never adopted.
    try std.testing.expect(!try app.owns(
        \\{"interaction_id":"foreign","kind":"confirm","menu":true,"menu_intent_id":"00000000000000000000000000000000"}
    ));
    try std.testing.expect(!try app.owns(
        \\{"interaction_id":"generic","kind":"confirm","title":"MCP server","detail":"menu_http"}
    ));
    // The host publishes the confirmation before replying to the action.
    const item = try McpTestApp.confirmation_item(alloc, "confirm-1", token);
    defer alloc.free(item);
    try std.testing.expect(try app.owns(item));
    try std.testing.expectEqualStrings("confirm-1", app.mcp().confirmation.?);
    try std.testing.expectEqual(mcp_menu_state.Screen.confirm, app.mcp().menu.screen);
    try std.testing.expectEqual(@as(?mcp_menu_state.Action, .remove), app.mcp().menu.confirmation_action);
    try std.testing.expect(try app.respond(action,
        \\{"kind":"interaction","interaction_id":"confirm-1"}
    ));
    try std.testing.expectEqual(mcp_menu_state.Screen.confirm, app.mcp().menu.screen);
    try std.testing.expectEqual(@as(?mcp_menu_state.Action, .remove), app.mcp().menu.confirmation_action);
    try std.testing.expect(app.mcp().menu.pending_generation == null);
    try app.key('\r');
    try std.testing.expect(app.contains("\"method\":\"_reirin/mcp/confirm\""));
    try std.testing.expect(app.contains("\"interaction_id\":\"confirm-1\",\"confirmed\":true"));
    // Answered but not yet resolved by the host: still the menu's.
    try std.testing.expect(try app.owns(item));
    try std.testing.expect(try app.respond(app.next_id,
        \\{"feedback":null,"failed":false,"servers":[]}
    ));
    try std.testing.expect(app.surfaces.catalogs.extras.active);
    try std.testing.expectEqual(mcp_menu_state.Screen.browse, app.mcp().menu.screen);
    try std.testing.expectEqual(@as(usize, 0), app.mcp().servers.items.len);
}

test "mcp bulk trust reload reply keeps the menu open and refreshes rows in place" {
    const alloc = std.testing.allocator;
    var app: McpTestApp = .{ .alloc = alloc };
    defer app.deinit();
    try std.testing.expect(try McpTestApp.R.open(&app, "mcp"));
    try std.testing.expect(try app.respond(app.next_id,
        \\{"servers":[{"name":"alpha","source":"workspace","scope":"workspace","workspace_admission":"pending","transport":"stdio","connection":"disconnected"},
        \\{"name":"profile_fixture","source":"profile","scope":"profile","transport":"stdio","connection":"ready"}]}
    ));
    try app.key('P');
    const action = app.next_id;
    var buffer: [32]u8 = undefined;
    const token = try app.intent(&buffer);
    try std.testing.expect(try app.respond(action,
        \\{"kind":"interaction","interaction_id":"bulk-1"}
    ));
    // The reply won the race this time; the later snapshot item is still the menu's.
    const item = try McpTestApp.confirmation_item(alloc, "bulk-1", token);
    defer alloc.free(item);
    try std.testing.expect(try app.owns(item));
    try std.testing.expectEqual(@as(?mcp_menu_state.Action, .trust_approve_all), app.mcp().menu.confirmation_action);
    try app.key('\r');
    // Answered through the menu request, whose reply carries the reload result
    // that the generic prompt path would have published as the only outcome.
    try std.testing.expect(app.contains("\"method\":\"_reirin/mcp/confirm\""));
    try std.testing.expect(app.contains("\"interaction_id\":\"bulk-1\",\"confirmed\":true"));
    try std.testing.expect(try app.respond(app.next_id,
        \\{"feedback":"MCP configuration reloaded.","failed":false,"servers":[
        \\{"name":"alpha","source":"workspace","scope":"workspace","workspace_admission":"approved","transport":"stdio","connection":"ready"},
        \\{"name":"profile_fixture","source":"profile","scope":"profile","transport":"stdio","connection":"ready"}]}
    ));
    try std.testing.expect(app.surfaces.catalogs.extras.active);
    try std.testing.expectEqual(mcp_menu_state.Screen.browse, app.mcp().menu.screen);
    try std.testing.expectEqualStrings("MCP configuration reloaded.", app.mcp().feedback.?);
    try std.testing.expectEqual(mcp_health.ConnectionState.ready, app.mcp().servers.items[0].connection);
    try std.testing.expectEqualStrings("alpha", app.mcp().selected_server_name().?);
}

test "mcp confirmation arriving after the user backed out is declined, never handed to the generic prompt" {
    const alloc = std.testing.allocator;
    var app: McpTestApp = .{ .alloc = alloc };
    defer app.deinit();
    try std.testing.expect(try McpTestApp.R.open(&app, "mcp"));
    try std.testing.expect(try app.respond(app.next_id,
        \\{"servers":[{"name":"profile_fixture","source":"profile","scope":"profile","transport":"stdio","connection":"ready"}]}
    ));
    try app.key('Z');
    var buffer: [32]u8 = undefined;
    const token = try app.intent(&buffer);
    try std.testing.expect(try McpTestApp.R.route_input(&app, .{ .action = .{ .action = .escape } }));
    try std.testing.expectEqual(mcp_menu_state.Screen.browse, app.mcp().menu.screen);
    const item = try McpTestApp.confirmation_item(alloc, "reset-1", token);
    defer alloc.free(item);
    try std.testing.expect(try app.owns(item));
    try std.testing.expect(app.contains("\"interaction_id\":\"reset-1\",\"confirmed\":false"));
    try std.testing.expectEqual(mcp_menu_state.Screen.browse, app.mcp().menu.screen);
    try std.testing.expect(app.mcp().confirmation == null);
}
