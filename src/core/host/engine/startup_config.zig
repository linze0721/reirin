//! Product startup configuration, credential policy and captured-environment loading.
//! Terminal admission, recording and notification playback remain client-local.
const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../../shared/mem_utils.zig");
const io_mod = @import("../../shared/io.zig");
const test_env = @import("../../shared/test_env.zig");
const agent_steps = @import("../../config/agent_steps.zig");
const config_runtime = @import("../../config/config_runtime.zig");
const i18n = @import("../../i18n/i18n.zig");
const auth_runtime = @import("../../auth/auth_runtime.zig");
const credentials = @import("../../auth/credentials.zig");
const provider_keys = @import("../../auth/provider_keys.zig");
const model_provider = @import("../../config/model_provider.zig");
const configured_provider = @import("../../config/configured_provider.zig");
const workspace_access = @import("../../workspace/workspace_access.zig");
const tool_result_limits = @import("../../tooling/tool_result_limits.zig");
const types = @import("../../shared/types.zig");
const test_fixtures = @import("../../shared/test_fixtures.zig");
const Allocator = std.mem.Allocator;
const PermissionMode = types.PermissionMode;
const default_permission_mode = config_runtime.default_permission_mode;

pub const StartupState = struct {
    workspace_root: []u8 = &.{},
    workspace_access: workspace_access.WorkspaceAccess = .{},
    credential: ?credentials.Credential = null,
    credential_load_failure: ?credentials.LoadFailure = null,
    auth_mode: credentials.AuthMode = .local,
    configured_providers: @import("../../config/configured_provider.zig").Registry = .{},
    model_requests_blocked: bool = false,
    provider: model_provider.ProviderId = .unselected,
    selected_model: []u8 = &.{},
    configured_model: []u8 = &.{},
    model_source: config_runtime.ModelSource = .compiled_default,
    permission_mode: PermissionMode = default_permission_mode,
    yolo_acknowledged: bool = false,
    permission_rules: types.PermissionRuleSet = .{},
    agent_step_limit: usize,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    context_limits: config_runtime.context_limits.Values = .{},
    context_enabled: bool = true,
    fast_mode: bool = false,
    fast_mode_model_bound: bool = false,
    fast_mode_source: config_runtime.ConfigSource = .compiled_default,
    /// Settings `animations`; null resolves to `full`.
    animations: ?config_runtime.motion_level.MotionLevel = null,
    prompt_history_enabled: bool = true,
    prompt_history_store_allowed: bool = true,
    config_diagnostics: []config_runtime.ConfigDiagnostic = &.{},
    effort: types.ReasoningEffort = .auto,
    output_style: config_runtime.output_style.Style = .result_first,
    output_style_explicit: bool = false,
    language: i18n.Language = .auto,
    /// Environment-derived locale cached once, including when language is explicit.
    auto_locale: i18n.Locale = .en,
    locale: i18n.Locale = .en,
    compaction_strategy: config_runtime.compaction_strategy.Strategy = .summary,
    auto_compaction: bool = true,
    compaction_trigger_k: ?u32 = null,
    snapcompact_overflow: config_runtime.snapcompact_overflow.Policy = .summarize,
    tool_call_mode: config_runtime.tool_call_mode.Mode = .native,
    computer_use: bool = false,
    computer_virtual_desktop: bool = false,
    computer_native_tools: config_runtime.computer_native_tools.ComputerNativeTools = .off,
    code_language: config_runtime.code_language.Language = .javascript,
    speculation: bool = true,
    /// Resolved review-model override for automatic permission review. Owned;
    /// empty uses the provider's reviewer_model or the turn model.
    review_model: []u8 = &.{},
    prompt_correction: bool = false,
    cot_review: bool = false,
    progress_tracker: bool = false,
    /// Profile `review_engine`; `cloud` applies only while a gateway is usable.
    review_engine: config_runtime.review_engine.Engine = .model,
    session_search: bool = false,
    architecture: bool = false,
    shinu: bool = false,
    daemon_autostart: bool = false,
    daemon_autostart_read_failed: bool = false,
    remote_access: bool = true,
    update_check: bool = true,
    /// Automatic workspace file checkpoints.
    file_snapshots: bool = false,
    notification_turn_end: bool = false,
    notification_attention_required: bool = false,
    notification_max: bool = false,
    theme_monitor_enabled: bool = false,
    theme: ?[]const u8 = null,

    pub fn deinit(self: *StartupState, alloc: Allocator) void {
        self.workspace_access.deinit(alloc);
        self.configured_providers.deinit(alloc);
        mem_utils.free(alloc, self.workspace_root);
        if (self.credential) |*credential| credential.deinit(alloc);
        mem_utils.free(alloc, self.selected_model);
        mem_utils.free(alloc, self.configured_model);
        mem_utils.free(alloc, self.review_model);
        self.permission_rules.deinit(alloc);
        for (self.config_diagnostics) |*diagnostic| diagnostic.deinit(alloc);
        mem_utils.free(alloc, self.config_diagnostics);
        if (self.theme) |value| mem_utils.free(alloc, value);
        self.* = .{ .agent_step_limit = self.agent_step_limit };
    }

    /// Each writable host owns an independent copy of connection startup policy.
    pub fn dupe(self: *const StartupState, alloc: Allocator) !StartupState {
        var copy = self.*;
        copy.workspace_root = &.{};
        copy.workspace_access = .{};
        copy.configured_providers = .{};
        copy.credential = null;
        copy.selected_model = &.{};
        copy.configured_model = &.{};
        copy.review_model = &.{};
        copy.permission_rules = .{};
        copy.config_diagnostics = &.{};
        copy.theme = null;
        errdefer copy.deinit(alloc);
        copy.workspace_root = try mem_utils.dupe(alloc, self.workspace_root);
        copy.workspace_access = try self.workspace_access.clone(alloc);
        copy.configured_providers = try self.configured_providers.dupe(alloc);
        if (self.credential) |value| copy.credential = try value.clone(alloc);
        copy.selected_model = try mem_utils.dupe(alloc, self.selected_model);
        copy.configured_model = try mem_utils.dupe(alloc, self.configured_model);
        copy.review_model = try mem_utils.dupe(alloc, self.review_model);
        copy.permission_rules = try types.dupePermissionRuleSet(alloc, self.permission_rules);
        const diagnostics = try alloc.alloc(config_runtime.ConfigDiagnostic, self.config_diagnostics.len);
        var count: usize = 0;
        errdefer {
            for (diagnostics[0..count]) |*diagnostic| diagnostic.deinit(alloc);
            alloc.free(diagnostics);
        }
        for (self.config_diagnostics, diagnostics) |source, *target| {
            target.* = source;
            target.setting_key = if (source.setting_key) |value| try mem_utils.dupe(alloc, value) else null;
            errdefer if (target.setting_key) |value| mem_utils.free(alloc, value);
            target.recovery_path = if (source.recovery_path) |value| try mem_utils.dupe(alloc, value) else null;
            count += 1;
        }
        if (self.theme) |value| copy.theme = try mem_utils.dupe(alloc, value);
        copy.config_diagnostics = diagnostics;
        return copy;
    }

    pub fn takeWorkspaceRoot(self: *StartupState) []u8 {
        const value = self.workspace_root;
        self.workspace_root = &.{};
        return value;
    }

    pub fn takeWorkspaceAccess(self: *StartupState) workspace_access.WorkspaceAccess {
        const value = self.workspace_access;
        self.workspace_access = .{};
        return value;
    }

    pub fn modelCatalogAccess(self: *const StartupState) credentials.CatalogAccess {
        if (self.auth_mode == .host_managed) return .host_managed;
        return credentials.catalogAccessAt(self.credential, io_mod.milliTimestamp());
    }

    pub fn takeCredential(self: *StartupState) ?credentials.Credential {
        const value = self.credential;
        self.credential = null;
        return value;
    }

    pub fn takeSelectedModel(self: *StartupState) []u8 {
        const value = self.selected_model;
        self.selected_model = &.{};
        return value;
    }

    /// Applies an interactive launch `--model` override and drops
    /// compiled-default fast mode. An explicit `--fast` restores fast separately.
    pub fn applyLaunchModelOverride(self: *StartupState, alloc: Allocator, model: []const u8) !void {
        const owned = try mem_utils.dupe(alloc, model);
        mem_utils.free(alloc, self.selected_model);
        self.selected_model = owned;
        self.model_source = .launch_override;
        if (self.fast_mode_source == .compiled_default) {
            self.fast_mode = false;
            self.fast_mode_model_bound = false;
        }
    }

    /// Applies the per-launch `--effort`/`--fast` overrides after session
    /// preferences are configured, so the flags shape runtime state without
    /// rewriting what the workspace or session stored.
    pub fn applyLaunchTurnOverrides(self: *StartupState, effort: ?types.ReasoningEffort, fast: ?bool) void {
        if (effort) |value| self.effort = value;
        if (fast) |value| {
            self.fast_mode = value;
            // An explicit --fast is bound to the launch model selection so the
            // footer indicator reflects it; --no-fast clears the binding.
            self.fast_mode_model_bound = value;
        }
    }

    /// A process-local override reuses the startup environment snapshot.
    pub fn applyLaunchLanguageOverride(self: *StartupState, language: ?i18n.Language) void {
        if (language) |value| self.language = value;
        self.locale = self.language.locale(self.auto_locale);
    }

    pub fn takePermissionRules(self: *StartupState) types.PermissionRuleSet {
        const value = self.permission_rules;
        self.permission_rules = .{};
        return value;
    }
};

