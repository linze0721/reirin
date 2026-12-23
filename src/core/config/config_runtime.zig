const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../shared/mem_utils.zig");
const test_fixtures = @import("../shared/test_fixtures.zig");
const writeFixtureFile = test_fixtures.writeFixtureFile;
const expectPermissionRule = test_fixtures.expectPermissionRule;
const owned_strings = @import("../shared/owned_strings.zig");
const agent_steps = @import("agent_steps.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const types = @import("../shared/types.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const settings_store = @import("settings_store.zig");
const project_settings_mod = @import("project_settings.zig");
const session_store_paths = @import("../session/session_store_paths.zig");
const project_config = @import("../mcp/project_config.zig");
const model_provider = @import("model_provider.zig");
const model_preferences = @import("model_preferences.zig");
const configured_provider = @import("configured_provider.zig");
const provider_keys = @import("../auth/provider_keys.zig");
const secret = @import("../auth/secret.zig");
const choice_enum = @import("choice_enum.zig");
const localized = @import("../i18n/localized_text.zig");
pub const context_limits = @import("context_limits.zig");
pub const output_style = @import("output_style.zig");
pub const i18n = @import("../i18n/i18n.zig");
pub const compaction_strategy = @import("compaction_strategy.zig");
pub const snapcompact_overflow = @import("snapcompact_overflow.zig");
pub const tool_call_mode = @import("tool_call_mode.zig");
pub const code_language = @import("code_language.zig");
pub const computer_native_tools = @import("computer_native_tools.zig");
pub const motion_level = @import("motion_level.zig");
pub const review_engine = @import("review_engine.zig");

/// Profile-only Tern Surface Protocol preference; `auto` probes the terminal.
pub const TspSetting = enum {
    auto,
    on,
    off,

    /// Accepts the ids `"auto"`, `"on"`, `"off"` and booleans as `on` or `off`.
    pub fn fromJson(value: std.json.Value) ?TspSetting {
        return switch (value) {
            .string => |raw| std.meta.stringToEnum(TspSetting, raw),
            .bool => |enabled| if (enabled) .on else .off,
            else => null,
        };
    }
};

/// Comma-separated valid ids for usage errors and diagnostics.
pub const output_style_choices = choice_enum.Choice(output_style.Style).choices;
pub const language_choices = choice_enum.Choice(i18n.Language).choices;
pub const compaction_strategy_choices = choice_enum.Choice(compaction_strategy.Strategy).choices;
pub const snapcompact_overflow_choices = choice_enum.Choice(snapcompact_overflow.Policy).choices;
pub const tool_call_mode_choices = choice_enum.Choice(tool_call_mode.Mode).choices;
const code_language_choices = choice_enum.Choice(code_language.Language).choices;
const computer_native_tools_choices = choice_enum.Choice(computer_native_tools.ComputerNativeTools).choices;

const ChoiceSetting = struct {
    key: []const u8,
    enum_type: type,
};

// Declaration order defines profile diagnostic order.
const choice_settings = [_]ChoiceSetting{
    .{ .key = "reply_style", .enum_type = output_style.Style },
    .{ .key = "language", .enum_type = i18n.Language },
    .{ .key = "compaction", .enum_type = compaction_strategy.Strategy },
    .{ .key = "snapcompact_overflow", .enum_type = snapcompact_overflow.Policy },
    .{ .key = "tool_call_mode", .enum_type = tool_call_mode.Mode },
    .{ .key = "code_language", .enum_type = code_language.Language },
    .{ .key = "computer_native_tools", .enum_type = computer_native_tools.ComputerNativeTools },
};

const Allocator = std.mem.Allocator;
const max_settings_bytes: usize = 64 * 1024;
pub const default_permission_mode: types.PermissionMode = .auto;

/// Profile-owned consent.
pub const TelemetrySettings = settings_store.TelemetrySettings;

pub const Paths = struct {
    home_dir: ?[]u8 = null,
    user_settings: ?[]u8 = null,
    workspace_settings: []u8,
    home_reirin_dir: ?[]u8 = null,
    sessions_dir: ?[]u8 = null,
    workspace_root: []u8,

    pub fn deinit(self: *Paths, alloc: Allocator) void {
        if (self.home_dir) |path| mem_utils.free(alloc, path);
        if (self.user_settings) |path| mem_utils.free(alloc, path);
        mem_utils.free(alloc, self.workspace_settings);
        if (self.home_reirin_dir) |path| mem_utils.free(alloc, path);
        if (self.sessions_dir) |path| mem_utils.free(alloc, path);
        mem_utils.free(alloc, self.workspace_root);
        self.* = undefined;
    }
};

pub const Settings = struct {
    providers: ?configured_provider.Registry = null,
    models: model_preferences.Preferences = .{},
    provider: ?model_provider.ProviderId = null,
    permission_mode: ?types.PermissionMode = null,
    yolo_acknowledged: ?bool = null,
    max_agent_steps: ?usize = null,
    max_tool_result_bytes: ?usize = null,
    context_limits: context_limits.Overrides = .{},
    context: ?bool = null,
    fast_mode: ?bool = null,
    fast_mode_model_bound: ?bool = null,
    theme: ?[]const u8 = null,
    /// Profile-only OpenAI-compatible speech-to-text endpoint URL for Whiteboard voice input.
    asr_url: ?[]const u8 = null,
    /// Profile-only automatic update checks; null keeps them enabled.
    update_check: ?bool = null,
    /// Profile-level motion level; null means `full`.
    animations: ?motion_level.MotionLevel = null,
    /// Profile-only Tern Surface Protocol mode; null means `auto`.
    tsp: ?TspSetting = null,
    /// Profile-only gateway search over past coding-agent sessions; default off.
    session_search: ?bool = null,
    /// Profile-only gateway architecture/impact report tool; default off.
    architecture: ?bool = null,
    /// Profile-only gateway shinu remote sandbox VM tool; default off.
    shinu: ?bool = null,
    /// Profile-only daemon login autostart; disabled unless explicitly enabled.
    daemon_autostart: bool = false,
    /// Preserve an explicit false when merging profile layers.
    daemon_autostart_set: bool = false,
    remote_access: ?bool = null,
    /// Profile-only metadata upload and masked content consent.
    telemetry: TelemetrySettings = .{},
    /// Preserve per-field precedence when a later layer omits a sibling.
    telemetry_enabled_set: bool = false,
    telemetry_content_set: bool = false,
    /// Profile-only correction of submitted prompts; null keeps it off.
    prompt_correction: ?bool = null,
    /// Profile-only. Null retains the compiled default (enabled).
    speculation: ?bool = null,
    /// Profile-only reasoning review via gateway; null keeps it off.
    cot_review: ?bool = null,
    /// Profile-only async progress tracker side agent; null keeps it off.
    progress_tracker: ?bool = null,
    /// Profile-level automatic workspace file checkpoints; null keeps them off.
    file_snapshots: ?bool = null,
    prompt_history_enabled: ?bool = null,
    effort: ?types.ReasoningEffort = null,
    reply_style: ?output_style.Style = null,
    language: ?i18n.Language = null,
    compaction: ?compaction_strategy.Strategy = null,
    /// Profile-only automatic compaction; null keeps it on.
    auto_compaction: ?bool = null,
    /// Profile-only trigger in thousands of tokens, from 1 to 10000;
    /// null uses 80% of usable input.
    compaction_trigger_k: ?u32 = null,
    snapcompact_overflow: ?snapcompact_overflow.Policy = null,
    tool_call_mode: ?tool_call_mode.Mode = null,
    /// Profile-only desktop control; null keeps it off.
    computer_use: ?bool = null,
    /// Profile-only Windows virtual desktop selection; null keeps it off.
    computer_virtual_desktop: ?bool = null,
    computer_native_tools: ?computer_native_tools.ComputerNativeTools = null,
    code_language: ?code_language.Language = null,
    /// Profile-only code-action LLM model. Owned; null follows the active session.
    code_llm_model: ?[]u8 = null,
    /// Distinguishes an explicit null override from an absent profile key.
    code_llm_model_set: bool = false,
    /// Optional review-model override for automatic permission review. Owned by
    /// this Settings; freed in deinit. Null uses the provider or turn default.
    review_model: ?[]const u8 = null,
    /// Profile-level reviewer for `auto` permission mode; null means `model`.
    review_engine: ?review_engine.Engine = null,
    notification_turn_end: ?bool = null,
    notification_attention_required: ?bool = null,
    notification_max: ?bool = null,
    permission_rules: types.PermissionRuleSet = .{},
    has_permission_rules: bool = false,

    pub fn deinit(self: *Settings, alloc: Allocator) void {
        self.models.deinit(alloc);
        if (self.providers) |*providers| providers.deinit(alloc);
        self.permission_rules.deinit(alloc);
        if (self.review_model) |value| mem_utils.free(alloc, value);
        if (self.code_llm_model) |value| mem_utils.free(alloc, value);
        if (self.theme) |value| mem_utils.free(alloc, value);
        if (self.asr_url) |value| mem_utils.free(alloc, value);
        self.* = .{};
    }
};

pub const ProjectMcpChoiceLoad = struct {
    choices: project_config.ProjectMcpChoices = .{},
    diagnostics: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty,

    pub fn deinit(self: *ProjectMcpChoiceLoad, alloc: Allocator) void {
        self.choices.deinit(alloc);
        for (self.diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
        self.diagnostics.deinit(alloc);
        self.* = undefined;
    }
};

pub const StartupStatusSettings = struct {
    model: ?[]u8 = null,
    permission_mode: ?types.PermissionMode = null,
    max_agent_steps: ?usize = null,

    pub fn deinit(self: *StartupStatusSettings, alloc: Allocator) void {
        if (self.model) |value| mem_utils.free(alloc, value);
        self.* = .{};
    }
};

pub const ConfigLayer = enum {
    user,
    project,
};

pub const ConfigSource = enum {
    compiled_default,
    user_global,
    project,
    user_workspace,
    /// Explicit launch selection; not produced by settings-file resolution.
    launch_override,
};

pub const ModelSource = ConfigSource;

pub const ConfigSources = struct {
    models: ProviderModelSources = .{},
    provider: ConfigSource = .compiled_default,
    permission_mode: ConfigSource = .compiled_default,
    max_agent_steps: ConfigSource = .compiled_default,
    max_tool_result_bytes: ConfigSource = .compiled_default,
    context: ConfigSource = .compiled_default,
    effort: ConfigSource = .compiled_default,
    reply_style: ConfigSource = .compiled_default,
    language: ConfigSource = .compiled_default,
    compaction: ConfigSource = .compiled_default,
    auto_compaction: ConfigSource = .compiled_default,
    compaction_trigger_k: ConfigSource = .compiled_default,
    snapcompact_overflow: ConfigSource = .compiled_default,
    tool_call_mode: ConfigSource = .compiled_default,
    computer_use: ConfigSource = .compiled_default,
    computer_virtual_desktop: ConfigSource = .compiled_default,
    session_search: ConfigSource = .compiled_default,
    architecture: ConfigSource = .compiled_default,
    shinu: ConfigSource = .compiled_default,
    daemon_autostart: ConfigSource = .compiled_default,
    computer_native_tools: ConfigSource = .compiled_default,
    code_language: ConfigSource = .compiled_default,
    code_llm_model: ConfigSource = .compiled_default,
    fast_mode: ConfigSource = .compiled_default,
    fast_mode_model_bound: ConfigSource = .compiled_default,
    update_check: ConfigSource = .compiled_default,
    prompt_history_enabled: ConfigSource = .compiled_default,
    progress_tracker: ConfigSource = .compiled_default,
    file_snapshots: ConfigSource = .compiled_default,
    notification_turn_end: ConfigSource = .compiled_default,
    notification_attention_required: ConfigSource = .compiled_default,
    notification_max: ConfigSource = .compiled_default,
};

pub const ProviderModelSources = struct {
    const Entry = struct { provider: model_provider.NameKey, source: ConfigSource };
    entries: [model_preferences.max_preferences]?Entry = @splat(null),

    pub fn get(self: *const ProviderModelSources, provider: model_provider.NameKey) ConfigSource {
        for (self.entries) |entry| if (entry) |*value| {
            if (value.provider.eqlName(provider.label())) return value.source;
        };
        return .compiled_default;
    }

    pub fn set(self: *ProviderModelSources, provider: model_provider.NameKey, source: ConfigSource) !void {
        for (&self.entries) |*entry| {
            if (entry.*) |*value| {
                if (!value.provider.eqlName(provider.label())) continue;
                value.source = source;
                return;
            } else {
                entry.* = .{ .provider = provider, .source = source };
                return;
            }
        }
        return error.TooManyModelPreferences;
    }
};

pub fn resolveContextLimits(settings: *const Settings, command_line: []const context_limits.Override) context_limits.Values {
    var values = context_limits.Values{};
    values.apply(settings.context_limits);
    values.applyCommandLine(command_line);
    return values;
}

pub const PermissionSourceViews = struct {
    user: types.PermissionRuleSet = .{},
    local: types.PermissionRuleSet = .{},
    user_shadowed_by_local: bool = false,

    pub fn deinit(self: *PermissionSourceViews, alloc: Allocator) void {
        self.user.deinit(alloc);
        self.local.deinit(alloc);
        self.* = .{};
    }
};

pub const ConfigDiagnosticCause = enum {
    malformed_settings,
    settings_too_large,
    durable_path_unsafe,
    private_state_permissions_unsupported,
    invalid_model_id,
    ignored_project_user_only_setting,
    manual_backup_available,
    invalid_context_limits,
    invalid_additional_directories,
    invalid_setting_choice,
};

pub const ConfigDiagnostic = struct {
    layer: ConfigLayer,
    cause: ConfigDiagnosticCause,
    setting_key: ?[]u8 = null,
    recovery_path: ?[]u8 = null,

    pub fn deinit(self: *ConfigDiagnostic, alloc: Allocator) void {
        if (self.setting_key) |key| mem_utils.free(alloc, key);
        if (self.recovery_path) |path| mem_utils.free(alloc, path);
        self.* = undefined;
    }
};

pub fn writeDiagnosticMetadata(writer: *std.Io.Writer, diagnostic: ConfigDiagnostic) !void {
    try writeDiagnosticMetadataLocalized(writer, diagnostic, .en);
}

/// Presentation only; config identifiers and paths remain unchanged.
pub fn writeDiagnosticMetadataLocalized(writer: *std.Io.Writer, diagnostic: ConfigDiagnostic, locale: i18n.Locale) !void {
    const messages = i18n.config;
    if (diagnostic.setting_key) |key| try messages.format(writer, locale, .diagnostic_key, .{key});
    if (diagnostic.recovery_path) |path| try messages.format(writer, locale, .diagnostic_recovery, .{path});
    if (diagnostic.cause == .invalid_context_limits) {
        try writer.writeAll(messages.text(locale, .diagnostic_context_limits));
    }
    if (diagnostic.cause == .invalid_setting_choice) if (diagnostic.setting_key) |key| {
        try messages.format(writer, locale, .diagnostic_setting_choice, .{choicesForKey(key)});
    };
    if (diagnostic.cause == .invalid_additional_directories) {
        try messages.format(writer, locale, .diagnostic_additional_directories, .{workspace_access.max_additional_directories});
    }
}

/// Locale-independent metadata matching writeDiagnosticMetadataLocalized.
/// The caller owns the complete value and releases it with deinit(alloc).
pub fn diagnosticMetadataText(alloc: Allocator, diagnostic: ConfigDiagnostic) !localized.LocalizedText {
    var parts: [3]localized.LocalizedText = undefined;
    var count: usize = 0;
    errdefer for (parts[0..count]) |part| part.deinit(alloc);
    if (diagnostic.setting_key) |key| {
        parts[count] = try localized.formatTuple(alloc, .config, "diagnostic_key", .{key});
        count += 1;
    }
    if (diagnostic.recovery_path) |path| {
        parts[count] = try localized.formatTuple(alloc, .config, "diagnostic_recovery", .{path});
        count += 1;
    }
    switch (diagnostic.cause) {
        .invalid_context_limits => {
            parts[count] = try localized.text(.config, "diagnostic_context_limits").clone(alloc);
            count += 1;
        },
        .invalid_setting_choice => if (diagnostic.setting_key) |key| {
            parts[count] = try localized.formatTuple(alloc, .config, "diagnostic_setting_choice", .{choicesForKey(key)});
            count += 1;
        },
        .invalid_additional_directories => {
            parts[count] = try localized.formatTuple(alloc, .config, "diagnostic_additional_directories", .{workspace_access.max_additional_directories});
            count += 1;
        },
        else => {},
    }
    return .{ .concat = try alloc.dupe(localized.LocalizedText, parts[0..count]) };
}

test "semantic diagnostic metadata preserves every localized metadata branch" {
    const alloc = std.testing.allocator;
    for (std.enums.values(ConfigDiagnosticCause)) |cause| {
        for ([_]bool{ false, true }) |include_key| {
            for ([_]bool{ false, true }) |include_path| {
                var diagnostic: ConfigDiagnostic = .{
                    .layer = .user,
                    .cause = cause,
                    .setting_key = if (include_key) try alloc.dupe(u8, "opaque_setting") else null,
                    .recovery_path = if (include_path) try alloc.dupe(u8, "/profile/settings.json.backup.1") else null,
                };
                defer diagnostic.deinit(alloc);
                const semantic = try diagnosticMetadataText(alloc, diagnostic);
                defer semantic.deinit(alloc);
                try std.testing.expect(semantic == .concat);
                for (semantic.concat) |part| {
                    try std.testing.expect(part == .catalog);
                    try std.testing.expectEqual(localized.Catalog.config, part.catalog.catalog);
                }
                for (std.enums.values(i18n.Locale)) |locale| {
                    var expected: std.Io.Writer.Allocating = .init(alloc);
                    defer expected.deinit();
                    try writeDiagnosticMetadataLocalized(&expected.writer, diagnostic, locale);
                    const rendered = try semantic.render(alloc, locale);
                    defer alloc.free(rendered);
                    try std.testing.expectEqualStrings(expected.written(), rendered);
                }
            }
        }
    }
    inline for (choice_settings) |choice| {
        var diagnostic: ConfigDiagnostic = .{
            .layer = .user,
            .cause = .invalid_setting_choice,
            .setting_key = try alloc.dupe(u8, choice.key),
        };
        defer diagnostic.deinit(alloc);
        const semantic = try diagnosticMetadataText(alloc, diagnostic);
        defer semantic.deinit(alloc);
        try std.testing.expectEqualStrings("diagnostic_setting_choice", semantic.concat[1].catalog.id);
        try std.testing.expectEqualStrings(choicesForKey(choice.key), semantic.concat[1].catalog.args[0].string);
        for (std.enums.values(i18n.Locale)) |locale| {
            var expected: std.Io.Writer.Allocating = .init(alloc);
            defer expected.deinit();
            try writeDiagnosticMetadataLocalized(&expected.writer, diagnostic, locale);
            const rendered = try semantic.render(alloc, locale);
            defer alloc.free(rendered);
            try std.testing.expectEqualStrings(expected.written(), rendered);
        }
    }
}

test "semantic diagnostic metadata owns diagnostic identifiers and paths" {
    const alloc = std.testing.allocator;
    const semantic = blk: {
        var diagnostic: ConfigDiagnostic = .{
            .layer = .user,
            .cause = .manual_backup_available,
            .setting_key = try alloc.dupe(u8, "model"),
            .recovery_path = try alloc.dupe(u8, "/profile/settings.json.backup.7"),
        };
        defer diagnostic.deinit(alloc);
        break :blk try diagnosticMetadataText(alloc, diagnostic);
    };
    defer semantic.deinit(alloc);
    try std.testing.expectEqualStrings("diagnostic_key", semantic.concat[0].catalog.id);
    try std.testing.expectEqualStrings("model", semantic.concat[0].catalog.args[0].string);
    try std.testing.expectEqualStrings("diagnostic_recovery", semantic.concat[1].catalog.id);
    try std.testing.expectEqualStrings("/profile/settings.json.backup.7", semantic.concat[1].catalog.args[0].string);
    const rendered = try semantic.render(alloc, .en);
    defer alloc.free(rendered);
    try std.testing.expectEqualStrings("; key=model; recovery=/profile/settings.json.backup.7", rendered);
}

pub fn configLayerLabel(layer: ConfigLayer, locale: i18n.Locale) []const u8 {
    return switch (layer) {
        inline else => |value| i18n.config.text(locale, @field(i18n.config.Msg, "diagnostic_layer_" ++ @tagName(value))),
    };
}

pub fn diagnosticCauseLabel(cause: ConfigDiagnosticCause, locale: i18n.Locale) []const u8 {
    return switch (cause) {
        inline else => |value| i18n.config.text(locale, @field(i18n.config.Msg, "diagnostic_cause_" ++ @tagName(value))),
    };
}

pub const DetailedSettings = struct {
    settings: Settings,
    /// Raw committed project defaults, before profile overrides.
    project_settings: project_settings_mod.Values = .{},
    diagnostics: []ConfigDiagnostic = &.{},
    model_source: ?ModelSource = null,
    sources: ConfigSources = .{},
    permission_sources: PermissionSourceViews = .{},
    prompt_history_store_allowed: bool = true,
    additional_directories: ?[][]u8 = null,
    additional_directory_sources: ?[][]u8 = null,

    pub fn deinit(self: *DetailedSettings, alloc: Allocator) void {
        self.settings.deinit(alloc);
        self.permission_sources.deinit(alloc);
        if (self.additional_directories) |paths| owned_strings.freeStringSlice(alloc, paths);
        if (self.additional_directory_sources) |paths| owned_strings.freeStringSlice(alloc, paths);
        if (self.diagnostics.len > 0) {
            for (self.diagnostics) |*diagnostic| diagnostic.deinit(alloc);
            mem_utils.free(alloc, self.diagnostics);
        }
        self.* = undefined;
    }
};

pub fn discoverPaths(alloc: Allocator, workspace_root: []const u8) !Paths {
    return discoverPathsWithOptionalHome(alloc, io_mod.getenv("HOME"), workspace_root);
}

pub fn discoverPathsFromHome(alloc: Allocator, home_dir: []const u8, workspace_root: []const u8) !Paths {
    return discoverPathsWithOptionalHome(alloc, home_dir, workspace_root);
}

/// The saved `models.<provider>` choice, else the first `model_metadata` ID
/// of its definition. Borrowed from `settings`; null when neither exists.
pub fn defaultModel(settings: *const Settings, provider: model_provider.ProviderId) ?[]const u8 {
    if (settings.models.get(provider)) |saved| return saved;
    const registry = settings.providers orelse return null;
    return registry.default_model(provider.label());
}

/// A model argument that also accepts a bare model ID (`--model`, `/model`,
/// ACP model selection).
pub const ModelArgument = struct {
    /// Bound provider named by a `provider/model` reference; null means the
    /// whole value is a bare model ID for the active provider.
    provider: ?model_provider.ProviderId = null,
    /// Borrowed from the resolved input.
    model: []const u8,
};

/// See `configured_provider.ModelRef.parse_argument` for the collision rule.
pub fn resolveModelArgument(registry: configured_provider.Registry, raw: []const u8) ModelArgument {
    const ref = configured_provider.ModelRef.parse_argument(registry, raw) orelse return .{ .model = raw };
    const unbound = model_provider.parse(ref.provider_id).?;
    const provider = unbound.bind(registry) catch unreachable;
    return .{ .provider = provider, .model = ref.model };
}

fn bind_selected_provider(settings: *Settings) !void {
    if (settings.provider) |provider| settings.provider = try provider.bind(settings.providers orelse .{});
}

test "model arguments select a configured provider only when the prefix names one" {
    const alloc = std.testing.allocator;
    var registry = try configured_provider.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1","auth":{"type":"none"}},
        \\"router":{"protocol":"openai-chat-completions","base_url":"https://openrouter.ai/api/v1","auth":{"type":"none"}}}
    );
    defer registry.deinit(alloc);

    const slash = resolveModelArgument(registry, "router/openai/gpt-4.1");
    try std.testing.expectEqualStrings("router", slash.provider.?.label());
    try std.testing.expect(slash.provider.?.configured.binding != null);
    try std.testing.expectEqualStrings("openai/gpt-4.1", slash.model);
    const colon_model = resolveModelArgument(registry, "local/qwen3:8b");
    try std.testing.expectEqualStrings("local", colon_model.provider.?.label());
    try std.testing.expectEqualStrings("qwen3:8b", colon_model.model);
    // An unknown prefix is a vendor segment of a bare model ID.
    for ([_][]const u8{ "openai/gpt-4.1", "llama3:8b", "local:qwen3", "plain" }) |raw| {
        const bare = resolveModelArgument(registry, raw);
        try std.testing.expect(bare.provider == null);
        try std.testing.expectEqualStrings(raw, bare.model);
    }
}

/// Reads only profile-global connection definitions. Caller owns the registry.
pub fn loadConfiguredProviders(alloc: Allocator) !configured_provider.Registry {
    var paths = try discoverPaths(alloc, ".");
    defer paths.deinit(alloc);
    const bytes = (try readOptionalUserSettingsFile(alloc, paths)) orelse return .{};
    defer mem_utils.free(alloc, bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .duplicate_field_behavior = .@"error" });
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSettingsShape;
    const definitions = parsed.value.object.get("providers") orelse return .{};
    return configured_provider.Registry.parse(alloc, definitions);
}

/// Resolves computer preferences without selecting a provider or model.
/// Reuses the ordinary atomic settings layers.
pub fn loadComputerPreferences(alloc: Allocator, workspace_root: []const u8) !struct { computer_use: bool, virtual_desktop: bool } {
    var detailed = try loadProcessSettingsDetailed(alloc, workspace_root, false);
    defer detailed.deinit(alloc);
    return .{
        .computer_use = detailed.settings.computer_use orelse false,
        .virtual_desktop = detailed.settings.computer_virtual_desktop orelse false,
    };
}

/// Resolves only the code-action model override without selecting the main
/// provider or model. Caller owns a non-null result.
pub fn loadCodeLlmModel(alloc: Allocator, workspace_root: []const u8) !?[]u8 {
    var detailed = try loadProcessSettingsDetailed(alloc, workspace_root, false);
    defer detailed.deinit(alloc);
    const model = detailed.settings.code_llm_model;
    detailed.settings.code_llm_model = null;
    return model;
}

