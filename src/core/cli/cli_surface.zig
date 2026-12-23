const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const secret = @import("../auth/secret.zig");
const startup_config = @import("../host/engine/startup_config.zig");
const acp_runner = @import("acp_runner.zig");
const cli_ask = @import("cli_ask.zig");
const cli_replay = @import("cli_replay.zig");
const provider_args = @import("provider_args.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const collections = @import("../shared/collections.zig");
const config_runtime = @import("../config/config_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const model_provider = @import("../config/model_provider.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const doctor_runtime = @import("doctor_runtime.zig");
const computer_status = @import("../computer/status.zig");
const model_catalog = @import("../providers/model_catalog.zig");
const cli_model_catalog = @import("../providers/gateway_provider.zig");
const provider_set = @import("../providers/provider_set.zig");
const execution_process_provider = @import("../execution/process_provider.zig");
const github_publish = @import("../github/github_publish.zig");
const github_workflows = @import("../github/github_workflows.zig");
const host = @import("../hosts/host.zig");
const output_contracts = @import("../output/output_contracts.zig");
const prompt_policy = @import("../config/prompt_policy.zig");
const session_store = @import("../session/session_store.zig");
const session_store_paths = @import("../session/session_store_paths.zig");
const subagent_resume_admission = @import("../subagent/resume_admission.zig");
const usage_report = @import("../session/usage_report.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const types = @import("../shared/types.zig");
const context_contract = @import("../workspace/context_contract.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mcp_command_provider = @import("../mcp/command_provider.zig");
const mcp_health = @import("../mcp/health.zig");
const project_config = @import("../mcp/project_config.zig");
const mcp_runtime = @import("../mcp/mcp_runtime.zig");
const text_utils = @import("../shared/text_utils.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const workspace_commands = @import("../workspace/workspace_commands.zig");
const usage_cli_runtime = @import("usage_cli_runtime.zig");
const timing_report = @import("../workspace/timing_report.zig");
const i18n = @import("../i18n/i18n.zig");
const localized_text = @import("../i18n/localized_text.zig");
const messages = @import("../i18n/messages/cli.zig");
const update_messages = @import("../i18n/messages/app_commands.zig");
const command_messages = @import("../i18n/messages/commands.zig");
const crew_collector = @import("../crew/collector.zig");
const crew_live = @import("../crew/live.zig");
const crew_snapshot = @import("../crew/snapshot.zig");
const daemon_cli = @import("../daemon/cli.zig");
const DebugOptions = @import("../app/debug_options.zig").DebugOptions;
const update = @import("../update/update.zig");

const Allocator = std.mem.Allocator;
const CommandCatalog = command_specs.TopLevelRegistry;
const TopLevelKind = command_specs.TopLevelKind;

pub const Command = union(enum) {
    interactive,
    help,
    ask: []const [:0]const u8,
    acp: []const [:0]const u8,
    pr: []const [:0]const u8,
    issue: []const [:0]const u8,
    status: []const [:0]const u8,
    update: []const [:0]const u8,
    computer: []const [:0]const u8,
    daemon: []const [:0]const u8,
    permissions: []const [:0]const u8,
    mcp: []const [:0]const u8,
    models: []const [:0]const u8,
    provider: []const [:0]const u8,
    doctor: []const [:0]const u8,
    diagnostics: []const [:0]const u8,
    session: []const [:0]const u8,
    sessions: []const [:0]const u8,
    resume_session: ResumeInvocation,
    usage: []const [:0]const u8,
    replay: []const [:0]const u8,
    workspace: []const [:0]const u8,
    unknown: []const u8,
};

const ResumeInvocation = struct {
    args: []const [:0]const u8,
    top_level_alias: bool = false,
};

// The one resume alias that asks which session to open. Every other spelling
// names its target, so it resumes without a prompt.
const resume_picker_alias = "-r";

pub const ResumeTarget = union(enum) {
    remembered,
    pick,
    last,
    id: []u8,

    pub fn deinit(self: *ResumeTarget, alloc: Allocator) void {
        switch (self.*) {
            .remembered, .pick, .last => {},
            .id => |value| mem_utils.free(alloc, value),
        }
        self.* = undefined;
    }
};

pub const LaunchModifiers = struct {
    context_limit_overrides: []config_runtime.context_limits.Override = &.{},
    additional_directories: [][]u8 = &.{},
    saved_directories_suppressed: bool = false,
    provider_override: ?model_provider.ProviderId = null,
    model_override: ?[]u8 = null,
    effort_override: ?types.ReasoningEffort = null,
    fast_override: ?bool = null,
    output_style_override: ?config_runtime.output_style.Style = null,
    language_override: ?config_runtime.i18n.Language = null,

    pub fn deinit(self: *LaunchModifiers, alloc: Allocator) void {
        mem_utils.free(alloc, self.context_limit_overrides);
        for (self.additional_directories) |path| mem_utils.free(alloc, path);
        mem_utils.free(alloc, self.additional_directories);
        if (self.model_override) |model| mem_utils.free(alloc, model);
        self.* = .{};
    }

    pub fn hasWorkspaceModifiers(self: LaunchModifiers) bool {
        return self.additional_directories.len > 0 or self.saved_directories_suppressed;
    }

    pub fn hasModelOverrides(self: LaunchModifiers) bool {
        return self.provider_override != null or self.model_override != null or
            self.effort_override != null or self.fast_override != null or
            self.output_style_override != null or self.language_override != null;
    }
};

pub const InteractiveLaunch = struct {
    requested_resume: ?ResumeTarget = null,
    modifiers: LaunchModifiers = .{},
    debug_options: DebugOptions = .{},

    pub fn deinit(self: *InteractiveLaunch, alloc: Allocator) void {
        if (self.requested_resume) |*target| target.deinit(alloc);
        self.modifiers.deinit(alloc);
        self.* = undefined;
    }
};

pub const RunResult = union(enum) {
    interactive: InteractiveLaunch,
    handled_success,
    handled_failure,
    handled_exit: u8,
};

pub const Config = struct {
    version: []const u8 = "",
    auth_mode: credentials.AuthMode = .local,
    debug_options: DebugOptions = .{},
    command_catalog: CommandCatalog,
    default_agent_step_limit: usize,
    models_path: []const u8,
    gateway_retry_count: usize,
    provider_set: provider_set.Set,
    process_provider: execution_process_provider.Provider = execution_process_provider.unavailable_provider,
    url_opener: host.UrlOpener,
    prompt_policy: prompt_policy.Policy,
    skill_root_policy: skill_contract.RootPolicy,
    ignored_list_entries: []const []const u8,
    max_list_entries: usize,
    max_read_file_bytes: usize,
    max_read_file_lines: usize,
    max_read_file_line_len: usize,
    max_command_output_bytes: usize,
    max_tool_result_bytes: usize,
    context_registry: context_contract.Registry,
    mode_registry: mode_registry.Registry,
    tool_set: tool_set_contract.ToolSet,
    inspect_mcp_profile_config: mcp_contract.InspectProfileConfigFn,
    inspect_mcp_local_config: mcp_health.InspectLocalConfigFn =
        mcp_health.inspectLocalConfigUnavailable,
    load_mcp_runtime: mcp_runtime.LoadRuntimeFn,
    add_mcp_profile_server: mcp_command_provider.AddProfileServerFn =
        mcp_command_provider.addProfileServerUnavailable,
    remove_mcp_profile_server: mcp_command_provider.RemoveProfileServerFn =
        mcp_command_provider.removeProfileServerUnavailable,
    acp_runner: acp_runner.Runner,
};

const LocalSurfaceOptions = struct {
    format: output_contracts.OutputFormat = .text,
};

const UpdateOptions = struct {
    format: output_contracts.OutputFormat = .text,
    check_only: bool = false,
    yes: bool = false,
};

const SessionListOptions = struct {
    format: output_contracts.OutputFormat = .text,
    scope: session_store.SessionListScope = .current_workspace,
    limit: usize = session_store.session_list_default_limit,
    continuation: ?session_store.ResumableSessionContinuation = null,
};

const UsageOptions = struct {
    format: output_contracts.OutputFormat = .text,
    scope: usage_report.Scope = .days_30,
};

const WorkspaceOptions = struct {
    format: output_contracts.OutputFormat = .text,
    action: ?workspace_commands.Action = null,
};

const SessionDetailTarget = union(enum) {
    last,
    id: []u8,

    fn deinit(self: *SessionDetailTarget, alloc: Allocator) void {
        switch (self.*) {
            .last => {},
            .id => |value| mem_utils.free(alloc, value),
        }
        self.* = undefined;
    }
};

const SessionDetailOptions = struct {
    format: output_contracts.OutputFormat = .text,
    target: ?SessionDetailTarget = null,

    fn deinit(self: *SessionDetailOptions, alloc: Allocator) void {
        if (self.target) |*target| target.deinit(alloc);
        self.* = undefined;
    }
};

const SessionRecoveryOptions = struct {
    format: output_contracts.OutputFormat = .text,
    session_id: []u8,

    fn deinit(self: *SessionRecoveryOptions, alloc: Allocator) void {
        mem_utils.free(alloc, self.session_id);
        self.* = undefined;
    }
};

const AcpOptions = struct {
    model: ?[]const u8 = null,
    log_file: ?[]const u8 = null,
    permission_mode: ?types.PermissionMode = null,
};

const WorkflowOptions = struct {
    auto_permission: bool,
    create: bool,
    context: []u8,

    fn deinit(self: WorkflowOptions, alloc: Allocator) void {
        mem_utils.free(alloc, self.context);
    }
};

const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;
const LoadStartupStateFn = *const fn (Allocator, usize) anyerror!startup_config.StartupState;
const LoadStartupStatusFn = *const fn (Allocator, usize) anyerror!startup_config.StartupStatus;
const LoadCatalogStartupStateWithAuthModeFn = *const fn (Allocator, usize, credentials.AuthMode, ?model_provider.ProviderId) anyerror!startup_config.StartupState;
const LoadStartupStatusWithAuthModeFn = *const fn (Allocator, usize, credentials.AuthMode) anyerror!startup_config.StartupStatus;
const GetenvFn = *const fn (?*anyopaque, []const u8) ?[]const u8;
const LoadPresentationLanguageFn = *const fn (Allocator) anyerror!?i18n.Language;
const RunDeps = struct {
    locale: i18n.Locale = .en,
    language_override: ?i18n.Language = null,
    stdout_ctx: ?*anyopaque = null,
    stderr_ctx: ?*anyopaque = null,
    env_ctx: ?*anyopaque = null,
    write_stdout: WriteFn = writeRealStdout,
    write_stderr: WriteFn = writeRealStderr,
    stdin_is_tty: *const fn () bool = stdinIsTty,
    /// Columns of the stdout terminal, or null when stdout is not a terminal.
    stdout_terminal_columns: *const fn () ?usize = stdoutTerminalColumns,
    /// Width usage errors wrap at: the stderr terminal, else 80.
    stderr_columns: *const fn () usize = command_specs.stderrUsageColumns,
    load_startup_state: LoadStartupStateFn = startup_config.loadStartupState,
    load_startup_state_without_credentials: LoadStartupStateFn = startup_config.loadStartupStateWithoutCredentials,
    load_startup_status: LoadStartupStatusFn = startup_config.loadStartupStatus,
    load_catalog_startup_state_with_auth_mode: LoadCatalogStartupStateWithAuthModeFn = startup_config.loadCatalogStartupStateWithAuthMode,
    load_startup_status_with_auth_mode: LoadStartupStatusWithAuthModeFn = startup_config.loadStartupStatusWithAuthMode,
    load_presentation_language: LoadPresentationLanguageFn = loadPresentationLanguage,
    getenv: GetenvFn = getenvDefault,
};

const GlobalLaunchArgs = struct {
    remaining: []const [:0]const u8,
    modifiers: LaunchModifiers = .{},

    fn deinit(self: *GlobalLaunchArgs, alloc: Allocator) void {
        self.modifiers.deinit(alloc);
        self.* = undefined;
    }

    fn takeModifiers(self: *GlobalLaunchArgs) LaunchModifiers {
        const result = self.modifiers;
        self.modifiers = .{};
        return result;
    }
};

const GlobalValueFlag = enum {
    @"context-limit",
    @"add-dir",
    provider,
    model,
    effort,
    @"reply-style",
    language,
};

const GlobalValueOption = struct {
    flag: GlobalValueFlag,
    /// Set only for the `--name=value` spelling; `--name value` leaves it null.
    inline_value: ?[]const u8,
};

fn globalValueOption(arg: []const u8) ?GlobalValueOption {
    if (!std.mem.startsWith(u8, arg, "--")) return null;
    const equals = std.mem.findScalar(u8, arg, '=');
    const flag = std.meta.stringToEnum(GlobalValueFlag, arg[2 .. equals orelse arg.len]) orelse return null;
    return .{ .flag = flag, .inline_value = if (equals) |at| arg[at + 1 ..] else null };
}

fn parseGlobalLaunchArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
) !GlobalLaunchArgs {
    var overrides: std.ArrayList(config_runtime.context_limits.Override) = .empty;
    errdefer overrides.deinit(alloc);
    var directories: std.ArrayList([]u8) = .empty;
    errdefer {
        for (directories.items) |path| mem_utils.free(alloc, path);
        directories.deinit(alloc);
    }
    var suppress_saved = false;
    var provider_override: ?model_provider.ProviderId = null;
    var model_override: ?[]u8 = null;
    errdefer if (model_override) |model| mem_utils.free(alloc, model);
    var effort_override: ?types.ReasoningEffort = null;
    var fast_override: ?bool = null;
    var output_style_override: ?config_runtime.output_style.Style = null;
    var language_override: ?config_runtime.i18n.Language = null;

    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (globalValueOption(arg)) |option| {
            var value: ?[]const u8 = option.inline_value;
            if (value == null) {
                index += 1;
                if (index < args.len) value = args[index];
            }
            switch (option.flag) {
                .@"context-limit" => try overrides.append(alloc, try config_runtime.context_limits.parseOverride(value orelse return error.MissingContextLimitValue)),
                .@"add-dir" => {
                    const path = value orelse return error.MissingAddDirectoryValue;
                    if (path.len == 0) return error.MissingAddDirectoryValue;
                    try directories.append(alloc, try mem_utils.dupe(alloc, path));
                },
                .provider => provider_override = model_provider.parse(value orelse return error.MissingProviderValue) orelse
                    return error.InvalidProviderValue,
                .model => {
                    const model = std.mem.trim(u8, value orelse return error.MissingModelValue, " \t\r\n");
                    if (model.len == 0) return error.MissingModelValue;
                    const owned_model = try mem_utils.dupe(alloc, model);
                    if (model_override) |old| mem_utils.free(alloc, old);
                    model_override = owned_model;
                },
                .effort => effort_override = types.ReasoningEffort.parse(value orelse return error.MissingEffortValue) orelse
                    return error.InvalidEffortValue,
                .@"reply-style" => output_style_override = config_runtime.output_style.Style.parse(value orelse return error.MissingOutputStyleValue) orelse
                    return error.InvalidOutputStyleValue,
                .language => language_override = config_runtime.i18n.Language.parse(value orelse return error.MissingLanguageValue) orelse
                    return error.InvalidLanguageValue,
            }
        } else if (std.mem.eql(u8, arg, "--no-additional-dirs")) {
            if (suppress_saved) return error.DuplicateAdditionalDirectorySuppression;
            suppress_saved = true;
        } else if (std.mem.eql(u8, arg, "--fast") or std.mem.eql(u8, arg, "--no-fast")) {
            const enabled = std.mem.eql(u8, arg, "--fast");
            if (fast_override != null and fast_override.? != enabled)
                return error.ConflictingFastFlags;
            fast_override = enabled;
        } else {
            break;
        }
    }

    const override_slice = try overrides.toOwnedSlice(alloc);
    errdefer mem_utils.free(alloc, override_slice);
    const directory_slice = try directories.toOwnedSlice(alloc);
    return .{
        .remaining = args[index..],
        .modifiers = .{
            .context_limit_overrides = override_slice,
            .additional_directories = directory_slice,
            .saved_directories_suppressed = suppress_saved,
            .provider_override = provider_override,
            .model_override = model_override,
            .effort_override = effort_override,
            .fast_override = fast_override,
            .output_style_override = output_style_override,
            .language_override = language_override,
        },
    };
}

/// Returns the command that follows the supported global launch modifiers.
/// Startup uses this same surface to select the full runtime configuration
/// before the allocating parser runs.
pub fn commandAfterGlobalLaunchArgs(args: []const [:0]const u8) ?[]const u8 {
    const remaining = argsAfterGlobalLaunchArgs(args);
    return if (remaining.len > 0) remaining[0] else null;
}

pub fn argsAfterGlobalLaunchArgs(args: []const [:0]const u8) []const [:0]const u8 {
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (globalValueOption(arg)) |option| {
            if (option.inline_value == null) {
                index += 1;
                if (index >= args.len) return &.{};
            }
        } else if (!std.mem.eql(u8, arg, "--no-additional-dirs") and
            !std.mem.eql(u8, arg, "--fast") and
            !std.mem.eql(u8, arg, "--no-fast"))
        {
            return args[index..];
        }
    }
    return &.{};
}

/// Select disk-free telemetry before profile loading or background startup.
/// Interactive and ACP admission enable persistence only after accepting a
/// terminal or activating a native writable session, respectively.
pub fn configureTelemetry(args: []const [:0]const u8, command_catalog: CommandCatalog) void {
    const effective_args = argsAfterGlobalLaunchArgs(args);
    const ephemeral = if (topLevelHelpRequest(command_catalog, effective_args) != null) true else switch (parse(command_catalog, effective_args)) {
        .ask => |rest| cli_ask.noSaveRequested(rest),
        .interactive, .resume_session, .acp, .help, .unknown, .status, .update, .models, .doctor, .diagnostics, .sessions, .usage, .replay, .permissions => true,
        .session => |rest| rest.len == 0 or !std.mem.eql(u8, rest[0], "recover"),
        else => false,
    };
    telemetry.setEphemeral(ephemeral);
}

fn globalLanguageOverride(args: []const [:0]const u8) ?i18n.Language {
    const prefix_len = args.len - argsAfterGlobalLaunchArgs(args).len;
    var language: ?i18n.Language = null;
    var index: usize = 0;
    while (index < prefix_len) : (index += 1) {
        const option = globalValueOption(args[index]) orelse continue;
        var value: ?[]const u8 = option.inline_value;
        if (value == null) {
            index += 1;
            if (index < prefix_len) value = args[index];
        }
        if (option.flag != .language) continue;
        if (value) |text| language = i18n.Language.parse(text) orelse language;
    }
    return language;
}

fn helpLanguageOverride(args: []const [:0]const u8) ?i18n.Language {
    var language: ?i18n.Language = null;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.startsWith(u8, arg, "--language=")) {
            if (i18n.Language.parse(arg["--language=".len..])) |value| language = value;
        } else if (std.mem.eql(u8, arg, "--language")) {
            index += 1;
            if (index < args.len) {
                if (i18n.Language.parse(args[index])) |value| language = value;
            }
        } else {
            // Option values are data, including values that look like flags.
            for ([_][]const u8{ "--context-limit", "--add-dir", "--provider", "--model", "--effort", "--reply-style", "--system", "--image", "--resume", "--resume-id", "--timeout", "--deadline", "--log-file", "--protocol", "--base-url", "--auth", "--period", "--limit", "--cursor", "--id", "--golden", "--frames-dir" }) |flag| {
                if (std.mem.eql(u8, arg, flag)) {
                    index += 1;
                    break;
                }
            }
        }
    }
    return language;
}

