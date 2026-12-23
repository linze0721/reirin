const std = @import("std");
const test_tier = @import("test_tier");
const test_env = @import("../shared/test_env.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const std_builtin = @import("builtin");
const command_admission = @import("../permissions/command_admission.zig");
const agent_runtime = @import("../agent/agent_runtime.zig");
const session_host = @import("../host/session_host.zig");
const localized_text = @import("../i18n/localized_text.zig");
const work_failure = @import("../agent/work_failure.zig");
const agent_stream_provider = @import("../agent/stream_provider.zig");
const code_action = @import("../agent/runtime/code_action.zig");
const runtime_tool_presentation = @import("../agent/runtime/tool_presentation.zig");
const startup_config = @import("../host/engine/startup_config.zig");
const shared_theme = @import("../shared/theme.zig");
const ui_render = @import("../../ui/render.zig");
const motion = @import("../../ui/motion.zig");
const app_runtime_setup = @import("../app/app_runtime_setup.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const secret = @import("../auth/secret.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const computer_runtime = @import("../computer/runtime.zig");
const computer_protocol = @import("../computer/protocol.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const context_contract = @import("../workspace/context_contract.zig");
const workspace_diagnostics = @import("../workspace/diagnostics.zig");
const gateway_provider = @import("../providers/gateway_provider.zig");
const model_catalog = @import("../providers/model_catalog.zig");
const subagent_model_contract = @import("../subagent/model_contract.zig");
const provider_set = @import("../providers/provider_set.zig");
const process_provider = @import("../execution/process_provider.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const diff_mod = @import("../output/diff.zig");
const committed_files_mod = @import("../tooling/committed_files.zig");
const file_mutation = @import("../tooling/file_mutation.zig");
const gateway_error_format = @import("../shared/gateway_error_format.zig");
const image_attachments = @import("../images/image_attachments.zig");
const hooks = @import("../hooks/hooks.zig");
const notification_sound = @import("../notifications/sound.zig");
const io_mod = @import("../shared/io.zig");
const session_title_generation = @import("../session/session_title_generation.zig");
const config_runtime = @import("../config/config_runtime.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const mcp_elicitation_interaction = @import("../mcp/elicitation_interaction.zig");
const mcp_elicitation = @import("../mcp/elicitation.zig");
const mcp_access_policy = @import("../mcp/access_policy.zig");
const mcp_model_catalog = @import("../mcp/model_catalog.zig");
const mcp_runtime = @import("../mcp/mcp_runtime.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const prompt_policy = @import("../config/prompt_policy.zig");
const output_style = @import("../config/output_style.zig");
const i18n = @import("../i18n/i18n.zig");
const cli_messages = @import("../i18n/messages/cli.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const auto_classifier_context = @import("../permissions/auto_classifier_context.zig");
const permission_request = @import("../permissions/permission_request.zig");
const permissions = @import("../permissions/permissions.zig");
const session_runtime = @import("../session/session.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const session_codec = @import("../session/session_codec.zig");
const session_usage = @import("../session/session_usage.zig");
const usage_report = @import("../session/usage_report.zig");
const session_child_store = @import("../session/session_child_store.zig");
const session_store = @import("../session/session_store.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const skill_presentation = @import("../skills/skill_presentation.zig");
const subagent_agent_adapter = @import("../subagent/agent_adapter.zig");
const subagent_authority = @import("../subagent/authority.zig");
const subagent_domain = @import("../subagent/domain.zig");
const subagent_execution = @import("../subagent/execution.zig");
const subagent_resume_admission = @import("../subagent/resume_admission.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const text_utils = @import("../shared/text_utils.zig");
const builtin_tools = @import("../../builtins/tools.zig");
const model_tool_schema = @import("../tooling/model_tool_schema.zig");
const tool_projection_mod = @import("../tooling/tool_projection.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");
const collections = @import("../shared/collections.zig");
const tool_result_errors = @import("../tooling/tool_result_errors.zig");
const tool_runtime = @import("../tooling/tool_runtime.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const web_fetch_runtime = @import("../tooling/web_fetch_runtime.zig");
const web_search_runtime = @import("../tooling/web_search_runtime.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const turn_evidence = @import("../agent/turn_evidence.zig");
const ask_presentation = @import("../../ui/ask_presentation.zig");
const code_action_presentation = @import("../../ui/transcript/code_action_presentation.zig");
const evidence_card_notice = @import("../../ui/transcript/evidence_card_notice.zig");
const url_opener = @import("../hosts/url_opener.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const ImageAttachment = types.ImageAttachment;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const SessionRuntime = session_runtime.SessionRuntime;
const ToolCall = types.ToolCall;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;
const ToolPermissionDecision = types.ToolPermissionDecision;
const WorkerEvent = worker_runtime.WorkerEvent;

const CodeTextCall = struct {
    call_id: []u8,
    presentation: code_action_presentation.Call,
    authoritative: bool = false,

    fn deinit(self: CodeTextCall, alloc: Allocator) void {
        mem_utils.free(alloc, self.call_id);
        mem_utils.free(alloc, self.presentation.tool_name);
        mem_utils.free(alloc, self.presentation.phrase);
        if (self.presentation.hint) |hint| mem_utils.free(alloc, hint);
    }
};

const CodeTextBlock = struct {
    card_id: []u8,
    group: types.ToolPresentationGroupId,
    calls: std.ArrayList(CodeTextCall) = .empty,
    finished: bool = false,

    fn deinit(self: *CodeTextBlock, alloc: Allocator) void {
        mem_utils.free(alloc, self.card_id);
        for (self.calls.items) |call| call.deinit(alloc);
        self.calls.deinit(alloc);
    }
};
const WorkerRuntime = worker_runtime.WorkerRuntime;

const ShellAction = enum {
    run,
    interact,
    stop,
};

const supports_headless_interrupt = switch (std_builtin.os.tag) {
    .windows, .wasi, .freestanding => false,
    else => true,
};

const HeadlessInterruptInstallError = error{HeadlessInterruptBusy};
const headless_interrupt_exit_code: u8 = 130;
const headless_termination_exit_code: u8 = 143;

const headless_interrupt = if (supports_headless_interrupt) struct {
    var coordinator_mutex: std.Io.Mutex = .init;
    var coordinator_active = false;
    var cancel_requested = std.atomic.Value(bool).init(false);
    var requested_signal = std.atomic.Value(u8).init(0);
    var test_after_reset_before_install: if (std_builtin.is_test) ?*const fn () void else void =
        if (std_builtin.is_test) null else {};
    var test_after_restore: if (std_builtin.is_test) ?*const fn () void else void =
        if (std_builtin.is_test) null else {};

    fn handle(signal: std.posix.SIG) callconv(.c) void {
        _ = requested_signal.cmpxchgStrong(
            0,
            @intCast(@intFromEnum(signal)),
            .seq_cst,
            .seq_cst,
        );
        cancel_requested.store(true, .seq_cst);
    }

    fn exitCode() u8 {
        return switch (@as(std.posix.SIG, @enumFromInt(requested_signal.load(.seq_cst)))) {
            std.posix.SIG.TERM => headless_termination_exit_code,
            else => headless_interrupt_exit_code,
        };
    }

    const Scope = struct {
        old_sigint_action: std.posix.Sigaction = undefined,
        old_sigterm_action: std.posix.Sigaction = undefined,
        installed: bool = false,

        fn install(enabled: bool) HeadlessInterruptInstallError!Scope {
            if (!enabled) return .{};
            coordinator_mutex.lockUncancelable(io_mod.getIo());
            defer coordinator_mutex.unlock(io_mod.getIo());
            if (coordinator_active) return error.HeadlessInterruptBusy;

            const action: std.posix.Sigaction = .{
                .handler = .{ .handler = handle },
                .mask = std.posix.sigemptyset(),
                .flags = 0,
            };
            var scope = Scope{};
            requested_signal.store(0, .seq_cst);
            cancel_requested.store(false, .seq_cst);
            if (std_builtin.is_test) {
                if (test_after_reset_before_install) |hook| hook();
            }
            std.posix.sigaction(std.posix.SIG.INT, &action, &scope.old_sigint_action);
            std.posix.sigaction(std.posix.SIG.TERM, &action, &scope.old_sigterm_action);
            coordinator_active = true;
            scope.installed = true;
            return scope;
        }

        fn restore(self: *Scope, redeliver: bool) void {
            if (!self.installed) return;
            coordinator_mutex.lockUncancelable(io_mod.getIo());
            defer coordinator_mutex.unlock(io_mod.getIo());
            std.debug.assert(coordinator_active);
            std.posix.sigaction(std.posix.SIG.INT, &self.old_sigint_action, null);
            std.posix.sigaction(std.posix.SIG.TERM, &self.old_sigterm_action, null);
            if (std_builtin.is_test) {
                if (test_after_restore) |hook| hook();
            }
            if (redeliver and cancel_requested.load(.seq_cst)) {
                const signal: std.posix.SIG = @enumFromInt(requested_signal.load(.seq_cst));
                _ = std.c.raise(signal);
            }
            coordinator_active = false;
            self.installed = false;
        }

        fn deinit(self: *Scope) void {
            self.restore(false);
        }

        fn restoreAndRedeliver(self: *Scope) void {
            self.restore(true);
        }

        fn requested(self: *const Scope) bool {
            return self.installed and cancel_requested.load(.seq_cst);
        }
    };
} else struct {
    fn exitCode() u8 {
        return headless_interrupt_exit_code;
    }

    const Scope = struct {
        fn install(_: bool) HeadlessInterruptInstallError!Scope {
            return .{};
        }

        fn deinit(_: *Scope) void {}

        fn restoreAndRedeliver(_: *Scope) void {}

        fn requested(_: *const Scope) bool {
            return false;
        }
    };
};

pub const Config = struct {
    locale: ?i18n.Locale = null,
    language_override: ?i18n.Language = null,
    auth_mode: credentials.AuthMode = .local,
    sync_updates: ?bool = null,
    command_usage: []const u8,
    default_agent_step_limit: usize,
    gateway_retry_count: usize,
    gateway_models_path: []const u8,
    provider_set: provider_set.Set,
    process_provider: process_provider.Provider = process_provider.unavailable_provider,
    prompt_policy: prompt_policy.Policy,
    skill_root_policy: skill_contract.RootPolicy,
    ignored_list_entries: []const []const u8,
    max_list_entries: usize,
    max_read_file_bytes: usize,
    max_read_file_lines: usize,
    max_read_file_line_len: usize,
    max_command_output_bytes: usize,
    max_tool_result_bytes: usize,
    mode_registry: mode_registry.Registry,
    load_mcp_runtime: mcp_runtime.LoadRuntimeFn,
    context_limit_overrides: []const config_runtime.context_limits.Override = &.{},
    additional_directories: []const []const u8 = &.{},
    saved_directories_suppressed: bool = false,
};

/// Host-owned state a headless tool context borrows. Every pointer must
/// outlive the returned context.
pub const HeadlessToolHost = struct {
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    tool_registry: tool_dispatch.Registry,
    context_registry: context_contract.Registry,
    permission_mode: PermissionMode,
    grants: []const PermissionGrant = &.{},
    rules: types.PermissionRuleSet = .{},
    max_tool_result_bytes: usize,
    context_limits: config_runtime.context_limits.Values = .{},
    session_search: bool = false,
    architecture: bool = false,
    shinu: bool = false,
    worker: *WorkerRuntime,
    session: *SessionRuntime,
    session_allocator: Allocator,
    cancel_flag: *std.atomic.Value(bool),
    output_chunk_ctx: *anyopaque,
    on_output_chunk: command_output_content.Callback,
    read_action_authority: ?tool_runtime.ReadActionAuthority = null,
    lifecycle_scope: hooks.Scope,
};

/// Noninteractive tool context shared by `reirin ask` and `reirin-mcp`:
/// the configured gateway, file limits and permission policy, with no
/// permission prompter or interactive question host.
pub fn headlessToolContext(cfg: Config, host: HeadlessToolHost) tool_runtime.Context {
    return .{
        .session_search = host.session_search,
        .workspace_root = host.workspace_root,
        .access_scope = host.access_scope,
        .ignored_list_entries = cfg.ignored_list_entries,
        .max_list_entries = cfg.max_list_entries,
        .max_read_file_bytes = cfg.max_read_file_bytes,
        .max_read_file_lines = cfg.max_read_file_lines,
        .max_read_file_line_len = cfg.max_read_file_line_len,
        .max_command_output_bytes = cfg.max_command_output_bytes,
        .max_tool_result_bytes = host.max_tool_result_bytes,
        .api_key = "",
        .model = "",
        .gateway_retry_count = cfg.gateway_retry_count,
        .gateway_chat_url = "",
        .provider_set = cfg.provider_set,
        .gateway_models_path = cfg.gateway_models_path,
        .agent_step_limit = 0,
        .permission_mode = host.permission_mode,
        .permission_grants = host.grants,
        .session_grants = host.grants,
        .permission_rules = host.rules,
        .read_action_authority = host.read_action_authority,
        .tool_registry = host.tool_registry,
        .worker = host.worker,
        .cancel_flag = host.cancel_flag,
        .session = host.session,
        .session_allocator = host.session_allocator,
        .context_limits = host.context_limits,
        .context_registry = host.context_registry,
        .output_chunk_ctx = host.output_chunk_ctx,
        .on_output_chunk = host.on_output_chunk,
        .interactive = false,
        .lifecycle_scope = host.lifecycle_scope,
    };
}

fn runAskChild(
    raw: ?*anyopaque,
    turn: *subagent_execution.TurnContext,
    message: subagent_domain.QueuedMessage,
    admission: subagent_domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) subagent_execution.ServiceError!subagent_execution.RunOutcome {
    const ctx: *AskContext = @ptrCast(@alignCast(raw.?));
    var child_projection = ctx.session_host.state.cfg.mode_registry.buildModelToolProjection(
        ctx.alloc,
        ctx.session_host.state.tool_set,
        ctx.session_host.state.mode_id,
        .{
            .permission_mode = admission.permission_mode,
            .tool_call_mode = ctx.session_host.state.tool_call_mode,
            .permission_rules = admission.rules,
            .subagent_available = true,
            .skills_available = ctx.session_host.state.loaded_skills.skills.len > 0,
            .mcp_available = if (ctx.session_host.state.mcp) |mcp| mcp.hasConfiguredServers() else false,
            .web_search_available = ctx.session_host.state.cfg.provider_set.searchRoute() != null,
            .gateway_available = false,
            .session_search = ctx.session_host.state.session_search,
            .architecture = ctx.session_host.state.architecture,
            .shinu = ctx.session_host.state.shinu,
            .retained_tool_results_available = false,
            .computer_use = false,
        },
    ) catch return error.OutOfMemory;
    defer child_projection.deinit(ctx.alloc);
    return subagent_agent_adapter.run(.{
        .host = ctx.session_host.state.subagent_host orelse return error.ProviderFailed,
        .tool_context = ctx.toolContext(),
        .provider_set = ctx.session_host.state.cfg.provider_set,
        .system_prompt = ctx.session_host.state.cfg.prompt_policy.system_prompt,
        .model_prompt_overlay = ctx.session_host.state.cfg.prompt_policy.modelPromptOverlay(admission.model),
        .git_style_prompt = ctx.session_host.state.cfg.prompt_policy.git_style_prompt,
        .auto_compaction = ctx.session_host.state.auto_compaction,
        .compaction_trigger_tokens = if (ctx.session_host.state.compaction_trigger_k) |tokens| @as(usize, tokens) * 1000 else null,
        .tool_call_mode = ctx.session_host.state.tool_call_mode,
        .computer_native_tools = ctx.session_host.state.computer_native_tools,
        .code_language = ctx.session_host.state.code_language,
        .speculation = ctx.session_host.state.speculation,
        .skill_catalog = .{ .skills = ctx.session_host.state.loaded_skills.skills, .diagnostics = ctx.session_host.state.loaded_skills.diagnostics },
        .advertised_tool_names = child_projection.advertised_names,
        .advertised_functions = child_projection.advertised_functions,
        .custom_tool_guidance = child_projection.custom_guidance,
        .context_registry = ctx.session_host.state.context_registry,
        .context_enabled = ctx.session_host.state.context_enabled,
        .project_context = ctx.modelVisibleProjectContext(),
        .lifecycle_view = ctx.session_host.state.lifecycle_view,
    }, turn, message, admission, cancel);
}

pub const PromptRunResult = struct {
    exit_code: u8,
    assistant_output: []u8,
    final_output: []u8 = &.{},
    interrupted: bool = false,
    model: []u8 = &.{},
    session_id: []u8 = &.{},
    tool_calls: []ToolCallRecord = &.{},
    step_count: usize = 0,
    /// Owned slug of the provider that served the last gateway request;
    /// empty when the provider did not report routing metadata.
    resolved_provider: []u8 = &.{},
    error_code: ?[]const u8 = null,
    auth_failure: ?auth_runtime.FailureSnapshot = null,
    recovery: ?types.RouteRecoveryStatus = null,
    recovery_durable: bool = false,
    evidence_card: ?turn_evidence.Card = null,
    usage: types.Usage = .{},

    pub fn deinit(self: PromptRunResult, alloc: Allocator) void {
        mem_utils.free(alloc, self.assistant_output);
        mem_utils.free(alloc, self.final_output);
        mem_utils.free(alloc, self.model);
        mem_utils.free(alloc, self.resolved_provider);
        mem_utils.free(alloc, self.session_id);
        freeToolCallRecords(alloc, self.tool_calls);
        if (self.evidence_card) |card| card.deinit(alloc);
    }
};

inline fn failPromptRunResult(err: anytype) @TypeOf(err)!PromptRunResult {
    return @errorCast(failPromptRunResultDynamic(err));
}

noinline fn failPromptRunResultDynamic(err: anyerror) anyerror!PromptRunResult {
    return err;
}

/// Resume selector parsed from reirin ask --resume.
const ResumeTarget = session_store.ResumeTarget;

const AskOptions = struct {
    prompt: []u8,
    resume_target: ?ResumeTarget = null,
    permission_override: ?PermissionMode = null,
    model_override: ?[]u8 = null,
    effort_override: ?types.ReasoningEffort = null,
    fast_override: ?bool = null,
    output_style_override: ?output_style.Style = null,
    language_override: ?i18n.Language = null,
    image_paths: std.ArrayList([]u8) = .empty,
    images: std.ArrayList(ImageAttachment) = .empty,
    system_prompt_override: ?[]u8 = null,
    json_output: bool = false,
    prompt_permissions: bool = false,
    timeout_ms: ?usize = null,
    deadline_ms: ?usize = null,
    closeout_audit: bool = false,
    quiet: bool = false,
    verbose: bool = false,
    no_save: bool = false,
    no_color: bool = false,
    continue_recovery: bool = false,

    fn deinit(self: *AskOptions, alloc: Allocator) void {
        mem_utils.free(alloc, self.prompt);
        for (self.image_paths.items) |p| mem_utils.free(alloc, p);
        self.image_paths.deinit(alloc);
        for (self.images.items) |image| types.freeImageAttachment(alloc, image);
        self.images.deinit(alloc);
        if (self.system_prompt_override) |s| mem_utils.free(alloc, s);
        if (self.model_override) |m| mem_utils.free(alloc, m);
    }
};

const ToolCallRecord = struct {
    name: []u8,
    status: []u8,
    action: ?ShellAction = null,
    error_category: ?workspace_diagnostics.ToolCallOutcome = null,
    error_code: ?[]u8 = null,
    command_result_json: ?[]u8 = null,
    ask_question_text: ?[]u8 = null,
    web_search_completion: ?types.WebSearchCompletion = null,
    web_fetch_completion: ?types.WebFetchCompletion = null,
};

const PendingToolProgress = struct {
    call_id: []u8,
    tool_name: []u8,
    text: ?[]u8 = null,
    visible: bool = false,

    fn deinit(self: PendingToolProgress, alloc: Allocator) void {
        mem_utils.free(alloc, self.call_id);
        mem_utils.free(alloc, self.tool_name);
        if (self.text) |text| mem_utils.free(alloc, text);
    }
};

fn freeToolCallRecord(alloc: Allocator, record: ToolCallRecord) void {
    mem_utils.free(alloc, record.name);
    mem_utils.free(alloc, record.status);
    if (record.error_code) |code| mem_utils.free(alloc, code);
    if (record.command_result_json) |json| mem_utils.free(alloc, json);
    if (record.ask_question_text) |text| mem_utils.free(alloc, text);
}

fn freeToolCallRecords(alloc: Allocator, records: []ToolCallRecord) void {
    for (records) |record| freeToolCallRecord(alloc, record);
    mem_utils.free(alloc, records);
}

const WriteFn = *const fn (?*anyopaque, []const u8) anyerror!void;
const PermissionApprovalPromptResult = enum {
    approve,
    deny,
    unavailable,
};
const NotifyAttentionFn = *const fn (?*anyopaque) void;
const PermissionApprovalPromptFn = *const fn (?*anyopaque, ?*anyopaque, WriteFn, []const u8, ?*anyopaque, NotifyAttentionFn, i18n.Locale) anyerror!PermissionApprovalPromptResult;
const IsTtyFn = *const fn (?*anyopaque) bool;
const LoadStartupStateFn = *const fn (Allocator, usize) anyerror!startup_config.StartupState;
const LoadStartupStateWithAuthModeFn = *const fn (Allocator, usize, credentials.AuthMode) anyerror!startup_config.StartupState;
const InitializeSessionStoresFn = *const fn (*AskContext) anyerror!void;
const LoadSkillsFn = *const fn (
    Allocator,
    []const u8,
    skill_contract.RootPolicy,
) app_runtime_setup.LoadSkillsError!app_runtime_setup.LoadedSkills;
const ProcessQueuedPromptFn = *const fn (*agent_runtime.Agent, *const agent_runtime.AgentRuntimeDeps, ?agent_runtime.SemanticPresentationSink, agent_runtime.LifecycleContext, agent_runtime.Config, worker_runtime.QueuedPrompt) anyerror!void;
const DiscardPristineSessionFn = *const fn (?*anyopaque, *AskContext, *session_store.LoadedWritableSession) session_store.PristineDiscardDisposition;
const PersistYoloAcknowledgmentFn = *const fn (Allocator) config_runtime.CommitAttempt;

const RunDeps = struct {
    locale: i18n.Locale = .en,
    auto_locale: i18n.Locale = .en,
    stdin_ctx: ?*anyopaque = null,
    stdout_ctx: ?*anyopaque = null,
    stderr_ctx: ?*anyopaque = null,
    permission_approval_prompt_ctx: ?*anyopaque = null,
    write_stdout: WriteFn = writeRealStdout,
    write_stderr: WriteFn = writeRealStderr,
    permission_approval_prompt: PermissionApprovalPromptFn = promptRealPermissionApproval,
    stdin_is_tty: IsTtyFn = realStdinIsTty,
    stdout_is_tty: IsTtyFn = realStdoutIsTty,
    stderr_is_tty: IsTtyFn = realStderrIsTty,
    /// Width usage errors wrap at: the stderr terminal, else 80.
    stderr_columns: *const fn () usize = command_specs.stderrUsageColumns,
    load_startup_state: LoadStartupStateFn = startup_config.loadStartupState,
    load_startup_state_with_auth_mode: LoadStartupStateWithAuthModeFn = startup_config.loadStartupStateWithAuthMode,
    initialize_session_stores: InitializeSessionStoresFn = initializeSessionStoresDefault,
    load_skills: LoadSkillsFn = app_runtime_setup.loadSkills,
    context_registry: context_contract.Registry,
    tool_set: tool_set_contract.ToolSet,
    load_mcp_runtime: mcp_runtime.LoadRuntimeFn,
    process_queued_prompt: ProcessQueuedPromptFn = session_host.execute,
    persist_yolo_acknowledgment: PersistYoloAcknowledgmentFn = persistYoloAcknowledgmentDefault,
    discard_pristine_session_ctx: ?*anyopaque = null,
    discard_pristine_session: DiscardPristineSessionFn = discardPristineSessionDefault,
    install_headless_interrupt: bool = false,
    stdin_source: StdinSource = .real,
};

const OutputMode = enum {
    quiet,
    json,
    raw,
    terminal,
    terminal_no_color,

    fn isTerminal(self: OutputMode) bool {
        return self == .terminal or self == .terminal_no_color;
    }

    fn capturesJson(self: OutputMode) bool {
        return self == .json;
    }
};

const RunOptions = struct {
    resolved_locale: ?*i18n.Locale = null,
    output_mode: OutputMode,
    prompt_permissions: bool = false,
    images: []const ImageAttachment = &.{},
    command_timeout_ms: ?usize = null,
    turn_deadline_ms: ?usize = null,
    closeout_audit: bool = false,
    save_session: bool = true,
    resume_target: ?ResumeTarget = null,
    color_enabled: bool = true,
    continue_recovery: bool = false,
    model_override: ?[]const u8 = null,
    effort_override: ?types.ReasoningEffort = null,
    fast_override: ?bool = null,
    output_style_override: ?output_style.Style = null,
    language_override: ?i18n.Language = null,
    deps: RunDeps,
};

fn buildAskGatewayToolProjection(
    alloc: Allocator,
    registry: mode_registry.Registry,
    tool_set: tool_set_contract.ToolSet,
    mode_id: []const u8,
    options: tool_projection_mod.Options,
    has_child_capability: bool,
) !tool_projection_mod.EffectiveToolProjection {
    var projected_tools: std.ArrayList(tool_dispatch.Tool) = .empty;
    defer projected_tools.deinit(alloc);
    try projected_tools.ensureTotalCapacity(alloc, tool_set.registry.tools.len + 1);

    var saw_shell = false;
    var saw_shell_wait = false;
    for (tool_set.registry.tools) |tool| {
        var spec = tool;
        // Omit headless `subagent` from advertised Turn-1 schemas when unavailable
        // in single-session `reirin ask` while preserving underlying registry definitions.
        if (std.mem.eql(u8, spec.name, "subagent") and !options.subagent_available) {
            spec.model_visible = false;
        }
        if (spec.executor_kind == .terminal and std.mem.eql(u8, spec.name, "shell")) {
            saw_shell = true;
            if (!has_child_capability) {
                spec = builtin_tools.shellProcessOnlySpec();
            }
        } else if (std.mem.eql(u8, spec.name, "shell_wait")) {
            saw_shell_wait = true;
            if (!has_child_capability) {
                spec.model_visible = false;
            }
        }
        projected_tools.appendAssumeCapacity(spec);
    }

    var projected_order: std.ArrayList([]const u8) = .empty;
    defer projected_order.deinit(alloc);
    try projected_order.ensureTotalCapacity(alloc, tool_set.order.len + 1);
    for (tool_set.order) |tool_name| {
        projected_order.appendAssumeCapacity(tool_name);
        if (has_child_capability and !saw_shell_wait and std.mem.eql(u8, tool_name, "shell")) {
            if (comptime @hasDecl(builtin_tools, "shell_wait")) {
                projected_order.appendAssumeCapacity("shell_wait");
            }
        }
    }
    if (has_child_capability and saw_shell and !saw_shell_wait) {
        if (comptime @hasDecl(builtin_tools, "shell_wait")) {
            projected_tools.appendAssumeCapacity(builtin_tools.shell_wait);
        }
    }

    return registry.buildModelToolProjection(
        alloc,
        .{
            .registry = .{ .tools = projected_tools.items },
            .order = projected_order.items,
            .read_only_tool_names = tool_set.read_only_tool_names,
        },
        mode_id,
        options,
    );
}

const StdinSource = union(enum) {
    real,
    tty,
    bytes: []const u8,
    read_error,
};

const stdin_prompt_resource_byte_limit: usize = 8 * 1024 * 1024;

/// Runtime, authority, and persistence belong to the in-process SessionHost.
/// AskContext below is its CLI output, presentation, and stdio adapter.
const AskProductState = struct {
    cfg: Config,
    context_registry: context_contract.Registry,
    tool_set: tool_set_contract.ToolSet,
    workspace_root: []const u8,
    workspace_access: workspace_access.WorkspaceAccess = .{},
    api_key: []const u8 = "",
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    provider: model_provider.ProviderId = .unselected,
    model_catalog_access: credentials.CatalogAccess = .{ .public_only = .no_credential },
    model: []const u8 = "",
    review_model: provider_set.ReviewModel = .{},
    agent_step_limit: usize = 0,
    max_tool_result_bytes: usize = 64 * 1024,
    context_limits: config_runtime.context_limits.Values = .{},
    fast_mode: bool = false,
    effort: types.ReasoningEffort = .auto,
    output_style: output_style.Style = .result_first,
    language: i18n.Language = .auto,
    locale: i18n.Locale = .en,
    compaction_strategy: config_runtime.compaction_strategy.Strategy = .summary,
    auto_compaction: bool = true,
    compaction_trigger_k: ?u32 = null,
    snapcompact_overflow: config_runtime.snapcompact_overflow.Policy = .summarize,
    tool_call_mode: config_runtime.tool_call_mode.Mode = .native,
    computer_use: bool = false,
    computer_virtual_desktop: bool = false,
    session_search: bool = false,
    architecture: bool = false,
    shinu: bool = false,
    computer_native_tools: config_runtime.computer_native_tools.ComputerNativeTools = .off,
    code_language: config_runtime.code_language.Language = .javascript,
    speculation: bool = true,
    cot_review: bool = false,
    permission_mode: PermissionMode = .ask,
    permission_rules: types.PermissionRuleSet = .{},
    session_grants: []PermissionGrant = &.{},
    permission_grants_mutex: std.Io.Mutex = .init,
    mode_id: []const u8,
    auto_classifier: permission_auto_classifier.Classifier =
        permission_auto_classifier.Classifier.disabled(),
    worker: WorkerRuntime = .{},
    terminal_client: terminal_client_runtime.Runtime = .{},
    computer_runtime: ?*computer_runtime.Runtime = null,
    managed_executions: managed_execution.Runtime,
    ephemeral_command_replay: command_replay_store.EphemeralStore,
    subagent_host: ?*subagent_tool_host.Runtime = null,
    loaded_skills: app_runtime_setup.LoadedSkills = .{},
    store: ?session_store.Store = null,
    writable: ?session_store.LoadedWritableSession = null,
    session_write_mutex: std.Io.Mutex = .init,
    requested_resume: ?ResumeTarget = null,
    seed_model: []const u8 = "",
    command_timeout_ms: ?usize = null,
    session: SessionRuntime,
    skills_dir: []u8 = &.{},
    context_snapshot: context_contract.GatheredContextSnapshot = .{},
    context_enabled: bool = true,
    mcp: ?*mcp_runtime.McpRuntime = null,
    mcp_elicitation_capabilities: mcp_elicitation.Capabilities = .{},
    web_fetch_runtime: web_fetch_runtime.Runtime = web_fetch_runtime.Runtime.init(.{}),
    web_search_runtime: web_search_runtime.Runtime,
    capability_resolver: gateway_provider.CapabilityResolver = .{},
    lifecycle_runtime: hooks.Runtime,
    lifecycle_view: hooks.RuntimeView,
    active_turn_id: u64 = 0,
    image_snapshot_temp_dir: ?[]u8 = null,
    prompt_snapshot_committed: bool = false,
};

const AskContext = struct {
    alloc: Allocator,
    session_host: session_host.InProcess(AskProductState),
    deps: RunDeps,
    /// Owned slug of the provider that served the latest gateway request this
    /// run, reported by the gateway's routing metadata.
    resolved_provider: ?[]u8 = null,
    use_process_interrupt_flag: bool = false,
    failed: bool = false,
    typed_error_code: ?[]const u8 = null,
    auth_failure: ?auth_runtime.FailureSnapshot = null,
    output_mode: OutputMode = .raw,
    prompt_permissions: bool = false,
    presenter: ?*ask_presentation.Runtime = null,
    pending_tool_progress: std.ArrayList(PendingToolProgress) = .empty,
    deferred_tool_progress: std.ArrayList([]u8) = .empty,
    /// Presentation group of the latest code card in machine output modes.
    code_action_group: ?types.ToolPresentationGroupId = null,
    pending_tool_progress_mutex: std.Io.Mutex = .init,
    raw_boundary_pending: bool = false,
    response_output_start: usize = 0,
    response_restart_pending: bool = false,
    raw_trailing_newlines: u8 = 0,
    raw_has_output: bool = false,
    /// Display-only stream prefix; canonical source and JSON never use it.
    code_display_source: std.ArrayList(u8) = .empty,
    code_display_bytes: usize = 0,
    code_display_hidden: bool = false,
    code_text_blocks: std.ArrayList(CodeTextBlock) = .empty,
    command_output_line_open: bool = false,
    /// Stderr is a terminal: progress rows take the TUI's `▸` tool marker and
    /// command output nests under a `⎿` rail. Redirected stderr stays plain.
    stderr_rows_decorated: bool = false,
    /// Rows of the current command's output already written to stderr.
    command_output_rows: usize = 0,
    assistant_output: std.ArrayList(u8) = .empty,
    final_output: std.ArrayList(u8) = .empty,
    tool_call_records: std.ArrayList(ToolCallRecord) = .empty,
    tool_call_records_mutex: std.Io.Mutex = .init,
    web_search_progress_mutex: std.Io.Mutex = .init,
    step_count: usize = 0,
    notification_player: ?notification_sound.Player = null,
    last_recovery_status: ?types.RouteRecoveryStatus = null,
    committed_files: committed_files_mod.Ledger = .{},
    committed_files_mutex: std.Io.Mutex = .init,

    fn init(alloc: Allocator, cfg: Config, deps: RunDeps, workspace_root: []const u8) !AskContext {
        return .{
            .alloc = alloc,
            .deps = deps,
            .session_host = try session_host.InProcess(AskProductState).init(alloc, .{
                .cfg = cfg,
                .context_registry = deps.context_registry,
                .tool_set = deps.tool_set,
                .workspace_root = workspace_root,
                .mode_id = cfg.mode_registry.default_mode_id,
                .session = .{},
                .web_search_runtime = web_search_runtime.Runtime.init(.{}),
                .terminal_client = terminal_client_runtime.Runtime.init(cfg.process_provider),
                .managed_executions = managed_execution.Runtime.init(alloc),
                .ephemeral_command_replay = command_replay_store.EphemeralStore.init(alloc),
                .lifecycle_runtime = hooks.Runtime.init(alloc),
                .lifecycle_view = hooks.RuntimeView.empty(),
            }),
        };
    }

    fn configureNotifications(
        self: *AskContext,
        turn_end: bool,
        attention_required: bool,
    ) !void {
        self.notification_player = notification_sound.Player.init(.{
            .ctx = self,
            .emit = emitAskNotificationBell,
        });
        try self.session_host.state.lifecycle_runtime.registerPostTurnEnd(.{
            .name = "reirin.computer.release_all",
            .ctx = self,
            .run = postTurnEndComputer,
        });
        if (turn_end) {
            try self.session_host.state.lifecycle_runtime.registerPostTurnEnd(.{
                .name = "reirin.sound.turn_end",
                .ctx = self,
                .run = postTurnEndNotification,
            });
        }
        if (attention_required) {
            try self.session_host.state.lifecycle_runtime.registerAttentionRequired(.{
                .name = "reirin.sound.attention_required",
                .ctx = self,
                .run = attentionRequiredNotification,
            });
        }
        self.session_host.state.lifecycle_view = self.session_host.state.lifecycle_runtime.freeze();
    }

    fn postTurnEndComputer(raw: *anyopaque, input: hooks.PostTurnEndInput) hooks.HandlerError!void {
        const self: *AskContext = @ptrCast(@alignCast(raw));
        if (input.invocation.scope.kind != .ask) return;
        const turn_id = input.invocation.turn_id orelse return;
        if (self.session_host.state.computer_runtime) |runtime| runtime.releaseAllForTurn(turn_id);
    }

    fn configureComputerRuntime(self: *AskContext) !bool {
        if (!self.session_host.state.computer_use) return false;
        if (self.session_host.state.writable) |*writable| {
            if (writable.external_prompt_origin == .persistent_child) return false;
        }
        if (self.session_host.state.computer_runtime != null) return true;
        const runtime = try self.alloc.create(computer_runtime.Runtime);
        runtime.* = computer_runtime.Runtime.init(self.alloc, .{
            .virtual_desktop = self.session_host.state.computer_virtual_desktop,
            .allow_local = @import("builtin").os.tag == .linux or @import("builtin").os.tag == .macos,
        });
        self.session_host.state.computer_runtime = runtime;
        return true;
    }

    fn dispatchAttentionRequired(self: *AskContext, kind: hooks.AttentionKind) void {
        agent_runtime.dispatchAttentionRequiredCheckpoint(self.lifecycleContext(), .{
            .turn_id = self.session_host.state.active_turn_id,
            .kind = kind,
        });
    }

    fn postTurnEndNotification(
        raw: *anyopaque,
        input: hooks.PostTurnEndInput,
    ) hooks.HandlerError!void {
        const self: *AskContext = @ptrCast(@alignCast(raw));
        if (input.invocation.scope.kind != .ask) return;
        const cue: notification_sound.Cue = switch (input.outcome) {
            .completed => .success,
            .failed => .@"error",
            .interrupted, .paused => return,
        };
        self.playNotification(.turn_end, cue);
    }

    fn attentionRequiredNotification(
        raw: *anyopaque,
        input: hooks.AttentionRequiredInput,
    ) hooks.HandlerError!void {
        const self: *AskContext = @ptrCast(@alignCast(raw));
        if (input.invocation.scope.kind != .ask) return;
        self.playNotification(.attention_required, .success);
    }

    fn playNotification(
        self: *AskContext,
        kind: notification_sound.Kind,
        cue: notification_sound.Cue,
    ) void {
        const player = if (self.notification_player) |*configured|
            configured
        else {
            telemetry.log(
                .warn,
                "notifications",
                .{ .turn_id = self.session_host.state.active_turn_id },
                "notification delivery dropped kind={s} reason=player_not_configured",
                .{@tagName(kind)},
            );
            return;
        };
        telemetry.log(.info, "notifications", .{ .turn_id = self.session_host.state.active_turn_id }, "sound play kind={s} cue={s}", .{ @tagName(kind), @tagName(cue) });
        switch (kind) {
            .attention_required => player.playAttention(cue),
            .turn_end => player.play(cue),
        }
    }

    fn deinit(self: *AskContext) void {
        defer self.session_host.deinit();
        var environment_scope = self.session_host.environment.bind();
        defer environment_scope.deinit();
        if (self.session_host.state.subagent_host) |subagent_host| subagent_host.deinit();
        self.session_host.state.subagent_host = null;
        if (self.session_host.state.computer_runtime) |runtime| {
            runtime.deinit();
            self.alloc.destroy(runtime);
        }
        self.session_host.state.managed_executions.deinit();
        self.session_host.state.terminal_client.deinit();
        self.session_host.state.workspace_access.deinit(self.alloc);
        self.session_host.state.worker.deinit(std.heap.c_allocator);
        self.session_host.state.session.usage.finishReconciliationBeforeShutdown();
        self.session_host.state.session.usage.finishProfilePublicationsBeforeShutdown();
        self.session_host.state.session.usage.configurePublicationSink(null);
        self.session_host.state.session.usage.configureCheckpointSink(null);
        if (self.session_host.state.writable) |*writable| {
            if (self.session_host.state.session.usage.isDirty()) {
                flushAskSessionUsage(self, writable) catch |err| {
                    telemetry.log(
                        .err,
                        "session",
                        .{ .turn_id = self.session_host.state.active_turn_id },
                        "failed to flush ask session usage err={s}",
                        .{@errorName(err)},
                    );
                };
            }
        }
        self.session_host.state.web_fetch_runtime.deinit(self.alloc);
        self.session_host.state.capability_resolver.deinit(self.alloc);
        self.session_host.state.lifecycle_runtime.deinit();
        if (self.session_host.state.writable) |*writable| writable.deinit(self.alloc);
        self.session_host.state.writable = null;
        if (self.session_host.state.store) |*store| store.deinit(self.alloc);
        self.session_host.state.ephemeral_command_replay.deinit();
        self.session_host.state.permission_rules.deinit(self.alloc);
        self.committed_files.deinit(self.alloc);
        types.freePermissionGrantSlice(self.alloc, self.session_host.state.session_grants);
        self.session_host.state.session.deinit(self.alloc);
        mem_utils.free(self.alloc, self.session_host.state.skills_dir);
        self.session_host.state.context_snapshot.deinit(self.alloc);
        if (self.session_host.state.mcp) |m| {
            m.retireAndWait();
            m.deinit();
            self.alloc.destroy(m);
        }
        if (self.session_host.state.image_snapshot_temp_dir) |path| {
            image_attachments.cleanupSnapshotDir(path);
            mem_utils.free(self.alloc, path);
        }
        self.assistant_output.deinit(self.alloc);
        self.final_output.deinit(self.alloc);
        self.code_display_source.deinit(self.alloc);
        for (self.code_text_blocks.items) |*block| block.deinit(self.alloc);
        self.code_text_blocks.deinit(self.alloc);
        for (self.pending_tool_progress.items) |progress| progress.deinit(self.alloc);
        self.pending_tool_progress.deinit(self.alloc);
        for (self.deferred_tool_progress.items) |progress| mem_utils.free(self.alloc, progress);
        self.deferred_tool_progress.deinit(self.alloc);
        for (self.tool_call_records.items) |record| {
            freeToolCallRecord(self.alloc, record);
        }
        self.tool_call_records.deinit(self.alloc);
        if (self.resolved_provider) |provider| mem_utils.free(self.alloc, provider);
        self.session_host.state.loaded_skills.deinit(self.alloc);
    }

    fn lifecycleContext(self: *AskContext) agent_runtime.LifecycleContext {
        return .{
            .view = self.session_host.state.lifecycle_view,
            .scope = .{
                .kind = .ask,
                .workspace_root = self.session_host.state.workspace_root,
                .session_id = if (self.session_host.state.writable) |*writable| writable.active_id else null,
            },
            .outcome_allocator = self.alloc,
        };
    }

    fn cancelFlag(self: *AskContext) *std.atomic.Value(bool) {
        if (comptime supports_headless_interrupt) {
            if (self.use_process_interrupt_flag) {
                return &headless_interrupt.cancel_requested;
            }
        }
        return &self.session_host.state.worker.worker_cancel_requested;
    }

    fn checkCancellation(self: *AskContext) !void {
        if (self.cancelFlag().load(.seq_cst)) return error.Cancelled;
    }

    fn processInterruptRequested(self: *const AskContext) bool {
        if (comptime supports_headless_interrupt) {
            return self.use_process_interrupt_flag and
                headless_interrupt.cancel_requested.load(.seq_cst);
        }
        return false;
    }

    fn imageSnapshotStorageDir(self: *AskContext) ![]u8 {
        const sessions_dir = if (self.session_host.state.store) |*store| store.sessions_dir else null;
        const session_id = if (self.session_host.state.writable) |*writable| writable.active_id else null;
        return session_store.imageSnapshotStorageDir(
            self.alloc,
            sessions_dir,
            session_id,
            &self.session_host.state.image_snapshot_temp_dir,
        );
    }

    fn captureImageAttachments(self: *AskContext, attachments: []ImageAttachment) !void {
        const snapshot_dir = try self.imageSnapshotStorageDir();
        defer mem_utils.free(self.alloc, snapshot_dir);
        try image_attachments.captureImageSnapshots(
            self.alloc,
            attachments,
            snapshot_dir,
            .{ .cancel_flag = self.cancelFlag() },
        );
    }

    fn initializeSessionStores(self: *AskContext) !void {
        var store = session_store.Store.init(self.alloc, self.session_host.state.workspace_root) catch |err| {
            if (err == error.OutOfMemory or self.session_host.state.requested_resume != null) return err;
            telemetry.event(
                .warn,
                "session",
                "ask_session_store_unavailable",
                .{ .turn_id = self.session_host.state.active_turn_id },
                "error={s}",
                .{@errorName(err)},
            );
            try self.writeStderr(cli_messages.text(self.session_host.state.locale, .ask_session_unavailable));
            try self.writeStderr(@errorName(err));
            try self.writeStderr(cli_messages.text(self.session_host.state.locale, .ask_continue_unsaved));
            return;
        };
        var store_owned = true;
        errdefer if (store_owned) store.deinit(self.alloc);

        const seed_preferences = session_codec.DurableSessionPreferences{
            .provider = self.session_host.state.provider,
            .model = @constCast(self.session_host.state.seed_model),
            .effort = self.session_host.state.effort,
            .fast_mode = self.session_host.state.fast_mode,
        };
        var writable = if (self.session_host.state.requested_resume) |target|
            try subagent_resume_admission.resumeForExternalPrompt(
                store,
                self.alloc,
                target,
                self.session_host.state.workspace_root,
                .{},
            )
        else blk: {
            var state = try freshAskState(self, seed_preferences);
            defer state.deinit(self.alloc);
            break :blk try store.startWritableSession(self.alloc, state);
        };
        var writable_owned = true;
        errdefer if (writable_owned) writable.deinit(self.alloc);

        if (self.session_host.state.requested_resume != null) {
            try self.session_host.state.session.restoreWithPermissionState(
                self.alloc,
                writable.state.conversation_language,
                writable.state.history,
                writable.state.permission_state,
            );
            session_runtime.updateStaleShellHandles(
                &self.session_host.state.session,
                self.alloc,
                writable.state.history,
                &self.session_host.state.managed_executions,
                .{ .turn_id = self.session_host.state.active_turn_id },
            );
            writable.releaseHydrationHistory(self.alloc);
            if (writable.state.usage) |usage| {
                try self.session_host.state.session.usage.restore(
                    self.alloc,
                    usage,
                    writable.state.created_at_ms,
                );
            }
        }

        const session_dir = try session_store.sessionDirPath(
            self.alloc,
            store.sessions_dir,
            writable.active_id,
        );
        defer mem_utils.free(self.alloc, session_dir);
        self.session_host.state.session.configureWebFetchArtifacts(self.alloc, session_dir);

        self.session_host.state.store = store;
        self.session_host.state.writable = writable;
        store_owned = false;
        writable_owned = false;

        if (self.session_host.state.requested_resume != null) {
            const preferences = self.session_host.state.writable.?.state.preferences;
            self.session_host.state.provider = preferences.provider;
            self.session_host.state.model = preferences.model;
            self.session_host.state.effort = preferences.effort;
            self.session_host.state.fast_mode = preferences.fast_mode;
        }
        self.session_host.state.subagent_host = subagent_tool_host.Runtime.create(
            self.alloc,
            &self.session_host.state.store.?,
            self.session_host.state.writable.?.active_id,
            .{ .context = self, .resolve_fn = resolveAskSubagentAuthority },
            .{ .context = self, .run_fn = runAskChild },
        ) catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            telemetry.log(
                .warn,
                "subagent",
                .{ .turn_id = self.session_host.state.active_turn_id },
                "ask subagent host unavailable root_id={s} err={s}",
                .{ self.session_host.state.writable.?.active_id, @errorName(err) },
            );
            break :blk null;
        };
    }

    fn toolContext(self: *AskContext) tool_runtime.Context {
        const state = &self.session_host.state;
        const provider_capabilities = state.cfg.provider_set.select(state.provider).capabilities;
        const web_search_backend = state.web_search_runtime.configureFromSet(state.cfg.provider_set, &state.session.usage, self.alloc);
        var tc = headlessToolContext(state.cfg, .{
            .workspace_root = state.workspace_root,
            .access_scope = state.workspace_access.scope(state.workspace_root),
            .tool_registry = self.toolRegistry(),
            .context_registry = state.context_registry,
            .permission_mode = state.permission_mode,
            .grants = state.session_grants,
            .rules = state.permission_rules,
            .max_tool_result_bytes = state.max_tool_result_bytes,
            .context_limits = state.context_limits,
            .session_search = state.session_search,
            .worker = &state.worker,
            .session = &state.session,
            .session_allocator = self.alloc,
            .cancel_flag = self.cancelFlag(),
            .output_chunk_ctx = @ptrCast(self),
            .on_output_chunk = onCommandOutputChunk,
            .read_action_authority = .{
                .context = @ptrCast(self),
                .resolve_fn = resolveReadActionPolicy,
                .grant_fn = retainSessionGrant,
            },
            .lifecycle_scope = self.lifecycleContext().scope,
        });
        tc.locale = displayLocale(self);
        tc.api_key = state.api_key;
        tc.agent_stream_provider = self.agentStreamProvider();
        tc.credential_source = state.credential_source;
        tc.account_id = state.account_id;
        tc.provider = state.provider;
        tc.provider_capabilities = provider_capabilities;
        tc.model = state.model;
        tc.tool_call_mode = state.tool_call_mode;
        tc.computer_native_tools = state.computer_native_tools;
        tc.computer_override = availableModelCapabilities(@ptrCast(self), state.model).computer_override;
        tc.review_model = &state.review_model;
        tc.agent_step_limit = state.agent_step_limit;
        tc.fast_mode = state.fast_mode;
        tc.effort = state.effort;
        tc.subagent_host = state.subagent_host;
        tc.subagent_caller_id = if (state.writable) |*writable| writable.active_id else null;
        tc.auto_classifier = self.admissionAutoClassifier();
        tc.permission_prompter = if (cliContextPermissionPromptAllowed(self)) .{
            .context = @ptrCast(self),
            .request_fn = requestCliPermission,
            .retain_grant_fn = retainSessionGrant,
        } else null;
        tc.root_turn_id = state.active_turn_id;
        tc.skills_dir = state.skills_dir;
        tc.context_enabled = state.context_enabled;
        tc.mcp_progress_ctx = @ptrCast(self);
        tc.on_mcp_progress = onMcpProgress;
        tc.session_child_capability = self.childCapabilityOrNull();
        tc.ephemeral_command_replay = state.managed_executions.replayStore();
        tc.terminal_client = &state.terminal_client;
        tc.computer_runtime = if (state.computer_use and
            (if (state.writable) |writable| writable.external_prompt_origin != .persistent_child else true))
            state.computer_runtime
        else
            null;
        tc.managed_executions = &state.managed_executions;
        tc.command_timeout_ms = state.command_timeout_ms;
        tc.web_fetch_runtime = &state.web_fetch_runtime;
        tc.web_fetch_artifact_store = state.session.webFetchArtifactStore();
        tc.web_fetch_artifact_error = state.session.webFetchArtifactError();
        tc.web_fetch_progress_ctx = @ptrCast(self);
        tc.on_web_fetch_progress = onWebFetchProgress;
        tc.web_search_runtime_ready = web_search_backend != null;
        tc.web_search_backend = web_search_backend;
        tc.web_search_progress_ctx = @ptrCast(self);
        tc.committed_files = &self.committed_files;
        tc.on_web_search_progress = onWebSearchProgress;
        tc.model_capability_resolver = .{
            .ctx = @ptrCast(self),
            .resolve_fn = resolveModelCapabilities,
        };
        tc.model_override_resolver = .{
            .context = @ptrCast(self),
            .resolve_fn = resolveModelOverride,
        };
        tc.lifecycle_view = state.lifecycle_view;
        if (state.mcp != null) {
            tc.mcp_ctx = @ptrCast(self);
            tc.mcp_has_tool = mcpHasTool;
            tc.mcp_validate_tool = mcpValidateTool;
            tc.mcp_call_tool = mcpCallTool;
            tc.mcp_search_tools = mcpSearchTools;
            tc.mcp_tool_schema = mcpToolSchemaJson;
            tc.mcp_snapshot_tool = mcpSnapshotTool;
            tc.mcp_call_feature = mcpCallFeature;
            if (state.mcp_elicitation_capabilities.any()) {
                tc.mcp_input_responder = .{
                    .context = @ptrCast(self),
                    .capabilities = state.mcp_elicitation_capabilities,
                    .legacy_url_manual_completion = true,
                    .callback = respondToAskMcpInput,
                };
            }
        }
        return tc;
    }

    fn resolveReadActionPolicy(raw_ctx: *anyopaque, arena: Allocator) anyerror!tool_runtime.ReadActionPolicy {
        const self: *AskContext = @ptrCast(@alignCast(raw_ctx));
        self.session_host.state.permission_grants_mutex.lockUncancelable(io_mod.getIo());
        defer self.session_host.state.permission_grants_mutex.unlock(io_mod.getIo());
        const grants = try types.dupePermissionGrantSlice(arena, self.session_host.state.session_grants);
        errdefer types.freePermissionGrantSlice(arena, grants);
        var rules = try types.dupePermissionRuleSet(arena, self.session_host.state.permission_rules);
        errdefer rules.deinit(arena);
        return .{
            .mode = self.session_host.state.permission_mode,
            .grants = grants,
            .rules = rules,
            .state = try self.session_host.state.session.snapshotPermissionState(arena),
        };
    }

    fn retainSessionGrant(raw_ctx: *anyopaque, tool_name: []const u8, target_path: []const u8) !void {
        const self: *AskContext = @ptrCast(@alignCast(raw_ctx));
        self.session_host.state.permission_grants_mutex.lockUncancelable(io_mod.getIo());
        defer self.session_host.state.permission_grants_mutex.unlock(io_mod.getIo());
        for (self.session_host.state.session_grants) |grant| {
            if (std.mem.eql(u8, grant.tool_name, tool_name) and
                std.mem.eql(u8, grant.target_path, target_path)) return;
        }
        const name = try mem_utils.dupe(self.alloc, tool_name);
        errdefer mem_utils.free(self.alloc, name);
        const target = try mem_utils.dupe(self.alloc, target_path);
        errdefer mem_utils.free(self.alloc, target);
        const next = try self.alloc.alloc(PermissionGrant, self.session_host.state.session_grants.len + 1);
        if (self.session_host.state.session_grants.len != 0) {
            @memcpy(next[0..self.session_host.state.session_grants.len], self.session_host.state.session_grants);
            mem_utils.free(self.alloc, self.session_host.state.session_grants);
        }
        next[next.len - 1] = .{ .tool_name = name, .target_path = target };
        self.session_host.state.session_grants = next;
    }

    fn childCapabilityOrNull(self: *AskContext) ?*session_child_store.SessionChildCapability {
        const writable = if (self.session_host.state.writable) |*value| value else return null;
        return writable.childCapability() catch |err| {
            telemetry.log(.warn, "session", .{ .turn_id = self.session_host.state.active_turn_id }, "ask child capability unavailable err={s}", .{@errorName(err)});
            return null;
        };
    }

    fn modelVisibleProjectContext(self: *const AskContext) []const u8 {
        if (!self.session_host.state.context_enabled) return "";
        return self.session_host.state.context_snapshot.modelVisibleBytes();
    }

    fn toolRegistry(self: *const AskContext) tool_dispatch.Registry {
        return self.session_host.state.tool_set.registry;
    }

    fn admissionAutoClassifier(self: *AskContext) permission_auto_classifier.Classifier {
        if (self.session_host.state.auto_classifier.enabled()) return self.session_host.state.auto_classifier;
        return .{
            .provider = self.session_host.state.cfg.provider_set.select(self.session_host.state.provider).permission_reviewer,
            .live_provider = self.session_host.state.review_model.source(),
            .provider_input = .{
                .credential = self.session_host.state.api_key,
                .credential_source = self.session_host.state.credential_source,
                .account_id = self.session_host.state.account_id,
                .cancel_flag = self.cancelFlag(),
                .usage = &self.session_host.state.session.usage,
                .usage_allocator = self.alloc,
            },
        };
    }

    fn agentStreamProvider(self: *const AskContext) agent_stream_provider.Provider {
        return self.session_host.state.cfg.provider_set.select(self.session_host.state.provider).agent_stream_or_unavailable();
    }

    fn writeStdout(self: *AskContext, text: []const u8) !void {
        try self.deps.write_stdout(self.deps.stdout_ctx, text);
    }

    fn writeStderr(self: *AskContext, text: []const u8) !void {
        try self.deps.write_stderr(self.deps.stderr_ctx, text);
    }

    fn writeLine(self: *AskContext, text: []const u8) !void {
        try self.writeStderr(text);
        try self.writeStderr("\n");
    }
};

fn freshAskState(
    ctx: *AskContext,
    preferences: session_codec.DurableSessionPreferences,
) !session_codec.DurableSessionState {
    const now = io_mod.milliTimestamp();
    const id = try session_store.generateSessionId(ctx.alloc);
    errdefer mem_utils.free(ctx.alloc, id);
    const origin = try mem_utils.dupe(ctx.alloc, ctx.session_host.state.workspace_root);
    errdefer mem_utils.free(ctx.alloc, origin);
    const workspace = try mem_utils.dupe(ctx.alloc, ctx.session_host.state.workspace_root);
    errdefer mem_utils.free(ctx.alloc, workspace);
    const owned_preferences = try preferences.dupe(ctx.alloc);
    errdefer {
        var value = owned_preferences;
        value.deinit(ctx.alloc);
    }
    const history = try ctx.alloc.alloc(HistoryTurn, 0);
    errdefer mem_utils.free(ctx.alloc, history);
    const permission_state = try ctx.session_host.state.session.snapshotPermissionState(ctx.alloc);
    errdefer {
        var value = permission_state;
        value.deinit(ctx.alloc);
    }
    return .{
        .id = id,
        .origin_workspace_root = origin,
        .workspace_root = workspace,
        .created_at_ms = now,
        .updated_at_ms = now,
        .conversation_language = ctx.session_host.state.session.languageSnapshot(),
        .preferences = owned_preferences,
        .history = history,
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .permission_state = permission_state,
    };
}

pub fn run(alloc: Allocator, args: []const [:0]const u8, cfg: Config, context_registry: context_contract.Registry, tool_set: tool_set_contract.ToolSet) !u8 {
    var deps = libraryRunDeps(cfg, context_registry, tool_set);
    deps.install_headless_interrupt = true;
    return runWithDeps(alloc, args, cfg, deps);
}

fn selectOutputMode(quiet: bool, json: bool, stdout_is_tty: bool, no_color: bool) OutputMode {
    if (json) return .json;
    if (quiet) return .quiet;
    if (!stdout_is_tty) return .raw;
    return if (no_color) .terminal_no_color else .terminal;
}

fn askElicitationCapabilities(
    output_mode: OutputMode,
    stdin_is_tty: bool,
    stderr_is_tty: bool,
) @import("../mcp/elicitation.zig").Capabilities {
    if (!output_mode.isTerminal() or !stdin_is_tty or !stderr_is_tty) return .{};
    return .{ .form = true, .url = true };
}

fn checkHeadlessCancellation(deps: RunDeps) !void {
    if (comptime supports_headless_interrupt) {
        if (deps.install_headless_interrupt and
            headless_interrupt.cancel_requested.load(.seq_cst))
        {
            return error.Cancelled;
        }
    }
}

/// The usage rows and help pointer that follow an ask argument error. A bare
/// usage error (no specific message) opens with the generic sentence.
fn writeAskUsage(deps: RunDeps, usage: []const u8, generic: bool) !void {
    var buffer: [2048]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buffer);
    if (generic) {
        try command_specs.writeUsageError(&out, deps.locale, "ask", usage, deps.stderr_columns());
    } else {
        try command_specs.writeUsageHint(&out, deps.locale, "ask", usage, deps.stderr_columns());
    }
    try deps.write_stderr(deps.stderr_ctx, out.buffered());
}

fn askErrorNotice(err: anyerror, locale: i18n.Locale) ?[]const u8 {
    return switch (err) {
        error.CredentialStorageUnavailable => cli_messages.text(locale, .ask_credential_storage),
        error.CredentialTemporarilyUnavailable => cli_messages.text(locale, .ask_credential_temporary),
        error.CredentialRefreshPersistenceUncertain => cli_messages.text(locale, .ask_credential_save),
        error.CredentialAuthorityChanged => cli_messages.text(locale, .ask_credential_changed),
        error.ImagePreparationFailed => cli_messages.text(locale, .ask_image_prepare),
        error.ModelImageCapabilityUnavailable => cli_messages.text(locale, .ask_image_capability),
        error.OmpSessionAmbiguous => cli_messages.text(locale, .ask_omp_ambiguous),
        error.OmpSessionInvalid => cli_messages.text(locale, .ask_omp_invalid),
        error.OmpSessionUnreadable => cli_messages.text(locale, .ask_omp_unreadable),
        error.OmpSessionTooLarge => cli_messages.text(locale, .ask_omp_too_large),
        error.SessionBusy, error.SessionLockUnsupported => cli_messages.text(locale, .session_busy),
        else => null,
    };
}

/// A busy resume names the session and how to release it, since the daemon
/// keeps an abruptly closed terminal's session for its park grace.
fn writeAskSessionBusy(alloc: Allocator, deps: RunDeps, locale: i18n.Locale, err: anyerror, target: ?ResumeTarget) !bool {
    if (err != error.SessionBusy) return false;
    const id = switch (target orelse return false) {
        .last => "last",
        .id => |value| value,
    };
    const message = try cli_messages.allocFormat(alloc, locale, .ask_session_busy, .{id});
    defer mem_utils.free(alloc, message);
    try deps.write_stderr(deps.stderr_ctx, message);
    return true;
}

fn optionConsumesValue(arg: []const u8) bool {
    for ([_][]const u8{ "--model", "--effort", "--reply-style", "--language", "--resume", "--resume-id", "--image", "--system", "--timeout", "--deadline" }) |option| {
        if (std.mem.eql(u8, arg, option)) return true;
    }
    return false;
}

/// Resolve persistence before profile loading, image preflight, or background
/// startup. Option values and everything after `--` remain ordinary data.
pub fn noSaveRequested(args: []const [:0]const u8) bool {
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--")) return false;
        if (std.mem.eql(u8, arg, "--no-save")) return true;
        if (optionConsumesValue(arg)) index += 1;
    }
    return false;
}

// Resolve presentation before parsing can fail, without treating prompt text or
// the value of another option as a language override.
fn askArgumentLocale(args: []const [:0]const u8, locale: i18n.Locale, auto_locale: i18n.Locale) i18n.Locale {
    var resolved = locale;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.eql(u8, arg, "--language")) {
            index += 1;
            if (index >= args.len) break;
            if (i18n.Language.parse(args[index])) |language| resolved = language.locale(auto_locale);
        } else if (std.mem.startsWith(u8, arg, "--language=")) {
            if (i18n.Language.parse(arg["--language=".len..])) |language| resolved = language.locale(auto_locale);
        } else if (optionConsumesValue(arg)) {
            index += 1;
        }
    }
    return resolved;
}

fn runWithDeps(alloc: Allocator, args: []const [:0]const u8, cfg: Config, initial_deps: RunDeps) !u8 {
    const previous_ephemeral = if (std_builtin.is_test) @import("../telemetry/consent.zig").isEphemeral() else false;
    defer if (std_builtin.is_test) telemetry.setEphemeral(previous_ephemeral);
    telemetry.setEphemeral(noSaveRequested(args));
    var deps = initial_deps;
    const launch_locale = if (cfg.language_override) |language| language.locale(deps.auto_locale) else deps.locale;
    deps.locale = askArgumentLocale(args, launch_locale, deps.auto_locale);
    var resolved_locale = deps.locale;
    var interrupt_scope = try headless_interrupt.Scope.install(
        deps.install_headless_interrupt,
    );
    defer interrupt_scope.restoreAndRedeliver();

    var options = parseOptionsWithStdin(alloc, args, deps.stdin_source) catch |err| switch (err) {
        error.MissingPrompt => {
            if (try reportJsonArgError(alloc, deps, args, @errorName(err))) return 1;
            try deps.write_stderr(deps.stderr_ctx, cli_messages.text(deps.locale, .ask_missing_prompt));
            try writeAskUsage(deps, cfg.command_usage, false);
            return 1;
        },
        error.NoSaveResumeConflict => {
            if (try reportJsonArgError(alloc, deps, args, "InvalidAskArgs")) return 1;
            try deps.write_stderr(deps.stderr_ctx, cli_messages.text(deps.locale, .ask_no_save_resume));
            try writeAskUsage(deps, cfg.command_usage, false);
            return 1;
        },
        error.PromptResourceLimitExceeded => {
            if (try reportJsonArgError(alloc, deps, args, @errorName(err))) return 1;
            try deps.write_stderr(deps.stderr_ctx, cli_messages.text(deps.locale, .ask_prompt_limit));
            return 1;
        },
        error.PromptInputReadFailed => {
            if (try reportJsonArgError(alloc, deps, args, @errorName(err))) return 1;
            try deps.write_stderr(deps.stderr_ctx, cli_messages.text(deps.locale, .ask_prompt_read_failed));
            return 1;
        },
        error.InvalidAskArgs => {
            if (try reportJsonArgError(alloc, deps, args, @errorName(err))) return 1;
            try writeAskUsage(deps, cfg.command_usage, true);
            return 1;
        },
        error.InvalidOutputStyleValue, error.InvalidLanguageValue => {
            if (try reportJsonArgError(alloc, deps, args, @errorName(err))) return 1;
            const selection: struct { []const u8, []const u8 } = switch (err) {
                error.InvalidOutputStyleValue => .{ "--reply-style", config_runtime.output_style_choices },
                error.InvalidLanguageValue => .{ "--language", config_runtime.language_choices },
                else => unreachable,
            };
            const message = try cli_messages.allocFormat(alloc, deps.locale, .ask_option_choices, selection);
            defer mem_utils.free(alloc, message);
            try deps.write_stderr(deps.stderr_ctx, message);
            try writeAskUsage(deps, cfg.command_usage, false);
            return 1;
        },
        error.InvalidPromptText => {
            if (try reportJsonArgError(alloc, deps, args, @errorName(err))) return 1;
            try deps.write_stderr(deps.stderr_ctx, cli_messages.text(deps.locale, .ask_invalid_prompt));
            return 1;
        },
        else => return err,
    };
    defer options.deinit(alloc);

    if (interrupt_scope.requested()) return reportAskInterrupt(alloc, deps, options.json_output, null);
    if (options.image_paths.items.len > 0) {
        const workspace_root = try io_mod.realpathAlloc(alloc, ".");
        defer mem_utils.free(alloc, workspace_root);
        if (!try preflightAskImages(alloc, workspace_root, &options, deps)) return 1;
    }
    if (interrupt_scope.requested()) return reportAskInterrupt(alloc, deps, options.json_output, null);

    var effective_cfg = cfg;
    if (options.system_prompt_override) |sp| {
        effective_cfg.prompt_policy.system_prompt = sp;
    }

    const output_mode = selectOutputMode(
        options.quiet,
        options.json_output,
        deps.stdout_is_tty(deps.stdout_ctx),
        options.no_color,
    );
    const result = runPromptInternal(alloc, options.prompt, options.permission_override, effective_cfg, .{
        .resolved_locale = &resolved_locale,
        .output_mode = output_mode,
        .prompt_permissions = options.prompt_permissions,
        .images = if (options.images.items.len > 0) options.images.items else &.{},
        .command_timeout_ms = options.timeout_ms,
        .turn_deadline_ms = options.deadline_ms,
        .closeout_audit = options.closeout_audit,
        .save_session = !options.no_save,
        .resume_target = options.resume_target,
        .color_enabled = !options.no_color,
        .continue_recovery = options.continue_recovery,
        .model_override = options.model_override,
        .effort_override = options.effort_override,
        .fast_override = options.fast_override,
        .output_style_override = options.output_style_override,
        .language_override = options.language_override,
        .deps = deps,
    }) catch |err| {
        if (interrupt_scope.requested()) return reportAskInterrupt(alloc, deps, options.json_output, null);
        if (err == error.OutOfMemory) return err;
        if (err == error.OneOffSessionNotResumable and !options.json_output) {
            try deps.write_stderr(
                deps.stderr_ctx,
                cli_messages.text(resolved_locale, .ask_child_resume),
            );
            return 1;
        }
        if (!options.json_output) {
            if (try writeAskSessionBusy(alloc, deps, resolved_locale, err, options.resume_target)) return 1;
            const notice = askErrorNotice(err, resolved_locale) orelse return err;
            try deps.write_stderr(deps.stderr_ctx, "reirin ask: ");
            try deps.write_stderr(deps.stderr_ctx, notice);
            try deps.write_stderr(deps.stderr_ctx, "\n");
            return 1;
        }
        const json = try renderErrorJsonResult(alloc, @errorName(err));
        defer mem_utils.free(alloc, json);
        try deps.write_stdout(deps.stdout_ctx, json);
        return 1;
    };
    defer result.deinit(alloc);

    if (result.interrupted or interrupt_scope.requested()) {
        return reportAskInterrupt(alloc, deps, options.json_output, result);
    }

    if (options.json_output) {
        const json = try renderFinalJsonResult(alloc, result);
        defer mem_utils.free(alloc, json);
        if (interrupt_scope.requested()) return reportAskInterrupt(alloc, deps, true, result);
        deps.write_stdout(deps.stdout_ctx, json) catch |err| {
            if (err == error.BrokenPipe and interrupt_scope.requested()) return headless_interrupt.exitCode();
            return err;
        };
    }

    return if (interrupt_scope.requested())
        headless_interrupt.exitCode()
    else
        result.exit_code;
}

fn reportAskInterrupt(alloc: Allocator, deps: RunDeps, json_output: bool, result: ?PromptRunResult) !u8 {
    const exit_code = headless_interrupt.exitCode();
    if (json_output) {
        var interrupted_result = result orelse PromptRunResult{ .exit_code = exit_code, .assistant_output = &.{} };
        interrupted_result.interrupted = true;
        interrupted_result.exit_code = exit_code;
        const json = try renderFinalJsonResult(alloc, interrupted_result);
        defer mem_utils.free(alloc, json);
        deps.write_stdout(deps.stdout_ctx, json) catch |err| switch (err) {
            error.BrokenPipe => {},
            else => return err,
        };
    }
    return exit_code;
}

/// Writes the JSON error document and returns true when `--json` was requested
/// before the `--` delimiter; otherwise the caller prints the text diagnostic.
fn reportJsonArgError(alloc: Allocator, deps: RunDeps, args: []const [:0]const u8, code: []const u8) !bool {
    if (!hasJsonFlag(args)) return false;
    const json = try renderErrorJsonResult(alloc, code);
    defer mem_utils.free(alloc, json);
    try deps.write_stdout(deps.stdout_ctx, json);
    return true;
}

fn preflightAskImages(
    alloc: Allocator,
    workspace_root: []const u8,
    options: *AskOptions,
    deps: RunDeps,
) !bool {
    for (options.image_paths.items) |image_path| {
        const attachment = image_attachments.loadUserImageAttachment(
            alloc,
            workspace_root,
            image_path,
        ) catch |err| {
            if (err == error.OutOfMemory) return err;
            const reason = switch (err) {
                error.FileNotFound => cli_messages.text(deps.locale, .ask_image_missing),
                error.UnsupportedImageType => cli_messages.text(deps.locale, .ask_image_type),
                error.ImageTooLarge => cli_messages.text(deps.locale, .ask_image_size),
                else => @errorName(err),
            };
            if (options.json_output) {
                const detail = try std.fmt.allocPrint(alloc, "{s}: {s}", .{ @errorName(err), image_path });
                defer mem_utils.free(alloc, detail);
                const json = try renderErrorJsonResult(alloc, detail);
                defer mem_utils.free(alloc, json);
                try deps.write_stdout(deps.stdout_ctx, json);
            } else {
                var message: std.Io.Writer.Allocating = .init(alloc);
                defer mem_utils.deinitWriter(&message);
                try cli_messages.format(&message.writer, deps.locale, .ask_image_attach, .{ image_path, reason });
                try deps.write_stderr(deps.stderr_ctx, message.written());
            }
            return false;
        };
        var attachment_owned = true;
        errdefer if (attachment_owned) types.freeImageAttachment(alloc, attachment);
        try options.images.append(alloc, attachment);
        attachment_owned = false;
    }
    return true;
}

fn libraryRunDeps(cfg: Config, context_registry: context_contract.Registry, tool_set: tool_set_contract.ToolSet) RunDeps {
    const auto_locale = i18n.resolve(.auto);
    return .{
        .locale = cfg.locale orelse auto_locale,
        .auto_locale = auto_locale,
        .context_registry = context_registry,
        .tool_set = tool_set,
        .load_mcp_runtime = cfg.load_mcp_runtime,
    };
}

pub fn runPrompt(alloc: Allocator, prompt: []const u8, auto_permission: bool, cfg: Config, context_registry: context_contract.Registry, tool_set: tool_set_contract.ToolSet) !u8 {
    const result = try runPromptInternal(alloc, prompt, if (auto_permission) .auto else null, cfg, .{
        .output_mode = .raw,
        .images = &.{},
        .deps = libraryRunDeps(cfg, context_registry, tool_set),
    });
    defer result.deinit(alloc);
    return result.exit_code;
}

pub fn runPromptCapture(alloc: Allocator, prompt: []const u8, auto_permission: bool, cfg: Config, context_registry: context_contract.Registry, tool_set: tool_set_contract.ToolSet) !PromptRunResult {
    return runPromptInternal(alloc, prompt, if (auto_permission) .auto else null, cfg, .{
        .output_mode = .json,
        .images = &.{},
        .deps = libraryRunDeps(cfg, context_registry, tool_set),
    });
}

fn missingCredentialResult(
    alloc: Allocator,
    options: RunOptions,
    comptime message: cli_messages.Msg,
    locale: i18n.Locale,
) !PromptRunResult {
    try options.deps.write_stderr(options.deps.stderr_ctx, "reirin ask: ");
    try options.deps.write_stderr(options.deps.stderr_ctx, cli_messages.text(locale, message));
    if (message == .ask_no_provider) try options.deps.write_stderr(options.deps.stderr_ctx, credentials.minimal_settings_example);
    try options.deps.write_stderr(options.deps.stderr_ctx, "\n");
    return .{
        .exit_code = 1,
        .assistant_output = try mem_utils.dupe(alloc, ""),
        .error_code = "MissingCredentials",
    };
}

fn runPromptInternal(alloc: Allocator, prompt: []const u8, permission_override: ?PermissionMode, initial_cfg: Config, options: RunOptions) !PromptRunResult {
    const previous_ephemeral = if (std_builtin.is_test) @import("../telemetry/consent.zig").isEphemeral() else false;
    defer if (std_builtin.is_test) telemetry.setEphemeral(previous_ephemeral);
    telemetry.setEphemeral(!options.save_session);
    var cfg = initial_cfg;
    const launch_locale = if (options.language_override orelse cfg.language_override) |language| language.locale(options.deps.auto_locale) else options.deps.locale;
    var owned_prompt = try mem_utils.dupe(alloc, prompt);
    defer mem_utils.free(alloc, owned_prompt);

    try checkHeadlessCancellation(options.deps);
    var startup = (if (cfg.auth_mode == .host_managed)
        options.deps.load_startup_state_with_auth_mode(
            alloc,
            cfg.default_agent_step_limit,
            cfg.auth_mode,
        )
    else
        options.deps.load_startup_state(alloc, cfg.default_agent_step_limit)) catch |err| switch (err) {
        error.NoProviderConfigured => return missingCredentialResult(alloc, options, .ask_no_provider, launch_locale),
        error.ConfiguredModelNotSelected => return missingCredentialResult(alloc, options, .ask_missing_model, launch_locale),
        else => {
            const message = @import("../i18n/messages/app_settings.zig").modelDiscoveryMessage(launch_locale, err) orelse return err;
            try options.deps.write_stderr(options.deps.stderr_ctx, "reirin ask: ");
            try options.deps.write_stderr(options.deps.stderr_ctx, message);
            try options.deps.write_stderr(options.deps.stderr_ctx, "\n");
            return .{ .exit_code = 1, .assistant_output = try alloc.dupe(u8, ""), .error_code = @errorName(err) };
        },
    };
    defer startup.deinit(alloc);
    startup.applyLaunchLanguageOverride(options.language_override orelse cfg.language_override);
    if (options.resolved_locale) |locale| locale.* = startup.locale;
    applyAskThemeChoice(startup.theme);
    cfg.provider_set.definitions = startup.configured_providers.definitions;
    cfg.provider_set.search_model = startup.configured_providers.search_model;
    cfg.provider_set.vision_model = startup.configured_providers.vision_model;
    try checkHeadlessCancellation(options.deps);

    var permission_mode = startup.permission_mode;
    const mode_id: []const u8 = cfg.mode_registry.default_mode_id;
    if (permission_override) |explicit| permission_mode = explicit;

    if (permission_mode == .full_access and !startup.yolo_acknowledged) {
        try emitHeadlessYoloWarning(alloc, startup.locale, options);
    }

    for (startup.config_diagnostics) |diagnostic| {
        var notice_writer: std.Io.Writer.Allocating = .init(alloc);
        defer mem_utils.deinitWriter(&notice_writer);
        try cli_messages.format(
            &notice_writer.writer,
            startup.locale,
            .ask_config_diagnostic,
            .{ config_runtime.configLayerLabel(diagnostic.layer, startup.locale), config_runtime.diagnosticCauseLabel(diagnostic.cause, startup.locale) },
        );
        try config_runtime.writeDiagnosticMetadataLocalized(&notice_writer.writer, diagnostic, startup.locale);
        try notice_writer.writer.writeByte('\n');
        const notice = try notice_writer.toOwnedSlice();
        defer mem_utils.free(alloc, notice);
        try options.deps.write_stderr(options.deps.stderr_ctx, notice);
    }

    try startup_config.applyWorkspaceLaunch(
        &startup,
        alloc,
        cfg.additional_directories,
        cfg.saved_directories_suppressed,
    );
    try checkHeadlessCancellation(options.deps);

    if (cfg.auth_mode == .local and
        !options.continue_recovery and options.resume_target == null and startup.credential == null)
    {
        if (startup.credential_load_failure) |failure| {
            if (auth_runtime.preparationError(auth_runtime.classifyCredentialFailure(failure.source, failure.err))) |err| return err;
        }
        return if (startup.provider.isSelected())
            missingCredentialResult(alloc, options, .ask_missing_credential, startup.locale)
        else
            missingCredentialResult(alloc, options, .ask_no_provider, startup.locale);
    }

    var owned_resumed_model: ?[]u8 = null;
    defer if (owned_resumed_model) |model| mem_utils.free(alloc, model);
    var ctx = try AskContext.init(alloc, cfg, options.deps, startup.workspace_root);
    defer ctx.deinit();
    var environment_scope = ctx.session_host.environment.bind();
    defer environment_scope.deinit();
    if (options.save_session) {
        _ = try ctx.session_host.state.session.initializeProfileUsage(alloc, io_mod.getenv("HOME"));
        ctx.session_host.state.session.attachProfileUsagePublisher(alloc);
    }
    ctx.use_process_interrupt_flag = options.deps.install_headless_interrupt;
    try ctx.checkCancellation();
    var presenter: ?ask_presentation.Runtime = null;
    defer if (presenter) |*value| value.deinit();
    var worker_events_drained = false;
    ctx.session_host.state.workspace_access = startup.takeWorkspaceAccess();
    ctx.output_mode = options.output_mode;
    ctx.stderr_rows_decorated = options.deps.stderr_is_tty(options.deps.stderr_ctx);
    ctx.prompt_permissions = options.prompt_permissions;
    ctx.session_host.state.mcp_elicitation_capabilities = askElicitationCapabilities(
        options.output_mode,
        options.deps.stdin_is_tty(options.deps.stdin_ctx),
        options.deps.stderr_is_tty(options.deps.stderr_ctx),
    );
    ctx.session_host.state.command_timeout_ms = options.command_timeout_ms;
    ctx.session_host.state.model = startup.selected_model;
    ctx.session_host.state.provider = startup.provider;
    ctx.session_host.state.seed_model = startup.configured_model;
    ctx.session_host.state.requested_resume = options.resume_target;
    ctx.session_host.state.agent_step_limit = startup.agent_step_limit;
    ctx.session_host.state.max_tool_result_bytes = startup.max_tool_result_bytes;
    ctx.session_host.state.context_limits = startup.context_limits;
    ctx.session_host.state.context_limits.applyCommandLine(cfg.context_limit_overrides);
    ctx.session_host.state.fast_mode = startup.fast_mode;
    ctx.session_host.state.effort = startup.effort;
    ctx.session_host.state.output_style = startup.output_style;
    ctx.session_host.state.language = startup.language;
    ctx.session_host.state.locale = startup.locale;
    ctx.session_host.state.compaction_strategy = startup.compaction_strategy;
    ctx.session_host.state.auto_compaction = startup.auto_compaction;
    ctx.session_host.state.compaction_trigger_k = startup.compaction_trigger_k;
    ctx.session_host.state.snapcompact_overflow = startup.snapcompact_overflow;
    ctx.session_host.state.tool_call_mode = startup.tool_call_mode;
    ctx.session_host.state.computer_use = startup.computer_use;
    ctx.session_host.state.computer_virtual_desktop = startup.computer_virtual_desktop;
    ctx.session_host.state.session_search = startup.session_search;
    ctx.session_host.state.architecture = startup.architecture;
    ctx.session_host.state.shinu = startup.shinu;
    ctx.session_host.state.computer_native_tools = startup.computer_native_tools;
    ctx.session_host.state.code_language = startup.code_language;
    ctx.session_host.state.speculation = startup.speculation;
    ctx.session_host.state.cot_review = startup.cot_review;
    ctx.session_host.state.permission_mode = permission_mode;
    ctx.session_host.state.review_model.set(startup.review_model, ctx.session_host.state.cfg.provider_set);
    ctx.session_host.state.review_model.setEngine(startup.review_engine);
    ctx.session_host.state.mode_id = mode_id;
    ctx.session_host.state.permission_rules = startup.takePermissionRules();
    ctx.session_host.state.context_enabled = startup.context_enabled;
    if (options.output_mode.isTerminal()) {
        presenter = try ask_presentation.Runtime.init(alloc, .{
            .text = owned_prompt,
            .images = @constCast(options.images),
        }, options.output_mode == .terminal_no_color, ctx.session_host.state.locale, cfg.sync_updates);
        ctx.presenter = &presenter.?;
    }
    try ctx.configureNotifications(
        startup.notification_turn_end,
        startup.notification_attention_required,
    );
    ctx.session_host.state.session.setConversationLanguageFromUserMessage(owned_prompt);
    if (options.save_session) {
        try ctx.checkCancellation();
        try options.deps.initialize_session_stores(&ctx);
        try ctx.checkCancellation();
        if (startup.model_source == .launch_override) {
            ctx.session_host.state.model = startup.selected_model;
        } else if (ctx.session_host.state.requested_resume != null) {
            owned_resumed_model = try mem_utils.dupe(alloc, ctx.session_host.state.model);
            ctx.session_host.state.model = owned_resumed_model.?;
        }
        ctx.session_host.state.session.setConversationLanguageFromUserMessage(owned_prompt);
    }

    // Ask flags are per-run overrides: they win over startup and resumed
    // session preferences but are never persisted into session preferences.
    // `--model provider/model` also selects that configured provider.
    if (options.model_override) |raw| {
        const argument = config_runtime.resolveModelArgument(startup.configured_providers, raw);
        if (argument.provider) |provider| ctx.session_host.state.provider = provider;
        ctx.session_host.state.model = argument.model;
    }
    if (options.effort_override) |effort| {
        ctx.session_host.state.effort = effort;
    }
    if (options.output_style_override) |style| {
        ctx.session_host.state.output_style = style;
    }
    if (options.fast_override) |fast| {
        ctx.session_host.state.fast_mode = fast;
    } else if (options.model_override != null and ctx.session_host.state.requested_resume == null and
        startup.fast_mode_source == .compiled_default)
    {
        // Default fast mode applies to the compiled default model only; an
        // explicit model override drops it unless --fast restores it.
        ctx.session_host.state.fast_mode = false;
    }

    var recovery_checkpoint: ?session_codec.RecoveryCheckpoint = null;
    defer if (recovery_checkpoint) |*checkpoint| checkpoint.deinit(alloc);
    if (options.continue_recovery) {
        const writable = if (ctx.session_host.state.writable) |*value| value else return failPromptRunResult(error.RecoverySessionUnavailable);
        const checkpoint = writable.state.recovery_checkpoint orelse
            return failPromptRunResult(error.NoPendingRecovery);
        recovery_checkpoint = try checkpoint.dupe(alloc);
        mem_utils.free(alloc, owned_prompt);
        owned_prompt = try mem_utils.dupe(alloc, recovery_checkpoint.?.user.text);
        ctx.session_host.state.session.setConversationLanguageFromUserMessage(owned_prompt);
    } else if (ctx.session_host.state.writable) |*writable| {
        if (writable.conversation_writer.turn_open) {
            const checkpoint = writable.state.recovery_checkpoint orelse
                return error.InvalidRecoveryCheckpoint;
            const prompt_snapshot_committed = ctx.session_host.state.prompt_snapshot_committed;
            defer ctx.session_host.state.prompt_snapshot_committed = prompt_snapshot_committed;
            try propagateHistoryTurn(&ctx, checkpoint.interruptedTurn());
        }
    }

    var routed_credential: ?credentials.Credential = null;
    defer if (routed_credential) |*credential| credential.deinit(alloc);
    if (cfg.auth_mode == .host_managed) {
        ctx.session_host.state.api_key = "";
        ctx.session_host.state.credential_source = .host_managed;
        ctx.session_host.state.account_id = null;
        ctx.session_host.state.model_catalog_access = .host_managed;
    } else {
        const startup_credential_is_final = if (startup.credential) |credential|
            startup.provider.same_authority(ctx.session_host.state.provider) and model_provider.authorizesCredential(ctx.session_host.state.provider, credential.source)
        else
            false;
        const credential: *const credentials.Credential = if (startup_credential_is_final)
            &startup.credential.?
        else routed: {
            routed_credential = try auth_runtime.prepareCredential(alloc, ctx.session_host.state.provider);
            if (routed_credential == null) {
                return missingCredentialResult(alloc, options, .ask_missing_credential, ctx.session_host.state.locale);
            }
            break :routed &routed_credential.?;
        };
        ctx.session_host.state.api_key = credential.token;
        ctx.session_host.state.credential_source = credential.source;
        ctx.session_host.state.account_id = credential.accountId();
        ctx.session_host.state.model_catalog_access = credentials.catalogAccessForCredential(credential.source, credential.token);
    }

    const restored_image_catalog = try ctx.session_host.state.session.snapshotImageCatalog(alloc, &.{});
    defer types.freeImageAttachmentSlice(alloc, restored_image_catalog);
    const restored_image_bounds = try image_attachments.calculate_next_image_id(restored_image_catalog);

    const current_images = try types.dupeImageAttachmentSlice(
        alloc,
        if (recovery_checkpoint) |checkpoint|
            checkpoint.user.images
        else
            options.images,
    );
    defer types.freeImageAttachmentSlice(alloc, current_images);
    defer if (recovery_checkpoint == null and options.save_session and !ctx.session_host.state.prompt_snapshot_committed) {
        image_attachments.deleteUnreferencedImageSnapshots(current_images, restored_image_catalog);
    };
    if (recovery_checkpoint == null and current_images.len > 0) {
        try ctx.checkCancellation();
        _ = std.math.add(
            usize,
            restored_image_bounds.next_id,
            current_images.len - 1,
        ) catch return failPromptRunResult(error.ImageIdOverflow);
        for (current_images, 0..) |*image, index| image.id = restored_image_bounds.next_id + index;
        try ctx.captureImageAttachments(current_images);
        try ctx.checkCancellation();
    }

    const authorized_image_catalog = if (recovery_checkpoint) |checkpoint|
        try session_runtime.merge_image_catalog_history_turn(alloc, restored_image_catalog, checkpoint.interruptedTurn())
    else
        try ctx.session_host.state.session.snapshotImageCatalog(alloc, current_images);
    defer types.freeImageAttachmentSlice(alloc, authorized_image_catalog);

    try ctx.checkCancellation();
    ctx.session_host.state.loaded_skills = try options.deps.load_skills(
        alloc,
        startup.workspace_root,
        cfg.skill_root_policy,
    );
    const loaded_skills = &ctx.session_host.state.loaded_skills;
    try ctx.checkCancellation();
    skill_runtime.traceDiagnostics("ask_startup", loaded_skills.diagnostics, .{});
    ctx.session_host.state.skills_dir = loaded_skills.dir;
    loaded_skills.dir = &.{};
    if (startup.context_enabled) {
        try ctx.checkCancellation();
        const context_targets = try context_contract.applicableTargetsForImages(alloc, current_images);
        defer mem_utils.free(alloc, context_targets);
        ctx.session_host.state.context_snapshot = try ctx.session_host.state.context_registry.gatherDefaultSnapshot(alloc, .{
            .workspace_root = startup.workspace_root,
            .access_scope = ctx.session_host.state.workspace_access.scope(ctx.session_host.state.workspace_root),
            .targets = context_targets,
            .context_limits = ctx.session_host.state.context_limits,
        });
        try ctx.checkCancellation();
        for (ctx.session_host.state.context_snapshot.notices) |notice| try pushContextNotice(@ptrCast(&ctx), notice);
    }

    try ctx.checkCancellation();
    ctx.session_host.state.mcp = try options.deps.load_mcp_runtime(
        alloc,
        startup.workspace_root,
        ctx.session_host.state.mcp_elicitation_capabilities,
    );
    if (ctx.session_host.state.mcp) |mcp| {
        var health_snapshot = try mcp.snapshotHealth(
            alloc,
            @intCast(@max(io_mod.milliTimestamp(), 0)),
        );
        defer health_snapshot.deinit(alloc);
        for (health_snapshot.configuration_issues) |issue| {
            const localized = if (ctx.session_host.state.locale == .en) null else try issue.displayMessage(alloc, ctx.session_host.state.locale);
            defer if (localized) |message| mem_utils.free(alloc, message);
            try ctx.writeStderr("reirin ask: ");
            try ctx.writeStderr(localized orelse issue.message);
            try ctx.writeStderr("\n");
        }
        const project_names = try mcp.pendingWorkspaceNames(alloc);
        defer mcp_contract.freeOwnedStrings(alloc, project_names);
        if (project_names.len > 0) {
            try ctx.writeStderr(cli_messages.text(ctx.session_host.state.locale, .ask_mcp_skipped));
            for (project_names, 0..) |name, index| {
                if (index > 0) try ctx.writeStderr(", ");
                try ctx.writeStderr(name);
            }
            try ctx.writeStderr(cli_messages.text(ctx.session_host.state.locale, .ask_mcp_approve));
        }
        if (options.output_mode.isTerminal()) {
            mcp.connectAllCancellable(ctx.toolRegistry(), ctx.cancelFlag());
        } else {
            mcp.connectRequiredForAsk(ctx.toolRegistry(), ctx.cancelFlag());
        }
    }
    try ctx.checkCancellation();
    if (ctx.session_host.state.mcp) |mcp| {
        if (try mcp.requiredStartupFailureLocalized(
            alloc,
            ctx.session_host.state.locale,
            @intCast(@max(io_mod.milliTimestamp(), 0)),
        )) |failure| {
            defer mem_utils.free(alloc, failure);
            try ctx.writeStderr("reirin ask: ");
            try ctx.writeStderr(failure);
            try ctx.writeStderr("\n");
            return failPromptRunResult(error.McpRequiredServerUnavailable);
        }
    }
    const session_child_capability = ctx.childCapabilityOrNull();
    const computer_enabled = try ctx.configureComputerRuntime();
    var tool_projection = try buildAskGatewayToolProjection(alloc, ctx.session_host.state.cfg.mode_registry, options.deps.tool_set, ctx.session_host.state.mode_id, .{
        .permission_mode = ctx.session_host.state.permission_mode,
        .tool_call_mode = ctx.session_host.state.tool_call_mode,
        .permission_rules = ctx.session_host.state.permission_rules,
        .subagent_available = false,
        .interactive_ui = false,
        .skills_available = ctx.session_host.state.loaded_skills.skills.len > 0,
        .mcp_available = if (ctx.session_host.state.mcp) |mcp| mcp.hasConfiguredServers() else false,
        .web_search_available = ctx.session_host.state.cfg.provider_set.searchRoute() != null,
        .gateway_available = false,
        .session_search = ctx.session_host.state.session_search,
        .architecture = ctx.session_host.state.architecture,
        .shinu = ctx.session_host.state.shinu,
        .retained_tool_results_available = false,
        .computer_use = computer_enabled,
        .computer_virtual_desktop = ctx.session_host.state.computer_virtual_desktop,
        .native_computer = computer_enabled and ctx.session_host.state.tool_call_mode == .native and
            model_capabilities.resolveComputer(ctx.session_host.state.cfg.provider_set.select(ctx.session_host.state.provider).capabilities.protocol, ctx.session_host.state.model, availableModelCapabilities(@ptrCast(&ctx), ctx.session_host.state.model).computer_override, ctx.session_host.state.computer_native_tools) != .none,
    }, session_child_capability != null);
    defer tool_projection.deinit(alloc);
    const computer_available = computer_enabled and tool_projection_mod.computerUseAvailable(tool_projection.advertised_names);

    const context_history = try ctx.session_host.state.session.snapshotHistory(alloc);
    defer types.freeHistoryTurnSlice(alloc, context_history);
    const root_user_intent_context = try auto_classifier_context.buildCanonicalRootUserContext(
        alloc,
        owned_prompt,
        ctx.session_host.state.session.agent.history.items,
        if (recovery_checkpoint) |checkpoint| checkpoint.user.host_continuation else false,
    );
    defer mem_utils.free(alloc, root_user_intent_context);
    ctx.session_host.state.active_turn_id = if (recovery_checkpoint) |checkpoint|
        checkpoint.turn_id
    else
        telemetry.nextTurnId();

    const job: worker_runtime.QueuedPrompt = .{
        .turn_id = ctx.session_host.state.active_turn_id,
        .prompt = owned_prompt,
        .host_continuation = if (recovery_checkpoint) |checkpoint| checkpoint.user.host_continuation else false,
        .images = current_images,
        .authorized_image_catalog = authorized_image_catalog,
        .model = @constCast(ctx.session_host.state.model),
        .api_key = @constCast(ctx.session_host.state.api_key),
        .credential_source = ctx.session_host.state.credential_source,
        .account_id = if (ctx.session_host.state.account_id) |account_id| @constCast(account_id) else null,
        .provider = ctx.session_host.state.provider,
        .permission_mode = ctx.session_host.state.permission_mode,
        .history = context_history,
        .unversioned_history_count = ctx.session_host.state.session.unversionedHistoryEnd(),
        .root_user_intent_context = root_user_intent_context,
        .grants = &.{},
        // process_queued_prompt is synchronous here; AskContext keeps the
        // immutable snapshot allocations alive for the whole call.
        .context_snapshot = ctx.session_host.state.context_snapshot,
        .recovery_checkpoint = recovery_checkpoint,
    };

    const deps = agentRuntimeDeps(&ctx);
    const semantic_presentation = if (ctx.presenter) |value| value.semanticSink() else null;
    try ctx.checkCancellation();
    const title_task = maybeStartAskTitleTask(
        &ctx,
        owned_prompt,
        recovery_checkpoint == null and options.save_session and ctx.session_host.state.requested_resume == null,
    );
    defer if (title_task) |task| completeAskTitleTask(&ctx, task);
    const current_prompt_is_root_authority = if (ctx.session_host.state.writable) |writable|
        writable.external_prompt_origin == .persistent_child and
            recovery_checkpoint == null
    else
        false;
    const root = @import("root");
    if (comptime @hasDecl(root, "recordStartupTelemetry")) root.recordStartupTelemetry();
    options.deps.process_queued_prompt(&ctx.session_host.state.session.agent, &deps, semantic_presentation, ctx.lifecycleContext(), .{
        .system_prompt = cfg.prompt_policy.system_prompt,
        .output_style_prompt = if (options.output_style_override != null or startup.output_style_explicit)
            cfg.prompt_policy.outputStylePrompt(ctx.session_host.state.output_style)
        else
            "",
        .language = if (options.language_override != null)
            ctx.session_host.state.language
        else if (ctx.session_host.state.language == .en)
            .auto
        else
            ctx.session_host.state.language,
        .locale = displayLocale(&ctx),
        .git_style_prompt = cfg.prompt_policy.git_style_prompt,
        .model_prompt_overlay = cfg.prompt_policy.modelPromptOverlay(ctx.session_host.state.model),
        .compaction_strategy = ctx.session_host.state.compaction_strategy,
        .auto_compaction = ctx.session_host.state.auto_compaction,
        .compaction_trigger_tokens = if (ctx.session_host.state.compaction_trigger_k) |tokens| @as(usize, tokens) * 1000 else null,
        .snapcompact_overflow = ctx.session_host.state.snapcompact_overflow,
        .tool_call_mode = ctx.session_host.state.tool_call_mode,
        .computer_use = computer_available,
        .computer_native_tools = ctx.session_host.state.computer_native_tools,
        .code_language = ctx.session_host.state.code_language,
        .speculation = ctx.session_host.state.speculation,
        .skill_catalog = .{ .skills = loaded_skills.skills, .diagnostics = loaded_skills.diagnostics },
        .gateway_retry_count = cfg.gateway_retry_count,
        .gateway_chat_url = "",
        .advertised_tool_names = tool_projection.advertised_names,
        .advertised_functions = tool_projection.advertised_functions,
        .provider_capabilities = cfg.provider_set.select(ctx.session_host.state.provider).capabilities,
        .custom_tool_guidance = tool_projection.custom_guidance,
        .agent_step_limit = startup.agent_step_limit,
        .turn_deadline_ms = if (options.turn_deadline_ms) |ms|
            std.math.add(i64, io_mod.awakeMillis(), std.math.cast(i64, ms) orelse std.math.maxInt(i64)) catch std.math.maxInt(i64)
        else
            null,
        .closeout_audit = options.closeout_audit,
        .max_tool_result_bytes = startup.max_tool_result_bytes,
        .cancel_flag = ctx.cancelFlag(),
        .fast_mode = ctx.session_host.state.fast_mode,
        .effort = ctx.session_host.state.effort,
        .workspace_root = ctx.session_host.state.workspace_root,
        .access_scope = ctx.session_host.state.workspace_access.scope(ctx.session_host.state.workspace_root),
        .origin = if (ctx.session_host.state.writable) |writable|
            if (writable.external_prompt_origin == .persistent_child) .subagent else .root
        else
            .root,
        .root_user_messages = if (ctx.session_host.state.writable) |writable|
            writable.external_root_user_messages
        else
            &.{},
        .root_user_evidence_complete = if (ctx.session_host.state.writable) |writable|
            writable.external_root_user_evidence_complete
        else
            false,
        .current_prompt_is_root_authority = current_prompt_is_root_authority,
        .context_limits = ctx.session_host.state.context_limits,
        .session_child_capability = session_child_capability,
        .ephemeral_command_replay = if (session_child_capability == null)
            &ctx.session_host.state.ephemeral_command_replay
        else
            null,
    }, job) catch |err| switch (err) {
        error.NonInteractivePermissionRequired => {
            ctx.failed = true;
            var result = try takePromptRunResult(&ctx, alloc);
            errdefer result.deinit(alloc);
            result.error_code = "NonInteractivePermissionRequired";
            if (ctx.presenter) |value| try value.finish();
            try presentEvidenceCard(&ctx, result.evidence_card);
            return result;
        },
        else => {
            if (work_failure.invalidProviderStreamBody(err)) |message| {
                const rendered = try message.render(alloc, ctx.session_host.state.locale);
                defer mem_utils.free(alloc, rendered);
                try ctx.writeStderr("reirin ask: ");
                try ctx.writeStderr(rendered);
                try ctx.writeStderr("\n");
            } else if (!options.output_mode.capturesJson()) return err;
            ctx.failed = true;
            var failed_result = try takePromptRunResult(&ctx, alloc);
            failed_result.error_code = @errorName(err);
            return failed_result;
        },
    };
    worker_events_drained = true;
    if (ctx.presenter) |value| try value.finish();

    var result = try takePromptRunResult(&ctx, alloc);
    errdefer result.deinit(alloc);
    try presentEvidenceCard(&ctx, result.evidence_card);
    finalizeFreshAuthSession(&ctx, &result);
    return result;
}

/// Starts background title generation for a fresh saved session. The task runs
/// concurrently with the first turn and is applied by `completeAskTitleTask`
/// on every exit path. The locally derived title remains when generation is
/// skipped or unavailable.
fn maybeStartAskTitleTask(
    ctx: *AskContext,
    prompt: []const u8,
    fresh_session: bool,
) ?*session_title_generation.Task {
    // Unit tests share the real provider bundles; never spawn network side
    // calls from a test process. Wiring is covered by e2e mock servers.
    if (comptime @import("builtin").is_test) return null;
    if (comptime @import("builtin").os.tag == .wasi) return null;
    if (!fresh_session) return null;
    if (ctx.session_host.state.session.agent.history.items.len != 0) return null;
    const writable = if (ctx.session_host.state.writable) |*value| value else return null;
    const bundle = ctx.session_host.state.cfg.provider_set.select(ctx.session_host.state.provider);
    const title_model = bundle.title_model orelse return null;
    const agent_stream = bundle.agent_stream orelse return null;
    const excerpt = session_title_generation.promptExcerpt(prompt) orelse return null;
    if (ctx.session_host.state.credential_source != .host_managed and ctx.session_host.state.api_key.len == 0) return null;
    const task = session_title_generation.Task.create(.{
        .session_id = writable.active_id,
        .model = title_model,
        .prompt_excerpt = excerpt,
        .api_key = if (ctx.session_host.state.api_key.len > 0) ctx.session_host.state.api_key else null,
        .account_id = ctx.session_host.state.account_id,
        .credential_source = ctx.session_host.state.credential_source,
        .stream_provider = agent_stream,
    }) catch |err| {
        telemetry.event(.warn, "session", "title_generation", .{ .turn_id = ctx.session_host.state.active_turn_id }, "result=unavailable reason=create err={s}", .{@errorName(err)});
        return null;
    };
    task.spawn() catch |err| {
        telemetry.event(.warn, "session", "title_generation", .{ .turn_id = ctx.session_host.state.active_turn_id }, "result=unavailable reason=spawn err={s}", .{@errorName(err)});
        task.destroy();
        return null;
    };
    return task;
}

/// Joins the bounded title task and installs the generated title unless the
/// session already carries a user-set title.
fn completeAskTitleTask(ctx: *AskContext, task: *session_title_generation.Task) void {
    defer task.destroy();
    task.join();
    const title = task.takeTitle() orelse return;
    defer mem_utils.free(std.heap.c_allocator, title);
    ctx.session_host.state.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_host.state.session_write_mutex.unlock(io_mod.getIo());
    const writable = if (ctx.session_host.state.writable) |*value| value else return;
    if (!std.mem.eql(u8, writable.active_id, task.session_id)) {
        telemetry.event(.info, "session", "title_generation_apply", .{ .turn_id = ctx.session_host.state.active_turn_id }, "result=dropped reason=session_changed session={s}", .{task.session_id});
        return;
    }
    const installed = session_title_generation.installGeneratedTitle(ctx.alloc, writable, ctx.session_host.state.session.agent.history.items, title) catch |err| {
        telemetry.event(.err, "session", "title_generation_apply", .{ .turn_id = ctx.session_host.state.active_turn_id }, "result=failed session={s} err={s}", .{ task.session_id, @errorName(err) });
        return;
    };
    if (installed) {
        telemetry.event(.info, "session", "title_generation_apply", .{ .turn_id = ctx.session_host.state.active_turn_id }, "result=installed session={s}", .{task.session_id});
    }
}

fn takePromptRunResult(ctx: *AskContext, alloc: Allocator) !PromptRunResult {
    const assistant_output = try mem_utils.dupe(alloc, ctx.assistant_output.items);
    errdefer mem_utils.free(alloc, assistant_output);
    const final_output: []u8 = if (ctx.final_output.items.len > 0)
        try mem_utils.dupe(alloc, ctx.final_output.items)
    else
        @constCast(&.{});
    errdefer mem_utils.free(alloc, final_output);
    const model = try mem_utils.dupe(alloc, ctx.session_host.state.model);
    errdefer mem_utils.free(alloc, model);
    const resolved_provider: []u8 = if (ctx.resolved_provider) |provider|
        try mem_utils.dupe(alloc, provider)
    else
        @constCast(&.{});
    errdefer mem_utils.free(alloc, resolved_provider);
    const session_id = if (ctx.session_host.state.writable) |writable|
        try mem_utils.dupe(alloc, writable.active_id)
    else
        try mem_utils.dupe(alloc, "");
    errdefer mem_utils.free(alloc, session_id);
    const history = ctx.session_host.state.session.agent.history.items;
    const evidence_card = if (!ctx.failed and !ctx.processInterruptRequested() and
        history.len > 0 and history[history.len - 1] == .assistant)
        try turn_evidence.latestRootCard(alloc, history[history.len - 1 ..], ctx.session_host.state.workspace_root)
    else
        null;
    errdefer if (evidence_card) |card| card.deinit(alloc);

    const tool_calls = try takeToolCallRecords(ctx, alloc);

    return .{
        .exit_code = if (ctx.failed) 1 else 0,
        .assistant_output = assistant_output,
        .final_output = final_output,
        .interrupted = ctx.processInterruptRequested(),
        .model = model,
        .resolved_provider = resolved_provider,
        .session_id = session_id,
        .tool_calls = tool_calls,
        .step_count = ctx.step_count,
        .error_code = ctx.typed_error_code,
        .auth_failure = ctx.auth_failure,
        .recovery = ctx.last_recovery_status,
        .recovery_durable = ctx.session_host.state.writable != null,
        .evidence_card = evidence_card,
        .usage = ctx.session_host.state.session.agent.turn_usage,
    };
}

fn presentEvidenceCard(ctx: *AskContext, card: ?turn_evidence.Card) !void {
    if (ctx.output_mode == .json or ctx.output_mode == .quiet) return;
    const evidence = card orelse return;
    var out: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer mem_utils.deinitWriter(&out);
    try evidence_card_notice.write_plain(&out.writer, ctx.session_host.state.locale, &evidence, .{
        .width = if (ctx.presenter) |presenter| presenter.shell.layout.cols else null,
        .color = ctx.output_mode == .terminal and
            ctx.deps.stderr_is_tty(ctx.deps.stderr_ctx) and shared_theme.colorEnabled(),
    });
    // On a terminal the card shares the screen with the answer; a blank row
    // keeps it from reading as the answer's last paragraph.
    if (ctx.stderr_rows_decorated) try ctx.writeStderr("\n");
    try ctx.writeStderr(out.written());
}

fn takeToolCallRecords(ctx: *AskContext, alloc: Allocator) ![]ToolCallRecord {
    ctx.tool_call_records_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.tool_call_records_mutex.unlock(io_mod.getIo());
    const owned = if (ctx.tool_call_records.items.len > 0)
        try alloc.dupe(ToolCallRecord, ctx.tool_call_records.items)
    else
        @as([]ToolCallRecord, &.{});
    if (owned.len > 0) ctx.tool_call_records.clearRetainingCapacity();
    return owned;
}

fn finalizeFreshAuthSession(ctx: *AskContext, result: *PromptRunResult) void {
    ctx.session_host.state.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_host.state.session_write_mutex.unlock(io_mod.getIo());
    if (ctx.processInterruptRequested() or result.auth_failure == null or
        ctx.session_host.state.requested_resume != null or
        ctx.session_host.state.session.historyLen() != 0 or
        result.step_count != 0 or
        ctx.session_host.state.store == null or
        ctx.session_host.state.writable == null)
    {
        return;
    }

    if (ctx.session_host.state.writable.?.state.recovery_checkpoint != null) {
        _ = ctx.session_host.state.writable.?.appendEvent(
            ctx.alloc,
            .{ .recovery_checkpoint_cleared = .{} },
            io_mod.milliTimestamp(),
        ) catch |err| {
            telemetry.log(
                .err,
                "ask",
                .{ .turn_id = ctx.session_host.state.active_turn_id },
                "fresh auth session retained because recovery checkpoint clear failed err={s}",
                .{@errorName(err)},
            );
            return;
        };
    }

    ctx.session_host.state.session.clearWebFetchArtifacts();
    if (ctx.session_host.state.subagent_host) |subagent_host| subagent_host.deinit();
    ctx.session_host.state.subagent_host = null;

    var loaded = ctx.session_host.state.writable.?;
    ctx.session_host.state.writable = null;
    const disposition = ctx.deps.discard_pristine_session(
        ctx.deps.discard_pristine_session_ctx,
        ctx,
        &loaded,
    );
    if (disposition != .discarded) return;
    mem_utils.free(ctx.alloc, result.session_id);
    result.session_id = &.{};
}

fn agentRuntimeDeps(ctx: *AskContext) agent_runtime.AgentRuntimeDeps {
    ctx.session_host.state.session.usage.configureCheckpointSink(
        if (ctx.session_host.state.writable != null)
            .{
                .context = @ptrCast(ctx),
                .allocator = ctx.alloc,
                .persist = persistUsageCheckpoint,
            }
        else
            null,
    );
    return .{
        .ctx = @ptrCast(ctx),
        .locale = displayLocale(ctx),
        .agent_stream_provider = ctx.agentStreamProvider(),
        .render_assistant_text = ctx.output_mode.isTerminal(),
        .tool_registry = ctx.toolRegistry(),
        .active_computer_display = activeComputerDisplay,
        .context_registry = ctx.session_host.state.context_registry,
        .context_enabled = ctx.session_host.state.context_enabled,
        .finalize_turn = finalizeTurn,
        .release_agent_terminal_lease = releaseAgentTerminalLease,
        .append_runtime_context = appendRuntimeContext,
        .turn_runtime_context = turnRuntimeContext,
        .append_static_context = appendStaticContext,
        .validate_tool_call = validateToolCall,
        .snapshot_mcp_definition = snapshotMcpDefinition,
        .prepare_skill_call = prepareSkillCall,
        .check_tool_availability = checkToolAvailability,
        .request_tool_permission = requestToolPermissionOutcomeWithRequest,
        .request_prepared_file_mutation_permission = requestPreparedFileMutationPermissionOutcomeForRuntime,
        .resolve_tool_action_display_target = resolveToolActionDisplayTarget,
        .describe_tool_action = describeToolAction,
        .describe_tool_action_completed = describeToolActionCompleted,
        .describe_tool_action_denied = describeToolActionDenied,
        .permission_target_for_call = permissionTargetForCall,
        .execute_tool_call = executeToolCallAuthorized,
        .allows_speculation = allowsSpeculation,
        .publish_speculation_hit = executeToolCallAuthorized,
        .publish_committed_file_handoff = publishCommittedFileHandoff,
        .propagate_history_turn = propagateHistoryTurn,
        .commit_context_compaction = .{ .commit = commitContextCompaction },
        .recovery_checkpoint = if (ctx.session_host.state.writable != null)
            .{
                .set = setRecoveryCheckpoint,
                .clear = clearRecoveryCheckpoint,
            }
        else
            null,
        .propagate_grant = propagateGrant,
        .push_event = pushEvent,
        .push_text = pushText,
        .push_tool_lifecycle = pushToolLifecycle,
        .push_diff_block = pushDiffBlock,
        .push_system_notice = pushSystemNotice,
        .push_context_notice = pushContextNotice,
        .push_skill_discovery_notice = pushSkillDiscoveryNotice,
        .push_route_recovery_status = pushRouteRecoveryStatus,
        .push_command_output_complete = pushCommandOutputComplete,
        .push_http_error = pushHttpError,
        .available_model_capabilities = availableModelCapabilities,
        .resolve_model_capabilities = resolveModelCapabilities,
        .run_closeout_audit = runCloseoutAudit,
        .model_catalog_unavailable = modelCatalogUnavailable,
        .format_tool_execution_error = formatToolExecutionError,
        .record_tool_call_rejected = recordToolCallRejected,
        .record_tool_call_failed = recordToolCallFailed,
        .report_usage = reportUsage,
        .usage = &ctx.session_host.state.session.usage,
        .usage_allocator = ctx.alloc,
    };
}

fn publishCommittedFileHandoff(
    raw_ctx: *anyopaque,
    handoff: file_mutation.CommittedFileHandoff,
) agent_runtime.SecondaryPublicationReport {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.committed_files_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.committed_files_mutex.unlock(io_mod.getIo());
    _ = ctx.committed_files.remember(ctx.alloc, handoff.tracker.raw_path) catch |err| {
        telemetry.log(
            .err,
            "session",
            .{ .turn_id = ctx.session_host.state.active_turn_id },
            "ask committed file tracking failed err={s}",
            .{@errorName(err)},
        );
        return .{ .diff = .skipped, .tracker = .failed };
    };
    return .{ .diff = .skipped, .tracker = .published };
}

fn modelCatalogUnavailable(raw_ctx: *anyopaque) bool {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return ctx.session_host.state.capability_resolver.state == .failed;
}

fn runCloseoutAudit(
    raw_ctx: *anyopaque,
    arena: Allocator,
    request: @import("../agent/runtime/closeout_gate.zig").AuditRequest,
) anyerror!@import("../agent/runtime/closeout_gate.zig").Verdict {
    const closeout_gate = @import("../agent/runtime/closeout_gate.zig");
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    var stream_provider = ctx.agentStreamProvider();
    if (stream_provider.provider_id == null) stream_provider.provider_id = ctx.session_host.state.provider;
    const registry = ctx.toolRegistry();
    const session_permission_mode = ctx.session_host.state.permission_mode;
    const audit_tools = try closeout_gate.selectAuditTools(arena, registry, session_permission_mode == .full_access);
    const AuditToolBridge = struct {
        ask_ctx: *AskContext,
        request_trace: telemetry.Context,
        permission_mode: PermissionMode,

        fn execute(raw: *anyopaque, alloc: Allocator, call: ToolCall) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if ((std.mem.eql(u8, call.name, "shell") or std.mem.eql(u8, call.name, "shell_wait")) and self.permission_mode != .full_access) {
                return alloc.dupe(u8, "Denied: shell is disabled in closeout audit outside full-access mode.");
            }
            var execution_call = call;
            if (std.mem.eql(u8, call.name, "shell")) {
                if (std.json.parseFromSlice(std.json.Value, alloc, call.arguments_json, .{}) catch null) |parsed_args| {
                    defer parsed_args.deinit();
                    if (parsed_args.value == .object) {
                        if (parsed_args.value.object.get("request")) |inner| {
                            if (inner == .object) {
                                execution_call.arguments_json = try std.json.Stringify.valueAlloc(alloc, inner, .{});
                            }
                        }
                    }
                }
            }
            const permission = try requestToolPermissionOutcomeWithRequest(
                @ptrCast(self.ask_ctx),
                alloc,
                execution_call,
                .{
                    .model = self.ask_ctx.session_host.state.model,
                    .pending_assistant = .{ .role = .assistant, .tool_calls = &.{execution_call} },
                    .target_call_id = execution_call.id,
                    .origin = .subagent,
                    .review_attempt_available = false,
                    .trace_ctx = self.request_trace,
                },
                self.permission_mode,
                self.ask_ctx.session_host.state.session_grants,
                null,
                null,
                &.{},
                null,
            );
            if (permission.decision.isDenied()) {
                return alloc.dupe(u8, permission.tool_failure orelse permission.feedback orelse "Denied by permission policy.");
            }
            const authority = permission.execution_authority orelse .ordinary;
            var tool_ctx = self.ask_ctx.toolContext();
            tool_ctx.advertised_dynamic_tool_names = &.{};
            const result = try tool_runtime.executeToolCallAuthorized(tool_ctx, .{
                .telemetry_ctx = self.request_trace,
                .call_allocator = alloc,
                .result_allocator = alloc,
                .call = execution_call,
                .authority = authority,
                .permission_mode = self.permission_mode,
                .root_user_intent_context = "",
                .current_turn_messages = &.{},
                .session_grants = self.ask_ctx.session_host.state.session_grants,
                .advertised_dynamic_tool_names = &.{},
                .max_tool_result_bytes = tool_ctx.max_tool_result_bytes,
            });
            return alloc.dupe(u8, result.model_output);
        }
    };
    var bridge: AuditToolBridge = .{
        .ask_ctx = ctx,
        .request_trace = request.trace_ctx,
        .permission_mode = session_permission_mode,
    };
    const credential: types.CredentialLease = if (ctx.session_host.state.credential_source == .host_managed)
        .host_managed
    else
        .{ .direct = .{
            .secret_bytes = ctx.session_host.state.api_key,
            .source = ctx.session_host.state.credential_source,
            .account_id = ctx.session_host.state.account_id,
        } };
    const resolved_caps = resolveModelCapabilities(@ptrCast(ctx), arena, request.model) catch blk: {
        const bundle = ctx.session_host.state.cfg.provider_set.select(ctx.session_host.state.provider);
        break :blk bundle.fallbackModelCapabilities(request.model);
    };
    const audit_effort: types.ReasoningEffort = if (ctx.session_host.state.effort.eql(types.ReasoningEffort.literal("max")))
        types.ReasoningEffort.literal("high")
    else
        ctx.session_host.state.effort;
    var audit_provider_options = model_capabilities.resolveProviderOptionsForCapabilities(
        resolved_caps,
        audit_effort,
        false,
    );
    if (audit_provider_options.parallel_tool_calls == null) {
        const bundle = ctx.session_host.state.cfg.provider_set.select(ctx.session_host.state.provider);
        if (bundle.capabilities.protocol == .@"openai-chat-completions") {
            audit_provider_options.parallel_tool_calls = true;
        }
    }
    return closeout_gate.runCleanAudit(arena, request, .{
        .stream_provider = stream_provider,
        .credential = credential,
        .session_id = if (ctx.session_host.state.writable) |w| w.active_id else null,
        .tools = audit_tools,
        .tool_executor = .{ .ctx = &bridge, .execute_fn = AuditToolBridge.execute },
        .provider_options = audit_provider_options,
        .usage = &ctx.session_host.state.session.usage,
        .usage_allocator = ctx.alloc,
    });
}

fn releaseAgentTerminalLease(raw_ctx: *anyopaque, session_id: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.release_agent_terminal_lease(ctx.toolContext(), session_id);
}

fn persistUsageCheckpoint(
    raw_ctx: *anyopaque,
    snapshot: session_usage.Snapshot,
) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.session_host.state.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_host.state.session_write_mutex.unlock(io_mod.getIo());
    const writable = if (ctx.session_host.state.writable) |*value|
        value
    else
        return error.SessionPersistenceUnavailable;
    const store = ctx.session_host.state.store orelse return error.SessionPersistenceUnavailable;
    const recovery_checkpoint = try store.prepareUsageRecoveryCheckpoint(
        ctx.alloc,
        writable,
        snapshot,
    );
    _ = try writable.appendEvent(
        ctx.alloc,
        .{ .usage_checkpointed = .{ .usage = snapshot } },
        recovery_checkpoint.timestamp_ms,
    );
    try store.finishUsageRecoveryCheckpoint(
        writable.active_id,
        recovery_checkpoint,
    );
}

/// Overwrite session totals with the latest completion usage (same semantics as
/// interactive `agentReportUsage`). Gateway `input_tokens` is full-prompt
/// occupancy, not a delta, so overwrite rather than accumulate.
fn reportUsage(raw_ctx: *anyopaque, usage: types.Usage) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.session_host.state.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_host.state.session_write_mutex.unlock(io_mod.getIo());
    const writable = if (ctx.session_host.state.writable) |*value| value else return;
    if (usage.input_tokens) |input| writable.state.total_input_tokens = input;
    if (usage.output_tokens) |output| writable.state.total_output_tokens = output;
}

fn resolveModelCapabilities(raw_ctx: *anyopaque, _: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const bundle = ctx.session_host.state.cfg.provider_set.select(ctx.session_host.state.provider);
    const catalog = bundle.model_catalog orelse return bundle.fallbackModelCapabilities(model);
    return ctx.session_host.state.capability_resolver.resolve(
        ctx.alloc,
        catalog,
        .{
            .access = ctx.session_host.state.model_catalog_access,
            .endpoint = ctx.session_host.state.cfg.gateway_models_path,
            .cancel_flag = ctx.cancelFlag(),
        },
        model,
        bundle.fallbackModelCapabilities(model),
    );
}

/// Subagent model overrides resolve against the active provider's configured
/// model catalog (settings `model_metadata`), the same catalog the capability
/// path uses. An empty or unavailable catalog falls back to raw passthrough.
fn resolveModelOverride(raw_ctx: ?*anyopaque, alloc: Allocator, raw_model: []const u8) Allocator.Error!subagent_model_contract.ModelCatalogMatch {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx.?));
    const bundle = ctx.session_host.state.cfg.provider_set.select(ctx.session_host.state.provider);
    const catalog_provider = bundle.model_catalog orelse return .no_catalog;
    _ = ctx.session_host.state.capability_resolver.resolve(
        ctx.alloc,
        catalog_provider,
        .{
            .access = ctx.session_host.state.model_catalog_access,
            .endpoint = ctx.session_host.state.cfg.gateway_models_path,
            .cancel_flag = ctx.cancelFlag(),
        },
        raw_model,
        bundle.fallbackModelCapabilities(raw_model),
    ) catch |err| {
        telemetry.log(.warn, "model", .{ .turn_id = ctx.session_host.state.active_turn_id }, "ask model override catalog unavailable err={s}", .{@errorName(err)});
        return .no_catalog;
    };
    const entries = ctx.session_host.state.capability_resolver.catalogEntries() orelse return .no_catalog;
    var ids = try model_catalog.projectModelIds(alloc, entries);
    defer {
        for (ids.items) |id| mem_utils.free(alloc, id);
        ids.deinit(alloc);
    }
    return subagent_model_contract.matchCatalogModel(alloc, ids.items, raw_model);
}

fn availableModelCapabilities(raw_ctx: *anyopaque, model: []const u8) model_capabilities.Capabilities {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return ctx.session_host.state.capability_resolver.available(
        model,
        ctx.session_host.state.cfg.provider_set.select(ctx.session_host.state.provider).fallbackModelCapabilities(model),
    );
}

fn activeComputerDisplay(raw_ctx: *anyopaque, alloc: Allocator) !?computer_protocol.Display {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const runtime = ctx.toolContext().computer_runtime orelse return null;
    return try runtime.activeDisplay(alloc);
}

fn finalizeTurn(raw_ctx: *anyopaque, turn_id: u64, outcome: types.TurnPresentationOutcome, disposition: ?types.ProviderCompletionDisposition) !void {
    std.debug.assert(turn_id != 0);
    _ = disposition;
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (outcome == .failed or outcome == .paused) {
        ctx.failed = true;
    }
    try finish_code_display_text(ctx, outcome == .completed);
    if (outcome == .completed) discard_restarted_json_preview(ctx);
}

fn transientContextInput(ctx: *AskContext) context_contract.TransientContextInput {
    return .{
        .workspace_root = ctx.session_host.state.workspace_root,
        .access_scope = ctx.session_host.state.workspace_access.scope(ctx.session_host.state.workspace_root),
        .interactive = false,
        .permission_mode = ctx.session_host.state.permission_mode,
        .stale_shell_handles = ctx.session_host.state.session.has_stale_shell_handles,
        .subagent_registry = if (ctx.session_host.state.subagent_host) |child_host| child_host.managed.state_store else null,
    };
}

fn appendRuntimeContext(raw_ctx: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.session_host.state.context_registry.appendDefaultTransient(transientContextInput(ctx), arena, messages);
}

fn turnRuntimeContext(raw_ctx: *anyopaque, arena: Allocator) !?[]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return ctx.session_host.state.context_registry.defaultTurnContext(transientContextInput(ctx), arena);
}

fn appendStaticContext(raw_ctx: *anyopaque, arena: Allocator, project_context: ?[]const u8, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.session_host.state.context_registry.appendDefaultStatic(.{
        .project_context = project_context orelse ctx.modelVisibleProjectContext(),
    }, arena, messages);
    var snapshot = if (ctx.session_host.state.mcp) |mcp|
        try mcp.snapshotModelCatalog(arena, ctx.session_host.state.permission_rules, true)
    else
        try mcp_model_catalog.Snapshot.empty(arena);
    defer snapshot.deinit(arena);
    // No configured servers: the empty listing carries no usable capability.
    if (snapshot.servers.len == 0) return;
    const section = try mcp_model_catalog.render(arena, snapshot);
    if (section.text.len > 0) {
        try messages.append(arena, .{ .role = .system, .content = section.text });
    }
    if (section.notice) |notice| try pushContextNotice(raw_ctx, notice);
}

fn snapshotMcpDefinition(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.snapshotMcpDefinition(ctx.toolContext(), arena, name, known);
}

fn validateToolCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationResult {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (try ctx.session_host.state.cfg.mode_registry.toolPolicyDeniedJson(arena, ctx.session_host.state.tool_set, ctx.session_host.state.mode_id, call.name)) |reason| {
        return .{ .failure = reason };
    }
    return tool_runtime.validateToolCall(ctx.toolContext(), arena, call);
}

fn checkToolAvailability(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.checkToolAvailability(ctx.toolContext(), arena, call);
}

fn allowsSpeculation(raw_ctx: *anyopaque, request: agent_runtime.ToolExecutionRequest) bool {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const state = &ctx.session_host.state;
    if ((state.cfg.mode_registry.toolPolicyDeniedJson(request.call_allocator, state.tool_set, state.mode_id, request.call.name) catch return false) != null) return false;
    return tool_runtime.allowsSpeculation(ctx.toolContext(), request);
}

fn prepareSkillCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, locations: ?*const skill_contract.Locations) !skill_contract.CallPreparation {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.prepareSkillCall(ctx.toolContext(), arena, call, locations);
}

fn cliAdmissionContext(
    ctx: *AskContext,
    advertised_dynamic_tool_names: []const []const u8,
    review_turn: ?permission_auto_classifier.ReviewTurnContext,
) tool_runtime.Context {
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(
        ctx.toolContext(),
        advertised_dynamic_tool_names,
    );
    tool_ctx.permission_review_turn = review_turn;
    return tool_ctx;
}

fn requestPreparedFileMutationPermissionOutcomeForRuntime(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = cliAdmissionContext(ctx, advertised_dynamic_tool_names, review_turn);
    return finishCliPermissionOutcome(
        ctx,
        tool_ctx,
        arena,
        call,
        permission_mode,
        try tool_admission.requestPreparedFileMutationPermissionOutcome(
            tool_ctx.admissionInputWithLiveAuthority(live_authority),
            arena,
            call,
            prepared,
            permission_mode,
            local_grants,
        ),
    );
}

fn requestToolPermissionOutcomeWithRequest(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    var tool_ctx = cliAdmissionContext(ctx, advertised_dynamic_tool_names, review_turn);
    tool_ctx.mcp_review_schema_json = mcp_review_schema_json;
    return finishCliPermissionOutcome(
        ctx,
        tool_ctx,
        arena,
        call,
        permission_mode,
        if (revalidation) |request| switch (request) {
            .action => |action| try tool_admission.revalidateLiveActionPermissionOutcome(
                tool_ctx.admissionInputWithLiveAuthority(live_authority),
                arena,
                call,
                permission_mode,
                local_grants,
                action.authority,
                action.human_approval,
            ),
        } else try tool_admission.requestPermissionOutcome(
            tool_ctx.admissionInputWithLiveAuthority(live_authority),
            arena,
            call,
            permission_mode,
            local_grants,
        ),
    );
}

inline fn failPermissionOutcome(err: anytype) @TypeOf(err)!command_admission.PermissionOutcome {
    return @errorCast(failPermissionOutcomeDynamic(err));
}

noinline fn failPermissionOutcomeDynamic(err: anyerror) anyerror!command_admission.PermissionOutcome {
    return err;
}

fn finishCliPermissionOutcome(
    ctx: *AskContext,
    tool_ctx: tool_runtime.Context,
    arena: Allocator,
    call: ToolCall,
    permission_mode: PermissionMode,
    outcome: command_admission.PermissionOutcome,
) !command_admission.PermissionOutcome {
    if (outcome.decision != .permission_required) return outcome;
    const label = try tool_presentation.formatPlainAction(arena, .{
        .locale = ctx.session_host.state.locale,
        .tool_registry = tool_ctx.tool_registry,
        .call = call,
        .workspace_root = tool_ctx.workspace_root,
    });
    switch (outcome.requirement orelse .approval_required) {
        .configured_rule => try writeBlockedActionGuidance(
            ctx,
            cli_messages.text(ctx.session_host.state.locale, .ask_permission_rule),
            label,
            "noninteractive_permission_prompt_unavailable",
            cli_messages.text(ctx.session_host.state.locale, .ask_permission_rule_hint),
        ),
        .approval_required => try writeBlockedActionGuidance(
            ctx,
            cli_messages.text(ctx.session_host.state.locale, .ask_permission_required),
            label,
            "noninteractive_permission_prompt_unavailable",
            if (permission_mode == .auto)
                cli_messages.text(ctx.session_host.state.locale, .ask_permission_human_hint)
            else
                cli_messages.text(ctx.session_host.state.locale, .ask_permission_auto_hint),
        ),
    }
    try recordToolCallRejected(
        @ptrCast(ctx),
        arena,
        call,
        "Permission required",
        null,
    );
    return failPermissionOutcome(error.NonInteractivePermissionRequired);
}

const TestReviewTurn = struct {
    tool_calls: [1]ToolCall,
    root_messages: [1][]const u8,

    fn init(root_text: []const u8, call: ToolCall) TestReviewTurn {
        return .{
            .tool_calls = .{call},
            .root_messages = .{root_text},
        };
    }

    fn context(self: *const TestReviewTurn) permission_auto_classifier.ReviewTurnContext {
        return .{
            .model = "openai/gpt-5",
            .pending_assistant = .{ .role = .assistant, .tool_calls = &self.tool_calls },
            .target_call_id = self.tool_calls[0].id,
            .origin = .root,
            .trusted_root_context = self.root_messages[0],
        };
    }
};

fn writeBlockedActionGuidance(
    ctx: *AskContext,
    headline: []const u8,
    label: []const u8,
    reason: []const u8,
    hint: []const u8,
) !void {
    try ctx.writeLine(headline);
    try ctx.writeStderr(cli_messages.text(ctx.session_host.state.locale, .ask_blocked_action));
    try ctx.writeStderr(label);
    try ctx.writeStderr(cli_messages.text(ctx.session_host.state.locale, .ask_blocked_reason));
    try ctx.writeStderr(reason);
    try ctx.writeStderr("\n");
    try ctx.writeStderr(hint);
}

fn requestCliPermission(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    _: ToolCall,
    _: ?*const diff_mod.FileReview,
    _: ?[]const PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return switch (try promptCliPermissionApproval(ctx, request.label)) {
        .approve => permission_request.OwnedPermissionResponse.init(alloc, .once, null),
        .deny => permission_request.OwnedPermissionResponse.init(alloc, .deny, null),
        .unavailable => error.PermissionPromptUnavailable,
    };
}

fn promptCliPermissionApproval(
    ctx: *AskContext,
    label: []const u8,
) !PermissionApprovalPromptResult {
    if (!cliContextPermissionPromptAllowed(ctx)) return .unavailable;
    return try ctx.deps.permission_approval_prompt(
        ctx.deps.permission_approval_prompt_ctx,
        ctx.deps.stderr_ctx,
        ctx.deps.write_stderr,
        label,
        ctx,
        notifyAskPermissionAttention,
        ctx.session_host.state.locale,
    );
}

fn notifyAskPermissionAttention(raw: ?*anyopaque) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw.?));
    ctx.dispatchAttentionRequired(.permission);
}

fn emitAskNotificationBell(raw: *anyopaque) void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw));
    if (!ctx.deps.stderr_is_tty(ctx.deps.stderr_ctx)) return;
    ctx.writeStderr("\x07") catch |err| {
        telemetry.log(
            .err,
            "notifications",
            .{ .turn_id = ctx.session_host.state.active_turn_id },
            "reirin ask terminal bell write failed err={s}",
            .{@errorName(err)},
        );
    };
}

fn cliPermissionPromptAllowed(
    output_mode: OutputMode,
    prompt_permissions: bool,
    stdin_is_tty: bool,
) bool {
    return switch (output_mode) {
        .raw, .terminal, .terminal_no_color => true,
        .json, .quiet => prompt_permissions and stdin_is_tty,
    };
}

fn cliContextPermissionPromptAllowed(ctx: *const AskContext) bool {
    return cliPermissionPromptAllowed(
        ctx.output_mode,
        ctx.prompt_permissions,
        ctx.deps.stdin_is_tty(ctx.deps.stdin_ctx),
    );
}

fn displayLocale(ctx: *const AskContext) i18n.Locale {
    return if (ctx.output_mode == .json) .en else ctx.session_host.state.locale;
}

fn formatToolAction(ctx: *AskContext, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    return tool_presentation.formatPlainAction(arena, .{
        .locale = displayLocale(ctx),
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .workspace_root = ctx.session_host.state.workspace_root,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = lifecycleDynamicMcpToolAvailable(ctx, call.name, advertised_dynamic_tool_names),
    });
}

fn describeToolAction(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return formatToolAction(ctx, arena, call, display_target, advertised_dynamic_tool_names);
}

fn resolveToolActionDisplayTarget(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.resolveTerminalDisplayTarget(
        arena,
        displayLocale(ctx),
        ctx.toolRegistry(),
        ctx.session_host.state.workspace_root,
        &ctx.session_host.state.terminal_client,
        &ctx.session_host.state.managed_executions,
        call,
    );
}

fn describeToolActionCompleted(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, displayLocale(ctx), call, .completed)) |line| return line;
    return formatToolAction(ctx, arena, call, display_target, advertised_dynamic_tool_names);
}

fn describeToolActionDenied(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, displayLocale(ctx), call, .{ .stopped = label })) |line| return line;
    const action = try formatToolAction(ctx, arena, call, display_target, advertised_dynamic_tool_names);
    return std.fmt.allocPrint(arena, "{s}: {s}", .{ label, action });
}

fn lifecycleDynamicMcpToolAvailable(ctx: *AskContext, name: []const u8, advertised_dynamic_tool_names: []const []const u8) bool {
    const capability: tool_mcp_runtime.RuntimeCapabilities = if (ctx.session_host.state.mcp == null)
        .{}
    else
        .{ .context = @ptrCast(ctx), .has_tool = mcpHasTool };
    return tool_presentation.dynamicMcpToolAvailable(ctx.toolRegistry(), name, advertised_dynamic_tool_names, capability.context, capability.has_tool, capability.access);
}

fn permissionTargetForCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(
        ctx.toolContext(),
        advertised_dynamic_tool_names,
    );
    return tool_admission.permissionTargetForCall(tool_ctx.admissionInput(), arena, call);
}

fn executeToolCallAuthorized(
    raw_ctx: *anyopaque,
    request: agent_runtime.ToolExecutionRequest,
) !ToolExecutionResult {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    var tool_ctx = ctx.toolContext();
    tool_ctx.root_user_intent_context = request.root_user_intent_context;
    tool_ctx.root_user_messages = request.root_user_messages;
    tool_ctx.root_user_evidence_complete = request.root_user_evidence_complete;
    tool_ctx.session_grants = request.session_grants;
    tool_ctx.advertised_dynamic_tool_names = request.advertised_dynamic_tool_names;
    tool_ctx.max_tool_result_bytes = request.max_tool_result_bytes;
    const result = tool_runtime.executeToolCallAuthorized(
        tool_ctx,
        request,
    ) catch |err| {
        if (request.speculation_cancel != null) return err;
        captureToolExecutionError(ctx, request, err);
        return err;
    };
    if (request.speculation_cancel == null) captureToolExecutionResult(ctx, request, result);
    return result;
}

fn captureToolExecutionError(
    ctx: *AskContext,
    request: agent_runtime.ToolExecutionRequest,
    err: anyerror,
) void {
    if (ctx.output_mode.capturesJson()) {
        appendToolCallRecordBestEffort(
            ctx,
            request.call,
            "error",
            null,
            .runtime_failed,
            @errorName(err),
        );
    }
}

fn captureToolExecutionResult(
    ctx: *AskContext,
    request: agent_runtime.ToolExecutionRequest,
    result: ToolExecutionResult,
) void {
    if (ctx.output_mode.capturesJson()) {
        appendToolCallRecordBestEffort(
            ctx,
            request.call,
            if (result.status == .failure) "error" else "success",
            result,
            if (result.status == .failure)
                if (result.command_result_json != null) .command_failed else .tool_failed
            else
                null,
            null,
        );
    }
    if (result.status == .failure and result.finish_turn) {
        ctx.failed = true;
        ctx.typed_error_code = result.status_detail;
    }
}

fn recordToolCallError(
    ctx: *AskContext,
    call: ToolCall,
    model_output: []const u8,
    command_result_json: ?[]const u8,
    category: workspace_diagnostics.ToolCallOutcome,
    code: []const u8,
) void {
    if (!ctx.output_mode.capturesJson()) return;
    appendToolCallRecordBestEffort(
        ctx,
        call,
        "error",
        .{
            .status = .failure,
            .model_output = model_output,
            .command_result_json = command_result_json,
        },
        category,
        code,
    );
}

fn recordToolCallRejected(
    raw_ctx: *anyopaque,
    _: Allocator,
    call: ToolCall,
    model_output: []const u8,
    command_result_json: ?[]const u8,
) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    recordToolCallError(ctx, call, model_output, command_result_json, .rejected, "rejected");
}

fn recordToolCallFailed(
    raw_ctx: *anyopaque,
    _: Allocator,
    call: ToolCall,
    model_output: []const u8,
    command_result_json: ?[]const u8,
) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    recordToolCallError(ctx, call, model_output, command_result_json, .tool_failed, "tool_failed");
}

fn appendToolCallRecordBestEffort(
    ctx: *AskContext,
    call: ToolCall,
    status: []const u8,
    result: ?ToolExecutionResult,
    error_category: ?workspace_diagnostics.ToolCallOutcome,
    error_code: ?[]const u8,
) void {
    appendToolCallRecord(
        ctx,
        call,
        status,
        result,
        error_category,
        error_code,
    ) catch |err| {
        telemetry.log(
            .err,
            "cli_ask",
            .{ .turn_id = ctx.session_host.state.active_turn_id },
            "tool-call capture dropped name={s} status={s} err={s}",
            .{ call.name, status, @errorName(err) },
        );
    };
}

fn appendToolCallRecord(
    ctx: *AskContext,
    call: ToolCall,
    status: []const u8,
    result: ?ToolExecutionResult,
    error_category: ?workspace_diagnostics.ToolCallOutcome,
    explicit_error_code: ?[]const u8,
) !void {
    ctx.tool_call_records_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.tool_call_records_mutex.unlock(io_mod.getIo());

    const name = try mem_utils.dupe(ctx.alloc, call.name);
    errdefer mem_utils.free(ctx.alloc, name);
    const owned_status = try mem_utils.dupe(ctx.alloc, status);
    errdefer mem_utils.free(ctx.alloc, owned_status);
    var scratch_state = std.heap.ArenaAllocator.init(ctx.alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const is_shell = std.mem.eql(u8, call.name, "shell") or std.mem.eql(u8, call.name, "shell_wait");
    const action = if (is_shell and error_category != null)
        shell_action_for_call(scratch, call)
    else
        null;
    const error_code = if (is_shell and error_category != null)
        try ctx.alloc.dupe(
            u8,
            explicit_error_code orelse shell_failure_code(
                scratch,
                error_category.?,
                result,
            ),
        )
    else
        null;
    errdefer if (error_code) |code| mem_utils.free(ctx.alloc, code);
    const command_result_json = if (result) |execution|
        if (execution.command_result_json) |json|
            try mem_utils.dupe(ctx.alloc, json)
        else
            null
    else
        null;
    errdefer if (command_result_json) |json| mem_utils.free(ctx.alloc, json);
    const ask_question_text = try questionTextForAskCall(ctx.alloc, call);
    errdefer if (ask_question_text) |text| mem_utils.free(ctx.alloc, text);

    try ctx.tool_call_records.append(ctx.alloc, .{
        .name = name,
        .status = owned_status,
        .action = action,
        .error_category = if (is_shell) error_category else null,
        .error_code = error_code,
        .command_result_json = command_result_json,
        .ask_question_text = ask_question_text,
        .web_search_completion = if (result) |execution| execution.web_search_completion else null,
        .web_fetch_completion = if (result) |execution| execution.web_fetch_completion else null,
    });
}

fn shell_action_for_call(arena: Allocator, call: ToolCall) ?ShellAction {
    const is_wait_tool = std.mem.eql(u8, call.name, "shell_wait");
    if (!std.mem.eql(u8, call.name, "shell") and !is_wait_tool) return null;
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        call.arguments_json,
        .{},
    ) catch return if (is_wait_tool) .interact else null;
    const root = switch (parsed) {
        .object => |object| object,
        else => return if (is_wait_tool) .interact else null,
    };
    if (is_wait_tool) {
        return if (json_bool(root, "stop")) .stop else .interact;
    }
    const request = if (root.get("request")) |value| switch (value) {
        .object => |object| object,
        else => return null,
    } else root;
    if (request.get("action")) |value| {
        const action = switch (value) {
            .string => |s| s,
            else => return null,
        };
        return std.meta.stringToEnum(ShellAction, action);
    }
    if (request.get("command") != null) return .run;
    if (request.get("session_id") != null) return if (json_bool(request, "stop")) .stop else .interact;
    return null;
}

fn shell_failure_code(
    arena: Allocator,
    category: workspace_diagnostics.ToolCallOutcome,
    result: ?ToolExecutionResult,
) []const u8 {
    return switch (category) {
        .succeeded => "tool_failed",
        .rejected => "rejected",
        .runtime_failed => "runtime_failed",
        .command_failed => command_failure_code(arena, result),
        .tool_failed => shell_tool_failure_code(arena, result),
    };
}

fn command_failure_code(
    arena: Allocator,
    result: ?ToolExecutionResult,
) []const u8 {
    const json = (result orelse return "command_failed").command_result_json orelse
        return "command_failed";
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch
        return "command_failed";
    const object = switch (parsed) {
        .object => |value| value,
        else => return "command_failed",
    };
    if (json_bool(object, "termination_indeterminate")) return "termination_indeterminate";
    if (json_bool(object, "output_incomplete")) return "output_incomplete";
    if (json_bool(object, "timed_out")) return "timeout";
    if (json_has_value(object, "signal")) return "signal";
    if (json_nonzero_int(object, "exit_code")) return "nonzero_exit";
    return "command_failed";
}

fn xmlHeaderAttr(text: []const u8, tag_prefix: []const u8, attr: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, tag_prefix)) return null;
    const close_idx = std.mem.indexOfScalar(u8, text, '>') orelse return null;
    const header = text[tag_prefix.len..close_idx];
    var i: usize = 0;
    while (i < header.len) {
        while (i < header.len and (header[i] == ' ' or header[i] == '\t' or header[i] == '/')) : (i += 1) {}
        if (i >= header.len) break;
        const key_start = i;
        while (i < header.len and header[i] != '=' and header[i] != ' ') : (i += 1) {}
        const key = header[key_start..i];
        if (i + 1 >= header.len or header[i] != '=' or header[i + 1] != '"') break;
        i += 2;
        const val_start = i;
        while (i < header.len and header[i] != '"') : (i += 1) {}
        if (i >= header.len) break;
        const val = header[val_start..i];
        i += 1;
        if (std.mem.eql(u8, key, attr)) return val;
    }
    return null;
}

fn shell_tool_failure_code(
    arena: Allocator,
    result: ?ToolExecutionResult,
) []const u8 {
    const body = (result orelse return "tool_failed").model_output;
    if (std.mem.startsWith(u8, body, "<tool_error ")) {
        const tool = xmlHeaderAttr(body, "<tool_error ", "tool") orelse return "tool_failed";
        if (!std.mem.eql(u8, tool, "shell") and !std.mem.eql(u8, tool, "shell_wait")) return "tool_failed";
        const code = xmlHeaderAttr(body, "<tool_error ", "code") orelse return "tool_failed";
        if (!safe_error_code(code)) return "tool_failed";
        return code;
    }
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
        return "tool_failed";
    const root = switch (parsed) {
        .object => |value| value,
        else => return "tool_failed",
    };
    const failure = switch (root.get("error") orelse return "tool_failed") {
        .object => |value| value,
        else => return "tool_failed",
    };
    const tool = switch (failure.get("tool") orelse return "tool_failed") {
        .string => |value| value,
        else => return "tool_failed",
    };
    if (!std.mem.eql(u8, tool, "shell") and !std.mem.eql(u8, tool, "shell_wait")) return "tool_failed";
    const code = switch (failure.get("code") orelse return "tool_failed") {
        .string => |value| value,
        else => return "tool_failed",
    };
    if (!safe_error_code(code)) return "tool_failed";
    return code;
}

fn safe_error_code(code: []const u8) bool {
    if (code.len == 0 or code.len > 64) return false;
    for (code) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    }
    return true;
}

fn json_bool(object: std.json.ObjectMap, name: []const u8) bool {
    return switch (object.get(name) orelse return false) {
        .bool => |value| value,
        else => false,
    };
}

fn json_has_value(object: std.json.ObjectMap, name: []const u8) bool {
    return switch (object.get(name) orelse return false) {
        .null => false,
        else => true,
    };
}

fn json_nonzero_int(object: std.json.ObjectMap, name: []const u8) bool {
    return switch (object.get(name) orelse return false) {
        .integer => |value| value != 0,
        else => false,
    };
}

fn questionTextForAskCall(alloc: Allocator, call: ToolCall) !?[]u8 {
    if (!std.mem.eql(u8, call.name, "ask_user_question")) return null;
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        alloc,
        call.arguments_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const questions_value = parsed.value.object.get("questions") orelse return null;
    if (questions_value != .array or questions_value.array.items.len == 0) return null;
    const first = questions_value.array.items[0];
    if (first != .object) return null;
    const question_value = first.object.get("question") orelse return null;
    if (question_value != .string) return null;
    const text = std.mem.trim(u8, question_value.string, " \t\r\n");
    if (text.len == 0) return null;
    const max_question_text_bytes: usize = 256;
    return try alloc.dupe(
        u8,
        text_utils.utf8PrefixByBytes(text, max_question_text_bytes),
    );
}

fn propagateHistoryTurn(raw_ctx: *anyopaque, turn: HistoryTurn) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    var prepared = try ctx.session_host.state.session.prepareHistoryEntry(ctx.alloc, turn);
    var prepared_owned = true;
    defer if (prepared_owned) types.freeHistoryTurn(ctx.alloc, prepared);
    ctx.session_host.state.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_host.state.session_write_mutex.unlock(io_mod.getIo());
    const writable = if (ctx.session_host.state.writable) |*value| value else {
        ctx.session_host.state.session.commitPreparedHistoryEntry(ctx.alloc, prepared);
        prepared_owned = false;
        return;
    };
    try writable.prepareHistoryTurnForCommit(ctx.alloc, &prepared);
    _ = writable.appendEvent(
        ctx.alloc,
        .{ .history_turn_committed = .{
            .conversation_language = ctx.session_host.state.session.languageSnapshot(),
            .total_input_tokens = writable.state.total_input_tokens,
            .total_output_tokens = writable.state.total_output_tokens,
            .turn = prepared,
        } },
        io_mod.milliTimestamp(),
    ) catch |err| {
        if (err == error.SessionPersistenceUncertain) ctx.session_host.state.prompt_snapshot_committed = true;
        return err;
    };
    ctx.session_host.state.session.commitPreparedHistoryEntry(ctx.alloc, prepared);
    prepared_owned = false;
    ctx.session_host.state.prompt_snapshot_committed = true;
}

fn commitContextCompaction(
    raw_ctx: *anyopaque,
    summary: types.CompactedSummaryHistoryTurn,
    active_prefix: ?types.AssistantHistoryTurn,
    retained_from: ?types.ContextHistoryCut,
) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.session_host.state.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_host.state.session_write_mutex.unlock(io_mod.getIo());
    const prepared = try session_runtime.prepareCompactedHistory(ctx.alloc, ctx.session_host.state.session.agent.history.items, summary, retained_from orelse .{ .turns = session_runtime.rawHistoryTurnCount(ctx.session_host.state.session.agent.history.items) });
    errdefer types.freeHistoryTurnSlice(ctx.alloc, prepared);
    if (ctx.session_host.state.writable) |*writable| {
        _ = writable.commitContextCompaction(ctx.alloc, summary, active_prefix, retained_from, io_mod.milliTimestamp()) catch |err| {
            if (err == error.SessionPersistenceUncertain and active_prefix != null) ctx.session_host.state.prompt_snapshot_committed = true;
            return err;
        };
        if (active_prefix != null) ctx.session_host.state.prompt_snapshot_committed = true;
    }
    ctx.session_host.state.session.commitCompactedHistory(ctx.alloc, prepared);
}

fn setRecoveryCheckpoint(
    raw_ctx: *anyopaque,
    checkpoint: session_codec.RecoveryCheckpoint,
) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    errdefer |err| if (err == error.SessionPersistenceUncertain) {
        ctx.session_host.state.prompt_snapshot_committed = true;
    };
    ctx.session_host.state.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_host.state.session_write_mutex.unlock(io_mod.getIo());
    const writable = if (ctx.session_host.state.writable) |*value| value else return error.SessionPersistenceUnavailable;
    const now_ms = io_mod.milliTimestamp();
    _ = try writable.appendEvent(
        ctx.alloc,
        .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } },
        now_ms,
    );
    ctx.session_host.state.prompt_snapshot_committed = true;
}

fn clearRecoveryCheckpoint(raw_ctx: *anyopaque) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.session_host.state.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.session_host.state.session_write_mutex.unlock(io_mod.getIo());
    const writable = if (ctx.session_host.state.writable) |*value| value else return error.SessionPersistenceUnavailable;
    if (writable.state.recovery_checkpoint == null) return;
    _ = try writable.appendEvent(
        ctx.alloc,
        .{ .recovery_checkpoint_cleared = .{} },
        io_mod.milliTimestamp(),
    );
}

fn flushAskSessionUsage(
    ctx: *AskContext,
    writable: *session_store.LoadedWritableSession,
) !void {
    const now_ms = io_mod.milliTimestamp();
    var usage = try ctx.session_host.state.session.usage.snapshot(ctx.alloc);
    defer usage.deinit(ctx.alloc);
    _ = try writable.appendEvent(
        ctx.alloc,
        .{ .usage_checkpointed = .{ .usage = usage } },
        now_ms,
    );
    ctx.session_host.state.session.usage.markClean(usage);
}

fn propagateGrant(_: *anyopaque, _: []const u8, _: []const u8) !void {}

fn pushEvent(raw_ctx: *anyopaque, event: WorkerEvent) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    switch (event) {
        .clear_route_recovery_status => ctx.last_recovery_status = null,
        .provider_resolved => |slug| {
            if (ctx.resolved_provider) |old| mem_utils.free(ctx.alloc, old);
            ctx.resolved_provider = try mem_utils.dupe(ctx.alloc, slug);
        },
        .finish_prompt => |finished| {
            try finish_code_display_text(ctx, finished.terminal_outcome == .completed);
            ctx.final_output.clearRetainingCapacity();
            if (finished.terminal_outcome == .completed) switch (finished.turn) {
                .assistant => |turn| {
                    const presentation = @import("../agent/runtime/assistant_stream.zig");
                    const source = finished.presentation_text orelse turn.assistant;
                    const text = if (ctx.session_host.state.tool_call_mode == .code and ctx.output_mode != .json)
                        code_action.final_prefix(source).prose
                    else
                        source;
                    const normalized = try presentation.normalizeAssistantTextForDisplay(ctx.alloc, text);
                    defer mem_utils.free(ctx.alloc, normalized);
                    try ctx.final_output.appendSlice(ctx.alloc, presentation.textForCompletedPresentation(text, normalized));
                },
                .compacted_summary, .interrupted => {},
            };
        },
        else => {},
    }
}

fn pushText(raw_ctx: *anyopaque, emission: agent_runtime.TextEmission) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    switch (emission) {
        .assistant_started => {
            try finish_code_display_text(ctx, false);
            reset_code_display_text(ctx);
            discard_restarted_json_preview(ctx);
            ctx.response_output_start = ctx.assistant_output.items.len;
        },
        .assistant_restarted => |text| {
            try finish_code_display_text(ctx, false);
            reset_code_display_text(ctx);
            switch (ctx.output_mode) {
                .raw => try writeRawAssistantBytes(ctx, text),
                .json => {
                    ctx.response_restart_pending = true;
                    try ctx.writeStderr(text);
                },
                .quiet => try ctx.writeStderr(text),
                .terminal, .terminal_no_color => try ctx.presenter.?.pushText(text),
            }
        },
        .assistant_source => |text| switch (ctx.output_mode) {
            .raw => if (ctx.session_host.state.tool_call_mode == .code)
                try push_code_display_text(ctx, text, .streaming)
            else
                try pushRawAssistantText(ctx, text),
            .json => try pushRawAssistantText(ctx, text),
            .quiet, .terminal, .terminal_no_color => {},
        },
        .assistant_rendered => |text| switch (ctx.output_mode) {
            .terminal, .terminal_no_color => if (ctx.session_host.state.tool_call_mode == .code)
                try push_code_display_text(ctx, text, .streaming)
            else
                try ctx.presenter.?.pushText(text),
            .quiet, .json, .raw => {},
        },
        .operational => |text| switch (ctx.output_mode) {
            .terminal, .terminal_no_color => try ctx.presenter.?.pushText(text),
            .quiet, .json, .raw => try ctx.writeStderr(text),
        },
    }
}

fn reset_code_display_text(ctx: *AskContext) void {
    ctx.code_display_source.clearRetainingCapacity();
    ctx.code_display_bytes = 0;
    ctx.code_display_hidden = false;
}

/// `release` shows what the projection withheld from a response that ended
/// the turn unclaimed by a code action, such as a fenced tools.call example.
fn finish_code_display_text(ctx: *AskContext, release: bool) !void {
    if (codeTextEnabled(ctx)) {
        try push_code_display_text(ctx, "", if (release) .released else .settled);
    }
}

const CodeDisplayStage = enum { streaming, settled, released };

fn push_code_display_text(ctx: *AskContext, text: []const u8, stage: CodeDisplayStage) !void {
    if (ctx.code_display_hidden) return;
    if (text.len == 0 and ctx.code_display_bytes == ctx.code_display_source.items.len) return;
    try ctx.code_display_source.appendSlice(ctx.alloc, text);
    const source = ctx.code_display_source.items;
    // Raw output projects the source itself. Terminal output receives text
    // the runtime already projected, which withholds fenced calls until
    // the runtime accepts them as final text.
    const prefix = if (ctx.output_mode != .raw)
        code_action.rendered_prefix(source, stage == .streaming)
    else if (stage == .released)
        code_action.final_prefix(source)
    else
        code_action.display_prefix(source, stage == .streaming);
    if (prefix.prose.len > ctx.code_display_bytes) {
        const visible = prefix.prose[ctx.code_display_bytes..];
        if (ctx.output_mode == .raw) {
            try pushRawAssistantText(ctx, visible);
        } else {
            try ctx.presenter.?.pushText(visible);
        }
    }
    ctx.code_display_bytes = @max(ctx.code_display_bytes, prefix.prose.len);
    ctx.code_display_hidden = prefix.has_action;
    if (prefix.has_action) {
        // The provider/session keeps the source. This projection need not retain
        // or repeatedly scan the hidden action body.
        ctx.code_display_source.clearRetainingCapacity();
        ctx.code_display_bytes = 0;
    }
}

fn discard_restarted_json_preview(ctx: *AskContext) void {
    if (!ctx.response_restart_pending) return;
    telemetry.log(.debug, "agent", .{ .turn_id = ctx.session_host.state.active_turn_id }, "discarding interrupted JSON preview bytes={d}", .{ctx.assistant_output.items.len - ctx.response_output_start});
    ctx.assistant_output.shrinkRetainingCapacity(ctx.response_output_start);
    ctx.response_restart_pending = false;
    ctx.raw_has_output = ctx.assistant_output.items.len > 0;
    ctx.raw_boundary_pending = ctx.raw_has_output;
    ctx.raw_trailing_newlines = if (std.mem.endsWith(u8, ctx.assistant_output.items, "\n\n"))
        2
    else if (std.mem.endsWith(u8, ctx.assistant_output.items, "\n"))
        1
    else
        0;
}

fn pushRawAssistantText(ctx: *AskContext, text: []const u8) !void {
    if (text.len == 0) return;
    if (ctx.raw_boundary_pending and ctx.raw_has_output) {
        const separator = if (ctx.raw_trailing_newlines >= 2)
            ""
        else if (ctx.raw_trailing_newlines == 1)
            "\n"
        else
            "\n\n";
        try writeRawAssistantBytes(ctx, separator);
    }
    ctx.raw_boundary_pending = false;
    try writeRawAssistantBytes(ctx, text);
}

fn writeRawAssistantBytes(ctx: *AskContext, text: []const u8) !void {
    if (ctx.output_mode == .json) try ctx.assistant_output.appendSlice(ctx.alloc, text);
    if (ctx.output_mode == .raw) try ctx.writeStdout(text);
    if (text.len == 0) return;
    ctx.raw_has_output = true;
    var trailing: usize = 0;
    while (trailing < text.len and text[text.len - trailing - 1] == '\n') : (trailing += 1) {}
    ctx.raw_trailing_newlines = if (trailing == text.len)
        @min(2, ctx.raw_trailing_newlines + @as(u8, @intCast(@min(trailing, 2))))
    else
        @intCast(@min(trailing, 2));
}

fn codeTextEnabled(ctx: *const AskContext) bool {
    return ctx.session_host.state.tool_call_mode == .code and (ctx.output_mode == .raw or ctx.output_mode.isTerminal());
}

fn codeTextBlockForGroup(ctx: *AskContext, group: ?types.ToolPresentationGroupId) ?*CodeTextBlock {
    const target = group orelse return null;
    for (ctx.code_text_blocks.items) |*block| {
        if (block.group.turn_id == target.turn_id and block.group.anchor_step_id == target.anchor_step_id) return block;
    }
    return null;
}

fn codeTextCallForId(block: *CodeTextBlock, call_id: []const u8) ?*CodeTextCall {
    for (block.calls.items) |*call| {
        if (std.mem.eql(u8, call.call_id, call_id)) return call;
    }
    return null;
}

fn beginCodeTextCall(ctx: *AskContext, block: *CodeTextBlock, id: types.ToolLifecycleId, tool_name: []const u8, arguments_json: ?[]const u8) !*CodeTextCall {
    const phrase = if (arguments_json) |arguments| phrase: {
        const call: ToolCall = .{ .id = id.call_id, .name = tool_name, .arguments_json = arguments };
        break :phrase (try code_action_presentation.subagentIdentityPhrase(ctx.alloc, ctx.session_host.state.locale, call)) orelse
            try tool_presentation.formatPlainAction(ctx.alloc, .{
                .locale = ctx.session_host.state.locale,
                .tool_registry = ctx.toolRegistry(),
                .workspace_root = ctx.session_host.state.workspace_root,
                .call = call,
            });
    } else try mem_utils.dupe(ctx.alloc, tool_name);
    errdefer mem_utils.free(ctx.alloc, phrase);
    if (codeTextCallForId(block, id.call_id)) |call| {
        if (!std.mem.eql(u8, call.presentation.tool_name, tool_name)) {
            const name = try mem_utils.dupe(ctx.alloc, tool_name);
            mem_utils.free(ctx.alloc, call.presentation.tool_name);
            call.presentation.tool_name = name;
        }
        mem_utils.free(ctx.alloc, call.presentation.phrase);
        call.presentation.phrase = phrase;
        return call;
    }
    const owned_id = try mem_utils.dupe(ctx.alloc, id.call_id);
    errdefer mem_utils.free(ctx.alloc, owned_id);
    const owned_name = try mem_utils.dupe(ctx.alloc, tool_name);
    errdefer mem_utils.free(ctx.alloc, owned_name);
    try block.calls.append(ctx.alloc, .{
        .call_id = owned_id,
        .presentation = .{ .tool_name = owned_name, .phrase = phrase, .state = .running },
    });
    return &block.calls.items[block.calls.items.len - 1];
}

/// Prints the settled calls of one code action as a tree; the wrapper itself
/// has no row, so an action without calls prints nothing.
fn emitCodeTextBlock(ctx: *AskContext, block: *CodeTextBlock) !void {
    if (block.finished) return;
    block.finished = true;
    if (block.calls.items.len == 0) return;
    const style: code_action_presentation.Style = if (ctx.output_mode == .terminal) .{
        .locale = ctx.session_host.state.locale,
        .success = ui_render.green_style,
        .failure = ui_render.red_style,
        .dim = ui_render.dim_style,
        .reset = ui_render.reset_style,
    } else .{ .locale = ctx.session_host.state.locale };
    const calls = try ctx.alloc.alloc(code_action_presentation.Call, block.calls.items.len);
    defer mem_utils.free(ctx.alloc, calls);
    for (block.calls.items, calls) |call, *display| {
        display.* = call.presentation;
        if (display.state == .running) {
            display.state = .failed;
            display.hint = cli_messages.text(ctx.session_host.state.locale, .ask_interrupted);
        }
    }
    var out: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer mem_utils.deinitWriter(&out);
    const cols = if (ctx.presenter) |presenter| presenter.shell.layout.cols else std.math.maxInt(u16);
    try code_action_presentation.writeBlock(&out.writer, calls, cols, style);
    const text = out.written();
    if (ctx.output_mode == .raw) {
        if (ctx.raw_has_output) ctx.raw_boundary_pending = true;
        try pushRawAssistantText(ctx, text);
        try writeRawAssistantBytes(ctx, "\n");
        ctx.raw_boundary_pending = true;
    } else {
        try ctx.presenter.?.pushText("\n");
        try ctx.presenter.?.pushText(text);
        try ctx.presenter.?.pushText("\n");
    }
}

/// Capture only children associated with a code card. Native calls keep their
/// existing output path, even when they occur during a code-mode request.
fn pushCodeToolLifecycle(ctx: *AskContext, event: types.ToolLifecycleEvent) !bool {
    if (!codeTextEnabled(ctx)) return false;
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    switch (event) {
        .provisional => |started| {
            const name = started.tool_name orelse return false;
            if (std.mem.eql(u8, name, "code_action")) {
                const group = started.presentation_group_id orelse return false;
                if (codeTextBlockForGroup(ctx, group) == null) {
                    const id = try mem_utils.dupe(ctx.alloc, started.id.call_id);
                    errdefer mem_utils.free(ctx.alloc, id);
                    try ctx.code_text_blocks.append(ctx.alloc, .{ .card_id = id, .group = group });
                }
                return true;
            }
            const block = codeTextBlockForGroup(ctx, started.presentation_group_id) orelse return false;
            if (codeTextCallForId(block, started.id.call_id) == null) _ = try beginCodeTextCall(ctx, block, started.id, name, null);
            return true;
        },
        .authoritative_started => |started| {
            const block = codeTextBlockForGroup(ctx, started.presentation_group_id) orelse return false;
            const call = try beginCodeTextCall(ctx, block, started.id, started.tool_name, started.arguments_json);
            if (!call.authoritative) ctx.step_count += 1;
            call.authoritative = true;
            return true;
        },
        .progress => |progress| {
            for (ctx.code_text_blocks.items) |*block| {
                if (block.group.turn_id != progress.id.turn_id) continue;
                if (std.mem.eql(u8, block.card_id, progress.id.call_id)) return true;
                if (codeTextCallForId(block, progress.id.call_id)) |call| {
                    if (!call.authoritative and !std.mem.eql(u8, call.presentation.phrase, progress.text)) {
                        const phrase = try mem_utils.dupe(ctx.alloc, progress.text);
                        mem_utils.free(ctx.alloc, call.presentation.phrase);
                        call.presentation.phrase = phrase;
                    }
                    return true;
                }
            }
        },
        .terminal => |terminal| {
            for (ctx.code_text_blocks.items) |*block| {
                if (block.group.turn_id != terminal.id.turn_id) continue;
                if (std.mem.eql(u8, block.card_id, terminal.id.call_id)) {
                    try emitCodeTextBlock(ctx, block);
                    return true;
                }
                const call = codeTextCallForId(block, terminal.id.call_id) orelse continue;
                const command_reason = try code_action_presentation.commandFailureReason(ctx.alloc, ctx.session_host.state.locale, if (terminal.result_memory) |memory| memory.command_process_presentation else null);
                const failed = terminal.outcome.kind != .completed or command_reason != null;
                const reason: ?[]const u8 = if (command_reason) |value|
                    value
                else if (failed)
                    try code_action_presentation.failureReason(ctx.alloc, ctx.session_host.state.locale, terminal.result)
                else
                    null;
                if (call.presentation.hint) |previous| mem_utils.free(ctx.alloc, previous);
                call.presentation.hint = reason;
                call.presentation.state = if (failed) .failed else .completed;
                return true;
            }
        },
        .turn_finished => |finished| {
            for (ctx.code_text_blocks.items) |*block| {
                if (block.group.turn_id == finished.turn_id and !block.finished) try emitCodeTextBlock(ctx, block);
            }
        },
    }
    return false;
}

fn isCodeTextCall(ctx: *AskContext, turn_id: ?u64, call_id: []const u8) bool {
    if (!codeTextEnabled(ctx)) return false;
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    for (ctx.code_text_blocks.items) |*block| {
        if (turn_id) |id| if (block.group.turn_id != id) continue;
        if (codeTextCallForId(block, call_id) != null) return true;
    }
    return false;
}

fn pushToolLifecycle(raw_ctx: *anyopaque, event: types.ToolLifecycleEvent) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (try pushCodeToolLifecycle(ctx, event)) return;
    if (ctx.output_mode.isTerminal()) {
        try ctx.presenter.?.pushToolLifecycle(event);
    }
    switch (event) {
        .provisional => |provisional| if (!ctx.output_mode.isTerminal()) {
            const tool_name = provisional.tool_name orelse return;
            // A code card is a wrapper, and its children are provisioned before
            // their targets resolve; each child reports once when it starts.
            if (std.mem.eql(u8, tool_name, "code_action")) {
                ctx.code_action_group = provisional.presentation_group_id;
                return;
            }
            if (ctx.code_action_group) |group| if (provisional.presentation_group_id) |child_group| {
                if (std.meta.eql(group, child_group)) return;
            };
            // A streamed native call's label precedes its resolved target; it
            // reports once from its authoritative start. Only a call the
            // provider may have executed never starts locally, so its streamed
            // label is its sole report.
            if (!runtime_tool_presentation.streamStartMayHaveExecutedAtProvider(ctx.toolRegistry(), tool_name)) return;
            try beginPendingToolProgress(ctx, provisional.id.call_id, tool_name);
        },
        .authoritative_started => |started| {
            ctx.step_count += 1;
            if (!ctx.output_mode.isTerminal()) {
                try beginPendingToolProgress(ctx, started.id.call_id, started.tool_name);
            }
            if (ctx.raw_has_output) ctx.raw_boundary_pending = true;
        },
        .progress => |progress| if (!ctx.output_mode.isTerminal()) {
            try publishPendingToolProgress(ctx, progress.id.call_id, progress.text);
        },
        .turn_finished => if (!ctx.output_mode.isTerminal()) clearPendingToolProgress(ctx),
        .terminal => |value| if (!ctx.output_mode.isTerminal()) {
            try settlePendingToolProgress(ctx, value.id.call_id, value.outcome);
        },
    }
}

fn beginPendingToolProgress(ctx: *AskContext, call_id: []const u8, tool_name: []const u8) !void {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    discardPendingToolProgressLocked(ctx, call_id);

    const owned_id = try mem_utils.dupe(ctx.alloc, call_id);
    errdefer mem_utils.free(ctx.alloc, owned_id);
    const owned_name = try mem_utils.dupe(ctx.alloc, tool_name);
    errdefer mem_utils.free(ctx.alloc, owned_name);
    try ctx.pending_tool_progress.append(ctx.alloc, .{
        .call_id = owned_id,
        .tool_name = owned_name,
    });
}

fn publishPendingToolProgress(ctx: *AskContext, call_id: []const u8, text: []const u8) !void {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());

    const pending = findPendingToolProgressLocked(ctx, call_id) orelse return;
    const owned_text = try mem_utils.dupe(ctx.alloc, text);
    if (pending.text) |previous| mem_utils.free(ctx.alloc, previous);
    pending.text = owned_text;
    pending.visible = false;
    if (ctx.toolRegistry().lookup(pending.tool_name)) |tool| {
        if (tool.executor_kind == .web_fetch) return;
    }
    if (consumeDeferredToolProgressLocked(ctx, text)) {
        pending.visible = true;
        return;
    }
    if (ctx.stderr_rows_decorated) try ctx.writeStderr(stderr_tool_marker);
    try ctx.writeStderr(text);
    try ctx.writeStderr("\n");
    ctx.command_output_rows = 0;
    pending.visible = true;
}

fn settlePendingToolProgress(ctx: *AskContext, call_id: []const u8, outcome: types.ToolOutcome) !void {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    var pending = takePendingToolProgressLocked(ctx, call_id) orelse return;
    defer pending.deinit(ctx.alloc);
    const context_deferred = outcome.kind == .deferred and
        std.mem.startsWith(u8, outcome.summary, types.context_deferred_tool_status_label ++ " ");
    const not_executed = outcome.kind == .denied and
        std.mem.startsWith(u8, outcome.summary, types.deferred_tool_result_output ++ ": ");
    if (!context_deferred and !not_executed) return;
    if (!pending.visible) return;
    const text = pending.text orelse return;
    try ctx.deferred_tool_progress.append(ctx.alloc, text);
    pending.text = null;
}

fn discardPendingToolProgressLocked(ctx: *AskContext, call_id: []const u8) void {
    for (ctx.pending_tool_progress.items, 0..) |pending, index| {
        if (!std.mem.eql(u8, pending.call_id, call_id)) continue;
        const removed = ctx.pending_tool_progress.swapRemove(index);
        removed.deinit(ctx.alloc);
        return;
    }
}

fn takePendingToolProgressLocked(ctx: *AskContext, call_id: []const u8) ?PendingToolProgress {
    for (ctx.pending_tool_progress.items, 0..) |pending, index| {
        if (std.mem.eql(u8, pending.call_id, call_id)) {
            return ctx.pending_tool_progress.swapRemove(index);
        }
    }
    return null;
}

fn findPendingToolProgressLocked(ctx: *AskContext, call_id: []const u8) ?*PendingToolProgress {
    for (ctx.pending_tool_progress.items) |*pending| {
        if (std.mem.eql(u8, pending.call_id, call_id)) return pending;
    }
    return null;
}

fn consumeDeferredToolProgressLocked(ctx: *AskContext, text: []const u8) bool {
    for (ctx.deferred_tool_progress.items, 0..) |progress, index| {
        if (!std.mem.eql(u8, progress, text)) continue;
        mem_utils.free(ctx.alloc, ctx.deferred_tool_progress.swapRemove(index));
        return true;
    }
    return false;
}

fn clearPendingToolProgress(ctx: *AskContext) void {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    for (ctx.pending_tool_progress.items) |progress| progress.deinit(ctx.alloc);
    ctx.pending_tool_progress.clearRetainingCapacity();
    for (ctx.deferred_tool_progress.items) |progress| mem_utils.free(ctx.alloc, progress);
    ctx.deferred_tool_progress.clearRetainingCapacity();
}

fn onWebSearchProgress(raw_ctx: *anyopaque, call_id: []const u8, progress: types.WebSearchProgress) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (isCodeTextCall(ctx, null, call_id)) return;
    if (ctx.output_mode.isTerminal()) return;
    const alloc = std.heap.c_allocator;
    const line = try tool_presentation.formatWebSearchProgressPlain(alloc, ctx.session_host.state.locale, progress);
    defer mem_utils.free(alloc, line);
    // The call's lifecycle label already reported its first query.
    if (progress == .query_started and pendingToolProgressShows(ctx, call_id, line)) return;
    ctx.web_search_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.web_search_progress_mutex.unlock(io_mod.getIo());
    try ctx.writeLine(line);
}

/// True when `call_id`'s pending progress line on stderr is `text`.
fn pendingToolProgressShows(ctx: *AskContext, call_id: []const u8, text: []const u8) bool {
    ctx.pending_tool_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.pending_tool_progress_mutex.unlock(io_mod.getIo());
    const pending = findPendingToolProgressLocked(ctx, call_id) orelse return false;
    const shown = pending.text orelse return false;
    return pending.visible and std.mem.eql(u8, shown, text);
}

fn onWebFetchProgress(raw_ctx: *anyopaque, call_id: []const u8, progress: types.WebFetchProgress) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (isCodeTextCall(ctx, null, call_id)) return;
    if (ctx.output_mode.isTerminal()) return;
    const alloc = std.heap.c_allocator;
    const line = try tool_presentation.formatWebFetchProgressPlain(alloc, ctx.session_host.state.locale, progress);
    defer mem_utils.free(alloc, line);
    ctx.web_search_progress_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.web_search_progress_mutex.unlock(io_mod.getIo());
    try ctx.writeLine(line);
}

fn pushSystemNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.presenter) |presenter| return presenter.pushNotice(.{
        .topic = "system",
        .tone = .neutral,
        .body = .{ .literal = text },
    });
    try ctx.writeStderr(cli_messages.text(ctx.session_host.state.locale, .ask_notice));
    try ctx.writeStderr(text);
    try ctx.writeStderr("\n");
}

fn pushContextNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (!try ctx.session_host.state.session.claimContextNotice(ctx.alloc, text)) return;
    if (ctx.presenter) |presenter| {
        const body = try types.renderContextNoticeBody(ctx.alloc, text);
        defer mem_utils.free(ctx.alloc, body);
        return presenter.pushNotice(.{
            .topic = "context",
            .tone = .warning,
            .body = .{ .literal = body },
            .visibility = .full_only,
        });
    }
    try pushSystemNotice(raw_ctx, text);
}

fn pushSkillDiscoveryNotice(raw_ctx: *anyopaque, notice: skill_contract.DiscoveryNotice) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (!try ctx.session_host.state.session.claimContextNotice(ctx.alloc, notice.canonical_text)) return;
    const selected = ctx.session_host.state.locale;
    const display = if (selected == .en) notice.canonical_text else try skill_presentation.renderDiscoveryNotice(ctx.alloc, selected, notice, .{
        .session_id = if (ctx.session_host.state.writable) |writable| writable.active_id else null,
        .turn_id = ctx.session_host.state.active_turn_id,
    });
    defer if (selected != .en) mem_utils.free(ctx.alloc, display);
    if (ctx.presenter) |presenter| {
        return presenter.pushNotice(.{ .topic = "context", .tone = .warning, .body = .{ .literal = display }, .visibility = .full_only });
    }
    try pushSystemNotice(raw_ctx, display);
}

fn pushRouteRecoveryStatus(raw_ctx: *anyopaque, status: types.RouteRecoveryStatus) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.last_recovery_status = status;
    const terminal = status.kind == .terminal_provider_error;
    const json_progress = switch (status.kind) {
        .auto_retry,
        .auto_recovered,
        .manual_retry_without_fast,
        .manual_recovered_without_fast,
        .terminal_provider_error,
        => true,
        .unsafe_assistant_output,
        .unsafe_tool_start,
        .content_filter,
        => false,
    };
    if ((ctx.output_mode == .json and !json_progress) or
        (ctx.output_mode == .quiet and !terminal)) return;
    var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    try pushSystemNotice(raw_ctx, status.displayLabel(&label_buf, ctx.session_host.state.locale));
    if (terminal and ctx.session_host.state.writable == null) {
        try pushSystemNotice(
            raw_ctx,
            cli_messages.text(ctx.session_host.state.locale, .ask_recovery_unsaved),
        );
    }
}

fn pushDiffBlock(raw_ctx: *anyopaque, payload: agent_runtime.DiffEntryPayload) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (codeTextEnabled(ctx)) {
        for (ctx.code_text_blocks.items) |block| {
            if (!block.finished) {
                diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
                return;
            }
        }
    }
    if (ctx.presenter) |presenter| return presenter.pushDiffBlock(payload);
    defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    try ctx.writeStderr(payload.preview);
}

fn pushCommandOutputComplete(raw_ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (lifecycle_id) |id| if (isCodeTextCall(ctx, id.turn_id, id.call_id)) return;
    if (ctx.output_mode.isTerminal()) return;
    ctx.command_output_rows = 0;
    if (!ctx.command_output_line_open) return;
    try ctx.writeStderr("\n");
    ctx.command_output_line_open = false;
}

fn renderAskAuthFailure(alloc: Allocator, failure: auth_runtime.FailureSnapshot, locale: i18n.Locale) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    const source = switch (failure.source) {
        .host_managed => cli_messages.text(locale, .ask_auth_host_source),
        .configured => cli_messages.text(locale, .ask_auth_configured_source),
    };
    switch (failure.reason) {
        .credential_refresh_failed => try cli_messages.format(&out.writer, locale, .ask_auth_refresh_failed, .{source}),
        .http_unauthorized => try cli_messages.format(&out.writer, locale, .ask_auth_failed, .{source}),
    }
    if (failure.http_status) |status| try out.writer.print("  HTTP {d}", .{@intFromEnum(status)});
    return out.toOwnedSlice();
}

fn pushHttpError(raw_ctx: *anyopaque, _: Allocator, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource, request_path: ?[]const u8) !?@import("../i18n/localized_text.zig").LocalizedText {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    ctx.failed = true;
    const auth_failure = auth_runtime.FailureSnapshot.fromHttp(status, credential_source);
    ctx.auth_failure = auth_failure;
    const message = if (auth_failure) |failure|
        try renderAskAuthFailure(ctx.alloc, failure, ctx.session_host.state.locale)
    else blk: {
        const text = try gateway_error_format.httpErrorTextWithPath(ctx.alloc, status, detail, request_path);
        defer text.deinit(ctx.alloc);
        break :blk try text.render(ctx.alloc, ctx.session_host.state.locale);
    };
    defer mem_utils.free(ctx.alloc, message);
    try ctx.writeStderr("reirin ask: ");
    try ctx.writeStderr(message);
    try ctx.writeStderr("\n");
    if (ctx.output_mode.capturesJson()) {
        // JSON is a protocol surface: human message fields retain English bytes.
        const json_message = if (ctx.session_host.state.locale != .en)
            if (auth_failure) |failure|
                try failure.renderText(ctx.alloc)
            else blk: {
                const text = try gateway_error_format.httpErrorTextWithPath(ctx.alloc, status, detail, request_path);
                defer text.deinit(ctx.alloc);
                break :blk try text.render(ctx.alloc, .en);
            }
        else
            null;
        defer if (json_message) |text| mem_utils.free(ctx.alloc, text);
        try ctx.assistant_output.appendSlice(ctx.alloc, json_message orelse message);
        try ctx.assistant_output.append(ctx.alloc, '\n');
    }
    return null;
}

fn formatToolExecutionError(_: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    return tool_result_errors.formatToolExecutionErrorJson(arena, tool_name, err);
}

fn onCommandOutputChunk(raw_ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId, _: command_output_content.Stream, chunk: []const u8) !void {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (lifecycle_id) |id| if (isCodeTextCall(ctx, id.turn_id, id.call_id)) return;
    if (ctx.output_mode.isTerminal()) return;
    if (!ctx.stderr_rows_decorated) {
        try ctx.writeStderr(chunk);
        if (chunk.len > 0) ctx.command_output_line_open = chunk[chunk.len - 1] != '\n';
        return;
    }
    var rest = chunk;
    while (rest.len > 0) {
        if (!ctx.command_output_line_open) {
            try ctx.writeStderr(if (ctx.command_output_rows == 0) stderr_output_rail else stderr_output_indent);
            ctx.command_output_rows += 1;
            ctx.command_output_line_open = true;
        }
        const end = if (std.mem.findScalar(u8, rest, '\n')) |newline| newline + 1 else rest.len;
        try ctx.writeStderr(rest[0..end]);
        if (rest[end - 1] == '\n') ctx.command_output_line_open = false;
        rest = rest[end..];
    }
}

/// The TUI's tool-row marker and command-preview rail (`tool_group_projection`).
const stderr_tool_marker = "▸ ";
const stderr_output_rail = "  ⎿ ";
const stderr_output_indent = "    ";

fn onMcpProgress(raw_ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
    pushToolLifecycle(raw_ctx, .{ .progress = .{
        .id = lifecycle_id,
        .text = text,
    } }) catch |err| {
        telemetry.log(.err, "mcp", .{ .turn_id = lifecycle_id.turn_id }, "failed to publish ask MCP progress err={s}", .{@errorName(err)});
    };
}

fn activateAskMcp(ctx: *AskContext) anyerror!*mcp_runtime.McpRuntime {
    const runtime = ctx.session_host.state.mcp orelse return error.McpRuntimeUnavailable;
    try runtime.connectDeferredForAsk(ctx.toolRegistry(), ctx.cancelFlag(), .{ .turn_id = ctx.session_host.state.active_turn_id });
    return runtime;
}

fn mcpHasTool(raw_ctx: *anyopaque, name: []const u8, access: tool_mcp_runtime.Access) bool {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const mcp = ctx.session_host.state.mcp orelse return false;
    mcp.connectDeferredToolForAsk(ctx.toolRegistry(), name, access, ctx.cancelFlag(), .{ .turn_id = ctx.session_host.state.active_turn_id }) catch |err| {
        telemetry.log(.warn, "mcp", .{ .turn_id = ctx.session_host.state.active_turn_id }, "ask deferred tool connection failed err={s}", .{@errorName(err)});
        return false;
    };
    return mcp.hasToolWithAccess(name, access);
}

fn mcpValidateTool(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, arguments_json: []const u8, access: tool_mcp_runtime.Access) anyerror!tool_mcp_runtime.ValidationResult {
    const self: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const runtime = self.session_host.state.mcp orelse return .not_available;
    try runtime.connectDeferredToolForAsk(self.toolRegistry(), name, access, self.cancelFlag(), .{ .turn_id = self.session_host.state.active_turn_id });
    return runtime.validateToolArgumentsByNameWithAccess(arena, name, arguments_json, access);
}

fn mcpCallTool(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, arguments_json: []const u8, max_tool_result_bytes: usize, options: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const mcp = ctx.session_host.state.mcp orelse return null;
    try mcp.connectDeferredToolForAsk(ctx.toolRegistry(), name, options.access, options.cancel_flag orelse ctx.cancelFlag(), options.telemetry_ctx);
    return mcp.callToolByNameWithOptions(
        arena,
        name,
        arguments_json,
        max_tool_result_bytes,
        options,
    );
}

fn mcpSearchTools(raw_ctx: *anyopaque, arena: Allocator, request: tool_mcp_runtime.SearchRequest, permission_rules: types.PermissionRuleSet, limits: config_runtime.context_limits.Values, access: tool_mcp_runtime.Access, cancel_flag: ?*std.atomic.Value(bool), telemetry_ctx: telemetry.Context) anyerror!tool_mcp_runtime.SearchResult {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const mcp = ctx.session_host.state.mcp orelse return error.McpRuntimeUnavailable;
    if (request.server) |server_name| {
        mcp.connectDeferredServerForAsk(ctx.toolRegistry(), server_name, access, .tools, cancel_flag orelse ctx.cancelFlag(), telemetry_ctx) catch |err| switch (err) {
            error.McpAuthenticationRequired => {}, // Search renders the observed challenge with named login guidance.
            else => return err,
        };
    } else {
        try mcp.connectDeferredForAsk(ctx.toolRegistry(), cancel_flag orelse ctx.cancelFlag(), telemetry_ctx);
    }
    return mcp.searchToolsPrepared(arena, request, permission_rules, limits, access, cancel_flag, telemetry_ctx);
}

fn mcpSnapshotTool(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding, permission_rules: types.PermissionRuleSet, limits: config_runtime.context_limits.Values, access: tool_mcp_runtime.Access) anyerror!tool_mcp_runtime.DefinitionSnapshot {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const runtime = ctx.session_host.state.mcp orelse return .unavailable;
    return runtime.snapshotToolDefinition(arena, name, known, permission_rules, limits, access);
}

fn mcpToolSchemaJson(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, permission_rules: types.PermissionRuleSet, limits: config_runtime.context_limits.Values, access: tool_mcp_runtime.Access, cancel_flag: ?*std.atomic.Value(bool), telemetry_ctx: telemetry.Context) anyerror!?tool_mcp_runtime.ToolSchemaResult {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const runtime = ctx.session_host.state.mcp orelse return null;
    try runtime.connectDeferredToolForAsk(ctx.toolRegistry(), name, access, cancel_flag orelse ctx.cancelFlag(), telemetry_ctx);
    return runtime.toolSchemaJsonByNameWithAccess(arena, name, permission_rules, limits, access, cancel_flag, telemetry_ctx);
}

fn mcpCallFeature(
    raw_ctx: *anyopaque,
    arena: Allocator,
    request: tool_mcp_runtime.FeatureRequest,
    options: tool_mcp_runtime.FeatureCallOptions,
) anyerror!tool_mcp_runtime.FeatureResult {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const mcp = ctx.session_host.state.mcp orelse return error.McpRuntimeUnavailable;
    if (!options.access.allowsFeatureServer(mcp.generation, request.server_name)) return error.McpServerNotFound;
    try mcp.connectDeferredServerForAsk(ctx.toolRegistry(), request.server_name, options.access, .features, options.cancel_flag orelse ctx.cancelFlag(), options.telemetry_ctx);
    return mcp.callFeatureForModel(arena, request, options);
}

fn respondToAskMcpInput(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    required: tool_mcp_runtime.InputRequired,
) anyerror![]const u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (!ctx.session_host.state.mcp_elicitation_capabilities.any()) return error.McpInputRequired;
    return mcp_elicitation_interaction.respondLocalized(alloc, ctx.session_host.state.locale, origin, required, .{
        .questioner = .{ .context = raw_ctx, .ask_fn = askTerminalMcpQuestion },
        .browser = .{ .context = raw_ctx, .open_fn = openAskMcpUrl },
        .capabilities = ctx.session_host.state.mcp_elicitation_capabilities,
    });
}

fn askTerminalMcpQuestion(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
) anyerror!?[][]u8 {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    if (!ctx.session_host.state.mcp_elicitation_capabilities.any()) return null;
    const answers = try alloc.alloc([]u8, entries.len);
    var answered: usize = 0;
    errdefer {
        for (answers[0..answered]) |answer| mem_utils.free(alloc, answer);
        mem_utils.free(alloc, answers);
    }
    if (ctx.presenter) |presenter| try presenter.beginInlinePrompt();
    defer if (ctx.presenter) |presenter| presenter.endInlinePrompt() catch {};
    for (entries) |entry| {
        try writeAskInlinePrompt(ctx, "\n");
        try writeAskInlinePrompt(ctx, entry.question);
        try writeAskInlinePrompt(ctx, "\n");
        for (entry.options, 0..) |option, index| {
            var number_buffer: [32]u8 = undefined;
            const prefix = try std.fmt.bufPrint(&number_buffer, "  {d}. ", .{index + 1});
            try writeAskInlinePrompt(ctx, prefix);
            try writeAskInlinePrompt(ctx, option.label);
            if (option.description) |description| {
                try writeAskInlinePrompt(ctx, " — ");
                try writeAskInlinePrompt(ctx, description);
            }
            try writeAskInlinePrompt(ctx, "\n");
        }
        if (entry.options.len > 0) {
            try writeAskInlinePrompt(ctx, cli_messages.text(ctx.session_host.state.locale, .ask_choose_value));
        } else {
            try writeAskInlinePrompt(ctx, cli_messages.text(ctx.session_host.state.locale, .ask_enter_value));
        }
        ctx.dispatchAttentionRequired(.question);
        const line = try readAskTerminalLine(
            ctx,
            alloc,
            deadline_ms,
            lifecycle_cancel_flag,
        ) orelse {
            if (io_mod.awakeMillis() >= deadline_ms) return error.McpInputTimedOut;
            return null;
        };
        defer mem_utils.free(alloc, line);
        // The terminal echoed the answer and its newline next to the prompt.
        if (ctx.presenter) |presenter| {
            try presenter.noteInlineOutput(line);
            try presenter.noteInlineOutput("\n");
        }
        answers[answered] = try mapTerminalAnswer(alloc, entry.options, line);
        answered += 1;
    }
    return answers;
}

/// Writes prompt text that shares the terminal with the live ask frame. The
/// presenter records the bytes so its next frame repaints the cells the
/// prompt used instead of diffing against a screen that never showed them.
fn writeAskInlinePrompt(ctx: *AskContext, text: []const u8) !void {
    try ctx.writeStderr(text);
    if (ctx.presenter) |presenter| try presenter.noteInlineOutput(text);
}

fn mapTerminalAnswer(
    alloc: Allocator,
    options: []const types.QuestionOption,
    line: []const u8,
) ![]u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    const ordinal = std.fmt.parseInt(usize, trimmed, 10) catch 0;
    if (ordinal > 0 and ordinal <= options.len) return mem_utils.dupe(alloc, options[ordinal - 1].label);
    for (options) |option| {
        if (std.mem.eql(u8, trimmed, option.label)) return mem_utils.dupe(alloc, option.label);
    }
    return mem_utils.dupe(alloc, trimmed);
}

fn openAskMcpUrl(_: ?*anyopaque, alloc: Allocator, url: []const u8) anyerror!bool {
    return url_opener.native_opener.open(alloc, url);
}

const AskReadEvent = union(enum) {
    line: anyerror![]u8,
    deadline: anyerror!void,
    cancelled: anyerror!void,
};

fn readAskTerminalLine(
    ctx: *AskContext,
    alloc: Allocator,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
) !?[]u8 {
    const Cleanup = struct {
        fn drain(result_alloc: Allocator, select: *std.Io.Select(AskReadEvent)) void {
            while (select.cancel()) |item| switch (item) {
                .line => |line_result| {
                    const line = line_result catch continue;
                    mem_utils.free(result_alloc, line);
                },
                .deadline, .cancelled => {},
            };
        }
    };

    var select_buffer: [3]AskReadEvent = undefined;
    var select: std.Io.Select(AskReadEvent) = .init(io_mod.getIo(), &select_buffer);
    try select.concurrent(.line, readOwnedStdinLine, .{alloc});
    select.concurrent(.deadline, waitForAskDeadline, .{deadline_ms}) catch |err| {
        Cleanup.drain(alloc, &select);
        return err;
    };
    select.concurrent(.cancelled, waitForAskCancellation, .{ ctx, lifecycle_cancel_flag }) catch |err| {
        Cleanup.drain(alloc, &select);
        return err;
    };
    const event = select.await() catch |err| {
        Cleanup.drain(alloc, &select);
        return err;
    };
    return switch (event) {
        .line => |line_result| result: {
            const line = line_result catch {
                Cleanup.drain(alloc, &select);
                break :result null;
            };
            Cleanup.drain(alloc, &select);
            break :result line;
        },
        .deadline, .cancelled => result: {
            Cleanup.drain(alloc, &select);
            break :result null;
        },
    };
}

fn readOwnedStdinLine(alloc: Allocator) anyerror![]u8 {
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = std.Io.File.stdin().reader(io_mod.getIo(), &read_buffer);
    const line = try reader.interface.takeDelimiter('\n') orelse return error.EndOfStream;
    return mem_utils.dupe(alloc, line);
}

fn waitForAskDeadline(deadline_ms: i64) anyerror!void {
    while (io_mod.awakeMillis() < deadline_ms) {
        const remaining = deadline_ms - io_mod.awakeMillis();
        const delay_ms: i64 = @min(remaining, 20);
        try io_mod.getIo().sleep(.fromMilliseconds(@intCast(@max(delay_ms, 1))), .awake);
    }
}

fn waitForAskCancellation(
    ctx: *AskContext,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
) anyerror!void {
    while (!ctx.cancelFlag().load(.acquire) and
        (lifecycle_cancel_flag == null or !lifecycle_cancel_flag.?.load(.acquire)))
    {
        try io_mod.getIo().sleep(.fromMilliseconds(10), .awake);
    }
}

fn resolveAskSubagentAuthority(
    raw: ?*anyopaque,
    alloc: Allocator,
    root_id: []const u8,
) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
    const ctx: *AskContext = @ptrCast(@alignCast(raw.?));
    const writable = if (ctx.session_host.state.writable) |*value| value else return error.HostAuthorityUnavailable;
    if (!std.mem.eql(u8, writable.active_id, root_id)) {
        return error.HostAuthorityUnavailable;
    }
    if (ctx.session_host.state.mcp != null) {
        _ = activateAskMcp(ctx) catch return error.HostAuthorityUnavailable;
    }
    const integrations = if (ctx.session_host.state.mcp) |mcp|
        mcp.snapshotToolNames(alloc, ctx.session_host.state.permission_rules)
    else
        alloc.alloc([]u8, 0);
    const owned_integrations = integrations catch return error.OutOfMemory;
    defer {
        for (owned_integrations) |name| mem_utils.free(alloc, name);
        mem_utils.free(alloc, owned_integrations);
    }
    var mcp_view = if (ctx.session_host.state.mcp) |mcp|
        try mcp.snapshotAccessView(
            alloc,
            root_id,
            root_id,
            ctx.session_host.state.permission_rules,
            ctx.session_host.state.cfg.mode_registry.toolAllowed(ctx.session_host.state.tool_set, ctx.session_host.state.mode_id, "mcp_features") and
                !permissions.rulesDenyAllTargetsForTool(ctx.session_host.state.permission_rules, "mcp_features"),
        )
    else
        null;
    defer if (mcp_view) |*view| view.deinit(alloc);
    var permission_state = ctx.session_host.state.session.snapshotPermissionState(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.HostAuthorityUnavailable,
    };
    defer permission_state.deinit(alloc);
    return subagent_tool_host.captureHostAuthorityWithMcpView(
        alloc,
        .{
            .tool_set = ctx.session_host.state.tool_set,
            .mode = .{
                .active = .{
                    .registry = ctx.session_host.state.cfg.mode_registry,
                    .id = ctx.session_host.state.mode_id,
                },
            },
        },
        owned_integrations,
        ctx.session_host.state.permission_rules,
        &.{},
        permission_state,
        if (mcp_view) |*view| view else null,
    );
}

fn parseOptionsWithStdin(alloc: Allocator, args: []const [:0]const u8, stdin: StdinSource) !AskOptions {
    var opts: AskOptions = .{ .prompt = &.{} };
    errdefer opts.deinit(alloc);

    var prompt_parts: std.ArrayList([]const u8) = .empty;
    defer prompt_parts.deinit(alloc);

    var options_ended = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (options_ended) {
            try prompt_parts.append(alloc, arg);
        } else if (std.mem.eql(u8, arg, "--")) {
            options_ended = true;
        } else if (std.mem.eql(u8, arg, "--auto")) {
            if (opts.permission_override != null) return error.InvalidAskArgs;
            opts.permission_override = .auto;
        } else if (std.mem.eql(u8, arg, "--full-access")) {
            if (opts.permission_override != null) return error.InvalidAskArgs;
            opts.permission_override = .full_access;
        } else if (std.mem.eql(u8, arg, "--model")) {
            i += 1;
            if (i >= args.len) return error.InvalidAskArgs;
            const model = std.mem.trim(u8, args[i], " \t\r\n");
            if (model.len == 0) return error.InvalidAskArgs;
            const owned_model = try mem_utils.dupe(alloc, model);
            if (opts.model_override) |old| mem_utils.free(alloc, old);
            opts.model_override = owned_model;
        } else if (std.mem.eql(u8, arg, "--effort")) {
            i += 1;
            if (i >= args.len) return error.InvalidAskArgs;
            opts.effort_override = types.ReasoningEffort.parse(args[i]) orelse
                return error.InvalidAskArgs;
        } else if (std.mem.eql(u8, arg, "--reply-style")) {
            i += 1;
            if (i >= args.len) return error.InvalidOutputStyleValue;
            opts.output_style_override = output_style.Style.parse(args[i]) orelse
                return error.InvalidOutputStyleValue;
        } else if (std.mem.startsWith(u8, arg, "--reply-style=")) {
            opts.output_style_override = output_style.Style.parse(arg["--reply-style=".len..]) orelse return error.InvalidOutputStyleValue;
        } else if (std.mem.eql(u8, arg, "--language")) {
            i += 1;
            if (i >= args.len) return error.InvalidLanguageValue;
            opts.language_override = i18n.Language.parse(args[i]) orelse
                return error.InvalidLanguageValue;
        } else if (std.mem.startsWith(u8, arg, "--language=")) {
            opts.language_override = i18n.Language.parse(arg["--language=".len..]) orelse
                return error.InvalidLanguageValue;
        } else if (std.mem.eql(u8, arg, "--fast") or std.mem.eql(u8, arg, "--no-fast")) {
            const enabled = std.mem.eql(u8, arg, "--fast");
            if (opts.fast_override != null and opts.fast_override.? != enabled)
                return error.InvalidAskArgs;
            opts.fast_override = enabled;
        } else if (std.mem.eql(u8, arg, "--resume") or std.mem.eql(u8, arg, "--resume-id")) {
            if (opts.resume_target != null) return error.InvalidAskArgs;
            const exact_id = std.mem.eql(u8, arg, "--resume-id");
            i += 1;
            if (i >= args.len) return error.InvalidAskArgs;
            const target = std.mem.trim(u8, args[i], " \t\r\n");
            if (target.len == 0) return error.InvalidAskArgs;
            opts.resume_target = if (!exact_id and std.mem.eql(u8, target, "last"))
                .last
            else
                .{ .id = target };
        } else if (std.mem.eql(u8, arg, "--image")) {
            i += 1;
            if (i >= args.len) return error.MissingPrompt;
            try opts.image_paths.append(alloc, try mem_utils.dupe(alloc, args[i]));
        } else if (std.mem.eql(u8, arg, "--system")) {
            i += 1;
            if (i >= args.len) return error.MissingPrompt;
            if (opts.system_prompt_override) |old| mem_utils.free(alloc, old);
            opts.system_prompt_override = try mem_utils.dupe(alloc, args[i]);
        } else if (std.mem.eql(u8, arg, "--json")) {
            opts.json_output = true;
        } else if (std.mem.eql(u8, arg, "--prompt-permissions")) {
            opts.prompt_permissions = true;
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            i += 1;
            if (i >= args.len) return error.MissingPrompt;
            opts.timeout_ms = parseTimeoutMs(args[i]);
        } else if (std.mem.eql(u8, arg, "--deadline")) {
            i += 1;
            if (i >= args.len) return error.MissingPrompt;
            opts.deadline_ms = parseTimeoutMs(args[i]);
        } else if (std.mem.eql(u8, arg, "--closeout-audit")) {
            opts.closeout_audit = true;
        } else if (std.mem.eql(u8, arg, "--quiet")) {
            opts.quiet = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            opts.verbose = true;
        } else if (std.mem.eql(u8, arg, "--no-save")) {
            opts.no_save = true;
        } else if (std.mem.eql(u8, arg, "--no-color")) {
            opts.no_color = true;
        } else if (std.mem.eql(u8, arg, "--continue-recovery")) {
            if (opts.continue_recovery) return error.InvalidAskArgs;
            opts.continue_recovery = true;
        } else if (arg.len > 1 and arg[0] == '-') {
            return error.InvalidAskArgs;
        } else {
            try prompt_parts.append(alloc, arg);
        }
    }

    if (opts.continue_recovery) {
        if (opts.resume_target == null or opts.no_save or
            prompt_parts.items.len != 0 or opts.image_paths.items.len != 0)
        {
            return error.InvalidAskArgs;
        }
        opts.prompt = try mem_utils.dupe(alloc, "");
    } else if (prompt_parts.items.len > 0) {
        opts.prompt = try joinPromptSlices(alloc, prompt_parts.items);
    } else {
        opts.prompt = try readPromptFromStdinSourceWithLimit(alloc, stdin, stdin_prompt_resource_byte_limit);
    }
    if (!text_utils.isModelSafeText(opts.prompt)) return error.InvalidPromptText;
    if (opts.no_save and opts.resume_target != null) return error.NoSaveResumeConflict;

    return opts;
}

fn emitHeadlessYoloWarning(alloc: Allocator, locale: i18n.Locale, options: RunOptions) !void {
    const color_enabled = options.color_enabled and shared_theme.colorEnabled() and options.deps.stderr_is_tty(options.deps.stderr_ctx);
    if (color_enabled) try options.deps.write_stderr(options.deps.stderr_ctx, "\x1b[38;5;252m");
    try options.deps.write_stderr(options.deps.stderr_ctx, permissions.yoloWarningText(locale));
    try options.deps.write_stderr(options.deps.stderr_ctx, if (color_enabled) "\x1b[0m\n" else "\n");

    switch (options.deps.persist_yolo_acknowledgment(alloc)) {
        .outcome => {},
        .failure => |err| {
            var message: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinitWriter(&message);
            try cli_messages.format(
                &message.writer,
                locale,
                .ask_acknowledgment_save,
                .{@errorName(err)},
            );
            try options.deps.write_stderr(options.deps.stderr_ctx, message.written());
        },
    }
}

fn persistYoloAcknowledgmentDefault(alloc: Allocator) config_runtime.CommitAttempt {
    return config_runtime.attemptUserPreferences(
        alloc,
        .{ .yolo_acknowledged = true },
    );
}

fn hasJsonFlag(args: []const [:0]const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--")) return false;
        if (std.mem.eql(u8, arg, "--json")) return true;
    }
    return false;
}

fn parseTimeoutMs(raw: []const u8) ?usize {
    const seconds = std.fmt.parseInt(usize, raw, 10) catch return null;
    return std.math.mul(usize, seconds, std.time.ms_per_s) catch null;
}

fn joinPromptSlices(alloc: Allocator, args: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    for (args, 0..) |arg, idx| {
        if (idx > 0) try out.writer.writeByte(' ');
        try out.writer.writeAll(arg);
    }
    return try out.toOwnedSlice();
}

fn readPromptFromStdinSourceWithLimit(
    alloc: Allocator,
    stdin: StdinSource,
    resource_byte_limit: usize,
) ![]u8 {
    const input = switch (stdin) {
        .real => blk: {
            if (try std.Io.File.stdin().isTty(io_mod.getIo())) return error.MissingPrompt;
            break :blk try readPromptFromStdin(alloc, resource_byte_limit);
        },
        .tty => return error.MissingPrompt,
        .bytes => |bytes| blk: {
            if (bytes.len > resource_byte_limit) return error.PromptResourceLimitExceeded;
            break :blk try mem_utils.dupe(alloc, bytes);
        },
        .read_error => return error.PromptInputReadFailed,
    };
    errdefer mem_utils.free(alloc, input);

    const trimmed = std.mem.trim(u8, input, " \t\r\n");
    if (trimmed.len == 0) return error.MissingPrompt;
    if (trimmed.len == input.len) return input;

    const owned = try mem_utils.dupe(alloc, trimmed);
    mem_utils.free(alloc, input);
    return owned;
}

fn readPromptFromStdin(alloc: Allocator, resource_byte_limit: usize) ![]u8 {
    const zio = io_mod.getIo();
    var read_buf: [8192]u8 = undefined;
    var r = std.Io.File.stdin().reader(zio, &read_buf);
    return readPromptFromReader(alloc, &r.interface, resource_byte_limit);
}

fn readPromptFromReader(
    alloc: Allocator,
    reader: *std.Io.Reader,
    resource_byte_limit: usize,
) ![]u8 {
    const detection_limit = std.math.add(usize, resource_byte_limit, 1) catch
        return error.PromptResourceLimitExceeded;
    const input = reader.allocRemaining(alloc, .limited(detection_limit)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.PromptResourceLimitExceeded,
        else => return error.PromptInputReadFailed,
    };
    if (input.len > resource_byte_limit) {
        mem_utils.free(alloc, input);
        return error.PromptResourceLimitExceeded;
    }
    return input;
}

fn renderFinalJsonResult(alloc: Allocator, result: PromptRunResult) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);

    try out.writer.writeAll("{\"output\":");
    try std.json.Stringify.value(result.assistant_output, .{}, &out.writer);
    try out.writer.writeAll(",\"final_output\":");
    try std.json.Stringify.value(result.final_output, .{}, &out.writer);
    try out.writer.print(",\"exit_code\":{d}", .{result.exit_code});
    if (result.interrupted) try out.writer.writeAll(",\"status\":\"interrupted\"");
    try out.writer.writeAll(",\"model\":");
    try std.json.Stringify.value(result.model, .{}, &out.writer);
    try out.writer.writeAll(",\"resolved_provider\":");
    if (result.resolved_provider.len > 0) {
        try std.json.Stringify.value(result.resolved_provider, .{}, &out.writer);
    } else {
        try out.writer.writeAll("null");
    }
    try out.writer.writeAll(",\"session_id\":");
    try std.json.Stringify.value(result.session_id, .{}, &out.writer);
    try out.writer.print(",\"steps\":{d}", .{result.step_count});
    try out.writer.writeAll(",\"evidence_card\":");
    if (result.evidence_card) |card| {
        try turn_evidence.writeJson(card, &out.writer);
    } else {
        try out.writer.writeAll("null");
    }
    try out.writer.writeAll(",\"tool_calls\":[");
    for (result.tool_calls, 0..) |tc, i| {
        if (i > 0) try out.writer.writeAll(",");
        try out.writer.writeAll("{\"name\":");
        try std.json.Stringify.value(tc.name, .{}, &out.writer);
        try out.writer.writeAll(",\"status\":");
        try std.json.Stringify.value(tc.status, .{}, &out.writer);
        if (tc.action) |action| {
            try out.writer.writeAll(",\"action\":");
            try std.json.Stringify.value(@tagName(action), .{}, &out.writer);
        }
        if (tc.error_category) |category| {
            try out.writer.writeAll(",\"error\":{\"category\":");
            try std.json.Stringify.value(@tagName(category), .{}, &out.writer);
            try out.writer.writeAll(",\"code\":");
            try std.json.Stringify.value(
                tc.error_code orelse "tool_failed",
                .{},
                &out.writer,
            );
            try out.writer.writeByte('}');
        }
        if (tc.command_result_json) |json| {
            try out.writer.writeAll(",\"command_result\":");
            try out.writer.writeAll(json);
        }
        if (tc.ask_question_text) |text| {
            try out.writer.writeAll(",\"question\":");
            try std.json.Stringify.value(text, .{}, &out.writer);
        }
        if (tc.web_search_completion) |completion| {
            try out.writer.print(",\"web_search\":{{\"searches\":{d},\"duration_ms\":{d}}}", .{ completion.searches, completion.duration_ms });
        }
        if (tc.web_fetch_completion) |completion| {
            try out.writer.writeAll(",\"web_fetch\":{\"url\":");
            try std.json.Stringify.value(completion.url(), .{}, &out.writer);
            try out.writer.print(",\"bytes\":{d},\"status\":{d},\"duration_ms\":{d},\"cache_hit\":{s},\"artifact\":\"{s}\"}}", .{
                completion.bytes,
                completion.status,
                completion.duration_ms,
                if (completion.cache_hit) "true" else "false",
                @tagName(completion.artifact_state),
            });
        }
        try out.writer.writeAll("}");
    }
    try out.writer.writeAll("],\"usage\":");
    try std.json.Stringify.value(.{
        .input_tokens = result.usage.input_tokens,
        .output_tokens = result.usage.output_tokens,
        .cache_read_tokens = result.usage.cache_read_tokens,
        .cache_write_tokens = result.usage.cache_write_tokens,
    }, .{}, &out.writer);
    if (result.error_code) |error_code| {
        try out.writer.writeAll(",\"error\":");
        try std.json.Stringify.value(error_code, .{}, &out.writer);
    }
    if (result.auth_failure) |failure| {
        try out.writer.writeAll(",\"auth_failure\":");
        try failure.writeJson(&out.writer);
    }
    if (result.recovery) |recovery| {
        var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
        try out.writer.writeAll(",\"recovery\":{\"state\":");
        try std.json.Stringify.value(
            if (recovery.kind == .terminal_provider_error)
                // A genuine lifecycle pause (action == .paused) is resumable; a
                // terminal stop (no action) is not. JSON consumers need the
                // distinction.
                if (recovery.action == .paused) "paused" else "failed"
            else if (recovery.isRecovered()) "recovered" else "active",
            .{},
            &out.writer,
        );
        try out.writer.writeAll(",\"kind\":");
        try std.json.Stringify.value(@tagName(recovery.kind), .{}, &out.writer);
        if (recovery.cause) |cause| {
            try out.writer.writeAll(",\"cause\":");
            try std.json.Stringify.value(@tagName(cause), .{}, &out.writer);
        }
        if (recovery.action) |action| {
            try out.writer.writeAll(",\"action\":");
            try std.json.Stringify.value(@tagName(action), .{}, &out.writer);
        }
        if (recovery.required_action != .none) {
            try out.writer.writeAll(",\"required_action\":");
            try std.json.Stringify.value(@tagName(recovery.required_action), .{}, &out.writer);
        }
        try out.writer.print(",\"attempt\":{d},\"attempt_limit\":{d},\"delay_seconds\":{d},\"durable\":{s},\"message\":", .{
            recovery.reportedAttempt(),
            recovery.attempt_limit,
            recovery.delay_seconds,
            if (result.recovery_durable) "true" else "false",
        });
        try std.json.Stringify.value(recovery.label(&label_buf), .{}, &out.writer);
        try out.writer.writeAll("}");
    }
    try out.writer.writeAll("}\n");
    return try out.toOwnedSlice();
}

test "reirin ask JSON includes null evidence on ordinary results" {
    const alloc = std.testing.allocator;
    const results = [_]PromptRunResult{
        .{ .exit_code = 0, .assistant_output = &.{} },
        .{ .exit_code = 1, .assistant_output = &.{}, .error_code = "MissingPrompt" },
    };
    for (results) |result| {
        const rendered = try renderFinalJsonResult(alloc, result);
        defer alloc.free(rendered);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
        defer parsed.deinit();
        const card = parsed.value.object.get("evidence_card") orelse return error.TestExpectedEvidenceCard;
        try std.testing.expect(card == .null);
    }
}

test "reirin ask JSON retains a present evidence card" {
    const alloc = std.testing.allocator;
    const rendered = try renderFinalJsonResult(alloc, .{
        .exit_code = 0,
        .assistant_output = &.{},
        .evidence_card = .{
            .commands = &.{.{ .command = "printf verified", .exit = .{ .code = 0 }, .after_last_edit = true }},
        },
    });
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    const card = parsed.value.object.get("evidence_card") orelse return error.TestExpectedEvidenceCard;
    const command = card.object.get("commands").?.array.items[0].object;
    try std.testing.expectEqualStrings("printf verified", command.get("command").?.string);
    try std.testing.expectEqualStrings("code", command.get("exit").?.object.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 0), command.get("exit").?.object.get("code").?.integer);
    try std.testing.expect(command.get("after_last_edit").?.bool);
}

fn renderErrorJsonResult(alloc: Allocator, err_name: []const u8) ![]u8 {
    return renderFinalJsonResult(alloc, .{
        .exit_code = 1,
        .assistant_output = &.{},
        .error_code = err_name,
    });
}

/// Light and dark settings pin the builtin variant immediately; a named theme
/// records its source for presentation to resolve after terminal detection.
/// Sixteen-color terminals select the ANSI16 palettes first.
fn applyAskThemeChoice(settings_theme: ?[]const u8) void {
    const term = io_mod.getenv("TERM");
    const truecolor = ui_render.truecolorSupportedForValues(io_mod.getenv("COLORTERM"), io_mod.getenv("TERM_PROGRAM"), term);
    ui_render.applyColorCapability(motion.ColorCapability.detect(
        io_mod.getenv("NO_COLOR") != null,
        term,
        truecolor,
    ));
    const choice = if (settings_theme) |value| shared_theme.classifyValue(value) else null;
    if (choice) |selected| switch (selected) {
        .pin_light, .pin_dark => {
            shared_theme.setSource(null, true);
            ui_render.initTheme(selected == .pin_light, null);
        },
        .custom => |name| shared_theme.setSource(name, false),
    };
}

fn initializeSessionStoresDefault(ctx: *AskContext) !void {
    try ctx.initializeSessionStores();
}

fn testInitializeSessionStoresOneOffDenied(_: *AskContext) !void {
    return error.OneOffSessionNotResumable;
}

fn testInitializeSessionStoresBusy(_: *AskContext) !void {
    return error.SessionBusy;
}

fn discardPristineSessionDefault(
    _: ?*anyopaque,
    ctx: *AskContext,
    loaded: *session_store.LoadedWritableSession,
) session_store.PristineDiscardDisposition {
    return ctx.session_host.state.store.?.discardPristineStartedSession(ctx.alloc, loaded);
}

fn promptRealPermissionApproval(
    _: ?*anyopaque,
    stderr_ctx: ?*anyopaque,
    write_stderr: WriteFn,
    label: []const u8,
    attention_ctx: ?*anyopaque,
    notify_attention: NotifyAttentionFn,
    locale: i18n.Locale,
) !PermissionApprovalPromptResult {
    const zio = io_mod.getIo();
    const stdin_tty = std.Io.File.stdin().isTty(zio) catch false;
    if (!stdin_tty) return .unavailable;

    try write_stderr(stderr_ctx, cli_messages.text(locale, .ask_permission_action));
    try write_stderr(stderr_ctx, label);
    try write_stderr(stderr_ctx, cli_messages.text(locale, .ask_permission_approve));
    notify_attention(attention_ctx);

    var read_buf: [256]u8 = undefined;
    var reader = std.Io.File.stdin().reader(zio, &read_buf);
    const line = reader.interface.takeDelimiter('\n') catch |err| {
        telemetry.log(.err, "permissions", .{}, "ask permission answer read failed err={s}", .{@errorName(err)});
        return .deny;
    };
    const answer = std.mem.trim(u8, line orelse "", " \t\r\n");
    if (answer.len == 1 and (answer[0] == 'y' or answer[0] == 'Y')) return .approve;
    return .deny;
}

fn realStderrIsTty(_: ?*anyopaque) bool {
    return std.Io.File.stderr().isTty(io_mod.getIo()) catch false;
}

fn realStdinIsTty(_: ?*anyopaque) bool {
    return std.Io.File.stdin().isTty(io_mod.getIo()) catch false;
}

fn realStdoutIsTty(_: ?*anyopaque) bool {
    return std.Io.File.stdout().isTty(io_mod.getIo()) catch false;
}

fn writeRealStdout(_: ?*anyopaque, text: []const u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text);
}

fn writeRealStderr(_: ?*anyopaque, text: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
}

fn requestToolPermissionOutcome(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, permission_mode: PermissionMode, local_grants: []const PermissionGrant, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
    const ctx: *AskContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = cliAdmissionContext(ctx, advertised_dynamic_tool_names, null);
    return finishCliPermissionOutcome(
        ctx,
        tool_ctx,
        arena,
        call,
        permission_mode,
        try tool_admission.requestPermissionOutcome(
            tool_ctx.admissionInput(),
            arena,
            call,
            permission_mode,
            local_grants,
        ),
    );
}

const TestCapture = struct {
    bytes: std.ArrayList(u8) = .empty,

    fn deinit(self: *TestCapture, alloc: Allocator) void {
        self.bytes.deinit(alloc);
    }

    fn write(raw_ctx: ?*anyopaque, text: []const u8) !void {
        const self: *TestCapture = @ptrCast(@alignCast(raw_ctx.?));
        try self.bytes.appendSlice(std.testing.allocator, text);
    }
};

const TestPermissionPrompt = struct {
    result: PermissionApprovalPromptResult = .unavailable,
    calls: usize = 0,

    fn prompt(
        raw_ctx: ?*anyopaque,
        stderr_ctx: ?*anyopaque,
        write_stderr: WriteFn,
        label: []const u8,
        attention_ctx: ?*anyopaque,
        notify_attention: NotifyAttentionFn,
        locale: i18n.Locale,
    ) !PermissionApprovalPromptResult {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
        self.calls += 1;
        if (self.result != .unavailable) {
            try write_stderr(stderr_ctx, cli_messages.text(locale, .ask_permission_action));
            try write_stderr(stderr_ctx, label);
            try write_stderr(stderr_ctx, cli_messages.text(locale, .ask_permission_approve));
            notify_attention(attention_ctx);
        }
        return self.result;
    }
};

const TestTty = struct {
    fn yes(_: ?*anyopaque) bool {
        return true;
    }

    fn no(_: ?*anyopaque) bool {
        return false;
    }
};

const TestYoloPersistence = struct {
    var calls: usize = 0;
    var warning_capture: ?*const TestCapture = null;
    var observed_warning_before_persist: bool = false;
    var failure: ?anyerror = null;

    fn reset() void {
        calls = 0;
        warning_capture = null;
        observed_warning_before_persist = false;
        failure = null;
    }

    fn persist(_: Allocator) config_runtime.CommitAttempt {
        calls += 1;
        if (warning_capture) |capture| {
            observed_warning_before_persist =
                std.mem.find(u8, capture.bytes.items, permissions.yoloWarningText(.en)) != null;
        }
        if (failure) |err| return .{ .failure = err };
        return .{ .outcome = .unchanged };
    }
};

const TestFailingStderr = struct {
    fn write(_: ?*anyopaque, _: []const u8) !void {
        return error.TestStderrWriteFailed;
    }
};

const AskAttentionCapture = struct {
    calls: usize = 0,
    turn_id: u64 = 0,
    kind: ?hooks.AttentionKind = null,

    fn run(raw: *anyopaque, input: hooks.AttentionRequiredInput) hooks.HandlerError!void {
        const self: *AskAttentionCapture = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.turn_id = input.invocation.turn_id orelse 0;
        self.kind = input.kind;
    }
};

const test_modes = [_]mode_registry.ModeSpec{
    .{
        .id = "inspect",
        .name = "Inspect",
        .permission_mode = .ask,
    },
};

const test_mode_registry = mode_registry.Registry{
    .default_mode_id = "inspect",
    .modes = test_modes[0..],
};

fn testConfig() Config {
    return .{
        .command_usage = "ask [--auto|--full-access] [--image PATH] [--json] [--quiet] [--prompt-permissions] [--no-save] [--no-color] [--resume <last|id>|--resume-id <id>] [--] <prompt>",
        .default_agent_step_limit = 4,
        .gateway_retry_count = 1,
        .gateway_models_path = "/models",
        .provider_set = .{ .host_bundle = .{} },
        .prompt_policy = .{ .system_prompt = "system" },
        .skill_root_policy = .{ .managed_root_source = .global_reirin },
        .ignored_list_entries = &.{},
        .max_list_entries = 10,
        .max_read_file_bytes = 1024,
        .max_read_file_lines = 100,
        .max_read_file_line_len = 200,
        .max_command_output_bytes = 4096,
        .max_tool_result_bytes = 4096,
        .mode_registry = test_mode_registry,
        .load_mcp_runtime = testNoMcpRuntime,
    };
}

const TestSearchProvider = struct {
    fn preferredBackends(_: ?*anyopaque, _: web_search_runtime.Inputs) anyerror!?[]const @import("../tooling/web_search_contract.zig").SearchBackendId {
        return null;
    }

    fn execute(
        _: ?*anyopaque,
        _: Allocator,
        _: web_search_runtime.Inputs,
        _: @import("../tooling/web_search_contract.zig").ProviderRequest,
        _: ?@import("../tooling/web_search_contract.zig").ProgressFn,
        _: ?*anyopaque,
    ) anyerror!@import("../tooling/web_search_contract.zig").ProviderResponse {
        return error.TestWebSearchProvider;
    }

    fn bundle(_: *const @import("../config/configured_provider.zig").Definition) provider_set.Bundle {
        return .{};
    }
};

/// A registry-backed provider set with a search executor; the route itself
/// comes from `testSearchRoutedStartup`'s `search_model`.
fn testSearchConfig() Config {
    var cfg = testConfig();
    cfg.provider_set = .{
        .configured_fn = TestSearchProvider.bundle,
        .search_provider = .{
            .policy = .{},
            .preferred_backends_fn = TestSearchProvider.preferredBackends,
            .execute_fn = TestSearchProvider.execute,
        },
    };
    return cfg;
}

/// Startup whose profile routes `search_model` to an OpenAI Responses provider.
fn testSearchRoutedStartup(alloc: Allocator, default_agent_step_limit: usize) !startup_config.StartupState {
    var state = try testPresentKeyStartup(alloc, default_agent_step_limit);
    errdefer state.deinit(alloc);
    const configured_provider = @import("../config/configured_provider.zig");
    state.configured_providers = try configured_provider.Registry.parse_json(alloc, "{\"search\":{\"protocol\":\"openai-responses\",\"base_url\":\"https://search.invalid/v1\",\"auth\":{\"type\":\"none\"}}}");
    const ref = try configured_provider.ModelRef.parse(state.configured_providers, "search/search-model");
    state.configured_providers.search_model = try ref.dupe(alloc);
    return state;
}

fn testSearchRunDeps(stdout_capture: *TestCapture, stderr_capture: *TestCapture) RunDeps {
    var deps = testPromptRunDeps(stdout_capture, stderr_capture, testSearchRoutedStartup);
    deps.process_queued_prompt = testProcessQueuedPromptChecksExecOnlyTerminal;
    return deps;
}

fn testMissingKeyStartup(alloc: Allocator, default_agent_step_limit: usize) !startup_config.StartupState {
    var state = startup_config.StartupState{ .agent_step_limit = default_agent_step_limit };
    errdefer state.deinit(alloc);
    state.workspace_root = try mem_utils.dupe(alloc, "/tmp/reirin-test");
    state.selected_model = try mem_utils.dupe(alloc, "model");
    state.context_enabled = false;
    return state;
}

fn testPresentKeyStartup(alloc: Allocator, default_agent_step_limit: usize) !startup_config.StartupState {
    var state = startup_config.StartupState{ .agent_step_limit = default_agent_step_limit };
    errdefer state.deinit(alloc);
    state.workspace_root = try mem_utils.dupe(alloc, "/tmp/reirin-test");
    state.provider = model_provider.ProviderId.boundForTest("local");
    state.credential = .{
        .token = try mem_utils.dupe(alloc, "key"),
        .source = .configured,
    };
    state.selected_model = try mem_utils.dupe(alloc, "model");
    state.context_enabled = true;
    return state;
}

fn testMissingKeyAcknowledgedStartup(alloc: Allocator, default_agent_step_limit: usize) !startup_config.StartupState {
    var state = try testMissingKeyStartup(alloc, default_agent_step_limit);
    state.yolo_acknowledged = true;
    return state;
}

fn testMissingKeyDiagnosticStartup(alloc: Allocator, default_agent_step_limit: usize) !startup_config.StartupState {
    var state = try testMissingKeyStartup(alloc, default_agent_step_limit);
    errdefer state.deinit(alloc);
    state.config_diagnostics = try alloc.alloc(config_runtime.ConfigDiagnostic, 1);
    state.config_diagnostics[0] = .{
        .layer = .user,
        .cause = .malformed_settings,
    };
    return state;
}

fn testPresentKeySavedStartup(alloc: Allocator, default_agent_step_limit: usize) !startup_config.StartupState {
    var state = try testPresentKeyStartup(alloc, default_agent_step_limit);
    errdefer state.deinit(alloc);
    state.configured_model = try mem_utils.dupe(alloc, "model");
    return state;
}

fn testPushAssistantText(deps: *const agent_runtime.AgentRuntimeDeps, text: []const u8) !void {
    try deps.push_text(deps.ctx, .{ .assistant_source = text });
    try deps.push_text(deps.ctx, .{ .assistant_rendered = text });
}

fn testProcessQueuedPrompt(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try std.testing.expectEqual(hooks.ScopeKind.ask, lifecycle.scope.kind);
    try std.testing.expectEqualStrings("/tmp/reirin-test", lifecycle.scope.workspace_root);
    try testPushAssistantText(deps, "assistant text");
}

fn testProcessQueuedPromptPartialThenReadFailed(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try testPushAssistantText(deps, "partial ");
    try testPushAssistantText(deps, "résumé");
    return error.ReadFailed;
}

fn testProcessQueuedPromptChecksExecOnlyTerminal(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, cfg: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try std.testing.expect(cfg.session_child_capability == null);
    try std.testing.expect(cfg.ephemeral_command_replay != null);
    const ctx: *AskContext = @ptrCast(@alignCast(deps.ctx));
    try std.testing.expect(ctx.toolContext().ephemeral_command_replay != null);
    try std.testing.expectEqualStrings("inspect", ctx.session_host.state.mode_id);
    try std.testing.expect(collections.containsString(cfg.advertised_tool_names, "read_file"));
    try std.testing.expect(collections.containsString(cfg.advertised_tool_names, "shell"));
    try std.testing.expect(!collections.containsString(cfg.advertised_tool_names, "shell_wait"));
    try std.testing.expect(!collections.containsString(cfg.advertised_tool_names, "run_command"));
    try std.testing.expect(collections.containsString(cfg.advertised_tool_names, "web_search"));
    const advertised_shell = for (cfg.advertised_functions) |function| {
        if (std.mem.eql(u8, function.name, "shell")) break function;
    } else return error.TestExpectedEqual;
    try std.testing.expect(!model_tool_schema.isSingleRequiredObjectUnionField(
        advertised_shell.input_schema,
        "request",
    ));
    try std.testing.expectEqual(@as(usize, 4), advertised_shell.input_schema.properties.len);
    try std.testing.expectEqual(@as(usize, 1), advertised_shell.input_schema.required.len);
    try std.testing.expectEqualStrings("command", advertised_shell.input_schema.required[0]);
    try std.testing.expectEqualStrings("", cfg.custom_tool_guidance);
    try std.testing.expect(std.mem.find(u8, advertised_shell.description, "<shell exit_code=\"N\">") != null);
    try std.testing.expect(std.mem.find(u8, advertised_shell.description, "shell_wait") != null);
    const runtime_shell = deps.tool_registry.lookup("shell") orelse
        return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, runtime_shell.description, "<shell exit_code=\"N\">") != null);
    try std.testing.expect(std.mem.find(u8, runtime_shell.description, "shell_wait") != null);
    try testPushAssistantText(deps, "assistant text");
}

fn testProcessQueuedPromptChecksFullTerminal(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, cfg: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    try std.testing.expect(cfg.session_child_capability != null);
    try std.testing.expect(collections.containsString(cfg.advertised_tool_names, "shell"));
    try std.testing.expect(collections.containsString(cfg.advertised_tool_names, "shell_wait"));
    const advertised_shell = for (cfg.advertised_functions) |function| {
        if (std.mem.eql(u8, function.name, "shell")) break function;
    } else return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, advertised_shell.description, "<shell exit_code=\"N\">") != null);
    try std.testing.expect(std.mem.find(u8, advertised_shell.description, "shell_wait") != null);
    try testPushAssistantText(deps, "assistant text");
}

fn testProcessQueuedPromptHttp413(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    _ = try deps.push_http_error(
        deps.ctx,
        std.testing.allocator,
        .payload_too_large,
        "provider payload rejected\n\nprompt_too_long=true\nProvider rejected the prompt as too large. Latest local tool evidence remains in session history/result handles; no local tool actions were replayed.",
        null,
        null,
    );
}

fn testProcessQueuedPromptUnauthorized(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
    try std.testing.expect(semantic_presentation == null);
    _ = try deps.push_http_error(
        deps.ctx,
        std.testing.allocator,
        .unauthorized,
        "provider rejected secret-key body",
        job.credential_source,
        null,
    );
}

fn testProcessQueuedPromptUnauthorizedThenHistory(agent: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, cfg: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
    try testProcessQueuedPromptUnauthorized(agent, deps, semantic_presentation, lifecycle, cfg, job);
    const ctx: *AskContext = @ptrCast(@alignCast(deps.ctx));
    const turn = try session_runtime.makeAssistantTurn(ctx.alloc, job.prompt, "retained response");
    defer types.freeHistoryTurn(ctx.alloc, turn);
    try deps.propagate_history_turn(deps.ctx, turn);
}

fn testProcessQueuedPromptToolThenUnauthorized(agent: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, cfg: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
    try deps.push_tool_lifecycle(deps.ctx, .{
        .authoritative_started = .{
            .id = .{ .turn_id = job.turn_id, .call_id = "read_1" },
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
        },
    });
    try testProcessQueuedPromptUnauthorized(agent, deps, semantic_presentation, lifecycle, cfg, job);
}

fn testProcessQueuedPromptUnauthorizedThenError(agent: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, cfg: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
    try testProcessQueuedPromptUnauthorized(agent, deps, semantic_presentation, lifecycle, cfg, job);
    return error.InjectedPromptFailure;
}

const DiscardProbe = struct {
    disposition: session_store.PristineDiscardDisposition,
    calls: usize = 0,
    borrowers_detached: bool = false,

    fn run(
        raw: ?*anyopaque,
        ctx: *AskContext,
        loaded: *session_store.LoadedWritableSession,
    ) session_store.PristineDiscardDisposition {
        const self: *DiscardProbe = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        self.borrowers_detached = ctx.session_host.state.writable == null and
            ctx.session_host.state.subagent_host == null and
            ctx.session_host.state.session.webFetchArtifactStore() == null;
        loaded.deinit(ctx.alloc);
        return self.disposition;
    }
};

var test_initialize_session_store_calls: usize = 0;
var test_image_preflight_startup_calls: usize = 0;
var test_image_preflight_process_calls: usize = 0;

fn testCountImagePreflightStartup(alloc: Allocator, default_agent_step_limit: usize) !startup_config.StartupState {
    test_image_preflight_startup_calls += 1;
    return testPresentKeyStartup(alloc, default_agent_step_limit);
}

fn testCountImagePreflightProcess(agent: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, semantic_presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, cfg: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
    test_image_preflight_process_calls += 1;
    try testProcessQueuedPrompt(agent, deps, semantic_presentation, lifecycle, cfg, job);
}

fn testProcessQueuedPromptChecksImageAuthority(
    agent: *agent_runtime.Agent,
    deps: *const agent_runtime.AgentRuntimeDeps,
    semantic_presentation: ?agent_runtime.SemanticPresentationSink,
    lifecycle: agent_runtime.LifecycleContext,
    cfg: agent_runtime.Config,
    job: worker_runtime.QueuedPrompt,
) !void {
    try std.testing.expectEqual(@as(usize, 1), job.images.len);
    try std.testing.expectEqual(@as(usize, 1), job.images[0].id);
    try std.testing.expectEqual(@as(usize, 1), job.authorized_image_catalog.len);
    try std.testing.expectEqual(@as(usize, 1), job.authorized_image_catalog[0].id);
    try std.testing.expectEqualStrings(job.images[0].path, job.authorized_image_catalog[0].path);
    try testProcessQueuedPrompt(agent, deps, semantic_presentation, lifecycle, cfg, job);
}

var test_no_save_snapshot_path: ?[]u8 = null;

fn testProcessQueuedPromptCapturesNoSaveSnapshot(
    agent: *agent_runtime.Agent,
    deps: *const agent_runtime.AgentRuntimeDeps,
    semantic_presentation: ?agent_runtime.SemanticPresentationSink,
    lifecycle: agent_runtime.LifecycleContext,
    cfg: agent_runtime.Config,
    job: worker_runtime.QueuedPrompt,
) !void {
    try std.testing.expectEqual(@as(usize, 1), job.images.len);
    test_no_save_snapshot_path = try std.testing.allocator.dupe(
        u8,
        job.images[0].snapshot_path.?,
    );
    try testProcessQueuedPromptChecksImageAuthority(
        agent,
        deps,
        semantic_presentation,
        lifecycle,
        cfg,
        job,
    );
}

fn testCountSessionStores(_: *AskContext) !void {
    test_initialize_session_store_calls += 1;
}

fn testSkipSessionStores(_: *AskContext) !void {}

fn testLoadNoSkills(
    _: Allocator,
    _: []const u8,
    _: skill_contract.RootPolicy,
) app_runtime_setup.LoadSkillsError!app_runtime_setup.LoadedSkills {
    return .{};
}

fn testNoProjectContext(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn testNoStaticContext(_: context_contract.StaticContextInput, _: Allocator, _: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {}

fn testNoTransientContext(_: context_contract.TransientContextInput, _: Allocator, _: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {}

const test_no_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.no_context",
    .gather_project_context_fn = testNoProjectContext,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = testNoStaticContext,
    .append_transient_fn = testNoTransientContext,
} };

var test_gather_project_context_calls: usize = 0;

fn testCountProjectContext(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    test_gather_project_context_calls += 1;
    return .{};
}

const test_count_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.count_context",
    .gather_project_context_fn = testCountProjectContext,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = testNoStaticContext,
    .append_transient_fn = testNoTransientContext,
} };

fn testNoMcpRuntime(_: Allocator, _: []const u8, _: mcp_elicitation.Capabilities) !?*mcp_runtime.McpRuntime {
    return null;
}

fn testPromptRunDeps(stdout_capture: *TestCapture, stderr_capture: *TestCapture, load_startup_state: LoadStartupStateFn) RunDeps {
    return .{
        .stdout_ctx = stdout_capture,
        .stderr_ctx = stderr_capture,
        .write_stdout = TestCapture.write,
        .write_stderr = TestCapture.write,
        .load_startup_state = load_startup_state,
        .initialize_session_stores = testSkipSessionStores,
        .load_skills = testLoadNoSkills,
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
        .load_mcp_runtime = testNoMcpRuntime,
        .process_queued_prompt = testProcessQueuedPrompt,
    };
}

fn testPromptRunDepsWithProcess(stdout_capture: *TestCapture, stderr_capture: *TestCapture, process: ProcessQueuedPromptFn) RunDeps {
    var deps = testPromptRunDeps(stdout_capture, stderr_capture, testPresentKeyStartup);
    deps.process_queued_prompt = process;
    return deps;
}

test "Ask MCP adapters revalidate scoped authority before catalog access" {
    const alloc = std.testing.allocator;
    const ViewFactory = struct {
        fn init(factory_alloc: Allocator, runtime_generation: u64) !mcp_access_policy.View {
            const owner_id = try factory_alloc.dupe(u8, "child");
            errdefer factory_alloc.free(owner_id);
            const parent_id = try factory_alloc.dupe(u8, "parent");
            errdefer factory_alloc.free(parent_id);
            const servers = try factory_alloc.alloc(mcp_access_policy.ServerIdentity, 1);
            errdefer factory_alloc.free(servers);
            servers[0] = .{
                .name = try factory_alloc.dupe(u8, "fixture"),
                .source = .profile,
                .scope = .profile,
                .connection_generation = 1,
                .catalog_generation = 1,
                .auth_generation = 0,
            };
            errdefer servers[0].deinit(factory_alloc);
            const tools = try factory_alloc.alloc(mcp_access_policy.ToolIdentity, 1);
            errdefer factory_alloc.free(tools);
            const tool_name = try factory_alloc.dupe(u8, "mcp_fixture_echo");
            errdefer factory_alloc.free(tool_name);
            const tool_server_name = try factory_alloc.dupe(u8, "fixture");
            errdefer factory_alloc.free(tool_server_name);
            tools[0] = .{
                .name = tool_name,
                .server_name = tool_server_name,
            };
            return .{
                .runtime_generation = runtime_generation,
                .owner_id = owner_id,
                .parent_id = parent_id,
                .features_visible = false,
                .servers = servers,
                .tools = tools,
            };
        }
    };
    const LiveProvider = struct {
        view: *const mcp_access_policy.View,
        calls: usize = 0,

        fn resolve(raw: *anyopaque, provider_alloc: Allocator) !tool_mcp_runtime.ResolvedLiveView {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            const view = try self.view.clone(provider_alloc);
            return .{
                .authority_generation = mcp_access_policy.authorityGeneration(view),
                .view = view,
            };
        }
    };

    var runtime = mcp_runtime.McpRuntime.init(alloc);
    defer runtime.deinit();
    var ctx: AskContext = undefined;
    ctx.session_host.state.mcp = &runtime;
    ctx.session_host.state.active_turn_id = 0;
    var captured = try ViewFactory.init(alloc, runtime.generation);
    defer captured.deinit(alloc);
    var live = try captured.clone(alloc);
    defer live.deinit(alloc);
    live.tools[0].deinit(alloc);
    alloc.free(live.tools);
    live.tools = try alloc.alloc(mcp_access_policy.ToolIdentity, 0);
    var provider = LiveProvider{ .view = &live };
    const access = tool_mcp_runtime.Access{ .scoped = .{
        .captured = &captured,
        .admission_authority_generation = mcp_access_policy.authorityGeneration(captured),
        .live = .{
            .context = @ptrCast(&provider),
            .resolve_fn = LiveProvider.resolve,
        },
    } };

    try std.testing.expect(!mcpHasTool(@ptrCast(&ctx), "mcp_fixture_echo", access));
    try std.testing.expectEqual(@as(usize, 1), provider.calls);
    provider.calls = 0;
    try std.testing.expectError(
        error.McpAuthorityChanged,
        mcpValidateTool(@ptrCast(&ctx), alloc, "mcp_fixture_echo", "{}", access),
    );
    try std.testing.expectEqual(@as(usize, 1), provider.calls);
    provider.calls = 0;
    try std.testing.expectError(
        error.McpAuthorityChanged,
        mcpToolSchemaJson(@ptrCast(&ctx), alloc, "mcp_fixture_echo", .{}, .{}, access, null, .{}),
    );
    try std.testing.expectEqual(@as(usize, 1), provider.calls);
}

test "CLI read actions refresh mode rules and exact state without crossing roots" {
    const state_mod = @import("../permissions/session_permission_state.zig");
    const ReadAction = struct {
        fn decision(tc: tool_runtime.Context, arena: Allocator, call: ToolCall) !ToolPermissionDecision {
            const provider = tc.read_action_authority orelse return error.TestExpectedReadAuthority;
            const policy = try provider.resolve_fn(provider.context, arena);
            var input = tc.admissionInput();
            input.permission_grants = policy.grants;
            input.permission_rules = policy.rules;
            input.session_permission_state = &policy.state;
            input.session_permission_state_provider = null;
            input.permission_prompter = null;
            input.auto_classifier = .disabled();
            return (try tool_admission.requestPermissionOutcome(input, arena, call, policy.mode, policy.grants)).decision;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "notes.txt", .data = "one\ntwo\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    const deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    var ctx = try AskContext.init(alloc, testConfig(), deps, workspace);
    defer ctx.deinit();
    var other_root = try AskContext.init(alloc, testConfig(), deps, workspace);
    defer other_root.deinit();
    ctx.session_host.state.permission_mode = .full_access;
    ctx.session_host.state.permission_rules = try permissions.ownedRuleSet(alloc, "read_file", "*", .ask);
    other_root.session_host.state.permission_rules = try permissions.ownedRuleSet(alloc, "read_file", "*", .ask);
    const tc = ctx.toolContext();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"notes.txt\",\"line_count\":1}" };
    try std.testing.expectEqual(ToolPermissionDecision.once, try ReadAction.decision(tc, arena, call));
    ctx.session_host.state.permission_mode = .ask;
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, try ReadAction.decision(tc, arena, call));
    const key = try tool_admission.permissionStateKeyForCall(tc.admissionInput(), arena, call);
    try std.testing.expectEqual(state_mod.ApplyStatus.applied, try ctx.session_host.state.session.applyPermissionEvent(alloc, .{ .set = .{
        .key = key,
        .display_identity = "root exact read allow",
        .decision = .allow,
        .expected_generation = null,
    } }));
    try std.testing.expectEqual(state_mod.ApplyStatus.applied, try other_root.session_host.state.session.applyPermissionEvent(alloc, .{ .set = .{
        .key = key,
        .display_identity = "other root exact read deny",
        .decision = .deny,
        .expected_generation = null,
    } }));
    try std.testing.expectEqual(ToolPermissionDecision.once, try ReadAction.decision(tc, arena, call));
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, try ReadAction.decision(other_root.toolContext(), arena, call));
    const changed: ToolCall = .{ .id = "changed", .name = "read_file", .arguments_json = "{\"path\":\"notes.txt\",\"line_count\":2}" };
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, try ReadAction.decision(tc, arena, changed));
    const provider = tc.read_action_authority.?;
    const retained = try provider.resolve_fn(provider.context, arena);
    try std.testing.expectEqual(state_mod.ApplyStatus.applied, try ctx.session_host.state.session.applyPermissionEvent(alloc, .{ .set = .{
        .key = key,
        .display_identity = "root exact read deny",
        .decision = .deny,
        .expected_generation = 1,
    } }));
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, try ReadAction.decision(tc, arena, call));
    ctx.session_host.state.permission_rules.deinit(alloc);
    ctx.session_host.state.permission_rules = try permissions.ownedRuleSet(alloc, "read_file", "*", .deny);
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, try ReadAction.decision(tc, arena, changed));
    try std.testing.expectEqual(state_mod.StateDecision.allow, state_mod.decide(retained.state, key));
    try std.testing.expectEqual(permissions.RuleDecision.ask, try permissions.ruleDecisionFor(arena, retained.rules, workspace, "read_file", workspace, .path_existing));
}

test "headless ask desktop Always admission retains machine app grants for the next action" {
    const Approver = struct {
        calls: usize = 0,

        fn request(raw: *anyopaque, alloc: Allocator, _: permission_request.PermissionRequest, call: ToolCall, _: ?*const diff_mod.FileReview, offered: ?[]const PermissionGrant) !permission_request.OwnedPermissionResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            try std.testing.expectEqualStrings("desktop(input)", call.name);
            const grants = offered orelse return error.TestExpectedSessionGrantOffer;
            try std.testing.expectEqual(@as(usize, 1), grants.len);
            try std.testing.expectEqualStrings("buildbox/editor", grants[0].target_path);
            return permission_request.OwnedPermissionResponse.init(alloc, .always, null);
        }
    };
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var stdout_capture = TestCapture{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture = TestCapture{};
    defer stderr_capture.deinit(alloc);
    const deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    var ctx = try AskContext.init(alloc, testConfig(), deps, home.root);
    defer ctx.deinit();
    ctx.session_host.state.computer_use = true;
    ctx.session_host.state.active_turn_id = 42;
    ctx.session_host.state.permission_rules = try permissions.ownedRuleSet(alloc, "desktop(observe)", "buildbox/editor", .allow);
    try AskContext.retainSessionGrant(&ctx, "desktop(input)", "buildbox/settings-app");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var approver = Approver{};
    var tool_ctx = ctx.toolContext();
    tool_ctx.permission_prompter = .{ .context = &approver, .request_fn = Approver.request };
    const authority = tool_ctx.read_action_authority.?;
    const before = try authority.resolve_fn(authority.context, arena);
    const approval = try tool_admission.requestDesktopActionPermissionOutcome(tool_ctx.admissionInput(), arena, .{
        .call_id = "desktop-always",
        .action_json = "{\"action\":\"focus\",\"machine\":\"buildbox\",\"window\":41}",
        .app = "buildbox/editor",
        .window_title = "Document",
    }, .ask, before.grants);
    try std.testing.expectEqual(ToolPermissionDecision.always, approval.decision);
    try std.testing.expectEqual(@as(usize, 1), approver.calls);
    try authority.grant_fn.?(authority.context, "desktop(input)", "buildbox/editor");
    const after = try authority.resolve_fn(authority.context, arena);
    try std.testing.expectEqual(@as(usize, 2), after.grants.len);
    try std.testing.expect(permissions.sessionGrantAllowed(after.grants, "desktop(input)", "buildbox/editor"));
    try std.testing.expect(permissions.sessionGrantAllowed(after.grants, "desktop(input)", "buildbox/settings-app"));
    try std.testing.expectEqual(@as(usize, 1), before.grants.len);
    try std.testing.expectEqual(permissions.RuleDecision.allow, try permissions.ruleDecisionFor(arena, after.rules, home.root, "desktop(observe)", "buildbox/editor", .desktop));
    const next = try tool_admission.requestDesktopActionPermissionOutcome(tool_ctx.admissionInput(), arena, .{
        .call_id = "desktop-next",
        .action_json = "{\"action\":\"key\",\"machine\":\"buildbox\",\"chord\":\"ctrl+s\"}",
        .app = "buildbox/editor",
        .window_title = "Renamed document",
    }, .ask, after.grants);
    try std.testing.expectEqual(ToolPermissionDecision.once, next.decision);
    try std.testing.expectEqual(@as(usize, 1), approver.calls);
    var other_root = try AskContext.init(alloc, testConfig(), deps, home.root);
    defer other_root.deinit();
    const other_authority = other_root.toolContext().read_action_authority.?;
    const other_policy = try other_authority.resolve_fn(other_authority.context, arena);
    try std.testing.expectEqual(@as(usize, 0), other_policy.grants.len);
}

test "no-save preflight matches ask option consumption and delimiters" {
    const cases = [_]struct { args: []const [:0]const u8, expected: bool }{
        .{ .args = &.{ "--no-save", "hello" }, .expected = true },
        .{ .args = &.{ "hello", "--no-save" }, .expected = true },
        .{ .args = &.{ "--no-save", "--", "hello" }, .expected = true },
        .{ .args = &.{ "--", "--no-save" }, .expected = false },
        .{ .args = &.{ "--system", "--no-save", "hello" }, .expected = false },
        .{ .args = &.{ "--model", "--no-save", "hello" }, .expected = false },
        .{ .args = &.{ "--image", "--no-save", "hello" }, .expected = false },
        .{ .args = &.{ "--timeout", "--no-save", "hello" }, .expected = false },
        .{ .args = &.{ "--system", "--no-save", "--no-save", "hello" }, .expected = true },
        .{ .args = &.{ "--language=en", "hello" }, .expected = false },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, noSaveRequested(case.args));
}

test "parse options preserves active ask flags and operands" {
    var options = try parseOptionsWithStdin(std.testing.allocator, &.{
        "--auto",
        "--image",
        "a.png",
        "--system",
        "first",
        "--system",
        "second",
        "--json",
        "--prompt-permissions",
        "--quiet",
        "--verbose",
        "--no-save",
        "--no-color",
        "--timeout",
        "123",
        "hello",
        "world",
    }, .tty);
    defer options.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(?PermissionMode, .auto), options.permission_override);
    try std.testing.expect(options.json_output);
    try std.testing.expect(options.prompt_permissions);
    try std.testing.expect(options.quiet);
    try std.testing.expect(options.verbose);
    try std.testing.expect(options.no_save);
    try std.testing.expect(options.no_color);
    try std.testing.expectEqual(@as(?usize, 123 * std.time.ms_per_s), options.timeout_ms);
    try std.testing.expectEqualStrings("second", options.system_prompt_override.?);
    try std.testing.expectEqual(@as(usize, 1), options.image_paths.items.len);
    try std.testing.expectEqualStrings("a.png", options.image_paths.items[0]);
    try std.testing.expectEqual(@as(usize, 0), options.images.items.len);
    try std.testing.expectEqualStrings("hello world", options.prompt);
}

test "parse options accepts permission flags and keeps them as prompt text after the delimiter" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        flag: [:0]const u8,
        mode: PermissionMode,
    }{
        .{ .flag = "--auto", .mode = .auto },
        .{ .flag = "--full-access", .mode = .full_access },
    };
    try std.testing.expectError(error.InvalidAskArgs, parseOptionsWithStdin(alloc, &.{ "--yolo", "hello" }, .tty));
    for (cases) |case| {
        var options = try parseOptionsWithStdin(alloc, &.{ case.flag, "hello" }, .tty);
        defer options.deinit(alloc);
        try std.testing.expectEqual(@as(?PermissionMode, case.mode), options.permission_override);
        try std.testing.expectEqualStrings("hello", options.prompt);

        var literal = try parseOptionsWithStdin(alloc, &.{ case.flag, "--", "--full-access", "--yolo", "--auto" }, .tty);
        defer literal.deinit(alloc);
        try std.testing.expectEqual(@as(?PermissionMode, case.mode), literal.permission_override);
        try std.testing.expectEqualStrings("--full-access --yolo --auto", literal.prompt);

        for (cases) |other| {
            try std.testing.expectError(
                error.InvalidAskArgs,
                parseOptionsWithStdin(alloc, &.{ case.flag, other.flag, "hello" }, .tty),
            );
        }
    }

    var bare = try parseOptionsWithStdin(alloc, &.{ "--", "--full-access", "--yolo", "--auto" }, .tty);
    defer bare.deinit(alloc);
    try std.testing.expectEqual(@as(?PermissionMode, null), bare.permission_override);
    try std.testing.expectEqualStrings("--full-access --yolo --auto", bare.prompt);
}

test "parse options reads model effort and fast overrides and rejects invalid forms" {
    const alloc = std.testing.allocator;
    var options = try parseOptionsWithStdin(alloc, &.{
        "--model",
        "provider/override-model",
        "--effort",
        "high",
        "--fast",
        "hello",
    }, .tty);
    defer options.deinit(alloc);

    try std.testing.expectEqualStrings("provider/override-model", options.model_override.?);
    try std.testing.expect(options.effort_override.?.eql(types.ReasoningEffort.literal("high")));
    try std.testing.expectEqual(@as(?bool, true), options.fast_override);
    try std.testing.expectEqualStrings("hello", options.prompt);

    var off = try parseOptionsWithStdin(alloc, &.{ "--no-fast", "hello" }, .tty);
    defer off.deinit(alloc);
    try std.testing.expectEqual(@as(?bool, false), off.fast_override);

    var last_model = try parseOptionsWithStdin(alloc, &.{ "--model", "first/model", "--model", "second/model", "hello" }, .tty);
    defer last_model.deinit(alloc);
    try std.testing.expectEqualStrings("second/model", last_model.model_override.?);

    try std.testing.expectError(error.InvalidAskArgs, parseOptionsWithStdin(alloc, &.{"--model"}, .tty));
    try std.testing.expectError(error.InvalidAskArgs, parseOptionsWithStdin(alloc, &.{ "--model", "  ", "hello" }, .tty));
    try std.testing.expectError(error.InvalidAskArgs, parseOptionsWithStdin(alloc, &.{"--effort"}, .tty));
    try std.testing.expectError(error.InvalidAskArgs, parseOptionsWithStdin(alloc, &.{ "--effort", "not an effort", "hello" }, .tty));
    try std.testing.expectError(error.InvalidAskArgs, parseOptionsWithStdin(alloc, &.{ "--fast", "--no-fast", "hello" }, .tty));
    try std.testing.expectError(error.InvalidAskArgs, parseOptionsWithStdin(alloc, &.{ "--no-fast", "--fast", "hello" }, .tty));

    var literal = try parseOptionsWithStdin(alloc, &.{ "--", "--model", "--fast" }, .tty);
    defer literal.deinit(alloc);
    try std.testing.expectEqual(@as(?[]u8, null), literal.model_override);
    try std.testing.expectEqual(@as(?bool, null), literal.fast_override);
    try std.testing.expectEqualStrings("--model --fast", literal.prompt);
}

test "parse options accepts language ids in separate and equals forms" {
    const alloc = std.testing.allocator;
    inline for (i18n.Language.names) |id| {
        var separate = try parseOptionsWithStdin(alloc, &.{ "--language", id ++ "", "hello" }, .tty);
        defer separate.deinit(alloc);
        try std.testing.expectEqual(i18n.Language.parse(id).?, separate.language_override.?);
        const joined = "--language=" ++ id;
        var equals = try parseOptionsWithStdin(alloc, &.{ joined, "hello" }, .tty);
        defer equals.deinit(alloc);
        try std.testing.expectEqual(separate.language_override, equals.language_override);
        try std.testing.expectEqualStrings("hello", equals.prompt);
    }
    try std.testing.expectError(error.InvalidLanguageValue, parseOptionsWithStdin(alloc, &.{"--language"}, .tty));
    try std.testing.expectError(error.InvalidLanguageValue, parseOptionsWithStdin(alloc, &.{ "--language=", "hello" }, .tty));
    try std.testing.expectError(error.InvalidLanguageValue, parseOptionsWithStdin(alloc, &.{ "--language", "fr", "hello" }, .tty));
    try std.testing.expectError(error.InvalidLanguageValue, parseOptionsWithStdin(alloc, &.{ "--language=EN", "hello" }, .tty));
    var literal = try parseOptionsWithStdin(alloc, &.{ "--", "--language=ja" }, .tty);
    defer literal.deinit(alloc);
    try std.testing.expect(literal.language_override == null);
    try std.testing.expectEqualStrings("--language=ja", literal.prompt);
}

test "headless full access warning precedes startup diagnostics and acknowledgment persistence" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    TestYoloPersistence.reset();
    defer TestYoloPersistence.reset();
    TestYoloPersistence.warning_capture = &stderr_capture;

    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testMissingKeyDiagnosticStartup);
    deps.persist_yolo_acknowledgment = TestYoloPersistence.persist;
    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--full-access", "hello" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expectEqual(@as(usize, 1), TestYoloPersistence.calls);
    try std.testing.expect(TestYoloPersistence.observed_warning_before_persist);
    try std.testing.expect(std.mem.startsWith(
        u8,
        stderr_capture.bytes.items,
        (comptime permissions.yoloWarningText(.en)) ++ "\n" ++
            "reirin ask: config user: malformed_settings\n",
    ));
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, permissions.yoloWarningText(.en)) == null);
}

test "headless full access warning skips persistence when stderr fails and reports persistence failure" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    TestYoloPersistence.reset();
    defer TestYoloPersistence.reset();

    var failing_deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testMissingKeyStartup);
    failing_deps.stderr_ctx = null;
    failing_deps.write_stderr = TestFailingStderr.write;
    failing_deps.persist_yolo_acknowledgment = TestYoloPersistence.persist;
    try std.testing.expectError(
        error.TestStderrWriteFailed,
        emitHeadlessYoloWarning(alloc, .en, .{ .output_mode = .raw, .deps = failing_deps }),
    );
    try std.testing.expectEqual(@as(usize, 0), TestYoloPersistence.calls);

    TestYoloPersistence.failure = error.AccessDenied;
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testMissingKeyStartup);
    deps.stderr_is_tty = TestTty.no;
    deps.persist_yolo_acknowledgment = TestYoloPersistence.persist;
    try emitHeadlessYoloWarning(alloc, .en, .{ .output_mode = .raw, .deps = deps });

    try std.testing.expectEqual(@as(usize, 1), TestYoloPersistence.calls);
    try std.testing.expectEqualStrings(
        (comptime permissions.yoloWarningText(.en)) ++ "\n" ++
            "reirin ask: failed to save full access acknowledgment: AccessDenied\n",
        stderr_capture.bytes.items,
    );
}

test "headless full access warning respects acknowledgment and no-color" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    TestYoloPersistence.reset();
    defer TestYoloPersistence.reset();

    var acknowledged_deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testMissingKeyAcknowledgedStartup,
    );
    acknowledged_deps.persist_yolo_acknowledgment = TestYoloPersistence.persist;
    _ = try runWithDeps(
        alloc,
        &.{ "--full-access", "hello" },
        testConfig(),
        acknowledged_deps,
    );
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, permissions.yoloWarningText(.en)) == null);
    try std.testing.expectEqual(@as(usize, 0), TestYoloPersistence.calls);

    stderr_capture.bytes.clearRetainingCapacity();
    var color_deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testMissingKeyStartup,
    );
    color_deps.stderr_is_tty = TestTty.yes;
    color_deps.persist_yolo_acknowledgment = TestYoloPersistence.persist;
    _ = try runWithDeps(
        alloc,
        &.{ "--full-access", "hello" },
        testConfig(),
        color_deps,
    );
    try std.testing.expect(std.mem.startsWith(
        u8,
        stderr_capture.bytes.items,
        "\x1b[38;5;252m" ++ (comptime permissions.yoloWarningText(.en)) ++ "\x1b[0m\n",
    ));

    stderr_capture.bytes.clearRetainingCapacity();
    var no_color_deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testMissingKeyStartup,
    );
    no_color_deps.stderr_is_tty = TestTty.yes;
    no_color_deps.persist_yolo_acknowledgment = TestYoloPersistence.persist;
    _ = try runWithDeps(
        alloc,
        &.{ "--no-color", "--full-access", "hello" },
        testConfig(),
        no_color_deps,
    );
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "\x1b[31m") == null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, permissions.yoloWarningText(.en)) != null);
}

test "runWithDeps rejects unusable images before startup in text and JSON modes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "valid.png", .data = "\x89PNG\r\n\x1a\nrest" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "not-image.txt", .data = "plain text" });
    const valid_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "valid.png");
    defer alloc.free(valid_path);
    const valid_path_z = try alloc.dupeZ(u8, valid_path);
    defer alloc.free(valid_path_z);
    const invalid_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "not-image.txt");
    defer alloc.free(invalid_path);
    const invalid_path_z = try alloc.dupeZ(u8, invalid_path);
    defer alloc.free(invalid_path_z);
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace_root);
    const missing_path = try std.fs.path.join(alloc, &.{ workspace_root, "missing.png" });
    defer alloc.free(missing_path);
    const missing_path_z = try alloc.dupeZ(u8, missing_path);
    defer alloc.free(missing_path_z);

    {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        test_image_preflight_startup_calls = 0;
        test_image_preflight_process_calls = 0;
        var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testCountImagePreflightStartup);
        deps.process_queued_prompt = testCountImagePreflightProcess;

        const exit_code = try runWithDeps(
            alloc,
            &.{ "--image", valid_path_z, "--image", missing_path_z, "describe" },
            testConfig(),
            deps,
        );

        try std.testing.expectEqual(@as(u8, 1), exit_code);
        try std.testing.expectEqual(@as(usize, 0), test_image_preflight_startup_calls);
        try std.testing.expectEqual(@as(usize, 0), test_image_preflight_process_calls);
        try std.testing.expectEqual(@as(usize, 0), stdout_capture.bytes.items.len);
        try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, missing_path_z) != null);
        try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "image file not found") != null);
    }
    {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        test_image_preflight_startup_calls = 0;
        test_image_preflight_process_calls = 0;
        var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testCountImagePreflightStartup);
        deps.process_queued_prompt = testCountImagePreflightProcess;

        const exit_code = try runWithDeps(
            alloc,
            &.{ "--json", "--image", invalid_path_z, "describe" },
            testConfig(),
            deps,
        );

        try std.testing.expectEqual(@as(u8, 1), exit_code);
        try std.testing.expectEqual(@as(usize, 0), test_image_preflight_startup_calls);
        try std.testing.expectEqual(@as(usize, 0), test_image_preflight_process_calls);
        try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
        try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\"exit_code\":1") != null);
        try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "UnsupportedImageType") != null);
        try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, invalid_path_z) != null);
    }
}

test "runWithDeps assigns image ids and owns the authorized catalog before processing" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "valid.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nrest");
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "valid.png");
    defer alloc.free(image_path);
    const image_path_z = try alloc.dupeZ(u8, image_path);
    defer alloc.free(image_path_z);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.process_queued_prompt = testProcessQueuedPromptCapturesNoSaveSnapshot;
    test_no_save_snapshot_path = null;
    defer if (test_no_save_snapshot_path) |path| alloc.free(path);

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--no-save", "--image", image_path_z, "describe" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "assistant text") != null);
    const snapshot_path = test_no_save_snapshot_path orelse return error.TestExpectedEqual;
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openFileAbsolute(std.testing.io, snapshot_path, .{}),
    );
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openDirAbsolute(std.testing.io, std.fs.path.dirname(snapshot_path).?, .{}),
    );
}

test "preflightAskImages resolves image paths from the workspace" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "target.png", .data = "\x89PNG\r\n\x1a\nrest" });
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace_root);
    const expected_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "target.png");
    defer alloc.free(expected_path);

    var options = AskOptions{ .prompt = try alloc.dupe(u8, "describe") };
    defer options.deinit(alloc);
    try options.image_paths.append(alloc, try alloc.dupe(u8, "target.png"));

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    const deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);

    try std.testing.expect(try preflightAskImages(alloc, workspace_root, &options, deps));
    try std.testing.expectEqual(@as(usize, 1), options.images.items.len);
    try std.testing.expectEqualStrings(expected_path, options.images.items[0].path);
}

test "parse options rejects unknown flags and missing operands and keeps dash prompts after the delimiter as text" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(
        error.InvalidAskArgs,
        parseOptionsWithStdin(alloc, &.{ "--timeout", "nope", "--not-a-flag", "prompt" }, .tty),
    );
    for ([_][:0]const u8{ "--image", "--system", "--timeout" }) |flag| {
        try std.testing.expectError(error.MissingPrompt, parseOptionsWithStdin(alloc, &.{flag}, .tty));
    }
    try std.testing.expectError(error.MissingPrompt, parseOptionsWithStdin(alloc, &.{}, .tty));

    var options = try parseOptionsWithStdin(alloc, &.{ "--timeout", "nope", "--", "--not-a-flag", "prompt" }, .tty);
    defer options.deinit(alloc);
    try std.testing.expectEqual(@as(?usize, null), options.timeout_ms);
    try std.testing.expectEqualStrings("--not-a-flag prompt", options.prompt);
}

test "stdin prompt reader enforces the byte limit and propagates read and allocation failures" {
    const alloc = std.testing.allocator;
    var exact_reader = std.Io.Reader.fixed("12345678");
    const exact = try readPromptFromReader(alloc, &exact_reader, 8);
    defer alloc.free(exact);
    try std.testing.expectEqualStrings("12345678", exact);

    var over_reader = std.Io.Reader.fixed("123456789");
    try std.testing.expectError(
        error.PromptResourceLimitExceeded,
        readPromptFromReader(alloc, &over_reader, 8),
    );
    try std.testing.expectError(
        error.PromptResourceLimitExceeded,
        readPromptFromStdinSourceWithLimit(alloc, .{ .bytes = "123456789" }, 8),
    );
    try std.testing.expectError(
        error.PromptInputReadFailed,
        readPromptFromStdinSourceWithLimit(alloc, .read_error, 8),
    );

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var reader = std.Io.Reader.fixed("prompt");
    try std.testing.expectError(
        error.OutOfMemory,
        readPromptFromReader(failing.allocator(), &reader, 8),
    );
}

test "reirin ask automatic review observes worker cancellation" {
    const Provider = struct {
        fn review(
            _: ?*anyopaque,
            _: Allocator,
            input: permission_auto_classifier.ProviderInput,
            _: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const cancel_flag = input.cancel_flag orelse
                return .{ .invalid = .provider_context_missing };
            if (cancel_flag.load(.seq_cst)) return error.Cancelled;
            return .{ .invalid = .provider_failed };
        }
    };

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var cfg = testConfig();
    cfg.provider_set.host_bundle = .{ .permission_reviewer = .{ .review_fn = Provider.review } };
    var ctx = try AskContext.init(
        alloc,
        cfg,
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.session_host.state.worker.worker_cancel_requested.store(true, .seq_cst);

    const call: ToolCall = .{
        .id = "cancelled-review",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch cancelled.txt\"}",
    };
    var review_turn = TestReviewTurn.init("Create cancelled.txt.", call);
    try std.testing.expectError(
        error.Cancelled,
        requestToolPermissionOutcomeWithRequest(&ctx, arena_state.allocator(), call, review_turn.context(), .auto, &.{}, null, null, &.{}, null),
    );
}

var test_previous_sigint_count = std.atomic.Value(usize).init(0);
fn testPreviousSigintHandler(_: std.posix.SIG) callconv(.c) void {
    _ = test_previous_sigint_count.fetchAdd(1, .seq_cst);
}

const PreviousSigint = struct {
    original: std.posix.Sigaction,

    fn install() PreviousSigint {
        const previous_action: std.posix.Sigaction = .{
            .handler = .{ .handler = testPreviousSigintHandler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        var original: std.posix.Sigaction = undefined;
        std.posix.sigaction(std.posix.SIG.INT, &previous_action, &original);
        test_previous_sigint_count.store(0, .seq_cst);
        return .{ .original = original };
    }

    fn restore(self: *const PreviousSigint) void {
        std.posix.sigaction(std.posix.SIG.INT, &self.original, null);
    }
};

fn testProcessQueuedPromptRaisesSigintAndSucceeds(
    agent: *agent_runtime.Agent,
    deps: *const agent_runtime.AgentRuntimeDeps,
    semantic_presentation: ?agent_runtime.SemanticPresentationSink,
    lifecycle: agent_runtime.LifecycleContext,
    cfg: agent_runtime.Config,
    job: worker_runtime.QueuedPrompt,
) !void {
    try testProcessQueuedPrompt(agent, deps, semantic_presentation, lifecycle, cfg, job);
    agent.turn_usage = .{ .input_tokens = 21, .output_tokens = 8 };
    try deps.usage.?.recordCommittedLines(2, 1);
    if (comptime supports_headless_interrupt) {
        _ = std.c.raise(std.posix.SIG.INT);
    }
    try deps.propagate_history_turn(deps.ctx, .{ .interrupted = .{
        .user = job.borrowedUserTurn(),
        .assistant = @constCast("assistant text"),
    } });
}

const StartupCancellationStage = enum {
    after_startup_state,
    during_session_initialization,
    during_context_gather,
    during_mcp_load,
};

var test_startup_cancellation_stage: StartupCancellationStage = .after_startup_state;
var test_startup_cancellation_session_calls: usize = 0;
var test_startup_cancellation_context_calls: usize = 0;
var test_startup_cancellation_mcp_calls: usize = 0;
var test_startup_cancellation_process_calls: usize = 0;

fn requestTestHeadlessInterrupt() void {
    if (comptime supports_headless_interrupt) {
        headless_interrupt.handle(std.posix.SIG.INT);
    }
}

fn testLoadStartupStateWithCancellation(
    alloc: Allocator,
    default_agent_step_limit: usize,
) !startup_config.StartupState {
    const state = try testPresentKeyStartup(alloc, default_agent_step_limit);
    if (test_startup_cancellation_stage == .after_startup_state) {
        requestTestHeadlessInterrupt();
    }
    return state;
}

fn testInitializeSessionStoresWithCancellation(_: *AskContext) !void {
    test_startup_cancellation_session_calls += 1;
    if (test_startup_cancellation_stage == .during_session_initialization) {
        requestTestHeadlessInterrupt();
    }
}

fn testGatherContextWithCancellation(
    _: Allocator,
    _: context_contract.InitialContextInput,
) context_contract.ProviderError!context_contract.ProviderContext {
    test_startup_cancellation_context_calls += 1;
    if (test_startup_cancellation_stage == .during_context_gather) {
        requestTestHeadlessInterrupt();
    }
    return .{};
}

const test_startup_cancellation_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.startup_cancellation",
    .gather_project_context_fn = testGatherContextWithCancellation,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = testNoStaticContext,
    .append_transient_fn = testNoTransientContext,
} };

fn testLoadMcpRuntimeWithCancellation(_: Allocator, _: []const u8, _: mcp_elicitation.Capabilities) !?*mcp_runtime.McpRuntime {
    test_startup_cancellation_mcp_calls += 1;
    if (test_startup_cancellation_stage == .during_mcp_load) {
        requestTestHeadlessInterrupt();
    }
    return null;
}

fn testProcessQueuedPromptAfterStartupCancellation(
    agent: *agent_runtime.Agent,
    deps: *const agent_runtime.AgentRuntimeDeps,
    semantic_presentation: ?agent_runtime.SemanticPresentationSink,
    lifecycle: agent_runtime.LifecycleContext,
    cfg: agent_runtime.Config,
    job: worker_runtime.QueuedPrompt,
) !void {
    test_startup_cancellation_process_calls += 1;
    try testProcessQueuedPrompt(
        agent,
        deps,
        semantic_presentation,
        lifecycle,
        cfg,
        job,
    );
}

fn testRaiseSigintAtInstallBoundary() void {
    _ = std.c.raise(std.posix.SIG.INT);
}

fn testRaiseSigintAtTeardownBoundary() void {
    headless_interrupt.cancel_requested.store(false, .seq_cst);
    _ = std.c.raise(std.posix.SIG.INT);
}

const CrossThreadSigintState = struct {
    request: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    sent: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

fn sendRequestedSigints(state: *CrossThreadSigintState) void {
    if (comptime !supports_headless_interrupt) return;
    while (!state.stop.load(.seq_cst)) {
        if (!state.request.swap(false, .seq_cst)) {
            std.Thread.yield() catch std.atomic.spinLoopHint();
            continue;
        }
        std.posix.kill(std.c.getpid(), std.posix.SIG.INT) catch {
            state.failed.store(true, .seq_cst);
        };
        state.sent.store(true, .seq_cst);
    }
}

test "headless ask rejects concurrent and nested interrupt scopes without overwrite" {
    if (comptime !supports_headless_interrupt) return test_tier.skip(.platform_unsupported, "headless SIGINT scopes require POSIX signals");

    var first = try headless_interrupt.Scope.install(true);
    defer first.deinit();

    try std.testing.expectError(
        error.HeadlessInterruptBusy,
        headless_interrupt.Scope.install(true),
    );

    const ConcurrentAttempt = struct {
        fn run(result: *std.atomic.Value(u8)) void {
            var scope = headless_interrupt.Scope.install(true) catch |err| {
                result.store(
                    if (err == error.HeadlessInterruptBusy) 1 else 2,
                    .seq_cst,
                );
                return;
            };
            defer scope.deinit();
            result.store(3, .seq_cst);
        }
    };
    var result = std.atomic.Value(u8).init(0);
    const thread = try io_mod.spawnThread(.{}, ConcurrentAttempt.run, .{&result});
    thread.join();
    try std.testing.expectEqual(@as(u8, 1), result.load(.seq_cst));

    _ = std.c.raise(std.posix.SIG.INT);
    try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));
}

test "headless ask scope restores or redelivers to the previous SIGINT handler and resets cancellation per scope" {
    if (comptime !supports_headless_interrupt) return test_tier.skip(.platform_unsupported, "headless SIGINT scopes require POSIX signals");

    {
        const previous = PreviousSigint.install();
        defer previous.restore();
        var scope = try headless_interrupt.Scope.install(true);
        _ = std.c.raise(std.posix.SIG.INT);
        try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 0), test_previous_sigint_count.load(.seq_cst));
        scope.deinit();

        _ = std.c.raise(std.posix.SIG.INT);
        try std.testing.expectEqual(@as(usize, 1), test_previous_sigint_count.load(.seq_cst));
    }
    {
        const previous = PreviousSigint.install();
        defer previous.restore();
        var scope = try headless_interrupt.Scope.install(true);
        defer scope.deinit();
        _ = std.c.raise(std.posix.SIG.INT);
        try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 0), test_previous_sigint_count.load(.seq_cst));

        scope.restoreAndRedeliver();

        try std.testing.expectEqual(@as(usize, 1), test_previous_sigint_count.load(.seq_cst));
    }
    {
        var scope = try headless_interrupt.Scope.install(true);
        headless_interrupt.handle(std.posix.SIG.INT);
        try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));
        scope.deinit();

        headless_interrupt.handle(std.posix.SIG.INT);
        try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));

        var next = try headless_interrupt.Scope.install(true);
        defer next.deinit();
        try std.testing.expect(!headless_interrupt.cancel_requested.load(.seq_cst));
    }
    {
        const previous = PreviousSigint.install();
        defer previous.restore();
        headless_interrupt.cancel_requested.store(false, .seq_cst);
        var scope = try headless_interrupt.Scope.install(false);
        defer scope.deinit();
        _ = std.c.raise(std.posix.SIG.INT);

        try std.testing.expect(!headless_interrupt.cancel_requested.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), test_previous_sigint_count.load(.seq_cst));
    }
}

test "headless ask emits interrupted JSON and persists usage before redelivering SIGINT" {
    if (comptime !supports_headless_interrupt) return test_tier.skip(.platform_unsupported, "headless SIGINT scopes require POSIX signals");

    const previous = PreviousSigint.install();
    defer previous.restore();

    const alloc = std.testing.allocator;
    const durability_guard = io_mod.suppressDurableSyncForTest();
    defer durability_guard.restore();
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeySavedStartup);
    deps.initialize_session_stores = initializeSessionStoresDefault;
    deps.process_queued_prompt = testProcessQueuedPromptRaisesSigintAndSucceeds;
    deps.install_headless_interrupt = true;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "hello" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 130), exit_code);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
    defer parsed.deinit();
    const json = parsed.value.object;
    try std.testing.expectEqualStrings("interrupted", json.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 130), json.get("exit_code").?.integer);
    try std.testing.expectEqualStrings("assistant text", json.get("output").?.string);
    try std.testing.expectEqualStrings("", json.get("final_output").?.string);
    try std.testing.expectEqual(@as(usize, 0), json.get("tool_calls").?.array.items.len);
    const usage = json.get("usage").?.object;
    try std.testing.expectEqual(@as(i64, 21), usage.get("input_tokens").?.integer);
    try std.testing.expectEqual(@as(i64, 8), usage.get("output_tokens").?.integer);
    const session_id = json.get("session_id").?.string;
    try std.testing.expect(session_id.len > 0);

    var store = try session_store.Store.initFromHome(alloc, home.home, "/tmp/reirin-test");
    defer store.deinit(alloc);
    var loaded = try store.loadReadOnly(alloc, session_id);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), loaded.history.len);
    try std.testing.expect(loaded.history[0] == .interrupted);
    try std.testing.expectEqualStrings("hello", loaded.history[0].interrupted.user.text);
    var saved_usage = try store.loadUsageCheckpoint(alloc, session_id);
    defer saved_usage.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 2), saved_usage.lines_added);
    try std.testing.expectEqual(@as(u64, 1), saved_usage.lines_removed);
    try std.testing.expectEqual(@as(usize, 1), test_previous_sigint_count.load(.seq_cst));
}

test "headless ask startup cancellation prevents later hooks" {
    if (comptime !supports_headless_interrupt) return test_tier.skip(.platform_unsupported, "headless SIGINT scopes require POSIX signals");

    const previous = PreviousSigint.install();
    defer previous.restore();

    const cases = [_]struct {
        stage: StartupCancellationStage,
        session_calls: usize,
        context_calls: usize,
        mcp_calls: usize,
    }{
        .{ .stage = .after_startup_state, .session_calls = 0, .context_calls = 0, .mcp_calls = 0 },
        .{ .stage = .during_session_initialization, .session_calls = 1, .context_calls = 0, .mcp_calls = 0 },
        .{ .stage = .during_context_gather, .session_calls = 1, .context_calls = 1, .mcp_calls = 0 },
        .{ .stage = .during_mcp_load, .session_calls = 1, .context_calls = 1, .mcp_calls = 1 },
    };

    for (cases) |case| {
        test_startup_cancellation_stage = case.stage;
        test_startup_cancellation_session_calls = 0;
        test_startup_cancellation_context_calls = 0;
        test_startup_cancellation_mcp_calls = 0;
        test_startup_cancellation_process_calls = 0;
        test_previous_sigint_count.store(0, .seq_cst);

        const alloc = std.testing.allocator;
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var deps = testPromptRunDepsWithProcess(
            &stdout_capture,
            &stderr_capture,
            testProcessQueuedPromptAfterStartupCancellation,
        );
        deps.load_startup_state = testLoadStartupStateWithCancellation;
        deps.initialize_session_stores = testInitializeSessionStoresWithCancellation;
        deps.context_registry = test_startup_cancellation_context_registry;
        deps.load_mcp_runtime = testLoadMcpRuntimeWithCancellation;
        deps.install_headless_interrupt = true;

        const exit_code = try runWithDeps(alloc, &.{"hello"}, testConfig(), deps);

        try std.testing.expectEqual(@as(u8, 130), exit_code);
        try std.testing.expectEqual(case.session_calls, test_startup_cancellation_session_calls);
        try std.testing.expectEqual(case.context_calls, test_startup_cancellation_context_calls);
        try std.testing.expectEqual(case.mcp_calls, test_startup_cancellation_mcp_calls);
        try std.testing.expectEqual(@as(usize, 0), test_startup_cancellation_process_calls);
        try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
        try std.testing.expectEqual(@as(usize, 1), test_previous_sigint_count.load(.seq_cst));
    }
}

test "headless ask preserves signal ordering during install and teardown" {
    if (comptime !supports_headless_interrupt) return test_tier.skip(.platform_unsupported, "headless SIGINT scopes require POSIX signals");

    const previous = PreviousSigint.install();
    defer previous.restore();

    headless_interrupt.test_after_reset_before_install = testRaiseSigintAtInstallBoundary;
    defer headless_interrupt.test_after_reset_before_install = null;
    var scope = try headless_interrupt.Scope.install(true);
    try std.testing.expect(!headless_interrupt.cancel_requested.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), test_previous_sigint_count.load(.seq_cst));

    headless_interrupt.test_after_reset_before_install = null;
    headless_interrupt.test_after_restore = testRaiseSigintAtTeardownBoundary;
    defer headless_interrupt.test_after_restore = null;
    scope.deinit();

    try std.testing.expect(!headless_interrupt.cancel_requested.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), test_previous_sigint_count.load(.seq_cst));
}

test "headless ask cross-thread SIGINT teardown and reuse target only the active scope" {
    if (comptime !supports_headless_interrupt) return test_tier.skip(.platform_unsupported, "headless SIGINT scopes require POSIX signals");

    const previous = PreviousSigint.install();
    defer previous.restore();

    var state = CrossThreadSigintState{};
    const sender = try io_mod.spawnThread(.{}, sendRequestedSigints, .{&state});
    defer {
        state.stop.store(true, .seq_cst);
        sender.join();
    }

    for (0..128) |_| {
        var first = try headless_interrupt.Scope.install(true);
        state.sent.store(false, .seq_cst);
        state.request.store(true, .seq_cst);
        while (!state.sent.load(.seq_cst)) {
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
        first.deinit();

        var next = try headless_interrupt.Scope.install(true);
        for (0..4) |_| {
            std.Thread.yield() catch std.atomic.spinLoopHint();
        }
        try std.testing.expect(!headless_interrupt.cancel_requested.load(.seq_cst));
        _ = std.c.raise(std.posix.SIG.INT);
        try std.testing.expect(headless_interrupt.cancel_requested.load(.seq_cst));
        next.deinit();
    }
    try std.testing.expect(!state.failed.load(.seq_cst));
}

test "reirin ask auto mode applies automatic clear and caution without a prompt" {
    const FakeClassifier = struct {
        calls: usize = 0,
        decision: permission_auto_classifier.Decision = .clear,

        fn classify(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            _: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.calls += 1;
            return .{ .valid = .{
                .risk = if (self.decision == .clear) .low else .high,
                .decision = self.decision,
                .rationale = try alloc.dupe(u8, "test automatic review"),
            } };
        }
    };

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = try AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), "/tmp/workspace");
    defer ctx.deinit();
    var fake = FakeClassifier{ .decision = .clear };
    ctx.session_host.state.auto_classifier = permission_auto_classifier.Classifier.withOverride(
        @ptrCast(&fake),
        FakeClassifier.classify,
    );

    const direct_call: ToolCall = .{
        .id = "direct",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
    };
    var direct_review = TestReviewTurn.init("Inspect the workspace.", direct_call);
    const direct = try requestToolPermissionOutcomeWithRequest(&ctx, arena, direct_call, direct_review.context(), .auto, &.{}, null, null, &.{}, null);
    try std.testing.expectEqual(
        command_admission.ShellAuthorizationSource.auto_classifier,
        direct.execution_authority.?.run_command.shell_allowed.source,
    );
    try std.testing.expectEqual(@as(usize, 1), fake.calls);

    const accepted_call: ToolCall = .{
        .id = "accepted",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch accepted.txt\"}",
    };
    var accepted_review = TestReviewTurn.init("Create accepted.txt.", accepted_call);
    const accepted = try requestToolPermissionOutcomeWithRequest(&ctx, arena, accepted_call, accepted_review.context(), .auto, &.{}, null, null, &.{}, null);
    switch ((accepted.execution_authority orelse return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| try std.testing.expectEqual(
            command_admission.ShellAuthorizationSource.auto_classifier,
            authority.source,
        ),
    }
    try std.testing.expectEqual(@as(usize, 2), fake.calls);

    fake.decision = .caution;
    const check_call: ToolCall = .{
        .id = "check",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch check.txt\"}",
    };
    var check_review = TestReviewTurn.init("Check this command.", check_call);
    const blocked = try requestToolPermissionOutcomeWithRequest(&ctx, arena, check_call, check_review.context(), .auto, &.{}, null, null, &.{}, null);
    try std.testing.expectEqual(ToolPermissionDecision.deny, blocked.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_caution, blocked.denial_reason.?);
    try std.testing.expectEqual(@as(usize, 3), fake.calls);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
}

test "reirin ask terminal permission prompt approves, denies, notifies, and stays unavailable outside opted-in modes" {
    const FailingPrompt = struct {
        fn prompt(
            _: ?*anyopaque,
            _: ?*anyopaque,
            _: WriteFn,
            _: []const u8,
            _: ?*anyopaque,
            _: NotifyAttentionFn,
            _: i18n.Locale,
        ) !PermissionApprovalPromptResult {
            return error.PromptFailure;
        }
    };
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var prompt = TestPermissionPrompt{ .result = .approve };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
    deps.permission_approval_prompt = TestPermissionPrompt.prompt;
    var ctx = try AskContext.init(alloc, testConfig(), deps, "/tmp/workspace");
    defer ctx.deinit();
    ctx.session_host.state.active_turn_id = 42;
    var attention = AskAttentionCapture{};
    try ctx.session_host.state.lifecycle_runtime.registerAttentionRequired(.{
        .name = "capture",
        .ctx = &attention,
        .run = AskAttentionCapture.run,
    });
    ctx.session_host.state.lifecycle_view = ctx.session_host.state.lifecycle_runtime.freeze();

    const approved = try requestToolPermissionOutcome(&ctx, arena, .{
        .id = "approved",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch approved.txt\"}",
    }, .ask, &.{}, &.{});
    switch ((approved.execution_authority orelse return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| try std.testing.expectEqual(
            command_admission.ShellAuthorizationSource.interactive_once,
            authority.source,
        ),
    }
    try std.testing.expectEqual(@as(usize, 1), prompt.calls);
    try std.testing.expectEqual(@as(usize, 1), attention.calls);
    try std.testing.expectEqual(@as(u64, 42), attention.turn_id);
    try std.testing.expectEqual(@as(?hooks.AttentionKind, .permission), attention.kind);

    prompt.result = .deny;
    const denied = try requestToolPermissionOutcome(&ctx, arena, .{
        .id = "denied",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch denied.txt\"}",
    }, .ask, &.{}, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.deny, denied.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.user_denied, denied.denial_reason.?);
    try std.testing.expect(denied.execution_authority == null);
    try std.testing.expectEqual(@as(usize, 2), prompt.calls);
    try std.testing.expectEqual(@as(usize, 2), attention.calls);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);

    // An unavailable prompter blocks without notifying.
    prompt.result = .unavailable;
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestToolPermissionOutcome(&ctx, arena, .{
        .id = "unavailable",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch unavailable.txt\"}",
    }, .ask, &.{}, &.{}));
    try std.testing.expectEqual(@as(usize, 2), attention.calls);
    try std.testing.expectEqual(@as(usize, 3), prompt.calls);

    // Captured and quiet modes bypass the prompter unless explicitly opted in.
    prompt.result = .approve;
    ctx.output_mode = .json;
    stderr_capture.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestToolPermissionOutcome(&ctx, arena, .{
        .id = "captured",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch captured.txt\"}",
    }, .ask, &.{}, &.{}));
    try std.testing.expectEqual(@as(usize, 3), prompt.calls);
    try std.testing.expectEqual(@as(usize, 1), ctx.tool_call_records.items.len);
    try std.testing.expectEqualStrings("shell", ctx.tool_call_records.items[0].name);
    try std.testing.expectEqualStrings("error", ctx.tool_call_records.items[0].status);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "noninteractive_permission_prompt_unavailable") != null);

    stderr_capture.bytes.clearRetainingCapacity();
    ctx.output_mode = .quiet;
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestToolPermissionOutcome(&ctx, arena, .{
        .id = "quiet",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch quiet.txt\"}",
    }, .ask, &.{}, &.{}));
    try std.testing.expectEqual(@as(usize, 3), prompt.calls);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "noninteractive_permission_prompt_unavailable") != null);

    // With --prompt-permissions and a TTY stdin the same modes use the prompter.
    ctx.prompt_permissions = true;
    ctx.deps.stdin_is_tty = TestTty.yes;
    ctx.output_mode = .json;
    stderr_capture.bytes.clearRetainingCapacity();
    const captured_approved = try requestToolPermissionOutcome(&ctx, arena, .{
        .id = "captured-approved",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch captured-approved.txt\"}",
    }, .ask, &.{}, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, captured_approved.decision);
    try std.testing.expectEqual(@as(usize, 4), prompt.calls);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "Approve? [y/N]") != null);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);

    prompt.result = .deny;
    ctx.output_mode = .quiet;
    const quiet_denied = try requestToolPermissionOutcome(&ctx, arena, .{
        .id = "quiet-denied",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch quiet-denied.txt\"}",
    }, .ask, &.{}, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.deny, quiet_denied.decision);
    try std.testing.expectEqual(@as(usize, 5), prompt.calls);

    ctx.deps.stdin_is_tty = TestTty.no;
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestToolPermissionOutcome(&ctx, arena, .{
        .id = "quiet-non-tty",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch quiet-non-tty.txt\"}",
    }, .ask, &.{}, &.{}));
    try std.testing.expectEqual(@as(usize, 5), prompt.calls);
    ctx.deps.stdin_is_tty = TestTty.yes;

    // A failing prompt hook propagates its error instead of reporting unavailability.
    ctx.deps.permission_approval_prompt = FailingPrompt.prompt;
    stderr_capture.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.PromptFailure, requestToolPermissionOutcome(&ctx, arena, .{
        .id = "prompt-failure",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch prompt-failure.txt\"}",
    }, .ask, &.{}, &.{}));
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "noninteractive_permission_prompt_unavailable") == null);
}

test "reirin ask permission prompt policy requires explicit captured-mode opt in and TTY stdin" {
    const Case = struct {
        output_mode: OutputMode,
        prompt_permissions: bool,
        stdin_is_tty: bool,
        expected: bool,
    };
    const cases = [_]Case{
        .{ .output_mode = .raw, .prompt_permissions = false, .stdin_is_tty = false, .expected = true },
        .{ .output_mode = .terminal, .prompt_permissions = false, .stdin_is_tty = false, .expected = true },
        .{ .output_mode = .terminal_no_color, .prompt_permissions = false, .stdin_is_tty = false, .expected = true },
        .{ .output_mode = .json, .prompt_permissions = false, .stdin_is_tty = true, .expected = false },
        .{ .output_mode = .quiet, .prompt_permissions = false, .stdin_is_tty = true, .expected = false },
        .{ .output_mode = .json, .prompt_permissions = true, .stdin_is_tty = false, .expected = false },
        .{ .output_mode = .quiet, .prompt_permissions = true, .stdin_is_tty = false, .expected = false },
        .{ .output_mode = .json, .prompt_permissions = true, .stdin_is_tty = true, .expected = true },
        .{ .output_mode = .quiet, .prompt_permissions = true, .stdin_is_tty = true, .expected = true },
    };

    for (cases) |case| {
        try std.testing.expectEqual(
            case.expected,
            cliPermissionPromptAllowed(
                case.output_mode,
                case.prompt_permissions,
                case.stdin_is_tty,
            ),
        );
    }
}

test "reirin ask prepared file mutation callback preserves terminal permission prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var prompt = TestPermissionPrompt{ .result = .approve };
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup);
    deps.permission_approval_prompt_ctx = @ptrCast(&prompt);
    deps.permission_approval_prompt = TestPermissionPrompt.prompt;
    var ctx = try AskContext.init(alloc, testConfig(), deps, workspace);
    defer ctx.deinit();

    const target_path = try std.fs.path.join(arena, &.{ external, "desktop-test.txt" });
    const call: ToolCall = .{
        .id = "external-write",
        .name = "write_file",
        .arguments_json = try std.fmt.allocPrint(
            arena,
            "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
            .{target_path},
        ),
    };
    var prepared = switch (try tool_admission.prepareFileMutationCall(arena, call, .{
        .tool_registry = ctx.toolRegistry(),
        .workspace_root = workspace,
    })) {
        .tool_failure => return error.TestExpectedPreparedFileMutation,
        .not_file_mutation => return error.TestExpectedPreparedFileMutation,
        .prepared => |value| value,
    };
    defer prepared.deinit(arena);
    const runtime_deps = agentRuntimeDeps(&ctx);
    const callback = runtime_deps.request_prepared_file_mutation_permission orelse
        return error.TestExpectedPreparedFileMutationCallback;
    var review_turn = TestReviewTurn.init("Approve this prepared mutation.", call);
    const accepted = try callback(
        runtime_deps.ctx,
        arena,
        call,
        &prepared,
        review_turn.context(),
        .ask,
        &.{},
        null,
        &.{},
    );

    try std.testing.expectEqual(@as(usize, 1), prompt.calls);
    try std.testing.expectEqual(ToolPermissionDecision.once, accepted.decision);
    const authorization = switch (accepted.execution_authority orelse return error.TestExpectedEqual) {
        .file_mutation => |authorization| authorization,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expectEqualStrings(target_path, authorization.input.path());
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "Approve? [y/N]") != null);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
}

test "reirin ask auto mode uses automatic allow for external prepared file mutation" {
    const FakeClassifier = struct {
        calls: usize = 0,
        root_text: []const u8 = "",

        fn classify(
            raw_ctx: *anyopaque,
            alloc: Allocator,
            request: permission_auto_classifier.ReviewRequest,
        ) anyerror!permission_auto_classifier.ParseOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.calls += 1;
            self.root_text = request.review_turn.trusted_root_context;
            try std.testing.expect(request.targets.len >= 1);
            const file = switch (request.action) {
                .file_mutation => |value| value,
                else => return error.TestExpectedEqual,
            };
            try std.testing.expectEqualStrings("write_file", file.tool_name);
            return .{ .valid = .{
                .risk = .medium,
                .decision = .clear,
                .rationale = try alloc.dupe(u8, "test automatic review"),
            } };
        }
    };

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = try AskContext.init(alloc, testConfig(), testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup), workspace);
    defer ctx.deinit();
    var fake = FakeClassifier{};
    ctx.session_host.state.auto_classifier = permission_auto_classifier.Classifier.withOverride(
        @ptrCast(&fake),
        FakeClassifier.classify,
    );

    const target_path = try std.fs.path.join(arena, &.{ external, "desktop-test.txt" });
    const arguments_json = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"{s}\",\"content\":\"hello\\n\"}}",
        .{target_path},
    );
    const call: ToolCall = .{
        .id = "external-write",
        .name = "write_file",
        .arguments_json = arguments_json,
    };
    var review_turn = TestReviewTurn.init("Write hello to desktop-test.txt.", call);
    const accepted = try requestToolPermissionOutcomeWithRequest(&ctx, arena, call, review_turn.context(), .auto, &.{}, null, null, &.{}, null);

    try std.testing.expectEqual(@as(usize, 0), fake.calls);
    try std.testing.expectEqualStrings("", fake.root_text);
    try std.testing.expectEqual(ToolPermissionDecision.once, accepted.decision);
    const authorization = switch (accepted.execution_authority orelse return error.TestExpectedEqual) {
        .file_mutation => |authorization| authorization,
        else => return error.TestExpectedEqual,
    };
    try std.testing.expectEqualStrings(target_path, authorization.input.path());
}

test "reirin ask preserves CLI headless blocker diagnostics" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = try AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        workspace,
    );
    defer ctx.deinit();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    ctx.session_host.state.permission_rules = try permissions.ownedRuleSet(alloc, "bash", "touch configured.txt", .ask);
    const configured_rule_ask = ToolCall{
        .id = "configured-rule-ask",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}",
    };
    const configured_label = try tool_presentation.formatPlainAction(arena, .{ .locale = .en, .tool_registry = ctx.toolRegistry(), .call = configured_rule_ask });
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestToolPermissionOutcome(
        &ctx,
        arena,
        configured_rule_ask,
        .ask,
        &.{},
        &.{},
    ));
    const expected_configured_stderr = try std.fmt.allocPrint(
        arena,
        "reirin ask: permission required by configured rule\n" ++
            "reirin ask: blocked action: {s}\n" ++
            "reirin ask: reason=noninteractive_permission_prompt_unavailable\n" ++
            "reirin ask: rerun in the interactive shell to approve this action, or add a narrow matching permission rule before retrying\n",
        .{configured_label},
    );
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
    try std.testing.expectEqualStrings(expected_configured_stderr, stderr_capture.bytes.items);

    ctx.session_host.state.permission_rules.deinit(alloc);
    ctx.session_host.state.permission_rules = .{};
    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestToolPermissionOutcome(
        &ctx,
        arena,
        .{ .id = "direct", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}" },
        .ask,
        &.{},
        &.{},
    ));
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "noninteractive_permission_prompt_unavailable") != null);
    stderr_capture.bytes.clearRetainingCapacity();

    const approval_required = ToolCall{
        .id = "approval-required",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch approval.txt\"}",
    };
    const approval_label = try tool_presentation.formatPlainAction(arena, .{ .locale = .en, .tool_registry = ctx.toolRegistry(), .call = approval_required });
    try std.testing.expectError(error.NonInteractivePermissionRequired, requestToolPermissionOutcome(
        &ctx,
        arena,
        approval_required,
        .ask,
        &.{},
        &.{},
    ));
    const expected_approval_stderr = try std.fmt.allocPrint(
        arena,
        "reirin ask: permission required for tool execution in noninteractive mode\n" ++
            "reirin ask: blocked action: {s}\n" ++
            "reirin ask: reason=noninteractive_permission_prompt_unavailable\n" ++
            "reirin ask: rerun with --auto to review this exact action automatically, or use the interactive shell to approve it\n",
        .{approval_label},
    );
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
    try std.testing.expectEqualStrings(expected_approval_stderr, stderr_capture.bytes.items);

    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();

    const auto_approval = try requestToolPermissionOutcome(
        &ctx,
        arena,
        approval_required,
        .auto,
        &.{},
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.deny, auto_approval.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, auto_approval.denial_reason.?);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);

    stdout_capture.bytes.clearRetainingCapacity();
    stderr_capture.bytes.clearRetainingCapacity();

    const default_safe_web_search = try requestToolPermissionOutcome(
        &ctx,
        arena,
        .{
            .id = "web-search-default",
            .name = "web_search",
            .arguments_json = "{\"query\":\"current news\"}",
        },
        .auto,
        &.{},
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.once, default_safe_web_search.decision);
    try std.testing.expect(default_safe_web_search.execution_authority != null);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);

    ctx.session_host.state.permission_rules = try permissions.ownedRuleSet(alloc, "bash", "touch *", .allow);
    const configured_allow = try requestToolPermissionOutcome(&ctx, arena, .{
        .id = "configured-allow",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured-allow.txt\"}",
    }, .ask, &.{}, &.{});
    switch ((configured_allow.execution_authority orelse return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| try std.testing.expectEqual(command_admission.ShellAuthorizationSource.configured_rule, authority.source),
    }
}

test "runWithDeps projects exec-only terminal without saved capability and skips session stores for no-save" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        args: []const [:0]const u8,
        store_calls: usize,
    }{
        .{ .args = &.{"hello"}, .store_calls = 1 },
        .{ .args = &.{ "--no-save", "hello" }, .store_calls = 0 },
    };
    for (cases) |case| {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);

        test_initialize_session_store_calls = 0;
        var deps = testSearchRunDeps(&stdout_capture, &stderr_capture);
        deps.initialize_session_stores = testCountSessionStores;

        const exit_code = try runWithDeps(alloc, case.args, testSearchConfig(), deps);

        try std.testing.expectEqual(@as(u8, 0), exit_code);
        try std.testing.expectEqualStrings("assistant text", stdout_capture.bytes.items);
        try std.testing.expectEqual(case.store_calls, test_initialize_session_store_calls);
    }
}

test "runWithDeps owns ask runtime and inherits its environment in process" {
    const Probe = struct {
        fn inherit(map: *const std.process.Environ.Map, observed: *bool) void {
            observed.* = io_mod.environMap() == map and
                std.mem.eql(u8, io_mod.getenv("ASK_SESSION_TOKEN") orelse "", "captured") and
                map.get("HOME") == null and
                io_mod.getenv("ASK_OUTER_ONLY") == null;
        }

        fn process(agent: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, config: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
            const ctx: *AskContext = @ptrCast(@alignCast(deps.ctx));
            const state = &ctx.session_host.state;
            try std.testing.expect(agent == &state.session.agent);
            try std.testing.expect(deps.usage == &state.session.usage);
            try std.testing.expect(config.cancel_flag == ctx.cancelFlag());
            try std.testing.expect(state.store == null);
            try std.testing.expect(state.writable == null);
            const tools = ctx.toolContext();
            try std.testing.expect(tools.worker == &state.worker);
            try std.testing.expect(tools.session == &state.session);

            const map = ctx.session_host.environment.map();
            try std.testing.expect(io_mod.environMap() == map);
            var observed = false;
            const thread = try io_mod.spawnThread(.{}, inherit, .{ map, &observed });
            thread.join();
            try std.testing.expect(observed);
            try testProcessQueuedPrompt(agent, deps, presentation, lifecycle, config, job);
        }
    };

    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.environ.put("ASK_OUTER_ONLY", "not-inherited");
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("ASK_SESSION_TOKEN", "captured");
    var environment_scope = io_mod.bindEnvironment(&environment);
    defer environment_scope.deinit();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--no-save", "hello" },
        testConfig(),
        testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, Probe.process),
    );
    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqualStrings("assistant text", stdout_capture.bytes.items);
    try std.testing.expect(io_mod.environMap() == &environment);
}

test "runWithDeps adds reply style guidance only for an explicit setting or flag" {
    const Fixture = struct {
        var configured_style: ?output_style.Style = null;
        var expected_prompt: []const u8 = "";

        fn startup(alloc: Allocator, limit: usize) !startup_config.StartupState {
            var state = try testPresentKeyStartup(alloc, limit);
            state.output_style = configured_style orelse .result_first;
            state.output_style_explicit = configured_style != null;
            return state;
        }

        fn stylePrompt(style: output_style.Style) []const u8 {
            return style.id();
        }

        fn process(agent: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, presentation: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, cfg: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
            try std.testing.expectEqualStrings(expected_prompt, cfg.output_style_prompt);
            try testProcessQueuedPrompt(agent, deps, presentation, lifecycle, cfg, job);
        }
    };

    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var cfg = testConfig();
    cfg.prompt_policy.output_style_prompt_fn = Fixture.stylePrompt;
    const plain_args: []const [:0]const u8 = &.{ "--no-save", "hello" };
    const cases = [_]struct { settings: ?output_style.Style, args: []const [:0]const u8, expected: []const u8 }{
        .{ .settings = null, .args = plain_args, .expected = "" },
        .{ .settings = .result_first, .args = plain_args, .expected = "result_first" },
        .{ .settings = .explain, .args = plain_args, .expected = "explain" },
        .{ .settings = null, .args = &.{ "--no-save", "--reply-style", "result_first", "hello" }, .expected = "result_first" },
        .{ .settings = .explain, .args = &.{ "--no-save", "--reply-style=compare", "hello" }, .expected = "compare" },
    };
    for (cases) |case| {
        Fixture.configured_style = case.settings;
        Fixture.expected_prompt = case.expected;
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, Fixture.startup);
        deps.process_queued_prompt = Fixture.process;
        try std.testing.expectEqual(@as(u8, 0), try runWithDeps(alloc, case.args, cfg, deps));
    }
}

test "runWithDeps preserves separate resolved ask notification gates" {
    const Fixture = struct {
        var expected_turn_end: bool = false;
        var expected_attention_required: bool = false;

        fn startup(alloc: Allocator, limit: usize) !startup_config.StartupState {
            var state = try testPresentKeyStartup(alloc, limit);
            const preferences = startup_config.resolveNotificationPreferences(&.{
                .notification_turn_end = expected_turn_end,
                .notification_attention_required = expected_attention_required,
            });
            state.notification_turn_end = preferences.turn_end;
            state.notification_attention_required = preferences.attention_required;
            state.notification_max = preferences.max;
            return state;
        }

        fn process(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, _: ?agent_runtime.SemanticPresentationSink, lifecycle: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
            var turn_end = false;
            for (lifecycle.view.post_turn_end_handlers) |handler| {
                if (std.mem.eql(u8, handler.hook.name, "reirin.sound.turn_end")) turn_end = true;
            }
            var attention_required = false;
            for (lifecycle.view.attention_required_handlers) |handler| {
                if (std.mem.eql(u8, handler.hook.name, "reirin.sound.attention_required")) attention_required = true;
            }
            try std.testing.expectEqual(expected_turn_end, turn_end);
            try std.testing.expectEqual(expected_attention_required, attention_required);
            try testPushAssistantText(deps, "sound routing");
        }
    };
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const cases = [_]struct { turn_end: bool, attention_required: bool }{
        .{ .turn_end = false, .attention_required = true },
        .{ .turn_end = true, .attention_required = false },
        .{ .turn_end = true, .attention_required = true },
        .{ .turn_end = false, .attention_required = false },
    };
    for (cases) |case| {
        Fixture.expected_turn_end = case.turn_end;
        Fixture.expected_attention_required = case.attention_required;
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, Fixture.startup);
        deps.process_queued_prompt = Fixture.process;
        const exit_code = try runWithDeps(alloc, &.{ "--no-save", "hello" }, testConfig(), deps);
        try std.testing.expectEqual(@as(u8, 0), exit_code);
        try std.testing.expectEqualStrings("sound routing", stdout_capture.bytes.items);
    }
}

test "runWithDeps retains full terminal projection with saved capability" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var lease: test_env.LeaseHome = undefined;
    try lease.install(alloc);
    defer lease.deinit(alloc);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testPresentKeySavedStartup,
    );
    deps.initialize_session_stores = initializeSessionStoresDefault;
    deps.process_queued_prompt = testProcessQueuedPromptChecksFullTerminal;

    const exit_code = try runWithDeps(alloc, &.{"hello"}, testConfig(), deps);

    try std.testing.expectEqual(@as(u8, 0), exit_code);
    try std.testing.expectEqualStrings("assistant text", stdout_capture.bytes.items);
}

test "exec-only terminal projection propagates view allocation failure" {
    var failing = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    try std.testing.expectError(
        error.OutOfMemory,
        buildAskGatewayToolProjection(
            failing.allocator(),
            test_mode_registry,
            builtin_tools.advertisement_set,
            "inspect",
            .{},
            false,
        ),
    );
}

fn testAskDurableState(
    alloc: Allocator,
    workspace: []const u8,
    id: []const u8,
) !session_codec.DurableSessionState {
    return .{
        .id = try mem_utils.dupe(alloc, id),
        .origin_workspace_root = try mem_utils.dupe(alloc, workspace),
        .workspace_root = try mem_utils.dupe(alloc, workspace),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .preferences = .{
            .provider = model_provider.ProviderId.boundForTest("local"),
            .model = try mem_utils.dupe(alloc, "model"),
            .effort = .auto,
            .fast_mode = false,
        },
        .history = try alloc.alloc(HistoryTurn, 0),
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
}

test "reirin ask renders one-off resume denial in text and JSON modes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        args: []const [:0]const u8,
        json: bool,
    }{
        .{
            .args = &.{ "--resume-id", "one-off-child", "continue" },
            .json = false,
        },
        .{
            .args = &.{ "--json", "--resume-id", "one-off-child", "continue" },
            .json = true,
        },
    };
    for (cases) |case| {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var deps = testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeySavedStartup,
        );
        deps.initialize_session_stores = testInitializeSessionStoresOneOffDenied;

        const exit_code = try runWithDeps(alloc, case.args, testConfig(), deps);

        try std.testing.expectEqual(@as(u8, 1), exit_code);
        if (case.json) {
            var parsed = try std.json.parseFromSlice(
                std.json.Value,
                alloc,
                stdout_capture.bytes.items,
                .{},
            );
            defer parsed.deinit();
            try std.testing.expectEqualStrings(
                "OneOffSessionNotResumable",
                parsed.value.object.get("error").?.string,
            );
            try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
        } else {
            try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
            try std.testing.expectEqualStrings(
                "reirin ask: subagent child sessions cannot be resumed directly; message the named agent from its parent session\n",
                stderr_capture.bytes.items,
            );
        }
    }
}

test "reirin ask explains a busy resumed session instead of the raw error name" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        args: []const [:0]const u8,
        expected: []const u8,
    }{
        .{ .args = &.{ "--resume-id", "busy-session", "continue" }, .expected = "reirin ask: another reirin process is using this session. A terminal that closed abruptly leaves it held by the reirin daemon for up to 5 minutes. To release it, resume it with `reirin --resume busy-session`, or run `reirin daemon stop` when the daemon is idle (`--force` cancels running work)\n" },
        .{ .args = &.{ "--language", "zh", "--resume-id", "busy-session", "continue" }, .expected = "reirin ask: 另一个 reirin 进程正在使用此会话。异常关闭的终端会让 reirin 守护进程继续占用该会话最多 5 分钟。要释放它，请使用 `reirin --resume busy-session` 恢复该会话，或在守护进程空闲时运行 `reirin daemon stop`（`--force` 会取消正在运行的任务）\n" },
    };
    for (cases) |case| {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeySavedStartup);
        deps.initialize_session_stores = testInitializeSessionStoresBusy;

        const exit_code = try runWithDeps(alloc, case.args, testConfig(), deps);

        try std.testing.expectEqual(@as(u8, 1), exit_code);
        try std.testing.expectEqualStrings("", stdout_capture.bytes.items);
        try std.testing.expectEqualStrings(case.expected, stderr_capture.bytes.items);
    }
}

fn expectAskSessionStoresUnavailable(ctx: *const AskContext) !void {
    try std.testing.expect(ctx.session_host.state.store == null);
    try std.testing.expect(ctx.session_host.state.writable == null);
    try std.testing.expect(ctx.session_host.state.subagent_host == null);
}

fn exerciseSavedAskSessionStoreAllocation(alloc: Allocator) !void {
    const setup_alloc = std.testing.allocator;
    var lease: test_env.LeaseHome = undefined;
    try lease.install(setup_alloc);
    defer lease.deinit(setup_alloc);
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(setup_alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(setup_alloc);
    const deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testPresentKeyStartup,
    );
    var ctx = AskContext.init(
        alloc,
        testConfig(),
        deps,
        lease.root,
    ) catch |err| switch (err) {
        error.OutOfMemory => return,
        else => return err,
    };
    defer ctx.deinit();
    ctx.session_host.state.session.setConversationLanguageFromUserMessage("persist this turn");

    ctx.initializeSessionStores() catch return;
}

test "saved ask allocation failures keep managed borrows owned" {
    try test_tier.requireSlow();
    const backing = std.testing.allocator;
    var counting = std.testing.FailingAllocator.init(backing, .{});
    try exerciseSavedAskSessionStoreAllocation(counting.allocator());

    for (0..counting.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            backing,
            .{ .fail_index = fail_index },
        );
        exerciseSavedAskSessionStoreAllocation(failing.allocator()) catch |err| {
            std.debug.print(
                "saved ask allocation fail_index={d} violated ownership: {s}\n",
                .{ fail_index, @errorName(err) },
            );
            return err;
        };
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(
            failing.allocated_bytes,
            failing.freed_bytes,
        );
    }
}

test "saved ask classifies unsafe store failure by request mode" {
    const alloc = std.testing.allocator;
    var lease: test_env.LeaseHome = undefined;
    try lease.install(alloc);
    defer lease.deinit(alloc);
    var blocker = try lease.tmp.dir.createFile(io_mod.getIo(), ".reirin", .{});
    blocker.close(io_mod.getIo());
    const workspace = lease.root;

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var fresh_ctx = try AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeyStartup,
        ),
        workspace,
    );
    defer fresh_ctx.deinit();

    try fresh_ctx.initializeSessionStores();

    try std.testing.expectEqualStrings(
        "reirin ask: warning: session persistence unavailable; error=SessionPathUnsafe; continuing without saving\n",
        stderr_capture.bytes.items,
    );
    try expectAskSessionStoresUnavailable(&fresh_ctx);

    stderr_capture.bytes.clearRetainingCapacity();
    var resume_ctx = try AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeyStartup,
        ),
        workspace,
    );
    defer resume_ctx.deinit();
    resume_ctx.session_host.state.requested_resume = .last;

    try std.testing.expectError(
        error.SessionPathUnsafe,
        resume_ctx.initializeSessionStores(),
    );

    try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
    try expectAskSessionStoresUnavailable(&resume_ctx);
}

test "saved ask propagates store allocation failure" {
    const setup_alloc = std.testing.allocator;
    var lease: test_env.LeaseHome = undefined;
    try lease.install(setup_alloc);
    defer lease.deinit(setup_alloc);
    const workspace = lease.root;

    var failing = std.testing.FailingAllocator.init(
        setup_alloc,
        .{},
    );
    const alloc = failing.allocator();
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(setup_alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(setup_alloc);
    var ctx = try AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeyStartup,
        ),
        workspace,
    );
    defer ctx.deinit();
    failing.fail_index = failing.alloc_index;

    try std.testing.expectError(
        error.OutOfMemory,
        ctx.initializeSessionStores(),
    );

    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
    try expectAskSessionStoresUnavailable(&ctx);
}

test "headless ask overwrites session usage from latest completion" {
    // Usage reporting touches only the write mutex and occupancy counters;
    // no session directory or durable history is involved in this transition.
    var ctx: AskContext = undefined;
    ctx.session_host.state.session_write_mutex = .init;
    ctx.session_host.state.writable = @as(session_store.LoadedWritableSession, undefined);
    ctx.session_host.state.writable.?.state.total_input_tokens = 0;
    ctx.session_host.state.writable.?.state.total_output_tokens = 0;

    reportUsage(@ptrCast(&ctx), .{ .input_tokens = 100, .output_tokens = 20 });
    reportUsage(@ptrCast(&ctx), .{ .input_tokens = 107, .output_tokens = 23 });
    try std.testing.expectEqual(@as(u64, 107), ctx.session_host.state.writable.?.state.total_input_tokens);
    try std.testing.expectEqual(@as(u64, 23), ctx.session_host.state.writable.?.state.total_output_tokens);

    reportUsage(@ptrCast(&ctx), .{ .input_tokens = null, .output_tokens = 24 });
    try std.testing.expectEqual(@as(u64, 107), ctx.session_host.state.writable.?.state.total_input_tokens);
    try std.testing.expectEqual(@as(u64, 24), ctx.session_host.state.writable.?.state.total_output_tokens);
    ctx.session_host.state.writable = null;
    reportUsage(@ptrCast(&ctx), .{ .input_tokens = 999, .output_tokens = 999 });
    try std.testing.expect(ctx.session_host.state.writable == null);
}

test "saved ask settles profile publication before persistence teardown" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var lease: test_env.LeaseHome = undefined;
    try lease.install(alloc);
    defer lease.deinit(alloc);
    const home = lease.home;
    const workspace = lease.root;

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = try AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeyStartup,
        ),
        workspace,
    );
    var ctx_live = true;
    defer if (ctx_live) ctx.deinit();
    ctx.session_host.state.seed_model = "model";
    try ctx.initializeSessionStores();
    _ = agentRuntimeDeps(&ctx);

    const PublicationProbe = struct {
        allow_generation: bool = false,
        successful_generations: usize = 0,

        fn publish(
            raw: *anyopaque,
            event: usage_report.ProfileEvent,
        ) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .generation => {
                    if (!self.allow_generation) {
                        return error.InjectedPublicationFailure;
                    }
                    self.successful_generations += 1;
                },
                .pending, .incident => {},
            }
        }
    };
    var publication: PublicationProbe = .{};
    ctx.session_host.state.session.usage.configurePublicationSink(.{
        .context = &publication,
        .allocator = alloc,
        .publish = PublicationProbe.publish,
    });

    const generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV";
    const sequence = try ctx.session_host.state.session.usage.reserveInvocation(.general);
    try ctx.session_host.state.session.usage.finishObservedInvocation(
        alloc,
        sequence,
        1,
        .observed_generation,
        generation_id,
        "https://ai-gateway.vercel.sh",
        null,
    );
    try ctx.session_host.state.session.usage.applyGeneration(alloc, .general, .{
        .id = generation_id,
        .created_at_ms = 1,
        .model = "provider/model",
        .total_cost = 0.25,
        .input_tokens = 10,
        .output_tokens = 2,
        .cache_read_tokens = 1,
        .cache_write_tokens = 0,
        .reasoning_tokens = 1,
        .billable_web_search_calls = 0,
    });
    var pending = try ctx.session_host.state.session.usage.snapshot(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), pending.pending.len);
    try std.testing.expectEqual(@as(usize, 1), pending.publication_backlog.len);

    publication.allow_generation = true;
    ctx.deinit();
    ctx_live = false;
    try std.testing.expectEqual(@as(usize, 1), publication.successful_generations);

    var store = try session_store.Store.initFromHome(alloc, home, workspace);
    defer store.deinit(alloc);
    var resumed = try store.resumeTargetForWrite(
        alloc,
        .last,
        workspace,
        .{},
    );
    defer resumed.deinit(alloc);
    const usage = resumed.state.usage orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(session_usage.Availability.complete, usage.billing);
    try std.testing.expectEqual(@as(usize, 0), usage.pending.len);
    try std.testing.expectEqual(@as(usize, 0), usage.publication_backlog.len);
    try std.testing.expectEqual(@as(u64, 10), usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 2), usage.output_tokens);
}

test "parse options trims stdin fallback and rejects model-unsafe prompt text" {
    const alloc = std.testing.allocator;
    var options = try parseOptionsWithStdin(alloc, &.{}, .{ .bytes = " \n prompt from stdin \t" });
    defer options.deinit(alloc);
    try std.testing.expectEqualStrings("prompt from stdin", options.prompt);

    try std.testing.expectError(
        error.InvalidPromptText,
        parseOptionsWithStdin(alloc, &.{"bad\x00prompt"}, .tty),
    );
    try std.testing.expectError(
        error.InvalidPromptText,
        parseOptionsWithStdin(alloc, &.{}, .{ .bytes = "bad\xffprompt" }),
    );
}

test "parse options validates resume ids, recovery continuation, and no-save conflicts" {
    const alloc = std.testing.allocator;
    var exact = try parseOptionsWithStdin(alloc, &.{ "--resume-id", "last", "continue" }, .tty);
    defer exact.deinit(alloc);
    switch (exact.resume_target.?) {
        .last => return error.TestExpectedExactResumeId,
        .id => |id| try std.testing.expectEqualStrings("last", id),
    }
    try std.testing.expectEqualStrings("continue", exact.prompt);

    var recovery = try parseOptionsWithStdin(alloc, &.{ "--resume-id", "saved-session", "--continue-recovery" }, .tty);
    defer recovery.deinit(alloc);
    try std.testing.expect(recovery.continue_recovery);
    try std.testing.expectEqual(@as(usize, 0), recovery.prompt.len);

    const rejected = [_]struct { args: []const [:0]const u8, err: anyerror }{
        .{ .args = &.{"--continue-recovery"}, .err = error.InvalidAskArgs },
        .{ .args = &.{ "--resume", "last", "--continue-recovery", "new prompt" }, .err = error.InvalidAskArgs },
        .{ .args = &.{ "--resume", "last", "--resume-id", "saved-session", "continue" }, .err = error.InvalidAskArgs },
        .{ .args = &.{ "--no-save", "--resume", "last", "continue" }, .err = error.NoSaveResumeConflict },
        .{ .args = &.{ "--resume-id", "saved-session", "--no-save", "continue" }, .err = error.NoSaveResumeConflict },
    };
    for (rejected) |case| {
        try std.testing.expectError(case.err, parseOptionsWithStdin(alloc, case.args, .tty));
    }
}

test "reirin ask text and JSON share the selected auth failure facts" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--no-save", "hello" },
        testConfig(),
        testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, testProcessQueuedPromptUnauthorized),
    );

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "HTTP 401") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("exit_code").?.integer);
    try std.testing.expect(std.mem.find(u8, parsed.value.object.get("output").?.string, "HTTP 401") != null);
    const auth_failure = parsed.value.object.get("auth_failure").?.object;
    try std.testing.expectEqualStrings("configured provider", auth_failure.get("source").?.string);
    try std.testing.expectEqualStrings("http_unauthorized", auth_failure.get("reason").?.string);
    try std.testing.expectEqual(@as(i64, 401), auth_failure.get("http_status").?.integer);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "secret-key") == null);
    try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "secret-key") == null);
    try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "\x1b") == null);
}

test "reirin ask renders shared HTTP errors locally and keeps JSON chrome in English" {
    const Process = struct {
        fn run(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, _: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, _: worker_runtime.QueuedPrompt) !void {
            _ = try deps.push_http_error(
                deps.ctx,
                std.testing.allocator,
                .forbidden,
                "{\"error\":{\"provider\":\"wafer\",\"code\":\"provider_error\",\"message\":\"API_KEY=abcdefghijklmnop\"}}",
                null,
                null,
            );
        }
    };
    const alloc = std.testing.allocator;
    const cases = [_]struct { flag: [:0]const u8, locale: i18n.Locale }{
        .{ .flag = "--language=en", .locale = .en },
        .{ .flag = "--language=zh", .locale = .zh },
        .{ .flag = "--language=ja", .locale = .ja },
    };
    const messages = @import("../i18n/messages/app_runtime.zig");
    for (cases) |case| {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        const exit_code = try runWithDeps(
            alloc,
            &.{ "--json", "--no-save", case.flag, "hello" },
            testConfig(),
            testPromptRunDepsWithProcess(&stdout_capture, &stderr_capture, Process.run),
        );
        try std.testing.expectEqual(@as(u8, 1), exit_code);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
        defer parsed.deinit();
        const output = parsed.value.object.get("output").?.string;
        try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, messages.text(case.locale, .api_access_denied)) != null);
        try std.testing.expect(std.mem.startsWith(u8, output, messages.text(.en, .api_access_denied)));
        for ([_][]const u8{ stderr_capture.bytes.items, output }) |diagnostic| {
            for ([_][]const u8{ "HTTP 403", "wafer", "provider_error" }) |fact| {
                try std.testing.expect(std.mem.find(u8, diagnostic, fact) != null);
            }
        }
        try std.testing.expect(std.mem.find(u8, stdout_capture.bytes.items, "abcdefghijklmnop") == null);
        try std.testing.expect(std.mem.find(u8, stderr_capture.bytes.items, "abcdefghijklmnop") == null);
    }
}

test "saved API key 401 discards the fresh pristine session" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var lease: test_env.LeaseHome = undefined;
    try lease.install(alloc);
    defer lease.deinit(alloc);
    const home = lease.home;

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testPresentKeySavedStartup,
    );
    deps.process_queued_prompt = testProcessQueuedPromptUnauthorized;
    deps.initialize_session_stores = initializeSessionStoresDefault;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "hello" },
        testConfig(),
        deps,
    );
    try std.testing.expectEqual(@as(u8, 1), exit_code);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        stdout_capture.bytes.items,
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "",
        parsed.value.object.get("session_id").?.string,
    );
    try std.testing.expectEqual(@as(i64, 0), parsed.value.object.get("steps").?.integer);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("tool_calls").?.array.items.len);
    try std.testing.expect(parsed.value.object.get("auth_failure") != null);

    var store = try session_store.Store.initFromHome(alloc, home, "/tmp/reirin-test");
    defer store.deinit(alloc);
    var sessions = try store.list(alloc);
    defer {
        for (sessions.items) |*summary| summary.deinit(alloc);
        sessions.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 0), sessions.items.len);
    try std.testing.expectError(
        error.NoSavedSessions,
        store.resumeTargetForWrite(alloc, .last, "/tmp/reirin-test", .{}),
    );
}

test "saved failures retain ineligible session lifecycles" {
    try test_tier.requireSlow();
    const Case = struct {
        kind: enum { resumed, committed_history, tool_started, generic_failure },
        process: ProcessQueuedPromptFn,
        expected_history_len: usize,
        expected_steps: usize,
    };
    const cases = [_]Case{
        .{
            .kind = .resumed,
            .process = testProcessQueuedPromptUnauthorized,
            .expected_history_len = 0,
            .expected_steps = 0,
        },
        .{
            .kind = .committed_history,
            .process = testProcessQueuedPromptUnauthorizedThenHistory,
            .expected_history_len = 1,
            .expected_steps = 0,
        },
        .{
            .kind = .tool_started,
            .process = testProcessQueuedPromptToolThenUnauthorized,
            .expected_history_len = 0,
            .expected_steps = 1,
        },
        .{
            .kind = .generic_failure,
            .process = testProcessQueuedPromptHttp413,
            .expected_history_len = 0,
            .expected_steps = 0,
        },
    };

    const alloc = std.testing.allocator;
    for (cases) |case| {
        var lease: test_env.LeaseHome = undefined;
        try lease.install(alloc);
        defer lease.deinit(alloc);
        const home = lease.home;

        if (case.kind == .resumed) {
            var seed_store = try session_store.Store.initFromHome(
                alloc,
                home,
                "/tmp/reirin-test",
            );
            defer seed_store.deinit(alloc);
            var seed_state = try testAskDurableState(
                alloc,
                "/tmp/reirin-test",
                "cli-protected-resume",
            );
            defer seed_state.deinit(alloc);
            var seed = try seed_store.startWritableSession(alloc, seed_state);
            seed.deinit(alloc);
        }

        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var probe = DiscardProbe{ .disposition = .indeterminate };
        var deps = testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeySavedStartup,
        );
        deps.initialize_session_stores = initializeSessionStoresDefault;
        deps.process_queued_prompt = case.process;
        deps.discard_pristine_session_ctx = &probe;
        deps.discard_pristine_session = DiscardProbe.run;
        const args: []const [:0]const u8 = switch (case.kind) {
            .resumed => &.{ "--json", "--resume-id", "cli-protected-resume", "hello" },
            .committed_history, .tool_started, .generic_failure => &.{ "--json", "hello" },
        };

        const exit_code = try runWithDeps(alloc, args, testConfig(), deps);
        try std.testing.expectEqual(@as(u8, 1), exit_code);
        try std.testing.expectEqual(@as(usize, 0), probe.calls);
        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            alloc,
            stdout_capture.bytes.items,
            .{},
        );
        defer parsed.deinit();
        const session_id = parsed.value.object.get("session_id").?.string;
        try std.testing.expect(session_id.len > 0);
        try std.testing.expectEqual(
            @as(i64, @intCast(case.expected_steps)),
            parsed.value.object.get("steps").?.integer,
        );

        var store = try session_store.Store.initFromHome(
            alloc,
            home,
            "/tmp/reirin-test",
        );
        defer store.deinit(alloc);
        var loaded = try store.loadReadOnly(alloc, session_id);
        defer loaded.deinit(alloc);
        try std.testing.expectEqual(case.expected_history_len, loaded.history.len);
    }
}

test "saved auth fact followed by a prompt error retains the session" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var lease: test_env.LeaseHome = undefined;
    try lease.install(alloc);
    defer lease.deinit(alloc);
    const home = lease.home;

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var probe = DiscardProbe{ .disposition = .discarded };
    var deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testPresentKeySavedStartup,
    );
    deps.initialize_session_stores = initializeSessionStoresDefault;
    deps.process_queued_prompt = testProcessQueuedPromptUnauthorizedThenError;
    deps.discard_pristine_session_ctx = &probe;
    deps.discard_pristine_session = DiscardProbe.run;

    try std.testing.expectError(
        error.InjectedPromptFailure,
        runWithDeps(alloc, &.{"hello"}, testConfig(), deps),
    );
    try std.testing.expectEqual(@as(usize, 0), probe.calls);
    var store = try session_store.Store.initFromHome(alloc, home, "/tmp/reirin-test");
    defer store.deinit(alloc);
    var sessions = try store.list(alloc);
    defer {
        for (sessions.items) |*summary| summary.deinit(alloc);
        sessions.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 1), sessions.items.len);
}

test "indeterminate saved auth cleanup keeps the primary result and session id" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var lease: test_env.LeaseHome = undefined;
    try lease.install(alloc);
    defer lease.deinit(alloc);
    const home = lease.home;

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var probe = DiscardProbe{ .disposition = .indeterminate };
    var deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testPresentKeySavedStartup,
    );
    deps.initialize_session_stores = initializeSessionStoresDefault;
    deps.process_queued_prompt = testProcessQueuedPromptUnauthorized;
    deps.discard_pristine_session_ctx = &probe;
    deps.discard_pristine_session = DiscardProbe.run;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "hello" },
        testConfig(),
        deps,
    );
    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expect(probe.borrowers_detached);
    try std.testing.expectEqualStrings(
        "reirin ask: configured provider authentication failed  HTTP 401\n",
        stderr_capture.bytes.items,
    );
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        stdout_capture.bytes.items,
        .{},
    );
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("error") == null);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("exit_code").?.integer);
    try std.testing.expectEqualStrings(
        "configured provider authentication failed  HTTP 401\n",
        parsed.value.object.get("output").?.string,
    );
    const session_id = parsed.value.object.get("session_id").?.string;
    try std.testing.expect(session_id.len > 0);

    var store = try session_store.Store.initFromHome(alloc, home, "/tmp/reirin-test");
    defer store.deinit(alloc);
    var loaded = try store.loadReadOnly(alloc, session_id);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), loaded.history.len);
}

test "reirin ask JSON records rejected shell calls and runtime errors with stable identity" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var ctx = try AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
        .load_mcp_runtime = testNoMcpRuntime,
    }, root);
    defer ctx.deinit();
    ctx.output_mode = .json;

    captureToolExecutionError(&ctx, .{
        .call_allocator = alloc,
        .result_allocator = alloc,
        .call = .{
            .id = "shell-runtime-error",
            .name = "shell",
            .arguments_json = "{\"action\":\"interact\",\"session_id\":\"shell-missing\"}",
        },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = 4096,
    }, error.ExecutionNotFound);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    try recordToolCallRejected(@ptrCast(&ctx), arena_state.allocator(), .{
        .id = "shell-invalid-action",
        .name = "shell",
        .arguments_json = "{\"action\":\"unknown\"}",
    }, "Invalid shell action", null);
    try recordToolCallRejected(@ptrCast(&ctx), arena_state.allocator(), .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf secret\"}",
    }, "{\"error\":{\"type\":\"tool_permission_denied\"}}", "{\"kind\":\"command\"}");

    try std.testing.expectEqual(@as(usize, 3), ctx.tool_call_records.items.len);
    try std.testing.expectEqualStrings("error", ctx.tool_call_records.items[2].status);
    try std.testing.expectEqualStrings(
        "{\"kind\":\"command\"}",
        ctx.tool_call_records.items[2].command_result_json.?,
    );

    const records = try takeToolCallRecords(&ctx, alloc);
    const result = PromptRunResult{
        .exit_code = 1,
        .assistant_output = try alloc.dupe(u8, ""),
        .tool_calls = records,
    };
    defer result.deinit(alloc);
    const rendered = try renderFinalJsonResult(alloc, result);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();
    const record = parsed.value.object.get("tool_calls").?.array.items[0].object;
    const action = record.get("action") orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("interact", action.string);
    const failure = (record.get("error") orelse return error.TestExpectedEqual).object;
    try std.testing.expectEqualStrings("runtime_failed", failure.get("category").?.string);
    try std.testing.expectEqualStrings("ExecutionNotFound", failure.get("code").?.string);

    const rejected = parsed.value.object.get("tool_calls").?.array.items[1].object;
    try std.testing.expect(rejected.get("action") == null);
    const rejected_failure = (rejected.get("error") orelse
        return error.TestExpectedEqual).object;
    try std.testing.expectEqualStrings(
        "rejected",
        rejected_failure.get("category").?.string,
    );
    try std.testing.expectEqualStrings(
        "rejected",
        rejected_failure.get("code").?.string,
    );
}

test "shell diagnostic action projection accepts only known actions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct {
        arguments_json: []const u8,
        expected: ShellAction,
    }{
        .{ .arguments_json = "{\"action\":\"run\"}", .expected = .run },
        .{ .arguments_json = "{\"action\":\"interact\"}", .expected = .interact },
        .{ .arguments_json = "{\"request\":{\"action\":\"stop\"}}", .expected = .stop },
    };
    for (cases) |case| {
        try std.testing.expectEqual(
            case.expected,
            shell_action_for_call(arena, .{
                .id = "shell-action",
                .name = "shell",
                .arguments_json = case.arguments_json,
            }).?,
        );
    }
    try std.testing.expect(shell_action_for_call(arena, .{
        .id = "shell-action-invalid",
        .name = "shell",
        .arguments_json = "{\"action\":\"unknown\"}",
    }) == null);
}

test "shell diagnostic codes are bounded semantic identifiers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const exact = "E" ** 64;
    const cases = [_]struct {
        category: workspace_diagnostics.ToolCallOutcome,
        command_result_json: ?[]const u8 = null,
        model_output: []const u8 = "failure",
        expected: []const u8,
    }{
        .{ .category = .command_failed, .command_result_json = "{\"termination_indeterminate\":true}", .expected = "termination_indeterminate" },
        .{ .category = .command_failed, .command_result_json = "{\"exit_code\":7}", .expected = "nonzero_exit" },
        .{ .category = .command_failed, .command_result_json = "{\"exit_code\":0}", .expected = "command_failed" },
        .{ .category = .tool_failed, .model_output = "{\"error\":{\"tool\":\"shell\",\"code\":\"ExecutionNotFound\"}}", .expected = "ExecutionNotFound" },
        .{ .category = .tool_failed, .model_output = "<tool_error tool=\"shell\" code=\"ExecutionNotFound\" retryable=\"false\"/>", .expected = "ExecutionNotFound" },
        .{ .category = .tool_failed, .model_output = "<tool_error tool=\"read_file\" code=\"SecretPath\" retryable=\"false\"/>", .expected = "tool_failed" },
        .{ .category = .tool_failed, .model_output = "{\"error\":{\"tool\":\"shell\",\"code\":\"secret value\"}}", .expected = "tool_failed" },
        .{ .category = .tool_failed, .model_output = "{\"error\":{\"tool\":\"shell\",\"code\":\"" ++ exact ++ "\"}}", .expected = exact },
        .{ .category = .tool_failed, .model_output = "{\"error\":{\"tool\":\"shell\",\"code\":\"" ++ exact ++ "E\"}}", .expected = "tool_failed" },
        .{ .category = .tool_failed, .model_output = "{\"error\":{\"tool\":\"shell\",\"code\":\"\\u001b[31msecret\"}}", .expected = "tool_failed" },
        .{ .category = .tool_failed, .model_output = "{\"error\":{\"tool\":\"shell\",\"code\":\"\"}}", .expected = "tool_failed" },
        .{ .category = .tool_failed, .model_output = "{\"error\":{\"tool\":\"read_file\",\"code\":\"SecretPath\"}}", .expected = "tool_failed" },
        .{ .category = .tool_failed, .model_output = "{\"error\":{\"tool\":\"shell\",\"code\":42}}", .expected = "tool_failed" },
        .{ .category = .tool_failed, .model_output = "{\"error\":", .expected = "tool_failed" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case.expected, shell_failure_code(arena, case.category, .{
            .status = .failure,
            .model_output = case.model_output,
            .command_result_json = case.command_result_json,
        }));
    }
}

test "reirin ask JSON permission-denied capture is best effort under allocation failure" {
    var failing = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{},
    );
    var ctx = try AskContext.init(
        failing.allocator(),
        testConfig(),
        .{
            .context_registry = test_no_context_registry,
            .tool_set = builtin_tools.advertisement_set,
            .load_mcp_runtime = testNoMcpRuntime,
        },
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;
    failing.fail_index = failing.alloc_index;

    try recordToolCallRejected(@ptrCast(&ctx), std.testing.allocator, .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf secret\"}",
    }, "{\"error\":{\"type\":\"tool_permission_denied\"}}", null);

    try std.testing.expectEqual(@as(usize, 0), ctx.tool_call_records.items.len);
}

test "reirin ask JSON captures parallel tool results without corrupting records" {
    const alloc = std.heap.c_allocator;
    const thread_count = 2;
    const calls_per_thread = 4;
    const expected_count = thread_count * calls_per_thread;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, "workspace");
    defer std.testing.allocator.free(root);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(std.testing.allocator);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(std.testing.allocator);
    var ctx = try AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(
            &stdout_capture,
            &stderr_capture,
            testPresentKeyStartup,
        ),
        root,
    );
    defer ctx.deinit();
    var environment_scope = ctx.session_host.environment.bind();
    defer environment_scope.deinit();
    ctx.output_mode = .json;
    try ctx.tool_call_records.ensureTotalCapacity(alloc, expected_count);

    const CaptureWorker = struct {
        ctx: *AskContext,
        ready: *std.atomic.Value(usize),
        start: *std.atomic.Value(bool),
        failed: *std.atomic.Value(bool),

        fn run(self: @This()) void {
            _ = self.ready.fetchAdd(1, .seq_cst);
            while (!self.start.load(.seq_cst)) {
                std.atomic.spinLoopHint();
            }

            for (0..calls_per_thread) |_| {
                var arena_state = std.heap.ArenaAllocator.init(alloc);
                const arena = arena_state.allocator();
                _ = executeToolCallAuthorized(@ptrCast(self.ctx), .{
                    .call_allocator = arena,
                    .result_allocator = arena,
                    .call = .{
                        .id = "parallel-capture",
                        .name = "glob_files",
                        .arguments_json = "{\"pattern\":\"*\"}",
                    },
                    .authority = .ordinary,
                    .session_grants = &.{},
                    .advertised_dynamic_tool_names = &.{},
                    .max_tool_result_bytes = 4096,
                }) catch {
                    self.failed.store(true, .seq_cst);
                    arena_state.deinit();
                    return;
                };
                arena_state.deinit();
            }
        }
    };

    var ready = std.atomic.Value(usize).init(0);
    var start = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    var threads: [thread_count]std.Thread = undefined;
    for (&threads) |*thread| {
        thread.* = try io_mod.spawnThread(.{}, CaptureWorker.run, .{CaptureWorker{
            .ctx = &ctx,
            .ready = &ready,
            .start = &start,
            .failed = &failed,
        }});
    }
    while (ready.load(.seq_cst) != thread_count) {
        std.atomic.spinLoopHint();
    }
    start.store(true, .seq_cst);
    for (threads) |thread| thread.join();

    try std.testing.expect(!failed.load(.seq_cst));
    try std.testing.expectEqual(expected_count, ctx.tool_call_records.items.len);
    for (ctx.tool_call_records.items) |record| {
        try std.testing.expectEqualStrings("glob_files", record.name);
        try std.testing.expectEqualStrings("success", record.status);
    }
}

fn checkAskJsonCaptureAllocationFailures(alloc: Allocator) !void {
    var ctx = try AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
        .load_mcp_runtime = testNoMcpRuntime,
    }, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .json;
    try ctx.assistant_output.appendSlice(alloc, "assistant");

    try appendToolCallRecord(
        &ctx,
        .{
            .id = "capture",
            .name = "ask_user_question",
            .arguments_json = "{\"questions\":[{\"question\":\"Continue?\"}]}",
        },
        "success",
        .{
            .model_output = "contents",
            .command_result_json = "{\"ok\":true}",
        },
        null,
        null,
    );

    const result = try takePromptRunResult(&ctx, alloc);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("assistant", result.assistant_output);
    try std.testing.expectEqual(@as(usize, 1), result.tool_calls.len);
    try std.testing.expectEqualStrings(
        "ask_user_question",
        result.tool_calls[0].name,
    );
    try std.testing.expectEqualStrings("success", result.tool_calls[0].status);
    try std.testing.expectEqualStrings(
        "{\"ok\":true}",
        result.tool_calls[0].command_result_json.?,
    );
    try std.testing.expectEqualStrings(
        "Continue?",
        result.tool_calls[0].ask_question_text.?,
    );
}

test "reirin ask JSON capture cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        checkAskJsonCaptureAllocationFailures,
        .{},
    );
}

test "reirin ask JSON clips ask_user_question text at a UTF-8 boundary" {
    const alloc = std.testing.allocator;
    var question_bytes: [257]u8 = undefined;
    @memset(question_bytes[0..255], 'a');
    question_bytes[255] = 0xc3;
    question_bytes[256] = 0xa9;
    const arguments_json = try std.fmt.allocPrint(
        alloc,
        "{{\"questions\":[{{\"question\":\"{s}\"}}]}}",
        .{question_bytes[0..]},
    );
    defer alloc.free(arguments_json);

    var ctx = try AskContext.init(alloc, testConfig(), .{
        .context_registry = test_no_context_registry,
        .tool_set = builtin_tools.advertisement_set,
        .load_mcp_runtime = testNoMcpRuntime,
    }, "/tmp/workspace");
    defer ctx.deinit();
    ctx.output_mode = .json;
    try appendToolCallRecord(
        &ctx,
        .{
            .id = "question",
            .name = "ask_user_question",
            .arguments_json = arguments_json,
        },
        "success",
        null,
        null,
        null,
    );

    const result = try takePromptRunResult(&ctx, alloc);
    defer result.deinit(alloc);
    const rendered = try renderFinalJsonResult(alloc, result);
    defer alloc.free(rendered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
    defer parsed.deinit();

    const question = parsed.value.object.get("tool_calls").?.array.items[0].object.get("question").?;
    try std.testing.expect(question == .string);
    if (question != .string) return error.TestUnexpectedResult;
    try std.testing.expect(std.unicode.utf8ValidateSlice(question.string));
    try std.testing.expectEqual(@as(usize, 255), question.string.len);
}

test "resumed ask preserves user and image identity after a retained mid-turn checkpoint" {
    try test_tier.requireSlow();
    const Process = struct {
        fn run(_: *agent_runtime.Agent, deps: *const agent_runtime.AgentRuntimeDeps, _: ?agent_runtime.SemanticPresentationSink, _: agent_runtime.LifecycleContext, _: agent_runtime.Config, job: worker_runtime.QueuedPrompt) !void {
            if (job.recovery_checkpoint) |checkpoint| {
                try std.testing.expectEqual(@as(u64, 7), checkpoint.turn_id);
                try std.testing.expectEqualStrings("original request", job.prompt);
                try std.testing.expectEqual(@as(usize, 7), job.images[0].id);
                try std.testing.expectEqual(@as(usize, 1), job.authorized_image_catalog.len);
                try std.testing.expectEqualStrings(job.images[0].snapshot_sha256.?, job.authorized_image_catalog[0].snapshot_sha256.?);
            }
            try deps.propagate_history_turn(deps.ctx, .{ .assistant = .{
                .user = .{ .text = job.prompt, .images = job.images },
                .assistant = @constCast("new answer"),
            } });
            try testPushAssistantText(deps, "new answer");
        }
    };
    const alloc = std.testing.allocator;
    const cases = [_]struct { prompt: [:0]const u8, continue_recovery: bool = false }{
        .{ .prompt = "different request" },
        .{ .prompt = "original request" },
        .{ .prompt = "original request", .continue_recovery = true },
    };
    for (cases) |case| {
        var lease: test_env.LeaseHome = undefined;
        try lease.install(alloc);
        defer lease.deinit(alloc);
        const home = lease.home;
        const session_id = "retained-open-session";
        var store = try session_store.Store.initFromHome(alloc, home, "/tmp/reirin-test");
        defer store.deinit(alloc);
        var state = try testAskDurableState(alloc, "/tmp/reirin-test", session_id);
        defer state.deinit(alloc);
        var images = [_]ImageAttachment{.{
            .id = 7,
            .path = @constCast("/missing/original.png"),
            .media_type = @constCast("image/png"),
            .snapshot_path = @constCast("images/image-7-aaaaaaaaaaaaaaaa.bin"),
            .snapshot_sha256 = @constCast("a" ** 64),
        }};
        const old_user = types.UserTurn{
            .text = @constCast("original request"),
            .images = if (case.continue_recovery) &images else &.{},
        };
        {
            var writable = try store.startWritableSession(alloc, state);
            defer writable.deinit(alloc);
            _ = try writable.commitContextCompaction(alloc, .{
                .summary = @constCast("<context_handoff>Earlier work completed.</context_handoff>"),
                .removed_turn_count = 0,
                .compaction_count = 1,
            }, .{ .user = old_user, .assistant = @constCast("") }, null, 10);
            _ = try writable.appendEvent(alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = .{
                .turn_id = 7,
                .user = old_user,
                .assistant_source = @constCast("old partial answer"),
                .cause = .network_interrupted,
                .action = .paused,
                .authority = .{ .provider = model_provider.ProviderId.boundForTest("local"), .model = @constCast("model") },
                .requested_fast_mode = false,
                .fast_mode = false,
                .max_provider_attempts = 3,
                .consumed_provider_attempts = 1,
            } } }, 20);
        }

        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeySavedStartup);
        deps.initialize_session_stores = initializeSessionStoresDefault;
        deps.process_queued_prompt = Process.run;
        const args: []const [:0]const u8 = if (case.continue_recovery)
            &.{ "--json", "--resume-id", session_id, "--continue-recovery" }
        else
            &.{ "--json", "--resume-id", session_id, case.prompt };
        try std.testing.expectEqual(@as(u8, 0), try runWithDeps(alloc, args, testConfig(), deps));

        var restored = try store.loadReadOnly(alloc, session_id);
        defer restored.deinit(alloc);
        try std.testing.expectEqual(@as(usize, if (case.continue_recovery) 2 else 3), restored.history.len);
        if (!case.continue_recovery) {
            try std.testing.expect(restored.history[1] == .interrupted);
            try std.testing.expectEqualStrings("original request", restored.history[1].interrupted.user.text);
            try std.testing.expectEqualStrings("old partial answer", restored.history[1].interrupted.assistant.?);
        }
        const last = restored.history[restored.history.len - 1].assistant;
        try std.testing.expectEqualStrings(case.prompt, last.user.text);
        try std.testing.expectEqualStrings("new answer", last.assistant);
        try std.testing.expect(restored.recovery_checkpoint == null);
    }
}

test "recovery continuation checks local checkpoint before credentials" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var lease: test_env.LeaseHome = undefined;
    try lease.install(alloc);
    defer lease.deinit(alloc);
    const home = lease.home;

    const session_id = "completed-session";
    var store = try session_store.Store.initFromHome(alloc, home, "/tmp/reirin-test");
    defer store.deinit(alloc);
    var state = try testAskDurableState(alloc, "/tmp/reirin-test", session_id);
    defer state.deinit(alloc);
    var writable = try store.startWritableSession(alloc, state);
    writable.deinit(alloc);

    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDeps(
        &stdout_capture,
        &stderr_capture,
        testMissingKeyStartup,
    );
    deps.initialize_session_stores = initializeSessionStoresDefault;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--resume-id", session_id, "--continue-recovery" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expectEqual(@as(usize, 0), stderr_capture.bytes.items.len);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        stdout_capture.bytes.items,
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "NoPendingRecovery",
        parsed.value.object.get("error").?.string,
    );
}

test "missing API key returns before project context gathering" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);

    test_gather_project_context_calls = 0;
    var deps = testPromptRunDeps(&stdout_capture, &stderr_capture, testMissingKeyStartup);
    deps.context_registry = test_count_context_registry;

    const exit_code = try runWithDeps(alloc, &.{"hello"}, testConfig(), deps);

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    try std.testing.expectEqual(@as(usize, 0), test_gather_project_context_calls);
}

test "reirin ask JSON preserves partial output on prompt failure" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var deps = testPromptRunDepsWithProcess(
        &stdout_capture,
        &stderr_capture,
        testProcessQueuedPromptPartialThenReadFailed,
    );
    deps.stdout_is_tty = TestTty.no;

    const exit_code = try runWithDeps(
        alloc,
        &.{ "--json", "--no-save", "hello" },
        testConfig(),
        deps,
    );

    try std.testing.expectEqual(@as(u8, 1), exit_code);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, stdout_capture.bytes.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("partial résumé", parsed.value.object.get("output").?.string);
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("exit_code").?.integer);
    try std.testing.expectEqualStrings("ReadFailed", parsed.value.object.get("error").?.string);
    try std.testing.expectEqualStrings("model", parsed.value.object.get("model").?.string);
    try std.testing.expectEqualStrings("", parsed.value.object.get("session_id").?.string);
    try std.testing.expectEqual(@as(usize, 0), parsed.value.object.get("tool_calls").?.array.items.len);
    try std.testing.expectEqualStrings("", stderr_capture.bytes.items);
}

test "CLI code text hides split action source and restores prose after restart" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = try AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .raw;
    ctx.session_host.state.tool_call_mode = .code;
    const deps = agentRuntimeDeps(&ctx);

    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Planning **carefully**.\n<rei" });
    try std.testing.expectEqualStrings("Planning **carefully**.\n", stdout_capture.bytes.items);
    try deps.push_text(deps.ctx, .{ .assistant_source = "rin_code" });
    try std.testing.expectEqualStrings("Planning **carefully**.\n", stdout_capture.bytes.items);
    try deps.push_text(deps.ctx, .{ .assistant_source = ">return await tools.call('read_file', {path:'secret.zig'});\n" });
    try deps.push_text(deps.ctx, .{ .assistant_source = "</reirin_code>\nmalformed trailing source" });
    try std.testing.expectEqualStrings("Planning **carefully**.\n", stdout_capture.bytes.items);

    try deps.push_text(deps.ctx, .{ .assistant_restarted = "Restarting.\n" });
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Use <reirin_code> as a literal.\n" });
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "<re" });
    try std.testing.expectEqualStrings(
        "Planning **carefully**.\nRestarting.\nUse <reirin_code> as a literal.\n",
        stdout_capture.bytes.items,
    );
    try deps.finalize_turn(deps.ctx, 1, .completed, null);
    try std.testing.expectEqualStrings(
        "Planning **carefully**.\nRestarting.\nUse <reirin_code> as a literal.\n<re",
        stdout_capture.bytes.items,
    );
}

test "CLI code text hides a rejected fenced tools.call and shows an accepted one" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = try AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .raw;
    ctx.session_host.state.tool_call_mode = .code;
    const deps = agentRuntimeDeps(&ctx);
    const fence = "```lua\nreturn tools.call('read_file', {path = 'secret.zig'})\n```";

    // Rejected: the next response starts and the fence never shows.
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Reading. ``" });
    try deps.push_text(deps.ctx, .{ .assistant_source = "`lua\nreturn tools.call('read_file', {path = 'secret.zig'})\n```" });
    try std.testing.expectEqualStrings("Reading. ", stdout_capture.bytes.items);
    // Accepted: the same response ends the turn and shows in full.
    try deps.push_text(deps.ctx, .assistant_started);
    try std.testing.expectEqualStrings("Reading. ", stdout_capture.bytes.items);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Example: " ++ fence });
    try deps.finalize_turn(deps.ctx, 1, .completed, null);
    try std.testing.expect(std.mem.endsWith(u8, stdout_capture.bytes.items, "Example: " ++ fence));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, stdout_capture.bytes.items, "secret.zig"));
}

test "CLI code display hides actions without changing JSON native text or canonical history" {
    const alloc = std.testing.allocator;
    const prose = "~~~text\nPreserved prose.\n~~~\n\n";
    const source = prose ++ "<reirin_code>return 42;</reirin_code>";
    const cases = [_]struct {
        mode: config_runtime.tool_call_mode.Mode,
        output: OutputMode,
        displayed: []const u8,
        final: []const u8,
    }{
        .{ .mode = .native, .output = .raw, .displayed = source, .final = source },
        .{ .mode = .code, .output = .raw, .displayed = prose, .final = prose },
        .{ .mode = .code, .output = .json, .displayed = "", .final = source },
    };
    for (cases) |case| {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var ctx = try AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
            "/tmp/workspace",
        );
        defer ctx.deinit();
        ctx.output_mode = case.output;
        ctx.session_host.state.tool_call_mode = case.mode;
        const deps = agentRuntimeDeps(&ctx);
        const turn: HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast(source),
        } };
        try deps.push_text(deps.ctx, .assistant_started);
        try deps.push_text(deps.ctx, .{ .assistant_source = source });
        try deps.propagate_history_turn(deps.ctx, turn);
        const finished = try types.dupeFinishedPrompt(std.heap.c_allocator, .{
            .turn = turn,
            .terminal_outcome = .completed,
        });
        try deps.push_event(deps.ctx, .{ .finish_prompt = finished });

        try std.testing.expectEqualStrings(case.displayed, stdout_capture.bytes.items);
        try std.testing.expectEqualStrings(case.final, ctx.final_output.items);
        try std.testing.expectEqualStrings(source, ctx.session_host.state.session.agent.history.items[0].assistant.assistant);
        if (case.output == .json) {
            const result = try takePromptRunResult(&ctx, alloc);
            defer result.deinit(alloc);
            const rendered = try renderFinalJsonResult(alloc, result);
            defer alloc.free(rendered);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, rendered, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings(source, parsed.value.object.get("output").?.string);
            try std.testing.expectEqualStrings(source, parsed.value.object.get("final_output").?.string);
        }
    }
}

test "CLI response restart preserves completed output and removes only the failed JSON preview" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = try AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;
    const deps = agentRuntimeDeps(&ctx);
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Completed tool commentary." });
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "DISCARDED partial" });
    try deps.push_text(deps.ctx, .{ .assistant_restarted = "Restart notice\n" });
    try std.testing.expectEqualStrings("Completed tool commentary.DISCARDED partial", ctx.assistant_output.items);
    try deps.push_text(deps.ctx, .assistant_started);
    try deps.push_text(deps.ctx, .{ .assistant_source = "Replacement." });
    try std.testing.expectEqualStrings("Completed tool commentary.\n\nReplacement.", ctx.assistant_output.items);
    try std.testing.expectEqualStrings("Restart notice\n", stderr_capture.bytes.items);
    try std.testing.expectEqualStrings("", stdout_capture.bytes.items);

    ctx.output_mode = .raw;
    try deps.push_text(deps.ctx, .{ .assistant_source = "partial" });
    try deps.push_text(deps.ctx, .{ .assistant_restarted = "\n\nRestart notice\n\n" });
    try deps.push_text(deps.ctx, .{ .assistant_source = "Replacement." });
    try std.testing.expectEqualStrings("partial\n\nRestart notice\n\nReplacement.", stdout_capture.bytes.items);
}

test "CLI keeps an unreplaced preview on failure and discards it on completion" {
    const alloc = std.testing.allocator;
    for ([_]types.TurnPresentationOutcome{ .paused, .failed, .interrupted, .completed }) |outcome| {
        var stdout_capture: TestCapture = .{};
        defer stdout_capture.deinit(alloc);
        var stderr_capture: TestCapture = .{};
        defer stderr_capture.deinit(alloc);
        var ctx = try AskContext.init(
            alloc,
            testConfig(),
            testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
            "/tmp/workspace",
        );
        defer ctx.deinit();
        ctx.output_mode = .json;
        const deps = agentRuntimeDeps(&ctx);
        try deps.push_text(deps.ctx, .assistant_started);
        try deps.push_text(deps.ctx, .{ .assistant_source = "Completed commentary.\n\n" });
        try deps.push_text(deps.ctx, .assistant_started);
        try deps.push_text(deps.ctx, .{ .assistant_source = "Retained preview." });
        try deps.push_text(deps.ctx, .{ .assistant_restarted = "Restart\n" });
        try deps.push_text(deps.ctx, .{ .assistant_restarted = "Restart\n" });
        try deps.finalize_turn(deps.ctx, 1, outcome, null);
        try std.testing.expectEqualStrings(
            if (outcome == .completed) "Completed commentary.\n\n" else "Completed commentary.\n\nRetained preview.",
            ctx.assistant_output.items,
        );
        try std.testing.expectEqual(@as(usize, 0), ctx.final_output.items.len);
    }
}

test "CLI final output admits only completed assistant finish prompts" {
    const alloc = std.testing.allocator;
    var stdout_capture: TestCapture = .{};
    defer stdout_capture.deinit(alloc);
    var stderr_capture: TestCapture = .{};
    defer stderr_capture.deinit(alloc);
    var ctx = try AskContext.init(
        alloc,
        testConfig(),
        testPromptRunDeps(&stdout_capture, &stderr_capture, testPresentKeyStartup),
        "/tmp/workspace",
    );
    defer ctx.deinit();
    ctx.output_mode = .json;
    const deps = agentRuntimeDeps(&ctx);

    const cases = [_]types.FinishedPrompt{
        .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("prompt") },
                .assistant = @constCast("failed partial"),
            } },
            .terminal_outcome = .failed,
        },
        .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("prompt") },
                .assistant = @constCast("paused partial"),
            } },
            .terminal_outcome = .paused,
        },
        .{
            .turn = .{ .interrupted = .{
                .user = .{ .text = @constCast("prompt") },
                .assistant = @constCast("interrupted partial"),
            } },
            .terminal_outcome = .interrupted,
        },
        .{
            .turn = .{ .compacted_summary = .{
                .summary = @constCast("compacted partial"),
                .removed_turn_count = 1,
                .compaction_count = 1,
            } },
            .terminal_outcome = .completed,
        },
        .{
            .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("prompt") },
                .assistant = @constCast("unqualified partial"),
            } },
        },
    };

    for (cases) |source| {
        const owned = try types.dupeFinishedPrompt(std.heap.c_allocator, source);
        try deps.push_event(deps.ctx, .{ .finish_prompt = owned });
        try std.testing.expectEqual(@as(usize, 0), ctx.final_output.items.len);
    }
}