/// Resolves only the presentation language without selecting a provider or
/// model, so local commands stay usable when the selected connection is gone.
pub fn loadPresentationLanguage(alloc: Allocator, workspace_root: []const u8) !?i18n.Language {
    var detailed = try loadProcessSettingsDetailed(alloc, workspace_root, false);
    defer detailed.deinit(alloc);
    return detailed.settings.language;
}

pub fn loadMergedSettings(alloc: Allocator, workspace_root: []const u8) !Settings {
    var paths = try discoverPaths(alloc, workspace_root);
    defer paths.deinit(alloc);
    return loadMergedSettingsFromPaths(alloc, paths);
}

pub fn loadProjectMcpChoices(
    alloc: Allocator,
    workspace_root: []const u8,
) !ProjectMcpChoiceLoad {
    const home = io_mod.getenv("HOME") orelse return .{};
    return loadProjectMcpChoicesFromHome(alloc, home, workspace_root);
}

pub fn loadProjectMcpChoicesFromHome(
    alloc: Allocator,
    home: []const u8,
    workspace_root: []const u8,
) !ProjectMcpChoiceLoad {
    var store = try settings_store.Store.initFromHome(alloc, home, .read_only);
    defer store.deinit(alloc);
    var primary = try store.loadPrimary(alloc);
    defer primary.deinit(alloc);
    const bytes = switch (primary) {
        .absent => return .{},
        .valid => |value| value,
        .invalid => return error.InvalidSettingsFormat,
        .oversized => return error.SettingsPrimaryTooLarge,
    };
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    const workspaces = parsed.value.object.get("workspaces") orelse return .{};
    if (workspaces != .object) return error.InvalidSettingsFormat;
    const normalized_root = session_store_paths.normalizeWorkspaceRoot(workspace_root);
    const workspace = workspaces.object.get(normalized_root) orelse return .{};

    var result: ProjectMcpChoiceLoad = .{};
    errdefer result.deinit(alloc);
    result.choices = project_config.parseChoices(
        alloc,
        workspace,
        &result.diagnostics,
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidSettingsFormat,
    };
    return result;
}

pub fn loadMergedSettingsFromHome(alloc: Allocator, home_dir: []const u8, workspace_root: []const u8) !Settings {
    var paths = try discoverPathsFromHome(alloc, home_dir, workspace_root);
    defer paths.deinit(alloc);
    return loadMergedSettingsFromPaths(alloc, paths);
}

/// Loads from an explicit profile home without changing process telemetry consent.
pub fn loadMergedSettingsDetailedFromHome(
    alloc: Allocator,
    home_dir: ?[]const u8,
    workspace_root: []const u8,
) !DetailedSettings {
    return loadMergedSettingsDetailedWithOptionalHome(alloc, home_dir, workspace_root, true, null);
}

pub fn loadMergedSettingsDetailed(alloc: Allocator, workspace_root: []const u8) !DetailedSettings {
    return loadProcessSettingsDetailed(alloc, workspace_root, true);
}

fn loadProcessSettingsDetailed(alloc: Allocator, workspace_root: []const u8, comptime resolve_selection: bool) !DetailedSettings {
    errdefer telemetry.configure(.{});
    const detailed = try loadMergedSettingsDetailedWithOptionalHome(alloc, io_mod.getenv("HOME"), workspace_root, resolve_selection, null);
    telemetry.configure(.{ .enabled = detailed.settings.telemetry.enabled, .content = detailed.settings.telemetry.content });
    return detailed;
}

/// Session admission retains a diagnostic even when invalid provider routing
/// must reject the load immediately. Existing config readers keep their errors.
/// The caller owns a non-null diagnostic with `alloc`.
pub fn loadSessionSettingsDetailed(
    alloc: Allocator,
    home_dir: ?[]const u8,
    workspace_root: []const u8,
    config_diagnostic: *?ConfigDiagnostic,
) !DetailedSettings {
    return loadMergedSettingsDetailedWithOptionalHome(alloc, home_dir, workspace_root, true, config_diagnostic);
}

fn loadMergedSettingsDetailedWithOptionalHome(
    alloc: Allocator,
    home_dir: ?[]const u8,
    workspace_root: []const u8,
    comptime resolve_selection: bool,
    config_diagnostic: ?*?ConfigDiagnostic,
) !DetailedSettings {
    var settings = Settings{};
    errdefer settings.deinit(alloc);
    var diagnostics: std.ArrayList(ConfigDiagnostic) = .empty;
    errdefer {
        for (diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
        diagnostics.deinit(alloc);
    }
    var sources = ConfigSources{};
    var permission_sources = PermissionSourceViews{};
    errdefer permission_sources.deinit(alloc);
    var prompt_history_store_allowed = home_dir != null;
    var additional_directories: ?[][]u8 = null;
    errdefer if (additional_directories) |paths| owned_strings.freeStringSlice(alloc, paths);
    var additional_directory_sources: ?[][]u8 = null;
    errdefer if (additional_directory_sources) |paths| owned_strings.freeStringSlice(alloc, paths);
    const detailed_merge_state: DetailedSettingsMergeState = .{
        .settings = &settings,
        .sources = &sources,
        .permission_sources = &permission_sources,
        .diagnostics = &diagnostics,
        .prompt_history_store_allowed = &prompt_history_store_allowed,
        .config_diagnostic = config_diagnostic,
    };

    var user_root: ?std.json.Parsed(std.json.Value) = null;
    defer if (user_root) |*parsed| parsed.deinit();

    if (home_dir) |home| {
        var store: ?settings_store.Store = settings_store.Store.initFromHome(alloc, home, .read_only) catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            prompt_history_store_allowed = false;
            try diagnostics.append(alloc, .{
                .layer = .user,
                .cause = diagnosticCauseForUserStoreError(err),
            });
            break :blk null;
        };
        if (store) |*usable_store| {
            defer usable_store.deinit(alloc);
            var primary = usable_store.loadPrimary(alloc) catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                prompt_history_store_allowed = false;
                try diagnostics.append(alloc, .{
                    .layer = .user,
                    .cause = diagnosticCauseForUserStoreError(err),
                });
                break :blk settings_store.PrimaryLoad.absent;
            };
            defer primary.deinit(alloc);
            switch (primary) {
                .absent => {},
                .invalid => {
                    prompt_history_store_allowed = false;
                    try diagnostics.append(alloc, .{ .layer = .user, .cause = .malformed_settings });
                    if (usable_store.newestValidBackupPath(alloc) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => null,
                    }) |recovery_path| {
                        try diagnostics.append(alloc, .{
                            .layer = .user,
                            .cause = .manual_backup_available,
                            .recovery_path = recovery_path,
                        });
                    }
                },
                .oversized => {
                    prompt_history_store_allowed = false;
                    try diagnostics.append(alloc, .{ .layer = .user, .cause = .settings_too_large });
                    if (usable_store.newestValidBackupPath(alloc) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        else => null,
                    }) |recovery_path| {
                        try diagnostics.append(alloc, .{
                            .layer = .user,
                            .cause = .manual_backup_available,
                            .recovery_path = recovery_path,
                        });
                    }
                },
                .valid => |bytes| {
                    user_root = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .allocate = .alloc_always });
                },
            }
        }
    }
    const project_path = try std.fs.path.join(alloc, &.{ workspace_root, ".reirin.json" });
    defer mem_utils.free(alloc, project_path);
    const project_text = readOptionalFile(alloc, project_path) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        try diagnostics.append(alloc, .{
            .layer = .project,
            .cause = switch (err) {
                error.StreamTooLong => .settings_too_large,
                error.DurablePathUnsafe => .durable_path_unsafe,
                else => .malformed_settings,
            },
        });
        break :blk null;
    };
    defer if (project_text) |text| mem_utils.free(alloc, text);
    if (project_text) |text| {
        if (std.json.parseFromSlice(std.json.Value, alloc, text, .{})) |parsed_value| {
            var parsed = parsed_value;
            defer parsed.deinit();
            if (parsed.value != .object) {
                try diagnostics.append(alloc, .{ .layer = .project, .cause = .malformed_settings });
            } else {
                try appendIgnoredProjectProfileSettingDiagnostics(alloc, &diagnostics, parsed.value);
                try mergeDetailedSettingsLayer(
                    alloc,
                    &detailed_merge_state,
                    parsed.value,
                    .project,
                    .project,
                    .project,
                    .none,
                );
            }
        } else |err| {
            if (err == error.OutOfMemory) return err;
            try diagnostics.append(alloc, .{ .layer = .project, .cause = .malformed_settings });
        }
    }
    const project_values: project_settings_mod.Values = .{
        .max_agent_steps = settings.max_agent_steps,
        .max_tool_result_bytes = settings.max_tool_result_bytes,
        .context = settings.context,
    };

    if (user_root) |parsed| {
        if (parsed.value.object.contains("additional_directories")) {
            try diagnostics.append(alloc, .{
                .layer = .user,
                .cause = .invalid_additional_directories,
                .setting_key = try mem_utils.dupe(alloc, "additional_directories"),
            });
        }
        try mergeDetailedSettingsLayer(
            alloc,
            &detailed_merge_state,
            parsed.value,
            .profile,
            .user,
            .user_global,
            .user,
        );
    }

    if (user_root) |parsed| {
        const workspaces = parsed.value.object.get("workspaces");
        if (workspaces) |workspaces_value| {
            if (workspaces_value != .object) {
                try diagnostics.append(alloc, .{ .layer = .user, .cause = .malformed_settings });
            } else if (workspaces_value.object.get(workspace_root)) |workspace_value| {
                if (workspace_value != .object) {
                    try diagnostics.append(alloc, .{ .layer = .user, .cause = .malformed_settings });
                } else {
                    if (workspace_value.object.get("additional_directories")) |value| {
                        const parsed_directories = parseAdditionalDirectories(
                            alloc,
                            workspace_root,
                            value,
                        ) catch |err| blk: {
                            if (err == error.OutOfMemory) return err;
                            try diagnostics.append(alloc, .{
                                .layer = .user,
                                .cause = .invalid_additional_directories,
                                .setting_key = try mem_utils.dupe(alloc, "additional_directories"),
                            });
                            break :blk null;
                        };
                        if (parsed_directories) |directories| {
                            additional_directories = directories.canonical;
                            additional_directory_sources = directories.sources;
                        }
                    }
                    try mergeDetailedSettingsLayer(
                        alloc,
                        &detailed_merge_state,
                        workspace_value,
                        .profile,
                        .user,
                        .user_workspace,
                        .local,
                    );
                }
            }
        }
    }

    if (resolve_selection) try bind_selected_provider(&settings);

    return .{
        .settings = settings,
        .project_settings = project_values,
        .diagnostics = try diagnostics.toOwnedSlice(alloc),
        .model_source = if (settings.provider) |provider| sources.models.get(model_provider.NameKey.fromProvider(provider)) else .compiled_default,
        .sources = sources,
        .permission_sources = permission_sources,
        .prompt_history_store_allowed = prompt_history_store_allowed,
        .additional_directories = additional_directories,
        .additional_directory_sources = additional_directory_sources,
    };
}

const ParsedAdditionalDirectories = struct {
    canonical: [][]u8,
    sources: [][]u8,
};

fn parseAdditionalDirectories(
    alloc: Allocator,
    workspace_root: []const u8,
    value: std.json.Value,
) !ParsedAdditionalDirectories {
    if (value != .array) return error.InvalidAdditionalDirectories;

    var raw_paths: std.ArrayList([]const u8) = .empty;
    defer raw_paths.deinit(alloc);
    for (value.array.items) |item| {
        if (item != .string) return error.InvalidAdditionalDirectories;
        if (raw_paths.items.len >= workspace_access.max_additional_directories) {
            return error.InvalidAdditionalDirectories;
        }
        for (raw_paths.items) |path| {
            if (std.mem.eql(u8, path, item.string)) return error.InvalidAdditionalDirectories;
        }
        try raw_paths.append(alloc, item.string);
    }

    var access = workspace_access.WorkspaceAccess.init(
        alloc,
        workspace_root,
        raw_paths.items,
        &.{},
        false,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidAdditionalDirectories,
    };
    defer access.deinit(alloc);
    const canonical = try access.savedDirectoriesAlloc(alloc);
    errdefer owned_strings.freeStringSlice(alloc, canonical);
    return .{
        .canonical = canonical,
        .sources = try access.savedSourcePathsAlloc(alloc),
    };
}

fn isProfileOnlySettingKey(key: []const u8) bool {
    inline for (&.{
        "model",
        "models",
        "provider",
        "providers",
        "gateway",
        "search_model",
        "vision_model",
        "review_model",
        "review_engine",
        "cot_review",
        "effort",
        "reply_style",
        "language",
        "compaction",
        "auto_compaction",
        "compaction_trigger_k",
        "snapcompact_overflow",
        "tool_call_mode",
        "computer_use",
        "computer_virtual_desktop",
        "computer_native_tools",
        "code_language",
        "code_llm_model",
        "speculation",
        "fast_mode",
        "fast_mode_model_bound",
        "theme",
        "asr_url",
        "update_check",
        "animations",
        "tsp",
        "session_search",
        "architecture",
        "shinu",
        "daemon_autostart",
        "remote_access",
        "telemetry",
        "prompt_correction",
        "progress_tracker",
        "file_snapshots",
        "prompt_history",
        "notifications",
        "context_limits",
        "permission_mode",
        "yolo_acknowledged",
        "permission",
        "additional_directories",
    }) |profile_key| {
        if (std.mem.eql(u8, key, profile_key)) return true;
    }
    return false;
}

fn appendIgnoredProjectProfileSettingDiagnostics(
    alloc: Allocator,
    diagnostics: *std.ArrayList(ConfigDiagnostic),
    root: std.json.Value,
) !void {
    if (root != .object) return;
    var iterator = root.object.iterator();
    while (iterator.next()) |entry| {
        if (!isProfileOnlySettingKey(entry.key_ptr.*)) continue;
        try diagnostics.append(alloc, .{
            .layer = .project,
            .cause = .ignored_project_user_only_setting,
            .setting_key = try mem_utils.dupe(alloc, entry.key_ptr.*),
        });
    }
}

fn choicesForKey(key: []const u8) []const u8 {
    return if (std.ascii.indexOfIgnoreCase(key, "snapcompact_overflow") != null)
        snapcompact_overflow_choices
    else if (std.ascii.indexOfIgnoreCase(key, "compaction") != null)
        compaction_strategy_choices
    else if (std.ascii.indexOfIgnoreCase(key, "tool_call_mode") != null)
        tool_call_mode_choices
    else if (std.ascii.indexOfIgnoreCase(key, "code_language") != null)
        code_language_choices
    else if (std.ascii.indexOfIgnoreCase(key, "computer_native_tools") != null)
        computer_native_tools_choices
    else if (std.ascii.eqlIgnoreCase(key, "language"))
        language_choices
    else
        output_style_choices;
}

/// Profile choice keys never reject the whole layer: an unknown or mistyped id
/// is diagnosed here and left unset, so the built-in default stays in effect.
fn appendInvalidChoiceDiagnostics(
    alloc: Allocator,
    diagnostics: *std.ArrayList(ConfigDiagnostic),
    root: std.json.Value,
) !void {
    if (root != .object) return;
    inline for (choice_settings) |choice| {
        if (root.object.get(choice.key)) |value| {
            const valid = value == .string and choice.enum_type.parse(value.string) != null;
            if (!valid) try diagnostics.append(alloc, .{
                .layer = .user,
                .cause = .invalid_setting_choice,
                .setting_key = try mem_utils.dupe(alloc, choice.key),
            });
        }
    }
}

fn parse_compaction_trigger_k(value: std.json.Value) ?u32 {
    if (value != .integer or value.integer < 1 or value.integer > 10000) return null;
    return @intCast(value.integer);
}

/// Malformed compaction preferences leave only their own key unset.
fn append_invalid_compaction_preference_diagnostics(
    alloc: Allocator,
    diagnostics: *std.ArrayList(ConfigDiagnostic),
    root: std.json.Value,
) !void {
    if (root != .object) return;
    if (root.object.get("auto_compaction")) |value| {
        if (value != .bool) try diagnostics.append(alloc, .{
            .layer = .user,
            .cause = .malformed_settings,
            .setting_key = try mem_utils.dupe(alloc, "auto_compaction"),
        });
    }
    if (root.object.get("compaction_trigger_k")) |value| {
        if (parse_compaction_trigger_k(value) == null) try diagnostics.append(alloc, .{
            .layer = .user,
            .cause = .malformed_settings,
            .setting_key = try mem_utils.dupe(alloc, "compaction_trigger_k"),
        });
    }
}

/// The profile layer parse is atomic: one malformed field discards every
/// field, including provider routing. When that happens, re-parse only the
/// provider routing triple (connections, selection, per-provider models)
/// through the same layer-scoped parser so a broken sibling (for example a
/// mistyped effort) cannot silently drop the configured connection and fall
/// back to Gateway. The layer scope is identical to normal parsing, so
/// workspace override provider definitions stay ignored here too. Returns
/// true when the layer declared routing that is now installed; errors when
/// the routing fields themselves are broken.
fn salvageProviderRouting(alloc: Allocator, settings: *Settings, sources: *ConfigSources, value: std.json.Value, layer: SettingsLayer, source: ConfigSource) error{ OutOfMemory, InvalidProviderRouting }!bool {
    var routing_only: std.json.ObjectMap = .empty;
    defer routing_only.deinit(alloc);
    for ([_][]const u8{ "provider", "providers", "models", "search_model", "vision_model" }) |key| {
        const field = value.object.get(key) orelse continue;
        routing_only.put(alloc, key, field) catch return error.OutOfMemory;
    }
    if (routing_only.count() == 0) return false;
    var salvaged = parseSettingsValueForLayer(alloc, .{ .object = routing_only }, layer) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProviderRouting,
    };
    defer salvaged.deinit(alloc);
    if (salvaged.provider == null and salvaged.providers == null and salvaged.models.isEmpty()) return false;
    updateConfigSources(sources, salvaged, source);
    if (salvaged.providers) |registry| {
        if (settings.providers) |*old| old.deinit(alloc);
        settings.providers = registry;
        salvaged.providers = null;
    }
    if (salvaged.provider) |provider| settings.provider = provider;
    settings.models.mergeOwnedFrom(alloc, &salvaged.models) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManyModelPreferences => return error.InvalidProviderRouting,
    };
    return true;
}

fn updateConfigSources(sources: *ConfigSources, settings: Settings, source: ConfigSource) void {
    for (settings.models.entries.items) |entry| sources.models.set(entry.provider, source) catch |err| switch (err) {
        error.TooManyModelPreferences => telemetry.log(
            .warn,
            "config",
            .{},
            "dropping model provenance provider={s} source={s}: provenance table holds at most {d} provider names",
            .{ entry.provider.label(), @tagName(source), model_preferences.max_preferences },
        ),
    };
    if (settings.provider != null) sources.provider = source;
    if (settings.permission_mode != null) sources.permission_mode = source;
    if (settings.max_agent_steps != null) sources.max_agent_steps = source;
    if (settings.max_tool_result_bytes != null) sources.max_tool_result_bytes = source;
    if (settings.context != null) sources.context = source;
    if (settings.effort != null) sources.effort = source;
    if (settings.reply_style != null) sources.reply_style = source;
    if (settings.language != null) sources.language = source;
    if (settings.compaction != null) sources.compaction = source;
    if (settings.auto_compaction != null) sources.auto_compaction = source;
    if (settings.compaction_trigger_k != null) sources.compaction_trigger_k = source;
    if (settings.snapcompact_overflow != null) sources.snapcompact_overflow = source;
    if (settings.tool_call_mode != null) sources.tool_call_mode = source;
    if (settings.computer_use != null) sources.computer_use = source;
    if (settings.computer_virtual_desktop != null) sources.computer_virtual_desktop = source;
    if (settings.session_search != null) sources.session_search = source;
    if (settings.architecture != null) sources.architecture = source;
    if (settings.shinu != null) sources.shinu = source;
    if (settings.daemon_autostart_set) sources.daemon_autostart = source;
    if (settings.computer_native_tools != null) sources.computer_native_tools = source;
    if (settings.code_language != null) sources.code_language = source;
    if (settings.code_llm_model_set or settings.code_llm_model != null) sources.code_llm_model = source;
    if (settings.fast_mode != null) sources.fast_mode = source;
    if (settings.fast_mode_model_bound != null) sources.fast_mode_model_bound = source;
    if (settings.update_check != null) sources.update_check = source;
    if (settings.prompt_history_enabled != null) sources.prompt_history_enabled = source;
    if (settings.progress_tracker != null) sources.progress_tracker = source;
    if (settings.file_snapshots != null) sources.file_snapshots = source;
    if (settings.notification_turn_end != null) sources.notification_turn_end = source;
    if (settings.notification_attention_required != null) sources.notification_attention_required = source;
    if (settings.notification_max != null) sources.notification_max = source;
}

const DetailedPermissionSource = enum {
    none,
    user,
    local,
};

const DetailedSettingsMergeState = struct {
    settings: *Settings,
    sources: *ConfigSources,
    permission_sources: *PermissionSourceViews,
    diagnostics: *std.ArrayList(ConfigDiagnostic),
    prompt_history_store_allowed: *bool,
    config_diagnostic: ?*?ConfigDiagnostic,
};

fn mergeDetailedSettingsLayer(
    alloc: Allocator,
    state: *const DetailedSettingsMergeState,
    value: std.json.Value,
    settings_layer: SettingsLayer,
    diagnostic_layer: ConfigLayer,
    source: ConfigSource,
    permission_source: DetailedPermissionSource,
) !void {
    if (diagnostic_layer == .user) {
        try appendInvalidChoiceDiagnostics(alloc, state.diagnostics, value);
        try append_invalid_compaction_preference_diagnostics(alloc, state.diagnostics, value);
    }
    var diagnostic_key: ?[]const u8 = null;
    if (parseSettingsValueForLayerWithDiagnostic(
        alloc,
        value,
        if (source == .user_workspace) .profile_workspace else settings_layer,
        &diagnostic_key,
    )) |layer_settings| {
        var incoming = layer_settings;
        defer incoming.deinit(alloc);
        incoming.context_limits.retag(switch (source) {
            .user_global => .user_global,
            .user_workspace => .user_workspace,
            else => .compiled_default,
        });
        updateConfigSources(state.sources, incoming, source);
        if (incoming.has_permission_rules) {
            switch (permission_source) {
                .none => {},
                .user => {
                    state.permission_sources.user.deinit(alloc);
                    state.permission_sources.user = try types.dupePermissionRuleSet(alloc, incoming.permission_rules);
                },
                .local => {
                    state.permission_sources.local.deinit(alloc);
                    state.permission_sources.local = try types.dupePermissionRuleSet(alloc, incoming.permission_rules);
                    state.permission_sources.user_shadowed_by_local = true;
                },
            }
        }
        try mergeSettings(state.settings, &incoming, alloc);
    } else |err| {
        if (err == error.OutOfMemory) return err;
        // Credential configuration is not recoverable: do not fall back to
        // another route or an unauthenticated gateway when it is invalid.
        if (diagnostic_layer == .user and err == error.InvalidAuth) return err;
        if (diagnostic_layer == .user and value == .object) {
            _ = salvageProviderRouting(alloc, state.settings, state.sources, value, if (source == .user_workspace) .profile_workspace else settings_layer, source) catch |salvage_err| switch (salvage_err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidProviderRouting => {
                    if (state.config_diagnostic) |out| {
                        out.* = .{
                            .layer = diagnostic_layer,
                            .cause = diagnosticCauseForParseError(err),
                            .setting_key = if (diagnostic_key) |key| try alloc.dupe(u8, key) else null,
                        };
                        return error.InvalidProfileConfiguration;
                    }
                    return err;
                },
            };
        }
        if (diagnostic_layer == .user and err == error.InvalidModelValue) state.prompt_history_store_allowed.* = false;
        try state.diagnostics.append(alloc, .{
            .layer = diagnostic_layer,
            .cause = diagnosticCauseForParseError(err),
            .setting_key = if (diagnostic_key) |key| try alloc.dupe(u8, key) else null,
        });
    }
}

fn diagnosticCauseForParseError(err: anyerror) ConfigDiagnosticCause {
    return switch (err) {
        error.InvalidModelValue => .invalid_model_id,
        error.InvalidContextLimitsType,
        error.UnknownContextLimit,
        error.InvalidContextLimitValue,
        => .invalid_context_limits,
        else => .malformed_settings,
    };
}

fn diagnosticCauseForUserStoreError(err: anyerror) ConfigDiagnosticCause {
    return switch (err) {
        error.DurablePathUnsafe => .durable_path_unsafe,
        error.PrivateStatePermissionsUnsupported => .private_state_permissions_unsupported,
        else => .malformed_settings,
    };
}

pub fn ensureStateLayout(paths: Paths) !void {
    if (paths.home_reirin_dir) |dir| try ensureAbsoluteDir(dir);
    if (paths.sessions_dir) |dir| try ensureAbsoluteDir(dir);
}

pub fn parsePermissionMode(raw: []const u8) ?types.PermissionMode {
    return types.PermissionMode.parse(raw);
}

pub fn parsePermissionAction(raw: []const u8) ?types.PermissionAction {
    if (std.ascii.eqlIgnoreCase(raw, "allow")) return .allow;
    if (std.ascii.eqlIgnoreCase(raw, "ask")) return .ask;
    if (std.ascii.eqlIgnoreCase(raw, "deny")) return .deny;
    return null;
}

pub fn makeAbsolutePath(path_abs: []const u8) !void {
    const zio = io_mod.getIo();
    var root = try std.Io.Dir.openDirAbsolute(zio, "/", .{});
    defer root.close(zio);

    const relative_to_root = std.mem.trimStart(u8, path_abs, "/");
    if (relative_to_root.len == 0) return;
    try root.createDirPath(zio, relative_to_root);
}

fn ensureAbsoluteDir(path_abs: []const u8) !void {
    const zio = io_mod.getIo();
    var dir = std.Io.Dir.openDirAbsolute(zio, path_abs, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            try makeAbsolutePath(path_abs);
            return;
        },
        else => return err,
    };
    dir.close(zio);
}

pub fn userSettingsPath(alloc: Allocator) !?[]u8 {
    const home = io_mod.getenv("HOME") orelse return null;
    return try profile_paths.settingsPath(alloc, home);
}