pub const StartupStatus = struct {
    workspace_root: []u8,
    locale: i18n.Locale = .en,
    provider_endpoint: ?[]u8 = null,
    provider: model_provider.ProviderId = .unselected,
    selected_model: []const u8,
    owned_selected_model: ?[]u8 = null,
    auth: auth_runtime.StatusSnapshot = .{},
    /// Owned ids of configured providers whose credential resolves.
    connected_providers: []const []const u8 = &.{},
    permission_mode: PermissionMode,
    agent_step_limit: usize,
    config_diagnostics: []config_runtime.ConfigDiagnostic = &.{},

    pub fn deinit(self: *StartupStatus, alloc: Allocator) void {
        mem_utils.free(alloc, self.workspace_root);
        if (self.provider_endpoint) |endpoint| mem_utils.free(alloc, endpoint);
        if (self.owned_selected_model) |model| mem_utils.free(alloc, model);
        self.auth.deinit(alloc);
        for (self.connected_providers) |id| mem_utils.free(alloc, id);
        mem_utils.free(alloc, self.connected_providers);
        for (self.config_diagnostics) |*diagnostic| diagnostic.deinit(alloc);
        mem_utils.free(alloc, self.config_diagnostics);
        self.* = undefined;
    }
};

pub fn loadStartupState(
    alloc: Allocator,
    default_agent_step_limit: usize,
) !StartupState {
    return loadStartupStateWithAuthMode(alloc, default_agent_step_limit, .local);
}

pub fn loadStartupStateWithAuthMode(
    alloc: Allocator,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateFromOwnedWorkspace(alloc, workspace_root, default_agent_step_limit, auth_mode, null, .model_request, null, null, null, null);
}

pub fn loadStartupStateWithoutCredentials(alloc: Allocator, default_agent_step_limit: usize) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateFromOwnedWorkspace(alloc, workspace_root, default_agent_step_limit, .local, null, .local_surface, null, null, null, null);
}

pub fn loadEmbeddedStartupState(
    alloc: Allocator,
    home_dir: []const u8,
    workspace_root: []const u8,
    default_agent_step_limit: usize,
) !StartupState {
    const owned_workspace_root = try io_mod.realpathAlloc(alloc, workspace_root);
    return loadStartupStateFromOwnedWorkspace(
        alloc,
        owned_workspace_root,
        default_agent_step_limit,
        .local,
        home_dir,
        .local_surface,
        null,
        null,
        null,
        null,
    );
}

/// Loads an embedded session without consulting or configuring process globals.
pub fn loadEmbeddedStartupStateWithEnvironment(
    alloc: Allocator,
    home_dir: []const u8,
    workspace_root: []const u8,
    default_agent_step_limit: usize,
    environment: *const std.process.Environ.Map,
) !StartupState {
    const owned_workspace_root = try io_mod.realpathAlloc(alloc, workspace_root);
    return loadStartupStateFromOwnedWorkspace(alloc, owned_workspace_root, default_agent_step_limit, .local, home_dir, .local_surface, null, environment, null, null);
}