pub fn parse(command_catalog: CommandCatalog, args: []const [:0]const u8) Command {
    @setRuntimeSafety(false);
    if (args.len == 0) return .interactive;

    const command = args[0];
    if (command.len == 0) return .{ .unknown = command };
    switch (command[0]) {
        '-', 'h' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .help)) return .help;
            if (command_specs.matchesTopLevel(command_catalog, command, .@"resume")) {
                return .{ .resume_session = .{
                    .args = args,
                    .top_level_alias = true,
                } };
            }
        },
        'a' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .ask)) return .{ .ask = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .acp)) return .{ .acp = args[1..] };
        },
        'c' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .computer)) return .{ .computer = args[1..] };
        },
        'd' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .daemon)) return .{ .daemon = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .doctor)) return .{ .doctor = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .diagnostics)) return .{ .diagnostics = args[1..] };
        },
        'i' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .issue)) return .{ .issue = args[1..] };
        },
        'm' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .mcp)) return .{ .mcp = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .models)) return .{ .models = args[1..] };
        },
        'p' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .pr)) return .{ .pr = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .permissions)) return .{ .permissions = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .provider)) return .{ .provider = args[1..] };
        },
        'r' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .@"resume")) return .{ .resume_session = .{ .args = args[1..] } };
            if (command_specs.matchesTopLevel(command_catalog, command, .replay)) return .{ .replay = args[1..] };
        },
        's' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .status)) return .{ .status = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .sessions)) return .{ .sessions = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .session)) {
                if (args.len > 1 and std.mem.eql(u8, args[1], "resume")) {
                    return .{ .resume_session = .{ .args = args[2..] } };
                }
                return .{ .session = args[1..] };
            }
        },
        'u' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .usage)) return .{ .usage = args[1..] };
            if (command_specs.matchesTopLevel(command_catalog, command, .update)) return .{ .update = args[1..] };
        },
        'w' => {
            if (command_specs.matchesTopLevel(command_catalog, command, .workspace)) return .{ .workspace = args[1..] };
        },
        else => {},
    }
    return .{ .unknown = command };
}

pub const NonInteractiveLaunch = struct {
    global_args: GlobalLaunchArgs,
    effective_args: []const [:0]const u8,
    command: Command,

    pub fn deinit(self: *NonInteractiveLaunch, alloc: Allocator) void {
        self.global_args.deinit(alloc);
        self.* = undefined;
    }
};

pub const InteractiveLaunchParseResult = union(enum) {
    interactive: InteractiveLaunch,
    noninteractive: NonInteractiveLaunch,
};

/// Parses the shared interactive launch language without dispatching commands.
/// Returned launch values own their allocations and must be deinitialized.
pub fn parseInteractiveLaunch(
    alloc: Allocator,
    args: []const [:0]const u8,
    command_catalog: CommandCatalog,
) !InteractiveLaunchParseResult {
    var global_args = try parseGlobalLaunchArgs(alloc, args);
    errdefer global_args.deinit(alloc);
    const effective_args = global_args.remaining;

    if (effective_args.len == 0) {
        return .{ .interactive = .{ .modifiers = global_args.takeModifiers() } };
    }

    const command = parse(command_catalog, effective_args);
    if (topLevelHelpRequest(command_catalog, effective_args) != null) {
        return .{ .noninteractive = .{
            .global_args = global_args,
            .effective_args = effective_args,
            .command = command,
        } };
    }
    switch (command) {
        .interactive => return .{ .interactive = .{
            .modifiers = global_args.takeModifiers(),
        } },
        .resume_session => |invocation| {
            const target = try parseResumeArgs(
                alloc,
                invocation.args,
                invocation.top_level_alias,
            );
            return .{ .interactive = .{
                .requested_resume = target,
                .modifiers = global_args.takeModifiers(),
            } };
        },
        else => return .{ .noninteractive = .{
            .global_args = global_args,
            .effective_args = effective_args,
            .command = command,
        } },
    }
}

/// Detects `reirin <subcommand> --help` / `-h` and returns the subcommand kind so the
/// caller can render command-specific help. Top-level `reirin --help`/`reirin help` are
/// handled separately and intentionally excluded here.
fn topLevelHelpRequest(command_catalog: CommandCatalog, args: []const [:0]const u8) ?TopLevelKind {
    if (args.len < 2) return null;
    const kind = command_specs.topLevelKindFromToken(command_catalog, args[0]) orelse return null;
    if (kind == .help) return null;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return kind;
    }
    return null;
}

pub fn runIfRequested(alloc: Allocator, args: []const [:0]const u8, cfg: Config) !RunResult {
    return runIfRequestedWithDeps(alloc, args, cfg, .{});
}

fn writeProviderActivationError(alloc: Allocator, deps: RunDeps, detail: []const u8) !void {
    const message = try std.fmt.allocPrint(alloc, "reirin provider: {s}\n", .{detail});
    defer mem_utils.free(alloc, message);
    try writeStderr(deps, message);
}

/// Selects a configured provider. Only a missing profile default may be seeded.
fn activateProviderSelection(
    alloc: Allocator,
    initial_deps: RunDeps,
    target: model_provider.ProviderId,
) !bool {
    var deps = initial_deps;
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer mem_utils.free(alloc, workspace_root);
    var settings = config_runtime.loadMergedSettings(alloc, workspace_root) catch |err| {
        try writeProviderActivationError(alloc, deps, messages.text(deps.locale, .settings_load));
        telemetry.log(.err, "config", .{}, "provider selection settings load failed err={s}", .{@errorName(err)});
        return false;
    };
    defer settings.deinit(alloc);
    deps.locale = localeFromSettings(deps, settings.language);

    const bound = target.bind(settings.providers orelse .{}) catch {
        const detail = try messages.allocFormat(alloc, deps.locale, .provider_undefined, .{target.label()});
        defer mem_utils.free(alloc, detail);
        try writeProviderActivationError(alloc, deps, detail);
        return false;
    };
    const default_model = config_runtime.defaultModel(&settings, bound);
    if (default_model == null) {
        const model = config_runtime.discoverAndSaveProviderDefault(alloc, settings.providers.?.get(bound.label()).?, io_mod.getenv("HOME")) catch |err| {
            if (err == error.OutOfMemory) return err;
            const detail = providerDiscoveryMessage(err, deps.locale) orelse messages.text(deps.locale, .provider_save);
            try writeProviderActivationError(alloc, deps, detail);
            return false;
        };
        alloc.free(model);
    }
    const attempt = config_runtime.attemptUserPreferences(alloc, .{
        .provider = bound,
        .fallback_model = if (default_model) |model| .{ .provider = bound, .model = model } else null,
    });
    switch (attempt) {
        .failure => |err| {
            telemetry.log(.err, "config", .{}, "provider selection persistence failed err={s}", .{@errorName(err)});
            try writeProviderActivationError(alloc, deps, messages.text(deps.locale, .provider_save));
            return false;
        },
        .outcome => {},
    }
    const message = try messages.allocFormat(alloc, deps.locale, .provider_selected, .{bound.label()});
    defer mem_utils.free(alloc, message);
    try writeStdout(deps, message);
    return true;
}

fn runProviderAddition(alloc: Allocator, args: []const [:0]const u8, deps: RunDeps) !RunResult {
    const parsed = provider_args.parse_add(args) catch |err| {
        try writeProviderAdditionFailure(alloc, deps, err, provider_args.wants_json(args));
        return .handled_failure;
    };
    const api_key: ?[]u8 = if (parsed.api_key_stdin) blk: {
        var read_buf: [1024]u8 = undefined;
        var reader = std.Io.File.stdin().reader(io_mod.getIo(), &read_buf);
        defer std.crypto.secureZero(u8, @volatileCast(read_buf[0..]));
        break :blk provider_args.read_stdin_key(alloc, &reader.interface) catch |err| {
            try writeProviderAdditionFailure(alloc, deps, err, parsed.json);
            return .handled_failure;
        };
    } else null;
    defer if (api_key) |key| secret.zeroAndFree(alloc, key);
    var prepared = config_runtime.prepareProviderAddition(alloc, parsed.addition, api_key) catch |err| {
        try writeProviderAdditionFailure(alloc, deps, err, parsed.json);
        return .handled_failure;
    };
    defer prepared.deinit(alloc);
    prepared.save(alloc, api_key) catch |err| {
        try writeProviderAdditionFailure(alloc, deps, err, parsed.json);
        return .handled_failure;
    };
    const format: output_contracts.OutputFormat = if (parsed.json) .json else .text;
    const text = try (output_contracts.ProviderAdditionSnapshot{ .locale = deps.locale, .addition = prepared.addition }).render(alloc, format);
    defer mem_utils.free(alloc, text);
    try writeFormattedOutput(deps, text, format);
    return .handled_success;
}

fn writeProviderAdditionFailure(alloc: Allocator, deps: RunDeps, err: anyerror, json: bool) !void {
    const locale: i18n.Locale = if (json) .en else deps.locale;
    const message = providerDiscoveryMessage(err, locale) orelse provider_args.error_message(err, locale) orelse switch (err) {
        error.ProviderAlreadyExists => messages.text(locale, .provider_exists),
        error.SettingsCommitIndeterminate => messages.text(locale, .provider_indeterminate),
        error.SettingsCommitFailed => messages.text(locale, .provider_commit),
        error.HomeNotSet => messages.text(locale, .provider_home),
        error.PrivateStatePermissionsUnsupported, error.DurablePathUnsafe => messages.text(locale, .provider_private),
        error.LockBusy, error.ProviderKeyStoreTooLarge, error.InvalidProviderKeyStore => messages.text(locale, .provider_key_store),
        error.AccessDenied => messages.text(locale, .provider_denied),
        error.InvalidSettingsFormat, error.InvalidJson, error.DuplicateField, error.InvalidObject, error.UnknownField, error.MissingField => messages.text(locale, .provider_invalid_settings),
        else => messages.text(locale, .provider_add_failed),
    };
    if (json) return writeJsonCommandFailure(alloc, deps, "provider", @errorName(err), message);
    var buffer: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try out.print("reirin provider add: {s}\n", .{message});
    if (provider_args.error_message(err, locale) != null) {
        try command_specs.writeUsageHint(&out, deps.locale, "provider", command_specs.provider_add_usage, deps.stderr_columns());
    }
    try writeStderr(deps, out.buffered());
}

fn providerDiscoveryMessage(err: anyerror, locale: i18n.Locale) ?[]const u8 {
    return @import("../i18n/messages/app_settings.zig").modelDiscoveryMessage(locale, err);
}

/// Startup failures a model command reports as configuration guidance.
fn startupFailureMessage(err: anyerror, locale: i18n.Locale) ?[]const u8 {
    return switch (err) {
        error.NoProviderConfigured => messages.text(locale, .no_provider),
        error.ConfiguredModelNotSelected => messages.text(locale, .missing_model),
        error.UnknownConfiguredProvider => messages.text(locale, .selected_undefined),
        else => providerDiscoveryMessage(err, locale),
    };
}

fn runIfRequestedWithDeps(alloc: Allocator, args: []const [:0]const u8, initial_cfg: Config, initial_deps: RunDeps) !RunResult {
    const previous_ephemeral = if (builtin.is_test) @import("../telemetry/consent.zig").isEphemeral() else false;
    defer if (builtin.is_test) telemetry.setEphemeral(previous_ephemeral);
    configureTelemetry(args, initial_cfg.command_catalog);
    var deps = initial_deps;
    deps.language_override = globalLanguageOverride(args);
    deps.locale = localeFromEnvironment(deps, deps.language_override);
    var cfg = initial_cfg;
    cfg.command_catalog.locale = deps.locale;
    const parsed_launch = parseInteractiveLaunch(alloc, args, cfg.command_catalog) catch |err| {
        if (err == error.InvalidResumeArgs) {
            try writeTopLevelUsage(cfg.command_catalog, deps, .@"resume");
            return .handled_failure;
        }
        var writer: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&writer);
        if (globalLaunchErrorMessage(err, deps.locale)) |message| {
            try writer.writer.print("reirin: {s}\n", .{message});
        } else {
            try messages.format(&writer.writer, deps.locale, .invalid_global, .{@errorName(err)});
        }
        try command_messages.format(&writer.writer, deps.locale, .usage_top_level_pointer, .{});
        try writeStderr(deps, writer.written());
        return .handled_failure;
    };
    switch (parsed_launch) {
        .interactive => |value| {
            var launch = value;
            launch.debug_options = cfg.debug_options;
            try writeMcpProfileWarningIfPresent(alloc, cfg, deps);
            return .{ .interactive = launch };
        },
        .noninteractive => |value| {
            var noninteractive = value;
            defer noninteractive.deinit(alloc);
            return runNonInteractiveWithDeps(alloc, &noninteractive, cfg, deps);
        },
    }
}