pub const AllowlistResetScope = settings_store.AllowlistResetScope;
pub const PermissionMutation = settings_store.PermissionMutation;
pub const PermissionScope = settings_store.PermissionScope;
pub const StatuslineItem = settings_store.StatuslineItem;
pub const UserSettingsPatch = settings_store.UserSettingsPatch;
pub const WorkspaceDirectoryMutation = settings_store.WorkspaceDirectoryMutation;
pub const CommitOutcome = settings_store.CommitOutcome;

pub const CommitAttempt = union(enum) {
    outcome: CommitOutcome,
    failure: anyerror,
};

pub fn attemptUserPreferences(
    alloc: Allocator,
    patch: UserSettingsPatch,
) CommitAttempt {
    const home = io_mod.getenv("HOME") orelse return .{ .failure = error.HomeNotSet };
    var store = settings_store.Store.initFromHome(alloc, home, .writable) catch |err| {
        return .{ .failure = err };
    };
    defer store.deinit(alloc);
    const outcome = store.applyUserPatch(alloc, patch) catch |err| return .{ .failure = err };
    return .{ .outcome = outcome };
}

pub fn attemptProjectMcpMutation(
    alloc: Allocator,
    workspace_root: []const u8,
    action: project_config.ProjectMcpAction,
) CommitAttempt {
    const home = io_mod.getenv("HOME") orelse return .{ .failure = error.HomeNotSet };
    var store = settings_store.Store.initFromHome(alloc, home, .writable) catch |err| {
        return .{ .failure = err };
    };
    defer store.deinit(alloc);
    const outcome = store.applyProjectMcpMutation(alloc, .{
        .workspace_root = workspace_root,
        .action = action,
    }) catch |err| return .{ .failure = err };
    return .{ .outcome = outcome };
}

pub fn setUserPreferences(
    alloc: Allocator,
    patch: UserSettingsPatch,
) !CommitOutcome {
    const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    return store.applyUserPatch(alloc, patch);
}

const PreparedProviderAddition = struct {
    addition: settings_store.ProviderAddition,
    owned_model: ?[]u8 = null,

    pub fn deinit(self: PreparedProviderAddition, alloc: Allocator) void {
        if (self.owned_model) |model| alloc.free(model);
    }

    pub fn save(self: *PreparedProviderAddition, alloc: Allocator, api_key: ?[]const u8) !void {
        if (try addProvider(alloc, self.addition, api_key)) |saved| {
            if (self.owned_model) |model| alloc.free(model);
            self.owned_model = saved;
            self.addition.model = saved;
        }
    }
};

/// Resolve and verify a new provider before any settings or key writes.
/// Existing CLI model overrides deliberately bypass discovery. A new provider
/// may only send the credential supplied on this addition, never a stored
/// key left behind under the same name by an earlier connection.
pub fn prepareProviderAddition(alloc: Allocator, addition: settings_store.ProviderAddition, api_key: ?[]const u8) !PreparedProviderAddition {
    try settings_store.validateProviderAddition(addition);
    if (api_key) |key| {
        if (addition.auth == .none) return error.UnexpectedApiKey;
        try provider_keys.validate_key(key);
    }
    var prepared = PreparedProviderAddition{ .addition = addition };
    prepared.addition.base_url = try configured_provider.validate_base_url(addition.protocol, addition.base_url);
    if (addition.model != null) return prepared;

    const token = api_key;
    if (addition.auth != .none) {
        provider_keys.validate_key(token orelse return error.ModelDiscoveryMissingCredential) catch |err| switch (err) {
            error.MissingApiKey => return error.ModelDiscoveryMissingCredential,
            else => return err,
        };
    }
    const definition: configured_provider.Definition = .{
        .id = addition.id,
        .protocol = addition.protocol,
        .base_url = prepared.addition.base_url,
        .auth = addition.auth,
    };
    const model = try discoverProviderModel(alloc, &definition, token);
    prepared.owned_model = model;
    prepared.addition.model = model;
    prepared.addition.model_is_discovered = true;
    return prepared;
}

fn discoverProviderModel(alloc: Allocator, definition: *const configured_provider.Definition, token: ?[]const u8) ![]u8 {
    const credentials = @import("../auth/credentials.zig");
    const access: credentials.CatalogAccess = if (token) |value|
        credentials.catalogAccessForCredential(.configured, value)
    else
        .{ .public_only = .no_credential };
    return @import("../../providers/configured_http.zig").discover_default_model(alloc, definition, access) catch |err| switch (err) {
        error.MissingApiKey => return error.ModelDiscoveryMissingCredential,
        else => return err,
    };
}

/// Discovers a missing default without changing the selected provider. If a
/// choice was saved during discovery, returns that choice. Caller owns the ID.
pub fn discoverAndSaveProviderDefault(alloc: Allocator, definition: *const configured_provider.Definition, home: ?[]const u8) ![]u8 {
    const credentials = @import("../auth/credentials.zig");
    var store = try settings_store.Store.initFromHome(alloc, home orelse return error.HomeNotSet, .writable);
    defer store.deinit(alloc);
    var credential = (try credentials.loadDefinitionCredential(alloc, definition.*)) orelse return error.ModelDiscoveryMissingCredential;
    defer credential.deinit(alloc);
    const model = try discoverProviderModel(alloc, definition, credential.token);
    errdefer alloc.free(model);
    if (try store.saveDiscoveredDefault(alloc, .{ .provider = model_provider.parse(definition.id).?, .model = model })) |saved| {
        alloc.free(model);
        return saved;
    }
    return model;
}

/// Persist a new connection without changing the active provider or model.
/// All addition strings and `api_key` are borrowed for this call. A key is
/// written to the profile key store before settings, so a failed key write
/// leaves settings untouched; a definite settings failure removes that key
/// again. Errors propagate unchanged; SettingsCommitIndeterminate means the
/// addition may already be on disk (the key is then kept).
fn addProvider(alloc: Allocator, addition: settings_store.ProviderAddition, api_key: ?[]const u8) !?[]u8 {
    const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    // Any key already stored under this ID (for example from a provider that
    // was removed by hand) is restored if the settings commit definitely fails.
    var previous_key: ?[]u8 = null;
    defer if (previous_key) |key| secret.zeroAndFree(alloc, key);
    if (api_key) |key| {
        if (addition.auth == .none) return error.UnexpectedApiKey;
        try settings_store.validateProviderAddition(addition);
        try provider_keys.validate_key(key);
        previous_key = try provider_keys.load(alloc, addition.id);
        try provider_keys.put(alloc, addition.id, key);
    }
    return store.addProvider(alloc, addition) catch |err| {
        if (api_key != null and err != error.SettingsCommitIndeterminate) rollbackProviderKey(alloc, addition.id, previous_key);
        return err;
    };
}

fn rollbackProviderKey(alloc: Allocator, id: []const u8, previous_key: ?[]const u8) void {
    if (previous_key) |key| {
        provider_keys.put(alloc, id, key) catch |err| telemetry.log(.err, "config", .{}, "provider key rollback failed err={s}", .{@errorName(err)});
    } else {
        _ = provider_keys.remove(alloc, id) catch |err| blk: {
            telemetry.log(.err, "config", .{}, "provider key rollback failed err={s}", .{@errorName(err)});
            break :blk false;
        };
    }
}

test "provider addition stores a direct key outside settings and rolls it back on failure" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const test_home = try TestHome.install(alloc, null);
    defer test_home.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try test_home.map.put("HOME", home);

    const addition = settings_store.ProviderAddition{
        .id = "keyed",
        .protocol = .@"openai-chat-completions",
        .base_url = "https://example.com/v1",
        .auth = .bearer,
        .model = "model",
    };
    try std.testing.expectError(error.UnexpectedApiKey, addProvider(alloc, .{ .id = "x", .protocol = addition.protocol, .base_url = addition.base_url, .auth = .none, .model = "m" }, "sk-direct"));
    try std.testing.expect(try addProvider(alloc, addition, "sk-direct-key") == null);
    var store = try settings_store.Store.initFromHome(alloc, home, .read_only);
    defer store.deinit(alloc);
    const bytes = try store.readPrimaryForTest(alloc);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "sk-direct-key") == null);
    var settings = try parseSettingsJson(alloc, bytes);
    defer settings.deinit(alloc);
    const definition = settings.providers.?.get("keyed").?;
    try std.testing.expectEqual(configured_provider.Auth.bearer, definition.auth);
    const stored = (try provider_keys.load(alloc, "keyed")).?;
    defer secret.zeroAndFree(alloc, stored);
    try std.testing.expectEqualStrings("sk-direct-key", stored);

    // A rejected settings write restores the existing key rather than
    // clobbering or deleting it.
    try std.testing.expectError(error.ProviderAlreadyExists, addProvider(alloc, addition, "sk-replacement"));
    const kept = (try provider_keys.load(alloc, "keyed")).?;
    defer secret.zeroAndFree(alloc, kept);
    try std.testing.expectEqualStrings("sk-direct-key", kept);
    var other = addition;
    other.id = "other";
    try std.testing.expectError(error.InvalidApiKey, addProvider(alloc, other, "bad key"));
    try std.testing.expect(try provider_keys.load(alloc, "other") == null);
}

pub fn mutateWorkspaceDirectory(
    alloc: Allocator,
    mutation: WorkspaceDirectoryMutation,
) !CommitOutcome {
    const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    return store.applyWorkspaceDirectoryPatch(alloc, mutation);
}

pub fn mutatePermission(
    alloc: Allocator,
    mutation: PermissionMutation,
) !CommitOutcome {
    const home = io_mod.getenv("HOME") orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    return store.applyPermissionPatch(alloc, mutation);
}

pub fn addPermissionRule(
    alloc: Allocator,
    scope: PermissionScope,
    workspace_root: ?[]const u8,
    category: []const u8,
    pattern: []const u8,
    action: types.PermissionAction,
) !CommitOutcome {
    return mutatePermission(alloc, .{
        .scope = scope,
        .workspace_root = workspace_root,
        .patch = .{ .add = .{
            .category = category,
            .pattern = pattern,
            .action = action,
        } },
    });
}

pub fn removePermissionRule(
    alloc: Allocator,
    scope: PermissionScope,
    workspace_root: ?[]const u8,
    category: []const u8,
    pattern: []const u8,
) !CommitOutcome {
    return mutatePermission(alloc, .{
        .scope = scope,
        .workspace_root = workspace_root,
        .patch = .{ .remove = .{
            .category = category,
            .pattern = pattern,
        } },
    });
}

pub fn removeAllowlistRules(
    alloc: Allocator,
    permission_scope: PermissionScope,
    workspace_root: ?[]const u8,
    reset_scope: AllowlistResetScope,
) !CommitOutcome {
    return mutatePermission(alloc, .{
        .scope = permission_scope,
        .workspace_root = workspace_root,
        .patch = .{ .reset = reset_scope },
    });
}

fn discoverPathsWithOptionalHome(alloc: Allocator, home_dir: ?[]const u8, workspace_root: []const u8) !Paths {
    const trimmed_workspace = session_store_paths.normalizeWorkspaceRoot(workspace_root);
    if (trimmed_workspace.len == 0) return error.InvalidWorkspaceRoot;

    var paths: Paths = .{
        .workspace_settings = undefined,
        .workspace_root = try mem_utils.dupe(alloc, trimmed_workspace),
    };
    errdefer mem_utils.free(alloc, paths.workspace_root);

    if (home_dir) |home| {
        paths.home_dir = try mem_utils.dupe(alloc, home);
        errdefer mem_utils.free(alloc, paths.home_dir.?);

        paths.home_reirin_dir = try profile_paths.rootDir(alloc, home);
        errdefer mem_utils.free(alloc, paths.home_reirin_dir.?);

        paths.user_settings = try profile_paths.settingsPath(alloc, home);
        errdefer mem_utils.free(alloc, paths.user_settings.?);

        paths.sessions_dir = try profile_paths.sessionsDir(alloc, home);
        errdefer mem_utils.free(alloc, paths.sessions_dir.?);
    }

    paths.workspace_settings = try std.fs.path.join(alloc, &.{ trimmed_workspace, ".reirin.json" });
    errdefer mem_utils.free(alloc, paths.workspace_settings);

    return paths;
}

pub fn loadMergedSettingsFromPaths(alloc: Allocator, paths: Paths) !Settings {
    errdefer telemetry.configure(.{});
    var settings = Settings{};
    errdefer settings.deinit(alloc);

    const user_text = try readOptionalUserSettingsFile(alloc, paths);
    defer if (user_text) |owned| mem_utils.free(alloc, owned);

    if (user_text) |text| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidSettingsShape;

        try mergeSettingsFile(&settings, alloc, paths.workspace_settings);

        var user_settings = try parseSettingsValueForLayer(alloc, parsed.value, .profile);
        defer user_settings.deinit(alloc);
        user_settings.context_limits.retag(.user_global);
        try mergeSettings(&settings, &user_settings, alloc);

        try mergeWorkspaceOverridesFromValue(&settings, alloc, parsed.value, paths.workspace_root);
        try bind_selected_provider(&settings);
        telemetry.configure(.{ .enabled = settings.telemetry.enabled, .content = settings.telemetry.content });
        return settings;
    }

    try mergeSettingsFile(&settings, alloc, paths.workspace_settings);
    try bind_selected_provider(&settings);
    telemetry.configure(.{ .enabled = settings.telemetry.enabled, .content = settings.telemetry.content });
    return settings;
}

fn readOptionalUserSettingsFile(alloc: Allocator, paths: Paths) !?[]u8 {
    if (paths.home_dir) |home| {
        var store = try settings_store.Store.initFromHome(alloc, home, .read_only);
        defer store.deinit(alloc);
        var primary = try store.loadPrimary(alloc);
        errdefer primary.deinit(alloc);
        return switch (primary) {
            .absent => null,
            .valid => |bytes| blk: {
                primary = .absent;
                break :blk bytes;
            },
            .invalid => error.InvalidSettingsFormat,
            .oversized => error.StreamTooLong,
        };
    }
    if (paths.user_settings) |path| return try readOptionalFile(alloc, path);
    return null;
}

fn mergeWorkspaceOverridesFromValue(target: *Settings, alloc: Allocator, root_value: std.json.Value, workspace_root: []const u8) !void {
    if (root_value != .object) return error.InvalidSettingsShape;

    const workspaces_val = root_value.object.get("workspaces") orelse return;
    if (workspaces_val != .object) return;

    const override_val = workspaces_val.object.get(workspace_root) orelse return;
    if (override_val != .object) return;

    var override_settings = try parseSettingsValueForLayer(alloc, override_val, .profile_workspace);
    defer override_settings.deinit(alloc);
    override_settings.context_limits.retag(.user_workspace);
    try mergeSettings(target, &override_settings, alloc);
}

fn mergeSettingsFile(target: *Settings, alloc: Allocator, path: []const u8) !void {
    const bytes = (try readOptionalFile(alloc, path)) orelse return;
    defer mem_utils.free(alloc, bytes);

    var parsed = try parseSettingsJsonForLayer(alloc, bytes, .project);
    defer parsed.deinit(alloc);
    try mergeSettings(target, &parsed, alloc);
}

fn readOptionalFile(alloc: Allocator, path: []const u8) !?[]u8 {
    var file = io_mod.openExistingRegularFile(
        std.Io.Dir.cwd(),
        path,
        .read_only,
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());

    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file or stat.size > max_settings_bytes) return error.StreamTooLong;
    return try io_mod.readFileToEnd(alloc, &file, max_settings_bytes + 1);
}

fn parseSettingsJson(alloc: Allocator, json_text: []const u8) !Settings {
    return parseSettingsJsonForLayer(alloc, json_text, .profile);
}

fn parseSettingsJsonForLayer(alloc: Allocator, json_text: []const u8, layer: SettingsLayer) !Settings {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_text, .{});
    defer parsed.deinit();
    return parseSettingsValueForLayer(alloc, parsed.value, layer);
}

const SettingsLayer = enum {
    profile,
    profile_workspace,
    project,
};

fn parseSettingsValueForLayer(
    alloc: Allocator,
    root: std.json.Value,
    layer: SettingsLayer,
) !Settings {
    return parseSettingsValueForLayerWithDiagnostic(alloc, root, layer, null);
}

/// Tracks the field being decoded without reparsing or changing validation.
const SettingsParser = struct {
    object: std.json.ObjectMap,
    diagnostic_key: ?*?[]const u8,

    fn get(self: *const SettingsParser, key: []const u8) ?std.json.Value {
        const value = self.object.get(key) orelse return null;
        if (self.diagnostic_key) |out| out.* = key;
        return value;
    }

    fn contains(self: *const SettingsParser, key: []const u8) bool {
        return self.get(key) != null;
    }
};

fn parseSettingsValueForLayerWithDiagnostic(
    alloc: Allocator,
    value: std.json.Value,
    layer: SettingsLayer,
    diagnostic_key: ?*?[]const u8,
) !Settings {
    if (value != .object) return error.InvalidSettingsShape;
    const root: SettingsParser = .{ .object = value.object, .diagnostic_key = diagnostic_key };

    var settings = Settings{};
    errdefer settings.deinit(alloc);

    if (layer == .profile) {
        if (root.get("providers")) |providers| settings.providers = try configured_provider.Registry.parse(alloc, providers);
        try parseModelRoute(&settings, alloc, &root, "search_model");
        try parseModelRoute(&settings, alloc, &root, "vision_model");
        if (root.get("remote_access")) |access| {
            if (access != .bool) return error.InvalidRemoteAccessType;
            settings.remote_access = access.bool;
        }
    }
    if (layer != .project) try parseProfileOnlyFields(
        &settings,
        alloc,
        &root,
        layer,
    );
    try parseProjectSafeFields(&settings, &root);

    return settings;
}

/// `"<provider>/<model>"` routes live on the
/// registry so they travel with the definitions they name; an unknown
/// provider is a configuration error.
fn parseModelRoute(settings: *Settings, alloc: Allocator, root: *const SettingsParser, comptime key: []const u8) !void {
    const value = root.get(key) orelse return;
    const Errors = if (comptime std.mem.eql(u8, key, "search_model"))
        .{ error.InvalidSearchModelType, error.InvalidSearchModelValue, error.UnknownSearchModelProvider }
    else
        .{ error.InvalidVisionModelType, error.InvalidVisionModelValue, error.UnknownVisionModelProvider };
    if (value != .string) return Errors[0];
    const registry: configured_provider.Registry = settings.providers orelse .{};
    const route = configured_provider.ModelRef.parse(registry, value.string) catch |err| switch (err) {
        error.UnknownProvider => return Errors[2],
        error.InvalidModelRef, error.LimitExceeded, error.InvalidModelId => return Errors[1],
    };
    const owned = try route.dupe(alloc);
    // providers is non-null here: parse succeeded only if the id was found.
    @field(settings.providers.?, key) = owned;
}

/// Top-level `model` is `"<provider-id>/<model-id>"`. The profile layer
/// checks the id against its own `providers`
/// registry; workspace overrides carry no registry, so their provider is
/// checked when selection binds.
fn parseTopLevelModel(registry: ?configured_provider.Registry, layer: SettingsLayer, value: []const u8) !configured_provider.ModelRef {
    if (layer == .profile) {
        return configured_provider.ModelRef.parse(registry orelse .{}, value) catch |err| switch (err) {
            error.UnknownProvider => error.UnknownModelProvider,
            error.InvalidModelRef, error.LimitExceeded, error.InvalidModelId => error.InvalidModelValue,
        };
    }
    return configured_provider.ModelRef.split(value) catch error.InvalidModelValue;
}

fn parseProfileOnlyFields(
    settings: *Settings,
    alloc: Allocator,
    root: *const SettingsParser,
    layer: SettingsLayer,
) !void {
    if (root.get("provider")) |provider_value| {
        if (provider_value != .string) return error.InvalidProviderType;
        settings.provider = model_provider.parse(provider_value.string) orelse
            return error.InvalidProviderValue;
    }

    if (root.get("models")) |models_value| {
        if (models_value != .object) return error.InvalidModelType;
        var iterator = models_value.object.iterator();
        while (iterator.next()) |entry| {
            const provider = model_provider.parse(entry.key_ptr.*) orelse return error.InvalidProviderValue;
            const model_value = entry.value_ptr.*;
            if (model_value != .string) return error.InvalidModelType;
            settings_store.validateModel(model_value.string) catch return error.InvalidModelValue;
            try settings.models.putCopy(alloc, provider, model_value.string);
        }
    }

    if (root.get("model")) |model_value| {
        if (model_value != .string) return error.InvalidModelType;
        const route = try parseTopLevelModel(settings.providers, layer, model_value.string);
        const provider = model_provider.parse(route.provider_id) orelse return error.InvalidModelValue;
        if (settings.provider == null) settings.provider = provider;
        if (settings.models.get(provider) == null) try settings.models.putCopy(alloc, provider, route.model);
    }

    if (root.get("permission_mode")) |permission_mode_value| {
        const value = permission_mode_value;
        if (value != .string) return error.InvalidPermissionModeType;
        settings.permission_mode = parsePermissionMode(value.string) orelse return error.InvalidPermissionMode;
    }

    if (root.get("yolo_acknowledged")) |acknowledged_value| {
        if (acknowledged_value != .bool) return error.InvalidYoloAcknowledgedType;
        settings.yolo_acknowledged = acknowledged_value.bool;
    }

    if (root.get("context_limits")) |context_limits_value| {
        settings.context_limits = try context_limits.parseJsonObject(context_limits_value);
    }

    if (root.get("review_model")) |review_model_value| {
        const value = review_model_value;
        if (value != .string) return error.InvalidReviewModelType;
        const trimmed = std.mem.trim(u8, value.string, " \t\r\n");
        if (trimmed.len > 0) {
            settings_store.validateModel(trimmed) catch |err| {
                telemetry.log(.warn, "core", .{}, "ignoring invalid review_model value err={s}", .{@errorName(err)});
                return error.InvalidReviewModelValue;
            };
            settings.review_model = try mem_utils.dupe(alloc, trimmed);
        }
    }

    if (root.get("code_llm_model")) |value| {
        if (value == .null) {
            settings.code_llm_model_set = true;
        } else {
            if (value != .string) return error.InvalidCodeLlmModelType;
            const trimmed = std.mem.trim(u8, value.string, " \t\r\n");
            if (trimmed.len > 0) {
                settings_store.validateModel(trimmed) catch return error.InvalidCodeLlmModelValue;
                settings.code_llm_model = try mem_utils.dupe(alloc, trimmed);
                settings.code_llm_model_set = true;
            }
        }
    }

    if (root.get("review_engine")) |review_engine_value| {
        if (review_engine_value != .string) return error.InvalidReviewEngineType;
        const trimmed = std.mem.trim(u8, review_engine_value.string, " \t\r\n");
        if (review_engine.Engine.parse(trimmed)) |engine| {
            settings.review_engine = engine;
        } else if (trimmed.len > 0) {
            telemetry.log(.warn, "core", .{}, "ignoring invalid review_engine value_bytes={d}", .{trimmed.len});
        }
    }

    if (root.get("cot_review")) |value| {
        if (value != .bool) return error.InvalidCotReviewType;
        settings.cot_review = value.bool;
    }

    if (root.get("computer_use")) |value| {
        if (value != .bool) return error.InvalidComputerUseType;
        settings.computer_use = value.bool;
    }

    if (root.get("computer_virtual_desktop")) |value| {
        if (value != .bool) return error.InvalidComputerVirtualDesktopType;
        settings.computer_virtual_desktop = value.bool;
    }

    if (root.get("fast_mode")) |fast_mode_value| {
        const value = fast_mode_value;
        if (value != .bool) return error.InvalidFastModeType;
        settings.fast_mode = value.bool;
    }

    if (root.get("fast_mode_model_bound")) |bound_value| {
        if (bound_value != .bool) return error.InvalidFastModeBindingType;
        settings.fast_mode_model_bound = bound_value.bool;
    }

    if (root.get("theme")) |theme_value| {
        const value = theme_value;
        if (value != .string) return error.InvalidThemeType;
        if (value.string.len > 0) settings.theme = try mem_utils.dupe(alloc, value.string);
    }

    if (root.get("asr_url")) |asr_url_value| {
        if (asr_url_value != .string) return error.InvalidAsrUrlType;
        if (asr_url_value.string.len > 0) settings.asr_url = try mem_utils.dupe(alloc, asr_url_value.string);
    }

    if (root.get("update_check")) |value| {
        if (value != .bool) return error.InvalidUpdateCheckType;
        settings.update_check = value.bool;
    }

    if (root.get("animations")) |animations_value| {
        settings.animations = motion_level.MotionLevel.fromJson(animations_value) orelse return error.InvalidAnimationsType;
    }

    if (root.get("tsp")) |tsp_value| {
        settings.tsp = TspSetting.fromJson(tsp_value) orelse return error.InvalidTspType;
    }

    if (root.get("session_search")) |value| {
        if (value != .bool) return error.InvalidSessionSearchType;
        settings.session_search = value.bool;
    }

    if (root.get("architecture")) |value| {
        if (value != .bool) return error.InvalidArchitectureType;
        settings.architecture = value.bool;
    }

    if (root.get("shinu")) |value| {
        if (value != .bool) return error.InvalidShinuType;
        settings.shinu = value.bool;
    }

    if (root.get("progress_tracker")) |value| {
        if (value != .bool) return error.InvalidProgressTrackerType;
        settings.progress_tracker = value.bool;
    }

    if (root.get("daemon_autostart")) |value| {
        if (value != .bool) return error.InvalidDaemonAutostartType;
        settings.daemon_autostart = value.bool;
        settings.daemon_autostart_set = true;
    }

    if (root.get("telemetry")) |value| {
        settings.telemetry = try TelemetrySettings.fromJson(value);
        settings.telemetry_enabled_set = value.object.contains("enabled");
        settings.telemetry_content_set = value.object.contains("content");
    }

    if (root.get("prompt_correction")) |value| {
        if (value != .bool) return error.InvalidPromptCorrectionType;
        settings.prompt_correction = value.bool;
    }

    if (root.get("speculation")) |value| {
        if (value != .bool) return error.InvalidSpeculationType;
        settings.speculation = value.bool;
    }

    if (root.get("file_snapshots")) |value| {
        if (value != .bool) return error.InvalidFileSnapshotsType;
        settings.file_snapshots = value.bool;
    }

    if (root.get("prompt_history")) |prompt_history_value| {
        if (prompt_history_value != .object) return error.InvalidPromptHistoryType;
        if (prompt_history_value.object.get("enabled")) |enabled| {
            if (enabled != .bool) return error.InvalidPromptHistoryEnabledType;
            settings.prompt_history_enabled = enabled.bool;
        }
    }

    if (root.get("effort")) |effort_value| {
        const value = effort_value;
        switch (value) {
            .string => |raw| settings.effort = types.ReasoningEffort.parse(raw) orelse return error.InvalidEffortValue,
            .null => settings.effort = .auto,
            else => return error.InvalidEffortType,
        }
    }

    // Unknown ids are reported by appendInvalidChoiceDiagnostics and leave the
    // key unset so the rest of the layer still applies.
    inline for (choice_settings) |choice| {
        if (root.get(choice.key)) |value| {
            if (value == .string) @field(settings, choice.key) = choice.enum_type.parse(value.string);
        }
    }

    // Invalid preference values are diagnosed separately and do not reject siblings.
    if (root.get("auto_compaction")) |value| {
        if (value == .bool) settings.auto_compaction = value.bool;
    }
    if (root.get("compaction_trigger_k")) |value| {
        settings.compaction_trigger_k = parse_compaction_trigger_k(value);
    }

    if (root.get("notifications")) |notifications_value| {
        if (notifications_value != .object) return error.InvalidNotificationsType;
        if (notifications_value.object.get("turn_end")) |value| {
            if (value != .bool) return error.InvalidNotificationTurnEndType;
            settings.notification_turn_end = value.bool;
        }
        if (notifications_value.object.get("attention_required")) |value| {
            if (value != .bool) return error.InvalidNotificationAttentionRequiredType;
            settings.notification_attention_required = value.bool;
        }
        if (notifications_value.object.get("max")) |value| {
            if (value != .bool) return error.InvalidNotificationMaxType;
            settings.notification_max = value.bool;
        }
    }

    if (root.get("permission")) |permission_value| {
        const value = permission_value;
        settings.permission_rules.deinit(alloc);
        settings.permission_rules = try parsePermissionConfig(alloc, value);
        settings.has_permission_rules = true;
    }
}