/// SDK hosts configure providers with the settings schema subset
/// `{"providers":{...},"model":"<provider>/<model>","search_model"?,"vision_model"?}`.
/// Null `settings_json` leaves no provider selected (initialize then reports
/// the missing-provider error).
pub fn loadLibreirinStartupState(
    alloc: Allocator,
    workspace_root: []const u8,
    settings_json: ?[]const u8,
    default_agent_step_limit: usize,
) !StartupState {
    const owned_workspace = try mem_utils.dupe(alloc, workspace_root);
    errdefer mem_utils.free(alloc, owned_workspace);
    var host_settings = try parseHostProviderSettings(alloc, settings_json orelse return error.NoProviderConfigured);
    errdefer host_settings.registry.deinit(alloc);
    errdefer mem_utils.free(alloc, host_settings.model);
    const configured_model = try mem_utils.dupe(alloc, host_settings.model);
    const auto_locale = i18n.resolve(.auto);
    return .{
        .workspace_root = owned_workspace,
        .auto_locale = auto_locale,
        .locale = auto_locale,
        .auth_mode = .host_managed,
        .configured_providers = host_settings.registry,
        .provider = host_settings.provider,
        .selected_model = host_settings.model,
        .configured_model = configured_model,
        .permission_mode = .auto,
        .agent_step_limit = default_agent_step_limit,
        .context_enabled = false,
        .prompt_history_enabled = false,
        .prompt_history_store_allowed = false,
    };
}

const HostProviderSettings = struct {
    registry: configured_provider.Registry,
    provider: model_provider.ProviderId,
    /// Owned.
    model: []u8,
};

fn parseHostProviderSettings(alloc: Allocator, json: []const u8) !HostProviderSettings {
    if (json.len > 1024 * 1024) return error.InvalidHostProviderSettings;
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, json, .{ .duplicate_field_behavior = .@"error" }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidHostProviderSettings,
    };
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidHostProviderSettings,
    };
    for (root.keys()) |key| {
        for ([_][]const u8{ "providers", "model", "search_model", "vision_model" }) |allowed| {
            if (std.mem.eql(u8, key, allowed)) break;
        } else return error.InvalidHostProviderSettings;
    }
    var registry = configured_provider.Registry.parse(alloc, root.get("providers") orelse return error.NoProviderConfigured) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidHostProviderSettings,
    };
    errdefer registry.deinit(alloc);
    const model_value = root.get("model") orelse return error.ConfiguredModelNotSelected;
    if (model_value != .string) return error.InvalidHostProviderSettings;
    const model_ref = configured_provider.ModelRef.parse(registry, model_value.string) catch return error.InvalidHostProviderSettings;
    const provider = (model_provider.parse(model_ref.provider_id) orelse return error.InvalidHostProviderSettings).bind(registry) catch return error.InvalidHostProviderSettings;
    inline for (.{ "search_model", "vision_model" }) |key| if (root.get(key)) |value| {
        if (value != .string) return error.InvalidHostProviderSettings;
        const ref = configured_provider.ModelRef.parse(registry, value.string) catch return error.InvalidHostProviderSettings;
        @field(registry, key) = try ref.dupe(alloc);
    };
    return .{ .registry = registry, .provider = provider, .model = try mem_utils.dupe(alloc, model_ref.model) };
}

pub fn loadCatalogStartupStateWithAuthMode(
    alloc: Allocator,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateFromOwnedWorkspace(alloc, workspace_root, default_agent_step_limit, auth_mode, null, .model_request, provider_override, null, null, null);
}

/// Session startup has an explicit workspace and authoritative captured map.
/// The captured environment provides the profile home and OS locale; provider
/// keys come from that profile's credential store.
pub fn loadCatalogStartupStateWithEnvironment(
    alloc: Allocator,
    workspace_root: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    environment: *const std.process.Environ.Map,
) !StartupState {
    const owned_workspace_root = try io_mod.realpathAlloc(alloc, workspace_root);
    return loadStartupStateFromOwnedWorkspace(alloc, owned_workspace_root, default_agent_step_limit, auth_mode, environment.get("HOME"), .model_request, provider_override, environment, null, null);
}

pub const SessionStartupOptions = struct {
    workspace_root: []const u8,
    home_dir: ?[]const u8 = null,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId = null,
    model_override: ?[]const u8 = null,
    /// Native interactive hosts create a writable session before admission.
    interactive: bool = false,
    environment: ?*const std.process.Environ.Map = null,
    /// On configuration rejection the caller owns this diagnostic with `alloc`.
    config_diagnostic: ?*?config_runtime.ConfigDiagnostic = null,
};

/// Retains the rejected field for the host while preserving ordinary startup
/// policy and the captured session environment.
pub fn loadSessionStartupState(alloc: Allocator, options: SessionStartupOptions) !StartupState {
    const workspace = try io_mod.realpathAlloc(alloc, options.workspace_root);
    var startup = try loadStartupStateFromOwnedWorkspace(
        alloc,
        workspace,
        options.default_agent_step_limit,
        options.auth_mode,
        options.home_dir orelse if (options.environment) |map| map.get("HOME") else null,
        if (options.interactive) .interactive_shell else .model_request,
        options.provider_override,
        options.environment,
        options.config_diagnostic,
        options.model_override,
    );
    startup.auth_mode = options.auth_mode;
    return startup;
}

pub fn loadStartupStatus(
    alloc: Allocator,
    default_agent_step_limit: usize,
) !StartupStatus {
    return loadStartupStatusWithAuthMode(alloc, default_agent_step_limit, .local);
}

pub fn loadStartupStatusWithAuthMode(
    alloc: Allocator,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
) !StartupStatus {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    errdefer mem_utils.free(alloc, workspace_root);

    var detailed = try config_runtime.loadMergedSettingsDetailed(alloc, workspace_root);
    defer detailed.deinit(alloc);
    const settings = &detailed.settings;

    const configured_selection = optionalProviderSelection(settings, null);
    const selected_model = try mem_utils.dupe(alloc, configured_selection.model);
    errdefer mem_utils.free(alloc, selected_model);

    var auth_status = if (auth_mode == .host_managed)
        auth_runtime.StatusSnapshot{
            .provider = configured_selection.provider,
            .provider_configured = true,
            .active_source = .host_managed,
        }
    else
        try auth_runtime.loadStatusSnapshotForProvider(
            alloc,
            if (configured_selection.provider.isSelected()) configured_selection.provider else null,
        );
    errdefer auth_status.deinit(alloc);

    const definitions: @import("../../config/configured_provider.zig").Registry = settings.providers orelse .{};
    const connected = try ownedConnectedProviders(alloc, definitions);
    errdefer {
        for (connected) |id| mem_utils.free(alloc, id);
        mem_utils.free(alloc, connected);
    }
    const result = StartupStatus{
        .workspace_root = workspace_root,
        .locale = i18n.resolve(settings.language orelse .auto),
        .provider_endpoint = if (definitions.get(configured_selection.provider.label())) |definition| try mem_utils.dupe(alloc, definition.base_url) else null,
        .provider = configured_selection.provider,
        .selected_model = selected_model,
        .owned_selected_model = selected_model,
        .auth = auth_status,
        .connected_providers = connected,
        .permission_mode = settings.permission_mode orelse default_permission_mode,
        .agent_step_limit = agent_steps.resolveMaxAgentSteps(settings.max_agent_steps, default_agent_step_limit),
        .config_diagnostics = detailed.diagnostics,
    };
    detailed.diagnostics = &.{};
    return result;
}