fn runNonInteractiveWithDeps(
    alloc: Allocator,
    parsed_launch: *NonInteractiveLaunch,
    initial_cfg: Config,
    initial_deps: RunDeps,
) !RunResult {
    var deps = initial_deps;
    deps.language_override = parsed_launch.global_args.modifiers.language_override;
    deps.locale = localeFromEnvironment(deps, deps.language_override);
    var cfg = initial_cfg;
    cfg.command_catalog.locale = deps.locale;
    const global_args = &parsed_launch.global_args;
    const effective_args = parsed_launch.effective_args;
    const parsed_command = parsed_launch.command;

    if (global_args.modifiers.hasWorkspaceModifiers() and
        !commandSupportsWorkspaceModifiers(parsed_command))
    {
        try writeStderr(deps, messages.text(deps.locale, .workspace_modifiers));
        return .handled_failure;
    }

    var model_modifiers = global_args.modifiers;
    model_modifiers.language_override = null;
    if (model_modifiers.hasModelOverrides()) {
        try writeStderr(deps, messages.text(deps.locale, .model_modifiers));
        return .handled_failure;
    }

    if (isVersionFlag(effective_args[0])) {
        if (effective_args.len != 1) {
            try writeStderr(deps, messages.text(deps.locale, .version_usage));
            return .handled_failure;
        }
        try writeStdout(deps, cfg.version);
        try writeStdout(deps, "\n");
        return .handled_success;
    }

    if (topLevelHelpRequest(cfg.command_catalog, effective_args)) |kind| {
        if (helpLanguageOverride(effective_args[1..])) |language| {
            deps.locale = localeFromEnvironment(deps, language);
        }
        var catalog = cfg.command_catalog;
        catalog.locale = deps.locale;
        const layout = helpLayout(deps);
        const text = try command_specs.renderTopLevelCommandHelp(alloc, catalog, kind, layout.columns, layout.style);
        defer mem_utils.free(alloc, text);
        try writeStdout(deps, text);
        return .handled_success;
    }

    if (commandNeedsPresentationSettings(parsed_command) and deps.language_override == null) {
        deps.locale = localeFromSettings(deps, try deps.load_presentation_language(alloc));
        cfg.command_catalog.locale = deps.locale;
    }

    switch (parsed_command) {
        .interactive, .resume_session => unreachable,
        .help => {
            try writeTopLevelHelp(alloc, cfg.command_catalog, deps, cfg.version);
            return .handled_success;
        },
        .daemon => |rest| return if (try daemon_cli.run(alloc, rest, cfg.version, cfg.debug_options)) .handled_success else .handled_failure,
        .ask => |rest| {
            try writeMcpProfileWarningIfPresent(alloc, cfg, deps);
            var ask_cfg = workflowConfigWithLaunchModifiers(cfg, global_args.modifiers);
            ask_cfg.locale = deps.locale;
            const exit_code = try cli_ask.run(alloc, rest, ask_cfg, cfg.context_registry, cfg.tool_set);
            return if (exit_code == 0) .handled_success else .handled_failure;
        },
        .acp => |rest| {
            const acp_opts = parseAcpArgs(rest) catch {
                try writeTopLevelUsage(cfg.command_catalog, deps, .acp);
                return .handled_failure;
            };
            try cfg.acp_runner.run(alloc, .{
                .auth_mode = cfg.auth_mode,
                .debug_options = cfg.debug_options,
                .default_model = "",
                .default_agent_step_limit = cfg.default_agent_step_limit,
                .gateway_retry_count = cfg.gateway_retry_count,
                .gateway_chat_url = "",
                .gateway_models_path = cfg.models_path,
                .provider_set = cfg.provider_set,
                .process_provider = cfg.process_provider,
                .prompt_policy = cfg.prompt_policy,
                .ignored_list_entries = cfg.ignored_list_entries,
                .max_list_entries = cfg.max_list_entries,
                .max_read_file_bytes = cfg.max_read_file_bytes,
                .max_read_file_lines = cfg.max_read_file_lines,
                .max_read_file_line_len = cfg.max_read_file_line_len,
                .max_command_output_bytes = cfg.max_command_output_bytes,
                .max_tool_result_bytes = cfg.max_tool_result_bytes,
                .context_registry = cfg.context_registry,
                .mode_registry = cfg.mode_registry,
                .context_limit_overrides = global_args.modifiers.context_limit_overrides,
                .additional_directories = global_args.modifiers.additional_directories,
                .saved_directories_suppressed = global_args.modifiers.saved_directories_suppressed,
                .model_override = acp_opts.model,
                .log_file = acp_opts.log_file,
                .launch = .{ .permission_mode = acp_opts.permission_mode },
                .locale = if (deps.language_override != null) @tagName(deps.locale) else null,
            });
            return .handled_success;
        },
        .pr => |rest| return runGithubWorkflow(alloc, rest, cfg, global_args.modifiers, deps, .pull_request),
        .issue => |rest| return runGithubWorkflow(alloc, rest, cfg, global_args.modifiers, deps, .issue),
        .provider => |rest| {
            if (provider_args.is_add(rest)) return runProviderAddition(alloc, rest[1..], deps);
            if (rest.len != 1) {
                try writeTopLevelUsage(cfg.command_catalog, deps, .provider);
                return .handled_failure;
            }
            const target = model_provider.parse(rest[0]) orelse {
                try writeStderr(deps, messages.text(deps.locale, .provider_expected));
                return .handled_failure;
            };
            return if (try activateProviderSelection(alloc, deps, target))
                .handled_success
            else
                .handled_failure;
        },
        .update => |rest| return runUpdate(alloc, rest, cfg.command_catalog, deps),
        .status => |rest| {
            const opts = parseLocalSurfaceArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .status, "status", err, rest);
                return .handled_failure;
            };
            var startup = if (cfg.auth_mode == .host_managed)
                try deps.load_startup_status_with_auth_mode(
                    alloc,
                    cfg.default_agent_step_limit,
                    cfg.auth_mode,
                )
            else
                try deps.load_startup_status(alloc, cfg.default_agent_step_limit);
            defer startup.deinit(alloc);
            deps.locale = if (deps.language_override != null) deps.locale else startup.locale;
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);
            var mcp_inspection = try cfg.inspect_mcp_local_config(
                alloc,
                startup.workspace_root,
            );
            defer mcp_inspection.deinit(alloc);

            var snapshot = statusSnapshotFromStartup(startup, mcp_inspection.profile_diagnostic);
            snapshot.locale = deps.locale;
            snapshot.mcp = localMcpView(&mcp_inspection, deps.locale);
            snapshot.provider_endpoint = startup.provider_endpoint;
            if (opts.format == .json) {
                try writeSnapshotJsonLine(alloc, deps, snapshot, 1024);
                return .handled_success;
            }
            const localized_issues = try localizedMcpIssueMessages(alloc, &mcp_inspection, deps.locale);
            defer mcp_contract.freeOwnedStrings(alloc, localized_issues);
            snapshot.mcp.?.localized_configuration_issues = localized_issues;

            const text = try snapshot.render(alloc, opts.format);
            defer mem_utils.free(alloc, text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .computer => |rest| {
            const opts = parseComputerArgs(rest) catch |err| {
                const operation = if (rest.len > 0) std.meta.stringToEnum(computer_status.Operation, rest[0]) orelse .status else .status;
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .computer, computerKind(operation), err, rest);
                return .handled_failure;
            };
            var collected: computer_status.Collected = undefined;
            executeComputer(alloc, opts, null, null, &collected) catch |err| {
                try writeComputerFailure(alloc, deps, opts, err);
                return .handled_failure;
            };
            defer collected.deinit(alloc);
            const snapshot: output_contracts.ComputerStatusSnapshot = .{ .locale = deps.locale, .snapshot = collected.snapshot };
            const text = try snapshot.render(alloc, opts.format);
            defer alloc.free(text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .permissions => |rest| {
            const opts = parseLocalSurfaceArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .permissions, "permissions", err, rest);
                return .handled_failure;
            };
            var startup = try deps.load_startup_state_without_credentials(alloc, cfg.default_agent_step_limit);
            defer startup.deinit(alloc);
            deps.locale = startupLocale(deps, startup);
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);

            const text = try (output_contracts.PermissionsSnapshot{
                .locale = deps.locale,
                .workspace_root = startup.workspace_root,
                .mode = startup.permission_mode,
                .full_access_acknowledged = startup.yolo_acknowledged,
                .grants = &.{},
                .rules = startup.permission_rules,
                .runtime_grants_available = false,
            }).render(alloc, opts.format);
            defer mem_utils.free(alloc, text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .mcp => |rest| {
            return runTopLevelMcp(alloc, rest, cfg, deps);
        },
        .models => |rest| {
            const opts = parseLocalSurfaceArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .models, "models", err, rest);
                return .handled_failure;
            };

            var startup = (if (cfg.auth_mode == .host_managed)
                deps.load_catalog_startup_state_with_auth_mode(
                    alloc,
                    cfg.default_agent_step_limit,
                    cfg.auth_mode,
                    null,
                )
            else
                deps.load_startup_state(alloc, cfg.default_agent_step_limit)) catch |err| {
                const message = startupFailureMessage(err, deps.locale) orelse return err;
                try writeStderrLine(deps, "reirin models: ", message);
                return .handled_failure;
            };
            defer startup.deinit(alloc);
            deps.locale = startupLocale(deps, startup);
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);

            const catalog_access = startup.modelCatalogAccess();
            var available_providers = cfg.provider_set;
            available_providers.definitions = startup.configured_providers.definitions;
            const catalog_provider = available_providers.select(startup.provider).cli_model_catalog orelse {
                try writeStderr(deps, messages.text(deps.locale, .models_no_catalog));
                return .handled_failure;
            };
            const loaded = switch (catalog_provider.fetch(alloc, .{
                .access = catalog_access,
                .endpoint = cfg.models_path,
            })) {
                .loaded => |loaded| loaded,
                .failure => |failure| {
                    const error_name = @errorName(failure.failure.asError());
                    const message_locale: i18n.Locale = if (opts.format == .json) .en else deps.locale;
                    const message = try messages.allocFormat(
                        alloc,
                        message_locale,
                        .models_failed,
                        .{catalogFailureDetail(failure.failure, message_locale)},
                    );
                    defer mem_utils.free(alloc, message);
                    if (opts.format == .json) {
                        try writeJsonCommandFailure(
                            alloc,
                            deps,
                            "models",
                            error_name,
                            message,
                        );
                    } else {
                        try writeStderrLine(deps, "reirin models: ", message);
                    }
                    return .handled_failure;
                },
            };
            var ids = loaded.ids;
            defer collections.freeStringList(alloc, &ids);
            var details = loaded.details;
            defer model_catalog.freeModelCatalog(alloc, &details);

            const text = try (output_contracts.ModelListSnapshot{
                .locale = deps.locale,
                .ids = ids.items,
                .details = if (details.items.len == ids.items.len) details.items else &.{},
                .provider = startup.provider,
                .private_models_hidden = loaded.provenance.access.private_models_may_be_hidden,
                .public_only_reason = loaded.provenance.access.public_only_reason,
            }).render(alloc, opts.format);
            defer mem_utils.free(alloc, text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .doctor => |rest| {
            const opts = parseLocalSurfaceArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .doctor, "doctor", err, rest);
                return .handled_failure;
            };

            const workspace_root = try io_mod.realpathAlloc(alloc, ".");
            defer mem_utils.free(alloc, workspace_root);
            var mcp_inspection = try cfg.inspect_mcp_local_config(
                alloc,
                workspace_root,
            );
            defer mcp_inspection.deinit(alloc);
            var snapshot = try doctor_runtime.collect(
                alloc,
                cfg.default_agent_step_limit,
                mcp_inspection.profile_diagnostic,
                deps.language_override,
            );
            defer snapshot.deinit(alloc);

            var output_snapshot = doctorSnapshotFromRuntime(snapshot);
            output_snapshot.mcp = localMcpView(&mcp_inspection, snapshot.locale);
            if (opts.format == .json) {
                try writeSnapshotJsonLine(alloc, deps, output_snapshot, 4096);
                return .handled_success;
            }
            const localized_issues = try localizedMcpIssueMessages(alloc, &mcp_inspection, snapshot.locale);
            defer mcp_contract.freeOwnedStrings(alloc, localized_issues);
            output_snapshot.mcp.?.localized_configuration_issues = localized_issues;

            const text = try output_snapshot.render(alloc, opts.format);
            defer mem_utils.free(alloc, text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .session => |rest| {
            if (rest.len > 0 and std.mem.eql(u8, rest[0], "recover")) {
                var recovery = parseSessionRecoveryArgs(
                    alloc,
                    rest[1..],
                ) catch |err| {
                    try writeUsageOrJsonError(
                        alloc,
                        cfg.command_catalog,
                        deps,
                        .session,
                        "session",
                        err,
                        rest[1..],
                    );
                    return .handled_failure;
                };
                defer recovery.deinit(alloc);

                const workspace_root = try io_mod.realpathAlloc(alloc, ".");
                defer mem_utils.free(alloc, workspace_root);
                var store = session_store.Store.init(
                    alloc,
                    workspace_root,
                ) catch |err| {
                    try writeLookupFailure(
                        alloc,
                        deps,
                        "session",
                        err,
                        recovery.format,
                    );
                    return .handled_failure;
                };
                defer store.deinit(alloc);
                var result = store.recoverSessionCopy(
                    alloc,
                    recovery.session_id,
                    .{},
                ) catch |err| {
                    try writeLookupFailure(
                        alloc,
                        deps,
                        "session",
                        err,
                        recovery.format,
                    );
                    return .handled_failure;
                };
                defer result.deinit(alloc);

                const text = try (output_contracts.SessionRecoverySnapshot{
                    .locale = deps.locale,
                    .result = result,
                }).render(alloc, recovery.format);
                defer mem_utils.free(alloc, text);
                try writeFormattedOutput(deps, text, recovery.format);
                return if (result.status == .recovered)
                    .handled_success
                else
                    .handled_failure;
            }

            var opts = parseSessionDetailArgs(alloc, rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .session, "session", err, rest);
                return .handled_failure;
            };
            defer opts.deinit(alloc);

            const target = opts.target orelse {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .session, "session", error.InvalidSessionDetailArgs, rest);
                return .handled_failure;
            };

            const workspace_root = try io_mod.realpathAlloc(alloc, ".");
            defer mem_utils.free(alloc, workspace_root);

            var store = session_store.Store.initReadOnly(alloc, workspace_root) catch |err| {
                try writeLookupFailure(alloc, deps, "session", err, opts.format);
                return .handled_failure;
            };
            defer store.deinit(alloc);

            switch (target) {
                .last => {
                    var summary = subagent_resume_admission.latestVisibleWorkspaceSummary(
                        store,
                        alloc,
                    ) catch |err| {
                        try writeLookupFailure(alloc, deps, "session", err, opts.format);
                        return .handled_failure;
                    };
                    defer summary.deinit(alloc);

                    const text = try (output_contracts.SessionSummarySnapshot{
                        .locale = deps.locale,
                        .summary = summary,
                    }).render(alloc, opts.format);
                    defer mem_utils.free(alloc, text);
                    try writeFormattedOutput(deps, text, opts.format);
                    return .handled_success;
                },
                .id => |id| {
                    var detail = subagent_resume_admission.loadVisibleReadOnlyDetail(
                        store,
                        alloc,
                        id,
                        .{},
                    ) catch |err| {
                        try writeSessionDetailFailure(
                            alloc,
                            deps,
                            id,
                            err,
                            opts.format,
                        );
                        return .handled_failure;
                    };
                    defer detail.deinit(alloc);

                    const text = try (output_contracts.SessionDetailSnapshot{
                        .locale = deps.locale,
                        .detail = detail,
                    }).render(alloc, opts.format);
                    defer mem_utils.free(alloc, text);
                    try writeFormattedOutput(deps, text, opts.format);
                    return .handled_success;
                },
            }
        },
        .sessions => |rest| {
            const opts = parseSessionListArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .sessions, "sessions", err, rest);
                return .handled_failure;
            };

            const workspace_root = try io_mod.realpathAlloc(alloc, ".");
            defer mem_utils.free(alloc, workspace_root);

            var store = session_store.Store.initReadOnly(alloc, workspace_root) catch |err| {
                try writeLookupFailure(alloc, deps, "sessions", err, opts.format);
                return .handled_failure;
            };
            defer store.deinit(alloc);

            var page = try subagent_resume_admission.listVisiblePage(
                store,
                alloc,
                opts.scope,
                opts.continuation,
                opts.limit,
            );
            defer page.deinit(alloc);
            const next_cursor = if (page.has_more and page.summaries.items.len > 0)
                try formatSessionListCursor(
                    alloc,
                    page.summaries.items[page.summaries.items.len - 1],
                )
            else
                null;
            defer if (next_cursor) |cursor| mem_utils.free(alloc, cursor);

            const text = try (output_contracts.SessionListSnapshot{
                .locale = deps.locale,
                .sessions = page.summaries.items,
                .has_more = page.has_more,
                .next_cursor = next_cursor,
                .skipped_invalid = page.skipped_invalid,
                .all_workspaces = opts.scope == .all_workspaces,
            }).render(alloc, opts.format);
            defer mem_utils.free(alloc, text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .workspace => |rest| {
            const opts = parseWorkspaceArgs(rest) catch |err| {
                try writeWorkspaceCommandError(alloc, cfg.command_catalog, deps, rest, err);
                return .handled_failure;
            };
            var startup = deps.load_startup_state_without_credentials(
                alloc,
                cfg.default_agent_step_limit,
            ) catch |err| {
                try writeWorkspaceCommandError(alloc, cfg.command_catalog, deps, rest, err);
                return .handled_failure;
            };
            defer startup.deinit(alloc);
            deps.locale = startupLocale(deps, startup);
            try writeConfigDiagnostics(alloc, deps, startup.config_diagnostics);

            if (opts.action == null) {
                var snapshot = output_contracts.WorkspaceSnapshot.fromAccess(
                    startup.workspace_root,
                    &startup.workspace_access,
                );
                snapshot.locale = deps.locale;
                const text = try snapshot.render(alloc, opts.format);
                defer mem_utils.free(alloc, text);
                try writeFormattedOutput(deps, text, opts.format);
                return .handled_success;
            }

            var failure_phase: workspace_commands.FailurePhase = .stage;
            var result = workspace_commands.execute(
                alloc,
                startup.workspace_root,
                &startup.workspace_access,
                opts.action.?,
                &failure_phase,
            ) catch |err| {
                try writeWorkspaceCommandError(alloc, cfg.command_catalog, deps, rest, err);
                return .handled_failure;
            };
            defer result.deinit(alloc);

            switch (result) {
                .updated => |updated| {
                    var snapshot = output_contracts.WorkspaceSnapshot.fromAccess(startup.workspace_root, &updated.access);
                    snapshot.locale = deps.locale;
                    snapshot.mutation = updated.mutation;
                    const text = try snapshot.render(alloc, opts.format);
                    defer mem_utils.free(alloc, text);
                    try writeFormattedOutput(deps, text, opts.format);
                    return .handled_success;
                },
                .indeterminate => |reconciliation| {
                    try writeWorkspaceIndeterminateError(alloc, deps, rest, reconciliation);
                    return .handled_failure;
                },
            }
        },
        .usage => |rest| {
            const opts = parseUsageArgs(rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .usage, "usage", err, rest);
                return .handled_failure;
            };
            const home = deps.getenv(deps.env_ctx, "HOME") orelse {
                try writeUsageCommandFailure(
                    alloc,
                    deps,
                    error.HomeNotSet,
                    opts.format,
                );
                return .handled_failure;
            };
            var report = usage_cli_runtime.collect(
                alloc,
                home,
                opts.scope,
                @max(io_mod.milliTimestamp(), 0),
            ) catch |err| {
                try writeUsageCommandFailure(alloc, deps, err, opts.format);
                return .handled_failure;
            };
            defer report.deinit(alloc);
            const text = try (output_contracts.UsageSnapshot{
                .locale = deps.locale,
                .report = &report,
            }).render(alloc, opts.format);
            defer mem_utils.free(alloc, text);
            try writeFormattedOutput(deps, text, opts.format);
            return .handled_success;
        },
        .diagnostics => |rest| {
            var opts = parseSessionDetailArgs(alloc, rest) catch |err| {
                try writeUsageOrJsonError(alloc, cfg.command_catalog, deps, .diagnostics, "diagnostics", err, rest);
                return .handled_failure;
            };
            defer opts.deinit(alloc);
            return runDiagnostics(alloc, deps, opts);
        },
        .replay => |rest| {
            const exit_code = try cli_replay.run(alloc, rest, deps.locale);
            return if (exit_code == 0) .handled_success else .handled_failure;
        },
        .unknown => |command| {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinitWriter(&out);
            try messages.format(&out.writer, deps.locale, .unknown_command, .{command});
            try command_messages.format(&out.writer, deps.locale, .usage_top_level_pointer, .{});
            try writeStderr(deps, out.written());
            return error.UnknownCliCommand;
        },
    }
}

fn runUpdate(alloc: Allocator, args: []const [:0]const u8, catalog: CommandCatalog, deps: RunDeps) !RunResult {
    var snapshot: output_contracts.UpdateSnapshot = .{
        .locale = deps.locale,
        .current_version = update.currentVersion(),
        .status = .@"error",
    };
    const opts = parseUpdateArgs(args) catch |err| {
        const format: output_contracts.OutputFormat = if (argsContainJson(args)) .json else .text;
        try writeUpdateFailure(alloc, deps, snapshot, format, err);
        if (format == .text) try writeTopLevelUsage(catalog, deps, .update);
        return .handled_failure;
    };
    if (!opts.check_only and !opts.yes and (opts.format == .json or !deps.stdin_is_tty())) {
        try writeUpdateFailure(alloc, deps, snapshot, opts.format, error.ConfirmationRequired);
        return .handled_failure;
    }

    var cancel = std.atomic.Value(bool).init(false);
    var release = update.check(alloc, &cancel) catch |err| {
        try writeUpdateFailure(alloc, deps, snapshot, opts.format, err);
        return .handled_failure;
    };
    defer release.deinit();
    snapshot.nightly_version = &release.version;
    snapshot.available = release.available;
    snapshot.status = if (release.available) .available else .up_to_date;
    if (opts.check_only or !release.available) {
        try writeUpdateSnapshot(alloc, deps, snapshot, opts.format);
        return .handled_success;
    }

    if (!opts.yes) {
        const confirmed = promptUpdate(alloc, deps, &release.version) catch |err| {
            try writeUpdateFailure(alloc, deps, snapshot, opts.format, err);
            return .handled_failure;
        };
        if (!confirmed) {
            snapshot.status = .declined;
            try writeUpdateSnapshot(alloc, deps, snapshot, opts.format);
            return .handled_success;
        }
    }

    update.install(alloc, &release, &cancel, null) catch |err| {
        try writeUpdateFailure(alloc, deps, snapshot, opts.format, err);
        return .handled_failure;
    };
    snapshot.status = .installed;
    try writeUpdateSnapshot(alloc, deps, snapshot, opts.format);
    return .handled_success;
}

fn writeUpdateSnapshot(alloc: Allocator, deps: RunDeps, snapshot: output_contracts.UpdateSnapshot, format: output_contracts.OutputFormat) !void {
    const text = try snapshot.render(alloc, format);
    defer alloc.free(text);
    if (format == .text and snapshot.status == .@"error") {
        return writeStderr(deps, text);
    }
    try writeFormattedOutput(deps, text, format);
}

fn writeUpdateFailure(alloc: Allocator, deps: RunDeps, initial: output_contracts.UpdateSnapshot, format: output_contracts.OutputFormat, err: anyerror) !void {
    var snapshot = initial;
    snapshot.locale = if (format == .json) .en else deps.locale;
    snapshot.status = .@"error";
    snapshot.code = @errorName(err);
    var owned_reason: ?[]u8 = null;
    defer if (owned_reason) |reason| alloc.free(reason);
    snapshot.error_message = switch (err) {
        error.ConfirmationRequired => messages.text(snapshot.locale, .update_confirmation_required),
        error.PermissionDenied, error.AccessDenied, error.ReadOnlyFileSystem => messages.text(snapshot.locale, .update_error_permission),
        error.ChecksumMismatch => messages.text(snapshot.locale, .update_error_checksum),
        error.UnsupportedPlatform => messages.text(snapshot.locale, .update_error_platform),
        error.RollbackFailed => messages.text(snapshot.locale, .update_error_rollback),
        error.RecoveryRequired => update_messages.text(snapshot.locale, .update_recovery_required),
        error.UpdateInProgress => update_messages.text(snapshot.locale, .update_busy),
        else => blk: {
            owned_reason = try messages.allocFormat(alloc, snapshot.locale, .update_error_generic, .{@errorName(err)});
            break :blk owned_reason.?;
        },
    };
    try writeUpdateSnapshot(alloc, deps, snapshot, format);
}

fn stdinIsTty() bool {
    return std.Io.File.stdin().isTty(io_mod.getIo()) catch false;
}

fn promptUpdate(alloc: Allocator, deps: RunDeps, version: []const u8) !bool {
    const prompt = try messages.allocFormat(alloc, deps.locale, .update_prompt, .{version});
    defer alloc.free(prompt);
    try writeStderr(deps, prompt);
    var buffer: [64]u8 = undefined;
    var reader = std.Io.File.stdin().reader(io_mod.getIo(), &buffer);
    const answer = try reader.interface.takeDelimiter('\n') orelse return false;
    const trimmed = std.mem.trim(u8, answer, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "y") or std.ascii.eqlIgnoreCase(trimmed, "yes");
}

fn writeTopLevelHelp(alloc: Allocator, command_catalog: CommandCatalog, deps: RunDeps, version: []const u8) !void {
    var localized_catalog = command_catalog;
    localized_catalog.locale = deps.locale;
    const layout = helpLayout(deps);
    const text = try command_specs.renderTopLevelHelpWithStyle(alloc, localized_catalog, layout.columns, version, layout.style);
    defer mem_utils.free(alloc, text);
    try writeStdout(deps, text);
}

const HelpLayout = struct { columns: usize, style: command_specs.HelpStyle };

/// Help follows the fast path's rules (`topLevelHelpStyle` in main.zig): the
/// terminal width and styling when stdout is a terminal, otherwise `COLUMNS`
/// or 80 cells, plain whenever `NO_COLOR` is set or `TERM=dumb`.
fn helpLayout(deps: RunDeps) HelpLayout {
    const terminal_columns = deps.stdout_terminal_columns();
    const no_color = deps.getenv(deps.env_ctx, "NO_COLOR") != null;
    const dumb = if (deps.getenv(deps.env_ctx, "TERM")) |term| std.mem.eql(u8, term, "dumb") else false;
    const env_columns = if (deps.getenv(deps.env_ctx, "COLUMNS")) |value|
        std.fmt.parseUnsigned(usize, std.mem.trim(u8, value, " \t"), 10) catch null
    else
        null;
    return .{
        .columns = terminal_columns orelse env_columns orelse command_specs.top_level_help_default_width,
        .style = if (terminal_columns != null and !no_color and !dumb) .ansi else .plain,
    };
}

fn stdoutTerminalColumns() ?usize {
    if (comptime builtin.os.tag == .windows or !builtin.link_libc) return null;
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const req: c_int = @intCast(std.c.T.IOCGWINSZ);
    if (std.c.ioctl(std.posix.STDOUT_FILENO, req, &ws) == -1 or ws.col == 0) return null;
    return ws.col;
}