fn parseProjectSafeFields(settings: *Settings, root: *const SettingsParser) !void {
    if (root.get("max_agent_steps")) |max_agent_steps_value| {
        const value = max_agent_steps_value;
        if (value != .integer) return error.InvalidMaxAgentStepsType;
        if (value.integer < 0) return error.InvalidMaxAgentStepsValue;
        settings.max_agent_steps = std.math.cast(usize, value.integer) orelse return error.InvalidMaxAgentStepsValue;
    }

    if (root.get("max_tool_result_bytes")) |max_tool_result_bytes_value| {
        const value = max_tool_result_bytes_value;
        if (value != .integer) return error.InvalidMaxToolResultBytesType;
        if (value.integer < @as(i64, @intCast(tool_result_limits.min_configured_tool_result_bytes))) return error.InvalidMaxToolResultBytesValue;
        settings.max_tool_result_bytes = std.math.cast(usize, value.integer) orelse return error.InvalidMaxToolResultBytesValue;
    }

    if (root.get("context")) |context_value| {
        const value = context_value;
        if (value != .bool) return error.InvalidContextType;
        settings.context = value.bool;
    }
}

fn mergeSettings(target: *Settings, incoming: *Settings, alloc: Allocator) !void {
    try target.models.mergeOwnedFrom(alloc, &incoming.models);
    if (incoming.providers) |providers| {
        if (target.providers) |*old| old.deinit(alloc);
        target.providers = providers;
        incoming.providers = null;
    }
    if (incoming.provider) |value| target.provider = value;
    if (incoming.permission_mode) |value| target.permission_mode = value;
    if (incoming.yolo_acknowledged) |value| target.yolo_acknowledged = value;
    if (incoming.max_agent_steps) |value| target.max_agent_steps = value;
    if (incoming.max_tool_result_bytes) |value| target.max_tool_result_bytes = value;
    target.context_limits.merge(incoming.context_limits);
    if (incoming.context) |value| target.context = value;
    if (incoming.fast_mode) |value| target.fast_mode = value;
    if (incoming.fast_mode_model_bound) |value| target.fast_mode_model_bound = value;
    if (incoming.theme) |value| {
        if (target.theme) |old| mem_utils.free(alloc, old);
        target.theme = value;
        incoming.theme = null;
    }
    if (incoming.asr_url) |value| {
        if (target.asr_url) |old| mem_utils.free(alloc, old);
        target.asr_url = value;
        incoming.asr_url = null;
    }
    if (incoming.update_check) |value| target.update_check = value;
    if (incoming.animations) |value| target.animations = value;
    if (incoming.tsp) |value| target.tsp = value;
    if (incoming.session_search) |value| target.session_search = value;
    if (incoming.architecture) |value| target.architecture = value;
    if (incoming.shinu) |value| target.shinu = value;
    if (incoming.daemon_autostart_set) {
        target.daemon_autostart = incoming.daemon_autostart;
        target.daemon_autostart_set = true;
    }
    if (incoming.remote_access) |value| target.remote_access = value;
    if (incoming.telemetry_enabled_set) {
        target.telemetry.enabled = incoming.telemetry.enabled;
        target.telemetry_enabled_set = true;
    }
    if (incoming.telemetry_content_set) {
        target.telemetry.content = incoming.telemetry.content;
        target.telemetry_content_set = true;
    }
    if (incoming.prompt_correction) |value| target.prompt_correction = value;
    if (incoming.speculation) |value| target.speculation = value;
    if (incoming.cot_review) |value| target.cot_review = value;
    if (incoming.progress_tracker) |value| target.progress_tracker = value;
    if (incoming.file_snapshots) |value| target.file_snapshots = value;
    if (incoming.prompt_history_enabled) |value| target.prompt_history_enabled = value;
    if (incoming.effort) |value| target.effort = value;
    if (incoming.reply_style) |value| target.reply_style = value;
    if (incoming.language) |value| target.language = value;
    if (incoming.compaction) |value| target.compaction = value;
    if (incoming.auto_compaction) |value| target.auto_compaction = value;
    if (incoming.compaction_trigger_k) |value| target.compaction_trigger_k = value;
    if (incoming.snapcompact_overflow) |value| target.snapcompact_overflow = value;
    if (incoming.tool_call_mode) |value| target.tool_call_mode = value;
    if (incoming.computer_use) |value| target.computer_use = value;
    if (incoming.computer_virtual_desktop) |value| target.computer_virtual_desktop = value;
    if (incoming.computer_native_tools) |value| target.computer_native_tools = value;
    if (incoming.code_language) |value| target.code_language = value;
    if (incoming.review_model) |value| {
        if (target.review_model) |old| mem_utils.free(alloc, old);
        target.review_model = value;
        incoming.review_model = null;
    }
    if (incoming.code_llm_model_set or incoming.code_llm_model != null) {
        if (target.code_llm_model) |old| mem_utils.free(alloc, old);
        target.code_llm_model = incoming.code_llm_model;
        target.code_llm_model_set = true;
        incoming.code_llm_model = null;
        incoming.code_llm_model_set = false;
    }
    if (incoming.review_engine) |value| target.review_engine = value;
    if (incoming.notification_turn_end) |value| target.notification_turn_end = value;
    if (incoming.notification_attention_required) |value| target.notification_attention_required = value;
    if (incoming.notification_max) |value| target.notification_max = value;

    if (incoming.has_permission_rules) {
        target.permission_rules.deinit(alloc);
        target.permission_rules = incoming.permission_rules;
        incoming.permission_rules = .{};
        target.has_permission_rules = true;
        incoming.has_permission_rules = false;
    }
}

fn parsePermissionConfig(alloc: Allocator, value: std.json.Value) !types.PermissionRuleSet {
    var rules: std.ArrayList(types.PermissionRule) = .empty;
    errdefer {
        for (rules.items) |rule| {
            mem_utils.free(alloc, rule.permission);
            mem_utils.free(alloc, rule.pattern);
        }
        rules.deinit(alloc);
    }

    switch (value) {
        .string => |action| {
            try rules.append(alloc, try parsePermissionRuleFromParts(alloc, "*", "*", parsePermissionAction(action) orelse return error.InvalidPermissionAction));
        },
        .object => |permission_map| {
            var it = permission_map.iterator();
            while (it.next()) |entry| {
                const permission = std.mem.trim(u8, entry.key_ptr.*, " \t\r\n");
                if (permission.len == 0) return error.InvalidPermissionRuleTool;

                switch (entry.value_ptr.*) {
                    .string => |action| {
                        try rules.append(alloc, try parsePermissionRuleFromParts(alloc, permission, "*", parsePermissionAction(action) orelse return error.InvalidPermissionAction));
                    },
                    .object => |pattern_map| {
                        var pattern_it = pattern_map.iterator();
                        while (pattern_it.next()) |pattern_entry| {
                            if (pattern_entry.value_ptr.* != .string) return error.InvalidPermissionAction;
                            const pattern = std.mem.trim(u8, pattern_entry.key_ptr.*, " \t\r\n");
                            try rules.append(alloc, try parsePermissionRuleFromParts(alloc, permission, pattern, parsePermissionAction(pattern_entry.value_ptr.*.string) orelse return error.InvalidPermissionAction));
                        }
                    },
                    else => return error.InvalidPermissionRulesType,
                }
            }
        },
        else => return error.InvalidPermissionRulesType,
    }

    return .{ .rules = try rules.toOwnedSlice(alloc) };
}

fn parsePermissionRuleFromParts(alloc: Allocator, permission: []const u8, pattern: []const u8, action: types.PermissionAction) !types.PermissionRule {
    const owned_permission = try mem_utils.dupe(alloc, permission);
    errdefer mem_utils.free(alloc, owned_permission);

    return .{
        .permission = owned_permission,
        .pattern = try mem_utils.dupe(alloc, pattern),
        .action = action,
    };
}

fn writeRepeatedByteAbsolute(path: []const u8, byte: u8, count: usize) !void {
    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{ .truncate = true });
    defer file.close(io_mod.getIo());

    var chunk: [1024]u8 = undefined;
    @memset(&chunk, byte);

    var remaining = count;
    while (remaining > 0) {
        const n = @min(remaining, chunk.len);
        try file.writeStreamingAll(io_mod.getIo(), chunk[0..n]);
        remaining -= n;
    }
}

const test_env = @import("../shared/test_env.zig");
const stableEmptyTestEnviron = test_env.stableEmptyTestEnviron;

// Environment-only fixture: mutating tests own their test-scoped durable-sync guards.
const TestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: ?[]const u8) !*TestHome {
        _ = try stableEmptyTestEnviron();

        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);

        self.* = .{
            .alloc = alloc,
            .map = std.process.Environ.Map.init(alloc),
        };
        errdefer self.map.deinit();

        if (home) |value| {
            try self.map.put("HOME", value);
        }

        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestHome) void {
        test_env.restoreTestEnviron();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

fn expectIgnoredProjectKey(diagnostics: []const ConfigDiagnostic, key: []const u8) !void {
    for (diagnostics) |diagnostic| {
        if (diagnostic.layer != .project or
            diagnostic.cause != .ignored_project_user_only_setting or
            diagnostic.setting_key == null)
        {
            continue;
        }
        if (std.mem.eql(u8, diagnostic.setting_key.?, key)) return;
    }
    return error.TestExpectedEqual;
}

fn readSettingsBytesForTest(alloc: Allocator, home: []const u8) ![]u8 {
    const path = try profile_paths.settingsPath(alloc, home);
    defer mem_utils.free(alloc, path);

    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, max_settings_bytes);
}

fn expectOneTrailingNewline(bytes: []const u8) !void {
    try std.testing.expect(bytes.len > 0);
    try std.testing.expectEqual(@as(u8, '\n'), bytes[bytes.len - 1]);
    if (bytes.len > 1) {
        try std.testing.expect(bytes[bytes.len - 2] != '\n');
    }
}

fn workspaceOverrideObject(root: *std.json.Value, workspace_root: []const u8) !*std.json.ObjectMap {
    if (root.* != .object) return error.InvalidSettingsShape;
    const workspaces = root.object.getPtr("workspaces") orelse return error.TestExpectedEqual;
    if (workspaces.* != .object) return error.TestExpectedEqual;
    const workspace = workspaces.object.getPtr(workspace_root) orelse return error.TestExpectedEqual;
    if (workspace.* != .object) return error.TestExpectedEqual;
    return &workspace.object;
}

test "merged settings rejects symlinked durable root reload path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "outside");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(
        tmp.dir,
        "outside/settings.json",
        "{\"permission_mode\":\"auto\",\"permission\":{\"bash\":\"allow\"}}\n",
    );
    tmp.dir.symLink(io_mod.getIo(), "../outside", "home/.reirin", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
        else => return err,
    };

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    try std.testing.expectError(
        error.DurablePathUnsafe,
        loadMergedSettingsFromHome(std.testing.allocator, home_root, workspace_root),
    );
}

test "merged settings rejects writable user policy files" {
    if (@import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX policy permissions are unavailable on Windows");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"permission_mode\":\"auto\",\"permission\":{\"bash\":\"allow\"}}\n",
    );
    var root_dir = try tmp.dir.openDir(io_mod.getIo(), "home/.reirin", .{});
    defer root_dir.close(io_mod.getIo());
    var file = try root_dir.openFile(io_mod.getIo(), "settings.json", .{ .mode = .read_write });
    file.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o666)) catch |err| {
        file.close(io_mod.getIo());
        return err;
    };
    file.close(io_mod.getIo());

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    try std.testing.expectError(
        error.PrivateStatePermissionsUnsupported,
        loadMergedSettingsFromHome(std.testing.allocator, home_root, workspace_root),
    );
}

test "discoverPathsFromHome trims trailing workspace slashes" {
    var paths = try discoverPathsFromHome(std.testing.allocator, "/home/me", "/tmp/workspace///");
    defer paths.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("/tmp/workspace", paths.workspace_root);
    try std.testing.expectEqualStrings("/tmp/workspace/.reirin.json", paths.workspace_settings);
}

test "discoverPathsFromHome rejects empty workspace root" {
    try std.testing.expectError(error.InvalidWorkspaceRoot, discoverPathsFromHome(std.testing.allocator, "/home/me", ""));
}

test "ensureStateLayout creates only home-backed state directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var paths = try discoverPathsFromHome(std.testing.allocator, home_root, workspace_root);
    defer paths.deinit(std.testing.allocator);

    try ensureStateLayout(paths);

    const home_reirin_real = try io_mod.realpathAlloc(std.testing.allocator, paths.home_reirin_dir.?);
    defer std.testing.allocator.free(home_reirin_real);
    const sessions_real = try io_mod.realpathAlloc(std.testing.allocator, paths.sessions_dir.?);
    defer std.testing.allocator.free(sessions_real);
    try std.testing.expectEqualStrings(paths.home_reirin_dir.?, home_reirin_real);
    try std.testing.expectEqualStrings(paths.sessions_dir.?, sessions_real);

    try std.testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(io_mod.getIo(), paths.workspace_settings, .{}));
}

test "loadMergedSettings merges project defaults before profile layers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"providers\":{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{{\"type\":\"none\"}}}}}},\"model\":\"local/user-model\",\"permission_mode\":\"ask\",\"max_agent_steps\":8,\"workspaces\":{{\"{s}\":{{\"model\":\"local/override-model\",\"permission_mode\":\"auto\"}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);

    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", user_settings);
    try writeFixtureFile(tmp.dir, "workspace/.reirin.json", "{\"model\":\"workspace-model\",\"max_agent_steps\":16}");

    var settings = try loadMergedSettingsFromHome(std.testing.allocator, home_root, workspace_root);
    defer settings.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("override-model", settings.models.get(test_local_provider).?);
    try std.testing.expectEqual(types.PermissionMode.auto, settings.permission_mode.?);
    try std.testing.expectEqual(@as(usize, 8), settings.max_agent_steps.?);
}

test "settings loads ignore unknown keys in every layer without diagnostics" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const home = try TestHome.install(alloc, home_root);
    defer home.deinit();
    const keys = [_][]const u8{
        "future_setting",   "decision\\u005fledger", "explainer",              "architecture" ++ "_tracking",
        "navigator_model",  "scheduler_model",       "scheduler_engine",       "provider_order",
        "provider_strict",  "codex_model",           "grok_model",             "credential_source",
        "input_appearance", "maxxing_mode",          "web_fetch_worker_model", "decisions",
        "intent_check",     "navigator",             "supervision",
    };
    const expected: Settings = .{ .max_agent_steps = 23, .session_search = true, .context = false };
    for ([_][]const u8{ "null", "true", "false", "7", "7.5", "\"bad\\nmodel\"", "[]", "{\"nested\":false}" }) |value| {
        var fields: std.Io.Writer.Allocating = .init(alloc);
        defer fields.deinit();
        for (keys) |key| try fields.writer.print("\"{s}\":{s},", .{ key, value });
        const user_settings = try std.fmt.allocPrint(alloc, "{{{s}\"max_agent_steps\":17,\"session_search\":true,\"workspaces\":{{\"{s}\":{{{s}\"max_agent_steps\":23}}}}}}", .{ fields.written(), workspace_root, fields.written() });
        defer alloc.free(user_settings);
        const project_settings = try std.fmt.allocPrint(alloc, "{{{s}\"max_agent_steps\":9,\"context\":false}}", .{fields.written()});
        defer alloc.free(project_settings);
        try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", user_settings);
        try writeFixtureFile(tmp.dir, "workspace/.reirin.json", project_settings);
        var ordinary = try loadMergedSettingsFromHome(alloc, home_root, workspace_root);
        defer ordinary.deinit(alloc);
        var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
        defer detailed.deinit(alloc);
        try std.testing.expectEqualDeep(expected, ordinary);
        try std.testing.expectEqualDeep(expected, detailed.settings);
        try std.testing.expectEqual(@as(usize, 0), detailed.diagnostics.len);
        for ([_]struct { path: []const u8, bytes: []const u8 }{
            .{ .path = "home/.reirin/settings.json", .bytes = user_settings },
            .{ .path = "workspace/.reirin.json", .bytes = project_settings },
        }) |fixture| {
            var file = try tmp.dir.openFile(std.testing.io, fixture.path, .{});
            defer file.close(std.testing.io);
            const bytes = try io_mod.readFileToEnd(alloc, &file, max_settings_bytes);
            defer alloc.free(bytes);
            try std.testing.expectEqualStrings(fixture.bytes, bytes);
        }
    }
}

test "context limits resolve command line over workspace and global profile values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"context_limits\":{{\"skill_chunk_bytes\":111,\"mcp_description_bytes\":\"off\"}},\"workspaces\":{{\"{s}\":{{\"context_limits\":{{\"skill_chunk_bytes\":222}}}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", user_settings);

    var settings = try loadMergedSettingsFromHome(std.testing.allocator, home_root, workspace_root);
    defer settings.deinit(std.testing.allocator);
    const cli = [_]context_limits.Override{try context_limits.parseOverride("skill_chunk_bytes=333")};
    const resolved = resolveContextLimits(&settings, &cli);

    try std.testing.expectEqual(@as(usize, 333), resolved.skill_chunk_bytes.effectiveBytes());
    try std.testing.expectEqual(context_limits.Source.command_line, resolved.skill_chunk_bytes.source);
    try std.testing.expectEqual(context_limits.emergency_ceiling_bytes, resolved.mcp_description_bytes.effectiveBytes());
    try std.testing.expectEqual(context_limits.Source.user_global, resolved.mcp_description_bytes.source);
    try std.testing.expectEqual(
        context_limits.Name.project_instruction_file_bytes.defaultBytes(),
        resolved.project_instruction_file_bytes.effectiveBytes(),
    );
}

test "invalid context limit settings produce a specific diagnostic" {
    try std.testing.expectError(
        error.UnknownContextLimit,
        parseSettingsJson(std.testing.allocator, "{\"context_limits\":{\"unknown_limit\":10}}"),
    );
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var result = try loadChoiceFixture(&tmp, "{\"context_limits\":{\"unknown_limit\":10},\"max_agent_steps\":17}", "{\"max_agent_steps\":9}");
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?usize, 9), result.settings.max_agent_steps);
    try std.testing.expectEqual(ConfigSource.project, result.sources.max_agent_steps);
    try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
    try std.testing.expectEqual(ConfigLayer.user, result.diagnostics[0].layer);
    try std.testing.expectEqual(ConfigDiagnosticCause.invalid_context_limits, result.diagnostics[0].cause);
}

const test_local_provider = model_provider.ProviderId.named("local");

test "top-level model selects its configured provider and fills its model preference" {
    const providers = "\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{\"type\":\"none\"}},\"remote\":{\"protocol\":\"openai-responses\",\"base_url\":\"https://example.test/v1\",\"auth\":{\"type\":\"bearer\"}}}";
    const remote = model_provider.ProviderId.named("remote");

    var selected = try parseSettingsJson(std.testing.allocator, "{" ++ providers ++ ",\"model\":\"local/vendor/model:tag\"}");
    defer selected.deinit(std.testing.allocator);
    try std.testing.expect(selected.provider.?.eql(test_local_provider));
    try std.testing.expectEqualStrings("vendor/model:tag", selected.models.get(test_local_provider).?);

    var explicit = try parseSettingsJson(
        std.testing.allocator,
        "{" ++ providers ++ ",\"provider\":\"remote\",\"model\":\"local/shorthand\",\"models\":{\"remote\":\"remote-model\"}}",
    );
    defer explicit.deinit(std.testing.allocator);
    try std.testing.expect(explicit.provider.?.eql(remote));
    try std.testing.expectEqualStrings("shorthand", explicit.models.get(test_local_provider).?);
    try std.testing.expectEqualStrings("remote-model", explicit.models.get(remote).?);

    var existing = try parseSettingsJson(
        std.testing.allocator,
        "{" ++ providers ++ ",\"model\":\"local/shorthand\",\"models\":{\"local\":\"explicit\"}}",
    );
    defer existing.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("explicit", existing.models.get(test_local_provider).?);

    try std.testing.expectError(error.InvalidModelValue, parseSettingsJson(std.testing.allocator, "{" ++ providers ++ ",\"model\":\"bare-model\"}"));
    try std.testing.expectError(error.UnknownModelProvider, parseSettingsJson(std.testing.allocator, "{" ++ providers ++ ",\"model\":\"missing/model\"}"));
    try std.testing.expectError(error.UnknownModelProvider, parseSettingsJson(std.testing.allocator, "{\"model\":\"local/model\"}"));
}

test "max_tool_result_bytes rejects non-positive caps" {
    try std.testing.expectError(error.InvalidMaxToolResultBytesValue, parseSettingsJson(std.testing.allocator, "{\"max_tool_result_bytes\":0}"));
}

test "profile boolean settings parse, merge by layer, and reject non-boolean values" {
    const alloc = std.testing.allocator;
    const Case = struct { key: []const u8, err: anyerror };
    inline for ([_]Case{
        .{ .key = "file_snapshots", .err = error.InvalidFileSnapshotsType },
        .{ .key = "update_check", .err = error.InvalidUpdateCheckType },
    }) |case| {
        var absent = try parseSettingsJson(alloc, "{}");
        defer absent.deinit(alloc);
        try std.testing.expect(@field(absent, case.key) == null);

        const on_json = "{\"" ++ case.key ++ "\":true}";
        const off_json = "{\"" ++ case.key ++ "\":false}";
        var base = try parseSettingsJson(alloc, on_json);
        defer base.deinit(alloc);
        try std.testing.expectEqual(@as(?bool, true), @field(base, case.key));
        try mergeSettings(&base, &absent, alloc);
        try std.testing.expectEqual(@as(?bool, true), @field(base, case.key));
        var override = try parseSettingsJson(alloc, off_json);
        defer override.deinit(alloc);
        try mergeSettings(&base, &override, alloc);
        try std.testing.expectEqual(@as(?bool, false), @field(base, case.key));

        inline for ([_][]const u8{ "null", "1", "\"on\"", "[]", "{}" }) |invalid| {
            const json = "{\"" ++ case.key ++ "\":" ++ invalid ++ "}";
            for ([_]SettingsLayer{ .profile, .profile_workspace }) |layer| {
                try std.testing.expectError(case.err, parseSettingsJsonForLayer(alloc, json, layer));
            }
            var project = try parseSettingsJsonForLayer(alloc, json, .project);
            defer project.deinit(alloc);
            try std.testing.expect(@field(project, case.key) == null);
        }
        try std.testing.expect(isProfileOnlySettingKey(case.key));
    }
}

test "profile workspace boolean overrides win over the global value and project values are ignored with provenance" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try writeFixtureFile(tmp.dir, "workspace/.reirin.json", "{\"update_check\":false,\"max_agent_steps\":9}");

    var defaults = try loadMergedSettingsDetailedFromHome(alloc, home, workspace);
    defer defaults.deinit(alloc);
    try std.testing.expect(defaults.settings.update_check == null);
    try std.testing.expectEqual(@as(?usize, 9), defaults.settings.max_agent_steps);
    try std.testing.expectEqual(ConfigSource.compiled_default, defaults.sources.update_check);
    try expectIgnoredProjectKey(defaults.diagnostics, "update_check");

    const profile = try std.fmt.allocPrint(alloc, "{{\"update_check\":false,\"workspaces\":{{\"{s}\":{{\"update_check\":true}}}}}}", .{workspace});
    defer alloc.free(profile);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", profile);
    var layered = try loadMergedSettingsDetailedFromHome(alloc, home, workspace);
    defer layered.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, true), layered.settings.update_check);
    try std.testing.expectEqual(ConfigSource.user_workspace, layered.sources.update_check);
}

test "animations parses level ids merges rejects invalid values and is profile-only" {
    const MotionLevel = motion_level.MotionLevel;
    var absent = try parseSettingsJson(std.testing.allocator, "{}");
    defer absent.deinit(std.testing.allocator);
    try std.testing.expect(absent.animations == null);

    const accepted = [_]struct { json: []const u8, level: MotionLevel }{
        .{ .json = "{\"animations\":\"off\"}", .level = .off },
        .{ .json = "{\"animations\":\"subtle\"}", .level = .subtle },
        .{ .json = "{\"animations\":\"full\"}", .level = .full },
    };
    for (accepted) |case| {
        var parsed = try parseSettingsJson(std.testing.allocator, case.json);
        defer parsed.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.level, parsed.animations.?);
    }

    for ([_][]const u8{
        "{\"animations\":\"fast\"}",
        "{\"animations\":1}",
        "{\"animations\":\"Full\"}",
        "{\"animations\":true}",
        "{\"animations\":false}",
        "{\"animations\":null}",
    }) |json| {
        try std.testing.expectError(error.InvalidAnimationsType, parseSettingsJson(std.testing.allocator, json));
    }

    var first = try parseSettingsJson(std.testing.allocator, "{\"animations\":\"full\"}");
    defer first.deinit(std.testing.allocator);
    var second = try parseSettingsJson(std.testing.allocator, "{\"animations\":\"subtle\"}");
    defer second.deinit(std.testing.allocator);
    try mergeSettings(&first, &second, std.testing.allocator);
    try std.testing.expectEqual(MotionLevel.subtle, first.animations.?);
    var unset = try parseSettingsJson(std.testing.allocator, "{}");
    defer unset.deinit(std.testing.allocator);
    try mergeSettings(&first, &unset, std.testing.allocator);
    try std.testing.expectEqual(MotionLevel.subtle, first.animations.?);

    try std.testing.expect(isProfileOnlySettingKey("animations"));
}