fn ownedConnectedProviders(alloc: Allocator, registry: @import("../../config/configured_provider.zig").Registry) ![]const []const u8 {
    const borrowed = try credentials.connectedProviders(alloc, registry);
    defer mem_utils.free(alloc, borrowed);
    const owned = try alloc.alloc([]const u8, borrowed.len);
    var filled: usize = 0;
    errdefer {
        for (owned[0..filled]) |id| mem_utils.free(alloc, id);
        mem_utils.free(alloc, owned);
    }
    for (borrowed) |id| {
        owned[filled] = try mem_utils.dupe(alloc, id);
        filled += 1;
    }
    return owned;
}

pub fn applyWorkspaceLaunch(
    self: *StartupState,
    alloc: Allocator,
    command_line_directories: []const []const u8,
    saved_suppressed: bool,
) !void {
    try self.workspace_access.applyLaunch(
        alloc,
        self.workspace_root,
        command_line_directories,
        saved_suppressed,
    );
}

fn loadStartupStateForWorkspace(alloc: Allocator, workspace_root: []const u8, default_agent_step_limit: usize) !StartupState {
    const owned_workspace_root = try mem_utils.dupe(alloc, workspace_root);
    return loadStartupStateFromOwnedWorkspace(alloc, owned_workspace_root, default_agent_step_limit, .local, null, .local_surface, null, null, null, null);
}

/// Only the interactive shell may load credentials when selected while allowing
/// an absent selection for setup. Local inspection never loads credentials.
const StartupPolicy = enum { model_request, interactive_shell, local_surface };

pub fn loadInteractiveStartupStateWithAuthMode(
    alloc: Allocator,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateFromOwnedWorkspace(alloc, workspace_root, default_agent_step_limit, auth_mode, null, .interactive_shell, provider_override, null, null, null);
}