fn runGithubWorkflow(
    alloc: Allocator,
    args: []const [:0]const u8,
    cfg: Config,
    launch_modifiers: LaunchModifiers,
    initial_deps: RunDeps,
    workflow: github_workflows.Workflow,
) !RunResult {
    var deps = initial_deps;
    const opts = try parseWorkflowArgs(alloc, args);
    defer opts.deinit(alloc);

    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer mem_utils.free(alloc, workspace_root);
    var settings = try config_runtime.loadMergedSettings(alloc, workspace_root);
    defer settings.deinit(alloc);
    deps.locale = localeFromSettings(deps, settings.language);

    const prompt = switch (workflow) {
        .pull_request => github_workflows.buildPrompt(alloc, workflow, types.ConversationLanguage.default(), opts.context) catch |err| switch (err) {
            error.NotGitRepository => {
                try writeStderr(deps, messages.text(deps.locale, .pr_repository));
                return .handled_failure;
            },
            else => return err,
        },
        .issue => try github_workflows.buildPrompt(alloc, workflow, types.ConversationLanguage.default(), opts.context),
    };
    defer mem_utils.free(alloc, prompt);

    var workflow_cfg = workflowConfigWithLaunchModifiers(cfg, launch_modifiers);
    workflow_cfg.locale = deps.locale;
    if (!opts.create) {
        const exit_code = try cli_ask.runPrompt(alloc, prompt, opts.auto_permission, workflow_cfg, cfg.context_registry, cfg.tool_set);
        return if (exit_code == 0) .handled_success else .handled_failure;
    }

    const run_result = try cli_ask.runPromptCapture(alloc, prompt, opts.auto_permission, workflow_cfg, cfg.context_registry, cfg.tool_set);
    defer run_result.deinit(alloc);
    if (run_result.exit_code != 0) return .handled_failure;

    const draft = github_publish.parseDraft(alloc, run_result.assistant_output) catch {
        try writeStderr(deps, switch (workflow) {
            .pull_request => messages.text(deps.locale, .pr_parse),
            .issue => messages.text(deps.locale, .issue_parse),
        });
        return .handled_failure;
    };
    defer draft.deinit(alloc);

    const published = try github_publish.publish(alloc, switch (workflow) {
        .pull_request => .pull_request,
        .issue => .issue,
    }, draft);
    defer published.deinit(alloc);
    if (!published.ok) {
        try writeStderr(deps, switch (workflow) {
            .pull_request => "reirin pr: ",
            .issue => "reirin issue: ",
        });
        try writeStderr(deps, published.text);
        try writeStderr(deps, "\n");
        return .handled_failure;
    }
    try writeStdout(deps, published.text);
    try writeStdout(deps, "\n");
    return .handled_success;
}

fn writeStdout(deps: RunDeps, text: []const u8) !void {
    try deps.write_stdout(deps.stdout_ctx, text);
}

fn writeStderr(deps: RunDeps, text: []const u8) !void {
    try deps.write_stderr(deps.stderr_ctx, text);
}

fn writeStderrLine(deps: RunDeps, prefix: []const u8, message: []const u8) !void {
    try writeStderr(deps, prefix);
    try writeStderr(deps, message);
    try writeStderr(deps, "\n");
}

fn writeConfigDiagnostics(
    alloc: Allocator,
    deps: RunDeps,
    diagnostics: []const config_runtime.ConfigDiagnostic,
) !void {
    for (diagnostics) |diagnostic| {
        var notice_writer: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&notice_writer);
        try messages.format(
            &notice_writer.writer,
            deps.locale,
            .config_diagnostic,
            .{ config_runtime.configLayerLabel(diagnostic.layer, deps.locale), config_runtime.diagnosticCauseLabel(diagnostic.cause, deps.locale) },
        );
        try config_runtime.writeDiagnosticMetadataLocalized(&notice_writer.writer, diagnostic, deps.locale);
        try notice_writer.writer.writeByte('\n');
        const notice = try notice_writer.toOwnedSlice();
        defer mem_utils.free(alloc, notice);
        try writeStderr(deps, notice);
    }
}

fn writeFormattedOutput(deps: RunDeps, text: []const u8, format: output_contracts.OutputFormat) !void {
    switch (format) {
        .text => try writeStdout(deps, text),
        .json => try writeJsonLine(deps, text),
    }
}

fn writeJsonLine(deps: RunDeps, text: []const u8) !void {
    @setRuntimeSafety(false);
    var buf: [4096]u8 = undefined;
    if (text.len < buf.len) {
        @memcpy(buf[0..text.len], text);
        buf[text.len] = '\n';
        return writeStdout(deps, buf[0 .. text.len + 1]);
    }

    try writeStdout(deps, text);
    try writeStdout(deps, "\n");
}

/// Writes one JSON line, rendering into a stack buffer first so a small
/// snapshot does not allocate.
fn writeSnapshotJsonLine(alloc: Allocator, deps: RunDeps, snapshot: anytype, comptime stack_bytes: usize) !void {
    var buffer: [stack_bytes]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    snapshot.writeJson(&writer) catch |err| switch (err) {
        error.WriteFailed => {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinitWriter(&out);
            try snapshot.writeJson(&out.writer);
            return writeJsonLine(deps, out.writer.buffered());
        },
    };
    try writeJsonLine(deps, writer.buffered());
}

fn statusSnapshotFromStartup(
    startup: startup_config.StartupStatus,
    mcp_config_diagnostic: mcp_contract.ProfileConfigDiagnostic,
) output_contracts.StatusSnapshot {
    return .{
        .locale = startup.locale,
        .model = startup.selected_model,
        .version = @import("build_options").version,
        .provider = startup.provider,
        .auth = startup.auth,
        .connected_providers = startup.connected_providers,
        .auth_help = startup.auth.missingHelp(),
        .permission_mode = startup.permission_mode,
        .workspace_root = startup.workspace_root,
        .history_turns = 0,
        .session_permission_grants = 0,
        .agent_step_limit = startup.agent_step_limit,
        .mcp_config_error = switch (mcp_config_diagnostic) {
            .clear, .warning => null,
            .failed => |err| @errorName(err),
        },
        .mcp_config_warning = switch (mcp_config_diagnostic) {
            .warning => |warning| warning,
            .clear, .failed => null,
        },
    };
}

fn doctorSnapshotFromRuntime(snapshot: doctor_runtime.Snapshot) output_contracts.DoctorSnapshot {
    return .{
        .locale = snapshot.locale,
        .workspace_root = snapshot.workspace_root,
        .model = snapshot.model,
        .provider = snapshot.provider,
        .auth = snapshot.auth,
        .permission_mode = snapshot.permission_mode,
        .agent_step_limit = snapshot.agent_step_limit,
        .checks = snapshot.checks,
    };
}

fn writeRealStdout(_: ?*anyopaque, text: []const u8) !void {
    if (comptime builtin.os.tag != .windows) {
        return writeFdAll(std.posix.STDOUT_FILENO, text);
    }
    try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text);
}

fn writeRealStderr(_: ?*anyopaque, text: []const u8) !void {
    if (comptime builtin.os.tag != .windows) {
        return writeFdAll(std.posix.STDERR_FILENO, text);
    }
    try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
}

fn writeFdAll(fd: std.posix.fd_t, text: []const u8) !void {
    @setRuntimeSafety(false);
    var remaining = text;
    while (remaining.len > 0) {
        const written = std.c.write(fd, remaining.ptr, remaining.len);
        if (written <= 0) return error.WriteFailed;
        remaining = remaining[@intCast(written)..];
    }
}

fn getenvDefault(_: ?*anyopaque, key: []const u8) ?[]const u8 {
    return io_mod.getenv(key);
}

fn localeFromEnvironment(deps: RunDeps, language: ?i18n.Language) i18n.Locale {
    const selected = language orelse .auto;
    return i18n.resolve_environment(selected, deps.getenv(deps.env_ctx, "LC_ALL"), deps.getenv(deps.env_ctx, "LC_MESSAGES"), deps.getenv(deps.env_ctx, "LANG"));
}

// Commands with a startup/settings load reuse that load's locale. The remaining
// local commands need only the merged profile/workspace presentation preference,
// never credentials or a selected model. Help bypasses this path entirely.
fn commandNeedsPresentationSettings(command: Command) bool {
    return switch (command) {
        .computer, .update, .session, .sessions, .usage, .diagnostics, .replay, .unknown => true,
        .provider => |args| provider_args.is_add(args) or args.len != 1,
        .mcp => |args| args.len > 0 and
            !std.mem.eql(u8, args[0], "list") and
            !std.mem.eql(u8, args[0], "auth") and
            !std.mem.eql(u8, args[0], "logout"),
        else => false,
    };
}

fn loadPresentationLanguage(alloc: Allocator) !?i18n.Language {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer mem_utils.free(alloc, workspace_root);
    return config_runtime.loadPresentationLanguage(alloc, workspace_root);
}

fn startupLocale(deps: RunDeps, startup: anytype) i18n.Locale {
    return if (deps.language_override) |language| language.locale(startup.auto_locale) else startup.locale;
}

fn localeFromSettings(deps: RunDeps, language: ?i18n.Language) i18n.Locale {
    return localeFromEnvironment(deps, deps.language_override orelse language);
}

fn writeTopLevelUsage(command_catalog: CommandCatalog, deps: RunDeps, kind: TopLevelKind) !void {
    var buffer: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try command_specs.writeUsageError(&out, deps.locale, command_specs.topLevelToken(command_catalog, kind), command_specs.topLevelUsage(command_catalog, kind), deps.stderr_columns());
    try writeStderr(deps, out.buffered());
}

/// An mcp subcommand misuse names the subcommand's own usage, then points at
/// `reirin mcp --help` for the full list.
fn writeMcpUsage(deps: RunDeps, usage: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    try command_specs.writeUsageError(&out, deps.locale, "mcp", usage, deps.stderr_columns());
    try writeStderr(deps, out.buffered());
}

const McpCommandRuntime = struct {
    startup: startup_config.StartupState,
    runtime: ?*mcp_runtime.McpRuntime,

    fn deinit(self: *McpCommandRuntime, alloc: Allocator) void {
        if (self.runtime) |runtime| {
            runtime.deinit();
            alloc.destroy(runtime);
        }
        self.startup.deinit(alloc);
        self.* = undefined;
    }
};

fn localMcpView(
    inspection: *const mcp_health.LocalConfigInspection,
    locale: i18n.Locale,
) output_contracts.McpLocalSnapshot {
    return .{
        .locale = locale,
        .servers = inspection.snapshot.servers,
        .configuration_issues = inspection.snapshot.configuration_issues,
        .inspection_error = inspection.inspection_error,
    };
}

/// Caller owns the returned display strings; canonical messages stay borrowed.
fn localizedMcpIssueMessages(
    alloc: Allocator,
    inspection: *const mcp_health.LocalConfigInspection,
    locale: i18n.Locale,
) Allocator.Error![]const []const u8 {
    const issues = inspection.snapshot.configuration_issues;
    if (locale == .en or issues.len == 0) return &.{};
    const localized = try alloc.alloc([]const u8, issues.len);
    errdefer mem_utils.free(alloc, localized);
    var initialized: usize = 0;
    errdefer for (localized[0..initialized]) |message| mem_utils.free(alloc, message);
    for (issues, localized) |issue, *message| {
        message.* = try issue.displayMessage(alloc, locale);
        initialized += 1;
    }
    return localized;
}

fn loadMcpCommandRuntime(
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
) !McpCommandRuntime {
    var startup = try deps.load_startup_state_without_credentials(
        alloc,
        cfg.default_agent_step_limit,
    );
    errdefer startup.deinit(alloc);
    const runtime = try cfg.load_mcp_runtime(
        alloc,
        startup.workspace_root,
        .{ .form = true, .url = true },
    );
    return .{ .startup = startup, .runtime = runtime };
}

fn runTopLevelMcp(
    alloc: Allocator,
    rest: []const [:0]const u8,
    cfg: Config,
    initial_deps: RunDeps,
) !RunResult {
    var deps = initial_deps;
    if (rest.len == 0) {
        var catalog = cfg.command_catalog;
        catalog.locale = deps.locale;
        const layout = helpLayout(deps);
        const help = try command_specs.renderTopLevelCommandHelp(alloc, catalog, .mcp, layout.columns, layout.style);
        defer mem_utils.free(alloc, help);
        try writeStdout(deps, help);
        return .handled_success;
    }
    const operation = rest[0];
    if (std.mem.eql(u8, operation, "add")) {
        var tokens: std.ArrayList([]const u8) = .empty;
        defer tokens.deinit(alloc);
        try tokens.ensureTotalCapacity(alloc, rest.len - 1);
        for (rest[1..]) |token| tokens.appendAssumeCapacity(token);
        const intent = mcp_command_provider.parseAddIntent(tokens.items) catch |err| {
            if (err == error.McpAddUsage) {
                try writeMcpUsage(deps, "mcp add NAME COMMAND [ARGS...] | mcp add --transport http NAME URL");
            } else {
                try writeMcpOperationFailure(alloc, deps, "add", err);
            }
            return .handled_failure;
        };
        var result = cfg.add_mcp_profile_server(alloc, intent) catch |err| {
            try writeMcpOperationFailure(alloc, deps, "add", err);
            return .handled_failure;
        };
        defer result.deinit(alloc);
        if (result.warning) |warning| try writeMcpProfileWarning(alloc, deps, warning);
        const name = switch (intent) {
            .local => |local| local.name,
            .http => |http| http.name,
        };
        try writeMcpProfileMutationSuccess(
            alloc,
            deps,
            .mcp_saved,
            name,
            result.profile_path,
        );
        return .handled_success;
    }
    if (std.mem.eql(u8, operation, "trust")) {
        const action = parseTopLevelProjectMcpAction(rest[1..]) catch {
            try writeTopLevelUsage(cfg.command_catalog, deps, .mcp);
            return .handled_failure;
        };
        const workspace_root = io_mod.realpathAlloc(alloc, ".") catch |err| {
            try writeMcpOperationFailure(alloc, deps, "trust", err);
            return .handled_failure;
        };
        defer mem_utils.free(alloc, workspace_root);
        const attempt = config_runtime.attemptProjectMcpMutation(
            alloc,
            workspace_root,
            action,
        );
        switch (attempt) {
            .failure => |err| {
                try writeMcpOperationFailure(alloc, deps, "trust", err);
                return .handled_failure;
            },
            .outcome => {},
        }
        try writeMcpTrustSuccess(alloc, deps, workspace_root, action);
        return .handled_success;
    }
    if (std.mem.eql(u8, operation, "path")) {
        if (rest.len != 1) {
            try writeTopLevelUsage(cfg.command_catalog, deps, .mcp);
            return .handled_failure;
        }
        const home = deps.getenv(deps.env_ctx, "HOME") orelse {
            try writeMcpOperationFailure(alloc, deps, "path", error.HomeNotSet);
            return .handled_failure;
        };
        const path = try profile_paths.mcpConfigPath(alloc, home);
        defer mem_utils.free(alloc, path);
        var encoded_path = try text_utils.encodeTerminalSafe(alloc, path, 512);
        defer encoded_path.deinit(alloc);
        try writeStdout(deps, encoded_path.bytes);
        try writeStdout(deps, "\n");
        return .handled_success;
    }
    if (std.mem.eql(u8, operation, "remove")) {
        if (rest.len != 2 or rest[1].len == 0) {
            try writeTopLevelUsage(cfg.command_catalog, deps, .mcp);
            return .handled_failure;
        }
        var result = cfg.remove_mcp_profile_server(alloc, rest[1]) catch |err| {
            try writeMcpOperationFailure(alloc, deps, "remove", err);
            return .handled_failure;
        };
        defer result.deinit(alloc);
        if (result.warning) |warning| try writeMcpProfileWarning(alloc, deps, warning);
        if (!result.removed) {
            var encoded_name = try text_utils.encodeTerminalSafe(alloc, rest[1], 160);
            defer encoded_name.deinit(alloc);
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinitWriter(&out);
            try messages.format(
                &out.writer,
                deps.locale,
                .mcp_missing,
                .{encoded_name.bytes},
            );
            try writeStderr(deps, out.written());
            return .handled_failure;
        }
        try writeMcpProfileMutationSuccess(
            alloc,
            deps,
            .mcp_removed,
            rest[1],
            result.profile_path,
        );
        return .handled_success;
    }
    if (std.mem.eql(u8, operation, "list")) {
        const connect = rest.len == 2 and std.mem.eql(u8, rest[1], "--connect");
        if (rest.len != 1 and !connect) {
            try writeTopLevelUsage(cfg.command_catalog, deps, .mcp);
            return .handled_failure;
        }
        var loaded = loadMcpCommandRuntime(alloc, cfg, deps) catch |err| {
            try writeMcpOperationFailure(alloc, deps, "list", err);
            return .handled_failure;
        };
        defer loaded.deinit(alloc);
        deps.locale = startupLocale(deps, loaded.startup);
        try writeConfigDiagnostics(alloc, deps, loaded.startup.config_diagnostics);
        const listing = if (loaded.runtime) |runtime| listing: {
            if (connect) {
                runtime.connectAll(cfg.tool_set.registry);
            } else {
                try runtime.loadStoredCredentialsForHealthSnapshot();
            }
            break :listing try runtime.listServersAndToolsLocalized(alloc, deps.locale);
        } else try mem_utils.dupe(alloc, messages.text(deps.locale, .mcp_empty));
        defer mem_utils.free(alloc, listing);
        try writeStdout(deps, listing);
        return .handled_success;
    }
    if (std.mem.eql(u8, operation, "auth")) {
        if (rest.len != 2 or rest[1].len == 0) {
            try writeMcpUsage(deps, command_specs.mcp_auth_usage);
            return .handled_failure;
        }
        var loaded = loadMcpCommandRuntime(alloc, cfg, deps) catch |err| {
            try writeMcpOperationFailure(alloc, deps, "auth", err);
            return .handled_failure;
        };
        defer loaded.deinit(alloc);
        deps.locale = startupLocale(deps, loaded.startup);
        try writeConfigDiagnostics(alloc, deps, loaded.startup.config_diagnostics);
        const runtime = loaded.runtime orelse {
            try writeMcpOperationFailure(alloc, deps, "auth", error.McpServerNotFound);
            return .handled_failure;
        };
        var opener = McpCliAuthorization{ .opener = cfg.url_opener, .deps = deps, .no_open_browser = cfg.debug_options.no_open_browser };
        var result = runtime.authenticateServerLocalized(
            deps.locale,
            rest[1],
            &opener,
            openTopLevelMcpUrl,
        ) catch |err| {
            try writeMcpOperationFailure(alloc, deps, "auth", err);
            return .handled_failure;
        };
        defer result.deinit();
        switch (result) {
            .authenticated => |authenticated| {
                var encoded_name = try text_utils.encodeTerminalSafe(alloc, rest[1], 160);
                defer encoded_name.deinit(alloc);
                var out: std.Io.Writer.Allocating = .init(alloc);
                defer mem_utils.deinitWriter(&out);
                try messages.format(&out.writer, deps.locale, .mcp_authenticated, .{encoded_name.bytes});
                if (authenticated.repaired_entries > 0) {
                    try messages.format(
                        &out.writer,
                        deps.locale,
                        .mcp_repaired,
                        .{
                            authenticated.repaired_entries,
                            if (authenticated.repaired_entries == 1) messages.text(deps.locale, .entry) else messages.text(deps.locale, .entries),
                        },
                    );
                }
                try out.writer.writeByte('\n');
                try writeStdout(deps, out.written());
                return .handled_success;
            },
            .issuer_mismatch => {
                try writeMcpOperationFailure(
                    alloc,
                    deps,
                    "auth",
                    error.McpAuthorizationIssuerMismatch,
                );
                return .handled_failure;
            },
        }
    }
    if (std.mem.eql(u8, operation, "logout")) {
        if (rest.len != 2 or rest[1].len == 0) {
            try writeTopLevelUsage(cfg.command_catalog, deps, .mcp);
            return .handled_failure;
        }
        var loaded = loadMcpCommandRuntime(alloc, cfg, deps) catch |err| {
            try writeMcpOperationFailure(alloc, deps, "logout", err);
            return .handled_failure;
        };
        defer loaded.deinit(alloc);
        deps.locale = startupLocale(deps, loaded.startup);
        try writeConfigDiagnostics(alloc, deps, loaded.startup.config_diagnostics);
        const runtime = loaded.runtime orelse {
            try writeMcpOperationFailure(alloc, deps, "logout", error.McpServerNotFound);
            return .handled_failure;
        };
        const result = runtime.logoutServer(rest[1]) catch |err| {
            try writeMcpOperationFailure(alloc, deps, "logout", err);
            return .handled_failure;
        };
        var encoded_name = try text_utils.encodeTerminalSafe(alloc, rest[1], 160);
        defer encoded_name.deinit(alloc);
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&out);
        if (!result.removed) {
            try messages.format(
                &out.writer,
                deps.locale,
                .mcp_no_credentials,
                .{encoded_name.bytes},
            );
        } else if (result.local_only) {
            try messages.format(
                &out.writer,
                deps.locale,
                .mcp_logout_local,
                .{encoded_name.bytes},
            );
        } else if (result.revocation_failed) {
            try messages.format(
                &out.writer,
                deps.locale,
                .mcp_logout_failed,
                .{encoded_name.bytes},
            );
        } else {
            try messages.format(
                &out.writer,
                deps.locale,
                .mcp_logout,
                .{encoded_name.bytes},
            );
        }
        try writeStdout(deps, out.written());
        return .handled_success;
    }

    try writeTopLevelUsage(cfg.command_catalog, deps, .mcp);
    return .handled_failure;
}