test "tsp parses ids and booleans merges rejects invalid values and is profile-only" {
    var absent = try parseSettingsJson(std.testing.allocator, "{}");
    defer absent.deinit(std.testing.allocator);
    try std.testing.expect(absent.tsp == null);

    const accepted = [_]struct { json: []const u8, mode: TspSetting }{
        .{ .json = "{\"tsp\":\"off\"}", .mode = .off },
        .{ .json = "{\"tsp\":\"on\"}", .mode = .on },
        .{ .json = "{\"tsp\":\"auto\"}", .mode = .auto },
        .{ .json = "{\"tsp\":false}", .mode = .off },
        .{ .json = "{\"tsp\":true}", .mode = .on },
    };
    for (accepted) |case| {
        var parsed = try parseSettingsJson(std.testing.allocator, case.json);
        defer parsed.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.mode, parsed.tsp.?);
    }

    for ([_][]const u8{
        "{\"tsp\":\"maybe\"}",
        "{\"tsp\":\"On\"}",
        "{\"tsp\":1}",
        "{\"tsp\":null}",
    }) |json| {
        try std.testing.expectError(error.InvalidTspType, parseSettingsJson(std.testing.allocator, json));
    }

    var first = try parseSettingsJson(std.testing.allocator, "{\"tsp\":\"on\"}");
    defer first.deinit(std.testing.allocator);
    var second = try parseSettingsJson(std.testing.allocator, "{\"tsp\":false}");
    defer second.deinit(std.testing.allocator);
    try mergeSettings(&first, &second, std.testing.allocator);
    try std.testing.expectEqual(TspSetting.off, first.tsp.?);
    try mergeSettings(&first, &absent, std.testing.allocator);
    try std.testing.expectEqual(TspSetting.off, first.tsp.?);

    try std.testing.expect(isProfileOnlySettingKey("tsp"));
}

test "review_engine parses, merges, and is profile-only" {
    const alloc = std.testing.allocator;
    var base = try parseSettingsJson(alloc, "{\"review_engine\":\"cloud\"}");
    defer base.deinit(alloc);
    try std.testing.expectEqual(review_engine.Engine.cloud, base.review_engine.?);
    var over = try parseSettingsJson(alloc, "{\"review_engine\":\" model \"}");
    defer over.deinit(alloc);
    try mergeSettings(&base, &over, alloc);
    try std.testing.expectEqual(review_engine.Engine.model, base.review_engine.?);

    var unknown = try parseSettingsJson(alloc, "{\"review_engine\":\"unsupported\"}");
    defer unknown.deinit(alloc);
    try std.testing.expect(unknown.review_engine == null);
    try std.testing.expectError(error.InvalidReviewEngineType, parseSettingsJson(alloc, "{\"review_engine\":true}"));

    var project = try parseSettingsJsonForLayer(alloc, "{\"review_engine\":\"cloud\"}", .project);
    defer project.deinit(alloc);
    try std.testing.expect(project.review_engine == null);
    try std.testing.expect(isProfileOnlySettingKey("review_engine"));
}

test "prompt correction profile workspace overrides win and malformed project values are ignored" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    for ([_][]const u8{ "null", "7", "[]", "{}", "\"bad\\nmodel\"" }) |malformed| {
        const project = try std.fmt.allocPrint(alloc, "{{\"prompt_correction\":{s},\"max_agent_steps\":9}}", .{malformed});
        defer alloc.free(project);
        try writeFixtureFile(tmp.dir, "workspace/.reirin.json", project);
        var defaults = try loadMergedSettingsDetailedFromHome(alloc, home, workspace);
        defer defaults.deinit(alloc);
        try std.testing.expect(defaults.settings.prompt_correction == null);
        try std.testing.expectEqual(@as(?usize, 9), defaults.settings.max_agent_steps);
        try std.testing.expectEqual(@as(usize, 1), defaults.diagnostics.len);
    }
    const profile = try std.fmt.allocPrint(alloc, "{{\"prompt_correction\":true,\"workspaces\":{{\"{s}\":{{\"prompt_correction\":false}}}}}}", .{workspace});
    defer alloc.free(profile);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", profile);
    var settings = try loadMergedSettingsFromHome(alloc, home, workspace);
    defer settings.deinit(alloc);
    try std.testing.expect(!settings.prompt_correction.?);
}

test "speculation setting excludes project values and honors profile workspace precedence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try writeFixtureFile(tmp.dir, "workspace/.reirin.json", "{\"speculation\":\"ignored before validation\",\"max_agent_steps\":9}");
    var defaults = try loadMergedSettingsDetailedFromHome(alloc, home, workspace);
    defer defaults.deinit(alloc);
    try std.testing.expect(defaults.settings.speculation == null);
    try std.testing.expectEqual(@as(?usize, 9), defaults.settings.max_agent_steps);
    try expectIgnoredProjectKey(defaults.diagnostics, "speculation");
    const profile = try std.fmt.allocPrint(alloc, "{{\"speculation\":true,\"workspaces\":{{\"{s}\":{{\"speculation\":false}}}}}}", .{workspace});
    defer alloc.free(profile);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", profile);
    var settings = try loadMergedSettingsFromHome(alloc, home, workspace);
    defer settings.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, false), settings.speculation);
    try std.testing.expectError(error.InvalidSpeculationType, parseSettingsJson(alloc, "{\"speculation\":\"off\"}"));
}

test "review model user preference writes removes validates and preserves unrelated settings" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".reirin");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const home = try TestHome.install(alloc, root);
    defer home.deinit();
    try writeFixtureFile(tmp.dir, ".reirin/settings.json", "{\"custom\":42,\"workspaces\":{\"/repo\":{\"custom\":true}}}");

    const saved = try setUserPreferences(alloc, .{ .review_model = @as(?[]const u8, "router/vendor/reviewer") });
    try std.testing.expect(saved == .committed);
    const before = try readSettingsBytesForTest(alloc, root);
    defer alloc.free(before);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, before, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("router/vendor/reviewer", parsed.value.object.get("review_model").?.string);
    try std.testing.expectEqual(@as(i64, 42), parsed.value.object.get("custom").?.integer);
    try std.testing.expect(parsed.value.object.get("workspaces").?.object.get("/repo").?.object.get("custom").?.bool);
    for ([_][]const u8{ "", " padded", "bad\x01model", "m" ** (settings_store.max_model_bytes + 1) }) |invalid| {
        try std.testing.expectError(error.InvalidDurableField, setUserPreferences(alloc, .{ .review_model = @as(?[]const u8, invalid) }));
    }
    const unchanged = try readSettingsBytesForTest(alloc, root);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings(before, unchanged);

    const removed = try setUserPreferences(alloc, .{ .review_model = @as(?[]const u8, null) });
    try std.testing.expect(removed == .committed);
    const after = try readSettingsBytesForTest(alloc, root);
    defer alloc.free(after);
    var cleared = try std.json.parseFromSlice(std.json.Value, alloc, after, .{});
    defer cleared.deinit();
    try std.testing.expect(!cleared.value.object.contains("review_model"));
    try std.testing.expectEqual(@as(i64, 42), cleared.value.object.get("custom").?.integer);
    const no_change = try setUserPreferences(alloc, .{ .review_model = @as(?[]const u8, null) });
    try std.testing.expect(no_change == .unchanged);
}

test "code_llm_model parses owned optional model strings and rejects invalid values" {
    const alloc = std.testing.allocator;
    var defaults = try parseSettingsJson(alloc, "{}");
    defer defaults.deinit(alloc);
    try std.testing.expect(defaults.code_llm_model == null);
    try std.testing.expect(!defaults.code_llm_model_set);
    for ([_][]const u8{ "plain-model", "route/vendor/model" }) |model| {
        const json = try std.fmt.allocPrint(alloc, "{{\"code_llm_model\":\"  {s}  \"}}", .{model});
        defer alloc.free(json);
        var settings = try parseSettingsJson(alloc, json);
        defer settings.deinit(alloc);
        try std.testing.expectEqualStrings(model, settings.code_llm_model.?);
        try std.testing.expect(settings.code_llm_model_set);
        try std.testing.expect(settings.tool_call_mode == null);
        try std.testing.expect(settings.provider == null);
    }
    var empty = try parseSettingsJson(alloc, "{\"code_llm_model\":\" \\t\"}");
    defer empty.deinit(alloc);
    try std.testing.expect(empty.code_llm_model == null);
    try std.testing.expect(!empty.code_llm_model_set);
    try std.testing.expectError(error.InvalidCodeLlmModelType, parseSettingsJson(alloc, "{\"code_llm_model\":false}"));
    try std.testing.expectError(error.InvalidCodeLlmModelValue, parseSettingsJson(alloc, "{\"code_llm_model\":\"bad\\u0001model\"}"));
}

test "code_llm_model precedence tracks workspace and global values, explicit null, and project exclusion" {
    const Case = struct {
        profile: []const u8 = "{}",
        expected: ?[]const u8 = null,
        source: ConfigSource = .compiled_default,
    };
    for ([_]Case{
        .{},
        .{ .profile = "{\"code_llm_model\":\"plain-model\"}", .expected = "plain-model", .source = .user_global },
        .{ .profile = "{\"code_llm_model\":null}", .source = .user_global },
        .{ .profile = "{\"code_llm_model\":\"global/model\",\"workspaces\":{\"WORKSPACE\":{\"code_llm_model\":\"route/workspace-model\"}}}", .expected = "route/workspace-model", .source = .user_workspace },
        .{ .profile = "{\"code_llm_model\":\"global/model\",\"workspaces\":{\"WORKSPACE\":{\"code_llm_model\":null}}}", .source = .user_workspace },
        .{ .profile = "{\"code_llm_model\":\"global/model\",\"workspaces\":{\"WORKSPACE\":{\"code_llm_model\":\"  \"}}}", .expected = "global/model", .source = .user_global },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var result = try loadChoiceFixture(&tmp, case.profile, "{\"code_llm_model\":{\"malformed\":true},\"max_agent_steps\":17}");
        defer result.deinit(std.testing.allocator);
        if (case.expected) |model| {
            try std.testing.expectEqualStrings(model, result.settings.code_llm_model.?);
        } else try std.testing.expect(result.settings.code_llm_model == null);
        try std.testing.expectEqual(case.source, result.sources.code_llm_model);
        try std.testing.expectEqual(@as(?usize, 17), result.settings.max_agent_steps);
        try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
        try expectIgnoredProjectKey(result.diagnostics, "code_llm_model");
    }
}

test "code_llm_model reader skips main provider binding while ordinary loads use saved settings" {
    const alloc = std.testing.allocator;
    const home = try TestHome.install(alloc, null);
    defer home.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".reirin");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try home.map.put("HOME", root);
    try writeFixtureFile(tmp.dir, ".reirin/settings.json", "{\"provider\":\"missing\",\"code_llm_model\":\"saved-model\"}");
    const saved = (try loadCodeLlmModel(alloc, root)).?;
    defer alloc.free(saved);
    try std.testing.expectEqualStrings("saved-model", saved);
    try std.testing.expectError(error.UnknownConfiguredProvider, loadMergedSettings(alloc, root));
    try writeFixtureFile(tmp.dir, ".reirin/settings.json", "{\"code_llm_model\":\"saved-model\"}");
    var ordinary = try loadMergedSettings(alloc, root);
    defer ordinary.deinit(alloc);
    try std.testing.expectEqualStrings("saved-model", ordinary.code_llm_model.?);
    const profile = try std.fmt.allocPrint(alloc, "{{\"code_llm_model\":\"global/model\",\"workspaces\":{{\"{s}\":{{\"code_llm_model\":null}}}}}}", .{root});
    defer alloc.free(profile);
    try writeFixtureFile(tmp.dir, ".reirin/settings.json", profile);
    try std.testing.expect(try loadCodeLlmModel(alloc, root) == null);
    var cleared = try loadMergedSettings(alloc, root);
    defer cleared.deinit(alloc);
    try std.testing.expect(cleared.code_llm_model == null);
}

test "presentation language reader survives a removed selected provider" {
    const alloc = std.testing.allocator;
    const home = try TestHome.install(alloc, null);
    defer home.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".reirin");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    try home.map.put("HOME", root);
    try writeFixtureFile(tmp.dir, ".reirin/settings.json", "{\"provider\":\"missing\",\"language\":\"ja\"}");
    try std.testing.expectEqual(@as(?i18n.Language, .ja), try loadPresentationLanguage(alloc, root));
    try std.testing.expectError(error.UnknownConfiguredProvider, loadMergedSettings(alloc, root));
}

test "code_llm_model preferences preserve workspace overrides and validate set and reset" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), ".reirin");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const home = try TestHome.install(alloc, root);
    defer home.deinit();
    try writeFixtureFile(tmp.dir, ".reirin/settings.json", "{\"custom\":42,\"tool_call_mode\":\"native\",\"workspaces\":{\"/workspace\":{\"code_llm_model\":\"workspace/model\"}}}");
    const saved = try setUserPreferences(alloc, .{ .code_llm_model = @as(?[]const u8, "route/chosen-model") });
    try std.testing.expect(saved == .committed);
    const bytes = try readSettingsBytesForTest(alloc, root);
    defer alloc.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("route/chosen-model", parsed.value.object.get("code_llm_model").?.string);
    try std.testing.expectEqualStrings("workspace/model", parsed.value.object.get("workspaces").?.object.get("/workspace").?.object.get("code_llm_model").?.string);
    try std.testing.expectEqualStrings("native", parsed.value.object.get("tool_call_mode").?.string);
    try std.testing.expectEqual(@as(i64, 42), parsed.value.object.get("custom").?.integer);
    for ([_][]const u8{ "", " padded", "bad\x01model", "m" ** (settings_store.max_model_bytes + 1) }) |invalid| {
        try std.testing.expectError(error.InvalidDurableField, setUserPreferences(alloc, .{ .code_llm_model = @as(?[]const u8, invalid) }));
    }
    _ = try setUserPreferences(alloc, .{ .code_llm_model = @as(?[]const u8, null) });
    const reset_bytes = try readSettingsBytesForTest(alloc, root);
    defer alloc.free(reset_bytes);
    var reset = try std.json.parseFromSlice(std.json.Value, alloc, reset_bytes, .{});
    defer reset.deinit();
    try std.testing.expect(!reset.value.object.contains("code_llm_model"));
    try std.testing.expectEqualStrings("workspace/model", reset.value.object.get("workspaces").?.object.get("/workspace").?.object.get("code_llm_model").?.string);
}

fn loadChoiceFixture(
    tmp: *std.testing.TmpDir,
    user_settings: []const u8,
    project_settings: ?[]const u8,
) !DetailedSettings {
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    const user_bytes = try std.mem.replaceOwned(u8, std.testing.allocator, user_settings, "WORKSPACE", workspace_root);
    defer std.testing.allocator.free(user_bytes);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", user_bytes);
    if (project_settings) |bytes| try writeFixtureFile(tmp.dir, "workspace/.reirin.json", bytes);
    return loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
}

test "explicit session home loads preserve process consent and ignore the ambient home" {
    const alloc = std.testing.allocator;
    const previous_consent = telemetry.settings();
    defer telemetry.configure(previous_consent);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const profile = try std.fmt.allocPrint(alloc,
        \\{{"providers":{{"local":{{"protocol":"openai-chat-completions","base_url":"http://localhost:11434/v1","auth":{{"type":"none"}}}},"router":{{"protocol":"openai-chat-completions","base_url":"https://openrouter.ai/api/v1","auth":{{"type":"none"}}}}}},"provider":"local","models":{{"local":"saved-local","router":"saved-router"}},"review_model":"saved-review","max_agent_steps":17,"file_snapshots":true,"computer_use":true,"session_search":true,"telemetry":{{"enabled":false,"content":true}},"workspaces":{{"{s}":{{"max_agent_steps":23,"context":true}}}}}}
    , .{workspace});
    defer alloc.free(profile);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", profile);
    try writeFixtureFile(tmp.dir, "workspace/.reirin.json", "{\"max_agent_steps\":9,\"context\":false}");
    const process = try TestHome.install(alloc, null);
    defer process.deinit();
    try process.map.put("HOME", "/not-the-session-home");
    telemetry.configure(.{ .enabled = true });

    var detailed = try loadMergedSettingsDetailedFromHome(alloc, home, workspace);
    defer detailed.deinit(alloc);
    try std.testing.expectEqualStrings("local", detailed.settings.provider.?.label());
    try std.testing.expectEqualStrings("saved-review", detailed.settings.review_model.?);
    try std.testing.expect(detailed.settings.code_llm_model == null);
    try std.testing.expectEqual(@as(?usize, 23), detailed.settings.max_agent_steps);
    try std.testing.expectEqual(ConfigSource.user_workspace, detailed.sources.max_agent_steps);
    inline for (.{ "file_snapshots", "computer_use", "session_search" }) |key| {
        try std.testing.expectEqual(@as(?bool, true), @field(detailed.settings, key));
        try std.testing.expectEqual(ConfigSource.user_global, @field(detailed.sources, key));
    }
    inline for (choice_settings) |choice| try std.testing.expect(@field(detailed.settings, choice.key) == null);
    try std.testing.expectEqual(@as(usize, 0), detailed.diagnostics.len);
    try std.testing.expectEqual(TelemetrySettings{ .enabled = false, .content = true }, detailed.settings.telemetry);
    try std.testing.expect(telemetry.settings().enabled);
    try std.testing.expect(!telemetry.settings().content);
    try std.testing.expectEqualStrings("/not-the-session-home", io_mod.environMap().?.get("HOME").?);

    var without_home = try loadMergedSettingsDetailedFromHome(alloc, null, workspace);
    defer without_home.deinit(alloc);
    try std.testing.expectEqual(@as(?usize, 9), without_home.settings.max_agent_steps);
    try std.testing.expectEqual(ConfigSource.project, without_home.sources.max_agent_steps);
    try std.testing.expect(!without_home.prompt_history_store_allowed);
}

test "config precedence resolves workspace over global profile, project, and built-in defaults" {
    const project = "{\"max_agent_steps\":0,\"max_tool_result_bytes\":1024,\"context\":false}";
    const global = "{\"max_agent_steps\":17,\"max_tool_result_bytes\":2048,\"context\":true}";
    const workspace = "{\"max_agent_steps\":17,\"max_tool_result_bytes\":2048,\"context\":true,\"workspaces\":{\"WORKSPACE\":{\"max_agent_steps\":23,\"max_tool_result_bytes\":4096,\"context\":false}}}";
    const Case = struct {
        profile: []const u8 = "{}",
        project: ?[]const u8 = null,
        expected: project_settings_mod.Values = .{},
        raw: project_settings_mod.Values = .{},
        sources: ConfigSources = .{},
    };
    const raw: project_settings_mod.Values = .{ .max_agent_steps = 0, .max_tool_result_bytes = 1024, .context = false };
    const cases = [_]Case{
        .{},
        .{
            .project = project,
            .expected = raw,
            .raw = raw,
            .sources = .{ .max_agent_steps = .project, .max_tool_result_bytes = .project, .context = .project },
        },
        .{
            .profile = global,
            .project = project,
            .expected = .{ .max_agent_steps = 17, .max_tool_result_bytes = 2048, .context = true },
            .raw = raw,
            .sources = .{ .max_agent_steps = .user_global, .max_tool_result_bytes = .user_global, .context = .user_global },
        },
        .{
            .profile = workspace,
            .project = project,
            .expected = .{ .max_agent_steps = 23, .max_tool_result_bytes = 4096, .context = false },
            .raw = raw,
            .sources = .{ .max_agent_steps = .user_workspace, .max_tool_result_bytes = .user_workspace, .context = .user_workspace },
        },
        .{
            .profile = "{\"max_agent_steps\":17,\"workspaces\":{\"WORKSPACE\":{\"max_tool_result_bytes\":4096},\"/other\":{\"max_agent_steps\":99,\"context\":true}}}",
            .project = project,
            .expected = .{ .max_agent_steps = 17, .max_tool_result_bytes = 4096, .context = false },
            .raw = raw,
            .sources = .{ .max_agent_steps = .user_global, .max_tool_result_bytes = .user_workspace, .context = .project },
        },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var result = try loadChoiceFixture(&tmp, case.profile, case.project);
        defer result.deinit(std.testing.allocator);
        inline for (.{ "max_agent_steps", "max_tool_result_bytes", "context" }) |key| {
            try std.testing.expectEqual(@field(case.expected, key), @field(result.settings, key));
            try std.testing.expectEqual(@field(case.raw, key), @field(result.project_settings, key));
            try std.testing.expectEqual(@field(case.sources, key), @field(result.sources, key));
        }
        try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
        const expected_steps = case.expected.max_agent_steps orelse agent_steps.default_max_agent_steps;
        try std.testing.expectEqual(expected_steps, agent_steps.resolveMaxAgentSteps(result.settings.max_agent_steps, agent_steps.default_max_agent_steps));
        try std.testing.expectEqual(
            case.expected.max_tool_result_bytes orelse tool_result_limits.default_max_tool_result_bytes,
            tool_result_limits.resolveMaxToolResultBytes(result.settings.max_tool_result_bytes, tool_result_limits.default_max_tool_result_bytes),
        );
        try std.testing.expectEqual(case.expected.context orelse true, result.settings.context orelse true);

        const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
        defer std.testing.allocator.free(home_root);
        const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
        defer std.testing.allocator.free(workspace_root);
        const home = try TestHome.install(std.testing.allocator, home_root);
        defer home.deinit();
        var ordinary = try loadMergedSettingsFromHome(std.testing.allocator, home_root, workspace_root);
        defer ordinary.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected.max_agent_steps, ordinary.max_agent_steps);
        try std.testing.expectEqual(case.expected.max_tool_result_bytes, ordinary.max_tool_result_bytes);
        try std.testing.expectEqual(case.expected.context, ordinary.context);
    }
}

test "project settings malformed project layer leaves raw defaults absent without clobbering profile" {
    for ([_][]const u8{
        "{broken",
        "[]",
        "{\"max_agent_steps\":-1,\"context\":false}",
        "{\"max_agent_steps\":0,\"max_tool_result_bytes\":1}",
        "{\"max_agent_steps\":0,\"context\":\"false\"}",
    }) |project| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var result = try loadChoiceFixture(&tmp, "{\"max_agent_steps\":17,\"max_tool_result_bytes\":2048,\"context\":true}", project);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(?usize, 17), result.settings.max_agent_steps);
        try std.testing.expectEqual(@as(?usize, 2048), result.settings.max_tool_result_bytes);
        try std.testing.expectEqual(@as(?bool, true), result.settings.context);
        inline for (.{ "max_agent_steps", "max_tool_result_bytes", "context" }) |key| {
            try std.testing.expect(@field(result.project_settings, key) == null);
            try std.testing.expectEqual(ConfigSource.user_global, @field(result.sources, key));
        }
        try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
        try std.testing.expectEqual(ConfigLayer.project, result.diagnostics[0].layer);
    }
}

fn expectChoiceDiagnostic(diagnostics: []const ConfigDiagnostic, key: []const u8) !void {
    for (diagnostics) |diagnostic| {
        if (diagnostic.cause == .invalid_setting_choice and std.mem.eql(u8, diagnostic.setting_key.?, key)) return;
    }
    return error.MissingChoiceDiagnostic;
}

test "profile choice settings resolve defaults, workspace precedence, and invalid values" {
    const alloc = std.testing.allocator;
    inline for (.{
        .{ "language", i18n.Language },
        .{ "tool_call_mode", tool_call_mode.Mode },
        .{ "code_language", code_language.Language },
        .{ "computer_native_tools", computer_native_tools.ComputerNativeTools },
    }) |entry| {
        const key = entry[0];
        const values = comptime std.enums.values(entry[1]);
        const global = values[0];
        const workspace = values[values.len - 1];
        const choices = choice_enum.Choice(entry[1]).choices;

        const Case = struct {
            profile: []const u8,
            expected: ?entry[1],
            source: ConfigSource,
            diagnostic: ?[]const u8 = null,
        };
        const q = "\"";
        const global_json = "{\"" ++ key ++ "\":" ++ q ++ @tagName(global) ++ q ++ "}";
        const layered_json = "{\"" ++ key ++ "\":" ++ q ++ @tagName(global) ++ q ++ ",\"workspaces\":{\"WORKSPACE\":{\"" ++ key ++ "\":" ++ q ++ @tagName(workspace) ++ q ++ "}}}";
        const cases = [_]Case{
            .{ .profile = "{}", .expected = null, .source = .compiled_default },
            .{ .profile = global_json, .expected = global, .source = .user_global },
            .{ .profile = layered_json, .expected = workspace, .source = .user_workspace },
            .{ .profile = "{\"" ++ key ++ "\":\"BOGUS\"}", .expected = null, .source = .compiled_default, .diagnostic = key },
            .{ .profile = "{\"" ++ key ++ "\":false}", .expected = null, .source = .compiled_default, .diagnostic = key },
            .{ .profile = "{\"" ++ key ++ "\":" ++ q ++ @tagName(global) ++ q ++ ",\"workspaces\":{\"WORKSPACE\":{\"" ++ key ++ "\":7}}}", .expected = global, .source = .user_global, .diagnostic = key },
        };
        for (cases) |case| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var result = try loadChoiceFixture(&tmp, case.profile, null);
            defer result.deinit(alloc);
            try std.testing.expectEqual(case.expected, @field(result.settings, key));
            try std.testing.expectEqual(case.source, @field(result.sources, key));
            if (case.diagnostic) |diagnostic_key| {
                try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
                try expectChoiceDiagnostic(result.diagnostics, diagnostic_key);
                try std.testing.expectEqualStrings(choices, choicesForKey(diagnostic_key));
                var rendered: std.Io.Writer.Allocating = .init(alloc);
                defer rendered.deinit();
                try writeDiagnosticMetadata(&rendered.writer, result.diagnostics[0]);
                const expected = try std.fmt.allocPrint(alloc, "; key={s}; value ignored; valid values: {s}", .{ diagnostic_key, choices });
                defer alloc.free(expected);
                try std.testing.expectEqualStrings(expected, rendered.written());
            } else try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
        }

        // An invalid value keeps its siblings, and the project layer cannot supply it.
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const project = "{\"" ++ key ++ "\":" ++ q ++ @tagName(global) ++ q ++ "}";
        var sibling = try loadChoiceFixture(&tmp, "{\"" ++ key ++ "\":null,\"max_agent_steps\":17}", project);
        defer sibling.deinit(alloc);
        try std.testing.expect(@field(sibling.settings, key) == null);
        try std.testing.expectEqual(@as(usize, 17), sibling.settings.max_agent_steps.?);
        try std.testing.expectEqual(@as(usize, 2), sibling.diagnostics.len);
        try expectChoiceDiagnostic(sibling.diagnostics, key);
        try expectIgnoredProjectKey(sibling.diagnostics, key);
    }
}