fn loadStartupStateFromOwnedWorkspace(
    alloc: Allocator,
    owned_workspace_root: []u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    profile_home: ?[]const u8,
    policy: StartupPolicy,
    provider_override: ?model_provider.ProviderId,
    environment: ?*const std.process.Environ.Map,
    config_diagnostic: ?*?config_runtime.ConfigDiagnostic,
    model_override: ?[]const u8,
) !StartupState {
    var environment_scope: ?io_mod.EnvironmentScope = if (environment) |map| io_mod.bindEnvironment(map) else null;
    defer if (environment_scope) |*scope| scope.deinit();
    var state = StartupState{
        .agent_step_limit = default_agent_step_limit,
        .auth_mode = auth_mode,
    };
    errdefer state.deinit(alloc);

    state.workspace_root = owned_workspace_root;
    const home = profile_home orelse io_mod.getenv("HOME");
    var detailed = if (config_diagnostic) |out|
        try config_runtime.loadSessionSettingsDetailed(alloc, home, state.workspace_root, out)
    else if (environment != null or profile_home != null)
        try config_runtime.loadMergedSettingsDetailedFromHome(alloc, home, state.workspace_root)
    else
        try config_runtime.loadMergedSettingsDetailed(alloc, state.workspace_root);
    defer detailed.deinit(alloc);
    const settings = &detailed.settings;
    state.daemon_autostart = settings.daemon_autostart;
    state.remote_access = settings.remote_access orelse true;
    for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.layer != .user) continue;
        if (diagnostic.setting_key) |key| {
            if (!std.mem.eql(u8, key, "daemon_autostart")) continue;
        }
        switch (diagnostic.cause) {
            .malformed_settings, .settings_too_large, .durable_path_unsafe, .private_state_permissions_unsupported => state.daemon_autostart_read_failed = true,
            else => {},
        }
    }
    // A rejected profile cannot safely identify the destination of model data.
    // An unsafe profile path still permits local surfaces and the interactive
    // shell, which starts with model requests blocked until restart.
    if (auth_mode == .local) for (detailed.diagnostics) |*diagnostic| {
        if (diagnostic.layer != .user) continue;
        const rejected = switch (diagnostic.cause) {
            .durable_path_unsafe => policy == .model_request,
            .malformed_settings, .settings_too_large, .invalid_model_id => true,
            else => false,
        };
        if (rejected) {
            if (config_diagnostic) |out| {
                out.* = diagnostic.*;
                diagnostic.setting_key = null;
                diagnostic.recovery_path = null;
            }
            return error.InvalidProfileConfiguration;
        }
        if (diagnostic.cause == .durable_path_unsafe) state.model_requests_blocked = true;
    };

    state.workspace_access = try workspace_access.WorkspaceAccess.init(
        alloc,
        state.workspace_root,
        detailed.additional_directory_sources orelse &.{},
        &.{},
        false,
    );

    // Bind launch provider names against the same registry as profile settings.
    const model_argument = if (model_override) |raw| config_runtime.resolveModelArgument(settings.providers orelse .{}, raw) else null;
    const requested_provider = if (model_argument) |argument| argument.provider orelse provider_override else provider_override;
    const bound_override = if (requested_provider) |override|
        try override.bind(settings.providers orelse .{})
    else
        null;
    var discovered_model: ?[]u8 = null;
    defer if (discovered_model) |model| alloc.free(model);
    const configured_selection = if (model_argument) |argument| blk: {
        const provider = bound_override orelse settings.provider orelse return error.NoProviderConfigured;
        @import("../../session/session_codec.zig").validateModelPreference(argument.model) catch return error.ConfiguredModelNotSelected;
        break :blk model_provider.ProviderSelection{ .provider = provider, .model = argument.model };
    } else switch (policy) {
        .model_request => configuredProviderSelection(settings, bound_override) catch |err| blk: {
            if (err != error.ConfiguredModelNotSelected or auth_mode != .local) return err;
            const provider = (bound_override orelse settings.provider).?;
            const registry = settings.providers orelse return error.UnknownConfiguredProvider;
            const definition = registry.get(provider.label()) orelse return error.UnknownConfiguredProvider;
            discovered_model = try config_runtime.discoverAndSaveProviderDefault(alloc, definition, profile_home orelse io_mod.getenv("HOME"));
            break :blk model_provider.ProviderSelection{ .provider = provider, .model = discovered_model.? };
        },
        .local_surface => optionalProviderSelection(settings, bound_override),
        .interactive_shell => configuredProviderSelection(settings, bound_override) catch optionalProviderSelection(settings, bound_override),
    };
    state.provider = configured_selection.provider;
    state.configured_model = try mem_utils.dupe(alloc, configured_selection.model);
    state.selected_model = try mem_utils.dupe(alloc, configured_selection.model);
    state.model_source = if (bound_override) |override|
        detailed.sources.models.get(model_provider.NameKey.fromProvider(override))
    else
        detailed.model_source orelse .compiled_default;
    if (discovered_model != null) state.model_source = .user_global;
    if (model_override != null) state.model_source = .launch_override;
    state.configured_providers = settings.providers orelse .{};
    settings.providers = null;
    state.config_diagnostics = detailed.diagnostics;
    detailed.diagnostics = &.{};
    state.prompt_history_enabled = settings.prompt_history_enabled orelse true;
    state.prompt_history_store_allowed = detailed.prompt_history_store_allowed;
    if (auth_mode == .local and policy != .local_surface and state.provider.isSelected() and !state.model_requests_blocked) {
        const resolution = try credentials.resolveFromRegistry(alloc, state.configured_providers, state.provider);
        state.credential = resolution.credential;
        state.credential_load_failure = resolution.failure;
    }
    state.permission_mode = settings.permission_mode orelse default_permission_mode;
    state.yolo_acknowledged = settings.yolo_acknowledged orelse false;
    state.permission_rules = try types.dupePermissionRuleSet(alloc, settings.permission_rules);
    state.agent_step_limit = agent_steps.resolveMaxAgentSteps(settings.max_agent_steps, default_agent_step_limit);
    state.max_tool_result_bytes = tool_result_limits.resolveMaxToolResultBytes(settings.max_tool_result_bytes, tool_result_limits.default_max_tool_result_bytes);
    state.context_limits = config_runtime.resolveContextLimits(settings, &.{});
    state.context_enabled = settings.context orelse true;
    const fast_mode = resolveStartupFastMode(
        state.model_source,
        settings.fast_mode,
        detailed.sources.fast_mode,
        settings.fast_mode_model_bound,
        detailed.sources.fast_mode_model_bound,
    );
    state.fast_mode = fast_mode.enabled;
    state.fast_mode_model_bound = fast_mode.model_bound;
    state.fast_mode_source = detailed.sources.fast_mode;
    state.animations = settings.animations;
    state.theme = if (settings.theme) |value| try mem_utils.dupe(alloc, value) else null;
    state.effort = settings.effort orelse .auto;
    state.output_style = settings.reply_style orelse .result_first;
    state.output_style_explicit = settings.reply_style != null;
    state.language = settings.language orelse .auto;
    state.auto_locale = i18n.resolve(.auto);
    state.applyLaunchLanguageOverride(null);
    state.compaction_strategy = settings.compaction orelse .summary;
    state.auto_compaction = settings.auto_compaction orelse true;
    state.compaction_trigger_k = settings.compaction_trigger_k;
    state.snapcompact_overflow = settings.snapcompact_overflow orelse .summarize;
    state.tool_call_mode = settings.tool_call_mode orelse .native;
    state.computer_use = settings.computer_use orelse false;
    state.computer_virtual_desktop = settings.computer_virtual_desktop orelse false;
    state.computer_native_tools = settings.computer_native_tools orelse .off;
    state.code_language = settings.code_language orelse .javascript;
    state.speculation = settings.speculation orelse true;
    state.review_model = try mem_utils.dupe(alloc, settings.review_model orelse "");
    state.prompt_correction = settings.prompt_correction orelse false;
    state.cot_review = settings.cot_review orelse false;
    state.progress_tracker = settings.progress_tracker orelse false;
    state.review_engine = settings.review_engine orelse .model;
    state.session_search = settings.session_search orelse false;
    state.architecture = settings.architecture orelse false;
    state.shinu = settings.shinu orelse false;
    state.update_check = settings.update_check orelse true;
    state.file_snapshots = settings.file_snapshots orelse false;
    const notifications = resolveNotificationPreferences(settings);
    state.notification_turn_end = notifications.turn_end;
    state.notification_attention_required = notifications.attention_required;
    state.notification_max = notifications.max;

    return state;
}

const StartupFastMode = struct {
    enabled: bool,
    model_bound: bool,
};

fn resolveStartupFastMode(
    model_source: config_runtime.ModelSource,
    configured_fast_mode: ?bool,
    fast_mode_source: config_runtime.ConfigSource,
    model_bound: ?bool,
    binding_source: config_runtime.ConfigSource,
) StartupFastMode {
    if (configured_fast_mode) |enabled| {
        return .{
            .enabled = enabled,
            .model_bound = enabled and
                model_bound == true and
                model_source == fast_mode_source and
                fast_mode_source == binding_source,
        };
    }
    return .{ .enabled = false, .model_bound = false };
}

/// Startup for model requests needs a selected provider and its model;
/// there is no compiled default provider or model. Prefer the saved model
/// to the provider's first `model_metadata` ID.
fn configuredProviderSelection(
    settings: *const config_runtime.Settings,
    provider_override: ?model_provider.ProviderId,
) !model_provider.ProviderSelection {
    const provider = provider_override orelse settings.provider orelse return error.NoProviderConfigured;
    const model = settings.models.get(provider) orelse
        config_runtime.defaultModel(settings, provider) orelse
        return error.ConfiguredModelNotSelected;
    return .{ .provider = provider, .model = model };
}

/// Local surfaces report the selection without requiring one.
fn optionalProviderSelection(
    settings: *const config_runtime.Settings,
    provider_override: ?model_provider.ProviderId,
) model_provider.ProviderSelection {
    const provider = provider_override orelse settings.provider orelse return .{ .provider = .unselected, .model = "" };
    return .{ .provider = provider, .model = config_runtime.defaultModel(settings, provider) orelse "" };
}