fn parseTopLevelProjectMcpAction(
    args: []const [:0]const u8,
) error{InvalidProjectMcpTrustArgs}!project_config.ProjectMcpAction {
    if (args.len == 1 and std.mem.eql(u8, args[0], "approve-all")) return .approve_all;
    if (args.len == 1 and std.mem.eql(u8, args[0], "reset")) return .reset;
    if (args.len != 2 or args[1].len == 0) return error.InvalidProjectMcpTrustArgs;
    if (std.mem.eql(u8, args[0], "approve")) return .{ .approve = args[1] };
    if (std.mem.eql(u8, args[0], "reject")) return .{ .reject = args[1] };
    return error.InvalidProjectMcpTrustArgs;
}

fn writeMcpTrustSuccess(
    alloc: Allocator,
    deps: RunDeps,
    workspace_root: []const u8,
    action: project_config.ProjectMcpAction,
) !void {
    var encoded_root = try text_utils.encodeTerminalSafe(alloc, workspace_root, 512);
    defer encoded_root.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    switch (action) {
        .approve => |name| {
            var encoded_name = try text_utils.encodeTerminalSafe(alloc, name, 160);
            defer encoded_name.deinit(alloc);
            try messages.format(
                &out.writer,
                deps.locale,
                .mcp_approve,
                .{ encoded_name.bytes, encoded_root.bytes },
            );
        },
        .reject => |name| {
            var encoded_name = try text_utils.encodeTerminalSafe(alloc, name, 160);
            defer encoded_name.deinit(alloc);
            try messages.format(
                &out.writer,
                deps.locale,
                .mcp_reject,
                .{ encoded_name.bytes, encoded_root.bytes },
            );
        },
        .approve_all => try messages.format(
            &out.writer,
            deps.locale,
            .mcp_approve_all,
            .{encoded_root.bytes},
        ),
        .reset => try messages.format(
            &out.writer,
            deps.locale,
            .mcp_reset,
            .{encoded_root.bytes},
        ),
    }
    try writeStdout(deps, out.written());
}

const McpCliAuthorization = struct {
    opener: host.UrlOpener,
    deps: RunDeps,
    no_open_browser: bool,
};

fn openTopLevelMcpUrl(
    raw: ?*anyopaque,
    alloc: Allocator,
    url: []const u8,
) anyerror!bool {
    const presentation: *const McpCliAuthorization = @ptrCast(@alignCast(raw.?));
    var encoded_url = try text_utils.encodeTerminalSafe(alloc, url, std.math.maxInt(usize));
    defer encoded_url.deinit(alloc);
    try writeStdout(presentation.deps, messages.text(presentation.deps.locale, .mcp_url));
    try writeStdout(presentation.deps, encoded_url.bytes);
    try writeStdout(presentation.deps, messages.text(presentation.deps.locale, .mcp_wait));
    if (!presentation.no_open_browser) {
        _ = try presentation.opener.open(alloc, url);
    }
    return true;
}

fn writeMcpProfileMutationSuccess(
    alloc: Allocator,
    deps: RunDeps,
    comptime message: messages.Msg,
    name: []const u8,
    path: []const u8,
) !void {
    var encoded_name = try text_utils.encodeTerminalSafe(alloc, name, 160);
    defer encoded_name.deinit(alloc);
    var encoded_path = try text_utils.encodeTerminalSafe(alloc, path, 512);
    defer encoded_path.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try messages.format(&out.writer, deps.locale, message, .{ encoded_name.bytes, encoded_path.bytes });
    try writeStdout(deps, out.written());
}

fn writeMcpOperationFailure(
    alloc: Allocator,
    deps: RunDeps,
    operation: []const u8,
    err: anyerror,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try messages.format(
        &out.writer,
        deps.locale,
        .mcp_failed,
        .{ operation, @errorName(err) },
    );
    try writeStderr(deps, out.written());
}

fn writeMcpProfileWarningIfPresent(
    alloc: Allocator,
    cfg: Config,
    deps: RunDeps,
) !void {
    const diagnostic = try cfg.inspect_mcp_profile_config(alloc);
    const warning = switch (diagnostic) {
        .warning => |value| value,
        .clear, .failed => return,
    };
    try writeMcpProfileWarning(alloc, deps, warning);
}

fn writeMcpProfileWarning(
    alloc: Allocator,
    deps: RunDeps,
    warning: mcp_contract.ProfileConfigWarning,
) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try messages.format(
        &out.writer,
        deps.locale,
        .mcp_warning,
        .{@tagName(warning.cause)},
    );
    if (warning.key()) |key| {
        var encoded = try text_utils.encodeTerminalSafe(alloc, key, 128);
        defer encoded.deinit(alloc);
        try messages.format(&out.writer, deps.locale, .mcp_key, .{encoded.bytes});
    }
    try messages.format(
        &out.writer,
        deps.locale,
        .mcp_matches,
        .{warning.additional_matches},
    );
    try writeStderr(deps, out.written());
}

fn writeUsageOrJsonError(
    alloc: Allocator,
    command_catalog: CommandCatalog,
    deps: RunDeps,
    usage_kind: TopLevelKind,
    output_kind: []const u8,
    err: anyerror,
    args: anytype,
) !void {
    if (argsContainJson(args)) {
        try writeCommandFailure(alloc, deps, output_kind, err);
    } else {
        try writeTopLevelUsage(command_catalog, deps, usage_kind);
    }
}

/// Reads the selected telemetry log and renders its span summary. `last` picks
/// the latest saved session for this workspace, or the unsaved-run log when the
/// workspace has no saved session.
fn runDiagnostics(alloc: Allocator, deps: RunDeps, opts: SessionDetailOptions) !RunResult {
    const home = deps.getenv(deps.env_ctx, "HOME") orelse {
        try writeDiagnosticsFailure(alloc, deps, error.HomeNotSet, opts.format);
        return .handled_failure;
    };
    var latest: ?session_store.SessionSummary = null;
    defer if (latest) |*summary| summary.deinit(alloc);
    const session_id: ?[]const u8 = switch (opts.target orelse .last) {
        .id => |id| id,
        .last => blk: {
            const workspace_root = try io_mod.realpathAlloc(alloc, ".");
            defer mem_utils.free(alloc, workspace_root);
            var store = session_store.Store.initReadOnly(alloc, workspace_root) catch |err| {
                try writeDiagnosticsFailure(alloc, deps, err, opts.format);
                return .handled_failure;
            };
            defer store.deinit(alloc);
            latest = subagent_resume_admission.latestVisibleWorkspaceSummary(store, alloc) catch |err| switch (err) {
                error.NoSavedSessions => break :blk null,
                else => {
                    try writeDiagnosticsFailure(alloc, deps, err, opts.format);
                    return .handled_failure;
                },
            };
            break :blk latest.?.id;
        },
    };
    const path = if (session_id) |id| path: {
        const sessions = try profile_paths.sessionsDir(alloc, home);
        defer mem_utils.free(alloc, sessions);
        const dir = session_store_paths.sessionDirPath(alloc, sessions, id) catch |err| {
            try writeDiagnosticsFailure(alloc, deps, err, opts.format);
            return .handled_failure;
        };
        defer mem_utils.free(alloc, dir);
        break :path try std.fs.path.join(alloc, &.{ dir, "logs", "telemetry.jsonl" });
    } else path: {
        const logs = try profile_paths.logsDir(alloc, home);
        defer mem_utils.free(alloc, logs);
        break :path try std.fs.path.join(alloc, &.{ logs, "telemetry.jsonl" });
    };
    defer mem_utils.free(alloc, path);

    var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{}) catch |err| {
        try writeDiagnosticsFailure(alloc, deps, if (err == error.FileNotFound) error.NoTimingRecorded else err, opts.format);
        return .handled_failure;
    };
    defer file.close(io_mod.getIo());
    const bytes = io_mod.readFileToEnd(alloc, &file, timing_report.max_file_bytes) catch |err| {
        try writeDiagnosticsFailure(alloc, deps, err, opts.format);
        return .handled_failure;
    };
    defer mem_utils.free(alloc, bytes);
    var report = try timing_report.collect(alloc, bytes);
    defer report.deinit();
    const text = try (output_contracts.DiagnosticsSnapshot{
        .locale = deps.locale,
        .session_id = session_id,
        .path = path,
        .report = &report,
    }).render(alloc, opts.format);
    defer mem_utils.free(alloc, text);
    try writeFormattedOutput(deps, text, opts.format);
    return .handled_success;
}

fn writeDiagnosticsFailure(
    alloc: Allocator,
    deps: RunDeps,
    err: anyerror,
    format: output_contracts.OutputFormat,
) !void {
    const locale: i18n.Locale = if (format == .json) .en else deps.locale;
    const message = switch (err) {
        error.HomeNotSet => messages.text(locale, .session_home_missing),
        error.NoTimingRecorded => messages.text(locale, .timing_absent),
        error.InvalidSessionId => messages.text(locale, .session_invalid_id),
        error.NoReadableSessions => messages.text(locale, .session_unreadable),
        error.FileTooBig, error.StreamTooLong => messages.text(locale, .timing_large),
        else => messages.text(locale, .timing_unavailable),
    };
    if (format == .json) return writeJsonCommandFailure(alloc, deps, "diagnostics", @errorName(err), message);
    try writeStderrLine(deps, "reirin diagnostics: ", message);
}

fn writeUsageCommandFailure(
    alloc: Allocator,
    deps: RunDeps,
    err: anyerror,
    format: output_contracts.OutputFormat,
) !void {
    const message = usageFailureMessage(err, if (format == .json) .en else deps.locale);
    if (format == .json) {
        return writeJsonCommandFailure(
            alloc,
            deps,
            "usage",
            @errorName(err),
            message,
        );
    }
    try writeStderrLine(deps, "reirin usage: ", message);
}

fn usageFailureMessage(err: anyerror, locale: i18n.Locale) []const u8 {
    return switch (err) {
        error.HomeNotSet => messages.text(locale, .session_home_missing),
        error.DurablePathUnsafe,
        error.PrivateStatePermissionsUnsupported,
        => messages.text(locale, .usage_unsafe),
        else => messages.text(locale, .usage_unavailable),
    };
}

fn writeWorkspaceCommandError(
    alloc: Allocator,
    command_catalog: CommandCatalog,
    deps: RunDeps,
    args: []const [:0]const u8,
    err: anyerror,
) !void {
    if (!argsContainJson(args)) {
        if (output_contracts.workspaceErrorMessageLocalized(err, deps.locale)) |message| {
            try writeStderrLine(deps, "reirin workspace: ", message);
            return;
        }
        try writeTopLevelUsage(command_catalog, deps, .workspace);
        return;
    }

    const message = output_contracts.workspaceErrorMessage(err) orelse "invalid arguments";
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"kind\":\"workspace\",\"error\":");
    try std.json.Stringify.value(message, .{}, &out.writer);
    try out.writer.writeAll(",\"code\":");
    try std.json.Stringify.value(@errorName(err), .{}, &out.writer);
    try out.writer.writeByte('}');
    try writeJsonLine(deps, out.writer.buffered());
}

fn writeWorkspaceIndeterminateError(
    alloc: Allocator,
    deps: RunDeps,
    args: []const [:0]const u8,
    reconciliation: workspace_commands.Reconciliation,
) !void {
    const locale: i18n.Locale = if (argsContainJson(args)) .en else deps.locale;
    const message = switch (reconciliation) {
        .intended => messages.text(locale, .workspace_intended),
        .previous => messages.text(locale, .workspace_previous),
        .unconfirmed => messages.text(locale, .workspace_unconfirmed),
    };
    if (!argsContainJson(args)) {
        try writeStderrLine(deps, "reirin workspace: ", message);
        return;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"kind\":\"workspace\",\"error\":");
    try std.json.Stringify.value(message, .{}, &out.writer);
    try out.writer.writeAll(",\"code\":\"SettingsCommitIndeterminate\"}");
    try writeJsonLine(deps, out.writer.buffered());
}

fn argsContainJson(args: anytype) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) return true;
    }
    return false;
}

fn catalogFailureDetail(failure: model_catalog.Failure, locale: i18n.Locale) []const u8 {
    return switch (failure.category) {
        .authentication => "AuthenticationRejected",
        .cancellation => messages.text(locale, .cancelled),
        .malformed_response => "MalformedResponse",
        .resource_exhausted => "OutOfMemory",
        .rate_limited, .gateway_unavailable, .transport, .http_status, .runtime => "Unavailable",
    };
}

fn writeCommandFailure(
    alloc: Allocator,
    deps: RunDeps,
    kind: []const u8,
    err: anyerror,
) !void {
    const message = commandFailureMessage(err) orelse return err;
    return writeJsonCommandFailure(alloc, deps, kind, @errorName(err), message);
}

fn writeJsonCommandFailure(
    alloc: Allocator,
    deps: RunDeps,
    kind: []const u8,
    code: []const u8,
    message: []const u8,
) !void {
    const json = try (output_contracts.CommandFailureSnapshot{
        .locale = .en,
        .kind = kind,
        .message = message,
        .code = code,
    }).renderJson(alloc);
    defer mem_utils.free(alloc, json);
    try writeJsonLine(deps, json);
}

fn writeLookupFailure(
    alloc: Allocator,
    deps: RunDeps,
    kind: []const u8,
    err: anyerror,
    format: output_contracts.OutputFormat,
) !void {
    if (format == .json) return writeCommandFailure(alloc, deps, kind, err);
    const message = lookupFailureMessage(err, deps.locale) orelse return err;
    try writeStderr(deps, "reirin ");
    try writeStderr(deps, if (err == error.HomeNotSet) kind else "session");
    try writeStderr(deps, ": ");
    try writeStderr(deps, message);
    try writeStderr(deps, "\n");
}

fn writeSessionDetailFailure(
    alloc: Allocator,
    deps: RunDeps,
    session_id: []const u8,
    err: anyerror,
    format: output_contracts.OutputFormat,
) !void {
    if (err == error.AccessDenied) {
        try writeLookupFailure(alloc, deps, "session", error.SessionUnreadable, format);
        if (format == .json) try writeStderrLine(deps, "reirin session: ", @errorName(err));
        return;
    }
    const locale: i18n.Locale = if (format == .json) .en else deps.locale;
    const message = switch (err) {
        error.InvalidSessionFormat => try messages.allocFormat(
            alloc,
            locale,
            .session_detail_corrupt,
            .{ session_id, session_id },
        ),
        error.UnsupportedSessionSchema => try messages.allocFormat(
            alloc,
            locale,
            .session_detail_unsupported,
            .{session_id},
        ),
        else => return writeLookupFailure(
            alloc,
            deps,
            "session",
            err,
            format,
        ),
    };
    defer mem_utils.free(alloc, message);
    if (format == .json) {
        return writeJsonCommandFailure(
            alloc,
            deps,
            "session",
            @errorName(err),
            message,
        );
    }
    try writeStderrLine(deps, "reirin session: ", message);
}

fn commandFailureMessage(err: anyerror) ?[]const u8 {
    if (lookupFailureMessage(err, .en)) |message| return message;
    return switch (err) {
        error.InvalidLocalSurfaceArgs,
        error.InvalidComputerArgs,
        error.InvalidUsageArgs,
        error.InvalidSessionDetailArgs,
        error.InvalidSessionRecoveryArgs,
        error.InvalidResumeArgs,
        => "invalid arguments",
        else => null,
    };
}

fn lookupFailureMessage(err: anyerror, locale: i18n.Locale) ?[]const u8 {
    return switch (err) {
        error.NoSavedSessions => messages.text(locale, .session_no_saved),
        error.NoReadableSessions, error.SessionUnreadable => messages.text(locale, .session_unreadable),
        error.OmpSessionAmbiguous => messages.text(locale, .session_omp_ambiguous),
        error.OmpSessionInvalid => messages.text(locale, .session_omp_invalid),
        error.OmpSessionUnreadable => messages.text(locale, .session_omp_unreadable),
        error.OmpSessionTooLarge => messages.text(locale, .session_omp_large),
        error.SessionNotFound => messages.text(locale, .session_not_found),
        error.InvalidSessionFormat,
        error.InvalidPermissionState,
        error.PermissionStateTooLarge,
        error.InvalidRecoveryCheckpoint,
        error.InvalidUsageSidecar,
        => messages.text(locale, .session_corrupt),
        error.UnsupportedSessionSchema => messages.text(locale, .session_unsupported),
        error.InvalidSessionId => messages.text(locale, .session_invalid_id),
        error.SessionRecoveryNotNeeded => messages.text(locale, .session_recovery_unneeded),
        error.SessionRecoveryRequiresCurrentSchema => messages.text(locale, .session_recovery_schema),
        error.SessionRecoveryUnsupportedSchema => messages.text(locale, .session_recovery_unsupported),
        error.SessionRecoveryBoundaryInvalid => messages.text(locale, .session_recovery_boundary),
        error.SessionRecoveryIndeterminate => messages.text(locale, .session_recovery_uncertain),
        error.SessionAuthorityBoundaryUnavailable,
        error.SessionCommitBoundaryUnavailable,
        => messages.text(locale, .session_authority_pending),
        error.SessionAuthorityIntentCleanupPending => messages.text(locale, .session_authority_cleanup),
        error.SessionBusy, error.SessionLockUnsupported => messages.text(locale, .session_busy),
        error.SessionPathUnsafe,
        error.DurablePathUnsafe,
        error.PrivateStatePermissionsUnsupported,
        => messages.text(locale, .session_unsafe),
        error.DurableLayoutFailed, error.SessionStoreUnavailable => messages.text(locale, .session_store_unavailable),
        error.HomeNotSet => messages.text(locale, .session_home_missing),
        else => null,
    };
}

fn workflowConfigWithLaunchModifiers(
    cfg: Config,
    modifiers: LaunchModifiers,
) cli_ask.Config {
    return .{
        .auth_mode = cfg.auth_mode,
        .sync_updates = cfg.debug_options.sync_updates,
        .command_usage = command_specs.topLevelUsage(cfg.command_catalog, .ask),
        .default_agent_step_limit = cfg.default_agent_step_limit,
        .gateway_retry_count = cfg.gateway_retry_count,
        .gateway_models_path = cfg.models_path,
        .provider_set = cfg.provider_set,
        .process_provider = cfg.process_provider,
        .prompt_policy = cfg.prompt_policy,
        .skill_root_policy = cfg.skill_root_policy,
        .ignored_list_entries = cfg.ignored_list_entries,
        .max_list_entries = cfg.max_list_entries,
        .max_read_file_bytes = cfg.max_read_file_bytes,
        .max_read_file_lines = cfg.max_read_file_lines,
        .max_read_file_line_len = cfg.max_read_file_line_len,
        .max_command_output_bytes = cfg.max_command_output_bytes,
        .max_tool_result_bytes = cfg.max_tool_result_bytes,
        .mode_registry = cfg.mode_registry,
        .load_mcp_runtime = cfg.load_mcp_runtime,
        .context_limit_overrides = modifiers.context_limit_overrides,
        .additional_directories = modifiers.additional_directories,
        .saved_directories_suppressed = modifiers.saved_directories_suppressed,
        .language_override = modifiers.language_override,
    };
}

fn commandSupportsWorkspaceModifiers(command: Command) bool {
    return switch (command) {
        .interactive, .ask, .acp, .pr, .issue, .resume_session => true,
        else => false,
    };
}

fn globalLaunchErrorMessage(err: anyerror, locale: i18n.Locale) ?[]const u8 {
    return switch (err) {
        error.MissingAddDirectoryValue => messages.text(locale, .global_add_dir),
        error.DuplicateAdditionalDirectorySuppression => messages.text(locale, .global_no_dirs),
        error.MissingModelValue => messages.text(locale, .global_model),
        error.MissingEffortValue => messages.text(locale, .global_effort),
        error.InvalidEffortValue => messages.text(locale, .global_invalid_effort),
        error.ConflictingFastFlags => messages.text(locale, .global_fast_conflict),
        error.MissingOutputStyleValue => messages.text(locale, .global_missing_output_style),
        error.InvalidOutputStyleValue => messages.text(locale, .global_invalid_output_style),
        error.MissingLanguageValue => messages.text(locale, .global_missing_language),
        error.InvalidLanguageValue => messages.text(locale, .global_invalid_language),
        error.MissingProviderValue => messages.text(locale, .global_provider),
        error.InvalidProviderValue => messages.text(locale, .global_invalid_provider),
        else => null,
    };
}