test "computer use profile booleans preserve precedence and provenance" {
    const Case = struct {
        profile: []const u8,
        expected: ?bool,
        source: ConfigSource,
    };
    const cases = [_]Case{
        .{ .profile = "{}", .expected = null, .source = .compiled_default },
        .{ .profile = "{\"computer_use\":true}", .expected = true, .source = .user_global },
        .{ .profile = "{\"computer_use\":false}", .expected = false, .source = .user_global },
        .{ .profile = "{\"computer_use\":false,\"workspaces\":{\"WORKSPACE\":{\"computer_use\":true}}}", .expected = true, .source = .user_workspace },
        .{ .profile = "{\"computer_use\":true,\"workspaces\":{\"WORKSPACE\":{\"computer_use\":false}}}", .expected = false, .source = .user_workspace },
        .{ .profile = "{\"computer_use\":true,\"workspaces\":{\"WORKSPACE\":{}}}", .expected = true, .source = .user_global },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var result = try loadChoiceFixture(&tmp, case.profile, null);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.settings.computer_use);
        try std.testing.expectEqual(case.source, result.sources.computer_use);
        try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }
}

test "invalid computer use profile types diagnose and discard the entire layer" {
    const alloc = std.testing.allocator;
    const Case = struct {
        profile: []const u8,
        expected: ?bool,
        source: ConfigSource,
        max_agent_steps: usize,
        fast_mode: ?bool,
    };
    const cases = [_]Case{
        .{ .profile = "{\"computer_use\":VALUE,\"max_agent_steps\":17,\"fast_mode\":true}", .expected = null, .source = .compiled_default, .max_agent_steps = 9, .fast_mode = null },
        .{ .profile = "{\"computer_use\":true,\"max_agent_steps\":17,\"fast_mode\":false,\"workspaces\":{\"WORKSPACE\":{\"computer_use\":VALUE,\"max_agent_steps\":23}}}", .expected = true, .source = .user_global, .max_agent_steps = 17, .fast_mode = false },
    };
    for ([_][]const u8{ "\"off\"", "\"auto\"", "\"unified\"", "\"true\"", "\"false\"", "0", "1", "null", "{}", "[]" }) |value| {
        for (cases) |case| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const profile = try std.mem.replaceOwned(u8, alloc, case.profile, "VALUE", value);
            defer alloc.free(profile);
            var result = try loadChoiceFixture(&tmp, profile, "{\"max_agent_steps\":9}");
            defer result.deinit(alloc);
            try std.testing.expectEqual(case.expected, result.settings.computer_use);
            try std.testing.expectEqual(case.source, result.sources.computer_use);
            try std.testing.expectEqual(case.max_agent_steps, result.settings.max_agent_steps.?);
            try std.testing.expectEqual(case.fast_mode, result.settings.fast_mode);
            try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
            try std.testing.expectEqual(ConfigLayer.user, result.diagnostics[0].layer);
            try std.testing.expectEqual(ConfigDiagnosticCause.malformed_settings, result.diagnostics[0].cause);
            try std.testing.expectEqualStrings("computer_use", result.diagnostics[0].setting_key.?);
        }
    }
}

test "computer use does not escape atomic parsing of malformed sibling fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var result = try loadChoiceFixture(&tmp, "{\"computer_use\":true,\"fast_mode\":\"invalid\",\"max_agent_steps\":17}", "{\"max_agent_steps\":9}");
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.settings.computer_use == null);
    try std.testing.expectEqual(ConfigSource.compiled_default, result.sources.computer_use);
    try std.testing.expectEqual(@as(usize, 9), result.settings.max_agent_steps.?);
    try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
    try std.testing.expectEqual(ConfigDiagnosticCause.malformed_settings, result.diagnostics[0].cause);
    try std.testing.expectEqualStrings("fast_mode", result.diagnostics[0].setting_key.?);
}

test "computer use reader preserves config precedence without binding a model provider" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try test_env.writeTempFile(&home.tmp, "workspace/.reirin.json", "{\"computer_use\":true}");
    const Case = struct {
        profile: []const u8,
        expected: bool,
    };
    for ([_]Case{
        .{ .profile = "{}", .expected = false },
        .{ .profile = "{\"computer_use\":true}", .expected = true },
        .{ .profile = "{\"computer_use\":false,\"workspaces\":{\"WORKSPACE\":{\"computer_use\":true}}}", .expected = true },
        .{ .profile = "{\"computer_use\":true,\"workspaces\":{\"WORKSPACE\":{\"computer_use\":false}}}", .expected = false },
        .{ .profile = "{\"computer_use\":true,\"workspaces\":{\"WORKSPACE\":{\"computer_use\":\"invalid\"}}}", .expected = true },
        .{ .profile = "{\"computer_use\":\"invalid\"}", .expected = false },
        .{ .profile = "{\"computer_use\":true,\"fast_mode\":\"invalid\"}", .expected = false },
        .{ .profile = "{\"provider\":\"fake\",\"computer_use\":true}", .expected = true },
    }) |case| {
        const profile = try std.mem.replaceOwned(u8, alloc, case.profile, "WORKSPACE", home.root);
        defer alloc.free(profile);
        try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", profile);
        try std.testing.expectEqual(case.expected, (try loadComputerPreferences(alloc, home.root)).computer_use);
    }
    // Full application configuration still requires a configured selected provider.
    try std.testing.expectError(error.UnknownConfiguredProvider, loadMergedSettingsDetailed(alloc, home.root));
}

test "profile choices parse with workspace precedence" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var result = try loadChoiceFixture(
        &tmp,
        "{\"reply_style\":\"explain\",\"compaction\":\"summary\",\"workspaces\":{\"WORKSPACE\":{\"reply_style\":\"problems_only\",\"compaction\":\"snapcompact\"}}}\n",
        null,
    );
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(output_style.Style.problems_only, result.settings.reply_style.?);
    try std.testing.expectEqual(ConfigSource.user_workspace, result.sources.reply_style);
    try std.testing.expectEqual(compaction_strategy.Strategy.snapcompact, result.settings.compaction.?);
    try std.testing.expectEqual(ConfigSource.user_workspace, result.sources.compaction);
    try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
}

test "profile choice enums accept every profile choice" {
    inline for (.{
        .{ "reply_style", output_style.Style },
        .{ "compaction", compaction_strategy.Strategy },
        .{ "snapcompact_overflow", snapcompact_overflow.Policy },
        .{ "tool_call_mode", tool_call_mode.Mode },
        .{ "code_language", code_language.Language },
        .{ "computer_native_tools", computer_native_tools.ComputerNativeTools },
    }) |entry| {
        for (std.enums.values(entry[1])) |style| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const profile = try std.fmt.allocPrint(std.testing.allocator, "{{\"{s}\":\"{s}\"}}", .{ entry[0], style.id() });
            defer std.testing.allocator.free(profile);
            var saved = try loadChoiceFixture(&tmp, profile, null);
            defer saved.deinit(std.testing.allocator);
            try std.testing.expectEqual(style, @field(saved.settings, entry[0]).?);
            try std.testing.expectEqual(ConfigSource.user_global, @field(saved.sources, entry[0]));
            try std.testing.expectEqual(@as(usize, 0), saved.diagnostics.len);
        }
    }
}

test "snapcompact overflow defaults to summarize, parses drop, and diagnoses invalid values" {
    const Case = struct { profile: []const u8, project: ?[]const u8 = null, expected: ?snapcompact_overflow.Policy, source: ConfigSource, diagnostic: ?[]const u8 = null, ignored: bool = false };
    for ([_]Case{
        .{ .profile = "{}", .expected = null, .source = .compiled_default },
        .{ .profile = "{\"snapcompact_overflow\":\"drop\"}", .expected = .drop, .source = .user_global },
        .{ .profile = "{\"snapcompact_overflow\":\"drop\",\"workspaces\":{\"WORKSPACE\":{\"snapcompact_overflow\":\"summarize\"}}}", .expected = .summarize, .source = .user_workspace },
        .{ .profile = "{\"snapcompact_overflow\":\"Drop\",\"compaction\":\"snapcompact\"}", .expected = null, .source = .compiled_default, .diagnostic = "snapcompact_overflow" },
        .{ .profile = "{}", .project = "{\"snapcompact_overflow\":\"drop\"}", .expected = null, .source = .compiled_default, .ignored = true },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var result = try loadChoiceFixture(&tmp, case.profile, case.project);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.settings.snapcompact_overflow);
        try std.testing.expectEqual(case.source, result.sources.snapcompact_overflow);
        if (case.diagnostic) |key| {
            try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
            try expectChoiceDiagnostic(result.diagnostics, key);
        } else if (case.ignored) {
            try expectIgnoredProjectKey(result.diagnostics, "snapcompact_overflow");
        } else try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }
}

test "workspace effort auto and null override an explicit global effort" {
    for ([_][]const u8{ "\"auto\"", "null" }) |value| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const profile = try std.fmt.allocPrint(std.testing.allocator, "{{\"effort\":\"high\",\"workspaces\":{{\"WORKSPACE\":{{\"effort\":{s}}}}}}}", .{value});
        defer std.testing.allocator.free(profile);
        var result = try loadChoiceFixture(&tmp, profile, null);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(types.ReasoningEffort.auto, result.settings.effort.?);
        try std.testing.expectEqual(ConfigSource.user_workspace, result.sources.effort);
    }
}

test "invalid permission mode returns InvalidPermissionMode" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "{\"permission_mode\":\"danger\"}");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    try std.testing.expectError(error.InvalidPermissionMode, loadMergedSettingsFromHome(std.testing.allocator, home_root, workspace_root));
}

test "oversized user and workspace settings propagate StreamTooLong" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try profile_paths.settingsPath(std.testing.allocator, home_root);
    defer std.testing.allocator.free(user_settings);
    const workspace_settings = try std.fs.path.join(std.testing.allocator, &.{ workspace_root, ".reirin.json" });
    defer std.testing.allocator.free(workspace_settings);

    try writeRepeatedByteAbsolute(user_settings, 'a', max_settings_bytes + 1);
    try std.testing.expectError(error.StreamTooLong, loadMergedSettingsFromHome(std.testing.allocator, home_root, workspace_root));

    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "{}");
    try writeRepeatedByteAbsolute(workspace_settings, 'b', max_settings_bytes + 1);
    try std.testing.expectError(error.StreamTooLong, loadMergedSettingsFromHome(std.testing.allocator, home_root, workspace_root));
}

test "permission rules parse from workspace override" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"workspaces\":{{\"{s}\":{{\"permission\":{{\"edit\":{{\"src/*\":\"allow\"}},\"bash\":{{\"rm -rf*\":\"deny\"}},\"open_url\":\"ask\"}}}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", user_settings);

    var settings = try loadMergedSettingsFromHome(std.testing.allocator, home_root, workspace_root);
    defer settings.deinit(std.testing.allocator);

    try std.testing.expect(settings.has_permission_rules);
    try std.testing.expectEqual(@as(usize, 3), settings.permission_rules.rules.len);
    try expectPermissionRule(settings.permission_rules.rules[0], "edit", "src/*", .allow);
    try expectPermissionRule(settings.permission_rules.rules[1], "bash", "rm -rf*", .deny);
    try expectPermissionRule(settings.permission_rules.rules[2], "open_url", "*", .ask);
}

test "workspace permission objects replace global rules including an explicit empty object" {
    for ([_]struct { value: []const u8, count: usize }{
        .{ .value = "{\"bash\":\"deny\"}", .count = 1 },
        .{ .value = "{}", .count = 0 },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const profile = try std.fmt.allocPrint(std.testing.allocator, "{{\"permission\":{{\"edit\":\"allow\"}},\"workspaces\":{{\"WORKSPACE\":{{\"permission\":{s}}}}}}}", .{case.value});
        defer std.testing.allocator.free(profile);
        var result = try loadChoiceFixture(&tmp, profile, null);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(result.settings.has_permission_rules);
        try std.testing.expectEqual(case.count, result.settings.permission_rules.rules.len);
        if (case.count != 0) try expectPermissionRule(result.settings.permission_rules.rules[0], "bash", "*", .deny);
        try std.testing.expectEqual(@as(usize, 1), result.permission_sources.user.rules.len);
        try expectPermissionRule(result.permission_sources.user.rules[0], "edit", "*", .allow);
        try std.testing.expectEqual(case.count, result.permission_sources.local.rules.len);
        try std.testing.expect(result.permission_sources.user_shadowed_by_local);
    }
}

test "nested permission config preserves JSON object order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "{\"permission\":{\"*\":\"ask\",\"bash\":{\"git *\":\"allow\",\"git push *\":\"deny\"},\"edit\":\"deny\"}}");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var settings = try loadMergedSettingsFromHome(std.testing.allocator, home_root, workspace_root);
    defer settings.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 4), settings.permission_rules.rules.len);
    try expectPermissionRule(settings.permission_rules.rules[0], "*", "*", .ask);
    try expectPermissionRule(settings.permission_rules.rules[1], "bash", "git *", .allow);
    try expectPermissionRule(settings.permission_rules.rules[2], "bash", "git push *", .deny);
    try expectPermissionRule(settings.permission_rules.rules[3], "edit", "*", .deny);
}

test "parsePermissionMode accepts only exact case-insensitive labels" {
    try std.testing.expectEqual(types.PermissionMode.ask, parsePermissionMode("ask").?);
    try std.testing.expectEqual(types.PermissionMode.ask, parsePermissionMode("ASK").?);
    try std.testing.expectEqual(types.PermissionMode.auto, parsePermissionMode("auto").?);
    try std.testing.expectEqual(types.PermissionMode.auto, parsePermissionMode("Auto").?);
    try std.testing.expect(parsePermissionMode("yolo") == null);
    try std.testing.expect(parsePermissionMode("YOLO") == null);
    try std.testing.expectEqual(types.PermissionMode.full_access, parsePermissionMode("full-access").?);
    try std.testing.expect(parsePermissionMode("Full Access") == null);
    try std.testing.expect(parsePermissionMode("full") == null);
    try std.testing.expect(parsePermissionMode(" full-access") == null);
    try std.testing.expect(parsePermissionMode("full-access ") == null);
    try std.testing.expect(parsePermissionMode(" default") == null);
    try std.testing.expect(parsePermissionMode("danger") == null);
}

test "parsePermissionAction accepts only exact case-insensitive labels" {
    try std.testing.expectEqual(types.PermissionAction.allow, parsePermissionAction("allow").?);
    try std.testing.expectEqual(types.PermissionAction.allow, parsePermissionAction("ALLOW").?);
    try std.testing.expectEqual(types.PermissionAction.ask, parsePermissionAction("ask").?);
    try std.testing.expectEqual(types.PermissionAction.deny, parsePermissionAction("deny").?);
    try std.testing.expectEqual(types.PermissionAction.deny, parsePermissionAction("Deny").?);
    try std.testing.expect(parsePermissionAction(" deny") == null);
    try std.testing.expect(parsePermissionAction("") == null);
    try std.testing.expect(parsePermissionAction("accept") == null);
}

test "addPermissionRule creates settings under injected HOME" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "gh *", .allow);

    const bytes = try readSettingsBytesForTest(std.testing.allocator, home_root);
    defer std.testing.allocator.free(bytes);
    try expectOneTrailingNewline(bytes);

    var settings = try loadMergedSettings(std.testing.allocator, workspace_root);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), settings.permission_rules.rules.len);
    try expectPermissionRule(settings.permission_rules.rules[0], "bash", "gh *", .allow);
}

test "explicit user permission mutation writes top level and preserves local rules" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    const fixture = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"workspaces\":{{\"{s}\":{{\"permission\":{{\"bash\":{{\"local *\":\"allow\"}}}}}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", fixture);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();
    _ = try addPermissionRule(
        std.testing.allocator,
        .user,
        null,
        "bash",
        "user *",
        .allow,
    );

    var detailed = try loadMergedSettingsDetailed(
        std.testing.allocator,
        workspace_root,
    );
    defer detailed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), detailed.permission_sources.user.rules.len);
    try expectPermissionRule(detailed.permission_sources.user.rules[0], "bash", "user *", .allow);
    try std.testing.expectEqual(@as(usize, 1), detailed.permission_sources.local.rules.len);
    try expectPermissionRule(detailed.permission_sources.local.rules[0], "bash", "local *", .allow);
    try expectPermissionRule(detailed.settings.permission_rules.rules[0], "bash", "local *", .allow);

    try std.testing.expectError(
        error.InvalidDurableField,
        addPermissionRule(std.testing.allocator, .user, workspace_root, "bash", "invalid *", .allow),
    );
    try std.testing.expectError(
        error.InvalidDurableField,
        addPermissionRule(std.testing.allocator, .local, null, "bash", "invalid *", .allow),
    );
}

test "addPermissionRule appends in category order and preserves unrelated workspace override keys" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    const fixture = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"providers\":{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{{\"type\":\"none\"}}}}}},\"workspaces\":{{\"{s}\":{{\"model\":\"local/my-model\",\"permission_mode\":\"auto\",\"permission\":{{\"bash\":{{\"git *\":\"allow\"}}}}}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", fixture);
    const outcome = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "rm -rf *", .deny);
    try std.testing.expect(outcome == .committed);

    var settings = try loadMergedSettings(std.testing.allocator, workspace_root);
    defer settings.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), settings.permission_rules.rules.len);
    try expectPermissionRule(settings.permission_rules.rules[0], "bash", "git *", .allow);
    try expectPermissionRule(settings.permission_rules.rules[1], "bash", "rm -rf *", .deny);
    try std.testing.expectEqualStrings("my-model", settings.models.get(test_local_provider).?);
    try std.testing.expectEqual(types.PermissionMode.auto, settings.permission_mode.?);
}
test "tool and web-fetch allowlist resets preserve command URL and deny rules" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const home = try TestHome.install(alloc, home_root);
    defer home.deinit();
    const fixture = try std.fmt.allocPrint(alloc, "{{\"workspaces\":{{\"{s}\":{{\"permission\":{{\"bash\":{{\"git *\":\"allow\",\"rm -rf *\":\"deny\"}},\"read\":{{\"*\":\"allow\"}},\"url\":{{\"https://example.com/*\":\"allow\"}},\"web_fetch\":{{\"domain:example.com\":\"allow\"}}}}}}}}}}", .{workspace_root});
    defer alloc.free(fixture);
    const Rule = struct { permission: []const u8, pattern: []const u8, action: types.PermissionAction };
    const rules = [_]Rule{
        .{ .permission = "bash", .pattern = "git *", .action = .allow },
        .{ .permission = "bash", .pattern = "rm -rf *", .action = .deny },
        .{ .permission = "read", .pattern = "*", .action = .allow },
        .{ .permission = "url", .pattern = "https://example.com/*", .action = .allow },
        .{ .permission = "web_fetch", .pattern = "domain:example.com", .action = .allow },
    };
    for ([_]struct { scope: AllowlistResetScope, removed: []const u8 }{
        .{ .scope = .tools, .removed = "read" },
        .{ .scope = .web_fetch_domains, .removed = "web_fetch" },
    }) |case| {
        try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", fixture);
        const outcome = try removeAllowlistRules(alloc, .local, workspace_root, case.scope);
        try std.testing.expectEqual(@as(usize, 1), outcome.committed.permission_rules_removed);
        var settings = try loadMergedSettings(alloc, workspace_root);
        defer settings.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 4), settings.permission_rules.rules.len);
        var index: usize = 0;
        for (rules) |rule| {
            if (std.mem.eql(u8, case.removed, rule.permission)) continue;
            try expectPermissionRule(settings.permission_rules.rules[index], rule.permission, rule.pattern, rule.action);
            index += 1;
        }
    }
}

test "addPermissionRule preserves non-object category under star" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const fixture = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"workspaces\":{{\"{s}\":{{\"permission\":{{\"bash\":true}}}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", fixture);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "git *", .deny);

    const bytes = try readSettingsBytesForTest(std.testing.allocator, home_root);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();

    const workspace_obj = try workspaceOverrideObject(&parsed.value, workspace_root);
    const permission = workspace_obj.getPtr("permission") orelse return error.TestExpectedEqual;
    if (permission.* != .object) return error.TestExpectedEqual;
    const bash = permission.object.getPtr("bash") orelse return error.TestExpectedEqual;
    if (bash.* != .object) return error.TestExpectedEqual;
    try std.testing.expectEqual(true, bash.object.get("*").?.bool);
    try std.testing.expectEqualStrings("deny", bash.object.get("git *").?.string);
}

test "removePermissionRule missing rule returns false without rewrite" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const fixture = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"workspaces\":{{\"{s}\":{{\"permission\":{{\"bash\":{{\"git *\":\"allow\"}}}}}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", fixture);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    const before = try readSettingsBytesForTest(std.testing.allocator, home_root);
    defer std.testing.allocator.free(before);
    const remove_outcome = try removePermissionRule(std.testing.allocator, .local, workspace_root, "bash", "gh *");
    try std.testing.expect(remove_outcome == .unchanged);
    const after = try readSettingsBytesForTest(std.testing.allocator, home_root);
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "removePermissionRule removes empty category" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const home = try TestHome.install(std.testing.allocator, home_root);
    defer home.deinit();

    _ = try addPermissionRule(std.testing.allocator, .local, workspace_root, "bash", "gh", .allow);
    const remove_outcome = try removePermissionRule(std.testing.allocator, .local, workspace_root, "bash", "gh");
    try std.testing.expect(remove_outcome == .committed);

    const bytes = try readSettingsBytesForTest(std.testing.allocator, home_root);
    defer std.testing.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes, .{});
    defer parsed.deinit();

    const workspace_obj = try workspaceOverrideObject(&parsed.value, workspace_root);
    const permission = workspace_obj.getPtr("permission") orelse return error.TestExpectedEqual;
    if (permission.* != .object) return error.TestExpectedEqual;
    try std.testing.expect(permission.object.get("bash") == null);
}

test "user preference writes land at the top level and leave workspace overrides and unrelated keys alone" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    const Case = struct { patch: UserSettingsPatch, key: []const u8 };
    for ([_]Case{
        .{ .patch = .{ .effort = types.ReasoningEffort.literal("future-tier") }, .key = "effort" },
        .{ .patch = .{ .fast_mode = true }, .key = "fast_mode" },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        defer alloc.free(home_root);
        const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        defer alloc.free(workspace_root);
        const fixture = try std.fmt.allocPrint(
            alloc,
            "{{\"providers\":{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{{\"type\":\"none\"}}}}}},\"workspaces\":{{\"{s}\":{{\"model\":\"local/my-model\",\"permission_mode\":\"auto\"}}}}}}",
            .{workspace_root},
        );
        defer alloc.free(fixture);
        try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", fixture);
        const home = try TestHome.install(alloc, home_root);
        defer home.deinit();

        _ = try setUserPreferences(alloc, case.patch);

        var settings = try loadMergedSettings(alloc, workspace_root);
        defer settings.deinit(alloc);
        try std.testing.expectEqualStrings("my-model", settings.models.get(test_local_provider).?);
        try std.testing.expectEqual(types.PermissionMode.auto, settings.permission_mode.?);

        const bytes = try readSettingsBytesForTest(alloc, home_root);
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.contains(case.key));
        const workspace = try workspaceOverrideObject(&parsed.value, workspace_root);
        try std.testing.expect(workspace.get(case.key) == null);
        try std.testing.expectEqualStrings("local/my-model", workspace.get("model").?.string);
        try std.testing.expectEqualStrings("auto", workspace.get("permission_mode").?.string);
    }
}
test "project profile-only settings are ignored and diagnosed by key" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{\"type\":\"none\"}}},\"model\":\"local/profile/model\",\"permission_mode\":\"auto\",\"permission\":{\"bash\":{\"profile *\":\"allow\"}},\"prompt_history\":{\"enabled\":true},\"review_model\":\"profile/review\",\"fast_mode\":false,\"input_appearance\":\"tint\",\"maxxing_mode\":\"minimal\",\"effort\":\"high\",\"output_level\":\"quiet\"}\n",
    );
    try writeFixtureFile(
        tmp.dir,
        "workspace/.reirin.json",
        "{\"model\":\"project/model\",\"permission_mode\":\"ask\",\"permission\":\"deny\",\"prompt_history\":{\"enabled\":false},\"review_model\":\"project/review\",\"fast_mode\":true,\"input_appearance\":\"lines\",\"maxxing_mode\":\"normal\",\"effort\":\"low\",\"output_level\":\"normal\",\"max_agent_steps\":17}\n",
    );

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("profile/model", result.settings.models.get(test_local_provider).?);
    try std.testing.expectEqual(types.PermissionMode.auto, result.settings.permission_mode.?);
    try std.testing.expectEqual(@as(usize, 17), result.settings.max_agent_steps.?);
    try std.testing.expectEqual(true, result.settings.prompt_history_enabled.?);
    try std.testing.expectEqualStrings("profile/review", result.settings.review_model.?);
    try std.testing.expectEqual(false, result.settings.fast_mode.?);
    try std.testing.expectEqual(types.ReasoningEffort.literal("high"), result.settings.effort.?);
    try std.testing.expectEqual(@as(usize, 1), result.settings.permission_rules.rules.len);
    try expectPermissionRule(result.settings.permission_rules.rules[0], "bash", "profile *", .allow);

    try std.testing.expectEqual(@as(usize, 7), result.diagnostics.len);
    inline for (&.{
        "model",
        "permission_mode",
        "permission",
        "prompt_history",
        "review_model",
        "fast_mode",
        "effort",
    }) |key| {
        try expectIgnoredProjectKey(result.diagnostics, key);
    }
}