test "startup model falls back to the first model_metadata id after the saved choice" {
    const alloc = std.testing.allocator;
    var registry = try configured_provider.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1","auth":{"type":"none"}},
        \\"meta":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1","auth":{"type":"none"},"model_metadata":{"first":{},"second":{}}}}
    );
    var settings = config_runtime.Settings{ .provider = model_provider.ProviderId.named("meta"), .providers = registry };
    registry = .{};
    defer settings.deinit(alloc);
    const meta = model_provider.ProviderId.named("meta");
    const local = model_provider.ProviderId.named("local");
    try std.testing.expectEqualStrings("first", (try configuredProviderSelection(&settings, null)).model);
    try std.testing.expectEqualStrings("first", optionalProviderSelection(&settings, null).model);
    try std.testing.expectError(error.ConfiguredModelNotSelected, configuredProviderSelection(&settings, local));
    try settings.models.putCopy(alloc, meta, "saved");
    try std.testing.expectEqualStrings("saved", (try configuredProviderSelection(&settings, null)).model);
}

const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
};

const TestEnv = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, entries: []const EnvEntry) !*TestEnv {
        _ = try test_env.stableEmptyTestEnviron();

        const self = try alloc.create(TestEnv);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        for (entries) |entry| {
            try self.map.put(entry.key, entry.value);
        }

        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestEnv) void {
        test_env.restoreTestEnviron();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

test "session startup uses the captured HOME, OS locale and profile keys even with another environment bound" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home-a");
    try tmp.dir.createDirPath(io_mod.getIo(), "home-b");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_a = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home-a");
    defer alloc.free(home_a);
    const home_b = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home-b");
    defer alloc.free(home_b);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const settings_json =
        \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1","auth":{"type":"bearer"}}},"model":"local/configured-model","permission_mode":"auto"}
    ;
    var first: std.process.Environ.Map = .init(alloc);
    defer first.deinit();
    try first.put("HOME", home_a);
    try first.put("LANG", "zh_CN.UTF-8");
    var second = try first.clone(alloc);
    defer second.deinit();
    try second.put("HOME", home_b);
    try second.put("LANG", "ja_JP.UTF-8");
    var outer = io_mod.bindEnvironment(&first);
    defer outer.deinit();
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try provider_keys.put(alloc, "local", "key-a");
    try test_fixtures.writeFixtureFile(tmp.dir, "home-a/.reirin/settings.json", settings_json);
    {
        var binding = io_mod.bindEnvironment(&second);
        defer binding.deinit();
        try provider_keys.put(alloc, "local", "key-b");
        try test_fixtures.writeFixtureFile(tmp.dir, "home-b/.reirin/settings.json", settings_json);
    }

    var state_b = try loadCatalogStartupStateWithEnvironment(alloc, workspace, 12, .local, null, &second);
    defer state_b.deinit(alloc);
    var state_a = try loadCatalogStartupStateWithEnvironment(alloc, workspace, 12, .local, null, &first);
    defer state_a.deinit(alloc);
    try std.testing.expectEqualStrings(workspace, state_a.workspace_root);
    try std.testing.expectEqualStrings(workspace, state_b.workspace_root);
    try std.testing.expectEqualStrings("configured-model", state_a.selected_model);
    try std.testing.expectEqualStrings("configured-model", state_b.selected_model);
    try std.testing.expectEqualStrings("key-a", state_a.credential.?.token);
    try std.testing.expectEqualStrings("key-b", state_b.credential.?.token);
    try std.testing.expectEqual(i18n.Locale.zh, state_a.locale);
    try std.testing.expectEqual(i18n.Locale.ja, state_b.locale);
    try std.testing.expectEqual(PermissionMode.auto, state_a.permission_mode);
    try std.testing.expectEqual(PermissionMode.auto, state_b.permission_mode);
    try std.testing.expectEqualStrings("zh_CN.UTF-8", io_mod.getenv("LANG").?);

    var embedded = try loadEmbeddedStartupStateWithEnvironment(alloc, home_b, workspace, 12, &second);
    defer embedded.deinit(alloc);
    try std.testing.expectEqualStrings("configured-model", embedded.selected_model);
    try std.testing.expect(embedded.credential == null);
}

test "interactive startup policy allows absent selection but model requests remain strict" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    var env = try TestEnv.install(alloc, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();

    // Exercise both a fresh profile and configured connections with no selection.
    for (0..2) |definition_count| {
        if (definition_count == 1) try test_fixtures.writeFixtureFile(
            tmp.dir,
            "home/.reirin/settings.json",
            "{\"providers\":{\"local\":{\"protocol\":\"openai-responses\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"bearer\"},\"model_metadata\":{\"initial-model\":{}}}}}",
        );
        var state = try loadStartupStateFromOwnedWorkspace(alloc, try alloc.dupe(u8, workspace_root), 12, .local, null, .interactive_shell, null, null, null, null);
        defer state.deinit(alloc);
        try std.testing.expect(!state.provider.isSelected());
        try std.testing.expectEqualStrings("", state.selected_model);
        try std.testing.expectEqualStrings("", state.configured_model);
        try std.testing.expectEqual(definition_count, state.configured_providers.definitions.len);
        try std.testing.expect(state.credential == null);
        try std.testing.expect(state.credential_load_failure == null);
        try std.testing.expect(!state.model_requests_blocked);
        try std.testing.expect(state.auto_compaction);
        try std.testing.expectEqual(@as(?u32, null), state.compaction_trigger_k);
        try std.testing.expectError(error.NoProviderConfigured, loadStartupStateFromOwnedWorkspace(alloc, try alloc.dupe(u8, workspace_root), 12, .local, null, .model_request, null, null, null, null));
        try std.testing.expectError(error.UnknownConfiguredProvider, loadStartupStateFromOwnedWorkspace(alloc, try alloc.dupe(u8, workspace_root), 12, .local, null, .interactive_shell, model_provider.ProviderId.named("missing"), null, null, null));
    }
}

test "interactive startup policy rejects invalid selected configuration and overrides" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    var env = try TestEnv.install(alloc, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();
    try test_fixtures.writeFixtureFile(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{\"type\":\"none\"}}},\"provider\":\"local\"}",
    );
    for ([_]?model_provider.ProviderId{ null, .named("local") }) |override| {
        var startup = try loadStartupStateFromOwnedWorkspace(alloc, try alloc.dupe(u8, workspace_root), 12, .local, null, .interactive_shell, override, null, null, null);
        defer startup.deinit(alloc);
        try std.testing.expectEqualStrings("local", startup.provider.label());
        try std.testing.expectEqualStrings("", startup.selected_model);
    }
    try std.testing.expectError(error.ConfiguredProviderChanged, loadStartupStateFromOwnedWorkspace(alloc, try alloc.dupe(u8, workspace_root), 12, .local, null, .interactive_shell, model_provider.ProviderId.boundForTest("local"), null, null, null));
    try test_fixtures.writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "{broken");
    try std.testing.expectError(error.InvalidProfileConfiguration, loadStartupStateFromOwnedWorkspace(alloc, try alloc.dupe(u8, workspace_root), 12, .local, null, .interactive_shell, null, null, null, null));
}