fn parseAcpArgs(args: []const [:0]const u8) !AcpOptions {
    var opts = AcpOptions{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--model")) {
            if (opts.model != null or i + 1 >= args.len) return error.InvalidAcpArgs;
            i += 1;
            opts.model = args[i];
        } else if (std.mem.eql(u8, args[i], "--log-file")) {
            if (opts.log_file != null or i + 1 >= args.len) return error.InvalidAcpArgs;
            i += 1;
            opts.log_file = args[i];
        } else if (std.mem.eql(u8, args[i], "--auto") or std.mem.eql(u8, args[i], "--full-access")) {
            if (opts.permission_mode != null) return error.InvalidAcpArgs;
            opts.permission_mode = if (std.mem.eql(u8, args[i], "--auto")) .auto else .full_access;
        } else {
            return error.InvalidAcpArgs;
        }
    }
    return opts;
}

fn parseLocalSurfaceArgs(args: []const [:0]const u8) !LocalSurfaceOptions {
    var options = LocalSurfaceOptions{};
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            options.format = .json;
            continue;
        }
        return error.InvalidLocalSurfaceArgs;
    }
    return options;
}

fn parseUpdateArgs(args: []const [:0]const u8) !UpdateOptions {
    var opts: UpdateOptions = .{};
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--check")) {
            opts.check_only = true;
        } else if (std.mem.eql(u8, arg, "--yes")) {
            opts.yes = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            opts.format = .json;
        } else return error.InvalidUpdateArgs;
    }
    return opts;
}

const ComputerOptions = struct {
    operation: computer_status.Operation = .status,
    format: output_contracts.OutputFormat = .text,
    probe: bool = false,
};

fn parseComputerArgs(args: anytype) !ComputerOptions {
    if (args.len == 0) return error.InvalidComputerArgs;
    var opts: ComputerOptions = .{};
    const first: []const u8 = args[0];
    if (std.mem.eql(u8, first, "status")) opts.operation = .status else if (std.mem.eql(u8, first, "machines")) opts.operation = .machines else return error.InvalidComputerArgs;
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg: []const u8 = args[index];
        if (std.mem.eql(u8, arg, "--json") and opts.format != .json) {
            opts.format = .json;
        } else if (std.mem.eql(u8, arg, "--probe") and opts.operation == .status and !opts.probe) {
            opts.probe = true;
        } else return error.InvalidComputerArgs;
    }
    return opts;
}

fn parseComputerSlashArgs(rest: []const u8) !ComputerOptions {
    var tokens = std.mem.tokenizeAny(u8, rest, " \t");
    var args: [8][]const u8 = undefined;
    var count: usize = 0;
    while (tokens.next()) |token| {
        if (count == args.len) return error.InvalidComputerArgs;
        args[count] = token;
        count += 1;
    }
    if (count == 0) return .{};
    if (count == 1 and std.mem.eql(u8, args[0], "--json")) return .{ .format = .json };
    return parseComputerArgs(args[0..count]);
}

fn computerKind(operation: computer_status.Operation) []const u8 {
    return switch (operation) {
        .status => "computer_status",
        .machines => "computer_machines",
    };
}

fn executeComputer(alloc: Allocator, opts: ComputerOptions, workspace_root: ?[]const u8, virtual_desktop: ?bool, result: *computer_status.Collected) !void {
    try computer_status.collect(alloc, result, .{ .operation = opts.operation, .probe = opts.probe, .workspace_root = workspace_root, .virtual_desktop = virtual_desktop });
}

fn writeComputerFailure(alloc: Allocator, deps: RunDeps, opts: ComputerOptions, err: anyerror) !void {
    const body = try messages.allocFormat(alloc, if (opts.format == .json) .en else deps.locale, .computer_failed, .{@errorName(err)});
    defer alloc.free(body);
    const snapshot: output_contracts.CommandFailureSnapshot = .{ .locale = deps.locale, .kind = computerKind(opts.operation), .message = body, .code = @errorName(err) };
    if (opts.format == .json) {
        const json = try snapshot.renderJson(alloc);
        defer alloc.free(json);
        return writeJsonLine(deps, json);
    }
    try writeStderr(deps, body);
    try writeStderr(deps, "\n");
}

/// The catalog id of the action a person can take after a failed interactive
/// /computer command; null when the error name is all the product knows.
fn computerNextStep(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.InvalidPairingCode => "computer_next_code",
        error.PairingExpired, error.PairingClaimed => "computer_next_new_code",
        // The claim already spent the code's slot, so a peer exit and a dropped
        // network both need a fresh code.
        error.PairingClosed => "computer_next_retry",
        error.GatewayLoginRequired => "computer_next_login",
        error.MachineNameExists => "computer_next_name",
        error.MachineAlreadyPaired => "computer_next_machine",
        error.MachineNotFound => "computer_next_list",
        error.GatewayRateLimited => "computer_next_wait",
        else => null,
    };
}

/// CLI and slash commands execute the same remote command and render one snapshot.
pub fn handleComputer(app: anytype, rest: []const u8) !void {
    const App = @TypeOf(app.*);
    const opts = parseComputerSlashArgs(rest) catch {
        var words = std.mem.tokenizeAny(u8, rest, " \t");
        const operation = if (words.next()) |first| std.meta.stringToEnum(computer_status.Operation, first) orelse .status else .status;
        var json_requested = false;
        words.reset();
        while (words.next()) |word| if (std.mem.eql(u8, word, "--json")) {
            json_requested = true;
        };
        if (json_requested) {
            const json = try (output_contracts.CommandFailureSnapshot{ .locale = .en, .kind = computerKind(operation), .message = "invalid arguments", .code = "InvalidComputerArgs" }).renderJson(app.alloc);
            defer app.alloc.free(json);
            try app.writeDomainNotice(.{ .topic = "computer", .tone = .@"error", .body = .{ .literal = json } }, true);
        } else try app.writeDomainNotice(.{ .topic = "computer", .tone = .@"error", .body = localized_text.text(.cli, "computer_usage") }, true);
        return;
    };
    var collected: computer_status.Collected = undefined;
    executeComputer(app.alloc, opts, if (comptime @hasField(App, "workspace_root")) app.workspace_root else null, if (comptime @hasField(App, "computer_virtual_desktop")) app.computer_virtual_desktop else null, &collected) catch |err| {
        if (opts.format == .json) {
            const message = try messages.allocFormat(app.alloc, .en, .computer_failed, .{@errorName(err)});
            defer app.alloc.free(message);
            const json = try (output_contracts.CommandFailureSnapshot{ .kind = computerKind(opts.operation), .message = message, .code = @errorName(err) }).renderJson(app.alloc);
            defer app.alloc.free(json);
            try app.writeDomainNotice(.{ .topic = "computer", .tone = .@"error", .body = .{ .literal = json } }, true);
        } else {
            const body = if (computerNextStep(err)) |next|
                try localized_text.formatTuple(app.alloc, .cli, "computer_failed_next", .{ localized_text.text(.cli, next), @errorName(err) })
            else
                try localized_text.formatTuple(app.alloc, .cli, "computer_failed", .{@errorName(err)});
            defer body.deinit(app.alloc);
            try app.writeDomainNotice(.{ .topic = "computer", .tone = .@"error", .body = body }, true);
        }
        return;
    };
    defer collected.deinit(app.alloc);
    if (comptime @hasField(App, "computer_use")) collected.snapshot.computer_use = app.computer_use;
    const snapshot: output_contracts.ComputerStatusSnapshot = .{ .snapshot = collected.snapshot };
    const body: localized_text.LocalizedText = switch (opts.format) {
        .text => try snapshot.semanticInteractiveBody(app.alloc),
        .json => .{ .literal = try snapshot.renderJson(app.alloc) },
    };
    defer body.deinit(app.alloc);
    try app.writeDomainNotice(.{ .topic = "computer", .tone = .neutral, .body = body }, true);
}

/// Hosts without the runtime state behind a command answer with a warning notice.
fn writeUnavailable(app: anytype, topic: []const u8, comptime message: update_messages.Msg) !void {
    try app.writeDomainNotice(.{ .topic = topic, .tone = .warning, .body = localized_text.text(.app_commands, @tagName(message)) }, true);
}

/// Interactive-only session review; other hosts never start a review job.
pub fn handleReview(app: anytype, focus: []const u8) !void {
    if (comptime @hasDecl(@TypeOf(app.*), "handleReviewCommand")) {
        try app.handleReviewCommand(focus);
    } else {
        try writeUnavailable(app, "review", .review_unavailable);
    }
}

/// Interactive-only retrospective; other hosts never start a retro job.
pub fn handleRetro(app: anytype, args: []const u8) !void {
    if (comptime @hasDecl(@TypeOf(app.*), "handleRetroCommand")) {
        try app.handleRetroCommand(args);
    } else {
        try writeUnavailable(app, "retro", .retro_unavailable);
    }
}

/// Host-owned background planning; unsupported hosts never start a plan run.
pub fn handlePlan(app: anytype, args: []const u8) !void {
    if (comptime @hasDecl(@TypeOf(app.*), "handlePlanCommand")) {
        try app.handlePlanCommand(args);
    } else {
        try writeUnavailable(app, "plan", .plan_unavailable);
    }
}

/// Host-owned background comics; unsupported hosts never start a comic run.
pub fn handleComic(app: anytype, args: []const u8) !void {
    if (comptime @hasDecl(@TypeOf(app.*), "handleComicCommand")) {
        try app.handleComicCommand(args);
    } else {
        try writeUnavailable(app, "comic", .comic_unavailable);
    }
}

/// `/crew` opens the full-screen crew view where a host has one, else
/// renders a text summary; `--json` renders the project's progress.
pub fn handleCrew(app: anytype, rest: []const u8) !void {
    const App = @TypeOf(app.*);
    const args = std.mem.trim(u8, rest, " \t");
    const format: output_contracts.OutputFormat = if (args.len == 0) .text else if (std.mem.eql(u8, args, "--json")) .json else {
        try app.writeDomainNotice(.{ .topic = "crew", .tone = .@"error", .body = localized_text.text(.app_runtime, "crew_usage") }, true);
        return;
    };
    if (comptime !@hasField(App, "crew")) {
        try app.writeDomainNotice(.{ .topic = "crew", .tone = .warning, .body = localized_text.text(.app_runtime, "crew_unavailable") }, true);
        return;
    } else {
        if (format == .text) {
            if (comptime @hasDecl(App, "openCrewView")) {
                app.openCrewView() catch |err| try writeCrewOpenFailure(app, err);
                return;
            }
        }
        app.crew.ensureLoaded();
        var snapshot: crew_collector.Snapshot = .{};
        app.crew.snapshot(&snapshot);
        var arena = std.heap.ArenaAllocator.init(app.alloc);
        defer arena.deinit();
        const picture = try crew_live.gather(arena.allocator(), &.{}, .{ .facts = &snapshot, .now_wall_ms = io_mod.milliTimestamp() });
        const home = if (comptime @hasField(App, "crew_memorial_home")) app.crew_memorial_home else io_mod.getenv("HOME");
        const source_error = if (comptime @hasField(App, "crew_memorial_source_error")) app.crew_memorial_source_error else null;
        var assembled = try crew_snapshot.withPicture(app.alloc, home, app.workspace_root, picture, .{}, source_error);
        defer assembled.deinit(app.alloc);
        const output = assembled.output(app.workspace_root, if (comptime @hasField(App, "locale")) app.locale else .en);
        const body: localized_text.LocalizedText = switch (format) {
            .text => try output.semanticText(app.alloc),
            .json => .{ .literal = try output.renderProgressJson(app.alloc) },
        };
        defer body.deinit(app.alloc);
        try app.writeDomainNotice(.{ .topic = "crew", .tone = .neutral, .body = body }, true);
    }
}

/// Known `/crew` refusals become a warning notice; other errors propagate.
fn writeCrewOpenFailure(app: anytype, err: anyerror) !void {
    const body = switch (err) {
        error.AlternateScreenAlreadyOwned => localized_text.text(.app_runtime, "crew_screen_busy"),
        error.DecisionPromptActive => localized_text.text(.app_runtime, "crew_prompt_pending"),
        error.CrewUnavailable => localized_text.text(.app_runtime, "crew_unavailable"),
        else => return err,
    };
    try app.writeDomainNotice(.{ .topic = "crew", .tone = .warning, .body = body }, true);
}

fn parseSessionListArgs(args: []const [:0]const u8) !SessionListOptions {
    var options = SessionListOptions{};
    var format_seen = false;
    var limit_seen = false;
    var cursor_seen = false;
    var scope_seen = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--json")) {
            if (format_seen) return error.InvalidLocalSurfaceArgs;
            format_seen = true;
            options.format = .json;
            continue;
        }
        if (std.mem.eql(u8, arg, "--all")) {
            if (scope_seen) return error.InvalidLocalSurfaceArgs;
            scope_seen = true;
            options.scope = .all_workspaces;
            continue;
        }
        if (std.mem.eql(u8, arg, "--limit")) {
            if (limit_seen or index + 1 >= args.len) return error.InvalidLocalSurfaceArgs;
            limit_seen = true;
            index += 1;
            options.limit = std.fmt.parseUnsigned(usize, args[index], 10) catch
                return error.InvalidLocalSurfaceArgs;
            if (options.limit == 0 or
                options.limit > session_store.session_list_max_limit)
            {
                return error.InvalidLocalSurfaceArgs;
            }
            continue;
        }
        if (std.mem.eql(u8, arg, "--cursor")) {
            if (cursor_seen or index + 1 >= args.len) return error.InvalidLocalSurfaceArgs;
            cursor_seen = true;
            index += 1;
            options.continuation = try parseSessionListCursor(args[index]);
            continue;
        }
        return error.InvalidLocalSurfaceArgs;
    }
    return options;
}

fn parseUsageArgs(args: []const [:0]const u8) !UsageOptions {
    var options = UsageOptions{};
    var period_seen = false;
    var json_seen = false;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--json")) {
            if (json_seen) return error.InvalidUsageArgs;
            json_seen = true;
            options.format = .json;
            continue;
        }
        if (std.mem.eql(u8, arg, "--period")) {
            if (period_seen or index + 1 >= args.len) return error.InvalidUsageArgs;
            period_seen = true;
            index += 1;
            options.scope = if (std.mem.eql(u8, args[index], "24h"))
                .hours_24
            else if (std.mem.eql(u8, args[index], "7d"))
                .days_7
            else if (std.mem.eql(u8, args[index], "30d"))
                .days_30
            else
                return error.InvalidUsageArgs;
            continue;
        }
        return error.InvalidUsageArgs;
    }
    return options;
}

fn parseSessionListCursor(raw: []const u8) !session_store.ResumableSessionContinuation {
    if (raw.len == 0 or raw.len > 320) return error.InvalidLocalSurfaceArgs;
    var fields = std.mem.splitScalar(u8, raw, ':');
    if (!std.mem.eql(u8, fields.next() orelse return error.InvalidLocalSurfaceArgs, "v1")) {
        return error.InvalidLocalSurfaceArgs;
    }
    const updated_text = fields.next() orelse return error.InvalidLocalSurfaceArgs;
    const id = fields.next() orelse return error.InvalidLocalSurfaceArgs;
    if (fields.next() != null) return error.InvalidLocalSurfaceArgs;
    session_store.validateSessionId(id) catch return error.InvalidLocalSurfaceArgs;
    const updated_at_ms = std.fmt.parseInt(i64, updated_text, 10) catch
        return error.InvalidLocalSurfaceArgs;
    var canonical: [320]u8 = undefined;
    const encoded = std.fmt.bufPrint(
        &canonical,
        "v1:{d}:{s}",
        .{ updated_at_ms, id },
    ) catch return error.InvalidLocalSurfaceArgs;
    if (!std.mem.eql(u8, encoded, raw)) return error.InvalidLocalSurfaceArgs;
    return .{ .updated_at_ms = updated_at_ms, .id = id };
}

fn formatSessionListCursor(
    alloc: Allocator,
    summary: session_store.SessionSummary,
) ![]u8 {
    return std.fmt.allocPrint(
        alloc,
        "v1:{d}:{s}",
        .{ summary.updated_at_ms, summary.id },
    );
}

fn parseWorkspaceArgs(args: []const [:0]const u8) !WorkspaceOptions {
    var positional: [2][]const u8 = undefined;
    var positional_len: usize = 0;
    var options = WorkspaceOptions{};
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            if (options.format == .json) return error.InvalidWorkspaceArgs;
            options.format = .json;
            continue;
        }
        if (positional_len >= positional.len) return error.InvalidWorkspaceArgs;
        positional[positional_len] = arg;
        positional_len += 1;
    }

    if (positional_len == 0) return options;
    if (std.mem.eql(u8, positional[0], "list")) {
        if (positional_len != 1) return error.InvalidWorkspaceArgs;
        return options;
    }
    if (std.mem.eql(u8, positional[0], "clear")) {
        if (positional_len != 1) return error.InvalidWorkspaceArgs;
        options.action = .clear;
        return options;
    }
    if (std.mem.eql(u8, positional[0], "add")) {
        if (positional_len != 2 or positional[1].len == 0) return error.InvalidWorkspaceArgs;
        options.action = .{ .add = positional[1] };
        return options;
    }
    if (std.mem.eql(u8, positional[0], "remove")) {
        if (positional_len != 2 or positional[1].len == 0) return error.InvalidWorkspaceArgs;
        options.action = .{ .remove = positional[1] };
        return options;
    }
    return error.InvalidWorkspaceArgs;
}

fn parseSessionDetailArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
) !SessionDetailOptions {
    var options = SessionDetailOptions{};
    errdefer options.deinit(alloc);
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            options.format = .json;
            continue;
        }
        if (options.target != null) return error.InvalidSessionDetailArgs;
        const exact_id = std.mem.eql(u8, arg, "--id");
        if (exact_id) {
            i += 1;
            if (i >= args.len) return error.InvalidSessionDetailArgs;
        }
        const trimmed = std.mem.trim(u8, args[i], " \t\r\n");
        if (trimmed.len == 0) return error.InvalidSessionDetailArgs;
        if (!exact_id and std.mem.eql(u8, trimmed, "last")) {
            options.target = .last;
            continue;
        }
        options.target = .{ .id = try mem_utils.dupe(alloc, trimmed) };
    }
    return options;
}

fn parseSessionRecoveryArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
) !SessionRecoveryOptions {
    var format: output_contracts.OutputFormat = .text;
    var session_id: ?[]u8 = null;
    errdefer if (session_id) |id| mem_utils.free(alloc, id);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--json")) {
            format = .json;
            continue;
        }
        if (session_id != null) return error.InvalidSessionRecoveryArgs;
        const exact_id = std.mem.eql(u8, arg, "--id");
        if (exact_id) {
            i += 1;
            if (i >= args.len) return error.InvalidSessionRecoveryArgs;
        }
        const trimmed = std.mem.trim(u8, args[i], " \t\r\n");
        if (trimmed.len == 0) return error.InvalidSessionRecoveryArgs;
        session_id = try mem_utils.dupe(alloc, trimmed);
    }
    return .{
        .format = format,
        .session_id = session_id orelse return error.InvalidSessionRecoveryArgs,
    };
}

fn parseResumeArgs(
    alloc: Allocator,
    args: []const [:0]const u8,
    top_level_alias: bool,
) !ResumeTarget {
    if (args.len == 0) return .last;

    if (top_level_alias) {
        if (std.mem.eql(u8, args[0], "--resume")) {
            if (args.len != 2) return error.InvalidResumeArgs;
            const id = std.mem.trim(u8, args[1], " \t\r\n");
            if (id.len == 0) return error.InvalidResumeArgs;
            if (std.mem.eql(u8, id, "last")) return .last;
            return .{ .id = try mem_utils.dupe(alloc, id) };
        }
        if (args.len != 1) return error.InvalidResumeArgs;
        if (std.mem.eql(u8, args[0], resume_picker_alias)) return .pick;
        if (std.mem.eql(u8, args[0], "-c")) return .remembered;
        return error.InvalidResumeArgs;
    }

    if (std.mem.eql(u8, args[0], "--resume")) {
        if (args.len == 2 and std.mem.eql(u8, args[1], "--last")) return .last;
        return error.InvalidResumeArgs;
    }

    const exact_id = std.mem.eql(u8, args[0], "--id");
    const operand_index: usize = if (exact_id) 1 else 0;
    if (args.len != operand_index + 1) return error.InvalidResumeArgs;

    const trimmed = std.mem.trim(u8, args[operand_index], " \t\r\n");
    if (trimmed.len == 0) return error.InvalidResumeArgs;
    if (!exact_id and std.mem.eql(u8, trimmed, "last")) return .last;
    return .{ .id = try mem_utils.dupe(alloc, trimmed) };
}