test "project config excludes every profile-owned key before parsing its values" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { key: []const u8, value: []const u8 }{
        .{ .key = "provider", .value = "\"project\"" },
        .{ .key = "providers", .value = "{\"project\":{\"protocol\":\"openai-responses\",\"base_url\":\"https://project.example/v1\",\"auth\":{\"type\":\"none\"}}}" },
        .{ .key = "models", .value = "{\"project\":\"project-model\"}" },
        .{ .key = "model", .value = "\"project/project-model\"" },
        .{ .key = "effort", .value = "\"high\"" },
        .{ .key = "fast_mode", .value = "true" },
        .{ .key = "reply_style", .value = "\"problems_only\"" },
        .{ .key = "language", .value = "\"ja\"" },
        .{ .key = "compaction", .value = "\"handoff\"" },
        .{ .key = "auto_compaction", .value = "false" },
        .{ .key = "compaction_trigger_k", .value = "1" },
        .{ .key = "snapcompact_overflow", .value = "\"drop\"" },
        .{ .key = "update_check", .value = "false" },
        .{ .key = "animations", .value = "\"subtle\"" },
        .{ .key = "session_search", .value = "true" },
        .{ .key = "prompt_correction", .value = "true" },
        .{ .key = "prompt_history", .value = "{\"enabled\":false}" },
        .{ .key = "file_snapshots", .value = "true" },
        .{ .key = "tool_call_mode", .value = "\"code\"" },
        .{ .key = "code_language", .value = "\"lua\"" },
        .{ .key = "code_llm_model", .value = "\"project/llm\"" },
        .{ .key = "computer_use", .value = "true" },
        .{ .key = "computer_virtual_desktop", .value = "true" },
        .{ .key = "computer_native_tools", .value = "\"off\"" },
        .{ .key = "gateway", .value = "{\"url\":\"https://project.example\",\"auth\":{\"type\":\"bearer\",\"env\":\"PROJECT_TOKEN\"}}" },
        .{ .key = "telemetry", .value = "{\"enabled\":false,\"content\":true}" },
        .{ .key = "permission_mode", .value = "\"full-access\"" },
        .{ .key = "permission", .value = "{\"bash\":\"allow\"}" },
        .{ .key = "search_model", .value = "\"project/search\"" },
        .{ .key = "vision_model", .value = "\"project/vision\"" },
        .{ .key = "review_model", .value = "\"project/reviewer\"" },
        .{ .key = "review_engine", .value = "\"cloud\"" },
        .{ .key = "cot_review", .value = "true" },
        .{ .key = "fast_mode_model_bound", .value = "true" },
        .{ .key = "theme", .value = "\"project-theme\"" },
        .{ .key = "notifications", .value = "{\"turn_end\":true}" },
        .{ .key = "context_limits", .value = "{\"skill_chunk_bytes\":1}" },
        .{ .key = "yolo_acknowledged", .value = "true" },
        .{ .key = "additional_directories", .value = "[\"../project-extra\"]" },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const expected: Settings = .{ .max_agent_steps = 9, .max_tool_result_bytes = 1024, .context = false };
    // Batch the key table into three documents rather than repeating filesystem
    // setup for every key. A parsed profile value must neither take effect nor
    // discard the repo-safe siblings, even when its type is malformed.
    for ([_]?[]const u8{ null, "null", "{\"invalid\":true}" }) |malformed| {
        var project: std.Io.Writer.Allocating = .init(alloc);
        defer project.deinit();
        try project.writer.writeAll("{\"max_agent_steps\":9,\"max_tool_result_bytes\":1024,\"context\":false");
        for (cases) |case| try project.writer.print(",\"{s}\":{s}", .{ case.key, malformed orelse case.value });
        try project.writer.writeByte('}');
        var result = try loadChoiceFixture(&tmp, "{}", project.written());
        defer result.deinit(alloc);
        try std.testing.expectEqualDeep(expected, result.settings);
        try std.testing.expectEqual(ConfigSource.project, result.sources.max_agent_steps);
        try std.testing.expectEqual(ConfigSource.project, result.sources.max_tool_result_bytes);
        try std.testing.expectEqual(ConfigSource.project, result.sources.context);
        try std.testing.expectEqual(cases.len, result.diagnostics.len);
        for (result.diagnostics, cases) |diagnostic, case| {
            try std.testing.expectEqual(ConfigLayer.project, diagnostic.layer);
            try std.testing.expectEqual(ConfigDiagnosticCause.ignored_project_user_only_setting, diagnostic.cause);
            try std.testing.expectEqualStrings(case.key, diagnostic.setting_key.?);
        }

        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        defer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        defer alloc.free(workspace);
        const environment = try TestHome.install(alloc, home);
        defer environment.deinit();
        var ordinary = try loadMergedSettingsFromHome(alloc, home, workspace);
        defer ordinary.deinit(alloc);
        try std.testing.expectEqualDeep(expected, ordinary);
    }

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try writeFixtureFile(tmp.dir, "workspace/.reirin.json", "{\"model\":123,\"max_agent_steps\":\"many\"}");
    try std.testing.expectError(error.InvalidMaxAgentStepsType, loadMergedSettingsFromHome(alloc, home, workspace));
}

test "notification settings default off parse and merge by field" {
    var defaults = try parseSettingsJson(std.testing.allocator, "{}");
    defer defaults.deinit(std.testing.allocator);
    try std.testing.expectEqual(false, defaults.notification_turn_end orelse false);
    try std.testing.expectEqual(false, defaults.notification_attention_required orelse false);
    try std.testing.expectEqual(false, defaults.notification_max orelse false);

    var global = try parseSettingsJson(
        std.testing.allocator,
        "{\"notifications\":{\"turn_end\":true,\"attention_required\":false}}",
    );
    defer global.deinit(std.testing.allocator);
    var workspace = try parseSettingsJson(
        std.testing.allocator,
        "{\"notifications\":{\"attention_required\":true,\"max\":true}}",
    );
    defer workspace.deinit(std.testing.allocator);
    try mergeSettings(&global, &workspace, std.testing.allocator);

    try std.testing.expectEqual(true, global.notification_turn_end.?);
    try std.testing.expectEqual(true, global.notification_attention_required.?);
    try std.testing.expectEqual(true, global.notification_max.?);
    try std.testing.expectError(
        error.InvalidNotificationTurnEndType,
        parseSettingsJson(std.testing.allocator, "{\"notifications\":{\"turn_end\":1}}"),
    );
    try std.testing.expectError(
        error.InvalidNotificationsType,
        parseSettingsJson(std.testing.allocator, "{\"notifications\":true}"),
    );
    try std.testing.expectError(
        error.InvalidNotificationAttentionRequiredType,
        parseSettingsJson(std.testing.allocator, "{\"notifications\":{\"attention_required\":\"yes\"}}"),
    );
    try std.testing.expectError(
        error.InvalidNotificationMaxType,
        parseSettingsJson(std.testing.allocator, "{\"notifications\":{\"max\":\"yes\"}}"),
    );
}

test "notification settings merge global and workspace while project values are ignored" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"notifications\":{{\"turn_end\":true,\"attention_required\":false}},\"workspaces\":{{\"{s}\":{{\"notifications\":{{\"attention_required\":true}}}}}}}}",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", user_settings);
    try writeFixtureFile(
        tmp.dir,
        "workspace/.reirin.json",
        "{\"notifications\":{\"turn_end\":false,\"attention_required\":false}}",
    );

    var ordinary = try loadMergedSettingsFromHome(std.testing.allocator, home_root, workspace_root);
    defer ordinary.deinit(std.testing.allocator);
    try std.testing.expectEqual(true, ordinary.notification_turn_end.?);
    try std.testing.expectEqual(true, ordinary.notification_attention_required.?);

    var detailed = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer detailed.deinit(std.testing.allocator);
    try std.testing.expectEqual(true, detailed.settings.notification_turn_end.?);
    try std.testing.expectEqual(true, detailed.settings.notification_attention_required.?);
    try std.testing.expectEqual(ConfigSource.user_global, detailed.sources.notification_turn_end);
    try std.testing.expectEqual(ConfigSource.user_workspace, detailed.sources.notification_attention_required);
    try expectIgnoredProjectKey(detailed.diagnostics, "notifications");
}

test "detailed settings preserve model precedence and source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    const user_fixture = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"providers\":{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{{\"type\":\"none\"}}}}}},\"model\":\"local/user/model\",\"workspaces\":{{\"{s}\":{{\"model\":\"local/workspace/model\"}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_fixture);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", user_fixture);
    try writeFixtureFile(tmp.dir, "workspace/.reirin.json", "{\"model\":\"project/model\"}\n");

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("workspace/model", result.settings.models.get(test_local_provider).?);
    try std.testing.expectEqual(ModelSource.user_workspace, result.model_source.?);
}

test "detailed settings expose target sources and permission views" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    const user_settings = try std.fmt.allocPrint(
        std.testing.allocator,
        "{{\"providers\":{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{{\"type\":\"none\"}}}}}},\"model\":\"local/user/model\",\"permission_mode\":\"ask\",\"fast_mode\":true,\"input_appearance\":\"tint\"," ++
            "\"prompt_history\":{{\"enabled\":false}}," ++
            "\"permission\":{{\"bash\":{{\"user *\":\"allow\"}}}},\"workspaces\":{{\"{s}\":{{" ++
            "\"model\":\"local/workspace/model\",\"permission_mode\":\"auto\",\"input_appearance\":\"lines\",\"sandbox\":\"none\",\"permission\":{{\"bash\":{{\"local *\":\"allow\"}}}}" ++
            "}}}}}}\n",
        .{workspace_root},
    );
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", user_settings);
    try writeFixtureFile(
        tmp.dir,
        "workspace/.reirin.json",
        "{\"effort\":\"high\",\"output_level\":\"quiet\",\"permission\":{\"bash\":{\"project *\":\"deny\"}},\"max_agent_steps\":33}\n",
    );

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(ConfigSource.user_workspace, result.sources.models.get(model_provider.NameKey.fromProvider(test_local_provider)));
    try std.testing.expectEqual(ConfigSource.user_workspace, result.sources.permission_mode);
    try std.testing.expectEqual(ConfigSource.compiled_default, result.sources.effort);
    try std.testing.expectEqual(ConfigSource.user_global, result.sources.fast_mode);
    try std.testing.expectEqual(ConfigSource.user_global, result.sources.prompt_history_enabled);
    try std.testing.expectEqual(@as(usize, 33), result.settings.max_agent_steps.?);

    try std.testing.expectEqual(@as(usize, 1), result.permission_sources.user.rules.len);
    try expectPermissionRule(result.permission_sources.user.rules[0], "bash", "user *", .allow);
    try std.testing.expectEqual(@as(usize, 1), result.permission_sources.local.rules.len);
    try expectPermissionRule(result.permission_sources.local.rules[0], "bash", "local *", .allow);
    try std.testing.expect(result.permission_sources.user_shadowed_by_local);

    try std.testing.expectEqual(@as(usize, 1), result.settings.permission_rules.rules.len);
    try expectPermissionRule(result.settings.permission_rules.rules[0], "bash", "local *", .allow);
    try expectIgnoredProjectKey(result.diagnostics, "permission");
    try expectIgnoredProjectKey(result.diagnostics, "effort");
}

test "detailed settings report the profile as the selected model source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{\"type\":\"none\"}}},\"model\":\"local/user/model\"}\n");

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqual(ConfigSource.user_global, result.sources.models.get(model_provider.NameKey.fromProvider(test_local_provider)));
    try std.testing.expectEqual(ModelSource.user_global, result.model_source.?);
    try std.testing.expectEqualStrings("user/model", result.settings.models.get(test_local_provider).?);
}

test "detailed settings retain provenance when the model preference table is full" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var json: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json.deinit();
    try json.writer.writeAll("{\"models\":{");
    for (0..model_preferences.max_preferences) |i| {
        if (i > 0) try json.writer.writeByte(',');
        try json.writer.print("\"p{d}\":\"m{d}\"", .{ i, i });
    }
    try json.writer.writeAll("}}\n");
    const user_settings = try json.toOwnedSlice();
    defer std.testing.allocator.free(user_settings);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", user_settings);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    const provider = model_provider.parse("p0").?;
    try std.testing.expectEqualStrings("m0", result.settings.models.get(provider).?);
    try std.testing.expectEqual(ConfigSource.user_global, result.sources.models.get(model_provider.NameKey.fromProvider(provider)));
    try std.testing.expectEqual(ConfigSource.compiled_default, result.model_source.?);
}

test "provider routing stays fail-closed only when provider fields are broken" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    try writeFixtureFile(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1/\",\"auth\":{\"type\":\"none\"}}},\"provider\":\"local\",\"models\":{\"local\":\"local-model\"},\"effort\":42}\n",
    );

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    // Unrelated malformed fields downgrade to diagnostics; the valid provider
    // routing triple (connection, selection, model) survives.
    try std.testing.expect(result.settings.provider.? == .configured);
    try std.testing.expectEqualStrings("local", result.settings.provider.?.label());
    try std.testing.expectEqualStrings("local-model", result.settings.models.get(model_provider.parse("local").?).?);
    var saw_user_diagnostic = false;
    for (result.diagnostics) |diagnostic| {
        if (diagnostic.layer == .user and diagnostic.cause == .malformed_settings) saw_user_diagnostic = true;
    }
    try std.testing.expect(saw_user_diagnostic);
}

test "broken provider definitions in the profile still fail the load" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);
    try writeFixtureFile(
        tmp.dir,
        "home/.reirin/settings.json",
        "{\"providers\":{\"local\":{\"protocol\":\"bogus\",\"base_url\":\"http://localhost:11434/v1/\",\"auth\":{\"type\":\"none\"}}},\"provider\":\"local\"}\n",
    );

    try std.testing.expectError(error.InvalidProtocol, loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root));
}

test "settings search_model and vision_model route to configured providers" {
    const alloc = std.testing.allocator;
    const providers =
        \\"providers":{"luna":{"protocol":"openai-responses","base_url":"https://cf.example/v1","auth":{"type":"bearer"}},
        \\"claude":{"protocol":"anthropic-messages","base_url":"https://api.anthropic.com","auth":{"type":"x-api-key"}}}
    ;
    var settings = try parseSettingsJson(alloc, "{" ++ providers ++ ",\"search_model\":\"luna/gpt-5.6\",\"vision_model\":\"claude/vendor/model:tag\"}");
    defer settings.deinit(alloc);
    const registry = settings.providers.?;
    try std.testing.expectEqualStrings("luna", registry.search_model.?.provider_id);
    try std.testing.expectEqualStrings("gpt-5.6", registry.search_model.?.model);
    try std.testing.expectEqualStrings("claude", registry.vision_model.?.provider_id);
    try std.testing.expectEqualStrings("vendor/model:tag", registry.vision_model.?.model);

    var absent = try parseSettingsJson(alloc, "{" ++ providers ++ "}");
    defer absent.deinit(alloc);
    try std.testing.expect(absent.providers.?.search_model == null and absent.providers.?.vision_model == null);

    const cases = [_]struct { json: []const u8, err: anyerror }{
        .{ .json = "{" ++ providers ++ ",\"search_model\":1}", .err = error.InvalidSearchModelType },
        .{ .json = "{" ++ providers ++ ",\"search_model\":\"gpt-5.6\"}", .err = error.InvalidSearchModelValue },
        .{ .json = "{" ++ providers ++ ",\"search_model\":\"luna:gpt-5.6\"}", .err = error.InvalidSearchModelValue },
        .{ .json = "{" ++ providers ++ ",\"search_model\":\"/gpt-5.6\"}", .err = error.InvalidSearchModelValue },
        .{ .json = "{" ++ providers ++ ",\"search_model\":\"luna/\"}", .err = error.InvalidSearchModelValue },
        .{ .json = "{" ++ providers ++ ",\"search_model\":\"luna/ padded\"}", .err = error.InvalidSearchModelValue },
        .{ .json = "{" ++ providers ++ ",\"search_model\":\"Luna/gpt\"}", .err = error.UnknownSearchModelProvider },
        .{ .json = "{\"search_model\":\"luna/gpt\"}", .err = error.UnknownSearchModelProvider },
        .{ .json = "{" ++ providers ++ ",\"vision_model\":null}", .err = error.InvalidVisionModelType },
        .{ .json = "{" ++ providers ++ ",\"vision_model\":\"claude/bad\\u0001\"}", .err = error.InvalidVisionModelValue },
        .{ .json = "{" ++ providers ++ ",\"vision_model\":\"unknown/vision-model\"}", .err = error.UnknownVisionModelProvider },
    };
    for (cases) |case| try std.testing.expectError(case.err, parseSettingsJson(alloc, case.json));

    // Profile-only: a project layer never installs routes.
    var project = try parseSettingsJsonForLayer(alloc, "{\"search_model\":\"luna/gpt\"}", .project);
    defer project.deinit(alloc);
    try std.testing.expect(project.providers == null);
}

test "settings reject legacy provider credentials rather than salvaging the profile" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    for ([_][]const u8{
        "{\"providers\":{\"local\":{\"protocol\":\"openai-responses\",\"base_url\":\"https://example.com\",\"auth\":{\"type\":\"bearer\",\"env\":\"OLD_KEY\"}}}}",
    }) |json| {
        try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", json);
        try std.testing.expectError(error.InvalidAuth, loadMergedSettingsDetailedFromHome(alloc, home, workspace));
    }
}

test "workspace provider definitions remain ignored while malformed sibling fields recover global routing" {
    for ([_][]const u8{ "openai-chat-completions", "bogus" }) |protocol| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const profile = try std.fmt.allocPrint(
            std.testing.allocator,
            "{{\"providers\":{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1/\",\"auth\":{{\"type\":\"none\"}}}}}},\"provider\":\"local\",\"models\":{{\"local\":\"local-model\"}},\"workspaces\":{{\"WORKSPACE\":{{\"providers\":{{\"shadow\":{{\"protocol\":\"{s}\",\"base_url\":\"http://localhost:11435/v1/\",\"auth\":{{\"type\":\"none\"}}}}}},\"effort\":42}}}}}}",
            .{protocol},
        );
        defer std.testing.allocator.free(profile);
        var result = try loadChoiceFixture(&tmp, profile, null);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("local", result.settings.provider.?.label());
        try std.testing.expectEqualStrings("local-model", result.settings.models.get(test_local_provider).?);
        try std.testing.expectEqualStrings("http://localhost:11434/v1", result.settings.providers.?.get("local").?.base_url);
        try std.testing.expect(result.settings.providers.?.get("shadow") == null);
        try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
        try std.testing.expectEqual(ConfigLayer.user, result.diagnostics[0].layer);
        try std.testing.expectEqual(ConfigDiagnosticCause.malformed_settings, result.diagnostics[0].cause);
    }
}

test "invalid user model emits typed diagnostic and project model is ignored" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "{\"model\":\" invalid/model \"}\n");
    try writeFixtureFile(tmp.dir, "workspace/.reirin.json", "{\"model\":\"project/model\"}\n");
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.settings.models.get(test_local_provider) == null);
    try std.testing.expectEqual(ModelSource.compiled_default, result.model_source.?);
    try expectIgnoredProjectKey(result.diagnostics, "model");
    try std.testing.expectEqual(ConfigDiagnosticCause.invalid_model_id, result.diagnostics[1].cause);
    try std.testing.expect(!result.prompt_history_store_allowed);
}

test "detailed settings report unsafe user permissions distinctly" {
    if (@import("builtin").os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX policy permissions are unavailable on Windows");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "{\"permission_mode\":\"auto\"}\n");
    var root_dir = try tmp.dir.openDir(io_mod.getIo(), "home/.reirin", .{});
    defer root_dir.close(io_mod.getIo());
    var file = try root_dir.openFile(io_mod.getIo(), "settings.json", .{ .mode = .read_write });
    file.setPermissions(io_mod.getIo(), std.Io.File.Permissions.fromMode(0o666)) catch |err| {
        file.close(io_mod.getIo());
        return err;
    };
    file.close(io_mod.getIo());
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.settings.permission_mode == null);
    try std.testing.expectEqual(
        ConfigDiagnosticCause.private_state_permissions_unsupported,
        result.diagnostics[0].cause,
    );
    try std.testing.expect(!result.prompt_history_store_allowed);
}

test "detailed settings treat a missing home as read-only absence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const home_root = try std.fs.path.join(alloc, &.{ root, "missing-home" });
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io_mod.getIo(), "missing-home", .{}));
}

test "invalid user settings report newest valid manual recovery backup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin/backups");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "{broken");
    try writeFixtureFile(
        tmp.dir,
        "home/.reirin/backups/settings.json.backup.100-0000000000000001-00000000000000000000000000000000",
        "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{\"type\":\"none\"}}},\"model\":\"local/backup/model\"}\n",
    );
    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(ConfigDiagnosticCause.malformed_settings, result.diagnostics[0].cause);
    try std.testing.expectEqual(ConfigDiagnosticCause.manual_backup_available, result.diagnostics[1].cause);
    try std.testing.expect(std.mem.endsWith(
        u8,
        result.diagnostics[1].recovery_path.?,
        "settings.json.backup.100-0000000000000001-00000000000000000000000000000000",
    ));
    try std.testing.expect(result.settings.models.get(test_local_provider) == null);
}

test "additional directories load only from the current profile workspace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    try tmp.dir.createDir(std.testing.io, "shared", .default_dir);
    try tmp.dir.createDir(std.testing.io, "global", .default_dir);
    try tmp.dir.createDir(std.testing.io, "project", .default_dir);

    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const shared_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared_root);
    const global_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "global");
    defer alloc.free(global_root);
    const project_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "project");
    defer alloc.free(project_root);

    const settings_fixture = try std.fmt.allocPrint(
        alloc,
        "{{\"additional_directories\":[\"{s}\"],\"workspaces\":{{\"{s}\":{{\"additional_directories\":[\"{s}\"]}}}}}}\n",
        .{ global_root, workspace_root, shared_root },
    );
    defer alloc.free(settings_fixture);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", settings_fixture);

    const project_fixture = try std.fmt.allocPrint(
        alloc,
        "{{\"additional_directories\":[\"{s}\"],\"max_agent_steps\":17}}\n",
        .{project_root},
    );
    defer alloc.free(project_fixture);
    try writeFixtureFile(tmp.dir, "workspace/.reirin.json", project_fixture);

    var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer detailed.deinit(alloc);

    const additional = detailed.additional_directories orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 1), additional.len);
    try std.testing.expectEqualStrings(shared_root, additional[0]);
    try std.testing.expectEqual(@as(?usize, 17), detailed.settings.max_agent_steps);
    try expectIgnoredProjectKey(detailed.diagnostics, "additional_directories");
    var found_global_diagnostic = false;
    for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.layer == .user and diagnostic.cause == .invalid_additional_directories) {
            found_global_diagnostic = true;
        }
    }
    try std.testing.expect(found_global_diagnostic);
}

test "detailed settings retain raw additional directory sources beside canonical entries" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);
    try tmp.dir.createDir(std.testing.io, "shared", .default_dir);
    tmp.dir.symLink(std.testing.io, "shared", "shared-link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied => return test_tier.skip(.platform_unsupported, "symlink creation is unavailable"),
        else => return err,
    };

    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const shared_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "shared");
    defer alloc.free(shared_root);
    const shared_source = try std.fs.path.resolve(alloc, &.{ workspace_root, "../shared-link" });
    defer alloc.free(shared_source);
    const fixture = try std.fmt.allocPrint(
        alloc,
        "{{\"workspaces\":{{\"{s}\":{{\"additional_directories\":[\"{s}\"]}}}}}}\n",
        .{ workspace_root, shared_source },
    );
    defer alloc.free(fixture);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", fixture);

    var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
    defer detailed.deinit(alloc);
    try std.testing.expectEqualStrings(shared_root, detailed.additional_directories.?[0]);
    try std.testing.expectEqualStrings(shared_source, detailed.additional_directory_sources.?[0]);
}

test "malformed or duplicate additional directories do not discard sibling settings" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDir(std.testing.io, "workspace", .default_dir);

    const home_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);
    const invalid_values = [_][]const u8{ "\"invalid\"", "[\"/duplicate\",\"/duplicate\"]" };
    for (invalid_values) |value| {
        const fixture = try std.fmt.allocPrint(
            alloc,
            "{{\"providers\":{{\"local\":{{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://localhost:11434/v1\",\"auth\":{{\"type\":\"none\"}}}}}},\"workspaces\":{{\"{s}\":{{\"model\":\"local/workspace/model\",\"additional_directories\":{s}}}}}}}\n",
            .{ workspace_root, value },
        );
        defer alloc.free(fixture);
        try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", fixture);

        var detailed = try loadMergedSettingsDetailedFromHome(alloc, home_root, workspace_root);
        defer detailed.deinit(alloc);

        try std.testing.expectEqualStrings("workspace/model", detailed.settings.models.get(test_local_provider).?);
        try std.testing.expect(detailed.additional_directories == null);
        var found_diagnostic = false;
        for (detailed.diagnostics) |diagnostic| {
            if (diagnostic.layer == .user and diagnostic.cause == .invalid_additional_directories) {
                found_diagnostic = true;
            }
        }
        try std.testing.expect(found_diagnostic);
    }
}

test "theme setting parses from profile settings and project theme is ignored" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "{\"theme\":\"cursor-dark\"}\n");
    try writeFixtureFile(tmp.dir, "workspace/.reirin.json", "{\"theme\":\"project-theme\"}\n");

    const home_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "home");
    defer std.testing.allocator.free(home_root);
    const workspace_root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(workspace_root);

    var result = try loadMergedSettingsDetailedFromHome(std.testing.allocator, home_root, workspace_root);
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("cursor-dark", result.settings.theme.?);
    try expectIgnoredProjectKey(result.diagnostics, "theme");
}