test "interactive startup policy blocks model requests for an unsafe profile path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try test_fixtures.writeFixtureFile(
        tmp.dir,
        "outside/settings.json",
        "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{\"type\":\"none\"}}},\"model\":\"local/local-model\"}",
    );

    tmp.dir.symLink(io_mod.getIo(), "../outside", "home/.reirin", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is not permitted"),
        else => return err,
    };
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    var env = try TestEnv.install(alloc, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();

    // The shell starts so the profile can be inspected, but sends stay blocked.
    var state = try loadStartupStateFromOwnedWorkspace(alloc, try alloc.dupe(u8, workspace_root), 12, .local, null, .interactive_shell, null, null, null, null);
    defer state.deinit(alloc);
    try std.testing.expect(state.model_requests_blocked);
    try std.testing.expect(state.credential == null);
    try std.testing.expectError(error.InvalidProfileConfiguration, loadStartupStateFromOwnedWorkspace(alloc, try alloc.dupe(u8, workspace_root), 12, .local, null, .model_request, null, null, null, null));
}

test "interactive startup policy preserves selected model and credential loading" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    var env = try TestEnv.install(alloc, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try provider_keys.put(alloc, "local", "local-key");
    try test_fixtures.writeFixtureFile(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"providers\":{\"local\":{\"protocol\":\"openai-responses\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"bearer\"}}},\"model\":\"local/selected-model\"}",
    );
    var state = try loadStartupStateFromOwnedWorkspace(alloc, try alloc.dupe(u8, workspace_root), 12, .local, null, .interactive_shell, null, null, null, null);
    defer state.deinit(alloc);
    try std.testing.expectEqualStrings("local", state.provider.label());
    try std.testing.expectEqualStrings("selected-model", state.selected_model);
    try std.testing.expectEqualStrings("selected-model", state.configured_model);
    try std.testing.expectEqualStrings("local-key", state.credential.?.token);
}

test "host-managed startup skips every local credential source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    try test_fixtures.writeFixtureFile(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{\"type\":\"bearer\"}}},\"model\":\"local/m\"}",
    );
    var env = try TestEnv.install(std.testing.allocator, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    try provider_keys.put(std.testing.allocator, "local", "must-not-load");

    var state = try loadStartupStateFromOwnedWorkspace(std.testing.allocator, try std.testing.allocator.dupe(u8, workspace_root), 12, .host_managed, null, .model_request, null, null, null, null);
    defer state.deinit(std.testing.allocator);

    try std.testing.expectEqual(credentials.AuthMode.host_managed, state.auth_mode);
    try std.testing.expect(state.credential == null);
    try std.testing.expectEqual(credentials.CatalogAccess.host_managed, state.modelCatalogAccess());
}

test "loadStartupState defaults fast mode off and requires bound explicit preferences" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "absent");
    try tmp.dir.createDirPath(io_mod.getIo(), "configured");
    try tmp.dir.createDirPath(io_mod.getIo(), "disabled");
    try tmp.dir.createDirPath(io_mod.getIo(), "legacy-fast");
    try tmp.dir.createDirPath(io_mod.getIo(), "bound-fast");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const absent_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "absent");
    defer std.testing.allocator.free(absent_root);
    const configured_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "configured");
    defer std.testing.allocator.free(configured_root);
    const disabled_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "disabled");
    defer std.testing.allocator.free(disabled_root);
    const legacy_fast_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "legacy-fast");
    defer std.testing.allocator.free(legacy_fast_root);
    const bound_fast_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "bound-fast");
    defer std.testing.allocator.free(bound_fast_root);

    const fixture = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"providers\":{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{{\"type\":\"none\"}}}}}},\"model\":\"local/zai/glm-5.2\",\"workspaces\":{{\"{s}\":{{\"model\":\"local/openai/gpt-5\"}},\"{s}\":{{\"fast_mode\":false}},\"{s}\":{{\"model\":\"local/zai/glm-5.3\",\"fast_mode\":true}},\"{s}\":{{\"model\":\"local/provider/fast-toggle\",\"fast_mode\":true,\"fast_mode_model_bound\":true}}}}}}\n",
        .{ configured_root, disabled_root, legacy_fast_root, bound_fast_root },
    );
    defer std.testing.allocator.free(fixture);
    try test_fixtures.writeFixtureFile(tmp.dir, "home/.reirin/settings.json", fixture);

    var env = try TestEnv.install(std.testing.allocator, &.{.{ .key = "HOME", .value = home_root }});
    defer env.deinit();

    var absent = try loadStartupStateForWorkspace(std.testing.allocator, absent_root, 25);
    defer absent.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("zai/glm-5.2", absent.selected_model);
    try std.testing.expectEqualStrings("zai/glm-5.2", absent.configured_model);
    try std.testing.expect(!absent.fast_mode);
    try std.testing.expect(!absent.fast_mode_model_bound);

    var configured = try loadStartupStateForWorkspace(std.testing.allocator, configured_root, 25);
    defer configured.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("openai/gpt-5", configured.selected_model);
    try std.testing.expectEqualStrings("openai/gpt-5", configured.configured_model);
    try std.testing.expect(!configured.fast_mode);
    try std.testing.expect(!configured.fast_mode_model_bound);

    var disabled = try loadStartupStateForWorkspace(std.testing.allocator, disabled_root, 25);
    defer disabled.deinit(std.testing.allocator);
    try std.testing.expect(!disabled.fast_mode);
    try std.testing.expect(!disabled.fast_mode_model_bound);

    var legacy_fast = try loadStartupStateForWorkspace(std.testing.allocator, legacy_fast_root, 25);
    defer legacy_fast.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("zai/glm-5.3", legacy_fast.selected_model);
    try std.testing.expect(legacy_fast.fast_mode);
    try std.testing.expect(!legacy_fast.fast_mode_model_bound);

    var bound_fast = try loadStartupStateForWorkspace(std.testing.allocator, bound_fast_root, 25);
    defer bound_fast.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("provider/fast-toggle", bound_fast.selected_model);
    try std.testing.expect(bound_fast.fast_mode);
    try std.testing.expect(bound_fast.fast_mode_model_bound);
}