fn parseWorkflowArgs(alloc: Allocator, args: []const [:0]const u8) !WorkflowOptions {
    var auto_permission = false;
    var create = false;
    var start_index: usize = 0;
    while (start_index < args.len) : (start_index += 1) {
        if (std.mem.eql(u8, args[start_index], "--auto")) {
            auto_permission = true;
            continue;
        }
        if (std.mem.eql(u8, args[start_index], "--create")) {
            create = true;
            continue;
        }
        break;
    }

    return .{
        .auto_permission = auto_permission,
        .create = create,
        .context = try joinArgs(alloc, args[start_index..]),
    };
}

fn joinArgs(alloc: Allocator, args: []const [:0]const u8) ![]u8 {
    if (args.len == 0) return mem_utils.dupe(alloc, "");

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    for (args, 0..) |arg, i| {
        if (i > 0) try out.writer.writeByte(' ');
        try out.writer.writeAll(arg);
    }
    return try out.toOwnedSlice();
}

fn isVersionFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v");
}

fn testCommandCatalog() CommandCatalog {
    const builtin_commands = @import("../../builtins/commands.zig");
    return builtin_commands.top_level_registry;
}

test "daemon command preserves arguments and routes help without launching" {
    const catalog = testCommandCatalog();
    const parsed = parse(catalog, &.{ "daemon", "stop", "--force", "--json" });
    try std.testing.expect(parsed == .daemon);
    try std.testing.expectEqual(@as(usize, 3), parsed.daemon.len);
    try std.testing.expectEqualStrings("stop", parsed.daemon[0]);
    try std.testing.expectEqualStrings("--force", parsed.daemon[1]);
    try std.testing.expectEqualStrings("--json", parsed.daemon[2]);
    try std.testing.expectEqual(command_specs.TopLevelKind.daemon, topLevelHelpRequest(catalog, &.{ "daemon", "--help" }).?);
}

test "telemetry preflight keeps read-only and no-save invocations ephemeral" {
    const consent = @import("../telemetry/consent.zig");
    const previous_ephemeral = consent.isEphemeral();
    defer telemetry.setEphemeral(previous_ephemeral);
    const cases = [_]struct { args: []const [:0]const u8, expected: bool }{
        .{ .args = &.{ "ask", "--no-save", "hello" }, .expected = true },
        .{ .args = &.{ "--language=en", "ask", "--no-save", "hello" }, .expected = true },
        .{ .args = &.{ "ask", "--", "--no-save" }, .expected = false },
        .{ .args = &.{ "ask", "--system", "--no-save", "hello" }, .expected = false },
        .{ .args = &.{ "ask", "hello" }, .expected = false },
        .{ .args = &.{ "usage", "--json" }, .expected = true },
        .{ .args = &.{ "status", "--json" }, .expected = true },
        .{ .args = &.{ "update", "--check", "--json" }, .expected = true },
        .{ .args = &.{ "doctor", "--json" }, .expected = true },
        .{ .args = &.{ "session", "last" }, .expected = true },
        .{ .args = &.{ "session", "recover", "last" }, .expected = false },
        .{ .args = &.{"permissions"}, .expected = true },
        .{ .args = &.{"models"}, .expected = true },
        .{ .args = &.{"diagnostics"}, .expected = true },
        .{ .args = &.{"sessions"}, .expected = true },
        .{ .args = &.{ "replay", "tape" }, .expected = true },
        .{ .args = &.{"help"}, .expected = true },
        .{ .args = &.{"not-a-command"}, .expected = true },
        .{ .args = &.{}, .expected = true },
        .{ .args = &.{"resume"}, .expected = true },
        .{ .args = &.{"acp"}, .expected = true },
        .{ .args = &.{ "--language=en", "acp" }, .expected = true },
    };
    for (cases) |case| {
        configureTelemetry(case.args, testCommandCatalog());
        try std.testing.expectEqual(case.expected, consent.isEphemeral());
    }
}

test "usage arguments accept only rolling periods and one JSON flag" {
    const selected = try parseUsageArgs(&.{
        @constCast("--json"),
        @constCast("--period"),
        @constCast("7d"),
    });
    try std.testing.expectEqual(usage_report.Scope.days_7, selected.scope);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, selected.format);

    for ([_][]const [:0]const u8{
        &.{@constCast("--period")},
        &.{ @constCast("--period"), @constCast("session") },
        &.{ @constCast("--period"), @constCast("24h"), @constCast("--period"), @constCast("7d") },
        &.{ @constCast("--json"), @constCast("--json") },
        &.{@constCast("30d")},
    }) |invalid| {
        try std.testing.expectError(error.InvalidUsageArgs, parseUsageArgs(invalid));
    }
}

test "global context-limit and additional-directory flags repeat before the command and fail closed" {
    const alloc = std.testing.allocator;
    var parsed = try parseGlobalLaunchArgs(alloc, &.{
        "--add-dir",
        "/tmp/shared one",
        "--context-limit",
        "skill_chunk_bytes=4096",
        "--add-dir=/tmp/shared-two",
        "--context-limit=mcp_description_bytes=off",
        "--no-additional-dirs",
        "ask",
        "--context-limit",
        "skill_chunk_bytes=1",
    });
    defer parsed.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), parsed.modifiers.context_limit_overrides.len);
    try std.testing.expectEqual(config_runtime.context_limits.Name.skill_chunk_bytes, parsed.modifiers.context_limit_overrides[0].name);
    try std.testing.expectEqual(@as(usize, 4096), parsed.modifiers.context_limit_overrides[0].value.bytes);
    try std.testing.expectEqual(config_runtime.context_limits.Name.mcp_description_bytes, parsed.modifiers.context_limit_overrides[1].name);
    try std.testing.expect(parsed.modifiers.context_limit_overrides[1].value == .off);
    try std.testing.expectEqual(@as(usize, 2), parsed.modifiers.additional_directories.len);
    try std.testing.expectEqualStrings("/tmp/shared one", parsed.modifiers.additional_directories[0]);
    try std.testing.expectEqualStrings("/tmp/shared-two", parsed.modifiers.additional_directories[1]);
    try std.testing.expect(parsed.modifiers.saved_directories_suppressed);
    try std.testing.expectEqual(@as(usize, 3), parsed.remaining.len);
    try std.testing.expectEqualStrings("ask", parsed.remaining[0]);

    const malformed = [_]struct { args: []const [:0]const u8, expected: anyerror }{
        .{ .args = &.{"--context-limit"}, .expected = error.MissingContextLimitValue },
        .{ .args = &.{"--add-dir"}, .expected = error.MissingAddDirectoryValue },
        .{ .args = &.{"--add-dir="}, .expected = error.MissingAddDirectoryValue },
        .{ .args = &.{ "--no-additional-dirs", "--no-additional-dirs" }, .expected = error.DuplicateAdditionalDirectorySuppression },
    };
    for (malformed) |case| {
        try std.testing.expectError(case.expected, parseGlobalLaunchArgs(alloc, case.args));
    }
}

test "global provider model effort and fast overrides parse before the command and fail closed" {
    const alloc = std.testing.allocator;
    var parsed = try parseGlobalLaunchArgs(alloc, &.{
        "--provider",
        "remote",
        "--model",
        "provider/launch-model",
        "--effort=high",
        "--fast",
        "--add-dir",
        "/tmp/shared",
    });
    defer parsed.deinit(alloc);
    try std.testing.expectEqualStrings("remote", parsed.modifiers.provider_override.?.label());
    try std.testing.expectEqualStrings("provider/launch-model", parsed.modifiers.model_override.?);
    try std.testing.expect(parsed.modifiers.effort_override.?.eql(types.ReasoningEffort.literal("high")));
    try std.testing.expectEqual(@as(?bool, true), parsed.modifiers.fast_override);
    try std.testing.expect(parsed.modifiers.hasModelOverrides());
    try std.testing.expectEqual(@as(usize, 1), parsed.modifiers.additional_directories.len);
    try std.testing.expectEqual(@as(usize, 0), parsed.remaining.len);

    var spaced = try parseGlobalLaunchArgs(alloc, &.{ "--model= provider/spaced ", "--effort", "low", "--no-fast" });
    defer spaced.deinit(alloc);
    try std.testing.expectEqualStrings("provider/spaced", spaced.modifiers.model_override.?);
    try std.testing.expect(spaced.modifiers.effort_override.?.eql(types.ReasoningEffort.literal("low")));
    try std.testing.expectEqual(@as(?bool, false), spaced.modifiers.fast_override);

    var untouched = try parseGlobalLaunchArgs(alloc, &.{ "ask", "--fast" });
    defer untouched.deinit(alloc);
    try std.testing.expect(!untouched.modifiers.hasModelOverrides());
    try std.testing.expectEqual(@as(usize, 2), untouched.remaining.len);

    // A longer flag that merely starts with a global flag name is a command, not a modifier.
    var routed = try parseGlobalLaunchArgs(alloc, &.{ "--provider-order", "azure" });
    defer routed.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), routed.remaining.len);

    const malformed = [_]struct { args: []const [:0]const u8, expected: anyerror }{
        .{ .args = &.{"--provider"}, .expected = error.MissingProviderValue },
        .{ .args = &.{ "--provider", "bogus name" }, .expected = error.InvalidProviderValue },
        .{ .args = &.{"--model"}, .expected = error.MissingModelValue },
        .{ .args = &.{"--model="}, .expected = error.MissingModelValue },
        .{ .args = &.{"--effort"}, .expected = error.MissingEffortValue },
        .{ .args = &.{"--effort=not an effort"}, .expected = error.InvalidEffortValue },
        .{ .args = &.{ "--fast", "--no-fast" }, .expected = error.ConflictingFastFlags },
        .{ .args = &.{ "--no-fast", "--fast" }, .expected = error.ConflictingFastFlags },
    };
    for (malformed) |case| {
        try std.testing.expectError(case.expected, parseGlobalLaunchArgs(alloc, case.args));
    }
}

test "global value flags accept both forms and reject missing or invalid values" {
    const alloc = std.testing.allocator;
    inline for (.{
        .{ "language", "ja", "language_override", i18n.Language.ja, error.MissingLanguageValue, error.InvalidLanguageValue },
        .{ "reply-style", "problems_only", "output_style_override", config_runtime.output_style.Style.problems_only, error.MissingOutputStyleValue, error.InvalidOutputStyleValue },
    }) |case| {
        const flag = "--" ++ case[0];
        inline for (.{
            @as([]const [:0]const u8, &.{ flag, case[1], "resume" }),
            @as([]const [:0]const u8, &.{ flag ++ "=" ++ case[1], "resume" }),
        }) |args| {
            var parsed = try parseGlobalLaunchArgs(alloc, args);
            defer parsed.deinit(alloc);
            try std.testing.expectEqual(case[3], @field(parsed.modifiers, case[2]).?);
            try std.testing.expect(parsed.modifiers.hasModelOverrides());
            try std.testing.expectEqual(@as(usize, 1), parsed.remaining.len);
            try std.testing.expectEqualStrings("resume", parsed.remaining[0]);
            try std.testing.expectEqualStrings("resume", commandAfterGlobalLaunchArgs(args).?);
        }
        try std.testing.expectError(case[4], parseGlobalLaunchArgs(alloc, &.{flag}));
        try std.testing.expectError(case[5], parseGlobalLaunchArgs(alloc, &.{flag ++ "="}));
        try std.testing.expectError(case[5], parseGlobalLaunchArgs(alloc, &.{ flag, "not-a-value" }));
        try std.testing.expect(commandAfterGlobalLaunchArgs(&.{flag}) == null);
    }

    var repeated = try parseGlobalLaunchArgs(alloc, &.{ "--reply-style", "result_first", "--reply-style=explain" });
    defer repeated.deinit(alloc);
    try std.testing.expectEqual(config_runtime.output_style.Style.explain, repeated.modifiers.output_style_override.?);
    try std.testing.expectEqualStrings("ask", commandAfterGlobalLaunchArgs(&.{ "--reply-style=explain", "--model", "fixture", "ask" }).?);
}

test "language overrides come from the last valid language flag and skip other flags' values" {
    try std.testing.expectEqual(i18n.Language.ja, helpLanguageOverride(&.{ "ask", "--reply-style", "--language=zh", "--language=ja", "--help" }).?);
    try std.testing.expectEqual(i18n.Language.ja, globalLanguageOverride(&.{ "--reply-style", "--language=zh", "--language", "ja", "--model", "--language=en", "ask" }).?);
    try std.testing.expect(globalLanguageOverride(&.{ "--language", "fr", "ask" }) == null);
}

test "parse acp args extracts known flags and rejects invalid arguments" {
    const opts = try parseAcpArgs(&.{
        @constCast("--model"),
        @constCast("openai/gpt-4o"),
        @constCast("--log-file"),
        @constCast("/tmp/reirin.log"),
    });
    try std.testing.expectEqualStrings("openai/gpt-4o", opts.model.?);
    try std.testing.expectEqualStrings("/tmp/reirin.log", opts.log_file.?);

    try std.testing.expectError(error.InvalidAcpArgs, parseAcpArgs(&.{@constCast("--unknown")}));
    try std.testing.expectError(error.InvalidAcpArgs, parseAcpArgs(&.{@constCast("--model")}));
    try std.testing.expectError(error.InvalidAcpArgs, parseAcpArgs(&.{@constCast("--log-file")}));
    try std.testing.expectError(
        error.InvalidAcpArgs,
        parseAcpArgs(&.{ @constCast("--model"), @constCast("first"), @constCast("--model"), @constCast("second") }),
    );
}

test "parse local surface args accepts only json" {
    try std.testing.expectEqual(output_contracts.OutputFormat.json, (try parseLocalSurfaceArgs(&.{"--json"})).format);
    try std.testing.expectError(error.InvalidLocalSurfaceArgs, parseLocalSurfaceArgs(&.{"--wat"}));
}

test "parse session list args supports bounded canonical pagination" {
    const paged = try parseSessionListArgs(&.{ "--json", "--all", "--limit", "2", "--cursor", "v1:20:session-a" });
    try std.testing.expectEqual(output_contracts.OutputFormat.json, paged.format);
    try std.testing.expectEqual(session_store.SessionListScope.all_workspaces, paged.scope);
    try std.testing.expectEqual(@as(usize, 2), paged.limit);
    try std.testing.expectEqual(@as(i64, 20), paged.continuation.?.updated_at_ms);
    try std.testing.expectEqualStrings("session-a", paged.continuation.?.id);

    for ([_][]const [:0]const u8{
        &.{ "--all", "--all" },
        &.{ "--limit", "0" },
        &.{ "--limit", "101" },
        &.{ "--limit", "2", "--limit", "3" },
        &.{"--cursor"},
        &.{ "--cursor", "v1:020:session-a" },
        &.{ "--cursor", "v2:20:session-a" },
        &.{ "--cursor", "v1:20:../unsafe" },
    }) |args| {
        try std.testing.expectError(error.InvalidLocalSurfaceArgs, parseSessionListArgs(args));
    }
}

test "parse session detail args distinguishes latest from exact ids and rejects ambiguity" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        args: []const [:0]const u8,
        id: ?[]const u8,
        format: output_contracts.OutputFormat,
    }{
        .{ .args = &.{ "last", "--json" }, .id = null, .format = .json },
        .{ .args = &.{" sess-1 "}, .id = "sess-1", .format = .text },
        .{ .args = &.{ "--id", "release.2026.06", "--json" }, .id = "release.2026.06", .format = .json },
        .{ .args = &.{ "--id", "last" }, .id = "last", .format = .text },
    };
    for (cases) |case| {
        var parsed = try parseSessionDetailArgs(alloc, case.args);
        defer parsed.deinit(alloc);
        try std.testing.expectEqual(case.format, parsed.format);
        if (case.id) |expected| switch (parsed.target.?) {
            .id => |id| try std.testing.expectEqualStrings(expected, id),
            .last => return error.TestExpectedExactResumeId,
        } else try std.testing.expectEqual(SessionDetailTarget.last, parsed.target.?);
    }
    for ([_][]const [:0]const u8{ &.{ "a", "b" }, &.{""}, &.{"--id"}, &.{ "--id", " \t" } }) |args| {
        try std.testing.expectError(error.InvalidSessionDetailArgs, parseSessionDetailArgs(alloc, args));
    }
}

test "parse session recovery args accepts exact ids and rejects ambiguity" {
    const alloc = std.testing.allocator;
    var positional = try parseSessionRecoveryArgs(alloc, &.{ "session.v3", "--json" });
    defer positional.deinit(alloc);
    try std.testing.expectEqualStrings("session.v3", positional.session_id);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, positional.format);

    var exact = try parseSessionRecoveryArgs(alloc, &.{ "--id", "last" });
    defer exact.deinit(alloc);
    try std.testing.expectEqualStrings("last", exact.session_id);

    for ([_][]const [:0]const u8{ &.{"--id"}, &.{ "first", "second" } }) |args| {
        try std.testing.expectError(error.InvalidSessionRecoveryArgs, parseSessionRecoveryArgs(alloc, args));
    }
}

test "parseInteractiveLaunch distinguishes latest from exact ids across resume aliases" {
    const alloc = std.testing.allocator;
    const command_catalog = testCommandCatalog();
    const cases = [_]struct {
        args: []const [:0]const u8,
        id: ?[]const u8 = null,
        target: std.meta.Tag(ResumeTarget) = .last,
    }{
        .{ .args = &.{"resume"} },
        .{ .args = &.{ "resume", "last" } },
        .{ .args = &.{ "resume", " session-123 " }, .id = "session-123" },
        .{ .args = &.{ "resume", "--id", "release.2026.06" }, .id = "release.2026.06" },
        .{ .args = &.{ "resume", "--id", "last" }, .id = "last" },
        .{ .args = &.{ "--resume", "last" } },
        .{ .args = &.{ "--resume", "session-123" }, .id = "session-123" },
        .{ .args = &.{ "session", "resume", "last" } },
        .{ .args = &.{ "session", "resume", "--id", "session.v3" }, .id = "session.v3" },
        .{ .args = &.{ "session", "resume", "--id", "last" }, .id = "last" },
        .{ .args = &.{"-c"}, .target = .remembered },
        .{ .args = &.{"-r"}, .target = .pick },
    };
    for (cases) |case| {
        const parsed = try parseInteractiveLaunch(alloc, case.args, command_catalog);
        switch (parsed) {
            .interactive => |value| {
                var launch = value;
                defer launch.deinit(alloc);
                const target = launch.requested_resume orelse return error.TestExpectedResumeTarget;
                if (case.id) |expected| switch (target) {
                    .id => |id| try std.testing.expectEqualStrings(expected, id),
                    else => return error.TestExpectedExactResumeId,
                } else try std.testing.expectEqual(case.target, std.meta.activeTag(target));
            },
            .noninteractive => |value| {
                var launch = value;
                defer launch.deinit(alloc);
                return error.TestExpectedInteractiveLaunch;
            },
        }
    }
    for ([_][]const [:0]const u8{
        &.{ "--resume", "one", "two" },
        &.{ "resume", "a", "b" },
        &.{ "resume", "   " },
        &.{ "resume", "--id" },
        &.{ "resume", "--id", " \t" },
        &.{ "--resume", "   " },
    }) |args| {
        try std.testing.expectError(error.InvalidResumeArgs, parseInteractiveLaunch(alloc, args, command_catalog));
    }
    try std.testing.expectError(error.MissingAddDirectoryValue, parseInteractiveLaunch(alloc, &.{"--add-dir"}, command_catalog));
}

test "parse workflow args consumes leading flags and joins remaining context exactly" {
    var opts = try parseWorkflowArgs(std.testing.allocator, &.{
        @constCast("--auto"),
        @constCast("--create"),
        @constCast("ready"),
        @constCast("for"),
        @constCast("review"),
    });
    defer opts.deinit(std.testing.allocator);
    try std.testing.expect(opts.auto_permission);
    try std.testing.expect(opts.create);
    try std.testing.expectEqualStrings("ready for review", opts.context);

    var later_flag = try parseWorkflowArgs(std.testing.allocator, &.{
        @constCast("context"),
        @constCast("--auto"),
    });
    defer later_flag.deinit(std.testing.allocator);
    try std.testing.expect(!later_flag.auto_permission);
    try std.testing.expect(!later_flag.create);
    try std.testing.expectEqualStrings("context --auto", later_flag.context);

    var empty = try parseWorkflowArgs(std.testing.allocator, &.{});
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", empty.context);
}