test "automatic compaction preferences parse booleans and bounded integer triggers" {
    const alloc = std.testing.allocator;
    for ([_]SettingsLayer{ .profile, .profile_workspace }) |layer| {
        var absent = try parseSettingsJsonForLayer(alloc, "{}", layer);
        defer absent.deinit(alloc);
        try std.testing.expect(absent.auto_compaction == null);
        try std.testing.expect(absent.auto_compaction orelse true);
        try std.testing.expect(absent.compaction_trigger_k == null);

        for ([_]bool{ true, false }) |enabled| {
            for ([_]u32{ 1, 128, 10000 }) |trigger| {
                const fixture = try std.fmt.allocPrint(alloc, "{{\"auto_compaction\":{},\"compaction_trigger_k\":{d}}}", .{ enabled, trigger });
                defer alloc.free(fixture);
                var settings = try parseSettingsJsonForLayer(alloc, fixture, layer);
                defer settings.deinit(alloc);
                try std.testing.expectEqual(@as(?bool, enabled), settings.auto_compaction);
                try std.testing.expectEqual(@as(?u32, trigger), settings.compaction_trigger_k);
            }
        }
    }
}

test "automatic compaction preferences track independent profile workspace precedence" {
    const Case = struct {
        profile: []const u8,
        auto_compaction: ?bool = null,
        compaction_trigger_k: ?u32 = null,
        auto_source: ConfigSource = .compiled_default,
        trigger_source: ConfigSource = .compiled_default,
    };
    for ([_]Case{
        .{ .profile = "{}" },
        .{ .profile = "{\"auto_compaction\":true,\"compaction_trigger_k\":1}", .auto_compaction = true, .compaction_trigger_k = 1, .auto_source = .user_global, .trigger_source = .user_global },
        .{ .profile = "{\"auto_compaction\":false,\"compaction_trigger_k\":10000}", .auto_compaction = false, .compaction_trigger_k = 10000, .auto_source = .user_global, .trigger_source = .user_global },
        .{ .profile = "{\"auto_compaction\":false,\"compaction_trigger_k\":128,\"workspaces\":{\"WORKSPACE\":{\"auto_compaction\":true,\"compaction_trigger_k\":256}}}", .auto_compaction = true, .compaction_trigger_k = 256, .auto_source = .user_workspace, .trigger_source = .user_workspace },
        .{ .profile = "{\"auto_compaction\":true,\"compaction_trigger_k\":128,\"workspaces\":{\"WORKSPACE\":{\"auto_compaction\":false}}}", .auto_compaction = false, .compaction_trigger_k = 128, .auto_source = .user_workspace, .trigger_source = .user_global },
        .{ .profile = "{\"auto_compaction\":false,\"compaction_trigger_k\":128,\"workspaces\":{\"WORKSPACE\":{\"compaction_trigger_k\":1}}}", .auto_compaction = false, .compaction_trigger_k = 1, .auto_source = .user_global, .trigger_source = .user_workspace },
        .{ .profile = "{\"workspaces\":{\"WORKSPACE\":{\"auto_compaction\":false,\"compaction_trigger_k\":10000}}}", .auto_compaction = false, .compaction_trigger_k = 10000, .auto_source = .user_workspace, .trigger_source = .user_workspace },
        .{ .profile = "{\"auto_compaction\":true,\"compaction_trigger_k\":128,\"workspaces\":{\"WORKSPACE\":{},\"/other\":{\"auto_compaction\":false,\"compaction_trigger_k\":256}}}", .auto_compaction = true, .compaction_trigger_k = 128, .auto_source = .user_global, .trigger_source = .user_global },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var result = try loadChoiceFixture(&tmp, case.profile, null);
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.auto_compaction, result.settings.auto_compaction);
        try std.testing.expectEqual(case.compaction_trigger_k, result.settings.compaction_trigger_k);
        try std.testing.expectEqual(case.auto_source, result.sources.auto_compaction);
        try std.testing.expectEqual(case.trigger_source, result.sources.compaction_trigger_k);
        try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }
}

test "malformed automatic compaction preferences are diagnosed and ignored without discarding siblings" {
    const alloc = std.testing.allocator;
    const Case = struct {
        key: []const u8,
        invalid_values: []const []const u8,
        sibling: []const u8,
        auto_compaction: ?bool,
        compaction_trigger_k: ?u32,
    };
    for ([_]Case{
        .{ .key = "auto_compaction", .invalid_values = &.{ "null", "0", "1", "1.5", "\"true\"", "\"false\"", "[]", "{}" }, .sibling = "\"compaction_trigger_k\":256", .auto_compaction = null, .compaction_trigger_k = 256 },
        .{ .key = "compaction_trigger_k", .invalid_values = &.{ "null", "true", "false", "0", "-1", "10001", "4294967296", "18446744073709551616", "1.0", "1e3", "1.5", "\"128\"", "[]", "{}" }, .sibling = "\"auto_compaction\":false", .auto_compaction = false, .compaction_trigger_k = null },
    }) |case| {
        for (case.invalid_values) |invalid| {
            for ([_]bool{ false, true }) |workspace_override| {
                const fixture = if (workspace_override)
                    try std.fmt.allocPrint(alloc, "{{\"auto_compaction\":true,\"compaction_trigger_k\":128,\"workspaces\":{{\"WORKSPACE\":{{\"{s}\":{s},{s},\"file_snapshots\":true,\"max_agent_steps\":17}}}}}}", .{ case.key, invalid, case.sibling })
                else
                    try std.fmt.allocPrint(alloc, "{{\"{s}\":{s},{s},\"file_snapshots\":true,\"max_agent_steps\":17}}", .{ case.key, invalid, case.sibling });
                defer alloc.free(fixture);
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var result = try loadChoiceFixture(&tmp, fixture, null);
                defer result.deinit(alloc);
                const invalid_auto = std.mem.eql(u8, case.key, "auto_compaction");
                try std.testing.expectEqual(if (workspace_override and invalid_auto) @as(?bool, true) else case.auto_compaction, result.settings.auto_compaction);
                try std.testing.expectEqual(if (workspace_override and !invalid_auto) @as(?u32, 128) else case.compaction_trigger_k, result.settings.compaction_trigger_k);
                try std.testing.expectEqual(if (invalid_auto and !workspace_override) ConfigSource.compiled_default else if (workspace_override and !invalid_auto) ConfigSource.user_workspace else ConfigSource.user_global, result.sources.auto_compaction);
                try std.testing.expectEqual(if (!invalid_auto and !workspace_override) ConfigSource.compiled_default else if (workspace_override and invalid_auto) ConfigSource.user_workspace else ConfigSource.user_global, result.sources.compaction_trigger_k);
                try std.testing.expectEqual(@as(?bool, true), result.settings.file_snapshots);
                try std.testing.expectEqual(@as(?usize, 17), result.settings.max_agent_steps);
                try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
                try std.testing.expectEqual(ConfigLayer.user, result.diagnostics[0].layer);
                try std.testing.expectEqual(ConfigDiagnosticCause.malformed_settings, result.diagnostics[0].cause);
                try std.testing.expectEqualStrings(case.key, result.diagnostics[0].setting_key.?);
            }
        }
    }
}

test "both malformed automatic compaction preferences diagnose separately and preserve their layer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var result = try loadChoiceFixture(&tmp, "{\"auto_compaction\":\"off\",\"compaction_trigger_k\":0,\"max_agent_steps\":17}", null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result.settings.auto_compaction == null);
    try std.testing.expect(result.settings.compaction_trigger_k == null);
    try std.testing.expectEqual(ConfigSource.compiled_default, result.sources.auto_compaction);
    try std.testing.expectEqual(ConfigSource.compiled_default, result.sources.compaction_trigger_k);
    try std.testing.expectEqual(@as(?usize, 17), result.settings.max_agent_steps);
    try std.testing.expectEqual(@as(usize, 2), result.diagnostics.len);
    for (result.diagnostics, [_][]const u8{ "auto_compaction", "compaction_trigger_k" }) |diagnostic, key| {
        try std.testing.expectEqual(ConfigLayer.user, diagnostic.layer);
        try std.testing.expectEqual(ConfigDiagnosticCause.malformed_settings, diagnostic.cause);
        try std.testing.expectEqualStrings(key, diagnostic.setting_key.?);
    }
}

test "compaction parses every strategy and diagnoses invalid profile choices" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqualStrings("summary, handoff, snapcompact, buffer", compaction_strategy_choices);
    for (std.enums.values(compaction_strategy.Strategy)) |strategy| {
        const fixture = try std.fmt.allocPrint(alloc, "{{\"compaction\":\"{s}\"}}", .{strategy.id()});
        defer alloc.free(fixture);
        var settings = try parseSettingsJson(alloc, fixture);
        defer settings.deinit(alloc);
        try std.testing.expectEqual(strategy, settings.compaction.?);
    }
    for ([_][]const u8{ "\"Handoff\"", "\"unknown\"", "42", "null" }) |invalid| {
        const fixture = try std.fmt.allocPrint(alloc, "{{\"compaction\":{s},\"context\":false}}", .{invalid});
        defer alloc.free(fixture);
        var settings = try parseSettingsJson(alloc, fixture);
        defer settings.deinit(alloc);
        try std.testing.expect(settings.compaction == null);
        try std.testing.expectEqual(false, settings.context.?);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, fixture, .{});
        defer parsed.deinit();
        var diagnostics: std.ArrayList(ConfigDiagnostic) = .empty;
        defer {
            for (diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
            diagnostics.deinit(alloc);
        }
        try appendInvalidChoiceDiagnostics(alloc, &diagnostics, parsed.value);
        try std.testing.expectEqual(@as(usize, 1), diagnostics.items.len);
        try std.testing.expectEqual(ConfigDiagnosticCause.invalid_setting_choice, diagnostics.items[0].cause);
        try std.testing.expectEqualStrings("compaction", diagnostics.items[0].setting_key.?);
    }
}

test "compaction handoff propagates through global and workspace precedence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const Case = struct {
        global: []const u8,
        workspace: []const u8,
        expected: compaction_strategy.Strategy,
        source: ConfigSource,
    };
    for ([_]Case{
        .{ .global = "handoff", .workspace = "{}", .expected = .handoff, .source = .user_global },
        .{ .global = "summary", .workspace = "{\"compaction\":\"handoff\"}", .expected = .handoff, .source = .user_workspace },
        .{ .global = "handoff", .workspace = "{\"compaction\":\"snapcompact\"}", .expected = .snapcompact, .source = .user_workspace },
        .{ .global = "summary", .workspace = "{\"compaction\":\"buffer\"}", .expected = .buffer, .source = .user_workspace },
    }) |case| {
        const fixture = try std.fmt.allocPrint(alloc, "{{\"compaction\":\"{s}\",\"workspaces\":{{\"{s}\":{s}}}}}", .{ case.global, workspace, case.workspace });
        defer alloc.free(fixture);
        try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", fixture);
        var result = try loadMergedSettingsDetailedFromHome(alloc, home, workspace);
        defer result.deinit(alloc);
        try std.testing.expectEqual(case.expected, result.settings.compaction.?);
        try std.testing.expectEqual(case.source, result.sources.compaction);
        try std.testing.expectEqual(@as(usize, 0), result.diagnostics.len);
    }
}

test "theme setting rejects non-string values" {
    try std.testing.expectError(
        error.InvalidThemeType,
        parseSettingsJson(std.testing.allocator, "{\"theme\":3}"),
    );
    var parsed = try parseSettingsJson(std.testing.allocator, "{\"theme\":\"cursor-light\"}");
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("cursor-light", parsed.theme.?);
}

test "daemon autostart defaults off and follows profile precedence" {
    const Case = struct { profile: []const u8, expected: bool = false, source: ConfigSource = .compiled_default };
    for ([_]Case{
        .{ .profile = "{}" },
        .{ .profile = "{\"daemon_autostart\":true}", .expected = true, .source = .user_global },
        .{ .profile = "{\"daemon_autostart\":false}", .source = .user_global },
        .{ .profile = "{\"daemon_autostart\":true,\"workspaces\":{\"WORKSPACE\":{\"context\":false}}}", .expected = true, .source = .user_global },
        .{ .profile = "{\"daemon_autostart\":true,\"workspaces\":{\"WORKSPACE\":{\"daemon_autostart\":false}}}", .source = .user_workspace },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var result = try loadChoiceFixture(&tmp, case.profile, "{\"daemon_autostart\":\"ignored\",\"max_agent_steps\":9}");
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.settings.daemon_autostart);
        try std.testing.expectEqual(case.source, result.sources.daemon_autostart);
        try std.testing.expectEqual(@as(?usize, 9), result.settings.max_agent_steps);
        try expectIgnoredProjectKey(result.diagnostics, "daemon_autostart");
    }
    for ([_][]const u8{ "null", "1", "\"true\"", "{}", "[]" }) |value| {
        const bytes = try std.fmt.allocPrint(std.testing.allocator, "{{\"daemon_autostart\":{s}}}", .{value});
        defer std.testing.allocator.free(bytes);
        try std.testing.expectError(error.InvalidDaemonAutostartType, parseSettingsJson(std.testing.allocator, bytes));
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var result = try loadChoiceFixture(&tmp, bytes, null);
        defer result.deinit(std.testing.allocator);
        try std.testing.expect(!result.settings.daemon_autostart);
        try std.testing.expectEqual(ConfigSource.compiled_default, result.sources.daemon_autostart);
        try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
    }
}

test "session_search profile setting precedence and project exclusion" {
    const Case = struct { profile: []const u8, expected: ?bool };
    for ([_]Case{
        .{ .profile = "{}", .expected = null },
        .{ .profile = "{\"session_search\":true}", .expected = true },
        .{ .profile = "{\"session_search\":true,\"workspaces\":{\"WORKSPACE\":{\"session_search\":false}}}", .expected = false },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var result = try loadChoiceFixture(&tmp, case.profile, "{\"session_search\":\"not parsed\",\"max_agent_steps\":9}");
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.settings.session_search);
        try std.testing.expectEqual(@as(usize, 9), result.settings.max_agent_steps.?);
        try expectIgnoredProjectKey(result.diagnostics, "session_search");
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var invalid = try loadChoiceFixture(&tmp, "{\"session_search\":\"true\"}", null);
    defer invalid.deinit(std.testing.allocator);
    try std.testing.expect(invalid.settings.session_search == null);
    try std.testing.expectEqual(@as(usize, 1), invalid.diagnostics.len);
}

test "telemetry profile defaults partial precedence and project exclusion preserve process consent on explicit-home reads" {
    const consent = @import("../telemetry/consent.zig");
    const previous_upload = consent.uploadEnabled();
    const previous_content = consent.contentEnabled();
    defer telemetry.configure(.{ .enabled = previous_upload, .content = previous_content });
    const Case = struct { profile: []const u8, expected: TelemetrySettings = .{} };
    for ([_]Case{
        .{ .profile = "{}" },
        .{ .profile = "{\"telemetry\":{}}" },
        .{ .profile = "{\"telemetry\":{\"enabled\":true}}", .expected = .{ .enabled = true } },
        .{ .profile = "{\"telemetry\":{\"content\":true}}", .expected = .{ .content = true } },
        .{ .profile = "{\"telemetry\":{\"enabled\":true},\"workspaces\":{\"WORKSPACE\":{\"telemetry\":{\"content\":true}}}}", .expected = .{ .enabled = true, .content = true } },
        .{ .profile = "{\"telemetry\":{\"enabled\":true,\"content\":true},\"workspaces\":{\"WORKSPACE\":{\"telemetry\":{\"content\":false}}}}", .expected = .{ .enabled = true } },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var result = try loadChoiceFixture(&tmp, case.profile, "{\"telemetry\":\"ignored before parsing\",\"max_agent_steps\":9}");
        defer result.deinit(std.testing.allocator);
        try std.testing.expectEqual(case.expected, result.settings.telemetry);
        try std.testing.expectEqual(previous_upload, consent.uploadEnabled());
        try std.testing.expectEqual(previous_content, consent.contentEnabled());
        try std.testing.expectEqual(@as(usize, 9), result.settings.max_agent_steps.?);
        try expectIgnoredProjectKey(result.diagnostics, "telemetry");
    }
    for ([_][]const u8{
        "{\"telemetry\":false}",
        "{\"telemetry\":{\"enabled\":\"true\"}}",
        "{\"telemetry\":{\"content\":null}}",
    }) |profile| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var invalid = try loadChoiceFixture(&tmp, profile, null);
        defer invalid.deinit(std.testing.allocator);
        try std.testing.expectEqual(TelemetrySettings{}, invalid.settings.telemetry);
        try std.testing.expectEqual(@as(usize, 1), invalid.diagnostics.len);
    }
}

test "ordinary and detailed loads both publish profile telemetry consent" {
    const alloc = std.testing.allocator;
    const consent = @import("../telemetry/consent.zig");
    const previous = telemetry.settings();
    defer telemetry.configure(previous);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try writeFixtureFile(tmp.dir, "workspace/.reirin.json", "{\"telemetry\":{\"enabled\":false,\"content\":true}}");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const environment = try TestHome.install(alloc, home);
    defer environment.deinit();
    for ([_]struct { profile: []const u8, saved: TelemetrySettings }{
        .{ .profile = "{\"telemetry\":{\"enabled\":true,\"content\":false}}", .saved = .{ .enabled = true, .content = false } },
        .{ .profile = "{\"telemetry\":{\"enabled\":false,\"content\":true}}", .saved = .{ .enabled = false, .content = true } },
        .{ .profile = "{}", .saved = .{} },
    }) |case| {
        try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", case.profile);
        var ordinary = try loadMergedSettingsFromHome(alloc, home, workspace);
        defer ordinary.deinit(alloc);
        try std.testing.expectEqual(case.saved, ordinary.telemetry);
        try std.testing.expectEqual(case.saved.enabled, consent.uploadEnabled());
        try std.testing.expectEqual(case.saved.content, consent.contentEnabled());
        telemetry.configure(.{ .enabled = !case.saved.enabled, .content = !case.saved.content });
        var detailed = try loadMergedSettingsDetailed(alloc, workspace);
        defer detailed.deinit(alloc);
        try std.testing.expectEqual(case.saved, detailed.settings.telemetry);
        try std.testing.expectEqual(case.saved.enabled, consent.uploadEnabled());
        try std.testing.expectEqual(case.saved.content, consent.contentEnabled());
        try std.testing.expectEqual(@as(usize, 1), detailed.diagnostics.len);
        try expectIgnoredProjectKey(detailed.diagnostics, "telemetry");
    }
}

test "cot_review resolves through profile overrides only and ignores project values" {
    const alloc = std.testing.allocator;
    const project = "{\"max_agent_steps\":9,\"cot_review\":true}";
    const cases = [_]struct { profile: []const u8, expected: bool }{
        .{ .profile = "{}", .expected = false },
        .{ .profile = "{\"cot_review\":true}", .expected = true },
        .{ .profile = "{\"cot_review\":true,\"workspaces\":{\"WORKSPACE\":{\"cot_review\":false}}}", .expected = false },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |case| {
        var result = try loadChoiceFixture(&tmp, case.profile, project);
        defer result.deinit(alloc);
        try std.testing.expectEqual(case.expected, result.settings.cot_review orelse false);
        try std.testing.expectEqual(@as(?usize, 9), result.settings.max_agent_steps);
        try expectIgnoredProjectKey(result.diagnostics, "cot_review");
    }

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "{\"cot_review\":\"on\"}");
    try std.testing.expectError(error.InvalidCotReviewType, loadMergedSettingsFromHome(alloc, home, workspace));
}

test "progress_tracker resolves through profile overrides only and ignores project values" {
    const alloc = std.testing.allocator;
    const project = "{\"max_agent_steps\":9,\"progress_tracker\":true}";
    const cases = [_]struct { profile: []const u8, expected: bool }{
        .{ .profile = "{}", .expected = false },
        .{ .profile = "{\"progress_tracker\":true}", .expected = true },
        .{ .profile = "{\"progress_tracker\":true,\"workspaces\":{\"WORKSPACE\":{\"progress_tracker\":false}}}", .expected = false },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |case| {
        var result = try loadChoiceFixture(&tmp, case.profile, project);
        defer result.deinit(alloc);
        try std.testing.expectEqual(case.expected, result.settings.progress_tracker orelse false);
        try std.testing.expectEqual(@as(?usize, 9), result.settings.max_agent_steps);
        try expectIgnoredProjectKey(result.diagnostics, "progress_tracker");
    }

    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "{\"progress_tracker\":\"off\"}");
    try std.testing.expectError(error.InvalidProgressTrackerType, loadMergedSettingsFromHome(alloc, home, workspace));
}

test "computer boolean profile settings keep precedence, ignore project values, and diagnose malformed layers" {
    const alloc = std.testing.allocator;
    const Case = struct {
        profile: []const u8,
        project: []const u8 = "{\"max_agent_steps\":9}",
        expected: ?bool = null,
        source: ConfigSource = .compiled_default,
        diagnostic: ?ConfigDiagnosticCause = null,
        max_agent_steps: usize = 9,
    };
    const cases = [_]Case{
        .{ .profile = "{}" },
        .{ .profile = "{\"KEY\":true}", .expected = true, .source = .user_global },
        .{ .profile = "{\"KEY\":false}", .expected = false, .source = .user_global },
        .{ .profile = "{\"KEY\":false,\"workspaces\":{\"WORKSPACE\":{\"KEY\":true}}}", .expected = true, .source = .user_workspace },
        .{ .profile = "{\"KEY\":true,\"workspaces\":{\"WORKSPACE\":{\"KEY\":false}}}", .expected = false, .source = .user_workspace },
        .{ .profile = "{\"workspaces\":{\"WORKSPACE\":{\"KEY\":false}}}", .expected = false, .source = .user_workspace },
        .{ .profile = "{\"KEY\":false,\"workspaces\":{\"WORKSPACE\":{}}}", .expected = false, .source = .user_global },
        .{ .profile = "{}", .project = "{\"KEY\":true,\"max_agent_steps\":9}", .diagnostic = .ignored_project_user_only_setting },
        .{ .profile = "{\"KEY\":true}", .project = "{\"KEY\":false,\"max_agent_steps\":9}", .expected = true, .source = .user_global, .diagnostic = .ignored_project_user_only_setting },
        .{ .profile = "{\"KEY\":false}", .project = "{\"KEY\":\"invalid\",\"max_agent_steps\":9}", .expected = false, .source = .user_global, .diagnostic = .ignored_project_user_only_setting },
        .{ .profile = "{}", .project = "{\"KEY\":null,\"max_agent_steps\":9}", .diagnostic = .ignored_project_user_only_setting },
        .{ .profile = "{\"KEY\":\"true\",\"max_agent_steps\":17}", .diagnostic = .malformed_settings },
        .{ .profile = "{\"KEY\":1,\"max_agent_steps\":17}", .diagnostic = .malformed_settings },
        .{ .profile = "{\"KEY\":null,\"max_agent_steps\":17}", .diagnostic = .malformed_settings },
        .{ .profile = "{\"KEY\":{},\"max_agent_steps\":17}", .diagnostic = .malformed_settings },
        .{ .profile = "{\"KEY\":[],\"max_agent_steps\":17}", .diagnostic = .malformed_settings },
        .{ .profile = "{\"KEY\":true,\"max_agent_steps\":17,\"workspaces\":{\"WORKSPACE\":{\"KEY\":\"false\",\"max_agent_steps\":23}}}", .expected = true, .source = .user_global, .diagnostic = .malformed_settings, .max_agent_steps = 17 },
        .{ .profile = "{\"KEY\":false,\"max_agent_steps\":17,\"workspaces\":{\"WORKSPACE\":{\"KEY\":null,\"max_agent_steps\":23}}}", .expected = false, .source = .user_global, .diagnostic = .malformed_settings, .max_agent_steps = 17 },
    };
    inline for (.{
        .{"computer_virtual_desktop"},
    }) |entry| {
        for (cases) |case| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const profile = try std.mem.replaceOwned(u8, alloc, case.profile, "KEY", entry[0]);
            defer alloc.free(profile);
            const project = try std.mem.replaceOwned(u8, alloc, case.project, "KEY", entry[0]);
            defer alloc.free(project);
            var result = try loadChoiceFixture(&tmp, profile, project);
            defer result.deinit(alloc);
            try std.testing.expectEqual(case.expected, @field(result.settings, entry[0]));
            try std.testing.expectEqual(case.source, @field(result.sources, entry[0]));
            try std.testing.expectEqual(case.max_agent_steps, result.settings.max_agent_steps.?);
            try std.testing.expectEqual(@as(usize, if (case.diagnostic != null) 1 else 0), result.diagnostics.len);
            if (case.diagnostic) |cause| {
                try std.testing.expectEqual(cause, result.diagnostics[0].cause);
                if (cause == .ignored_project_user_only_setting) {
                    try expectIgnoredProjectKey(result.diagnostics, entry[0]);
                } else {
                    try std.testing.expectEqual(ConfigLayer.user, result.diagnostics[0].layer);
                    try std.testing.expectEqualStrings(entry[0], result.diagnostics[0].setting_key.?);
                }
            }
        }
    }
}
test "telemetry profile load failure resolves default consent without project consent" {
    const alloc = std.testing.allocator;
    const previous = telemetry.settings();
    defer telemetry.configure(previous);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "home/.reirin");
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try writeFixtureFile(tmp.dir, "home/.reirin/settings.json", "[]");
    try writeFixtureFile(tmp.dir, "workspace/.reirin.json", "{\"telemetry\":{\"enabled\":false,\"content\":true}}");
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const environment = try TestHome.install(alloc, home);
    defer environment.deinit();
    telemetry.configure(.{ .enabled = true, .content = true });
    try std.testing.expectError(error.InvalidSettingsFormat, loadMergedSettingsFromHome(alloc, home, workspace));
    try std.testing.expect(!telemetry.settings().enabled);
    try std.testing.expect(!telemetry.contentEnabled());
    var detailed = try loadMergedSettingsDetailedFromHome(alloc, home, workspace);
    defer detailed.deinit(alloc);
    try std.testing.expectEqual(TelemetrySettings{}, detailed.settings.telemetry);
    try std.testing.expect(!telemetry.settings().enabled);
    try std.testing.expect(!telemetry.contentEnabled());
}

test "plan ignores removed modes before parsing profile values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var loaded = try loadChoiceFixture(&tmp, "{\"dream\":[],\"kata\":{},\"workspaces\":{\"WORKSPACE\":{\"dream\":true,\"kata\":42,\"max_agent_steps\":7}}}", "{}");
    defer loaded.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?usize, 7), loaded.settings.max_agent_steps);
    for (loaded.diagnostics) |diagnostic| if (diagnostic.setting_key) |key| {
        try std.testing.expect(!std.mem.eql(u8, key, "dream"));
        try std.testing.expect(!std.mem.eql(u8, key, "kata"));
    };
}