test "file snapshots startup defaults off and layers profile values" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);
    var env = try TestEnv.install(alloc, &.{.{ .key = "HOME", .value = home }});
    defer env.deinit();

    try test_fixtures.writeFixtureFile(tmp.dir, "workspace/.reirin.json", "{\"file_snapshots\":\"invalid\"}");
    var initial = try loadStartupStateForWorkspace(alloc, root, 25);
    defer initial.deinit(alloc);
    try std.testing.expect(!initial.file_snapshots);
    try std.testing.expectEqual(@as(usize, 1), initial.config_diagnostics.len);
    try std.testing.expectEqual(config_runtime.ConfigDiagnosticCause.ignored_project_user_only_setting, initial.config_diagnostics[0].cause);
    try std.testing.expectEqualStrings("file_snapshots", initial.config_diagnostics[0].setting_key.?);
    try test_fixtures.writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "{\"file_snapshots\":true}");
    var global = try config_runtime.loadMergedSettingsDetailedFromHome(alloc, home, root);
    defer global.deinit(alloc);
    try std.testing.expect(global.settings.file_snapshots.?);
    try std.testing.expectEqual(config_runtime.ConfigSource.user_global, global.sources.file_snapshots);
    const layered_json = try std.fmt.allocPrint(alloc, "{{\"file_snapshots\":true,\"workspaces\":{{\"{s}\":{{\"file_snapshots\":false}}}}}}", .{root});
    defer alloc.free(layered_json);
    try test_fixtures.writeFixtureFile(tmp.dir, "home/.reirin/settings.json", layered_json);
    var workspace = try config_runtime.loadMergedSettingsDetailedFromHome(alloc, home, root);
    defer workspace.deinit(alloc);
    try std.testing.expect(!workspace.settings.file_snapshots.?);
    try std.testing.expectEqual(config_runtime.ConfigSource.user_workspace, workspace.sources.file_snapshots);
    var startup = try loadStartupStateForWorkspace(alloc, root, 25);
    defer startup.deinit(alloc);
    try std.testing.expect(!startup.file_snapshots);
}

test "startup distinguishes an explicit result_first style from the default" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var env = try TestEnv.install(alloc, &.{.{ .key = "HOME", .value = home }});
    defer env.deinit();

    for ([_][]const u8{ "{}", "{\"reply_style\":\"result_first\"}" }, 0..) |settings_json, i| {
        try test_fixtures.writeFixtureFile(tmp.dir, "home/.reirin/settings.json", settings_json);
        var state = try loadStartupStateForWorkspace(alloc, workspace, 25);
        defer state.deinit(alloc);
        try std.testing.expectEqual(config_runtime.output_style.Style.result_first, state.output_style);
        try std.testing.expectEqual(i != 0, state.output_style_explicit);
    }
}

test "loadStartupState resolves max_agent_steps default zero and positive values" {
    var env = try TestEnv.install(std.testing.allocator, &.{});
    defer env.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "absent");
    try tmp.dir.createDirPath(io_mod.getIo(), "zero");
    try tmp.dir.createDirPath(io_mod.getIo(), "positive");
    try test_fixtures.writeFixtureFile(tmp.dir, "zero/.reirin.json", "{\"max_agent_steps\":0}");
    try test_fixtures.writeFixtureFile(tmp.dir, "positive/.reirin.json", "{\"max_agent_steps\":50}");

    const absent_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "absent");
    defer std.testing.allocator.free(absent_root);
    const zero_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "zero");
    defer std.testing.allocator.free(zero_root);
    const positive_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "positive");
    defer std.testing.allocator.free(positive_root);

    var absent = try loadStartupStateForWorkspace(std.testing.allocator, absent_root, agent_steps.default_max_agent_steps);
    defer absent.deinit(std.testing.allocator);
    try std.testing.expectEqual(agent_steps.default_max_agent_steps, absent.agent_step_limit);

    var zero = try loadStartupStateForWorkspace(std.testing.allocator, zero_root, agent_steps.default_max_agent_steps);
    defer zero.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), zero.agent_step_limit);

    var positive = try loadStartupStateForWorkspace(std.testing.allocator, positive_root, agent_steps.default_max_agent_steps);
    defer positive.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 50), positive.agent_step_limit);
}

test "host startup qualified launch model selects its provider before scoped credential admission" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try test_fixtures.writeFixtureFile(tmp.dir, "home/.reirin/settings.json",
        \\{"providers":{"first":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:1/v1","auth":{"type":"bearer"},"model_metadata":{"saved-first":{}}},"second":{"protocol":"openai-responses","base_url":"http://127.0.0.1:1/v1","auth":{"type":"bearer"}}},"model":"first/saved-first"}
    );
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    {
        var binding = io_mod.bindEnvironment(&environment);
        defer binding.deinit();
        try provider_keys.put(alloc, "first", "first-secret");
        try provider_keys.put(alloc, "second", "second-secret");
    }
    var state = try loadSessionStartupState(alloc, .{ .workspace_root = workspace, .home_dir = home, .default_agent_step_limit = 12, .auth_mode = .local, .model_override = "second/launch-model", .environment = &environment });
    defer state.deinit(alloc);
    try std.testing.expectEqualStrings("second", state.provider.label());
    try std.testing.expectEqualStrings("launch-model", state.selected_model);
    try std.testing.expectEqualStrings("second-secret", state.credential.?.token);
    try std.testing.expectEqual(config_runtime.ModelSource.launch_override, state.model_source);
}

test "host startup restricted provider settings never fall back to native credentials" {
    try std.testing.expectError(error.NoProviderConfigured, loadLibreirinStartupState(std.testing.allocator, "/", null, 12));
}

/// Pure preference projection shared by startup and live settings publication.
/// Native notification playback still belongs exclusively to attached clients.
pub fn resolveNotificationPreferences(settings: *const config_runtime.Settings) @import("../../notifications/notification_contract.zig").Preferences {
    const default_enabled = @import("../../notifications/notification_contract.zig").native_default_enabled;
    return .{
        .turn_end = settings.notification_turn_end orelse default_enabled,
        .attention_required = settings.notification_attention_required orelse default_enabled,
        .max = settings.notification_max orelse false,
    };
}

test "host startup notifications retain custom profile gates" {
    const saved: config_runtime.Settings = .{ .notification_turn_end = false, .notification_attention_required = true, .notification_max = true };
    const custom = resolveNotificationPreferences(&saved);
    try std.testing.expect(!custom.turn_end);
    try std.testing.expect(custom.attention_required);
    try std.testing.expect(custom.max);
}