test "top-level MCP trust persists project approval without interactive startup" {
    const alloc = std.testing.allocator;
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    defer alloc.free(workspace_root);
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.environ.put("PATH", "");

    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    var deps = capture.deps();
    deps.load_startup_state_without_credentials = failingStartupState;

    const result = try runIfRequestedWithDeps(
        alloc,
        &.{ @constCast("mcp"), @constCast("trust"), @constCast("approve"), @constCast("fixture") },
        testConfig(),
        deps,
    );
    try std.testing.expectEqual(RunResult.handled_success, result);
    const expected = try std.fmt.allocPrint(
        alloc,
        "Approved project MCP server 'fixture' for {s}.\n",
        .{workspace_root},
    );
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, capture.stdout.written());
    try std.testing.expectEqualStrings("", capture.stderr.written());

    var choices = try config_runtime.loadProjectMcpChoices(alloc, workspace_root);
    defer choices.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), choices.choices.approved.len);
    try std.testing.expectEqualStrings("fixture", choices.choices.approved[0]);
}

test "runIfRequested version flags print only the configured version and reject extra args" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ @import("build_options").version, "unknown" }) |version| {
        var cfg = testConfig();
        cfg.version = version;
        const expected = try std.fmt.allocPrint(alloc, "{s}\n", .{version});
        defer alloc.free(expected);
        for ([_][:0]const u8{ "--version", "-v" }) |flag| {
            var capture = CaptureOutput.init(alloc);
            defer capture.deinit();

            const result = try runIfRequestedWithDeps(alloc, &.{flag}, cfg, capture.deps());
            try std.testing.expectEqual(RunResult.handled_success, result);
            try std.testing.expectEqualStrings(expected, capture.stdout.written());
            try std.testing.expectEqualStrings("", capture.stderr.written());
        }
    }

    for ([_][:0]const u8{ "--version", "-v" }) |flag| {
        var capture = CaptureOutput.init(alloc);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(alloc, &.{ flag, "extra" }, testConfig(), capture.deps());
        try std.testing.expectEqual(RunResult.handled_failure, result);
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "`reirin --version`") != null);
    }
}

test "runIfRequested rejects unknown and removed commands without starting a session" {
    const alloc = std.testing.allocator;
    for ([_][:0]const u8{ "--record", "login", "wat", "", "--resume-last", "--resume-saved-id", "--continue" }) |command| {
        var capture = CaptureOutput.init(alloc);
        defer capture.deinit();
        var deps = capture.deps();
        deps.load_startup_state = failingStartupState;
        deps.load_startup_state_without_credentials = failingStartupState;
        try std.testing.expectError(error.UnknownCliCommand, runIfRequestedWithDeps(alloc, &.{ "--language=en", command }, testConfig(), deps));
        const expected = try std.fmt.allocPrint(alloc, "reirin: unknown command: {s}\nRun `reirin help`", .{command});
        defer alloc.free(expected);
        try std.testing.expect(std.mem.startsWith(u8, capture.stderr.written(), expected));
        // The error names the next step instead of repeating the whole help page.
        try std.testing.expect(std.mem.count(u8, capture.stderr.written(), "\n") == 2);
        try std.testing.expectEqualStrings("", capture.stdout.written());
    }
}

test "runIfRequested rejects malformed resume aliases with canonical usage" {
    const cases = [_][]const [:0]const u8{
        &.{@constCast("--resume")},
        &.{ @constCast("-c"), @constCast("unexpected") },
        &.{ @constCast("--resume"), @constCast("   ") },
        &.{ @constCast("resume"), @constCast("--resume") },
    };
    for (cases) |args| {
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();

        const result = try runIfRequestedWithDeps(
            std.testing.allocator,
            args,
            testConfig(),
            capture.deps(),
        );
        try std.testing.expectEqual(RunResult.handled_failure, result);
        // One sentence, then one usage row per alternative, then the help pointer.
        const stderr = capture.stderr.written();
        try std.testing.expect(std.mem.startsWith(u8, stderr, "reirin resume: invalid or incomplete arguments\nusage: reirin session resume [last|<id>]\n"));
        try std.testing.expect(std.mem.find(u8, stderr, "\n       reirin --resume <last|id>\n") != null);
        try std.testing.expect(std.mem.endsWith(u8, stderr, "Run `reirin resume --help` for every option.\n"));
    }
}

const CaptureOutput = struct {
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,

    fn init(alloc: Allocator) CaptureOutput {
        return .{
            .stdout = .init(alloc),
            .stderr = .init(alloc),
        };
    }

    fn deinit(self: *@This()) void {
        self.stdout.deinit();
        self.stderr.deinit();
    }

    fn deps(self: *@This()) RunDeps {
        return .{
            .stdout_ctx = self,
            .stderr_ctx = self,
            .write_stdout = captureStdout,
            .write_stderr = captureStderr,
            .load_presentation_language = noPresentationLanguageForTest,
            .stdout_terminal_columns = noTerminalForTest,
            .stderr_columns = defaultColumnsForTest,
        };
    }
};

fn noTerminalForTest() ?usize {
    return null;
}

fn defaultColumnsForTest() usize {
    return command_specs.top_level_help_default_width;
}

fn noPresentationLanguageForTest(_: Allocator) !?i18n.Language {
    return null;
}

fn captureStdout(ctx: ?*anyopaque, text: []const u8) !void {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    try capture.stdout.writer.writeAll(text);
}

fn captureStderr(ctx: ?*anyopaque, text: []const u8) !void {
    const capture: *CaptureOutput = @ptrCast(@alignCast(ctx.?));
    try capture.stderr.writer.writeAll(text);
}

fn gatherNoopContextForTest(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn appendNoopStaticContextForTest(_: context_contract.StaticContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) context_contract.ProviderError!void {}

fn appendNoopTransientContextForTest(_: context_contract.TransientContextInput, _: Allocator, _: *std.ArrayList(types.ChatMessage)) context_contract.ProviderError!void {}

const test_surface_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.surface_context",
    .gather_project_context_fn = gatherNoopContextForTest,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = appendNoopStaticContextForTest,
    .append_transient_fn = appendNoopTransientContextForTest,
} };

fn noMcpRuntimeForTest(_: Allocator, _: []const u8, _: @import("../mcp/elicitation.zig").Capabilities) !?*mcp_runtime.McpRuntime {
    return null;
}

fn clearMcpConfigInspectionForTest(
    _: Allocator,
) error{OutOfMemory}!mcp_contract.ProfileConfigDiagnostic {
    return .clear;
}

fn unexpectedAcpRunForTest(_: ?*anyopaque, _: Allocator, _: acp_runner.Config) anyerror!void {
    return error.TestUnexpectedAcpRun;
}

fn testConfig() Config {
    return .{
        .version = @import("build_options").version,
        .command_catalog = testCommandCatalog(),
        .default_agent_step_limit = 42,
        .models_path = "/v1/models",
        .gateway_retry_count = 1,
        .provider_set = .{},
        .url_opener = host.unavailable_url_opener,
        .prompt_policy = .{ .system_prompt = "system" },
        .skill_root_policy = .{ .managed_root_source = .global_reirin },
        .ignored_list_entries = &.{},
        .max_list_entries = 10,
        .max_read_file_bytes = 1024,
        .max_read_file_lines = 100,
        .max_read_file_line_len = 200,
        .max_command_output_bytes = 4096,
        .max_tool_result_bytes = 4096,
        .context_registry = test_surface_context_registry,
        .mode_registry = .{ .default_mode_id = "surface" },
        .inspect_mcp_profile_config = clearMcpConfigInspectionForTest,
        .load_mcp_runtime = noMcpRuntimeForTest,
        .acp_runner = .{ .run_fn = unexpectedAcpRunForTest },
        .tool_set = .{
            .registry = .{ .tools = &.{} },
            .order = &.{},
            .read_only_tool_names = &.{},
        },
    };
}

fn failingStartupState(
    _: Allocator,
    _: usize,
) !startup_config.StartupState {
    return error.StartupShouldNotRun;
}

const LocaleEnvironmentForTest = struct {
    lc_all: ?[]const u8 = null,
    lc_messages: ?[]const u8 = null,
    lang: ?[]const u8 = null,

    fn getenv(raw: ?*anyopaque, key: []const u8) ?[]const u8 {
        const self: *const @This() = @ptrCast(@alignCast(raw.?));
        if (std.mem.eql(u8, key, "LC_ALL")) return self.lc_all;
        if (std.mem.eql(u8, key, "LC_MESSAGES")) return self.lc_messages;
        if (std.mem.eql(u8, key, "LANG")) return self.lang;
        return null;
    }

    fn failStatus(_: Allocator, _: usize) anyerror!startup_config.StartupStatus {
        return error.StartupShouldNotRun;
    }

    fn failPresentationLanguage(_: Allocator) anyerror!?i18n.Language {
        return error.StartupShouldNotRun;
    }

    fn deps(self: *@This(), capture: *CaptureOutput) RunDeps {
        var result = capture.deps();
        result.env_ctx = self;
        result.getenv = getenv;
        result.load_presentation_language = failPresentationLanguage;
        result.load_startup_state = failingStartupState;
        result.load_startup_state_without_credentials = failingStartupState;
        result.load_startup_status = failStatus;
        return result;
    }
};

const PresentationLanguageForTest = struct {
    var language: ?i18n.Language = null;
    var calls: usize = 0;

    fn load(_: Allocator) !?i18n.Language {
        calls += 1;
        return language;
    }

    fn fail(_: Allocator) !?i18n.Language {
        calls += 1;
        return error.PresentationLanguageLoadFailed;
    }
};

test "i18n CLI presentation language load failures stop every local command family" {
    const cases = [_][]const [:0]const u8{
        &.{"session"},
        &.{"sessions"},
        &.{"usage"},
        &.{"update"},
        &.{"diagnostics"},
        &.{ "replay", "tape" },
        &.{"provider"},
        &.{ "provider", "add", "fixture" },
        &.{ "provider", "add", "--bad" },
        &.{ "mcp", "add" },
        &.{ "mcp", "remove" },
        &.{ "mcp", "trust" },
        &.{"unknown-command"},
    };
    for (cases) |args| {
        PresentationLanguageForTest.calls = 0;
        var environment = LocaleEnvironmentForTest{};
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();
        var deps = environment.deps(&capture);
        deps.load_presentation_language = PresentationLanguageForTest.fail;
        try std.testing.expectError(error.PresentationLanguageLoadFailed, runIfRequestedWithDeps(
            std.testing.allocator,
            args,
            testConfig(),
            deps,
        ));
        try std.testing.expectEqual(@as(usize, 1), PresentationLanguageForTest.calls);
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }
}

test "i18n CLI presentation language precedence controls profile reads" {
    const cases = [_]struct {
        saved: ?i18n.Language = .zh,
        environment: LocaleEnvironmentForTest = .{ .lc_all = "ja_JP.UTF-8" },
        explicit: ?[:0]const u8 = null,
        expected: i18n.Locale,
        loads: usize = 0,
    }{
        .{ .expected = .zh, .loads = 1 },
        .{ .saved = .ja, .environment = .{ .lc_all = "C" }, .expected = .ja, .loads = 1 },
        .{ .saved = .auto, .expected = .ja, .loads = 1 },
        .{ .saved = null, .expected = .ja, .loads = 1 },
        .{ .saved = null, .environment = .{ .lc_messages = "zh_CN.UTF-8", .lang = "ja_JP.UTF-8" }, .expected = .zh, .loads = 1 },
        .{ .saved = .auto, .environment = .{ .lang = "zh_CN.UTF-8" }, .expected = .zh, .loads = 1 },
        .{ .environment = .{ .lc_all = "zh_CN.UTF-8" }, .explicit = "ja", .expected = .ja },
        .{ .explicit = "auto", .expected = .ja },
        .{ .saved = .ja, .explicit = "en", .expected = .en },
    };
    for (cases) |case| {
        PresentationLanguageForTest.language = case.saved;
        PresentationLanguageForTest.calls = 0;
        var environment = case.environment;
        var capture = CaptureOutput.init(std.testing.allocator);
        defer capture.deinit();
        var deps = environment.deps(&capture);
        deps.load_presentation_language = PresentationLanguageForTest.load;
        const args: []const [:0]const u8 = if (case.explicit) |language|
            &.{ "--language", language, "sessions", "--bad" }
        else
            &.{ "sessions", "--bad" };
        try std.testing.expectEqual(RunResult.handled_failure, try runIfRequestedWithDeps(
            std.testing.allocator,
            args,
            testConfig(),
            deps,
        ));
        var expected_buffer: [1024]u8 = undefined;
        var expected: std.Io.Writer = .fixed(&expected_buffer);
        try command_specs.writeUsageError(&expected, case.expected, "sessions", command_specs.topLevelUsage(testCommandCatalog(), .sessions), command_specs.top_level_help_default_width);
        try std.testing.expectEqualStrings(expected.buffered(), capture.stderr.written());
        try std.testing.expectEqualStrings("", capture.stdout.written());
        try std.testing.expectEqual(case.loads, PresentationLanguageForTest.calls);
    }
}

test "computer commands parse local operations and reject misplaced flags" {
    const accepted = [_]struct {
        args: []const [:0]const u8,
        operation: computer_status.Operation,
        probe: bool = false,
    }{
        .{ .args = &.{ "status", "--probe", "--json" }, .operation = .status, .probe = true },
        .{ .args = &.{ "machines", "--json" }, .operation = .machines },
    };
    for (accepted) |case| {
        const opts = try parseComputerArgs(case.args);
        try std.testing.expectEqual(case.operation, opts.operation);
        try std.testing.expectEqual(case.probe, opts.probe);
    }
    for ([_][]const [:0]const u8{ &.{}, &.{"--json"}, &.{ "machines", "--probe" }, &.{ "pair", "buildbox" }, &.{ "status", "--json", "--json" }, &.{ "unpair", "box" } }) |args| try std.testing.expectError(error.InvalidComputerArgs, parseComputerArgs(args));
    for ([_][]const u8{ "--json", "status --json", "machines\t--json" }) |args| try std.testing.expectEqual(output_contracts.OutputFormat.json, (try parseComputerSlashArgs(args)).format);
}

test "computer CLI and slash status do not require a configured model provider" {
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", "{\"provider\":\"fake\",\"model\":\"fake/not-configured-yet\"}");
    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    try std.testing.expectEqual(RunResult.handled_success, try runIfRequestedWithDeps(alloc, &.{ "--language=en", "computer", "status", "--json" }, testConfig(), capture.deps()));
    try std.testing.expectEqualStrings("", capture.stderr.written());
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, capture.stdout.written(), .{});
    defer parsed.deinit();
    try std.testing.expect(!parsed.value.object.get("computer_use").?.bool);
    try std.testing.expect(parsed.value.object.get("helper_path") == null);
    const App = struct {
        alloc: Allocator,
        computer_use: bool = false,
        notice_locale: i18n.Locale = .en,
        semantic_body: bool = false,
        notices: std.ArrayList(u8) = .empty,
        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            self.notices.clearRetainingCapacity();
            self.semantic_body = notice.body != .literal;
            const rendered = try notice.body.render(self.alloc, self.notice_locale);
            defer self.alloc.free(rendered);
            try self.notices.appendSlice(self.alloc, rendered);
        }
    };
    var app: App = .{ .alloc = alloc };
    defer app.notices.deinit(alloc);
    for ([_][]const u8{ "--json", "status --json" }) |args| {
        try handleComputer(&app, args);
        try std.testing.expectEqualStrings(std.mem.trimEnd(u8, capture.stdout.written(), "\n"), app.notices.items);
        try std.testing.expect(!app.semantic_body);
    }
    try handleComputer(&app, "");
    try std.testing.expect(app.semantic_body);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "local") != null);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "Computer use     off\n") != null);
    app.computer_use = true;
    try handleComputer(&app, "status --json");
    var enabled = try std.json.parseFromSlice(std.json.Value, alloc, app.notices.items, .{});
    defer enabled.deinit();
    try std.testing.expect(enabled.value.object.get("computer_use").?.bool);
    try handleComputer(&app, "");
    try std.testing.expect(std.mem.find(u8, app.notices.items, "Computer use     on\n") != null);
    try handleComputer(&app, "pair invalid/name");
    try std.testing.expectEqualStrings(messages.text(.en, .computer_usage), app.notices.items);
    app.notice_locale = .ja;
    try handleComputer(&app, "");
    try std.testing.expect(app.semantic_body);
    try std.testing.expect(std.mem.find(u8, app.notices.items, "local") != null);
    try handleComputer(&app, "status --json");
    try std.testing.expect(!app.semantic_body);
}

test "update CLI rejects unsafe or invalid installation requests with structured errors" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        args: []const [:0]const u8,
        code: []const u8,
    }{
        .{ .args = &.{ "update", "--json" }, .code = "ConfirmationRequired" },
        .{ .args = &.{ "update", "--yes", "--json", "--unknown" }, .code = "InvalidUpdateArgs" },
        .{ .args = &.{ "update", "--check", "--json", "nightly" }, .code = "InvalidUpdateArgs" },
    };
    for (cases) |case| {
        var capture = CaptureOutput.init(alloc);
        defer capture.deinit();
        const result = try runIfRequestedWithDeps(alloc, case.args, testConfig(), capture.deps());
        try std.testing.expectEqual(RunResult.handled_failure, result);
        try std.testing.expectEqualStrings("", capture.stderr.written());
        const output = capture.stdout.written();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output, "\n"));
        const json = try std.json.parseFromSlice(std.json.Value, alloc, output, .{});
        defer json.deinit();
        try std.testing.expectEqualStrings("update", json.value.object.get("kind").?.string);
        try std.testing.expectEqualStrings("error", json.value.object.get("status").?.string);
        try std.testing.expectEqualStrings(case.code, json.value.object.get("code").?.string);
        try std.testing.expect(!json.value.object.get("installed").?.bool);
        try std.testing.expect(!json.value.object.get("restart_required").?.bool);
    }
}

test "update CLI requires yes for non TTY input and serves help without startup" {
    const alloc = std.testing.allocator;
    var capture = CaptureOutput.init(alloc);
    defer capture.deinit();
    var deps = capture.deps();
    deps.stdin_is_tty = struct {
        fn isTty() bool {
            return false;
        }
    }.isTty;
    try std.testing.expectEqual(RunResult.handled_failure, try runIfRequestedWithDeps(alloc, &.{"update"}, testConfig(), deps));
    try std.testing.expectEqualStrings("", capture.stdout.written());
    try std.testing.expect(std.mem.find(u8, capture.stderr.written(), "--yes") != null);

    var help_capture = CaptureOutput.init(alloc);
    defer help_capture.deinit();
    try std.testing.expectEqual(RunResult.handled_success, try runIfRequestedWithDeps(alloc, &.{ "--language=en", "update", "--help" }, testConfig(), help_capture.deps()));
    try std.testing.expectEqualStrings("", help_capture.stderr.written());
    for ([_][]const u8{ "--check", "--yes", "--json", "restart" }) |fragment| {
        try std.testing.expect(std.mem.find(u8, help_capture.stdout.written(), fragment) != null);
    }
}

test "update CLI reports recovery and concurrent installation without claiming rollback or success" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { failure: anyerror, expected: []const u8 }{
        .{ .failure = error.RecoveryRequired, .expected = "A previous reirin update did not finish" },
        .{ .failure = error.UpdateInProgress, .expected = "already being installed" },
    };
    for (cases) |case| {
        var capture = CaptureOutput.init(alloc);
        defer capture.deinit();
        try writeUpdateFailure(alloc, capture.deps(), .{ .current_version = "abcdef123456", .status = .@"error" }, .json, case.failure);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, capture.stdout.written(), .{});
        defer parsed.deinit();
        const snapshot = parsed.value.object;
        try std.testing.expectEqualStrings(@errorName(case.failure), snapshot.get("code").?.string);
        try std.testing.expect(std.mem.find(u8, snapshot.get("error").?.string, case.expected) != null);
        try std.testing.expect(!snapshot.get("installed").?.bool);
        try std.testing.expect(!snapshot.get("restart_required").?.bool);
        try std.testing.expectEqualStrings("", capture.stderr.written());
    }
}
