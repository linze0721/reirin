const std = @import("std");
const i18n = @import("../i18n/i18n.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const agent_stream_provider = @import("../agent/stream_provider.zig");
const credentials = @import("../auth/credentials.zig");
const command_contract = @import("../execution/command_contract.zig");
const command_environment = @import("../execution/command_environment.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const image_attachments = @import("../images/image_attachments.zig");
const io_mod = @import("../shared/io.zig");
const test_env = @import("../shared/test_env.zig");
const tool_contracts = @import("../agent/runtime/tool_contracts.zig");
const result_commit = @import("result_commit.zig");
const look_executor = @import("../agent/runtime/look_executor.zig");
const ask_model_executor = @import("../agent/runtime/ask_model_executor.zig");
const ask_model_impl = @import("../../tools/agent/ask_model.zig");
const config_runtime = @import("../config/config_runtime.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const diff_mod = @import("../output/diff.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const hooks = @import("../hooks/hooks.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const permission_prompter = @import("../permissions/permission_prompter.zig");
const permission_request = @import("../permissions/permission_request.zig");
const command_admission = @import("../permissions/command_admission.zig");
const pathing = @import("../workspace/pathing.zig");
const execution_router = @import("../execution/router.zig");
const local_executor = @import("../execution/local_executor.zig");
const subagent_model_contract = @import("../subagent/model_contract.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const subagent_tool_provider = @import("../subagent/tool_provider.zig");
const progress_graph_mod = @import("../progress/progress_graph.zig");
const session_runtime = @import("../session/session.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const session_child_store = @import("../session/session_child_store.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const text_utils = @import("../shared/text_utils.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const computer_native_tools = @import("../config/computer_native_tools.zig");
const mcp_access_policy = @import("../mcp/access_policy.zig");
const tool_admission = @import("tool_admission.zig");
const tool_args = @import("tool_args.zig");
const command_result_mapping = @import("command_result_mapping.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_result_errors = @import("tool_result_errors.zig");
const tool_result_limits = @import("tool_result_limits.zig");
const file_mutation_execution = @import("file_mutation_execution.zig");
const tool_mcp_registry = @import("tool_mcp_registry.zig");
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const tool_mcp_feature_dispatch = @import("tool_mcp_feature_dispatch.zig");
const tool_presentation = @import("tool_presentation.zig");
const committed_files_mod = @import("committed_files.zig");
const shell_impl = @import("../../tools/shell/shell.zig");
const shell_resolver = @import("../terminal/shell_resolver.zig");
const web_fetch_runtime = @import("web_fetch_runtime.zig");
const web_search_contract = @import("web_search_contract.zig");
const web_fetch_artifacts = @import("../session/web_fetch_artifacts.zig");
const types = @import("../shared/types.zig");
const model_provider = @import("../config/model_provider.zig");
const provider_set = @import("../providers/provider_set.zig");
const credential_authority = @import("../auth/credential_authority.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const context_contract = @import("../workspace/context_contract.zig");
const test_builtin_tools = if (builtin.is_test)
    @import("../../builtins/tools.zig")
else
    struct {};
const test_responses_adapter = if (builtin.is_test)
    @import("../../providers/responses_adapter.zig")
else
    struct {};
const test_configured_provider = if (builtin.is_test)
    @import("../config/configured_provider.zig")
else
    struct {};
const js_host_workspace = @import("../hosts/js_host_workspace.zig");
const collections = @import("../shared/collections.zig");
const computer_runtime_mod = @import("../computer/runtime.zig");
const computer_contract = @import("../computer/contract.zig");
const native_turn = @import("../computer/native_turn.zig");
const native_actions = @import("../computer/native.zig");
const permissions = @import("../permissions/permissions.zig");
const interactions = @import("../host/interactions.zig");

/// Full root policy captured under the host's existing authority lock. All
/// returned allocations belong to the supplied action allocator.
pub const ReadActionPolicy = struct {
    mode: PermissionMode,
    grants: []const PermissionGrant,
    rules: types.PermissionRuleSet,
    state: session_permission_state.State,
    /// Explicit live profile admission; isolated session retrieval fails closed.
    session_search: bool = false,
};

pub const ReadActionAuthority = struct {
    context: *anyopaque,
    resolve_fn: *const fn (*anyopaque, Allocator) anyerror!ReadActionPolicy,
    grant_fn: ?*const fn (*anyopaque, []const u8, []const u8) anyerror!void = null,
};

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const ChatMessage = types.ChatMessage;

const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolPermissionDecision = types.ToolPermissionDecision;
const ToolExecutionResult = tool_contracts.ToolExecutionResult;
const SessionRuntime = session_runtime.SessionRuntime;
const WorkerRuntime = worker_runtime.WorkerRuntime;

const helpers = struct {
    const requiredStringArg = tool_args.requiredStringArg;
    const parseToolArgsObject = tool_args.parseToolArgsObject;
};

const parseToolArgsObject = helpers.parseToolArgsObject;
const context_limits = @import("../config/context_limits.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const workspace_files = @import("../workspace/workspace_files.zig");
const host_capabilities = @import("../hosts/host.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const terminal_managed_observer = @import("../terminal/managed_observer.zig");

test {
    _ = tool_admission;
    _ = command_result_mapping;
    _ = @import("../session/command_replay_store.zig");
    _ = @import("../session/result_store.zig");
    _ = file_mutation_execution;
    _ = tool_presentation;
}

pub const Context = struct {
    telemetry_ctx: telemetry.Context = .{},
    locale: i18n.Locale = .en,
    turn_capture: ?*@import("../agent/runtime/turn_capture.zig").TurnCapture = null,
    workspace_root: []const u8,
    access_scope: ?workspace_access.AccessScope = null,
    workspace_discovery_memo: ?*workspace_files.DiscoveryMemo = null,
    ignored_list_entries: []const []const u8,
    max_list_entries: usize,
    max_read_file_bytes: usize,
    max_read_file_lines: usize,
    max_read_file_line_len: usize,
    max_command_output_bytes: usize,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    api_key: []const u8,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    provider: model_provider.ProviderId = .unselected,
    provider_capabilities: provider_set.Bundle.Capabilities = .{
        .reirin_search = true,
        .vision_fallback = true,
    },
    model: []const u8,
    tool_call_mode: @import("../config/tool_call_mode.zig").Mode = .native,
    computer_native_tools: computer_native_tools.ComputerNativeTools = .off,
    /// Raw metadata from the host's current capability snapshot, not inferred support.
    computer_override: ?model_capabilities.Computer = null,
    /// Shared application-owned setting; copied child contexts retain this
    /// source, never a borrowed slice of a mutable model selection.
    review_model: ?*provider_set.ReviewModel = null,
    permission_review_turn: ?permission_auto_classifier.ReviewTurnContext = null,
    root_turn_id: u64 = 0,
    root_user_intent_context: []const u8 = "",
    root_user_messages: []const []const u8 = &.{},
    root_user_evidence_complete: bool = false,
    current_turn_messages: []const ChatMessage = &.{},
    gateway_retry_count: usize,
    gateway_chat_url: []const u8,
    /// Routes the vision fallback to `vision_model`. Borrowed registry.
    provider_set: provider_set.Set = .{},
    session_search: bool = false,
    gateway_models_path: []const u8 = "/v1/models",
    agent_step_limit: usize,
    fast_mode: bool = false,
    effort: types.ReasoningEffort = .auto,
    tool_registry: tool_dispatch.Registry = .{},
    host_tool_provider: ?tool_dispatch.HostToolProvider = null,
    /// Host visual surface; null runs `visual` headless.
    visual_host: ?tool_dispatch.VisualHostBridge = null,
    subagent_host: ?*subagent_tool_host.Runtime = null,
    /// Current coordinator caller session, including saved root sessions.
    subagent_caller_id: ?[]const u8 = null,
    /// Host-derived live child work identity; never decoded from tool arguments.
    subagent_work_id: ?[]const u8 = null,
    /// Host-owned same-root steering observation, independent of terminal UI.
    parent_wait_steering: ?subagent_tool_host.ParentWaitSteering = null,
    /// Parent live progress graph; subagent children mirror activity into it.
    progress_graph: ?*progress_graph_mod.Service = null,
    permission_mode: PermissionMode,
    permission_grants: []const PermissionGrant,
    session_grants: []const PermissionGrant = &.{},
    permission_rules: types.PermissionRuleSet,
    permission_state_override: ?*const session_permission_state.State = null,
    worker: *WorkerRuntime,
    /// Sole prompt capability admission consults. When null, admission never
    /// prompts: it resolves by rule, automatic review, or fail-closed denial
    /// (e.g. ACP hosts prompt over JSON-RPC by setting this).
    permission_prompter: ?permission_prompter.Prompter = null,
    /// Borrowed host decision surface; takes precedence over the worker UI.
    interaction_broker: ?*interactions.Broker = null,
    interaction_origin: interactions.Origin = .{},
    cancel_flag: ?*std.atomic.Value(bool) = null,
    session: *SessionRuntime,
    session_allocator: Allocator = std.heap.c_allocator,
    ask_model_turn: ?*ask_model_executor.AskModelTurn = null,
    turn_deadline_ms: ?i64 = null,
    native_vision: bool = false,
    skills_dir: []const u8 = "",
    skill_locations: ?*const skill_contract.Locations = null,
    banned_skill_names: []const []const u8 = &.{},
    context_limits: context_limits.Values = .{},
    context_registry: context_contract.Registry,
    context_enabled: bool = true,
    output_chunk_lifecycle_id: ?types.ToolLifecycleId = null,
    output_chunk_ctx: *anyopaque,
    on_output_chunk: command_contract.CommandOutputCallback,
    command_artifact_dir: ?[]const u8 = null,
    tool_result_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    terminal_client: ?*terminal_client_runtime.Runtime = null,
    computer_runtime: ?*computer_runtime_mod.Runtime = null,
    managed_executions: ?*managed_execution.Runtime = null,
    command_timeout_ms: ?usize = null,
    command_timeout_started_ms: ?i64 = null,
    command_replay_capture: ?*command_replay_store.Capture = null,
    command_replay_unavailable: bool = false,
    tracker: ?*change_tracker.ChangeTracker = null,
    mcp_ctx: ?*anyopaque = null,
    mcp_has_tool: ?tool_mcp_runtime.HasToolFn = null,
    mcp_validate_tool: ?tool_mcp_runtime.ValidateToolFn = null,
    mcp_call_tool: ?tool_mcp_runtime.CallToolFn = null,
    mcp_search_tools: ?tool_mcp_runtime.SearchToolsFn = null,
    mcp_tool_schema: ?tool_mcp_runtime.ToolSchemaFn = null,
    mcp_snapshot_tool: ?tool_mcp_runtime.SnapshotToolFn = null,
    expected_mcp_runtime_generation: ?u64 = null,
    expected_mcp_binding: ?types.McpToolBinding = null,
    mcp_review_schema_json: ?[]const u8 = null,
    mcp_call_feature: ?tool_mcp_runtime.FeatureCallFn = null,
    mcp_access: tool_mcp_runtime.Access = .unrestricted,
    mcp_input_responder: ?tool_mcp_runtime.InputResponder = null,
    mcp_progress_ctx: ?*anyopaque = null,
    speculating: bool = false,
    on_mcp_progress: ?*const fn (*anyopaque, types.ToolLifecycleId, []const u8) void = null,
    advertised_dynamic_tool_names: []const []const u8 = &.{},
    permission_reviewer_provider: ?permission_auto_classifier.Provider = null,
    auto_classifier: permission_auto_classifier.Classifier =
        permission_auto_classifier.Classifier.disabled(),
    web_fetch_runtime: ?*web_fetch_runtime.Runtime = null,
    web_fetch_artifact_store: ?*web_fetch_artifacts.Store = null,
    web_fetch_artifact_error: ?anyerror = null,
    web_search_runtime_ready: bool = false,
    web_search_backend: ?tool_dispatch.WebSearchBackend = null,
    web_search_progress_ctx: ?*anyopaque = null,
    on_web_search_progress: ?tool_dispatch.WebSearchProgressFn = null,
    web_fetch_progress_ctx: ?*anyopaque = null,
    on_web_fetch_progress: ?tool_dispatch.WebFetchProgressFn = null,
    workspace_executor: ?js_host_workspace.Executor = null,
    read_action_authority: ?ReadActionAuthority = null,
    host_sandbox_default: tool_admission.HostSandboxDefault = .none,
    model_capability_resolver: ?model_capabilities.Resolver = null,
    model_override_resolver: ?subagent_tool_host.ModelOverrideResolver = null,
    /// False outside an interactive TUI. A supplied interaction broker still
    /// provides live decisions without a terminal.
    interactive: bool = true,
    lifecycle_view: hooks.RuntimeView = hooks.RuntimeView.empty(),
    lifecycle_scope: hooks.Scope = .{
        .kind = .interactive,
        .workspace_root = "",
    },
    committed_files: ?*const committed_files_mod.Ledger = null,

    /// Projects only the borrowed capabilities consumed by admission.
    pub fn admissionInput(self: Context) tool_admission.Input {
        var input: tool_admission.Input = .{
            .telemetry_ctx = self.telemetry_ctx,
            .locale = self.locale,
            .workspace_root = self.workspace_root,
            .access_scope = self.access_scope,
            .permission_review_turn = self.permission_review_turn,
            .permission_grants = self.permission_grants,
            .permission_rules = self.permission_rules,
            .session_permission_state = self.permission_state_override,
            .session_permission_state_provider = .{
                .context = @ptrCast(self.session),
                .snapshot_fn = snapshotSessionPermissionState,
            },
            .tool_registry = self.tool_registry,
            .mcp_review_schema_json = self.mcp_review_schema_json,
            .permission_prompter = self.permission_prompter,
            .advertised_dynamic_tool_names = self.advertised_dynamic_tool_names,
            .mcp_runtime = mcpRuntimeCapabilities(self),
            .auto_classifier = self.admissionAutoClassifier(),
            .terminal_review_context = self.terminalReviewContext(),
            .host_sandbox_default = self.host_sandbox_default,
        };
        if (self.permission_state_override != null) {
            input.session_permission_state_provider = null;
        }
        return input;
    }

    fn terminalReviewContext(self: Context) ?terminal_managed_observer.Context {
        return .{
            .alloc = self.session_allocator,
            .lifecycle_allocator = self.session_allocator,
            .terminal_client = self.terminal_client orelse return null,
            .managed_runtime = self.managed_executions orelse return null,
            .owner = self.session_child_capability orelse return null,
            .durable_session_id = self.lifecycle_scope.session_id orelse return null,
            .workspace_root = self.workspace_root,
            .transport_role = switch (self.lifecycle_scope.kind) {
                .interactive, .subagent => .interactive,
                .ask => .headless,
                .acp => .acp,
            },
            .max_output_bytes = self.max_command_output_bytes,
            .cancel_flag = runtimeCancelFlag(self),
        };
    }

    pub fn admissionInputWithLiveAuthority(
        self: Context,
        authority: ?tool_contracts.LiveToolAuthority,
    ) tool_admission.Input {
        var input = self.admissionInput();
        if (authority) |live| {
            input.permission_grants = live.grants;
            input.permission_rules = live.rules;
            input.session_permission_state = live.permission_state;
            if (live.permission_state != null) {
                input.session_permission_state_provider = null;
            }
            input.advertised_dynamic_tool_names = live.integrations;
        }
        return input;
    }

    fn admissionAutoClassifier(self: Context) permission_auto_classifier.Classifier {
        if (self.auto_classifier.enabled()) return self.auto_classifier;
        return .{
            .provider = self.permission_reviewer_provider,
            .live_provider = if (self.review_model) |model| model.source() else null,
            .provider_input = .{
                .credential = self.api_key,
                .credential_source = self.credential_source,
                .account_id = self.account_id,
                .endpoint = self.gateway_chat_url,
                .cancel_flag = self.cancel_flag,
                .usage = &self.session.usage,
                .usage_allocator = self.session_allocator,
            },
        };
    }
};

fn snapshotSessionPermissionState(
    raw_session: *anyopaque,
    alloc: Allocator,
) !session_permission_state.State {
    const session: *SessionRuntime = @ptrCast(@alignCast(raw_session));
    return session.snapshotPermissionState(alloc);
}

fn registeredToolSpec(ctx: Context, name: []const u8) ?*const tool_dispatch.Tool {
    return ctx.tool_registry.lookup(name);
}

fn providerDisablesTool(capabilities: provider_set.Bundle.Capabilities, name: []const u8) bool {
    return std.mem.eql(u8, name, "look") and
        !capabilities.vision_fallback;
}

pub fn validateToolCall(ctx: Context, arena: Allocator, call: ToolCall) !tool_contracts.ToolCallValidationResult {
    if (ctx.tool_call_mode != .code and std.mem.eql(u8, call.name, "ask_model")) {
        return .{ .failure = try mem_utils.dupe(arena, "ask_model is available only in code tool-call mode.") };
    }
    if (call.native != null) {
        if (try nativeComputerAvailability(ctx, arena, call)) |reason| return .{ .failure = reason };
        return .{ .valid = .{} };
    }
    if (providerDisablesTool(ctx.provider_capabilities, call.name)) {
        return .{ .failure = try mem_utils.dupe(arena, "Unsupported tool: look") };
    }
    const spec = registeredToolSpec(ctx, call.name) orelse {
        return switch (try tool_mcp_runtime.validateAdvertisedDynamicTool(.{
            .is_registered_tool = false,
            .advertised_dynamic_tool_names = ctx.advertised_dynamic_tool_names,
            .runtime = mcpRuntimeCapabilities(ctx),
        }, arena, call.name, call.arguments_json)) {
            .valid => |generation| .{ .valid = .{ .mcp_runtime_generation = generation } },
            .invalid => |reason| .{ .failure = reason },
            .not_available => .not_registered,
        };
    };
    switch (spec.executor_kind) {
        // Preserve execution-time argument failures for MCP control tool calls.
        .mcp_select_tool, .mcp_features => return .{ .valid = .{} },
        // File mutation arguments are decoded once by shared permission preflight.
        .write_file, .edit_file => return .{ .valid = .{} },
        else => {},
    }

    var dispatch_ctx = typedDispatchContextForCall(&ctx, arena, call);
    dispatch_ctx.captured_command_host = spec.captured_command_host;
    return switch (try tool_dispatch.validateRegisteredToolCall(dispatch_ctx, ctx.tool_registry, call)) {
        .not_registered => .not_registered,
        .valid => .{ .valid = .{} },
        .failure => |reason| .{ .failure = reason },
    };
}

pub fn checkToolAvailability(ctx: Context, arena: Allocator, call: ToolCall) !?[]const u8 {
    if (ctx.tool_call_mode != .code and std.mem.eql(u8, call.name, "ask_model")) {
        return try mem_utils.dupe(arena, "ask_model is available only in code tool-call mode.");
    }
    if (call.native != null) return nativeComputerAvailability(ctx, arena, call);
    if (providerDisablesTool(ctx.provider_capabilities, call.name)) {
        return try mem_utils.dupe(arena, "Unsupported tool: look");
    }
    return tool_dispatch.localToolAvailabilityFailureForCall(
        typedDispatchContext(&ctx, arena),
        ctx.tool_registry,
        call,
    );
}

const native_halt_text = native_turn.halt_text;

fn nativeComputerForContext(ctx: Context) model_capabilities.Computer {
    if (ctx.tool_call_mode != .native or ctx.lifecycle_scope.kind == .subagent or ctx.computer_runtime == null) return .none;
    return model_capabilities.resolveComputer(ctx.provider_capabilities.protocol, ctx.model, ctx.computer_override, ctx.computer_native_tools);
}

fn nativeComputerAvailability(ctx: Context, alloc: Allocator, call: ToolCall) !?[]const u8 {
    const native = call.native.?;
    var raw = std.json.parseFromSlice(std.json.Value, alloc, native.raw_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try alloc.dupe(u8, "Invalid native computer call metadata."),
    };
    defer raw.deinit();
    if (raw.value != .object) return try alloc.dupe(u8, "Invalid native computer call metadata.");
    if (native.kind == .anthropic_toolset) {
        const namespace = raw.value.object.get("toolset_name");
        if (namespace == null or namespace.? != .string or !std.mem.eql(u8, namespace.?.string, "computer"))
            return try alloc.dupe(u8, "Unsupported native toolset namespace: expected computer.");
    } else if (!std.mem.eql(u8, call.name, "computer")) {
        return try alloc.dupe(u8, "Unsupported native computer tool name.");
    }
    if (ctx.lifecycle_scope.kind == .subagent or ctx.computer_runtime == null or ctx.tool_registry.lookup("desktop") == null)
        return try alloc.dupe(u8, tool_dispatch.desktop_unavailable_message);
    if (ctx.permission_mode != .full_access and permissions.rulesDenyAllTargetsForTool(ctx.permission_rules, "desktop"))
        return try alloc.dupe(u8, "Desktop control is disabled by permission policy.");
    const expected: model_capabilities.Computer = switch (native.kind) {
        .anthropic_toolset => .anthropic_toolset,
        .anthropic_20251124 => .anthropic_20251124,
        .openai_computer => .openai_computer,
    };
    if (nativeComputerForContext(ctx) != expected)
        return try alloc.dupe(u8, "Native computer toolset is unavailable for the active model and transport.");
    return null;
}

const NativeAdmission = struct {
    ctx: *const Context,
    safety_checks: ?[]const u8 = null,
    safety_admitted: bool = false,

    fn check(raw: *anyopaque, alloc: Allocator, json: []const u8, app: []const u8, title: []const u8, observation: bool) !computer_runtime_mod.AdmissionResult {
        const self: *NativeAdmission = @ptrCast(@alignCast(raw));
        if (self.safety_checks) |checks| if (!self.safety_admitted) {
            // Observation permission never acknowledges an input safety check.
            // Keep the exact provider checks in the existing desktop(input)
            // review/prompt, using the runtime's authenticated app and title.
            const check_value = try std.json.parseFromSliceLeaky(std.json.Value, alloc, checks, .{});
            const safety_json = try std.json.Stringify.valueAlloc(alloc, .{
                .action = "safety_check",
                .pending_safety_checks = check_value,
                .native_action = try std.json.parseFromSliceLeaky(std.json.Value, alloc, json, .{}),
            }, .{});
            const safety = try admitDesktopAction(@ptrCast(@constCast(self.ctx)), alloc, safety_json, app, title, false);
            if (safety.denial != null) {
                return safety;
            }
            self.safety_admitted = true;
        };
        const result = try admitDesktopAction(@ptrCast(@constCast(self.ctx)), alloc, json, app, title, observation);
        return result;
    }
};

fn nativeSafetyChecks(alloc: Allocator, native: types.NativeToolCall) !?[]const u8 {
    if (native.kind != .openai_computer) return null;
    const root = try std.json.parseFromSliceLeaky(std.json.Value, alloc, native.raw_json, .{});
    if (root != .object) return error.InvalidNativeComputerCall;
    const checks = root.object.get("pending_safety_checks") orelse return null;
    if (checks != .array) return error.InvalidNativeSafetyChecks;
    if (checks.array.items.len == 0) return null;
    for (checks.array.items) |check| {
        if (check != .object) return error.InvalidNativeSafetyChecks;
        const id = check.object.get("id") orelse return error.InvalidNativeSafetyChecks;
        if (id != .string or id.string.len == 0) return error.InvalidNativeSafetyChecks;
    }
    return try std.json.Stringify.valueAlloc(alloc, checks, .{});
}

fn nativeResult(alloc: Allocator, kind: types.NativeComputerKind, text: []const u8, failed: bool, images: []const types.ToolImage, checks: ?[]const u8, review_feedback: bool) !ToolExecutionResult {
    const output = try alloc.dupe(u8, text);
    errdefer alloc.free(output);
    return .{
        .status = if (failed) .failure else .success,
        .model_output = output,
        // Responses has no error-text computer output variant. End locally
        // instead of sending a fabricated screenshot or an invalid next request.
        .finish_turn = kind == .openai_computer and (failed or images.len != 1),
        .tool_result_memory = .{
            .native = .{ .kind = kind, .acknowledged_safety_checks_json = if (checks) |json| try alloc.dupe(u8, json) else null },
            .tool_images = images,
            .review_feedback = review_feedback,
        },
    };
}

fn appendNativeImages(alloc: Allocator, images: *std.ArrayList(types.ToolImage), result: computer_contract.ActionResult) !void {
    for (result.images) |image| {
        const data = try alloc.dupe(u8, image.data);
        errdefer alloc.free(data);
        const mime_type = try alloc.dupe(u8, switch (image.format) {
            .png => "image/png",
            .jpeg => "image/jpeg",
        });
        errdefer alloc.free(mime_type);
        const machine = if (result.machine) |name| try alloc.dupe(u8, name) else null;
        errdefer if (machine) |name| alloc.free(name);
        try images.append(alloc, .{ .data = data, .mime_type = mime_type, .machine = machine });
    }
}

fn executeNativeComputerCall(ctx: Context, alloc: Allocator, call: ToolCall) !ToolExecutionResult {
    const native = call.native.?;
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const turn = try native_turn.inspect(scratch, ctx.current_turn_messages, call);
    if (try nativeComputerAvailability(ctx, scratch, call)) |reason|
        return nativeResult(alloc, native.kind, if (turn.halted) native_halt_text else reason, true, &.{}, null, false);
    const computer = ctx.computer_runtime.?;
    const machine = computer.activeMachine(scratch) catch |err| {
        telemetry.log(.err, "tool", ctx.telemetry_ctx, "native computer machine lookup failed err={s}", .{@errorName(err)});
        if (err == error.OutOfMemory or err == error.Cancelled) return err;
        return nativeResult(alloc, native.kind, if (turn.halted) native_halt_text else try std.fmt.allocPrint(scratch, "computer: {s}", .{@errorName(err)}), true, &.{}, null, false);
    };
    const snapshot = computer.latestSnapshot(scratch) catch |err| {
        telemetry.log(.err, "tool", ctx.telemetry_ctx, "native computer snapshot lookup failed err={s}", .{@errorName(err)});
        if (err == error.OutOfMemory or err == error.Cancelled) return err;
        return nativeResult(alloc, native.kind, if (turn.halted) native_halt_text else try std.fmt.allocPrint(scratch, "computer: {s}", .{@errorName(err)}), true, &.{}, null, false);
    };
    const display = computer.activeDisplay(scratch) catch |err| {
        telemetry.log(.err, "tool", ctx.telemetry_ctx, "native computer display lookup failed err={s}", .{@errorName(err)});
        if (err == error.OutOfMemory or err == error.Cancelled) return err;
        return nativeResult(alloc, native.kind, if (turn.halted) native_halt_text else try std.fmt.allocPrint(scratch, "computer: {s}", .{@errorName(err)}), true, &.{}, null, false);
    };
    const budget = try native_actions.captureLimits(native.kind, ctx.model, display.frame.width, display.frame.height);
    const limits: computer_runtime_mod.CaptureLimits = .{ .max_long_edge = budget.max_long_edge, .max_pixels = budget.max_pixels, .max_visual_tokens = budget.max_visual_tokens, .automatic_capture = false };
    var failed = turn.halted;
    var text: []const u8 = if (turn.halted) native_halt_text else "OK";
    var changed = turn.changed;
    var ended_with_screenshot = false;
    var review_feedback = false;
    var admission: NativeAdmission = .{ .ctx = &ctx };
    var images: std.ArrayList(types.ToolImage) = .empty;
    errdefer {
        for (images.items) |image| {
            alloc.free(image.data);
            alloc.free(image.mime_type);
            if (image.machine) |name| alloc.free(name);
        }
        images.deinit(alloc);
    }
    if (!turn.halted) execute: {
        admission.safety_checks = nativeSafetyChecks(scratch, native) catch |err| {
            telemetry.log(.err, "tool", ctx.telemetry_ctx, "native computer safety checks decoding failed err={s}", .{@errorName(err)});
            if (err == error.OutOfMemory) return err;
            text = try std.fmt.allocPrint(scratch, "computer: {s}", .{@errorName(err)});
            failed = true;
            break :execute;
        };
        const actions = native_actions.decode(scratch, native.kind, call.name, call.arguments_json, machine, snapshot, ctx.model) catch |err| {
            telemetry.log(.err, "tool", ctx.telemetry_ctx, "native computer action decoding failed err={s}", .{@errorName(err)});
            if (err == error.OutOfMemory) return err;
            text = if (err == error.NoSnapshot) "no_snapshot: take a screenshot before a pointer action" else try std.fmt.allocPrint(scratch, "computer: {s}", .{@errorName(err)});
            failed = true;
            break :execute;
        };
        // OpenAI screenshot actions are satisfied by the one final capture,
        // after all input actions, rather than returning intermediate images.
        var input_actions: std.ArrayList(computer_contract.Action) = .empty;
        for (actions) |action| {
            if (native.kind == .openai_computer and action.op == .observe) continue;
            try input_actions.append(scratch, action);
        }
        var batch = try computer.executeWithCaptureLimits(scratch, input_actions.items, .{ .telemetry_ctx = ctx.telemetry_ctx, .context = &admission, .check_fn = NativeAdmission.check }, ctx.cancel_flag, ctx.root_turn_id, limits);
        defer batch.deinit();
        review_feedback = batch.review_feedback;
        for (input_actions.items, batch.results) |action, result| {
            if (result.failed) {
                if (!failed) text = try scratch.dupe(u8, result.text);
                failed = true;
            } else {
                changed = changed or !action.isObservation();
                ended_with_screenshot = action.op == .observe and action.op.observe.image;
                if (action.op == .cursor and !failed) text = try scratch.dupe(u8, result.text);
            }
            if (native.kind != .openai_computer) try appendNativeImages(alloc, &images, result);
        }
    }
    // Capturing the final state is an independent observation, not execution of
    // a skipped action. Its denial never changes Anthropic's exact halt text.
    if (native.kind == .openai_computer or (turn.last and changed and !ended_with_screenshot)) {
        const observe = computer_contract.Action{ .machine = machine, .op = .{ .observe = .{ .image = true } }, .json = try std.json.Stringify.valueAlloc(scratch, .{ .action = "observe", .machine = machine, .image = true }, .{}) };
        const capture_admission: computer_runtime_mod.Admission = if (failed)
            .{ .telemetry_ctx = ctx.telemetry_ctx, .context = @ptrCast(@constCast(&ctx)), .check_fn = admitDesktopAction }
        else
            .{ .telemetry_ctx = ctx.telemetry_ctx, .context = &admission, .check_fn = NativeAdmission.check };
        var capture = try computer.executeWithCaptureLimits(scratch, &.{observe}, capture_admission, ctx.cancel_flag, ctx.root_turn_id, limits);
        defer capture.deinit();
        review_feedback = review_feedback or capture.review_feedback;
        if (capture.results[0].failed) {
            if (!failed) text = try scratch.dupe(u8, capture.results[0].text);
            failed = true;
        } else try appendNativeImages(alloc, &images, capture.results[0]);
    }
    const checks = if (!failed and admission.safety_admitted) admission.safety_checks else null;
    var execution = try nativeResult(alloc, native.kind, text, failed, images.items, checks, review_feedback);
    errdefer {
        alloc.free(execution.model_output);
        types.freeNativeToolResult(alloc, execution.tool_result_memory.?.native.?);
    }
    execution.tool_result_memory.?.tool_images = try images.toOwnedSlice(alloc);
    execution.cancelled = if (ctx.cancel_flag) |flag| flag.load(.seq_cst) else false;
    return execution;
}

/// Fast negative admission on the stream thread. Execution checks again using
/// its current dispatch context, including an MCP binding where required.
pub fn allowsSpeculation(ctx: Context, request: tool_contracts.ToolExecutionRequest) bool {
    var candidate = withAdvertisedDynamicToolNames(ctx, request.advertised_dynamic_tool_names);
    const mode = request.permission_mode orelse ctx.permission_mode;
    candidate.permission_mode = mode;
    if (!tool_admission.allowsSpeculation(candidate.admissionInputWithLiveAuthority(request.live_authority), request.call_allocator, request.call, mode, request.session_grants, if (request.expected_mcp_binding) |binding| binding.speculation_eligible else false)) return false;
    const availability = checkToolAvailability(candidate, request.call_allocator, request.call) catch return false;
    if (availability != null) return false;
    const validation = validateToolCall(candidate, request.call_allocator, request.call) catch return false;
    return validation == .valid;
}

fn recordSpeculativeProgress(raw: *anyopaque, event: tool_contracts.SpeculativeProgress.Event) !void {
    const buffer: *tool_contracts.SpeculativeProgress = @ptrCast(@alignCast(raw));
    errdefer buffer.capture_failed = true;
    // Never turn an unbounded progress stream into retained speculative state.
    if (buffer.events.items.len == 64) return error.ToolProgressPublicationFailed;
    try buffer.events.ensureUnusedCapacity(buffer.alloc, 1);
    const owned: tool_contracts.SpeculativeProgress.Event = switch (event) {
        .web_search => |progress| .{ .web_search = switch (progress) {
            .query_started => |query| .{ .query_started = try buffer.alloc.dupe(u8, query) },
            .results_received => |value| .{ .results_received = .{
                .query = try buffer.alloc.dupe(u8, value.query),
                .result_count = value.result_count,
            } },
        } },
        .web_fetch => |progress| .{ .web_fetch = switch (progress) {
            inline else => |url, tag| @unionInit(types.WebFetchProgress, @tagName(tag), try buffer.alloc.dupe(u8, url)),
        } },
    };
    buffer.events.appendAssumeCapacity(owned);
}

fn recordSpeculativeSearchProgress(raw: *anyopaque, _: []const u8, progress: types.WebSearchProgress) !void {
    return recordSpeculativeProgress(raw, .{ .web_search = progress });
}

fn recordSpeculativeFetchProgress(raw: *anyopaque, _: []const u8, progress: types.WebFetchProgress) !void {
    return recordSpeculativeProgress(raw, .{ .web_fetch = progress });
}

fn publishSpeculativeProgress(ctx: Context, request: tool_contracts.ToolExecutionRequest) !void {
    for (request.speculation.progress) |event| switch (event) {
        .web_search => |progress| {
            const publish = ctx.on_web_search_progress orelse continue;
            const context = ctx.web_search_progress_ctx orelse continue;
            publish(context, request.call.id, progress) catch |err| return progressPublicationError(err);
        },
        .web_fetch => |progress| {
            const publish = ctx.on_web_fetch_progress orelse continue;
            const context = ctx.web_fetch_progress_ctx orelse continue;
            publish(context, request.call.id, progress) catch |err| return progressPublicationError(err);
        },
    };
}

fn progressPublicationError(err: anyerror) error{ OutOfMemory, ToolProgressPublicationFailed } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.ToolProgressPublicationFailed,
    };
}

pub fn executeToolCallAuthorized(
    ctx: Context,
    request: tool_contracts.ToolExecutionRequest,
) !ToolExecutionResult {
    var span_name_buf: [256]u8 = undefined;
    const span_name: ?[]const u8 = if (request.speculation_cancel != null)
        "speculative_tool"
    else
        std.fmt.bufPrint(&span_name_buf, "execute_tool {s}", .{request.call.name}) catch
            (std.fmt.allocPrint(request.call_allocator, "execute_tool {s}", .{request.call.name}) catch null);
    defer if (span_name) |name| {
        if (name.len > span_name_buf.len) request.call_allocator.free(name);
    };
    const parent = toolTelemetryContext(ctx, request);
    // Losing telemetry storage must never prevent an authorized tool action.
    var span: telemetry.Span = if (span_name) |name|
        telemetry.startSpan(name, parent, .internal)
    else
        .{ .ctx = parent };
    defer span.end();
    annotateToolCall(&span, request.call);
    var execution_error: ?anyerror = null;
    errdefer |err| {
        if (request.speculation_cancel == null) recordToolFailure(&span, request.call.name, execution_error orelse err) else span.fail(@errorName(err));
    }
    if (request.speculation_cancel == null) {
        span.attr("reirin.speculation", @tagName(request.speculation.outcome));
        if (request.speculation.result) |result| {
            span.attr("reirin.speculation.saved_ms", request.speculation.saved_ms);
            try publishSpeculativeProgress(ctx, request);
            recordToolResult(&span, request.call_allocator, request.call.name, result);
            return result;
        }
    }
    var replay_continuation_transferred = request.command_replay_capture == null;
    defer if (!replay_continuation_transferred) {
        request.command_replay_capture.?.abort(request.result_allocator);
    };
    var execution_ctx = ctx;
    execution_ctx.telemetry_ctx = span.context();
    execution_ctx.skill_locations = request.skill_locations orelse ctx.skill_locations;
    execution_ctx.banned_skill_names = request.banned_skill_names orelse ctx.banned_skill_names;
    execution_ctx.workspace_discovery_memo = request.workspace_discovery_memo;
    execution_ctx.turn_capture = request.turn_capture;
    if (request.permission_mode) |permission_mode| {
        execution_ctx.permission_mode = permission_mode;
    }
    if (request.live_authority) |authority| {
        if (!collections.containsString(authority.tools, request.call.name) and
            !collections.containsString(authority.integrations, request.call.name))
        {
            return tool_contracts.failToolExecutionResult(
                error.LiveToolAuthorityUnavailable,
            );
        }
        execution_ctx.permission_mode = authority.permission_mode;
        execution_ctx.permission_grants = authority.grants;
        execution_ctx.session_grants = authority.grants;
        execution_ctx.permission_rules = authority.rules;
        execution_ctx.permission_state_override = authority.permission_state;
        execution_ctx.advertised_dynamic_tool_names = authority.integrations;
        execution_ctx.mcp_access = rebindMcpAuthorityGeneration(
            execution_ctx.mcp_access,
            authority.generation,
        );
    } else {
        execution_ctx.session_grants = request.session_grants;
        execution_ctx.advertised_dynamic_tool_names =
            request.advertised_dynamic_tool_names;
    }
    execution_ctx.max_tool_result_bytes = request.max_tool_result_bytes;
    execution_ctx.expected_mcp_runtime_generation = request.expected_mcp_runtime_generation;
    execution_ctx.expected_mcp_binding = request.expected_mcp_binding;
    execution_ctx.current_turn_messages = request.current_turn_messages;
    execution_ctx.permission_review_turn = request.permission_review_turn orelse ctx.permission_review_turn;
    execution_ctx.output_chunk_lifecycle_id = request.lifecycle_id;
    execution_ctx.command_timeout_started_ms = request.command_timeout_started_ms;
    execution_ctx.command_replay_capture = request.command_replay_capture;
    execution_ctx.command_replay_unavailable = request.command_replay_unavailable;
    execution_ctx.ask_model_turn = request.ask_model_turn;
    execution_ctx.turn_deadline_ms = request.turn_deadline_ms;
    execution_ctx.native_vision = request.native_vision;
    if (request.speculation_cancel) |cancel| {
        if (cancel.load(.acquire)) return error.Cancelled;
        execution_ctx.speculating = true;
        execution_ctx.cancel_flag = cancel;
        execution_ctx.permission_prompter = null;
        execution_ctx.permission_reviewer_provider = null;
        execution_ctx.review_model = null;
        execution_ctx.auto_classifier = .disabled();
        execution_ctx.interaction_broker = null;
        execution_ctx.interactive = false;
        execution_ctx.mcp_input_responder = null;
        execution_ctx.output_chunk_lifecycle_id = null;
        execution_ctx.web_search_progress_ctx = request.speculation_progress;
        execution_ctx.web_fetch_progress_ctx = request.speculation_progress;
        execution_ctx.on_web_search_progress = if (request.speculation_progress != null) recordSpeculativeSearchProgress else null;
        execution_ctx.on_web_fetch_progress = if (request.speculation_progress != null) recordSpeculativeFetchProgress else null;
        if (!allowsSpeculation(execution_ctx, request)) return error.SpeculationNotAllowed;
        if (cancel.load(.acquire)) return error.Cancelled;
    }

    const uses_file_mutation_contract = if (registeredToolSpec(
        execution_ctx,
        request.call.name,
    )) |spec|
        spec.take_file_mutation_input_fn != null
    else
        false;
    const result = (if (request.call.native != null)
        executeNativeComputerCall(execution_ctx, request.result_allocator, request.call)
    else if (comptime builtin.os.tag == .wasi)
        executeWorkspaceToolCallInner(
            execution_ctx,
            request.result_allocator,
            request.call,
            request.authority,
            request.classification_complete,
        )
    else if (uses_file_mutation_contract)
        file_mutation_execution.execute(.{
            .telemetry_ctx = span.context(),
            .call_allocator = request.call_allocator,
            .result_allocator = request.result_allocator,
            .call = request.call,
            .authorization = switch (request.authority) {
                .file_mutation => |value| value,
                else => null,
            },
            .maybe_cancel_flag = execution_ctx.cancel_flag,
            .lifecycle_id = request.lifecycle_id,
            .structured_result = request.call.code_origin != null,
            .committed_files = execution_ctx.committed_files,
        })
    else
        executeToolCallInner(
            execution_ctx,
            request.result_allocator,
            request.call,
            request.authority,
            request.classification_complete,
            request.authorized_image_catalog,
        )) catch |err| {
        execution_error = err;
        return if (err == error.CancelledBeforeExecution) error.Cancelled else err;
    };
    if (request.speculation_cancel == null) recordToolResult(&span, request.call_allocator, request.call.name, result);
    if (request.command_replay_capture) |continued| {
        replay_continuation_transferred = result.command_replay_capture == continued;
    }
    return result;
}

fn toolTelemetryContext(ctx: Context, request: tool_contracts.ToolExecutionRequest) telemetry.Context {
    var parent = request.telemetry_ctx;
    if (std.mem.allEqual(u8, &parent.trace_id, 0)) {
        parent.trace_id = ctx.telemetry_ctx.trace_id;
        parent.span_id = ctx.telemetry_ctx.span_id;
    }
    if (parent.turn_id == 0) parent.turn_id = if (request.lifecycle_id) |id| id.turn_id else ctx.telemetry_ctx.turn_id;
    if (parent.step_id == 0) parent.step_id = if (request.step_id != 0) request.step_id else ctx.telemetry_ctx.step_id;
    if (parent.subagent_id == 0) parent.subagent_id = ctx.lifecycle_scope.subagent_id orelse ctx.telemetry_ctx.subagent_id;
    if (parent.session_id == null) parent.session_id = ctx.lifecycle_scope.session_id orelse ctx.telemetry_ctx.session_id;
    return parent;
}

fn annotateToolCall(span: *telemetry.Span, call: ToolCall) void {
    span.attr("gen_ai.operation.name", "execute_tool");
    span.attr("gen_ai.tool.name", call.name);
    span.attr("gen_ai.tool.call.id", call.id);
    span.attr("reirin.code", call.code_origin != null);
    span.content("gen_ai.tool.call.arguments", call.arguments_json);
}

fn recordToolFailure(span: *telemetry.Span, tool_name: []const u8, err: anyerror) void {
    const outcome = classifyToolExecutionError(err);
    span.fail(@errorName(err));
    span.attr("reirin.tool.outcome", outcome);
    telemetry.count("reirin.tool.calls", span.context(), 1, .{ .tool = tool_name, .outcome = outcome });
    telemetry.log(.err, "tool", span.context(), "tool execution failed tool_name={s} err={s}", .{ tool_name, @errorName(err) });
}

fn recordToolResult(span: *telemetry.Span, alloc: Allocator, tool_name: []const u8, result: ToolExecutionResult) void {
    const outcome = classifyReturnedToolCallOutcome(result);
    span.attr("reirin.tool.outcome", outcome);
    span.attr("reirin.tool.result_bytes", if (result.tool_result_memory) |memory| (if (memory.output_bytes > 0) memory.output_bytes else result.model_output.len) else result.model_output.len);
    var truncated = if (result.tool_result_memory) |memory| memory.truncated else false;
    if (result.command_result_json) |json| {
        if (std.json.parseFromSlice(struct {
            exit_code: ?i64 = null,
            truncated: bool = false,
        }, alloc, json, .{ .ignore_unknown_fields = true })) |command| {
            defer command.deinit();
            span.attr("reirin.tool.exit_code", command.value.exit_code);
            truncated = truncated or command.value.truncated;
        } else |err| {
            telemetry.log(.warn, "tool", span.context(), "command result telemetry decoding failed err={s}", .{@errorName(err)});
        }
    }
    span.attr("reirin.tool.truncated", truncated);
    span.content("gen_ai.tool.call.result", result.model_output);
    if (result.status == .failure) span.fail(@tagName(outcome));
    telemetry.count("reirin.tool.calls", span.context(), 1, .{ .tool = tool_name, .outcome = outcome });
}

const ToolCallOutcome = enum { succeeded, rejected, tool_failed, command_failed, runtime_failed };

fn classifyToolExecutionError(err: anyerror) ToolCallOutcome {
    return switch (err) {
        error.CancelledBeforeExecution => .rejected,
        error.Cancelled => .tool_failed,
        else => .runtime_failed,
    };
}

fn classifyReturnedToolCallOutcome(
    result: ToolExecutionResult,
) ToolCallOutcome {
    if (result.status == .success) return .succeeded;
    if (result.command_result_json != null) return .command_failed;
    // Only an explicit denial records a rejection. An authorized execution
    // that failed — with or without a declared kind — is a tool failure, so
    // a producer that forgets to declare a kind cannot silently masquerade
    // as a rejection in diagnostics.
    return switch (result.failure_kind) {
        .denied => .rejected,
        .none, .preflight, .apply => .tool_failed,
    };
}

pub fn executeHostToolCallAuthorized(
    ctx: Context,
    request: tool_contracts.ToolExecutionRequest,
) !ToolExecutionResult {
    var span_name_buf: [256]u8 = undefined;
    const span_name: ?[]const u8 = std.fmt.bufPrint(&span_name_buf, "execute_tool {s}", .{request.call.name}) catch
        (std.fmt.allocPrint(request.call_allocator, "execute_tool {s}", .{request.call.name}) catch null);
    defer if (span_name) |name| {
        if (name.len > span_name_buf.len) request.call_allocator.free(name);
    };
    const parent = toolTelemetryContext(ctx, request);
    var span: telemetry.Span = if (span_name) |name|
        telemetry.startSpan(name, parent, .internal)
    else
        .{ .ctx = parent };
    defer span.end();
    annotateToolCall(&span, request.call);
    span.attr("reirin.speculation", "none");
    errdefer |err| recordToolFailure(&span, request.call.name, err);
    const spec = ctx.tool_registry.lookup(request.call.name) orelse
        return error.InvalidToolArguments;
    const workspace_shell = ctx.workspace_executor != null and
        std.mem.eql(u8, spec.name, "shell") and
        spec.executor_kind == .run_command and
        spec.runtime_provider == .run_command and
        spec.captured_command_host == .workspace_clean;
    if (!workspace_shell and spec.executor_kind != .host and
        !(spec.executor_kind == .finish and request.turn_capture != null)) return error.InvalidToolArguments;

    var execution_ctx = ctx;
    execution_ctx.telemetry_ctx = span.context();
    execution_ctx.turn_capture = request.turn_capture;
    execution_ctx.current_turn_messages = request.current_turn_messages;
    if (request.permission_mode) |permission_mode| {
        execution_ctx.permission_mode = permission_mode;
    }
    execution_ctx.max_tool_result_bytes = request.max_tool_result_bytes;
    if (workspace_shell) {
        const result = try executeWorkspaceToolCallInner(
            execution_ctx,
            request.result_allocator,
            request.call,
            request.authority,
            request.classification_complete,
        );
        recordToolResult(&span, request.call_allocator, request.call.name, result);
        return result;
    }
    var dispatch_ctx = typedDispatchContextForCall(
        &execution_ctx,
        request.result_allocator,
        request.call,
    );
    dispatch_ctx.execution_authority = request.authority;
    var status_detail: ?[]u8 = null;
    const dispatched = try tool_dispatch.dispatchAuthorizedToolCall(
        dispatch_ctx,
        execution_ctx.tool_registry,
        request.call,
        &status_detail,
    );
    var result = toolExecutionResultFromDispatch(dispatched, .{});
    result.status_detail = status_detail;
    recordToolResult(&span, request.call_allocator, request.call.name, result);
    return result;
}

fn rebindMcpAuthorityGeneration(
    access: tool_mcp_runtime.Access,
    authority_generation: u64,
) tool_mcp_runtime.Access {
    return switch (access) {
        .scoped => |scope| .{ .scoped = .{
            .captured = scope.captured,
            .admission_authority_generation = scope.admission_authority_generation,
            .live = scope.live,
            .action_authority_generation = authority_generation,
        } },
        else => access,
    };
}

pub fn executeToolCall(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
) !ToolExecutionResult {
    return executeToolCallAuthorized(ctx, .{
        .telemetry_ctx = ctx.telemetry_ctx,
        .call_allocator = arena,
        .result_allocator = arena,
        .call = call,
        .authority = .ordinary,
        .current_turn_messages = ctx.current_turn_messages,
        .session_grants = ctx.session_grants,
        .advertised_dynamic_tool_names = ctx.advertised_dynamic_tool_names,
        .max_tool_result_bytes = ctx.max_tool_result_bytes,
    });
}

const ToolDispatchPrelude = union(enum) {
    completed: ToolExecutionResult,
    registered_static,
    registered_dynamic: tool_dispatch.Tool,
};

fn executeToolCallInner(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    authority: command_admission.ToolExecutionAuthority,
    classification_complete: bool,
    authorized_image_catalog: []const types.ImageAttachment,
) !ToolExecutionResult {
    return switch (try resolveToolDispatchPrelude(
        ctx,
        arena,
        call,
        classification_complete,
    )) {
        .completed => |result| return result,
        .registered_static => try executeRegisteredTool(
            ctx,
            arena,
            call,
            authority,
            authorized_image_catalog,
            ctx.tool_registry,
        ),
        .registered_dynamic => |dynamic_tool| blk: {
            const tools = [_]tool_dispatch.Tool{dynamic_tool};
            break :blk try executeRegisteredTool(
                ctx,
                arena,
                call,
                authority,
                authorized_image_catalog,
                .{ .tools = tools[0..] },
            );
        },
    };
}

fn executeWorkspaceToolCallInner(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    authority: command_admission.ToolExecutionAuthority,
    classification_complete: bool,
) !ToolExecutionResult {
    if (!classification_complete) {
        if (try checkToolAvailability(ctx, arena, call)) |reason| {
            return semanticFailure(reason);
        }
    }
    const spec = registeredToolSpec(ctx, call.name) orelse
        return semanticFailure(try std.fmt.allocPrint(arena, "Unsupported tool: {s}", .{call.name}));
    if (!std.mem.eql(u8, spec.name, "shell") or
        spec.executor_kind != .run_command or
        spec.runtime_provider != .run_command)
    {
        return semanticFailure(try std.fmt.allocPrint(arena, "Unsupported tool: {s}", .{call.name}));
    }

    var command_backend = RunCommandBackendState{ .runtime = ctx };
    var dispatch_metadata: DispatchMetadata = .{};
    var dispatch_ctx = typedDispatchContextForCall(&ctx, arena, call);
    dispatch_metadata.attach(&dispatch_ctx);
    dispatch_ctx.execution_authority = authority;
    dispatch_ctx.captured_command_host = spec.captured_command_host;
    dispatch_ctx.run_command_backend = .{
        .ctx = &command_backend,
        .execute_fn = executeRunCommandBackend,
    };
    const dispatched = try tool_dispatch.dispatchAuthorizedToolCall(
        dispatch_ctx,
        ctx.tool_registry,
        call,
        &dispatch_metadata.status_detail,
    );
    if (command_backend.execution_error) |err| {
        dispatched.deinit(arena);
        return err;
    }
    var execution = command_backend.completion orelse
        toolExecutionResultFromDispatch(dispatched, dispatch_metadata);
    execution.model_output = dispatched.body;
    if (dispatch_metadata.status_detail) |detail| execution.status_detail = detail;
    return execution;
}

fn resolveToolDispatchPrelude(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    classification_complete: bool,
) !ToolDispatchPrelude {
    if (!classification_complete) {
        if (try checkToolAvailability(ctx, arena, call)) |reason| {
            return .{ .completed = semanticFailure(reason) };
        }
    }
    if (registeredToolSpec(ctx, call.name) != null) return .registered_static;
    const mcp_runtime = mcpRuntimeCapabilities(ctx);
    return switch (tool_mcp_registry.resolve(
        ctx.advertised_dynamic_tool_names,
        mcp_runtime,
        call.name,
    )) {
        .registered => |tool| .{ .registered_dynamic = tool },
        .not_selected => .{ .completed = semanticFailure(
            try tool_mcp_runtime.notSelectedOutput(arena, call.name),
        ) },
        .unsupported => .{ .completed = semanticFailure(
            try std.fmt.allocPrint(arena, "Unsupported tool: {s}", .{call.name}),
        ) },
    };
}

const McpProgressBridge = struct {
    ctx: Context,
};

fn emitMcpProgress(raw_context: *anyopaque, progress: tool_mcp_runtime.Progress) void {
    const bridge: *McpProgressBridge = @ptrCast(@alignCast(raw_context));
    var clipped_buf: [256]u8 = undefined;
    var generated_buf: [96]u8 = undefined;
    const text = if (progress.message) |message|
        text_utils.clippedLabel(&clipped_buf, message, clipped_buf.len)
    else if (progress.total) |total|
        std.fmt.bufPrint(
            &generated_buf,
            "MCP progress {d:.2}/{d:.2}",
            .{ progress.progress, total },
        ) catch "MCP progress"
    else
        std.fmt.bufPrint(
            &generated_buf,
            "MCP progress {d:.2}",
            .{progress.progress},
        ) catch "MCP progress";
    if (bridge.ctx.on_mcp_progress) |publish| {
        if (bridge.ctx.output_chunk_lifecycle_id) |lifecycle_id| {
            publish(
                bridge.ctx.mcp_progress_ctx orelse bridge.ctx.output_chunk_ctx,
                lifecycle_id,
                text,
            );
            return;
        }
    }
    bridge.ctx.on_output_chunk(
        bridge.ctx.output_chunk_ctx,
        bridge.ctx.output_chunk_lifecycle_id,
        .stdout,
        text,
    ) catch |err| {
        telemetry.log(.err, "mcp", bridge.ctx.telemetry_ctx, "failed to publish MCP progress err={s}", .{@errorName(err)});
    };
}

fn executeRegisteredTool(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
    authority: command_admission.ToolExecutionAuthority,
    authorized_image_catalog: []const types.ImageAttachment,
    registry: tool_dispatch.Registry,
) !ToolExecutionResult {
    var selected_dynamic_tool_sink = SelectedDynamicToolSinkState{ .allocator = arena };
    var context_notice_sink = ContextNoticeSinkState{ .allocator = arena };
    var command_backend = RunCommandBackendState{ .runtime = ctx };
    var look_provider = LookProviderState{
        .runtime = ctx,
        .authorized_image_catalog = authorized_image_catalog,
    };
    var ask_model_provider = AskModelProviderState{ .runtime = ctx };
    var mcp_progress_bridge = McpProgressBridge{ .ctx = ctx };
    var mcp_call_status: ?tool_mcp_runtime.CallStatus = null;
    var mcp_execution_error: ?anyerror = null;
    var dispatch_metadata: DispatchMetadata = .{};
    var subagent_provider = SubagentProviderState{
        .runtime = ctx,
    };
    var dispatch_ctx = typedDispatchContextForCall(&ctx, arena, call);
    dispatch_metadata.attach(&dispatch_ctx);
    var result_commit_token: ?result_commit.Token = null;
    dispatch_ctx.result_commit_sink = &result_commit_token;
    dispatch_ctx.execution_authority = authority;
    dispatch_ctx.mcp_call_options = .{
        .telemetry_ctx = ctx.telemetry_ctx,
        .expected_runtime_generation = ctx.expected_mcp_runtime_generation,
        .expected_binding = ctx.expected_mcp_binding,
        .cancel_flag = dispatch_ctx.cancel_flag,
        .progress = if (ctx.speculating) null else .{
            .context = @ptrCast(&mcp_progress_bridge),
            .callback = emitMcpProgress,
        },
        .input_responder = ctx.mcp_input_responder,
        .access = ctx.mcp_access,
    };
    dispatch_ctx.mcp_call_status_sink = &mcp_call_status;
    const tool = registry.lookup(call.name).?;
    dispatch_ctx.captured_command_host = tool.captured_command_host;
    switch (tool.runtime_provider) {
        .none => {},
        .run_command => dispatch_ctx.run_command_backend = .{
            .ctx = &command_backend,
            .execute_fn = executeRunCommandBackend,
        },
        .look => dispatch_ctx.look_provider = .{
            .ctx = &look_provider,
            .execute_fn = executeLookProvider,
        },
        .ask_model => dispatch_ctx.ask_model_provider = .{
            .ctx = &ask_model_provider,
            .execute_fn = executeAskModelProvider,
        },
        .subagent => dispatch_ctx.subagent_provider = .{
            .context = &subagent_provider,
            .execute_fn = executeSubagentProvider,
        },
    }
    dispatch_ctx.mcp_execution_error_sink = &mcp_execution_error;
    attachSelectedDynamicToolSink(&dispatch_ctx, &selected_dynamic_tool_sink);
    attachContextNoticeSink(&dispatch_ctx, &context_notice_sink);
    const dispatched = try tool_dispatch.dispatchAuthorizedToolCall(
        dispatch_ctx,
        registry,
        call,
        &dispatch_metadata.status_detail,
    );
    if (command_backend.execution_error) |err| {
        dispatched.deinit(arena);
        return err;
    }
    if (look_provider.execution_error) |err| {
        dispatched.deinit(arena);
        return err;
    }
    if (ask_model_provider.execution_error) |err| {
        dispatched.deinit(arena);
        return err;
    }
    if (mcp_execution_error) |err| {
        dispatched.deinit(arena);
        if (err == error.McpAdvertisedToolChanged) return refreshChangedMcpTool(ctx, arena, call.name);
        return err;
    }

    var execution = if (command_backend.completion) |completion|
        completion
    else if (look_provider.completion) |completion|
        completion
    else if (ask_model_provider.completion) |completion|
        completion
    else
        toolExecutionResultFromDispatch(dispatched, dispatch_metadata);
    execution.model_output = dispatched.body;
    if (dispatch_metadata.status_detail) |detail| execution.status_detail = detail;
    if (mcp_call_status == .input_required or
        (execution.status == .failure and
            tool_mcp_feature_dispatch.isInputRequiredFailure(execution.model_output)))
    {
        execution.finish_turn = true;
        execution.status_detail = "McpInputRequired";
    }
    execution.selected_dynamic_tools = selected_dynamic_tool_sink.tools.items;
    execution.context_notices = context_notice_sink.notices.items;
    execution.skill_discovery_notices = context_notice_sink.skill_notices.items;
    execution.result_commit = result_commit_token;
    if (dispatch_ctx.cancel_flag.?.load(.seq_cst) and
        tool_dispatch.toolActivityKind(registry, call.name) == .command)
    {
        execution.cancelled = true;
    }
    return execution;
}

const RunCommandBackendState = struct {
    runtime: Context,
    completion: ?ToolExecutionResult = null,
    execution_error: ?anyerror = null,
};

fn executeRunCommandBackend(
    maybe_ctx: ?*anyopaque,
    dispatch_ctx: tool_dispatch.DispatchContext,
    request: tool_dispatch.RunCommandRequest,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const raw_ctx = maybe_ctx orelse unreachable;
    const state: *RunCommandBackendState = @ptrCast(@alignCast(raw_ctx));
    const authority = switch (dispatch_ctx.execution_authority orelse {
        state.execution_error = error.InvalidRunCommandExecutionAuthority;
        return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
    }) {
        .run_command => |command_authority| command_authority,
        .ordinary, .file_mutation, .look_paths => {
            state.execution_error = error.InvalidRunCommandExecutionAuthority;
            return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
        },
    };
    const execution = toolRunCommand(
        state.runtime,
        dispatch_ctx.allocator,
        request,
        authority,
    ) catch |err| {
        state.execution_error = err;
        return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
    };
    state.completion = execution;
    return switch (execution.status) {
        .success => .{ .success = @constCast(execution.model_output) },
        .failure => .{ .failure = @constCast(execution.model_output) },
    };
}

const DispatchMetadata = struct {
    model_content_kind: tool_dispatch.ModelContentKind = .ordinary,
    status_detail: ?[]u8 = null,
    inner_usage: ?types.ToolUsage = null,
    web_search_completion: ?types.WebSearchCompletion = null,
    web_fetch_completion: ?types.WebFetchCompletion = null,
    tool_result_memory: ?types.ToolResultMemory = null,
    command_result_json: ?[]const u8 = null,

    fn attach(self: *DispatchMetadata, ctx: *tool_dispatch.DispatchContext) void {
        ctx.model_content_kind_sink = &self.model_content_kind;
        ctx.inner_usage_sink = &self.inner_usage;
        ctx.web_search_completion_sink = &self.web_search_completion;
        ctx.web_fetch_completion_sink = &self.web_fetch_completion;
        ctx.tool_result_memory_sink = &self.tool_result_memory;
        ctx.command_result_json_sink = &self.command_result_json;
    }
};

fn toolExecutionResultFromDispatch(
    result: tool_dispatch.AuthorizedDispatchResult,
    metadata: DispatchMetadata,
) ToolExecutionResult {
    var memory = metadata.tool_result_memory;
    if (result.images.len > 0) {
        var rich_memory = memory orelse types.ToolResultMemory{};
        rich_memory.tool_images = result.images;
        memory = rich_memory;
    }
    return switch (result.status) {
        .success => .{
            .model_content_kind = metadata.model_content_kind,
            .model_output = result.body,
            .status_detail = metadata.status_detail,
            .inner_usage = metadata.inner_usage,
            .web_search_completion = metadata.web_search_completion,
            .web_fetch_completion = metadata.web_fetch_completion,
            .tool_result_memory = memory,
            .command_result_json = metadata.command_result_json,
        },
        .failure => .{
            .status = .failure,
            .model_output = result.body,
            .status_detail = metadata.status_detail,
            .inner_usage = metadata.inner_usage,
            .web_search_completion = metadata.web_search_completion,
            .web_fetch_completion = metadata.web_fetch_completion,
            .tool_result_memory = memory,
            .command_result_json = metadata.command_result_json,
        },
    };
}

pub fn snapshotMcpDefinition(ctx: Context, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
    const runtime = ctx.mcp_ctx orelse return .unavailable;
    const snapshot = ctx.mcp_snapshot_tool orelse return .unavailable;
    return snapshot(runtime, arena, name, known, ctx.permission_rules, ctx.context_limits, ctx.mcp_access);
}

fn refreshChangedMcpTool(ctx: Context, arena: Allocator, name: []const u8) !ToolExecutionResult {
    var unavailable_output: []const u8 = "MCP tool definition changed before execution and is no longer available. Search for current tools.";
    var notice: ?[]const u8 = null;
    if (ctx.mcp_ctx) |runtime_context| if (ctx.mcp_tool_schema) |schema_fn| {
        const current = try schema_fn(runtime_context, arena, name, ctx.permission_rules, ctx.context_limits, ctx.mcp_access, runtimeCancelFlag(ctx), ctx.telemetry_ctx);
        if (current) |projection| switch (projection) {
            .selected => |payload| {
                const selected = try arena.alloc(tool_mcp_runtime.SelectedTool, 1);
                selected[0] = .{ .name = name, .schema_json = payload.model_output, .mcp_binding = payload.mcp_binding };
                return .{
                    .status = .failure,
                    .model_output = "MCP tool definition changed before execution. Its current schema is loaded; review it before issuing a new call.",
                    .selected_dynamic_tools = selected,
                    .context_notices = if (payload.notice) |value| notices: {
                        const values = try arena.alloc([]const u8, 1);
                        values[0] = value;
                        break :notices values;
                    } else &.{},
                };
            },
            .rejected => |payload| {
                unavailable_output = payload.model_output;
                notice = payload.notice;
            },
        };
    };
    const retired = try arena.alloc([]const u8, 1);
    retired[0] = name;
    return .{
        .status = .failure,
        .model_output = unavailable_output,
        .retired_dynamic_tool_names = retired,
        .context_notices = if (notice) |value| notices: {
            const values = try arena.alloc([]const u8, 1);
            values[0] = value;
            break :notices values;
        } else &.{},
    };
}

const SelectedDynamicToolSinkState = struct {
    allocator: Allocator,
    tools: std.ArrayList(tool_mcp_runtime.SelectedTool) = .empty,
};

const ContextNoticeSinkState = struct {
    allocator: Allocator,
    notices: std.ArrayList([]const u8) = .empty,
    skill_notices: std.ArrayList(skill_contract.DiscoveryNotice) = .empty,
};

fn attachContextNoticeSink(dispatch_ctx: *tool_dispatch.DispatchContext, state: *ContextNoticeSinkState) void {
    dispatch_ctx.context_notice_ctx = state;
    dispatch_ctx.on_context_notice = recordContextNoticeForDispatch;
    dispatch_ctx.on_skill_discovery_notice = recordSkillDiscoveryNoticeForDispatch;
}

fn recordContextNoticeForDispatch(raw_ctx: ?*anyopaque, notice: []const u8) error{OutOfMemory}!void {
    const state_ptr = raw_ctx.?;
    const state: *ContextNoticeSinkState = @ptrCast(@alignCast(state_ptr));
    const duplicate = try state.allocator.dupe(u8, notice);
    errdefer state.allocator.free(duplicate);
    try state.notices.append(state.allocator, duplicate);
}

fn recordSkillDiscoveryNoticeForDispatch(raw_ctx: ?*anyopaque, notice: skill_contract.DiscoveryNotice) error{OutOfMemory}!void {
    const state: *ContextNoticeSinkState = @ptrCast(@alignCast(raw_ctx.?));
    const owned = try skill_contract.dupeDiscoveryNotice(state.allocator, notice);
    errdefer skill_contract.freeDiscoveryNotice(state.allocator, owned);
    try state.skill_notices.append(state.allocator, owned);
}

fn attachSelectedDynamicToolSink(
    dispatch_ctx: *tool_dispatch.DispatchContext,
    state: *SelectedDynamicToolSinkState,
) void {
    dispatch_ctx.selected_dynamic_tool_ctx = state;
    dispatch_ctx.on_selected_dynamic_tool = recordSelectedDynamicToolForDispatch;
}

fn recordSelectedDynamicToolForDispatch(
    raw_ctx: ?*anyopaque,
    name: []const u8,
    schema_json: []const u8,
    binding: ?tool_mcp_runtime.Binding,
) error{OutOfMemory}!void {
    const state_ptr = raw_ctx.?;
    const state: *SelectedDynamicToolSinkState = @ptrCast(@alignCast(state_ptr));
    const owned_name = try state.allocator.dupe(u8, name);
    errdefer state.allocator.free(owned_name);
    const owned_schema_json = try state.allocator.dupe(u8, schema_json);
    errdefer state.allocator.free(owned_schema_json);
    try state.tools.append(state.allocator, .{ .name = owned_name, .schema_json = owned_schema_json, .mcp_binding = binding });
}

/// Ordinary read admission without a model review or human permission prompt.
pub fn authorizeReviewRead(ctx: *const Context, alloc: Allocator, path: []const u8) !bool {
    var noninteractive = ctx.*;
    noninteractive.permission_prompter = null;
    noninteractive.auto_classifier = permission_auto_classifier.Classifier.disabled();
    noninteractive.permission_reviewer_provider = null;
    noninteractive.review_model = null;
    return authorizeReadForDispatch(@ptrCast(&noninteractive), alloc, path);
}

fn authorizeReadForDispatch(raw_context: *anyopaque, backing_allocator: Allocator, path: []const u8) !bool {
    const ctx: *const Context = @ptrCast(@alignCast(raw_context));
    const read_tool = ctx.tool_registry.lookup("read_file") orelse return false;
    if (read_tool.executor_kind != .read_file or read_tool.permission_target_kind != .path_existing) return false;
    if (path.len == 0 or path.len > std.fs.max_path_bytes or
        !std.unicode.utf8ValidateSlice(path) or std.mem.findScalar(u8, path, 0) != null or
        std.mem.startsWith(u8, path, "~")) return false;
    var scratch = std.heap.ArenaAllocator.init(backing_allocator);
    defer scratch.deinit();
    const alloc = scratch.allocator();
    var input = ctx.admissionInput();
    const scope = input.access_scope orelse workspace_access.AccessScope.primaryOnly(ctx.workspace_root);
    const target = if (std.fs.path.isAbsolute(path))
        try std.fs.path.resolve(alloc, &.{path})
    else
        try std.fs.path.resolve(alloc, &.{ scope.primary_directory, path });
    if (!scope.contains(target)) return false;
    const arguments = try std.json.Stringify.valueAlloc(alloc, .{ .path = target }, .{});
    input.host_read_target = target;
    var saved_state: ?session_permission_state.State = null;
    defer if (saved_state) |*state| state.deinit(alloc);
    if (input.session_permission_state == null) {
        if (input.session_permission_state_provider) |provider| {
            saved_state = try provider.snapshot(alloc);
            input.session_permission_state = &saved_state.?;
            input.session_permission_state_provider = null;
        }
    }
    // Like checkpoint capture, automatic bulk collection must honor every
    // saved read-range/search deny for this path, without widening exact allows.
    // Full access retains the ordinary policy bypass explicitly selected by host.
    if (ctx.permission_mode != .full_access) {
        if (input.session_permission_state) |state| {
            if (session_permission_state.checkpointPathDenied(state.*, target, false) catch |err| {
                telemetry.log(.warn, "tool", ctx.telemetry_ctx, "read permission checkpoint lookup failed err={s}", .{@errorName(err)});
                return false;
            }) return false;
        }
    }
    const read_call: ToolCall = .{
        .id = "host-read",
        .name = "read_file",
        .arguments_json = arguments,
    };
    if (ctx.speculating) return tool_admission.allowsSpeculation(input, alloc, read_call, ctx.permission_mode, ctx.session_grants, false);
    const outcome = try tool_admission.requestPermissionOutcome(input, alloc, read_call, ctx.permission_mode, ctx.session_grants);
    if (outcome.tool_failure != null) return false;
    return switch (outcome.decision) {
        .once, .always => true,
        .deny, .policy_denied, .permission_required => false,
    };
}

// The runtime supplies the authenticated machine/app target, not a bare app
// or a policy identity reconstructed from the model's machine argument.
fn admitDesktopAction(
    raw_context: *anyopaque,
    alloc: Allocator,
    action_json: []const u8,
    app: []const u8,
    window_title: []const u8,
    _: bool,
) !computer_runtime_mod.AdmissionResult {
    const original: *const Context = @ptrCast(@alignCast(raw_context));
    if (original.lifecycle_scope.kind == .subagent) return .{
        .denial = try alloc.dupe(u8, "desktop control is not available to subagents"),
    };
    var ctx = original.*;
    var policy_state: session_permission_state.State = undefined;
    if (ctx.read_action_authority) |authority| {
        const policy = try authority.resolve_fn(authority.context, alloc);
        policy_state = policy.state;
        ctx.permission_mode = policy.mode;
        ctx.permission_rules = policy.rules;
        ctx.permission_grants = policy.grants;
        ctx.session_grants = policy.grants;
        ctx.permission_state_override = &policy_state;
    }
    const action_request: tool_admission.DesktopActionPermissionRequest = .{
        .call_id = if (ctx.output_chunk_lifecycle_id) |id| id.call_id else "desktop",
        .action_json = action_json,
        .app = app,
        .window_title = window_title,
    };
    var outcome = try tool_admission.requestDesktopActionPermissionOutcome(
        ctx.admissionInput(),
        alloc,
        action_request,
        ctx.permission_mode,
        ctx.session_grants,
    );
    if (outcome.tool_failure == null and !outcome.decision.isDenied()) {
        if (ctx.read_action_authority) |authority| {
            const policy = try authority.resolve_fn(authority.context, alloc);
            policy_state = policy.state;
            ctx.permission_mode = policy.mode;
            ctx.permission_rules = policy.rules;
            ctx.permission_grants = policy.grants;
            ctx.session_grants = policy.grants;
            ctx.permission_state_override = &policy_state;
            outcome = try tool_admission.revalidateDesktopActionPermissionOutcome(
                ctx.admissionInput(),
                alloc,
                action_request,
                ctx.permission_mode,
                ctx.session_grants,
                outcome,
            );
        }
    }
    if (outcome.tool_failure) |failure| return .{ .denial = try alloc.dupe(u8, failure) };
    if (outcome.decision.isDenied()) {
        const reason = outcome.denial_reason orelse types.ToolPermissionDenialReason.permission_required;
        const review_feedback = switch (reason) {
            .review_caution, .review_evidence_incomplete, .review_unavailable => true,
            else => false,
        };
        const denial = if (review_feedback)
            try tool_result_errors.toolReviewHeldJson(
                alloc,
                "desktop",
                reason,
                if (outcome.auto_review_result) |result| result.rationale else null,
                outcome.auto_review_failure,
            )
        else
            try tool_result_errors.toolPermissionDeniedJson(alloc, "desktop", reason);
        return .{ .denial = denial, .review_feedback = review_feedback };
    }
    if (outcome.decision == .always) {
        const authority = ctx.read_action_authority orelse return .{
            .denial = try alloc.dupe(u8, "desktop session grant authority is unavailable"),
        };
        const grant = authority.grant_fn orelse return .{
            .denial = try alloc.dupe(u8, "desktop session grant persistence is unavailable"),
        };
        const args = try parseToolArgsObject(alloc, action_json);
        const action_name = try tool_args.requiredStringArg(args, "action");
        const target = try permissions.desktopPermissionTarget(alloc, app);
        try grant(authority.context, permissions.desktopPermissionNameForAction(action_name), target);
    }
    return .{};
}

// The caller owns this Context until synchronous dispatch returns. Taking a
// pointer prevents a returned capability from borrowing this helper's copy.
fn typedDispatchContext(ctx: *const Context, arena: Allocator) tool_dispatch.DispatchContext {
    var capabilities = tool_dispatch.ToolCapabilities.for_host(
        host_capabilities.current(),
    );
    capabilities.web_search_runtime_ready = ctx.web_search_runtime_ready and ctx.web_search_backend != null;
    return .{
        .allocator = arena,
        .telemetry_ctx = ctx.telemetry_ctx,
        .turn_capture = ctx.turn_capture,
        .is_root = ctx.lifecycle_scope.kind != .subagent and ctx.subagent_work_id == null,
        .current_turn_messages = ctx.current_turn_messages,
        .permission_mode = ctx.permission_mode,
        .tool_call_mode = ctx.tool_call_mode,
        .read_authority = .{
            .context = @ptrCast(@constCast(ctx)),
            .authorize_fn = authorizeReadForDispatch,
        },
        .computer_runtime = if (ctx.lifecycle_scope.kind != .subagent) ctx.computer_runtime else null,
        .computer_admission = if (ctx.lifecycle_scope.kind != .subagent and ctx.computer_runtime != null) .{
            .telemetry_ctx = ctx.telemetry_ctx,
            .context = @ptrCast(@constCast(ctx)),
            .check_fn = admitDesktopAction,
        } else null,
        .computer_turn_id = ctx.root_turn_id,
        .native_computer = nativeComputerForContext(ctx.*) != .none,
        .native_vision = ctx.native_vision,
        .workspace_root = ctx.workspace_root,
        .access_scope = ctx.access_scope,
        .workspace_discovery_memo = ctx.workspace_discovery_memo,
        .change_tracker = ctx.tracker,
        .skills_dir = ctx.skills_dir,
        .skill_locations = ctx.skill_locations,
        .banned_skill_names = ctx.banned_skill_names,
        .context_limits = ctx.context_limits,
        .ignored_list_entries = ctx.ignored_list_entries,
        .max_list_entries = ctx.max_list_entries,
        .max_read_file_bytes = ctx.max_read_file_bytes,
        .max_read_file_lines = ctx.max_read_file_lines,
        .max_read_file_line_len = ctx.max_read_file_line_len,
        .max_tool_result_bytes = ctx.max_tool_result_bytes,
        .tool_result_dir = ctx.tool_result_dir,
        .session_child_capability = ctx.session_child_capability,
        .ephemeral_command_replay = ctx.ephemeral_command_replay,
        .terminal_client = ctx.terminal_client,
        .managed_executions = ctx.managed_executions,
        .command_artifact_dir = ctx.command_artifact_dir,
        .terminal_owner_session_id = ctx.lifecycle_scope.session_id,
        .terminal_transport_role = switch (ctx.lifecycle_scope.kind) {
            .interactive, .subagent => .interactive,
            .ask => .headless,
            .acp => .acp,
        },
        .lifecycle_allocator = ctx.session_allocator,
        .cancel_flag = runtimeCancelFlag(ctx.*),
        .output_chunk_lifecycle_id = ctx.output_chunk_lifecycle_id,
        .output_chunk_ctx = ctx.output_chunk_ctx,
        .on_output_chunk = ctx.on_output_chunk,
        .command_timeout_ms = ctx.command_timeout_ms,
        .ask_question_ctx = if (ctx.interaction_broker != null)
            @ptrCast(@constCast(ctx))
        else if (ctx.interactive)
            ctx.worker
        else
            null,
        .ask_question_batch = if (ctx.interaction_broker != null)
            requestQuestionBatchWithBroker
        else if (ctx.interactive)
            requestQuestionBatchWithWorker
        else
            null,
        .web_fetch_runtime = ctx.web_fetch_runtime,
        .web_fetch_artifact_store = ctx.web_fetch_artifact_store,
        .web_fetch_artifact_error = ctx.web_fetch_artifact_error,
        .tool_capabilities = capabilities,
        .web_search_backend = ctx.web_search_backend,
        .web_search_progress_ctx = ctx.web_search_progress_ctx,
        .on_web_search_progress = ctx.on_web_search_progress,
        .web_fetch_progress_ctx = ctx.web_fetch_progress_ctx,
        .on_web_fetch_progress = ctx.on_web_fetch_progress,
        .host_tool_provider = ctx.host_tool_provider,
        .visual_host = if (ctx.visual_host) |bridge| visual: {
            var routed = bridge;
            routed.root_turn_id = ctx.root_turn_id;
            break :visual routed;
        } else null,
        .mcp_ctx = ctx.mcp_ctx,
        .mcp_call_tool = ctx.mcp_call_tool,
        .mcp_search_tools = ctx.mcp_search_tools,
        .mcp_tool_schema = ctx.mcp_tool_schema,
        .mcp_call_feature = ctx.mcp_call_feature,
        .mcp_access = ctx.mcp_access,
        .mcp_input_responder = ctx.mcp_input_responder,
        .mcp_permission_rules = if (ctx.permission_mode == .full_access)
            .{}
        else
            ctx.permission_rules,
    };
}

fn terminal_lease_cleanup_dispatch_context(
    ctx: *const Context,
    arena: Allocator,
) tool_dispatch.DispatchContext {
    var dispatch = typedDispatchContext(ctx, arena);
    dispatch.cancel_flag = null;
    return dispatch;
}

pub fn release_agent_terminal_lease(ctx: Context, session_id: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(ctx.session_allocator);
    defer mem_utils.deinit_arena(arena_state);
    return shell_impl.releaseAgentWriteLease(
        terminal_lease_cleanup_dispatch_context(&ctx, arena_state.allocator()),
        session_id,
    );
}

const QuestionBridgeError = Allocator.Error || error{RequestIdExhausted};

fn requestQuestionBatchWithBroker(
    raw_ctx: ?*anyopaque,
    response_alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
) anyerror!?[][]u8 {
    const ctx: *const Context = @ptrCast(@alignCast(raw_ctx.?));
    return ctx.interaction_broker.?.requestQuestions(response_alloc, entries, .{ .root_turn_id = ctx.root_turn_id, .origin = ctx.interaction_origin, .tool_call_id = if (ctx.output_chunk_lifecycle_id) |id| id.call_id else null }, runtimeCancelFlag(ctx.*));
}

fn requestQuestionBatchWithWorker(
    raw_ctx: ?*anyopaque,
    response_alloc: Allocator,
    entries: []const types.QuestionBatchEntry,
) QuestionBridgeError!?[][]u8 {
    const worker: *WorkerRuntime = @ptrCast(@alignCast(raw_ctx.?));
    const worker_alloc = std.heap.c_allocator;
    const worker_answers = try worker.requestQuestionBatchAnswerBlocking(worker_alloc, entries);
    defer freeQuestionAnswers(worker_alloc, worker_answers);

    const answers = worker_answers orelse return null;
    const copied_answers = try dupeQuestionAnswers(response_alloc, answers);
    return copied_answers;
}

fn dupeQuestionAnswers(alloc: Allocator, answers: []const []const u8) Allocator.Error![][]u8 {
    const copy = try alloc.alloc([]u8, answers.len);
    errdefer mem_utils.free(alloc, copy);

    var copied: usize = 0;
    errdefer {
        for (copy[0..copied]) |answer| mem_utils.free(alloc, answer);
    }
    while (copied < answers.len) : (copied += 1) {
        copy[copied] = try mem_utils.dupe(alloc, answers[copied]);
    }
    return copy;
}

fn freeQuestionAnswers(alloc: Allocator, maybe_answers: ?[][]u8) void {
    const answers = maybe_answers orelse return;
    for (answers) |answer| mem_utils.free(alloc, answer);
    mem_utils.free(alloc, answers);
}

fn runtimeCancelFlag(ctx: Context) *std.atomic.Value(bool) {
    return ctx.cancel_flag orelse &ctx.worker.worker_cancel_requested;
}

fn typedDispatchContextForCall(
    ctx: *const Context,
    arena: Allocator,
    call: ToolCall,
) tool_dispatch.DispatchContext {
    var dispatch = typedDispatchContext(ctx, arena);
    dispatch.tool_call_id = call.id;
    dispatch.tool_call_name = call.name;
    dispatch.resolved_skill = call.resolved_skill;
    dispatch.structured_result = call.code_origin != null;
    if (std.mem.eql(u8, call.name, "desktop") and nativeComputerForContext(ctx.*) == .anthropic_20251124) {
        // Match the advertisement's full-desktop fallback when legacy native
        // dimensions are unavailable. Other tools never connect to a computer.
        _ = ctx.computer_runtime.?.activeDisplay(arena) catch |err| {
            telemetry.log(.warn, "tool", ctx.telemetry_ctx, "native computer display unavailable; using desktop fallback err={s}", .{@errorName(err)});
            dispatch.native_computer = false;
            return dispatch;
        };
    }
    return dispatch;
}

pub fn prepareSkillCall(ctx: Context, arena: Allocator, call: ToolCall, locations: ?*const skill_contract.Locations) !skill_contract.CallPreparation {
    const tool = ctx.tool_registry.lookup(call.name) orelse return error.UnsupportedTool;
    const prepare = tool.prepare_skill_call_fn orelse return error.UnsupportedTool;
    var dispatch = typedDispatchContextForCall(&ctx, arena, call);
    dispatch.skill_locations = locations;
    return prepare(dispatch, call.arguments_json);
}

const AskModelProviderState = struct {
    runtime: Context,
    completion: ?ToolExecutionResult = null,
    execution_error: ?anyerror = null,
};

fn executeAskModelProvider(
    maybe_ctx: ?*anyopaque,
    dispatch_ctx: tool_dispatch.DispatchContext,
    input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const state: *AskModelProviderState = @ptrCast(@alignCast(maybe_ctx.?));
    if (dispatch_ctx.execution_authority == null or dispatch_ctx.execution_authority.? != .ordinary) {
        state.execution_error = error.InvalidAskModelExecutionAuthority;
        return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
    }
    const execution = executeAskModelRequest(
        state.runtime,
        dispatch_ctx.allocator,
        input.as(ask_model_impl.Input).args_json,
    ) catch |err| {
        state.execution_error = err;
        return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
    };
    state.completion = execution;
    return switch (execution.status) {
        .success => .{ .success = @constCast(execution.model_output) },
        .failure => .{ .failure = @constCast(execution.model_output) },
    };
}

fn executeAskModelRequest(ctx: Context, alloc: Allocator, args_json: []const u8) !ToolExecutionResult {
    var config: ask_model_executor.Config = .{
        .stream_provider = ctx.agent_stream_provider,
        .model = ctx.model,
        .model_provider = ctx.provider.label(),
        .credential = if (ctx.credential_source == .host_managed) .host_managed else .{ .direct = .{
            .secret_bytes = ctx.api_key,
            .source = ctx.credential_source,
            .account_id = ctx.account_id,
        } },
        .session_id = ctx.lifecycle_scope.session_id,
        .retry_count = ctx.gateway_retry_count,
        .cancel_flag = ctx.cancel_flag,
        .usage = &ctx.session.usage,
        .usage_allocator = ctx.session_allocator,
        .turn = ctx.ask_model_turn,
        .turn_deadline_ms = ctx.turn_deadline_ms,
        .trace_ctx = ctx.telemetry_ctx,
    };
    // Only the override comes from profile settings. The active session's
    // model, transport and credential remain authoritative when it is unset.
    const override = try config_runtime.loadCodeLlmModel(alloc, ctx.workspace_root);
    defer if (override) |model| mem_utils.free(alloc, model);
    var credential: ?credentials.Credential = null;
    defer if (credential) |*value| value.deinit(alloc);
    if (override) |model| {
        const selection = config_runtime.resolveModelArgument(ctx.provider_set.registry(), model);
        config.model = selection.model;
        if (selection.provider) |provider| {
            config.model_provider = provider.label();
            const route = ctx.provider_set.route(.{ .provider_id = provider.label(), .model = selection.model }) orelse
                return error.CodeAskModelProviderUnavailable;
            config.stream_provider = route.bundle.agent_stream orelse return error.CodeAskModelProviderUnavailable;
            credential = try credentials.loadDefinitionCredential(alloc, route.definition.*) orelse
                return error.CodeLlmCredentialUnavailable;
            config.credential = .{ .direct = .{
                .secret_bytes = credential.?.token,
                .source = credential.?.source,
                .account_id = credential.?.accountId(),
            } };
        }
    }
    return ask_model_executor.execute(alloc, args_json, config);
}

const LookProviderState = struct {
    runtime: Context,
    authorized_image_catalog: []const types.ImageAttachment,
    completion: ?ToolExecutionResult = null,
    execution_error: ?anyerror = null,
};

fn executeLookProvider(
    maybe_ctx: ?*anyopaque,
    dispatch_ctx: tool_dispatch.DispatchContext,
    input: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const raw_ctx = maybe_ctx orelse unreachable;
    const state: *LookProviderState = @ptrCast(@alignCast(raw_ctx));
    const request = input.as(tool_contracts.look.LookRequest);
    const execution = executeLookRequest(
        state,
        dispatch_ctx.allocator,
        request.*,
        dispatch_ctx.execution_authority orelse {
            state.execution_error = error.InvalidLookExecutionAuthority;
            return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
        },
    ) catch |err| {
        state.execution_error = err;
        return .{ .failure = try dispatch_ctx.allocator.dupe(u8, "") };
    };
    state.completion = execution;
    return switch (execution.status) {
        .success => .{ .success = @constCast(execution.model_output) },
        .failure => .{ .failure = @constCast(execution.model_output) },
    };
}

fn executeLookRequest(
    state: *LookProviderState,
    alloc: Allocator,
    request: tool_contracts.look.LookRequest,
    authority: command_admission.ToolExecutionAuthority,
) !ToolExecutionResult {
    // The look request goes to the configured vision_model through its own
    // adapter and credential; without a route every batch reports the
    // existing look outage instead of borrowing the main model.
    const route = state.runtime.provider_set.visionRoute();
    var credential: ?credentials.Credential = if (route) |resolved|
        try credentials.loadDefinitionCredential(alloc, resolved.definition.*)
    else
        null;
    defer if (credential) |*value| value.deinit(alloc);
    const usable = if (route != null and credential != null) route else null;
    const config: look_executor.Config = .{
        .stream_provider = if (usable) |resolved| resolved.bundle.agent_stream_or_unavailable() else agent_stream_provider.unavailable_provider,
        .model = if (usable) |resolved| resolved.model else "",
        .credential = .{ .direct = .{
            .secret_bytes = if (credential) |value| value.token else "",
            .source = .configured,
        } },
        .session_id = state.runtime.lifecycle_scope.session_id,
        .retry_count = state.runtime.gateway_retry_count,
        .cancel_flag = state.runtime.cancel_flag,
        .usage = &state.runtime.session.usage,
        .usage_allocator = state.runtime.session_allocator,
        .trace_ctx = state.runtime.telemetry_ctx,
        .output_limit = state.runtime.context_limits.image_adapter_output_bytes,
    };
    if (request.image_ids() != null) {
        if (authority != .ordinary) return error.InvalidLookExecutionAuthority;
        return look_executor.executeRequest(
            alloc,
            request,
            state.authorized_image_catalog,
            config,
        );
    }

    const approved_targets = switch (authority) {
        .look_paths => |vision_authority| vision_authority.targets,
        .ordinary, .run_command, .file_mutation => return error.InvalidLookExecutionAuthority,
    };
    const raw_paths = request.paths() orelse return error.InvalidLookExecutionAuthority;
    if (raw_paths.len != approved_targets.len) return error.InvalidLookExecutionAuthority;
    return executeLookPathRequest(state, alloc, request, approved_targets, config);
}

fn executeLookPathRequest(
    state: *LookProviderState,
    alloc: Allocator,
    request: tool_contracts.look.LookRequest,
    approved_targets: []const command_admission.LookPathExecutionTarget,
    config: look_executor.Config,
) !ToolExecutionResult {
    const catalog = try alloc.alloc(types.ImageAttachment, approved_targets.len);
    defer mem_utils.free(alloc, catalog);
    var initialized: usize = 0;

    const snapshot_dir = image_attachments.createTempSnapshotDir(alloc) catch |err| {
        telemetry.log(.err, "tool", state.runtime.telemetry_ctx, "look snapshot directory creation failed err={s}", .{@errorName(err)});
        return lookPathPreparationFailure(alloc, err);
    };
    defer mem_utils.free(alloc, snapshot_dir);
    defer image_attachments.cleanupSnapshotDir(snapshot_dir);
    defer {
        image_attachments.discardImageSnapshots(alloc, catalog[0..initialized]);
        for (catalog[0..initialized]) |image| types.freeImageAttachment(alloc, image);
    }

    for (approved_targets, 0..) |target, index| {
        const image = image_attachments.captureBoundImageAttachment(
            alloc,
            target.canonical_path,
            target.identity,
            index + 1,
            snapshot_dir,
            .{ .cancel_flag = state.runtime.cancel_flag },
        ) catch |err| {
            telemetry.log(.err, "tool", state.runtime.telemetry_ctx, "look image capture failed err={s}", .{@errorName(err)});
            return lookPathPreparationFailure(alloc, err);
        };
        catalog[index] = image;
        initialized += 1;
    }

    const image_ids = try alloc.alloc(usize, catalog.len);
    defer mem_utils.free(alloc, image_ids);
    for (image_ids, 0..) |*image_id, index| image_id.* = index + 1;
    const id_request: tool_contracts.look.LookRequest = .{
        .source = .{ .image_ids = image_ids },
        .focus = request.focus,
    };
    return look_executor.executeRequest(alloc, id_request, catalog, config);
}

fn lookPathFailure(alloc: Allocator, err: anyerror) Allocator.Error!ToolExecutionResult {
    const details = [_]tool_result_errors.Detail{
        .{ .name = "error", .value = .{ .string = @errorName(err) } },
    };
    return .{
        .status = .failure,
        .status_detail = @errorName(err),
        .model_output = try tool_result_errors.toolExecutionFailureJson(alloc, .{
            .tool_name = "look",
            .message = "look could not load an approved image path.",
            .details = &details,
            .suggestion = "Use an existing supported image under 20 MiB, or choose another image.",
        }),
    };
}

fn lookPathImagePreparationFailure(alloc: Allocator) Allocator.Error!ToolExecutionResult {
    const details = [_]tool_result_errors.Detail{
        .{ .name = "error", .value = .{ .string = "ImagePreparationFailed" } },
    };
    return .{
        .status = .failure,
        .status_detail = "ImagePreparationFailed",
        .model_output = try tool_result_errors.toolExecutionFailureJson(alloc, .{
            .tool_name = "look",
            .message = "look could not prepare an approved image path.",
            .details = &details,
            .suggestion = image_attachments.image_preparation_failed_notice,
        }),
    };
}

fn lookPathPreparationFailure(
    alloc: Allocator,
    err: anyerror,
) !ToolExecutionResult {
    return switch (err) {
        error.OutOfMemory, error.Cancelled, error.TimedOut => err,
        error.ImagePreparationFailed => lookPathImagePreparationFailure(alloc),
        else => lookPathFailure(alloc, err),
    };
}

fn semanticFailure(output: []const u8) ToolExecutionResult {
    return .{ .status = .failure, .model_output = output };
}

fn mcpRuntimeCapabilities(ctx: Context) tool_mcp_runtime.RuntimeCapabilities {
    return .{
        .context = ctx.mcp_ctx,
        .has_tool = ctx.mcp_has_tool,
        .validate_tool = ctx.mcp_validate_tool,
        .call_tool = ctx.mcp_call_tool,
        .access = ctx.mcp_access,
    };
}

pub fn withAdvertisedDynamicToolNames(ctx: Context, advertised_dynamic_tool_names: []const []const u8) Context {
    var copy = ctx;
    copy.advertised_dynamic_tool_names = advertised_dynamic_tool_names;
    return copy;
}

const EffectiveCommandTimeout = struct {
    timeout_ms: usize,
    started_ms: i64,
};

fn effectiveCommandTimeout(
    request_timeout_ms: u64,
    ambient_timeout_ms: ?usize,
    ambient_started_ms: ?i64,
    now_ms: i64,
) !EffectiveCommandTimeout {
    const requested = std.math.cast(usize, request_timeout_ms) orelse
        return error.InvalidToolArguments;
    const ambient = ambient_timeout_ms orelse return .{
        .timeout_ms = requested,
        .started_ms = now_ms,
    };
    const ambient_started = ambient_started_ms orelse now_ms;
    const elapsed: usize = if (now_ms <= ambient_started)
        0
    else
        std.math.cast(usize, now_ms - ambient_started) orelse std.math.maxInt(usize);
    return .{
        .timeout_ms = @min(requested, ambient -| elapsed),
        .started_ms = now_ms,
    };
}

fn commandReplayPolicy(
    environment: command_environment.Environment,
    has_replay_capability: bool,
    interactive: bool,
    continued: ?command_replay_store.CapturePolicy,
) ?command_replay_store.CapturePolicy {
    if (continued) |policy| return policy;
    return switch (environment) {
        .workspace_clean => null,
        .legacy => if (has_replay_capability or interactive)
            .best_effort
        else
            null,
        .clean, .user => if (has_replay_capability)
            .required
        else if (interactive)
            .best_effort
        else
            null,
    };
}

fn toolRunCommand(
    ctx: Context,
    arena: Allocator,
    request: tool_dispatch.RunCommandRequest,
    authority: command_admission.CommandExecutionAuthority,
) !ToolExecutionResult {
    const command = request.command;
    const cwd = request.resolved_cwd;
    const command_ctx = command_admission.CommandContext{
        .command = command,
        .resolved_cwd = cwd,
        .target_os = builtin.os.tag,
        .environment = request.environment,
    };
    const timeout = try effectiveCommandTimeout(
        request.timeout_ms,
        ctx.command_timeout_ms,
        ctx.command_timeout_started_ms,
        io_mod.milliTimestamp(),
    );
    const replay_policy = commandReplayPolicy(
        request.environment,
        ctx.session_child_capability != null or
            ctx.ephemeral_command_replay != null,
        ctx.interactive,
        if (ctx.command_replay_capture) |capture| capture.policy() else null,
    );

    if (ctx.workspace_executor) |executor| {
        return executeWorkspaceRunCommand(
            arena,
            request,
            command_ctx,
            authority,
            executor,
            timeout.timeout_ms,
        );
    }
    if (comptime builtin.os.tag == .wasi) return error.WorkspaceUnavailable;

    var route = try execution_router.prepareAuthorizedRoute(arena, command_ctx, authority);
    defer route.deinit(arena);

    const compatibility_result = try tool_dispatch.dispatchRunCommandCompatibility(
        typedDispatchContext(&ctx, arena),
        ctx.tool_registry,
        request,
    );
    if (compatibility_result) |compatibility| {
        if (route != .approved_shell) return error.CommandAdmissionChanged;
        const intercepted_replay = try initCommandReplayCapture(
            arena,
            replay_policy,
            ctx.max_command_output_bytes,
            ctx.max_command_output_bytes,
            ctx.session_child_capability,
            ctx.ephemeral_command_replay,
            ctx.command_replay_capture,
            ctx.command_replay_unavailable,
        );
        const capture = intercepted_replay.capture;
        var transferred = false;
        defer if (!transferred) {
            if (capture) |candidate| candidate.abort(arena);
        };
        var callback = CommandReplayCaptureCallback{
            .alloc = arena,
            .capture = capture,
        };
        const output = switch (compatibility) {
            .success => |body| body,
            .failure => |body| body,
            .rich => {
                compatibility.deinit(arena);
                return error.RichCommandOutputUnsupported;
            },
        };
        if (compatibility == .success and capture != null and output.len > 0) {
            callback.accept(
                ctx.output_chunk_lifecycle_id,
                .stdout,
                output,
            ) catch |err| {
                if (err != error.CommandOutputCaptureFailed) return err;
                return finishCommandToolResult(
                    arena,
                    capture,
                    false,
                    &transferred,
                    null,
                    try command_result_mapping.Command.outputCaptureFailure(arena),
                );
            };
        }
        if (compatibility == .success and ctx.interactive and output.len > 0) {
            try ctx.on_output_chunk(
                ctx.output_chunk_ctx,
                ctx.output_chunk_lifecycle_id,
                .stdout,
                output,
            );
        }
        return finishCommandToolResult(
            arena,
            capture,
            intercepted_replay.unavailable and
                (ctx.command_replay_unavailable or callback.had_accepted_output),
            &transferred,
            null,
            .{
                .status = switch (compatibility) {
                    .success => .success,
                    .failure => .failure,
                    .rich => unreachable,
                },
                .model_output = output,
            },
        );
    }

    const replay_init = try initCommandReplayCapture(
        arena,
        replay_policy,
        ctx.max_command_output_bytes,
        local_executor.foregroundResultComparisonLimit(
            route,
            ctx.max_command_output_bytes,
        ),
        ctx.session_child_capability,
        ctx.ephemeral_command_replay,
        ctx.command_replay_capture,
        ctx.command_replay_unavailable,
    );
    const replay_capture = replay_init.capture;
    var replay_transferred = false;
    defer if (!replay_transferred) {
        if (replay_capture) |capture| capture.abort(arena);
    };
    var replay_callback = CommandReplayCaptureCallback{
        .alloc = arena,
        .capture = replay_capture,
    };

    const routed = local_executor.executePreparedCommand(.{
        .telemetry_ctx = ctx.telemetry_ctx,
        .max_command_output_bytes = ctx.max_command_output_bytes,
        .cancel_flag = runtimeCancelFlag(ctx),
        .output_chunk_lifecycle_id = ctx.output_chunk_lifecycle_id,
        .output_chunk_ctx = ctx.output_chunk_ctx,
        .on_output_chunk = ctx.on_output_chunk,
        .accepted_output_chunk_ctx = if (replay_capture != null) @ptrCast(&replay_callback) else null,
        .on_accepted_output_chunk = if (replay_capture != null) CommandReplayCaptureCallback.onChunk else null,
        .callback_projection = if (ctx.interactive) .raw else .model_safe,
        .timeout_ms = timeout.timeout_ms,
        .timeout_started_ms = timeout.started_ms,
        .command_artifact_capability = ctx.session_child_capability,
        .command_artifact_dir = ctx.command_artifact_dir,
    }, arena, route) catch |err| {
        if (err == error.TimeoutExpired) {
            return finishCommandToolResult(
                arena,
                replay_capture,
                replay_init.unavailable and
                    (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
                &replay_transferred,
                null,
                try command_result_mapping.Command.timeoutFailure(
                    arena,
                    command,
                    cwd,
                    timeout.timeout_ms,
                    timeout.started_ms,
                ),
            );
        }
        if (err == error.CommandOutputCaptureFailed) return finishCommandToolResult(
            arena,
            replay_capture,
            false,
            &replay_transferred,
            null,
            try command_result_mapping.Command.outputCaptureFailure(arena),
        );
        if (err == error.Cancelled and runtimeCancelFlag(ctx).load(.seq_cst)) {
            return finishCommandToolResult(
                arena,
                replay_capture,
                replay_init.unavailable and
                    (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
                &replay_transferred,
                null,
                .{
                    .status = .failure,
                    .cancelled = true,
                    .model_output = "command cancelled\n",
                },
            );
        }
        return err;
    };
    const result = routed.result;

    if (try command_result_mapping.Command.cancelledFailure(arena, result)) |cancelled| {
        return finishCommandToolResult(
            arena,
            replay_capture,
            replay_init.unavailable and
                (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
            &replay_transferred,
            result,
            cancelled,
        );
    }

    if (try command_result_mapping.Command.nonZeroFailure(arena, result)) |failure| {
        return finishCommandToolResult(
            arena,
            replay_capture,
            replay_init.unavailable and
                (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
            &replay_transferred,
            result,
            failure,
        );
    }

    return finishCommandToolResult(
        arena,
        replay_capture,
        replay_init.unavailable and
            (ctx.command_replay_unavailable or replay_callback.had_accepted_output),
        &replay_transferred,
        result,
        .{
            .model_output = result.output,
            .command_result_json = if (result.command_result) |command_result| try command_result.toJson(arena) else null,
        },
    );
}

fn executeWorkspaceRunCommand(
    arena: Allocator,
    request: tool_dispatch.RunCommandRequest,
    command_ctx: command_admission.CommandContext,
    authority: command_admission.CommandExecutionAuthority,
    executor: js_host_workspace.Executor,
    configured_timeout_ms: ?usize,
) !ToolExecutionResult {
    if (std.meta.activeTag(request.environment) != .workspace_clean) return error.InvalidWorkspaceInput;
    var route = try execution_router.prepareAuthorizedRoute(
        arena,
        command_ctx,
        authority,
    );
    defer route.deinit(arena);

    const timeout_ms: u32 = @intCast(@min(
        @max(configured_timeout_ms orelse js_host_workspace.max_timeout_ms, js_host_workspace.min_timeout_ms),
        js_host_workspace.max_timeout_ms,
    ));
    const started_ms = io_mod.milliTimestamp();
    const result = executor.execute(
        arena,
        request.command,
        request.resolved_cwd,
        timeout_ms,
    ) catch |err| {
        if (err == error.WorkspaceDeadline) {
            return command_result_mapping.Command.timeoutFailure(
                arena,
                request.command,
                request.resolved_cwd,
                timeout_ms,
                started_ms,
            );
        }
        return err;
    };
    var replay_transferred = false;
    if (try command_result_mapping.Command.cancelledFailure(arena, result)) |cancelled| {
        return finishCommandToolResult(
            arena,
            null,
            false,
            &replay_transferred,
            result,
            cancelled,
        );
    }
    if (try command_result_mapping.Command.nonZeroFailure(arena, result)) |failure| {
        return finishCommandToolResult(
            arena,
            null,
            false,
            &replay_transferred,
            result,
            failure,
        );
    }
    return finishCommandToolResult(
        arena,
        null,
        false,
        &replay_transferred,
        result,
        .{
            .model_output = result.output,
            .command_result_json = if (result.command_result) |command_result|
                try command_result.toJson(arena)
            else
                null,
        },
    );
}

const CommandReplayCaptureCallback = struct {
    alloc: Allocator,
    capture: ?*command_replay_store.Capture,
    had_accepted_output: bool = false,

    fn onChunk(
        raw_ctx: *anyopaque,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_contract.CommandOutputStream,
        chunk: []const u8,
    ) !void {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        return self.accept(lifecycle_id, stream, chunk);
    }

    fn accept(
        self: *@This(),
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_contract.CommandOutputStream,
        chunk: []const u8,
    ) !void {
        _ = lifecycle_id;
        if (chunk.len == 0) return;
        self.had_accepted_output = true;
        if (self.capture) |capture| {
            switch (capture.policy()) {
                .required => try capture.appendAcceptedRequired(
                    self.alloc,
                    stream,
                    chunk,
                ),
                .best_effort => capture.appendAccepted(self.alloc, stream, chunk),
            }
        }
    }
};

const CommandReplayCaptureInit = struct {
    capture: ?*command_replay_store.Capture = null,
    unavailable: bool = false,
};

fn initCommandReplayCapture(
    arena: Allocator,
    replay_policy: ?command_replay_store.CapturePolicy,
    inline_limit: usize,
    comparison_limit: usize,
    capability: ?*session_child_store.SessionChildCapability,
    ephemeral_store: ?*command_replay_store.EphemeralStore,
    continued_capture: ?*command_replay_store.Capture,
    continued_unavailable: bool,
) !CommandReplayCaptureInit {
    const policy = replay_policy orelse return .{};
    if (continued_unavailable) {
        if (policy == .required) return error.CommandOutputCaptureFailed;
        return .{ .unavailable = true };
    }
    if (continued_capture) |capture| {
        capture.setComparisonLimit(comparison_limit);
        return .{ .capture = capture };
    }
    const capture_inline_limit = if (policy == .required) 0 else inline_limit;
    const capture = (if (capability) |saved|
        command_replay_store.Capture.create(arena, capture_inline_limit, saved)
    else if (ephemeral_store) |ephemeral|
        command_replay_store.Capture.createEphemeral(arena, capture_inline_limit, ephemeral)
    else
        command_replay_store.Capture.create(arena, capture_inline_limit, null)) catch |err| {
        if (policy == .required) return err;
        telemetry.log(.warn, "session", .{}, "command replay capture initialization unavailable err={s}", .{@errorName(err)});
        return .{ .unavailable = true };
    };
    capture.setPolicyBeforeCapture(policy);
    capture.setComparisonLimit(comparison_limit);
    return .{ .capture = capture };
}

fn finishCommandToolResult(
    arena: Allocator,
    capture: ?*command_replay_store.Capture,
    replay_unavailable: bool,
    replay_transferred: *bool,
    process_result: ?command_contract.RunCommandResult,
    result: ToolExecutionResult,
) !ToolExecutionResult {
    var owned = result;
    if (capture) |candidate| switch (candidate.policy()) {
        .required => candidate.sealRequired(arena) catch |err| {
            telemetry.log(.err, "tool", .{}, "command replay capture sealing failed err={s}", .{@errorName(err)});
            owned = try command_result_mapping.Command.outputCaptureFailure(arena);
        },
        .best_effort => {},
    };
    if (process_result) |command_result| {
        if (commandProcessPresentation(command_result)) |presentation| {
            var memory = owned.tool_result_memory orelse types.ToolResultMemory{};
            memory.command_process_presentation = presentation;
            owned.tool_result_memory = memory;
        }
    }
    if (replay_unavailable) {
        var memory = owned.tool_result_memory orelse types.ToolResultMemory{};
        memory.command_output_replay = .unavailable;
        owned.tool_result_memory = memory;
    }
    owned.command_replay_capture = capture;
    if (capture != null) replay_transferred.* = true;
    return owned;
}

fn commandProcessPresentation(
    result: command_contract.RunCommandResult,
) ?types.CommandProcessPresentation {
    const command_result = result.command_result orelse return null;
    const foreground = command_result;
    if (foreground.timed_out) return .timed_out;
    if (foreground.signal) |signal| return .{ .signal = signal };
    if (foreground.exit_code) |exit_code| {
        if (exit_code != 0) return .{ .exit_code = exit_code };
    }
    return null;
}

test "file mutations reject ordinary execution authority without mutating" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeTestFile(tmp.dir, "workspace/existing.txt", "before\n");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var rt = TestRuntime{ .workspace_root = workspace };
    defer rt.deinit(alloc);

    const cases = [_]struct {
        name: []const u8,
        arguments_json: []const u8,
    }{
        .{
            .name = "write_file",
            .arguments_json = "{\"path\":\"created.txt\",\"content\":\"new\\n\"}",
        },
        .{
            .name = "edit_file",
            .arguments_json = "{\"path\":\"existing.txt\",\"old_string\":\"before\",\"new_string\":\"after\"}",
        },
    };

    for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
            .id = "runtime-only",
            .name = case.name,
            .arguments_json = case.arguments_json,
        });
        try std.testing.expectEqual(
            tool_contracts.ToolExecutionStatus.failure,
            result.status,
        );
        try std.testing.expectEqualStrings(
            "file mutation execution authority is invalid",
            result.model_output,
        );
    }

    try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io_mod.getIo(), "workspace/created.txt", .{}),
    );
    var existing = try tmp.dir.openFile(io_mod.getIo(), "workspace/existing.txt", .{});
    defer existing.close(io_mod.getIo());
    const content = try io_mod.readFileToEnd(alloc, &existing, 64);
    defer alloc.free(content);
    try std.testing.expectEqualStrings("before\n", content);
}

const SubagentProviderState = struct {
    runtime: Context,
};

fn subagentProviderFailure(
    alloc: Allocator,
    error_code: []const u8,
    detail: ?[]const u8,
) Allocator.Error!subagent_tool_provider.Result {
    const body = subagent_model_contract.encodeResultAlloc(alloc, .{
        .ok = false,
        .error_code = error_code,
        .result = detail,
    }) catch return error.OutOfMemory;
    return .{ .status = .failure, .body = body };
}

fn executeSubagentProvider(
    raw_context: ?*anyopaque,
    arena: Allocator,
    request: *subagent_model_contract.Request,
    invocation_id: []const u8,
    telemetry_ctx: telemetry.Context,
) subagent_tool_provider.ExecuteError!subagent_tool_provider.Result {
    const state: *SubagentProviderState = @ptrCast(@alignCast(raw_context.?));
    const ctx = state.runtime;
    const host = ctx.subagent_host orelse
        return subagentProviderFailure(arena, "host_unavailable", null);
    const caller_id = ctx.subagent_caller_id orelse
        return subagentProviderFailure(arena, "caller_unavailable", null);
    const identity_epoch = host.issueOperationIdentity(invocation_id);
    const output = host.executeManaged(arena, request, .{
        .telemetry_ctx = telemetry_ctx,
        .locale = ctx.locale,
        .caller_id = caller_id,
        .caller_work_id = ctx.subagent_work_id,
        .root_turn_id = ctx.root_turn_id,
        .invocation_id = invocation_id,
        .parent_permission_mode = ctx.permission_mode,
        .root_user_intent_context = ctx.root_user_intent_context,
        .root_user_messages = ctx.root_user_messages,
        .root_user_evidence_complete = ctx.root_user_evidence_complete,
        .defaults = .{
            .provider = ctx.provider,
            .model = ctx.model,
            .effort = ctx.effort,
            .fast_mode = ctx.fast_mode,
            .conversation_language = ctx.session.languageSnapshot(),
        },
        .max_result_bytes = ctx.max_tool_result_bytes,
        .timestamp_ms = io_mod.milliTimestamp(),
        .identity_epoch = identity_epoch,
        .cancel_flag = runtimeCancelFlag(ctx),
        .steering_worker = if (ctx.interactive) ctx.worker else null,
        .parent_wait_steering = ctx.parent_wait_steering,
        .progress_graph = ctx.progress_graph,
        .model_override_resolver = ctx.model_override_resolver,
    }) catch |err| {
        telemetry.log(.err, "tool", telemetry_ctx, "subagent execution failed err={s}", .{@errorName(err)});
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Cancelled) return error.Cancelled;
        return subagentProviderFailure(arena, "host_failure", @errorName(err));
    };
    return .{
        .status = if (output.success) .success else .failure,
        .body = output.body,
    };
}

fn noopOutput(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_contract.CommandOutputStream, _: []const u8) !void {}

const TestCapturedShellInput = struct {
    command: []u8,
    profile: ?command_environment.Profile,
    timeout_ms: u64,

    fn deinit(self: *TestCapturedShellInput, alloc: Allocator) void {
        mem_utils.free(alloc, self.command);
        alloc.destroy(self);
    }
};

fn decodeTestCapturedShell(
    ctx: tool_dispatch.DispatchContext,
    args_json: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, args_json, .{}) catch
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "invalid captured shell input") };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "invalid captured shell input") };
    }
    for (parsed.value.object.keys()) |name| {
        if (!std.mem.eql(u8, name, "action") and
            !std.mem.eql(u8, name, "command") and
            !std.mem.eql(u8, name, "profile") and
            !std.mem.eql(u8, name, "timeout_ms"))
        {
            return .{ .failure = try mem_utils.dupe(ctx.allocator, "invalid captured shell input") };
        }
    }
    const action = parsed.value.object.get("action") orelse
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "invalid captured shell input") };
    const command = parsed.value.object.get("command") orelse
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "invalid captured shell input") };
    if (action != .string or !std.mem.eql(u8, action.string, "run") or
        command != .string)
    {
        return .{ .failure = try mem_utils.dupe(ctx.allocator, "invalid captured shell input") };
    }
    const profile: ?command_environment.Profile = if (parsed.value.object.get("profile")) |value| blk: {
        if (value == .null) break :blk null;
        if (value != .string) {
            return .{ .failure = try mem_utils.dupe(ctx.allocator, "invalid captured shell input") };
        }
        break :blk std.meta.stringToEnum(
            command_environment.Profile,
            value.string,
        ) orelse return .{ .failure = try ctx.allocator.dupe(
            u8,
            "invalid captured shell input",
        ) };
    } else null;
    const timeout_ms: u64 = if (parsed.value.object.get("timeout_ms")) |value| blk: {
        if (value != .integer or value.integer <= 0) {
            return .{ .failure = try mem_utils.dupe(ctx.allocator, "invalid captured shell input") };
        }
        break :blk @intCast(value.integer);
    } else 600_000;
    const input = try ctx.allocator.create(TestCapturedShellInput);
    errdefer ctx.allocator.destroy(input);
    input.* = .{
        .command = try mem_utils.dupe(ctx.allocator, command.string),
        .profile = profile,
        .timeout_ms = timeout_ms,
    };
    return .{ .input = .{
        .ptr = input,
        .deinit_fn = struct {
            fn deinit(raw: *anyopaque, alloc: Allocator) void {
                const value: *TestCapturedShellInput = @ptrCast(@alignCast(raw));
                value.deinit(alloc);
            }
        }.deinit,
    } };
}

fn testCapturedShellFalse(_: tool_dispatch.ToolInput) bool {
    return false;
}

fn callTestCapturedShell(
    ctx: tool_dispatch.DispatchContext,
    erased: tool_dispatch.ToolInput,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const input = erased.as(TestCapturedShellInput);
    const backend = ctx.run_command_backend orelse return .{
        .failure = try mem_utils.dupe(ctx.allocator, "captured shell backend unavailable"),
    };
    var shell_buffer: [4096]u8 = undefined;
    const configured = shell_resolver.configuredLoginShellInto(&shell_buffer);
    const environment = shell_resolver.environment(
        ctx.allocator,
        configured,
        input.profile,
    ) catch return .{
        .failure = try mem_utils.dupe(ctx.allocator, "captured shell profile unavailable"),
    };
    defer switch (environment) {
        .clean, .user => |path| mem_utils.free(ctx.allocator, path),
        .legacy, .workspace_clean => {},
    };
    return backend.execute(ctx, .{
        .command = input.command,
        .resolved_cwd = ctx.workspace_root,
        .environment = environment,
        .timeout_ms = input.timeout_ms,
    });
}

const test_captured_shell = blk: {
    var tool = test_builtin_tools.shell;
    tool.executor_kind = .run_command;
    tool.decode = decodeTestCapturedShell;
    tool.validate = tool_dispatch.noopValidate;
    tool.call = callTestCapturedShell;
    tool.captured_command_fn = null;
    tool.process_local_fn = null;
    tool.authorized_result_mapper = null;
    tool.reads_only_fn = testCapturedShellFalse;
    tool.irreversible_fn = testCapturedShellFalse;
    break :blk tool;
};

const test_tool_registry = tool_dispatch.Registry{ .tools = &.{
    test_builtin_tools.glob_files,
    test_builtin_tools.grep_files,
    test_builtin_tools.read_file,
    test_builtin_tools.write_file,
    test_builtin_tools.edit_file,
    test_builtin_tools.web_fetch,
    test_builtin_tools.web_search,
    test_captured_shell,
    test_builtin_tools.find_tool,
    test_builtin_tools.skill,
    test_builtin_tools.install_skill,
    test_builtin_tools.subagent,
    test_builtin_tools.ask_user_question,
    test_builtin_tools.read_tool_result,
} };

fn matchesTestRunCommandCompatibility(command: []const u8) bool {
    return std.mem.startsWith(u8, command, "reirin-compatibility-probe");
}

fn executeTestRunCommandCompatibility(
    ctx: tool_dispatch.DispatchContext,
    _: []const u8,
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    return .{ .success = try mem_utils.dupe(ctx.allocator, "registered compatibility\n") };
}

const test_compatible_tool = blk: {
    var tool = test_builtin_tools.install_skill;
    tool.run_command_compatibility = .{
        .matches = matchesTestRunCommandCompatibility,
        .execute = executeTestRunCommandCompatibility,
    };
    break :blk tool;
};

const test_compatibility_registry = tool_dispatch.Registry{ .tools = &.{
    test_captured_shell,
    test_compatible_tool,
} };

fn gatherNoopTestContext(_: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
    return .{};
}

fn appendNoopTestStaticContext(_: context_contract.StaticContextInput, _: Allocator, _: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {}

fn appendNoopTestTransientContext(_: context_contract.TransientContextInput, _: Allocator, _: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {}

const test_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.tool_runtime_context",
    .gather_project_context_fn = gatherNoopTestContext,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = appendNoopTestStaticContext,
    .append_transient_fn = appendNoopTestTransientContext,
} };

const test_review_calls = [_]ToolCall{
    .{ .id = "test-review", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"printf test\",\"timeout_ms\":600000}" },
};
const test_review_root_messages = [_][]const u8{"test root request"};

fn testReviewTurn() permission_auto_classifier.ReviewTurnContext {
    return .{
        .model = "openai/gpt-5",
        .pending_assistant = .{ .role = .assistant, .tool_calls = &test_review_calls },
        .target_call_id = "test-review",
        .origin = .root,
        .trusted_root_context = test_review_root_messages[0],
    };
}

const configured_provider = @import("../config/configured_provider.zig");
const test_vision_definitions = [_]configured_provider.Definition{.{
    .id = "vision",
    .protocol = .@"openai-responses",
    .base_url = "http://127.0.0.1:1/v1",
    .auth = .none,
}};

const TestRuntime = struct {
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    tool_registry: tool_dispatch.Registry = test_tool_registry,
    worker: WorkerRuntime = .{},
    session: SessionRuntime = .{},
    subagent_host: ?*subagent_tool_host.Runtime = null,
    subagent_caller_id: ?[]const u8 = null,
    model: []const u8 = "",
    review_model: ?*provider_set.ReviewModel = null,
    session_allocator: Allocator = std.testing.allocator,
    workspace_root: []const u8 = "/tmp",
    ignored_list_entries: []const []const u8 = &.{},
    skills_dir: []const u8 = "",
    tracker: ?*change_tracker.ChangeTracker = null,
    permission_rules: types.PermissionRuleSet = .{},
    permission_grants: []const PermissionGrant = &.{},
    session_grants: []const PermissionGrant = &.{},
    cancel_flag: ?*std.atomic.Value(bool) = null,
    permission_mode: PermissionMode = .ask,
    max_command_output_bytes: usize = 64 * 1024,
    max_tool_result_bytes: usize = 64 * 1024,
    api_key: []const u8 = "",
    provider: model_provider.ProviderId = .unselected,
    provider_capabilities: provider_set.Bundle.Capabilities = .{
        .reirin_search = true,
        .vision_fallback = true,
    },
    gateway_retry_count: usize = 0,
    gateway_chat_url: []const u8 = "",
    context_limits: context_limits.Values = .{},
    command_artifact_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    command_timeout_ms: ?usize = null,
    interactive: bool = true,
    mcp_ctx: ?*anyopaque = null,
    mcp_has_tool: ?tool_mcp_runtime.HasToolFn = null,
    mcp_call_tool: ?tool_mcp_runtime.CallToolFn = null,
    mcp_tool_schema: ?tool_mcp_runtime.ToolSchemaFn = null,
    mcp_snapshot_tool: ?tool_mcp_runtime.SnapshotToolFn = null,
    mcp_call_feature: ?tool_mcp_runtime.FeatureCallFn = null,
    mcp_input_responder: ?tool_mcp_runtime.InputResponder = null,
    advertised_dynamic_tool_names: []const []const u8 = &.{},
    auto_classifier: permission_auto_classifier.Classifier = .disabled(),
    web_search_runtime_ready: bool = false,
    web_search_backend: ?tool_dispatch.WebSearchBackend = null,
    web_fetch_runtime: ?*web_fetch_runtime.Runtime = null,
    web_fetch_artifact_store: ?*web_fetch_artifacts.Store = null,
    web_fetch_artifact_error: ?anyerror = null,
    web_fetch_progress_ctx: ?*anyopaque = null,
    on_web_fetch_progress: ?tool_dispatch.WebFetchProgressFn = null,
    host_sandbox_default: tool_admission.HostSandboxDefault = .none,

    fn deinit(self: *TestRuntime, alloc: Allocator) void {
        self.worker.deinit(alloc);
        self.session.deinit(alloc);
    }

    fn testVisionBundle(raw: *anyopaque, _: *const configured_provider.Definition) provider_set.Bundle {
        const self: *TestRuntime = @ptrCast(@alignCast(raw));
        return .{ .agent_stream = self.agent_stream_provider };
    }

    fn context(self: *TestRuntime) Context {
        return .{
            .workspace_root = self.workspace_root,
            .ignored_list_entries = self.ignored_list_entries,
            .max_list_entries = 100,
            .max_read_file_bytes = 64 * 1024,
            .max_read_file_lines = 400,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = self.max_command_output_bytes,
            .max_tool_result_bytes = self.max_tool_result_bytes,
            .api_key = self.api_key,
            .agent_stream_provider = self.agent_stream_provider,
            .provider = self.provider,
            .provider_capabilities = self.provider_capabilities,
            .model = self.model,
            .review_model = self.review_model,
            .gateway_retry_count = self.gateway_retry_count,
            // look routes to vision_model; tests serve it from this runtime's stream.
            .provider_set = .{
                .definitions = &test_vision_definitions,
                .vision_model = .{ .provider_id = "vision", .model = "vision-model" },
                .host_configured = .{ .context = @ptrCast(self), .bundle_fn = testVisionBundle },
            },
            .gateway_chat_url = self.gateway_chat_url,
            .agent_step_limit = 0,
            .permission_mode = self.permission_mode,
            .permission_grants = self.permission_grants,
            .session_grants = self.session_grants,
            .permission_rules = self.permission_rules,
            .tool_registry = self.tool_registry,
            .subagent_host = self.subagent_host,
            .subagent_caller_id = self.subagent_caller_id,
            .worker = &self.worker,
            .permission_prompter = if (self.interactive)
                tool_admission.workerPrompter(&self.worker)
            else
                null,
            .cancel_flag = self.cancel_flag,
            .session = &self.session,
            .session_allocator = self.session_allocator,
            .skills_dir = self.skills_dir,
            .context_registry = test_context_registry,
            .context_limits = self.context_limits,
            .output_chunk_ctx = undefined,
            .on_output_chunk = noopOutput,
            .command_artifact_dir = self.command_artifact_dir,
            .session_child_capability = self.session_child_capability,
            .ephemeral_command_replay = self.ephemeral_command_replay,
            .command_timeout_ms = self.command_timeout_ms,
            .tracker = self.tracker,
            .mcp_ctx = self.mcp_ctx,
            .mcp_has_tool = self.mcp_has_tool,
            .mcp_call_tool = self.mcp_call_tool,
            .mcp_tool_schema = self.mcp_tool_schema,
            .mcp_snapshot_tool = self.mcp_snapshot_tool,
            .mcp_call_feature = self.mcp_call_feature,
            .mcp_input_responder = self.mcp_input_responder,
            .advertised_dynamic_tool_names = self.advertised_dynamic_tool_names,
            .auto_classifier = self.auto_classifier,
            .permission_review_turn = testReviewTurn(),
            .web_fetch_runtime = self.web_fetch_runtime,
            .web_fetch_artifact_store = self.web_fetch_artifact_store,
            .web_fetch_artifact_error = self.web_fetch_artifact_error,
            .web_search_runtime_ready = self.web_search_runtime_ready,
            .web_search_backend = self.web_search_backend,
            .web_fetch_progress_ctx = self.web_fetch_progress_ctx,
            .on_web_fetch_progress = self.on_web_fetch_progress,
            .host_sandbox_default = self.host_sandbox_default,
            .interactive = self.interactive,
        };
    }
};

const CancelTestCommandOnOutput = struct {
    flag: *std.atomic.Value(bool),
    needle: []const u8,
    seen: bool = false,

    fn onChunk(ctx: *anyopaque, _: ?types.ToolLifecycleId, _: command_contract.CommandOutputStream, chunk: []const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, chunk, self.needle) == null) return;
        self.seen = true;
        self.flag.store(true, .seq_cst);
    }
};

fn runCommandArgsForTest(alloc: Allocator, command: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"action\":\"run\",\"command\":");
    try std.json.Stringify.value(command, .{}, &out.writer);
    try out.writer.writeAll(",\"timeout_ms\":600000}");
    return out.toOwnedSlice();
}

fn executeTestRunCommand(
    ctx: Context,
    arena: Allocator,
    call: ToolCall,
) !ToolExecutionResult {
    const command_ctx = try tool_admission.runCommandContext(ctx.admissionInput(), arena, call);
    return executeToolCallAuthorized(ctx, .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = call,
        .authority = .{ .run_command = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .configured_rule,
        } } },
        .session_grants = ctx.session_grants,
        .advertised_dynamic_tool_names = ctx.advertised_dynamic_tool_names,
        .max_tool_result_bytes = ctx.max_tool_result_bytes,
    });
}

const TestTelemetry = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn init(alloc: Allocator, content: bool) !TestTelemetry {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const path = try std.fs.path.join(alloc, &.{ root, "telemetry.jsonl" });
        telemetry.configure(.{ .enabled = false, .content = content });
        telemetry.setLogPath(path);
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(self: *TestTelemetry, alloc: Allocator) void {
        telemetry.setLogPath("");
        telemetry.configure(.{});
        alloc.free(self.path);
        self.tmp.cleanup();
    }

    fn read(self: TestTelemetry, alloc: Allocator) ![]u8 {
        telemetry.flush();
        return test_env.readAbsoluteFile(alloc, self.path, 1024 * 1024);
    }
};

test "registered terminal exec preserves invalid execution authority error" {
    var capture = try TestTelemetry.init(std.testing.allocator, false);
    defer capture.deinit(std.testing.allocator);
    var rt = TestRuntime{};
    defer rt.deinit(std.testing.allocator);
    var ctx = rt.context();
    ctx.lifecycle_scope = .{ .kind = .subagent, .workspace_root = rt.workspace_root, .subagent_id = 8 };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = ToolCall{
        .id = "invalid-authority",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf should-not-run\",\"timeout_ms\":600000}",
    };

    try std.testing.expectError(
        error.InvalidRunCommandExecutionAuthority,
        executeToolCallAuthorized(ctx, .{
            .call_allocator = arena,
            .result_allocator = arena,
            .call = call,
            .authority = .ordinary,
            .session_grants = &.{},
            .advertised_dynamic_tool_names = &.{},
            .max_tool_result_bytes = rt.max_tool_result_bytes,
        }),
    );
    const records = try capture.read(std.testing.allocator);
    defer std.testing.allocator.free(records);
    try expectContains(records, "execute_tool shell");
    try expectContains(records, "\"reirin.subagent_id\":8");
    try expectContains(records, "\"reirin.tool.outcome\":\"runtime_failed\"");
    try expectContains(records, "InvalidRunCommandExecutionAuthority");
    try expectNotContains(records, "printf should-not-run");
}

test "execute_tool spans preserve parent context and gate arguments and results" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |content| {
        var capture = try TestTelemetry.init(alloc, content);
        defer capture.deinit(alloc);
        try capture.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "first.txt", .data = "PRIVATE_TOOL_RESULT\n" });
        const root = try io_mod.dirRealpathAlloc(alloc, capture.tmp.dir, ".");
        defer alloc.free(root);
        var rt: TestRuntime = .{ .workspace_root = root, .interactive = false };
        defer rt.deinit(alloc);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var parent = telemetry.startSpan("parent", telemetry.rootContext(11), .internal);
        defer parent.end();
        var parent_ctx = parent.context();
        parent_ctx.step_id = 3;
        parent_ctx.subagent_id = 8;
        const result = try executeToolCallAuthorized(rt.context(), .{
            .telemetry_ctx = parent_ctx,
            .call_allocator = arena.allocator(),
            .result_allocator = arena.allocator(),
            .call = .{ .id = "first", .name = "read_file", .arguments_json = "{\"path\":\"first.txt\"}" },
            .authority = .ordinary,
            .session_grants = &.{},
            .advertised_dynamic_tool_names = &.{},
            .max_tool_result_bytes = 1024,
        });
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
        const text = try capture.read(alloc);
        defer alloc.free(text);
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        var count: usize = 0;
        while (lines.next()) |line| {
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
            defer parsed.deinit();
            const record = parsed.value.object;
            if (!std.mem.eql(u8, record.get("type").?.string, "span")) continue;
            if (!std.mem.eql(u8, record.get("name").?.string, "execute_tool read_file")) continue;
            count += 1;
            var traceparent_buf: [55]u8 = undefined;
            const traceparent = telemetry.traceparent(parent_ctx, &traceparent_buf).?;
            try std.testing.expectEqualStrings(traceparent[3..35], record.get("trace_id").?.string);
            try std.testing.expectEqualStrings(traceparent[36..52], record.get("parent_span_id").?.string);
            const attrs = record.get("attrs").?.object;
            try std.testing.expectEqual(@as(i64, 11), attrs.get("reirin.turn_id").?.integer);
            try std.testing.expectEqual(@as(i64, 3), attrs.get("reirin.step_id").?.integer);
            try std.testing.expectEqual(@as(i64, 8), attrs.get("reirin.subagent_id").?.integer);
            try std.testing.expectEqualStrings("execute_tool", attrs.get("gen_ai.operation.name").?.string);
            try std.testing.expectEqualStrings("first", attrs.get("gen_ai.tool.call.id").?.string);
            try std.testing.expectEqualStrings("succeeded", attrs.get("reirin.tool.outcome").?.string);
            try std.testing.expect(!attrs.get("reirin.tool.truncated").?.bool);
            if (content) {
                try std.testing.expectEqualStrings("{\"path\":\"first.txt\"}", attrs.get("gen_ai.tool.call.arguments").?.string);
                try std.testing.expectEqualStrings(result.model_output, attrs.get("gen_ai.tool.call.result").?.string);
            } else {
                try std.testing.expect(attrs.get("gen_ai.tool.call.arguments") == null);
                try std.testing.expect(attrs.get("gen_ai.tool.call.result") == null);
                try expectNotContains(line, "PRIVATE_TOOL_RESULT");
            }
        }
        try std.testing.expectEqual(@as(usize, 1), count);
    }
}

test "execute_tool command failure spans retain exit status without output content" {
    try test_tier.requireSlow();
    if (comptime @import("../hosts/target.zig").is_wasm) return test_tier.skip(.platform_unsupported, "native tool execution is unavailable on WASM");
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var capture = try TestTelemetry.init(alloc, false);
    defer capture.deinit(alloc);
    var rt: TestRuntime = .{ .workspace_root = home.root, .interactive = false };
    defer rt.deinit(alloc);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try executeTestRunCommand(rt.context(), a, .{
        .id = "command-telemetry",
        .name = "shell",
        .arguments_json = try runCommandArgsForTest(a, "printf COMMAND_TELEMETRY_PAYLOAD; exit 7"),
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    const records = try capture.read(alloc);
    defer alloc.free(records);
    try expectContains(records, "execute_tool shell");
    try expectContains(records, "\"reirin.tool.exit_code\":7");
    try expectContains(records, "\"reirin.tool.outcome\":\"command_failed\"");
    try expectContains(records, "\"reirin.tool.truncated\":false");
    try expectNotContains(records, "COMMAND_TELEMETRY_PAYLOAD");
}

test "tool_prepare spans cover sequential parallel and code-action roots" {
    try test_tier.requireSlow();
    if (comptime @import("../hosts/target.zig").is_wasm) return test_tier.skip(.platform_unsupported, "native tool execution is unavailable on WASM");
    const support = @import("../agent/runtime/tests/support.zig");
    const Fixture = struct {
        runtime: *TestRuntime,
        parallel: bool,
        calls: std.atomic.Value(usize) = .init(0),
        first_pair: std.Io.Event = .unset,

        fn execute(raw: *anyopaque, request: tool_contracts.ToolExecutionRequest) !ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const index = self.calls.fetchAdd(1, .monotonic);
            if (self.parallel and index < 2) {
                if (index == 1) self.first_pair.set(io_mod.getIo());
                try self.first_pair.waitTimeout(io_mod.getIo(), .{ .duration = .{
                    .clock = .awake,
                    .raw = .fromSeconds(5),
                } });
            }
            return executeToolCallAuthorized(self.runtime.context(), request);
        }
    };
    const Mode = enum { sequential, parallel, code };
    const alloc = std.testing.allocator;
    for ([_]Mode{ .sequential, .parallel, .code }) |mode| {
        if (mode == .code and !@import("../agent/runtime/code_action.zig").supported(.lua)) continue;
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const path = try std.fs.path.join(alloc, &.{ home.home, ".reirin", "logs", "telemetry.jsonl" });
        defer alloc.free(path);
        telemetry.setLogPath(path);
        defer telemetry.setLogPath("");
        inline for (.{ "first", "second", "third" }) |name| {
            try home.tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "workspace/" ++ name ++ ".txt", .data = name ++ "\n" });
        }
        const calls = [_]ToolCall{
            .{ .id = "first", .name = "read_file", .arguments_json = "{\"path\":\"first.txt\"}" },
            .{ .id = "second", .name = "read_file", .arguments_json = "{\"path\":\"second.txt\"}" },
            .{ .id = "third", .name = "read_file", .arguments_json = "{\"path\":\"third.txt\"}" },
        };
        const completions = [_]support.FakeCompletion{
            if (mode == .code)
                .{ .content = "<reirin_code>local a = tools.call('read_file', {path='first.txt'})\nlocal b = tools.call('read_file', {path='second.txt'})\nreturn b.result</reirin_code>" }
            else
                .{ .tool_calls = calls[0..2] },
            if (mode == .code)
                .{ .content = "<reirin_code>local c = tools.call('read_file', {path='third.txt'})\nreturn c.result</reirin_code>" }
            else
                .{ .tool_calls = calls[2..] },
            .{ .content = "Finished." },
        };
        var gateway = support.FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        gateway.allow_assistant_tail_continuation = true;
        var fake_deps = support.FakeAgentRuntimeDeps.init(alloc);
        defer fake_deps.deinit();
        var rt: TestRuntime = .{ .workspace_root = home.root, .interactive = false };
        defer rt.deinit(alloc);
        var execution: Fixture = .{ .runtime = &rt, .parallel = mode == .parallel };
        fake_deps.execute_delegate = .{ .ctx = &execution, .run = Fixture.execute };
        var fixture: support.PromptFixture = .{ .workspace_root = home.root };
        var config = fixture.config();
        config.advertised_tool_names = &.{"read_file"};
        config.advertised_functions = &.{test_builtin_tools.read_file.model_schema};
        config.tool_call_mode = if (mode == .code) .code else .native;
        config.code_language = .lua;
        var job = fixture.job();
        job.permission_mode = if (mode == .parallel) .full_access else .ask;
        try support.runFakePrompt(&gateway, &fake_deps, config, job);
        try std.testing.expectEqual(@as(usize, 3), execution.calls.load(.monotonic));
        telemetry.flush();
        const text = try test_env.readAbsoluteFile(alloc, path, 64 * 1024);
        defer alloc.free(text);
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        var prepare_count: usize = 0;
        var previous_step: ?u64 = null;
        while (lines.next()) |line| {
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
            defer parsed.deinit();
            const span = parsed.value.object;
            if (!std.mem.eql(u8, span.get("type").?.string, "span")) continue;
            if (!std.mem.eql(u8, span.get("name").?.string, "reirin.tool_prepare")) continue;
            const attrs = span.get("attrs").?.object;
            try std.testing.expect(attrs.get("reirin.turn_id").?.integer != 0);
            const step: u64 = @intCast(attrs.get("reirin.step_id").?.integer);
            try std.testing.expect(step != 0);
            if (previous_step) |previous| try std.testing.expect(step != previous);
            previous_step = step;
            prepare_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 2), prepare_count);
    }
}

test "captured command compatibility bypasses compound commands" {
    var rt = TestRuntime{ .tool_registry = test_compatibility_registry };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = rt.context();

    try std.testing.expect((try tool_dispatch.dispatchRunCommandCompatibility(typedDispatchContext(&ctx, arena), rt.tool_registry, .{
        .command = "reirin-compatibility-probe; printf shell-fallback",
        .resolved_cwd = "/tmp",
        .environment = .legacy,
        .timeout_ms = 600_000,
    })) == null);

    for ([_]command_environment.Environment{
        .{ .clean = "/bin/zsh" },
        .{ .user = "/bin/zsh" },
    }) |environment| {
        try std.testing.expect((try tool_dispatch.dispatchRunCommandCompatibility(
            typedDispatchContext(&ctx, arena),
            rt.tool_registry,
            .{
                .command = "reirin-compatibility-probe",
                .resolved_cwd = "/tmp",
                .environment = environment,
                .timeout_ms = 600_000,
            },
        )) == null);
    }
}

const TestAutoReview = struct {
    calls: usize = 0,
    decision: permission_auto_classifier.Decision = .clear,
    risk: permission_auto_classifier.Risk = .low,
    rationale: []const u8 = "test automatic review",
    action_tag: ?std.meta.Tag(permission_auto_classifier.Action) = null,
    exact_command: ?[]const u8 = null,
    exact_arguments_json: ?[]const u8 = null,
    file_display_path: ?[]const u8 = null,
    file_additions: usize = 0,
    file_deletions: usize = 0,
    file_review_rows: usize = 0,
    target_path: ?[]const u8 = null,

    fn review(
        raw_ctx: *anyopaque,
        alloc: Allocator,
        request: permission_auto_classifier.ReviewRequest,
    ) anyerror!permission_auto_classifier.ParseOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        self.calls += 1;
        self.target_path = if (request.targets.len > 0)
            request.targets[0].path
        else
            null;
        self.action_tag = std.meta.activeTag(request.action);
        switch (request.action) {
            .shell_input => |shell_input| self.exact_arguments_json = shell_input.arguments_json,
            .command => |command| self.exact_command = command.command,
            .file_mutation => |file| {
                self.file_display_path = file.display_path;
                self.file_additions = file.additions;
                self.file_deletions = file.deletions;
                self.file_review_rows = file.review.rowCount();
            },
            .tool => |tool| {
                self.exact_arguments_json = tool.arguments_json;
            },
        }
        return .{ .valid = .{
            .risk = self.risk,
            .decision = self.decision,
            .rationale = try mem_utils.dupe(alloc, self.rationale),
        } };
    }

    fn classifier(self: *@This()) permission_auto_classifier.Classifier {
        return .withOverride(self, review);
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, haystack, needle) != null);
}

fn expectNotContains(haystack: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.find(u8, haystack, needle) == null);
}

fn expectCommandResultField(json: []const u8, field: []const u8, expected: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const value = parsed.value.object.get(field) orelse return error.TestExpectedEqual;
    try std.testing.expect(value == .string);
    try std.testing.expectEqualStrings(expected, value.string);
}

fn expectCommandResultBool(json: []const u8, field: []const u8, expected: bool) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const value = parsed.value.object.get(field) orelse return error.TestExpectedEqual;
    try std.testing.expect(value == .bool);
    try std.testing.expectEqual(expected, value.bool);
}

fn expectCommandResultInt(json: []const u8, field: []const u8, expected: anytype) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const value = parsed.value.object.get(field) orelse return error.TestExpectedEqual;
    try std.testing.expect(value == .integer);
    try std.testing.expectEqual(@as(i64, @intCast(expected)), value.integer);
}

fn expectCommandResultStringPrefix(json: []const u8, field: []const u8, prefix: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const value = parsed.value.object.get(field) orelse return error.TestExpectedEqual;
    try std.testing.expect(value == .string);
    try std.testing.expect(std.mem.startsWith(u8, value.string, prefix));
}

fn expectToolErrorField(xml: []const u8, field: []const u8, expected: []const u8) !void {
    try std.testing.expect(std.mem.startsWith(u8, xml, "<tool_error "));
    try std.testing.expect(std.mem.endsWith(u8, xml, "\n</tool_error>"));
    const header_end = std.mem.findScalar(u8, xml, '>') orelse return error.TestExpectedEqual;
    const header = xml[0..header_end];
    const attr_name = if (std.mem.eql(u8, field, "tool_name")) "tool" else field;
    const needle = try std.fmt.allocPrint(std.testing.allocator, " {s}=\"{s}\"", .{ attr_name, expected });
    defer std.testing.allocator.free(needle);
    try std.testing.expect(std.mem.find(u8, header, needle) != null);
}

fn expectToolErrorDetailString(xml: []const u8, field: []const u8, expected: []const u8) !void {
    try std.testing.expect(std.mem.startsWith(u8, xml, "<tool_error "));
    try std.testing.expect(std.mem.endsWith(u8, xml, "\n</tool_error>"));
    const needle = try std.fmt.allocPrint(std.testing.allocator, "\n{s}: {s}\n", .{ field, expected });
    defer std.testing.allocator.free(needle);
    try std.testing.expect(std.mem.find(u8, xml, needle) != null);
}

fn expectToolErrorDetailInt(xml: []const u8, field: []const u8, expected: i64) !void {
    try std.testing.expect(std.mem.startsWith(u8, xml, "<tool_error "));
    try std.testing.expect(std.mem.endsWith(u8, xml, "\n</tool_error>"));
    const needle = try std.fmt.allocPrint(std.testing.allocator, "\n{s}: {d}\n", .{ field, expected });
    defer std.testing.allocator.free(needle);
    try std.testing.expect(std.mem.find(u8, xml, needle) != null);
}

fn writeTestFile(dir: std.Io.Dir, path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| {
        try dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try dir.createFile(std.testing.io, path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), content);
}

fn writeLargeTestFile(dir: std.Io.Dir, path: []const u8, prefix: []const u8, fill_len: usize) !void {
    if (std.fs.path.dirname(path)) |parent| {
        try dir.createDirPath(io_mod.getIo(), parent);
    }
    var file = try dir.createFile(std.testing.io, path, .{ .truncate = true });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), prefix);

    var chunk: [4096]u8 = undefined;
    @memset(&chunk, 'x');
    var remaining = fill_len;
    while (remaining > 0) {
        const n = @min(remaining, chunk.len);
        try file.writeStreamingAll(io_mod.getIo(), chunk[0..n]);
        remaining -= n;
    }
}

fn readTraceFileForTest(alloc: Allocator, trace_path: []const u8) ![]u8 {
    telemetry.flush();
    var file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer file.close(io_mod.getIo());
    var read_buf: [1024]u8 = undefined;
    var reader = file.reader(std.testing.io, &read_buf);
    return reader.interface.allocRemaining(alloc, std.Io.Limit.limited(64 * 1024));
}

const WebSearchBackendFixture = struct {
    calls: usize = 0,

    fn search(
        raw_ctx: *anyopaque,
        _: tool_dispatch.DispatchContext,
        request: web_search_contract.Request,
    ) anyerror!web_search_contract.ExecutionOutput {
        const self: *@This() = @ptrCast(@alignCast(raw_ctx));
        self.calls += 1;
        return .{
            .output = .{
                .query = request.query,
                .results = &.{},
                .duration_ms = 17,
                .web_search_requests = 2,
            },
            .inner_usage = .{ .input_tokens = 12, .output_tokens = 34, .web_search_requests = 2 },
        };
    }
};

fn absolutePathExists(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

const QuestionBridgeThreadState = struct {
    worker: *WorkerRuntime,
    entries: []const types.QuestionBatchEntry,
    answers: ?[][]u8 = null,
    err: ?QuestionBridgeError = null,
    finished: bool = false,
};

fn runQuestionBridge(state: *QuestionBridgeThreadState) void {
    defer {
        state.worker.worker_mutex.lockUncancelable(io_mod.getIo());
        defer state.worker.worker_mutex.unlock(io_mod.getIo());
        state.finished = true;
        state.worker.worker_cond.broadcast(io_mod.getIo());
    }
    state.answers = requestQuestionBatchWithWorker(
        state.worker,
        std.testing.allocator,
        state.entries,
    ) catch |err| {
        state.err = err;
        return;
    };
}

fn waitForQuestionBridgeSnapshot(state: *QuestionBridgeThreadState) !worker_runtime.PendingQuestionBatchSnapshot {
    const worker = state.worker;
    {
        worker.worker_mutex.lockUncancelable(io_mod.getIo());
        defer worker.worker_mutex.unlock(io_mod.getIo());
        while (worker.pending_question_shared == null and !state.finished) {
            try worker.worker_cond.wait(io_mod.getIo(), &worker.worker_mutex);
        }
    }
    return try worker.snapshotPendingQuestionBatch(std.testing.allocator) orelse error.TestExpectedEqual;
}

test "ask_user_question worker bridge preserves allocator ownership" {
    const worker_alloc = std.heap.c_allocator;
    const options = [_]types.QuestionOption{
        .{ .label = "Inspect repo state", .description = "Review local files first." },
        .{ .label = "Run tests", .description = "Start with verification." },
    };
    const entries = [_]types.QuestionBatchEntry{.{
        .question = "Choose next step?",
        .options = &options,
    }};

    var worker = WorkerRuntime{};
    defer worker.deinit(worker_alloc);
    var state = QuestionBridgeThreadState{
        .worker = &worker,
        .entries = &entries,
    };
    const thread = try std.Thread.spawn(.{}, runQuestionBridge, .{&state});
    var thread_joined = false;
    defer if (!thread_joined) {
        worker.requestStop();
        thread.join();
    };

    var snapshot = try waitForQuestionBridgeSnapshot(&state);
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Choose next step?", snapshot.entries[0].question);
    try worker.submitQuestionBatchAnswer(worker_alloc, &.{"Run tests"});
    thread.join();
    thread_joined = true;
    defer freeQuestionAnswers(std.testing.allocator, state.answers);

    try std.testing.expect(state.err == null);
    try std.testing.expectEqual(@as(usize, 1), state.answers.?.len);
    try std.testing.expectEqualStrings("Run tests", state.answers.?[0]);
}

test "background turn question request exhaustion propagates through public tool dispatch" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt: TestRuntime = .{};
    defer rt.deinit(alloc);
    rt.worker.next_question_request_id = 0;
    try std.testing.expectError(error.RequestIdExhausted, executeToolCallAuthorized(rt.context(), .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = .{
            .id = "exhausted-question",
            .name = "ask_user_question",
            .arguments_json = "{\"questions\":[{\"question\":\"Continue?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}",
        },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = rt.max_tool_result_bytes,
    }));
    try std.testing.expect(rt.worker.pending_question_shared == null);
    try std.testing.expect(rt.worker.pending_question_response == .pending);
}

test "noninteractive question dispatch uses broker instead of worker" {
    const Capture = struct {
        questions_opened: usize = 0,

        fn event(raw: *anyopaque, value: interactions.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (value) {
                .opened => |opened| if (opened.kind == .question) {
                    self.questions_opened += 1;
                },
                else => {},
            }
        }
    };
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt: TestRuntime = .{};
    defer rt.deinit(alloc);
    var broker = interactions.Broker.init(alloc, "question-dispatch");
    defer broker.deinit();
    var capture: Capture = .{};
    broker.setSink(.{ .ctx = &capture, .event_fn = Capture.event });
    var cancelled: std.atomic.Value(bool) = .init(true);
    var ctx = rt.context();
    ctx.interactive = false;
    ctx.interaction_broker = &broker;
    ctx.cancel_flag = &cancelled;
    try std.testing.expectError(error.Cancelled, executeToolCall(ctx, arena, .{
        .id = "broker-question",
        .name = "ask_user_question",
        .arguments_json = "{\"questions\":[{\"question\":\"Continue?\",\"options\":[{\"label\":\"Yes\"},{\"label\":\"No\"}]}]}",
    }));
    try std.testing.expectEqual(@as(usize, 1), capture.questions_opened);
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
    try std.testing.expect(rt.worker.pending_question_shared == null);
}

test "noninteractive authorized question dispatch resumes with typed broker answers" {
    const Responder = struct {
        broker: *interactions.Broker,
        stop: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,
        saw_call_resolution: bool = false,

        fn event(raw: *anyopaque, value: interactions.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (value == .question_resolution) {
                self.saw_call_resolution = std.mem.eql(u8, value.question_resolution.tool_call_id orelse "", "broker-roundtrip") and std.mem.eql(u8, value.question_resolution.turn_id, "t42");
            }
        }

        fn run(self: *@This()) void {
            self.answer() catch |err| {
                self.failure = err;
                self.broker.cancelAll();
            };
        }

        fn answer(self: *@This()) !void {
            const alloc = std.testing.allocator;
            while (!self.stop.load(.acquire)) {
                const json = try self.broker.pendingJson(alloc);
                defer alloc.free(json);
                var pending = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
                defer pending.deinit();
                if (pending.value.array.items.len == 0) {
                    try io_mod.getIo().sleep(.fromMilliseconds(1), .awake);
                    continue;
                }
                const request = pending.value.array.items[0].object;
                try std.testing.expectEqualStrings("question", request.get("kind").?.string);
                try std.testing.expect(request.get("tool_call_id") == null);
                const questions = request.get("questions").?.array.items;
                try std.testing.expectEqual(@as(usize, 2), questions.len);
                try std.testing.expectEqualStrings("Choose next step?", questions[0].object.get("prompt").?.string);
                try std.testing.expectEqualStrings("Review local files first.", questions[0].object.get("options").?.array.items[0].object.get("description").?.string);
                var response = try std.json.parseFromSlice(std.json.Value, alloc, "{\"answers\":[{\"id\":\"1\",\"selected\":[\"0\"]},{\"id\":\"0\",\"selected\":[\"1\"]}]}", .{});
                defer response.deinit();
                try self.broker.respond(7, request.get("interaction_id").?.string, response.value);
                return;
            }
        }
    };
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rt: TestRuntime = .{};
    defer rt.deinit(alloc);
    rt.worker.next_question_request_id = 0;
    var broker = interactions.Broker.init(alloc, "question-roundtrip");
    defer broker.deinit();
    var responder: Responder = .{ .broker = &broker };
    broker.setSink(.{ .ctx = &responder, .event_fn = Responder.event });
    const thread = try std.Thread.spawn(.{}, Responder.run, .{&responder});
    var joined = false;
    defer if (!joined) {
        responder.stop.store(true, .release);
        broker.cancelAll();
        thread.join();
    };
    var ctx = rt.context();
    ctx.interactive = false;
    ctx.interaction_broker = &broker;
    ctx.root_turn_id = 42;
    const result = try executeToolCallAuthorized(ctx, .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = .{
            .id = "broker-roundtrip",
            .name = "ask_user_question",
            .arguments_json = "{\"questions\":[{\"question\":\"Choose next step?\",\"options\":[{\"label\":\"Inspect repo state\",\"description\":\"Review local files first.\"},{\"label\":\"Run tests\"}]},{\"question\":\"Which scope?\",\"options\":[{\"label\":\"Focused\"},{\"label\":\"Full\"}]}]}",
        },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = rt.max_tool_result_bytes,
        .lifecycle_id = .{ .turn_id = 42, .call_id = "broker-roundtrip" },
    });
    responder.stop.store(true, .release);
    thread.join();
    joined = true;
    try std.testing.expect(responder.failure == null);
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqualStrings("[{\"question\":\"Choose next step?\",\"answer\":\"Run tests\"},{\"question\":\"Which scope?\",\"answer\":\"Focused\"}]", result.model_output);
    try std.testing.expect(rt.worker.pending_question_shared == null);
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
    try std.testing.expect(responder.saw_call_resolution);
}

test "validateToolCall rejects malformed registered input without claiming unknown calls" {
    const alloc = std.testing.allocator;
    var rt = TestRuntime{};
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const invalid = try validateToolCall(rt.context(), arena, .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":1}",
    });
    try std.testing.expectEqualStrings("web_fetch field \"url\" must be a string", invalid.failure);

    try std.testing.expectEqual(tool_contracts.ToolCallValidationResult.not_registered, try validateToolCall(rt.context(), arena, .{
        .id = "dynamic",
        .name = "dynamic_tool",
        .arguments_json = "{}",
    }));
}

test "validateToolCall rejects invalid private web_search before backend invocation" {
    const alloc = std.testing.allocator;
    var backend = WebSearchBackendFixture{};
    var rt = TestRuntime{
        .web_search_runtime_ready = true,
        .web_search_backend = .{ .ctx = @ptrCast(&backend), .execute_fn = WebSearchBackendFixture.search },
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const invalid = try validateToolCall(rt.context(), arena_state.allocator(), .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    });

    try std.testing.expectEqualStrings("web_search field \"query\" must contain at least two characters", invalid.failure);
    try std.testing.expectEqual(@as(usize, 0), backend.calls);
}

test "parent web_fetch span omits URL and fetched result content without consent" {
    const alloc = std.testing.allocator;
    var capture = try TestTelemetry.init(alloc, false);
    defer capture.deinit(alloc);

    var fetch_runtime = web_fetch_runtime.Runtime.init(.{ .allocator = alloc });
    defer fetch_runtime.deinit(alloc);
    try fetch_runtime.insert(alloc, .{
        .submitted_url = "https://example.com/docs",
        .final_url = "https://example.com/docs",
        .status = .ok,
        .mime_type = "text/plain",
        .content_kind = .text,
        .converted_content = "FETCHED_PAGE_SECRET_RAW",
    });

    const builtin_tools = @import("../../builtins/tools.zig");
    var rt = TestRuntime{ .tool_registry = builtin_tools.registry, .web_fetch_runtime = &fetch_runtime };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\"}",
    });
    try expectContains(result.model_output, "FETCHED_PAGE_SECRET_RAW");

    const records = try capture.read(alloc);
    defer alloc.free(records);
    try expectContains(records, "execute_tool web_fetch");
    try expectContains(records, "\"reirin.tool.outcome\":\"succeeded\"");
    try expectNotContains(records, "https://example.com/docs");
    try expectNotContains(records, "FETCHED_PAGE_SECRET_RAW");
}

test "request tool permission keeps safe defaults while local writes bypass review" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var rt = TestRuntime{
        .workspace_root = root,
        .permission_mode = .auto,
        .interactive = false,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "1",
        .name = "write_file",
        .arguments_json = "{\"path\":\"reirin-permission-test.txt\",\"content\":\"hello\"}",
    }, .auto, &.{})).decision);

    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "1",
        .name = "glob_files",
        .arguments_json = "{\"pattern\":\"*\"}",
    }, .ask, &.{})).decision);

    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "1",
        .name = "ask_user_question",
        .arguments_json = "{}",
    }, .ask, &.{})).decision);
}

test "run_command default user profile requires configured or reviewed shell authority" {
    const alloc = std.testing.allocator;
    var reviewer = TestAutoReview{};
    var rt = TestRuntime{
        .workspace_root = "/tmp/workspace",
        .interactive = false,
        .auto_classifier = reviewer.classifier(),
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const direct = (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "direct",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\"}",
    }, .ask, &.{}));
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, direct.decision);
    try std.testing.expect(direct.execution_authority == null);

    const blocked = (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "blocked",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch blocked.txt\"}",
    }, .ask, &.{}));
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, blocked.decision);
    try std.testing.expect(blocked.execution_authority == null);

    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("bash"), .pattern = @constCast("touch *"), .action = .allow },
    };
    rt.permission_rules = .{ .rules = &rules };
    const configured = (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "configured",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}",
    }, .ask, &.{}));
    switch ((configured.execution_authority orelse return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| try std.testing.expectEqual(command_admission.ShellAuthorizationSource.configured_rule, authority.source),
    }
    try std.testing.expectEqual(@as(usize, 0), reviewer.calls);

    rt.permission_rules = .{};
    const automatic = (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "automatic",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch automatic.txt\"}",
    }, .auto, &.{}));
    switch ((automatic.execution_authority orelse return error.TestExpectedEqual).run_command) {
        .direct_only => return error.TestExpectedShellAllowed,
        .shell_allowed => |authority| try std.testing.expectEqual(command_admission.ShellAuthorizationSource.auto_classifier, authority.source),
    }
    try std.testing.expectEqual(@as(usize, 1), reviewer.calls);
    try std.testing.expectEqual(
        std.meta.Tag(permission_auto_classifier.Action).command,
        reviewer.action_tag.?,
    );
    try std.testing.expectEqualStrings("touch automatic.txt", reviewer.exact_command.?);
}

test "host review reads enforce configured deny before saved allow and grants on missing paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("read"),
        .pattern = @constCast("private/**"),
        .action = .deny,
    }};
    const grants = [_]PermissionGrant{.{ .tool_name = @constCast("read_file"), .target_path = @constCast("*") }};
    var rt = TestRuntime{
        .workspace_root = root,
        .permission_rules = .{ .rules = &rules },
        .session_grants = &grants,
        .permission_mode = .auto,
        .interactive = false,
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const denied = try std.fs.path.join(arena, &.{ root, "private/deleted.zig" });
    const arguments = try std.json.Stringify.valueAlloc(arena, .{ .path = denied }, .{});
    var ctx = rt.context();
    var input = ctx.admissionInput();
    input.host_read_target = denied;
    const key = try tool_admission.permissionStateKeyForCall(input, arena, .{
        .id = "saved-read-allow",
        .name = "read_file",
        .arguments_json = arguments,
    });
    try std.testing.expectEqual(session_permission_state.ApplyStatus.applied, try rt.session.applyPermissionEvent(alloc, .{ .set = .{
        .key = key,
        .display_identity = denied,
        .decision = .allow,
        .expected_generation = null,
    } }));
    const dispatch = typedDispatchContext(&ctx, arena);
    try std.testing.expect(!try dispatch.authorizeRead(alloc, "private/deleted.zig"));
    try std.testing.expect(!try dispatch.authorizeRead(alloc, "private/../private/deleted.zig"));
    try std.testing.expect(try dispatch.authorizeRead(alloc, "public/deleted.zig"));
    ctx.permission_mode = .full_access;
    try std.testing.expect(try dispatch.authorizeRead(alloc, "private/deleted.zig"));
}

test "host review reads veto ordinary relative saved deny before and after deletion with live changes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "deleted.zig", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "const historical = true;\n");
    }
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .allow }};
    var rt = TestRuntime{ .workspace_root = root, .permission_rules = .{ .rules = &rules }, .interactive = false };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try std.fs.path.join(arena, &.{ root, "deleted.zig" });
    const arguments = "{ \"path\": \"deleted.zig\", \"start_line\": 1, \"line_count\": 1 }";
    const ctx = rt.context();
    const key = try tool_admission.permissionStateKeyForCall(ctx.admissionInput(), arena, .{
        .id = "ordinary-read",
        .name = "read_file",
        .arguments_json = arguments,
    });
    const dispatch = typedDispatchContextForCall(&ctx, arena, .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"deleted.zig\"}" });
    try std.testing.expect(try dispatch.authorizeRead(alloc, path));
    try std.testing.expectEqual(session_permission_state.ApplyStatus.applied, try rt.session.applyPermissionEvent(alloc, .{ .set = .{
        .key = key,
        .display_identity = path,
        .decision = .deny,
        .expected_generation = null,
    } }));
    try std.testing.expect(!try dispatch.authorizeRead(alloc, path));
    try tmp.dir.deleteFile(io_mod.getIo(), "deleted.zig");
    try std.testing.expect(!try dispatch.authorizeRead(alloc, path));
    var saved_snapshot = try rt.session.snapshotPermissionState(alloc);
    defer saved_snapshot.deinit(alloc);
    const generation = (session_permission_state.ruleForKey(saved_snapshot, key) orelse return error.TestExpectedSavedRule).generation;
    try std.testing.expectEqual(session_permission_state.ApplyStatus.applied, try rt.session.applyPermissionEvent(alloc, .{ .set = .{
        .key = key,
        .display_identity = path,
        .decision = .allow,
        .expected_generation = generation,
    } }));
    try std.testing.expect(try dispatch.authorizeRead(alloc, path));
    rules[0].action = .ask;
    try std.testing.expect(!try dispatch.authorizeRead(alloc, path));
}

test "host review reads honor once always deny and unavailable configured asks" {
    const Prompt = struct {
        decision: ToolPermissionDecision = .once,
        calls: usize = 0,

        fn request(raw: *anyopaque, alloc: Allocator, _: permission_request.PermissionRequest, call: ToolCall, _: ?*const diff_mod.FileReview, _: ?[]const PermissionGrant) anyerror!permission_request.OwnedPermissionResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings("read_file", call.name);
            self.calls += 1;
            return permission_request.OwnedPermissionResponse.init(alloc, self.decision, null);
        }
    };
    const alloc = std.testing.allocator;
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("*"), .action = .ask }};
    var rt = TestRuntime{ .permission_rules = .{ .rules = &rules }, .interactive = false };
    defer rt.deinit(alloc);
    var ctx = rt.context();
    const dispatch = typedDispatchContext(&ctx, alloc);
    try std.testing.expect(!try dispatch.authorizeRead(alloc, "historical/deleted.zig"));
    var prompt = Prompt{};
    ctx.permission_prompter = .{ .context = &prompt, .request_fn = Prompt.request };
    try std.testing.expect(!try authorizeReviewRead(&ctx, alloc, "historical/deleted.zig"));
    try std.testing.expectEqual(@as(usize, 0), prompt.calls);
    for ([_]ToolPermissionDecision{ .once, .always, .deny }) |decision| {
        prompt.decision = decision;
        try std.testing.expectEqual(!decision.isDenied(), try dispatch.authorizeRead(alloc, "historical/deleted.zig"));
    }
    try std.testing.expectEqual(@as(usize, 3), prompt.calls);
}

test "copied review dispatch keeps its caller owned Context policy after projection returns" {
    const alloc = std.testing.allocator;
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("read"), .pattern = @constCast("owner-only.zig"), .action = .deny }};
    var rt = TestRuntime{ .permission_rules = .{ .rules = &rules }, .interactive = false };
    defer rt.deinit(alloc);
    var original = rt.context();
    const owner = original;
    const projected = typedDispatchContextForCall(&owner, alloc, .{ .id = "copied-read", .name = "read_file", .arguments_json = "{\"path\":\"owner-only.zig\"}" });
    const copied_dispatch = projected;
    original.permission_rules = .{};
    const independent_dispatch = typedDispatchContext(&original, alloc);
    try std.testing.expect(try independent_dispatch.authorizeRead(alloc, "owner-only.zig"));
    try std.testing.expect(!try copied_dispatch.authorizeRead(alloc, "owner-only.zig"));
    try std.testing.expect(try copied_dispatch.authorizeRead(alloc, "public.zig"));
}

test "read authorization requires a canonical native read contract and host supplied lexical identity" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var rt = TestRuntime{ .workspace_root = root, .interactive = false };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx = rt.context();
    const path = try std.fs.path.join(arena, &.{ root, "missing.zig" });
    const forged_args = try std.json.Stringify.valueAlloc(arena, .{ .path = path, .host_read_target = path }, .{});
    const missing = try tool_admission.requestPermissionOutcome(ctx.admissionInput(), arena, .{
        .id = "untrusted-read",
        .name = "read_file",
        .arguments_json = forged_args,
    }, .ask, &.{});
    try std.testing.expect(missing.tool_failure != null);
    try std.testing.expect(missing.execution_authority == null);
    const dispatch = typedDispatchContext(&ctx, arena);
    try std.testing.expect(try dispatch.authorizeRead(alloc, path));
    try std.testing.expect(!try dispatch.authorizeRead(alloc, "../outside.zig"));
    ctx.tool_registry = .{};
    try std.testing.expect(!try dispatch.authorizeRead(alloc, path));
    var host_read = test_builtin_tools.read_file;
    host_read.executor_kind = .host;
    ctx.tool_registry = .{ .tools = &.{host_read} };
    try std.testing.expect(!try dispatch.authorizeRead(alloc, path));
    var input = rt.context().admissionInput();
    input.host_read_target = path;
    try std.testing.expectError(error.InvalidHostReadTarget, tool_admission.requestPermissionOutcome(input, arena, .{
        .id = "wrong-tool",
        .name = "glob_files",
        .arguments_json = "{}",
    }, .ask, &.{}));
    const noncanonical = try std.fmt.allocPrint(arena, "{s}/child/../missing.zig", .{root});
    const outside = try std.fs.path.resolve(arena, &.{ root, "../outside.zig" });
    for ([_][]const u8{ noncanonical, outside }) |invalid_target| {
        input.host_read_target = invalid_target;
        const arguments = try std.json.Stringify.valueAlloc(arena, .{ .path = invalid_target }, .{});
        try std.testing.expectError(error.InvalidHostReadTarget, tool_admission.requestPermissionOutcome(input, arena, .{
            .id = "invalid-host-identity",
            .name = "read_file",
            .arguments_json = arguments,
        }, .ask, &.{}));
    }
}

test "tool context projects immutable session permission state into admission" {
    const alloc = std.testing.allocator;
    var rt = TestRuntime{ .workspace_root = "/tmp/workspace", .interactive = false };
    defer rt.deinit(alloc);
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("bash"),
        .pattern = @constCast("touch *"),
        .action = .allow,
    }};
    rt.permission_rules = .{ .rules = &rules };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call = ToolCall{
        .id = "runtime-session-deny",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch configured.txt\"}",
    };
    const key = try tool_admission.permissionStateKeyForCall(
        rt.context().admissionInput(),
        arena,
        call,
    );
    try std.testing.expectEqual(
        session_permission_state.ApplyStatus.applied,
        try rt.session.applyPermissionEvent(alloc, .{ .set = .{
            .key = key,
            .display_identity = "touch configured.txt",
            .decision = .deny,
            .expected_generation = null,
        } }),
    );

    const outcome = try tool_admission.requestPermissionOutcome(
        rt.context().admissionInput(),
        arena,
        call,
        .auto,
        &.{},
    );
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, outcome.decision);
    try std.testing.expect(outcome.execution_authority == null);
}

test "local file mutations bypass review while external mutations use exact review" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/x");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var reviewer = TestAutoReview{};
    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .auto,
        .interactive = false,
        .auto_classifier = reviewer.classifier(),
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const targets = [_][]const u8{
        try std.fs.path.join(arena, &.{ workspace, "approved-local.txt" }),
        try std.fs.path.join(arena, &.{ external, "approved-external.txt" }),
    };
    for (targets, 0..) |target, index| {
        const args = try std.fmt.allocPrint(
            arena,
            "{{\"path\":\"{s}\",\"content\":\"alpha\\nbeta\\n\"}}",
            .{target},
        );
        const call: ToolCall = .{
            .id = if (index == 0) "approved-local-write" else "approved-external-write",
            .name = "write_file",
            .arguments_json = args,
        };
        const outcome = try tool_admission.requestPermissionOutcome(
            rt.context().admissionInput(),
            arena,
            call,
            .auto,
            &.{},
        );
        try std.testing.expectEqual(ToolPermissionDecision.once, outcome.decision);
        const authority = switch (outcome.execution_authority orelse
            return error.TestExpectedEqual) {
            .file_mutation => |value| value,
            else => return error.UnexpectedExecutionAuthority,
        };
        const prepared = authority.prepared orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(@as(usize, 2), prepared.review.additions);
        try std.testing.expectEqual(@as(usize, 0), prepared.review.deletions);
        try std.testing.expectEqual(@as(usize, 0), reviewer.calls);
        try std.testing.expect(rt.worker.pending_permission_request_shared == null);
        try std.testing.expect(!absolutePathExists(target));
    }
}

test "main file mutation producer rejects wildcard-bearing grant roots before prompt publication" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace = try io_mod.dirRealpathAlloc(arena, tmp.dir, "workspace");
    const Scope = enum { workspace, external };

    for ([_]u8{ '*', '?' }) |wildcard| {
        for ([_]Scope{ .workspace, .external }) |scope| {
            const prefix = if (scope == .workspace) "workspace" else "external";
            const dir_name = try std.fmt.allocPrint(
                arena,
                "{s}{c}literal",
                .{ prefix, wildcard },
            );
            try tmp.dir.createDirPath(io_mod.getIo(), dir_name);
            const literal_root = try io_mod.dirRealpathAlloc(arena, tmp.dir, dir_name);
            const edit_path = try std.fs.path.join(arena, &.{ dir_name, "edit.txt" });
            {
                var file = try tmp.dir.createFile(
                    io_mod.getIo(),
                    edit_path,
                    .{ .truncate = true },
                );
                defer file.close(io_mod.getIo());
                try file.writeStreamingAll(io_mod.getIo(), "before\n");
            }

            for ([_]file_mutation_contract.Kind{ .write, .edit }) |kind| {
                const basename = if (kind == .write) "write.txt" else "edit.txt";
                const target_path = try std.fs.path.join(
                    arena,
                    &.{ literal_root, basename },
                );
                const preflight = try tool_admission.preflightFileMutation(
                    arena,
                    .{
                        .id = "wildcard-main",
                        .name = if (kind == .write) "write_file" else "edit_file",
                        .arguments_json = try testFileMutationArgs(
                            arena,
                            kind,
                            target_path,
                        ),
                    },
                    .{
                        .tool_registry = test_tool_registry,
                        .workspace_root = if (scope == .workspace)
                            literal_root
                        else
                            workspace,
                        .permission_rules = .{},
                        .permission_mode = .ask,
                        .can_prompt = true,
                    },
                );
                switch (preflight) {
                    .tool_failure => {},
                    else => return error.TestExpectedToolFailure,
                }
            }
        }
    }
}

test "main file mutation prompts project producer-backed workspace and external scopes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    {
        var file = try tmp.dir.createFile(
            io_mod.getIo(),
            "workspace/edit.txt",
            .{ .truncate = true },
        );
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "before\n");
    }
    {
        var file = try tmp.dir.createFile(
            io_mod.getIo(),
            "external/edit.txt",
            .{ .truncate = true },
        );
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "before\n");
    }
    {
        var file = try tmp.dir.createFile(
            io_mod.getIo(),
            "workspace/max-edit.txt",
            .{ .truncate = true },
        );
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "before\n");
    }

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const workspace_write = try std.fs.path.join(
        arena,
        &.{ workspace, "write.txt" },
    );
    const workspace_edit = try std.fs.path.join(
        arena,
        &.{ workspace, "edit.txt" },
    );
    const external_write = try std.fs.path.join(
        arena,
        &.{ external, "write.txt" },
    );
    const external_edit = try std.fs.path.join(
        arena,
        &.{ external, "edit.txt" },
    );
    const max_write_path = try testMaxAdmittedLexicalPath(
        arena,
        "max-write.txt",
    );
    const max_edit_path = try testMaxAdmittedLexicalPath(
        arena,
        "max-edit.txt",
    );
    try std.testing.expectEqual(
        std.Io.Dir.max_path_bytes,
        max_write_path.len,
    );
    try std.testing.expectEqual(
        std.Io.Dir.max_path_bytes,
        max_edit_path.len,
    );
    const workspace_pattern = try std.fmt.allocPrint(
        arena,
        "{s}/**",
        .{workspace},
    );
    const external_pattern = try std.fmt.allocPrint(
        arena,
        "{s}/**",
        .{external},
    );

    const cases = [_]struct {
        call: ToolCall,
        kind: file_mutation_contract.Kind,
        external_scope: ?[]const u8,
        grant_target: []const u8,
        basename: []const u8,
    }{
        .{
            .call = .{
                .id = "workspace-write",
                .name = "write_file",
                .arguments_json = try testFileMutationArgs(
                    arena,
                    .write,
                    workspace_write,
                ),
            },
            .kind = .write,
            .external_scope = null,
            .grant_target = workspace_pattern,
            .basename = "write.txt",
        },
        .{
            .call = .{
                .id = "workspace-edit",
                .name = "edit_file",
                .arguments_json = try testFileMutationArgs(
                    arena,
                    .edit,
                    workspace_edit,
                ),
            },
            .kind = .edit,
            .external_scope = null,
            .grant_target = workspace_pattern,
            .basename = "edit.txt",
        },
        .{
            .call = .{
                .id = "external-write",
                .name = "write_file",
                .arguments_json = try testFileMutationArgs(
                    arena,
                    .write,
                    external_write,
                ),
            },
            .kind = .write,
            .external_scope = external,
            .grant_target = external_pattern,
            .basename = "write.txt",
        },
        .{
            .call = .{
                .id = "external-edit",
                .name = "edit_file",
                .arguments_json = try testFileMutationArgs(
                    arena,
                    .edit,
                    external_edit,
                ),
            },
            .kind = .edit,
            .external_scope = external,
            .grant_target = external_pattern,
            .basename = "edit.txt",
        },
        .{
            .call = .{
                .id = "max-workspace-write",
                .name = "write_file",
                .arguments_json = try testFileMutationArgs(
                    arena,
                    .write,
                    max_write_path,
                ),
            },
            .kind = .write,
            .external_scope = null,
            .grant_target = workspace_pattern,
            .basename = "max-write.txt",
        },
        .{
            .call = .{
                .id = "max-workspace-edit",
                .name = "edit_file",
                .arguments_json = try testFileMutationArgs(
                    arena,
                    .edit,
                    max_edit_path,
                ),
            },
            .kind = .edit,
            .external_scope = null,
            .grant_target = workspace_pattern,
            .basename = "max-edit.txt",
        },
    };

    for (cases) |case| {
        var rt = TestRuntime{
            .workspace_root = workspace,
            .permission_mode = .ask,
        };
        defer rt.deinit(alloc);
        rt.worker.worker_processing = true;

        var state: FilePermissionThreadState = .{
            .expected_grant_target = case.grant_target,
            .expected_workspace_offer = case.external_scope == null,
        };
        const thread = try std.Thread.spawn(
            .{},
            runFilePermissionOutcome,
            .{ &state, rt.context(), case.call, PermissionMode.ask },
        );
        var thread_joined = false;
        defer if (!thread_joined) {
            rt.worker.requestShutdown();
            thread.join();
        };

        const request_id = try waitForPermissionPrompt(
            &rt.worker,
            &state.published,
            "file_mutation",
        );
        var snapshot = try rt.worker.snapshotState(alloc);
        defer snapshot.deinit(alloc);
        const request = snapshot.pending_permission_request orelse
            return error.TestExpectedEqual;
        const file_request = request.file orelse
            return error.TestExpectedEqual;
        try std.testing.expectEqualStrings("file_mutation", request.label);
        try std.testing.expectEqual(case.kind, file_request.kind);
        try std.testing.expectEqual(
            file_mutation_contract.FileApprovalIntent.mutation,
            file_request.intent,
        );
        if (case.external_scope) |expected_root| {
            switch (file_request.scope) {
                .workspace_files => return error.TestExpectedExternalScope,
                .external_tree => |root| try std.testing.expectEqualStrings(
                    expected_root,
                    root,
                ),
            }
        } else {
            try std.testing.expect(file_request.scope == .workspace_files);
        }
        try std.testing.expect(
            std.mem.find(u8, request.label, file_request.preview.path) == null,
        );
        try std.testing.expectEqualStrings(
            case.basename,
            file_request.preview.path[file_request.preview.path_basename_start..],
        );

        try std.testing.expectEqual(
            worker_runtime.PermissionSubmissionResult.accepted,
            rt.worker.submitPermissionResponse(
                request_id,
                permission_request.OwnedPermissionResponse.init(std.testing.allocator, .once, null),
            ),
        );
        thread.join();
        thread_joined = true;
        try std.testing.expect(state.err == null);
        try std.testing.expect(state.file_authority);
        try std.testing.expect(state.prepared);
        try std.testing.expect(state.frozen_offer_matches);
    }
}

test "file mutation lifecycle decodes each call at most once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    {
        var file = try tmp.dir.createFile(
            io_mod.getIo(),
            "workspace/same.txt",
            .{ .truncate = true },
        );
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "same\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var call_arena_state = std.heap.ArenaAllocator.init(alloc);
    var call_arena_live = true;
    defer if (call_arena_live) call_arena_state.deinit();
    const call_arena = call_arena_state.allocator();
    var result_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer result_arena_state.deinit();
    const result_arena = result_arena_state.allocator();

    var deny_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .deny,
    }};
    const prompted_target = try std.fs.path.join(
        call_arena,
        &.{ external, "prompted.txt" },
    );
    const prompted_args = try std.fmt.allocPrint(
        call_arena,
        "{{\"path\":\"{s}\",\"content\":\"prompted\"}}",
        .{prompted_target},
    );
    const PreflightTag = std.meta.Tag(tool_admission.FileMutationPreflight);
    const cases = [_]struct {
        call: ToolCall,
        rules: types.PermissionRuleSet = .{},
        can_prompt: bool = false,
        expected: PreflightTag,
    }{
        .{
            .call = .{ .id = "malformed", .name = "write_file", .arguments_json = "{" },
            .expected = .tool_failure,
        },
        .{
            .call = .{
                .id = "denied",
                .name = "write_file",
                .arguments_json = "{\"path\":\"denied.txt\",\"content\":\"blocked\"}",
            },
            .rules = .{ .rules = &deny_rules },
            .expected = .policy_denied,
        },
        .{
            .call = .{
                .id = "prompted",
                .name = "write_file",
                .arguments_json = prompted_args,
            },
            .can_prompt = true,
            .expected = .prompt,
        },
        .{
            .call = .{
                .id = "no-op",
                .name = "write_file",
                .arguments_json = "{\"path\":\"same.txt\",\"content\":\"same\\n\"}",
            },
            .expected = .allowed,
        },
        .{
            .call = .{
                .id = "allowed",
                .name = "write_file",
                .arguments_json = "{\"path\":\"allowed.txt\",\"content\":\"allowed\"}",
            },
            .expected = .permission_required,
        },
    };
    for (cases) |case| {
        const outcome = try tool_admission.preflightFileMutation(call_arena, case.call, .{
            .tool_registry = test_tool_registry,
            .workspace_root = workspace,
            .permission_rules = case.rules,
            .permission_mode = .auto,
            .can_prompt = case.can_prompt,
        });
        try std.testing.expectEqual(case.expected, std.meta.activeTag(outcome));
    }
    try std.testing.expect(!absolutePathExists(prompted_target));

    const committed_call: ToolCall = .{
        .id = "committed",
        .name = "write_file",
        .arguments_json = "{\"path\":\"committed.txt\",\"content\":\"committed\\n\"}",
    };
    var allow_rules = [_]types.PermissionRule{.{
        .permission = @constCast("edit"),
        .pattern = @constCast("**"),
        .action = .allow,
    }};
    const committed_authorization = switch (try tool_admission.preflightFileMutation(
        call_arena,
        committed_call,
        .{
            .tool_registry = test_tool_registry,
            .workspace_root = workspace,
            .permission_rules = .{ .rules = &allow_rules },
            .permission_mode = .auto,
            .can_prompt = false,
        },
    )) {
        .allowed => |authorization| authorization,
        else => return error.TestExpectedAllowed,
    };

    var cancel_flag = std.atomic.Value(bool).init(false);
    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .auto,
        .cancel_flag = &cancel_flag,
    };
    defer rt.deinit(alloc);
    const applied = try executeToolCallAuthorized(rt.context(), .{
        .call_allocator = call_arena,
        .result_allocator = result_arena,
        .call = committed_call,
        .authority = .{ .file_mutation = committed_authorization },
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = 64 * 1024,
    });
    try std.testing.expectEqual(
        tool_contracts.ToolExecutionStatus.success,
        applied.status,
    );
    try std.testing.expect(applied.committed_file_handoff != null);
    try std.testing.expect(applied.tool_result_memory_prepared);
    try std.testing.expect(applied.tool_result_memory != null);
    call_arena_state.deinit();
    call_arena_live = false;
    try std.testing.expectEqualStrings(
        "<write_file path=\"committed.txt\" mode=\"create\" bytes=\"10\" total_lines=\"1\" added_lines=\"1\" removed_lines=\"0\">\n" ++
            "1 committed\n" ++
            "</write_file>",
        applied.model_output,
    );
    try std.testing.expectEqualStrings(
        "committed.txt",
        applied.committed_file_handoff.?.preview.path,
    );
    var committed_file = try tmp.dir.openFile(
        io_mod.getIo(),
        "workspace/committed.txt",
        .{},
    );
    defer committed_file.close(io_mod.getIo());
    const committed_content = try io_mod.readFileToEnd(
        result_arena,
        &committed_file,
        64,
    );
    try std.testing.expectEqualStrings("committed\n", committed_content);
}

test "edit_file batches sequentially and echoes merged and disjoint final context" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const head = "one\ntwo\nthree\nfour\nfive\n";
    const middle = "seven\neight\nnine\nten\neleven\ntwelve\nthirteen\nfourteen\nfifteen\nsixteen\nseventeen\neighteen\nnineteen\ntwenty\ntwenty-one\ntwenty-two\ntwenty-three\n";
    const tail = "twenty-five\ntwenty-six\n";
    try writeTestFile(tmp.dir, "batch.txt", head ++ "early\n" ++ middle ++ "late\n" ++ tail);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try runTestEdit(arena, workspace, .{},
        \\{"path":"batch.txt","edits":[{"old_string":"late","new_string":"done"},
        \\{"old_string":"early","new_string":"first\ntemporary"},
        \\{"old_string":"temporary","new_string":"second"}]}
    );
    try std.testing.expectEqual(.success, result.status);
    try std.testing.expect(result.committed_file_handoff != null);
    const content = try tmp.dir.readFileAlloc(std.testing.io, "batch.txt", arena, .limited(1024));
    try std.testing.expectEqualStrings(head ++ "first\nsecond\n" ++ middle ++ "done\n" ++ tail, content);
    const expected_output = try std.fmt.allocPrint(
        arena,
        "<edit_file path=\"batch.txt\" bytes=\"{d}\" total_lines=\"27\">\n" ++
            "3 three\n4 four\n5 five\n6 first\n7 second\n8 seven\n9 eight\n10 nine\n" ++
            "...\n" ++
            "22 twenty-one\n23 twenty-two\n24 twenty-three\n25 done\n26 twenty-five\n27 twenty-six\n" ++
            "</edit_file>",
        .{content.len},
    );
    try std.testing.expectEqualStrings(expected_output, result.model_output);
}

test "edit_file leaves the file unchanged when a later batch hunk has no unique match" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const before = "first\nbanana\n";
    try writeTestFile(tmp.dir, "rollback.txt", before);

    const cases = [_]struct { old_string: []const u8, failure: []const u8 }{
        .{ .old_string = "absent", .failure = "old_string not found" },
        .{ .old_string = "ana", .failure = "old_string is not unique" },
    };
    for (cases) |case| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const args = try std.json.Stringify.valueAlloc(arena, .{
            .path = "rollback.txt",
            .edits = .{
                .{ .old_string = "first", .new_string = "after" },
                .{ .old_string = case.old_string, .new_string = "never" },
            },
        }, .{});
        const result = try runTestEdit(arena, workspace, .{}, args);
        try std.testing.expectEqual(.failure, result.status);
        try std.testing.expect(result.committed_file_handoff == null);
        try std.testing.expect(std.mem.find(u8, result.model_output, "edits[1]") != null);
        try std.testing.expect(std.mem.find(u8, result.model_output, case.failure) != null);
        const content = try tmp.dir.readFileAlloc(std.testing.io, "rollback.txt", arena, .limited(1024));
        try std.testing.expectEqualStrings(before, content);
    }
}

test "edit_file caps numbered context for large replacements while retaining the total line count" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    try writeTestFile(tmp.dir, "large.txt", "line1\nline2\nreplace\nlast");

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try std.json.Stringify.valueAlloc(arena, .{
        .path = "large.txt",
        .old_string = "replace\n",
        .new_string = "inserted\n" ** 80,
    }, .{});
    const result = try runTestEdit(arena, workspace, .{}, args);
    try std.testing.expectEqual(.success, result.status);
    var expected_large: std.Io.Writer.Allocating = .init(arena);
    try expected_large.writer.writeAll("<edit_file path=\"large.txt\" bytes=\"736\" total_lines=\"83\">\n1 line1\n2 line2\n");
    for (3..41) |n| try expected_large.writer.print("{d} inserted\n", .{n});
    try expected_large.writer.writeAll("...\n</edit_file>");
    try std.testing.expectEqualStrings(
        expected_large.written(),
        result.model_output,
    );
}

test "edit_file does not disclose surrounding text when the read rule denies access" {
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    try writeTestFile(tmp.dir, "private.txt", "undisclosed\nbefore\n");

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("read"), .pattern = @constCast("**"), .action = .deny },
    };
    const result = try runTestEdit(arena, workspace, .{ .rules = &rules },
        \\{"path":"private.txt","old_string":"before","new_string":"after"}
    );
    try std.testing.expectEqual(.success, result.status);
    try std.testing.expectEqualStrings("<edit_file path=\"private.txt\" bytes=\"18\"/>", result.model_output);
    try expectNotContains(result.model_output, "undisclosed");
    const content = try tmp.dir.readFileAlloc(std.testing.io, "private.txt", arena, .limited(1024));
    try std.testing.expectEqualStrings("undisclosed\nafter\n", content);
}

fn runTestEdit(result_alloc: Allocator, workspace: []const u8, extra_rules: types.PermissionRuleSet, args_json: []const u8) !ToolExecutionResult {
    var call_arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer call_arena_state.deinit();
    const call_alloc = call_arena_state.allocator();
    const call: ToolCall = .{ .id = "test-edit", .name = "edit_file", .arguments_json = args_json };
    const rules = try call_alloc.alloc(types.PermissionRule, extra_rules.rules.len + 1);
    rules[0] = .{ .permission = @constCast("edit"), .pattern = @constCast("**"), .action = .allow };
    @memcpy(rules[1..], extra_rules.rules);
    const authorization = switch (try tool_admission.preflightFileMutation(call_alloc, call, .{
        .tool_registry = test_tool_registry,
        .workspace_root = workspace,
        .permission_rules = .{ .rules = rules },
        .permission_mode = .auto,
        .can_prompt = false,
    })) {
        .allowed => |value| value,
        else => return error.TestExpectedAllowed,
    };
    var rt = TestRuntime{ .workspace_root = workspace, .permission_mode = .auto };
    defer rt.deinit(std.testing.allocator);
    return executeToolCallAuthorized(rt.context(), .{
        .call_allocator = call_alloc,
        .result_allocator = result_alloc,
        .call = call,
        .authority = .{ .file_mutation = authorization },
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = 64 * 1024,
    });
}

test "file mutation preflight separates edit approval from equality disclosure" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    {
        var file = try tmp.dir.createFile(
            io_mod.getIo(),
            "workspace/same.txt",
            .{ .truncate = true },
        );
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "same\n");
    }
    {
        var file = try tmp.dir.createFile(
            io_mod.getIo(),
            "external/private.txt",
            .{ .truncate = true },
        );
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "private\n");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const private_target = try std.fs.path.join(
        arena,
        &.{ external, "private.txt" },
    );
    const private_pattern = try std.fmt.allocPrint(
        arena,
        "{s}/**",
        .{external},
    );
    var equality_rules = [_]types.PermissionRule{
        .{
            .permission = @constCast("read"),
            .pattern = private_pattern,
            .action = .deny,
        },
        .{
            .permission = @constCast("edit"),
            .pattern = private_pattern,
            .action = .allow,
        },
    };
    const private_noop_args = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"{s}\",\"content\":\"private\\n\"}}",
        .{private_target},
    );
    const private_changed_args = try std.fmt.allocPrint(
        arena,
        "{{\"path\":\"{s}\",\"content\":\"changed\\n\"}}",
        .{private_target},
    );
    const PreflightTag = std.meta.Tag(tool_admission.FileMutationPreflight);
    const cases = [_]struct {
        call: ToolCall,
        rules: types.PermissionRuleSet = .{},
        permission_mode: PermissionMode,
        can_prompt: bool,
        expected: PreflightTag,
    }{
        .{
            .call = .{
                .id = "authorized-no-op",
                .name = "write_file",
                .arguments_json = "{\"path\":\"same.txt\",\"content\":\"same\\n\"}",
            },
            .permission_mode = .ask,
            .can_prompt = true,
            .expected = .allowed,
        },
        .{
            .call = .{
                .id = "read-denied-no-op",
                .name = "write_file",
                .arguments_json = private_noop_args,
            },
            .rules = .{ .rules = &equality_rules },
            .permission_mode = .auto,
            .can_prompt = true,
            .expected = .prompt,
        },
        .{
            .call = .{
                .id = "read-denied-no-op-noninteractive",
                .name = "write_file",
                .arguments_json = private_noop_args,
            },
            .rules = .{ .rules = &equality_rules },
            .permission_mode = .auto,
            .can_prompt = false,
            .expected = .permission_required,
        },
        .{
            .call = .{
                .id = "read-denied-changed",
                .name = "write_file",
                .arguments_json = private_changed_args,
            },
            .rules = .{ .rules = &equality_rules },
            .permission_mode = .auto,
            .can_prompt = false,
            .expected = .allowed,
        },
    };

    for (cases) |case| {
        const outcome = try tool_admission.preflightFileMutation(arena, case.call, .{
            .tool_registry = test_tool_registry,
            .workspace_root = workspace,
            .permission_rules = case.rules,
            .permission_mode = case.permission_mode,
            .can_prompt = case.can_prompt,
        });
        try std.testing.expectEqual(case.expected, std.meta.activeTag(outcome));
        const authorization = switch (outcome) {
            .allowed => |value| value,
            .prompt => |value| value,
            .permission_required => |value| value,
            .policy_denied, .tool_failure => return error.TestExpectedAuthorization,
        };
        try std.testing.expect(authorization.prepared != null);
    }
}

test "disabled automatic reviewer returns a recoverable denial without a human prompt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "external");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);

    var rt = TestRuntime{ .workspace_root = root, .interactive = false };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target = try std.fs.path.join(arena, &.{ external, "created.txt" });
    {
        var existing = try tmp.dir.createFile(
            io_mod.getIo(),
            "external/created.txt",
            .{ .truncate = true },
        );
        defer existing.close(io_mod.getIo());
        try existing.writeStreamingAll(io_mod.getIo(), "before");
    }
    const args = try std.fmt.allocPrint(arena, "{{\"path\":\"{s}\",\"content\":\"hello\"}}", .{target});

    const outcome = try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "external-write",
        .name = "write_file",
        .arguments_json = args,
    }, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.review_unavailable, outcome.denial_reason.?);
    try std.testing.expect(outcome.requirement == null);
    try std.testing.expect(outcome.execution_authority == null);
    try std.testing.expect(outcome.auto_review_result == null);
    try std.testing.expect(rt.worker.pending_permission_request_shared == null);
}

test "web_fetch exact session grant authorizes only matching canonical domain" {
    var rt = TestRuntime{ .workspace_root = "/tmp/workspace", .permission_mode = .auto, .interactive = false };
    defer rt.deinit(std.testing.allocator);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const grants = [_]PermissionGrant{
        .{ .tool_name = @constCast("web_fetch"), .target_path = @constCast("domain:example.com") },
    };
    var ask_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.com"), .action = .ask },
        .{ .permission = @constCast("web_fetch"), .pattern = @constCast("domain:example.org"), .action = .ask },
    };
    rt.permission_rules = .{ .rules = &ask_rules };

    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\"}",
    }, .auto, &grants)).decision);

    try std.testing.expectEqual(ToolPermissionDecision.permission_required, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "fetch_other",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.org/docs\"}",
    }, .auto, &grants)).decision);
}

test "request tool permission honors configured deny and allow rules" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace/src");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "workspace/src/app.zig", .{ .truncate = true });
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "pub fn main() void {}\n");
    }
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var rt = TestRuntime{
        .workspace_root = root,
        .permission_mode = .auto,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var deny_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("grep"), .pattern = @constCast("src"), .action = .deny },
    };
    rt.permission_rules = .{ .rules = &deny_rules };
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "1",
        .name = "grep_files",
        .arguments_json = "{\"pattern\":\"TODO\",\"path\":\"src\"}",
    }, .ask, &.{})).decision);

    var allow_rules = [_]types.PermissionRule{
        .{ .permission = @constCast("*"), .pattern = @constCast("*"), .action = .ask },
        .{ .permission = @constCast("read"), .pattern = @constCast("src/app.zig"), .action = .allow },
    };
    rt.permission_rules = .{ .rules = &allow_rules };
    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, .{
        .id = "1",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/app.zig\"}",
    }, .ask, &.{})).decision);
}

test "executeToolCall carries authoritative read coverage metadata" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try writeTestFile(tmp.dir, "workspace/notes.txt", "one\ntwo\n");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var rt = TestRuntime{ .workspace_root = root };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const full = try executeToolCall(rt.context(), arena, .{
        .id = "full",
        .name = "read_file",
        .arguments_json = "{\"path\":\"notes.txt\"}",
    });
    try std.testing.expect(
        full.tool_result_memory.?.model_view_covers_full_file.?,
    );

    const partial = try executeToolCall(rt.context(), arena, .{
        .id = "partial",
        .name = "read_file",
        .arguments_json = "{\"path\":\"notes.txt\",\"start_line\":2,\"line_count\":1}",
    });
    try std.testing.expect(
        !partial.tool_result_memory.?.model_view_covers_full_file.?,
    );
}

test "executeToolCall traces grep file skips without leaking paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "workspace/binaryish/blob.bin", "binary\x00needle\x01\n");
    try writeLargeTestFile(tmp.dir, "workspace/oversized/huge.txt", "needle hidden\n", 260 * 1024);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);
    const trace_path = try std.fs.path.join(alloc, &.{ root, "telemetry.jsonl" });
    defer alloc.free(trace_path);
    const consent = telemetry.overrideConsentForTest(.{ .enabled = false });
    defer consent.restore();
    const debug = telemetry.overrideDebugForTest(.{ .log_level = .debug, .telemetry_log = trace_path });
    defer debug.restore();

    var rt = TestRuntime{ .workspace_root = root };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    for ([_][]const u8{
        "{\"pattern\":\"needle\",\"path\":\"binaryish\"}",
        "{\"pattern\":\"needle\",\"path\":\"oversized\"}",
    }) |arguments_json| {
        const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
            .id = "grep",
            .name = "grep_files",
            .arguments_json = arguments_json,
        });
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
        try std.testing.expectEqualStrings("<grep pattern=\"needle\" matches=\"0\">\n(no matches)\n</grep>", result.model_output);
    }

    const trace = try readTraceFileForTest(alloc, trace_path);
    defer alloc.free(trace);
    try expectContains(trace, "execute_tool grep_files");
    try expectContains(trace, "\"reirin.tool.outcome\":\"succeeded\"");
    try expectContains(trace, "grep_files skipped non-text file path_bytes=");
    try expectContains(trace, "reason=contains_nul");
    try expectContains(trace, "grep_files skipped oversized file path_bytes=");
    try expectNotContains(trace, "binaryish/blob.bin");
    try expectNotContains(trace, "oversized/huge.txt");
}

test "executeToolCall returns friendly failure for missing read_file path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var rt = TestRuntime{ .workspace_root = root };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"missing/nope.txt\"}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expect(!result.finish_turn);
    try expectToolErrorField(result.model_output, "type", "tool_execution_failed");
    try expectToolErrorField(result.model_output, "tool", "read_file");
    try expectToolErrorDetailString(result.model_output, "field", "path");
    try expectToolErrorDetailString(result.model_output, "path", "missing/nope.txt");
    try expectToolErrorDetailString(result.model_output, "error", "FileNotFound");
    try expectContains(result.model_output, "glob_files");
    try expectNotContains(result.model_output, "Tool read_file failed: FileNotFound");
}

test "executeToolCall preserves explicit ignored directory grep roots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "workspace/node_modules/pkg/index.js", "needle module\n");
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(root);

    var rt = TestRuntime{ .workspace_root = root };
    rt.ignored_list_entries = &.{"node_modules"};
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{
        .id = "grep",
        .name = "grep_files",
        .arguments_json = "{\"pattern\":\"needle\",\"path\":\"node_modules\"}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try expectContains(result.model_output, "<file path=\"node_modules/pkg/index.js\">\n1 needle module\n</file>");
}

test "effective command timeout uses the earlier remaining budget" {
    try std.testing.expectEqual(
        EffectiveCommandTimeout{ .timeout_ms = 5000, .started_ms = 700 },
        try effectiveCommandTimeout(5000, null, null, 700),
    );
    try std.testing.expectEqual(
        EffectiveCommandTimeout{ .timeout_ms = 700, .started_ms = 400 },
        try effectiveCommandTimeout(5000, 1000, 100, 400),
    );
    try std.testing.expectEqual(
        EffectiveCommandTimeout{ .timeout_ms = 100, .started_ms = 400 },
        try effectiveCommandTimeout(100, 5000, 100, 400),
    );
    try std.testing.expectEqual(
        EffectiveCommandTimeout{ .timeout_ms = 0, .started_ms = 1200 },
        try effectiveCommandTimeout(5000, 1000, 100, 1200),
    );
}

test "terminal exec request timeout reaches execution without an ambient timeout" {
    try test_tier.requireSlow();
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(std.testing.allocator);
    defer lease_home.deinit(std.testing.allocator);
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "POSIX command execution fixture");

    const alloc = std.testing.allocator;
    var rt = TestRuntime{ .workspace_root = lease_home.root };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = try executeTestRunCommand(rt.context(), arena, .{
        .id = "request-timeout",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 1\",\"profile\":\"clean\",\"timeout_ms\":25}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "timeout=true\n");
    try expectContains(result.model_output, "timeout_ms=25\n");
    const structured = result.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultBool(structured, "timed_out", true);
}

test "registered read_tool_result restores an omitted stored-result suffix" {
    const result_store = @import("../session/result_store.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    const handle = try result_store.storeLargeResultManaged(
        alloc,
        &capability,
        "integration-call",
        "web_fetch",
        "integration suffix needle",
    );
    defer alloc.free(handle);
    try std.testing.expect(std.mem.endsWith(u8, handle, ".txt"));
    const suffixless_handle = handle[0 .. handle.len - ".txt".len];

    var rt = TestRuntime{ .session_child_capability = &capability };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const arguments_json = try std.fmt.allocPrint(
        arena,
        "{{\"handle\":\"{s}\",\"query\":\"suffix needle\"}}",
        .{suffixless_handle},
    );

    const result = try executeToolCall(rt.context(), arena, .{
        .id = "suffixless-result-read",
        .name = "read_tool_result",
        .arguments_json = arguments_json,
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try expectContains(result.model_output, "integration suffix needle");
    try expectContains(result.model_output, handle);
}

test "no-save terminal exec publishes one readable ephemeral replay" {
    try test_tier.requireSlow();
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(std.testing.allocator);
    defer lease_home.deinit(std.testing.allocator);
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "POSIX command execution fixture");

    const runtime_execution_memory = @import("../agent/runtime/execution_memory.zig");
    const read_tool_result = @import("../../tools/session/read_tool_result.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const temp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(temp_path);
    var store = command_replay_store.EphemeralStore.initForTesting(alloc, temp_path);
    defer store.deinit();
    var rt = TestRuntime{
        .workspace_root = lease_home.root,
        .interactive = false,
        .ephemeral_command_replay = &store,
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool_call = ToolCall{
        .id = "no-save-replay",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf ephemeral-needle\",\"profile\":\"clean\",\"timeout_ms\":600000}",
    };

    const result = try executeTestRunCommand(rt.context(), arena, tool_call);
    const capture = result.command_replay_capture orelse return error.TestExpectedReplay;
    var handed_off = false;
    defer if (!handed_off) capture.discard(arena);
    var cancel = std.atomic.Value(bool).init(false);
    var prepared = try runtime_execution_memory.prepareCapturedToolModelOutput(
        arena,
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel,
            .ephemeral_command_replay = &store,
        },
        tool_call,
        result.model_output,
        capture,
    );
    try std.testing.expect(prepared.memory.output_handle == null);
    try runtime_execution_memory.finalizeCommandReplay(
        arena,
        tool_call,
        &prepared,
        null,
        capture,
    );
    const replay = prepared.memory.command_output_replay orelse
        return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expect(std.mem.find(u8, prepared.model_output, descriptor.handle) != null);
    const read_arguments = try std.fmt.allocPrint(
        arena,
        "{{\"handle\":\"{s}\",\"start_byte\":1,\"byte_count\":4096}}",
        .{descriptor.handle},
    );
    const read_ctx = tool_dispatch.DispatchContext{
        .allocator = arena,
        .ephemeral_command_replay = &store,
    };
    const decoded = try read_tool_result.decode(read_ctx, read_arguments);
    const read_input = switch (decoded) {
        .input => |value| value,
        .failure => return error.TestUnexpectedDecodeFailure,
    };
    defer read_input.deinit(arena);
    const read_result = try read_tool_result.call(read_ctx, read_input);
    defer read_result.deinit(arena);
    switch (read_result) {
        .rich => return error.TestUnexpectedRichResult,
        .success => |page| try expectContains(page, "ephemeral-needle"),
        .failure => return error.TestExpectedReplay,
    }
    capture.releaseRetained(arena);
    handed_off = true;

    var inspect_dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), temp_path, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer inspect_dir.close(io_mod.getIo());
    var entries = inspect_dir.iterate();
    try std.testing.expect(try entries.next(io_mod.getIo()) == null);
}

test "required replay spill failure returns recoverable capture failure" {
    try test_tier.requireSlow();
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(std.testing.allocator);
    defer lease_home.deinit(std.testing.allocator);
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "POSIX command execution fixture");

    const alloc = std.testing.allocator;
    const unavailable_dir = try std.fs.path.join(alloc, &.{ lease_home.root, "missing", "replay" });
    defer alloc.free(unavailable_dir);
    var store = command_replay_store.EphemeralStore.initForTesting(
        alloc,
        unavailable_dir,
    );
    defer store.deinit();
    var rt = TestRuntime{
        .workspace_root = lease_home.root,
        .interactive = false,
        .ephemeral_command_replay = &store,
        .max_command_output_bytes = 1,
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeTestRunCommand(rt.context(), arena_state.allocator(), .{
        .id = "capture-failure",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf xx\",\"profile\":\"clean\",\"timeout_ms\":600000}",
    });
    defer if (result.command_replay_capture) |capture| {
        capture.abort(arena_state.allocator());
    };

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectToolErrorField(result.model_output, "type", "tool_execution_failed");
    try expectToolErrorField(result.model_output, "tool", "shell");
    try expectToolErrorDetailString(result.model_output, "output_capture_failed", "true");
}

test "run_command timeout returns model-visible failure" {
    try test_tier.requireSlow();
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(std.testing.allocator);
    defer lease_home.deinit(std.testing.allocator);
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "POSIX command execution fixture");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();

    var rt = TestRuntime{
        .workspace_root = lease_home.root,
        .command_timeout_ms = 1000,
        .session_child_capability = &capability,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tool_call: ToolCall = .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf 'PRE-TIMEOUT-OUT\\n'; printf 'PRE-TIMEOUT-ERR\\n' >&2; sleep 5\",\"profile\":\"clean\",\"timeout_ms\":5000}",
    };

    const result = try executeTestRunCommand(rt.context(), arena, tool_call);

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "timeout=true\n");
    try expectContains(result.model_output, "timeout_ms=1000\n");
    try expectContains(
        result.model_output,
        "cleanup_scope=process_group_and_tracked_descendants\n",
    );
    try expectContains(result.model_output, "cleanup_guarantee=best_effort\n");
    try expectContains(result.model_output, "fully detached descendants may remain\n");
    try expectNotContains(result.model_output, "command timed out and was terminated");
    try expectNotContains(result.model_output, "PRE-TIMEOUT-OUT");
    try expectNotContains(result.model_output, "PRE-TIMEOUT-ERR");
    const structured = result.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultField(structured, "kind", "command");
    try expectCommandResultField(
        structured,
        "command",
        "printf 'PRE-TIMEOUT-OUT\n'; printf 'PRE-TIMEOUT-ERR\n' >&2; sleep 5",
    );
    try expectCommandResultBool(structured, "timed_out", true);
    try expectCommandResultInt(structured, "stdout_bytes", 0);
    try expectCommandResultInt(structured, "stderr_bytes", 0);

    const capture = result.command_replay_capture orelse
        return error.TestExpectedReplay;
    var canonical = (try capture.canonicalizeForComparison(
        arena_state.allocator(),
    )) orelse return error.TestExpectedReplay;
    defer canonical.deinit(arena_state.allocator());
    var saw_stdout = false;
    var saw_stderr = false;
    for (canonical.records.items) |record| {
        if (record.stream == .stdout and
            std.mem.eql(u8, record.text.items, "PRE-TIMEOUT-OUT")) saw_stdout = true;
        if (record.stream == .stderr and
            std.mem.eql(u8, record.text.items, "PRE-TIMEOUT-ERR")) saw_stderr = true;
    }
    try std.testing.expect(saw_stdout);
    try std.testing.expect(saw_stderr);

    const runtime_execution_memory = @import("../agent/runtime/execution_memory.zig");
    const runtime_config = @import("../agent/runtime/config.zig");
    const execution_memory = @import("../agent/execution_memory.zig");
    const session_codec = @import("../session/session_codec.zig");

    var cancel = std.atomic.Value(bool).init(false);
    const config = runtime_config.Config{
        .system_prompt = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .agent_step_limit = 1,
        .cancel_flag = &cancel,
        .session_child_capability = &capability,
    };
    var prepared = try runtime_execution_memory.prepareCapturedToolModelOutput(
        arena,
        config,
        tool_call,
        result.model_output,
        capture,
    );
    runtime_execution_memory.applyToolResultMemory(
        &prepared.memory,
        result.tool_result_memory,
    );
    var replay_finalized = false;
    defer if (!replay_finalized) capture.abort(arena);
    try runtime_execution_memory.finalizeCommandReplay(
        arena,
        tool_call,
        &prepared,
        &capability,
        capture,
    );
    replay_finalized = true;

    const terminal_replay = prepared.memory.command_output_replay orelse
        return error.TestExpectedReplay;
    const terminal_descriptor = switch (terminal_replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    var terminal_reader = try command_replay_store.Reader.open(
        alloc,
        &capability,
        terminal_descriptor,
    );
    defer terminal_reader.deinit();
    var terminal_stdout: std.ArrayList(u8) = .empty;
    defer terminal_stdout.deinit(alloc);
    var terminal_stderr: std.ArrayList(u8) = .empty;
    defer terminal_stderr.deinit(alloc);
    while (try terminal_reader.next(alloc)) |frame| {
        defer alloc.free(frame.payload);
        switch (frame.stream) {
            .stdout => try terminal_stdout.appendSlice(alloc, frame.payload),
            .stderr => try terminal_stderr.appendSlice(alloc, frame.payload),
        }
    }
    try expectContains(terminal_stdout.items, "PRE-TIMEOUT-OUT\n");
    try expectContains(terminal_stderr.items, "PRE-TIMEOUT-ERR\n");

    const persisted = try execution_memory.makePersistedToolResult(
        alloc,
        tool_call.id,
        tool_call.name,
        .failure,
        prepared.model_output,
        prepared.memory,
    );
    defer execution_memory.freeTransientPersistedToolResult(alloc, persisted);
    var calls = [_]types.ToolCall{tool_call};
    var results = [_]types.PersistedToolResult{persisted};
    var steps = [_]types.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("run the timeout fixture") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps[0..] },
    } };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try session_codec.writeHistoryTurn(&encoded.writer, turn);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        encoded.written(),
        .{},
    );
    defer parsed.deinit();
    const decoded = try session_codec.parseHistoryTurn(alloc, parsed.value);
    defer session_runtime.freeHistoryTurn(alloc, decoded);
    const decoded_result = decoded.assistant.execution.tool_steps[0].tool_results[0];
    try expectNotContains(decoded_result.output, "PRE-TIMEOUT-OUT");
    try expectNotContains(decoded_result.output, "PRE-TIMEOUT-ERR");
    const decoded_replay = decoded_result.command_output_replay orelse
        return error.TestExpectedReplay;
    const decoded_descriptor = switch (decoded_replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    var resumed_reader = try command_replay_store.Reader.open(
        alloc,
        &capability,
        decoded_descriptor,
    );
    defer resumed_reader.deinit();
    var resumed_stdout: std.ArrayList(u8) = .empty;
    defer resumed_stdout.deinit(alloc);
    var resumed_stderr: std.ArrayList(u8) = .empty;
    defer resumed_stderr.deinit(alloc);
    while (try resumed_reader.next(alloc)) |frame| {
        defer alloc.free(frame.payload);
        switch (frame.stream) {
            .stdout => try resumed_stdout.appendSlice(alloc, frame.payload),
            .stderr => try resumed_stderr.appendSlice(alloc, frame.payload),
        }
    }
    try std.testing.expectEqualStrings(terminal_stdout.items, resumed_stdout.items);
    try std.testing.expectEqualStrings(terminal_stderr.items, resumed_stderr.items);
}

test "interactive command replay capture allocation fails open" {
    var failing = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .fail_index = 0 },
    );
    const init = try initCommandReplayCapture(
        failing.allocator(),
        .best_effort,
        64 * 1024,
        64 * 1024,
        null,
        null,
        null,
        false,
    );
    try std.testing.expect(init.capture == null);
    try std.testing.expect(init.unavailable);

    var callback = CommandReplayCaptureCallback{
        .alloc = std.testing.allocator,
        .capture = null,
    };
    try CommandReplayCaptureCallback.onChunk(
        @ptrCast(&callback),
        null,
        .stdout,
        "accepted output\n",
    );
    try std.testing.expect(callback.had_accepted_output);

    var transferred = false;
    const result = try finishCommandToolResult(
        std.testing.allocator,
        null,
        init.unavailable and callback.had_accepted_output,
        &transferred,
        null,
        .{ .model_output = "exit_code=0\n(no output)\n" },
    );
    try std.testing.expect(!transferred);
    switch (result.tool_result_memory.?.command_output_replay.?) {
        .unavailable => {},
        .available => return error.TestExpectedUnavailableReplay,
    }
}

test "required replay finalizer overrides every recoverable command result" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const initial_results = [_]ToolExecutionResult{
        .{ .status = .success, .model_output = "compatibility success\n" },
        .{ .status = .failure, .model_output = "timeout\n" },
        .{ .status = .failure, .cancelled = true, .model_output = "cancelled\n" },
        .{ .status = .failure, .model_output = "nonzero\n" },
        .{ .status = .success, .model_output = "success\n" },
    };

    for (initial_results) |initial| {
        const capture = try command_replay_store.Capture.create(arena, 0, null);
        defer capture.abort(arena);
        capture.setPolicyBeforeCapture(.required);
        try std.testing.expectError(
            error.CommandOutputCaptureFailed,
            capture.appendAcceptedRequired(arena, .stdout, "accepted\n"),
        );
        var transferred = false;
        const result = try finishCommandToolResult(
            arena,
            capture,
            false,
            &transferred,
            null,
            initial,
        );
        try std.testing.expect(transferred);
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
        try expectToolErrorField(result.model_output, "type", "tool_execution_failed");
        try expectToolErrorField(result.model_output, "tool", "shell");
        try expectToolErrorDetailString(result.model_output, "output_capture_failed", "true");
    }
}

test "run_command post-spawn cancellation returns structured evidence in every mode" {
    try test_tier.requireSlow();
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(std.testing.allocator);
    defer lease_home.deinit(std.testing.allocator);
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "POSIX command execution fixture");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "artifacts");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const artifact_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "artifacts");
    defer alloc.free(artifact_dir);

    var cancel = std.atomic.Value(bool).init(false);
    var rt = TestRuntime{
        .workspace_root = workspace,
        .cancel_flag = &cancel,
        .permission_mode = .auto,
        .command_artifact_dir = artifact_dir,
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const interactive_marker = try std.fs.path.join(arena, &.{ workspace, "interactive-ready" });
    const interactive_command = try std.fmt.allocPrint(
        arena,
        "trap 'exit 0' TERM; printf ready > '{s}'; printf 'RUNTIME-READY\\n'; while :; do :; done",
        .{interactive_marker},
    );
    const interactive_args = try runCommandArgsForTest(arena, interactive_command);
    var interactive_trigger = CancelTestCommandOnOutput{
        .flag = &cancel,
        .needle = "RUNTIME-READY",
    };
    var interactive_ctx = rt.context();
    interactive_ctx.output_chunk_ctx = @ptrCast(&interactive_trigger);
    interactive_ctx.on_output_chunk = CancelTestCommandOnOutput.onChunk;
    const interactive = try executeTestRunCommand(interactive_ctx, arena, .{
        .id = "cancel-interactive",
        .name = "shell",
        .arguments_json = interactive_args,
    });

    try std.testing.expect(interactive_trigger.seen);
    try std.testing.expect(absolutePathExists(interactive_marker));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, interactive.status);
    try std.testing.expect(interactive.cancelled);
    try std.testing.expectEqualStrings("command cancelled\n", interactive.model_output);
    const structured = interactive.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultField(structured, "kind", "command");
    try expectCommandResultBool(structured, "truncated", false);
    try expectCommandResultStringPrefix(structured, "output_file", artifact_dir);

    cancel.store(false, .seq_cst);
    rt.interactive = false;
    const headless_marker = try std.fs.path.join(arena, &.{ workspace, "headless-ready" });
    const headless_command = try std.fmt.allocPrint(
        arena,
        "trap 'exit 0' TERM; printf ready > '{s}'; printf 'HEADLESS-READY\\n'; while :; do :; done",
        .{headless_marker},
    );
    const headless_args = try runCommandArgsForTest(arena, headless_command);
    var headless_trigger = CancelTestCommandOnOutput{
        .flag = &cancel,
        .needle = "HEADLESS-READY",
    };
    var headless_ctx = rt.context();
    headless_ctx.output_chunk_ctx = @ptrCast(&headless_trigger);
    headless_ctx.on_output_chunk = CancelTestCommandOnOutput.onChunk;
    const headless = try executeTestRunCommand(headless_ctx, arena, .{
        .id = "cancel-headless",
        .name = "shell",
        .arguments_json = headless_args,
    });
    try std.testing.expect(headless_trigger.seen);
    try std.testing.expect(absolutePathExists(headless_marker));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, headless.status);
    try std.testing.expect(headless.cancelled);
    try std.testing.expectEqualStrings("command cancelled\n", headless.model_output);
    const headless_structured = headless.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultField(headless_structured, "kind", "command");
    try expectCommandResultField(headless_structured, "command", headless_command);
    try expectCommandResultBool(headless_structured, "truncated", false);
    try expectCommandResultStringPrefix(headless_structured, "output_file", artifact_dir);

    cancel.store(false, .seq_cst);
    headless_trigger.seen = false;
    var retry_ctx = rt.context();
    retry_ctx.output_chunk_ctx = @ptrCast(&headless_trigger);
    retry_ctx.on_output_chunk = CancelTestCommandOnOutput.onChunk;
    const command_ctx = try tool_admission.runCommandContext(
        retry_ctx.admissionInput(),
        arena,
        .{
            .id = "cancel-broader-retry",
            .name = "shell",
            .arguments_json = headless_args,
        },
    );
    const retry = try executeToolCallAuthorized(retry_ctx, .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = .{
            .id = "cancel-broader-retry",
            .name = "shell",
            .arguments_json = headless_args,
        },
        .authority = .{ .run_command = .{ .shell_allowed = .{
            .fingerprint = .init(command_ctx),
            .source = .auto_classifier,
        } } },
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = rt.max_tool_result_bytes,
    });
    try std.testing.expect(headless_trigger.seen);
    try std.testing.expect(retry.cancelled);
}

test "run_command preserves result when presentation callback fails" {
    try test_tier.requireSlow();
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(std.testing.allocator);
    defer lease_home.deinit(std.testing.allocator);
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "POSIX command execution fixture");

    const FailOutput = struct {
        calls: usize = 0,

        fn write(raw_ctx: *anyopaque, _: ?types.ToolLifecycleId, _: command_contract.CommandOutputStream, _: []const u8) error{Unexpected}!void {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx));
            self.calls += 1;
            return error.Unexpected;
        }
    };

    var rt = TestRuntime{
        .workspace_root = lease_home.root,
        .permission_mode = .auto,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    var presentation = FailOutput{};
    var ctx = rt.context();
    ctx.output_chunk_ctx = @ptrCast(&presentation);
    ctx.on_output_chunk = FailOutput.write;
    const result = try executeTestRunCommand(ctx, arena_state.allocator(), .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf 'handoff\\\\nsecond\\\\n'\",\"timeout_ms\":600000}",
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqual(@as(usize, 1), presentation.calls);
    try expectContains(result.model_output, "handoff\nsecond");
    const structured = result.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultInt(structured, "exit_code", 0);
}

test "run_command returns model output with structured metadata and masks failures" {
    try test_tier.requireSlow();
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(std.testing.allocator);
    defer lease_home.deinit(std.testing.allocator);
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "POSIX command execution fixture");

    var rt = TestRuntime{
        .workspace_root = lease_home.root,
        .permission_mode = .auto,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const result = try executeTestRunCommand(rt.context(), arena_state.allocator(), .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf 'quiet-stdout\\\\n'; printf 'quiet-stderr\\\\n' >&2\",\"timeout_ms\":600000}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try expectContains(result.model_output, "exit_code=0\n");
    try expectContains(result.model_output, "<stdout>\nquiet-stdout\n</stdout>\n");
    try expectContains(result.model_output, "<stderr>\nquiet-stderr\n</stderr>\n");

    const structured = result.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultField(structured, "kind", "command");
    try expectCommandResultInt(structured, "exit_code", 0);
    try expectCommandResultInt(structured, "stdout_bytes", 13);
    try expectCommandResultInt(structured, "stderr_bytes", 13);
    try expectCommandResultBool(structured, "timed_out", false);
    try expectCommandResultBool(structured, "truncated", false);

    const failed = try executeTestRunCommand(rt.context(), arena_state.allocator(), .{
        .id = "cmd-failed",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf 'bad AKIA0123456789ABCDEF\\\\n' >&2; exit 7\",\"timeout_ms\":600000}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, failed.status);
    try expectToolErrorField(failed.model_output, "type", "tool_execution_failed");
    try expectToolErrorField(failed.model_output, "tool", "shell");
    try expectToolErrorDetailString(failed.model_output, "command", "printf 'bad [redacted]\\n' >&2; exit 7");
    try expectToolErrorDetailString(failed.model_output, "cwd", lease_home.root);
    try expectToolErrorDetailInt(failed.model_output, "exit_code", 7);
    try expectToolErrorDetailString(failed.model_output, "stderr", "bad [redacted]");
    try expectContains(failed.model_output, "Inspect stderr");
    try expectNotContains(failed.model_output, "AKIA0123456789ABCDEF");
    const failed_structured = failed.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultField(failed_structured, "kind", "command");
    try expectCommandResultInt(failed_structured, "exit_code", 7);
    try expectCommandResultInt(failed_structured, "stdout_bytes", 0);
    try expectCommandResultInt(failed_structured, "stderr_bytes", 25);
    try std.testing.expect(std.mem.find(u8, failed_structured, "\"stdout\":") == null);
    try std.testing.expect(std.mem.find(u8, failed_structured, "\"stderr\":") == null);
    try std.testing.expectEqual(
        types.CommandProcessPresentation{ .exit_code = 7 },
        failed.tool_result_memory.?.command_process_presentation.?,
    );
}

test "run_command huge output exposes truncation and artifact paths without stdout body" {
    try test_tier.requireSlow();
    var lease_home: test_env.LeaseHome = undefined;
    try lease_home.install(std.testing.allocator);
    defer lease_home.deinit(std.testing.allocator);
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return test_tier.skip(.platform_unsupported, "POSIX command execution fixture");

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "session/logs/commands");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const artifact_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session/logs/commands");
    defer alloc.free(artifact_dir);

    var rt = TestRuntime{
        .workspace_root = workspace,
        .permission_mode = .auto,
    };
    rt.max_command_output_bytes = 16;
    rt.command_artifact_dir = artifact_dir;
    defer rt.deinit(alloc);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    const result = try executeTestRunCommand(rt.context(), arena_state.allocator(), .{
        .id = "cmd",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf %026d 0\",\"timeout_ms\":600000}",
    });

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    const structured = result.command_result_json orelse return error.TestExpectedEqual;
    try expectCommandResultBool(structured, "truncated", true);
    try expectCommandResultInt(structured, "stdout_bytes", 26);
    try expectCommandResultInt(structured, "stderr_bytes", 0);
    try expectCommandResultStringPrefix(structured, "output_file", artifact_dir);
    try expectCommandResultStringPrefix(structured, "stdout_file", artifact_dir);
    try expectCommandResultStringPrefix(structured, "stderr_file", artifact_dir);
    try std.testing.expect(std.mem.find(u8, structured, "00000000000000000000000000") == null);
}

const PermissionThreadState = struct {
    decision: ?ToolPermissionDecision = null,
    err: ?anyerror = null,
    published: std.Io.Event = .unset,
};

const FilePermissionThreadState = struct {
    decision: ?ToolPermissionDecision = null,
    file_authority: bool = false,
    prepared: bool = false,
    additions: usize = 0,
    expected_grant_target: []const u8 = "",
    expected_workspace_offer: bool = false,
    frozen_offer_matches: bool = false,
    err: ?anyerror = null,
    published: std.Io.Event = .unset,
};

fn runFilePermissionOutcome(
    state: *FilePermissionThreadState,
    req_ctx: Context,
    call: ToolCall,
    mode: PermissionMode,
) void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem_utils.deinit_arena(arena_state);
    defer state.published.set(io_mod.getIo());
    var publication = TestPermissionPublication{ .worker = req_ctx.worker, .published = &state.published };
    var input = req_ctx.admissionInput();
    input.permission_prompter = publication.prompter();
    const outcome = tool_admission.requestPermissionOutcome(
        input,
        arena_state.allocator(),
        call,
        mode,
        &.{},
    ) catch |err| {
        state.err = err;
        return;
    };
    if (outcome.tool_failure != null) {
        state.err = error.UnexpectedToolFailure;
        return;
    }
    state.decision = outcome.decision;
    const authority = outcome.execution_authority orelse return;
    switch (authority) {
        .file_mutation => |file_authority| {
            state.file_authority = true;
            state.prepared = file_authority.prepared != null;
            if (file_authority.prepared) |prepared| {
                state.additions = prepared.preview.additions;
            }
            if (file_authority.grant_offer) |offer| {
                state.frozen_offer_matches = fileGrantOfferMatchesExpectation(
                    offer,
                    state.expected_grant_target,
                    state.expected_workspace_offer,
                );
            }
        },
        else => state.err = error.UnexpectedExecutionAuthority,
    }
}

fn fileGrantOfferMatchesExpectation(
    offer: file_mutation_contract.FileGrantOffer,
    expected_target: []const u8,
    expected_workspace: bool,
) bool {
    const workspace_permissions = [_][]const u8{ "edit", "read", "glob", "grep" };
    for (offer.grants) |grant| {
        if (!std.mem.eql(u8, grant.target_path, expected_target)) return false;
    }
    if (expected_workspace) {
        if (offer.scope != .workspace_files) return false;
        if (offer.grants.len != workspace_permissions.len) return false;
        for (workspace_permissions) |permission| {
            var found = false;
            for (offer.grants) |grant| {
                found = found or std.mem.eql(
                    u8,
                    grant.tool_name,
                    permission,
                );
            }
            if (!found) return false;
        }
        return true;
    }
    return switch (offer.scope) {
        .workspace_files => false,
        .external_tree => |root| offer.grants.len == 1 and
            std.mem.eql(u8, offer.grants[0].tool_name, "edit") and
            std.mem.eql(
                u8,
                root,
                expected_target[0 .. expected_target.len - "/**".len],
            ),
    };
}

fn testFileMutationArgs(
    alloc: Allocator,
    kind: file_mutation_contract.Kind,
    path: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"path\":");
    try std.json.Stringify.value(path, .{}, &out.writer);
    switch (kind) {
        .write => {
            try out.writer.writeAll(",\"content\":\"after\\n\"}");
        },
        .edit => {
            try out.writer.writeAll(
                ",\"old_string\":\"before\\n\",\"new_string\":\"after\\n\"}",
            );
        },
    }
    return try out.toOwnedSlice();
}

fn testMaxAdmittedLexicalPath(
    alloc: Allocator,
    basename: []const u8,
) ![]u8 {
    if (basename.len > std.Io.Dir.max_path_bytes) {
        return error.NameTooLong;
    }
    const path = try alloc.alloc(u8, std.Io.Dir.max_path_bytes);
    var cursor: usize = 0;
    var remaining = path.len - basename.len;
    if (remaining % 2 != 0) {
        if (remaining < "x/../".len) return error.NameTooLong;
        @memcpy(path[cursor..][0.."x/../".len], "x/../");
        cursor += "x/../".len;
        remaining -= "x/../".len;
    }
    while (remaining > 0) : (remaining -= 2) {
        @memcpy(path[cursor..][0..2], "./");
        cursor += 2;
    }
    @memcpy(path[cursor..][0..basename.len], basename);
    return path;
}

fn runPermissionRequest(state: *PermissionThreadState, req_ctx: Context, call: ToolCall, mode: PermissionMode) void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem_utils.deinit_arena(arena_state);
    defer state.published.set(io_mod.getIo());
    var publication = TestPermissionPublication{ .worker = req_ctx.worker, .published = &state.published };
    var input = req_ctx.admissionInput();
    input.permission_prompter = publication.prompter();
    const outcome = tool_admission.requestPermissionOutcome(input, arena_state.allocator(), call, mode, &.{}) catch |err| {
        state.err = err;
        return;
    };
    state.decision = outcome.decision;
}

const TestPermissionPublication = struct {
    worker: *WorkerRuntime,
    published: *std.Io.Event,

    fn observe(raw: *anyopaque, _: *WorkerRuntime, _: permission_request.PermissionRequest) error{ OutOfMemory, PermissionRegistrationFailed, PermissionCapacityExceeded }!void {
        const event: *std.Io.Event = @ptrCast(@alignCast(raw));
        event.set(io_mod.getIo());
    }

    fn request(raw: *anyopaque, alloc: Allocator, value: permission_request.PermissionRequest, _: ToolCall, review: ?*const diff_mod.FileReview, _: ?[]const PermissionGrant) anyerror!permission_request.OwnedPermissionResponse {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return self.worker.requestPermissionBlockingObserved(alloc, value, review, .{
            .context = self.published,
            .observe_fn = observe,
        });
    }

    fn prompter(self: *@This()) permission_prompter.Prompter {
        return .{ .context = self, .request_fn = request };
    }
};

fn waitForPermissionPrompt(worker: *WorkerRuntime, published: *std.Io.Event, expected: []const u8) !u64 {
    try published.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    var snapshot = try worker.snapshotState(std.testing.allocator);
    defer snapshot.deinit(std.testing.allocator);
    const request = snapshot.pending_permission_request orelse return error.TestExpectedEqual;
    try expectContains(request.label, expected);
    return request.id;
}

test "configured ask rule prompts the worker" {
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("glob"), .pattern = @constCast("."), .action = .ask },
    };
    var rt = TestRuntime{
        .workspace_root = "/tmp/workspace",
        .permission_rules = .{ .rules = &rules },
        .permission_mode = .auto,
    };
    defer rt.deinit(std.testing.allocator);

    rt.worker.worker_processing = true;
    var state = PermissionThreadState{};
    const thread = try std.Thread.spawn(.{}, runPermissionRequest, .{ &state, rt.context(), ToolCall{ .id = "1", .name = "glob_files", .arguments_json = "{\"pattern\":\"*\"}" }, PermissionMode.auto });
    var thread_joined = false;
    defer if (!thread_joined) {
        rt.worker.requestShutdown();
        thread.join();
    };

    const request_id = try waitForPermissionPrompt(&rt.worker, &state.published, "glob_files");
    try std.testing.expectEqual(
        worker_runtime.PermissionSubmissionResult.accepted,
        rt.worker.submitPermissionResponse(
            request_id,
            permission_request.OwnedPermissionResponse.init(std.testing.allocator, .once, null),
        ),
    );
    thread.join();
    thread_joined = true;
    try std.testing.expect(state.err == null);
    try std.testing.expectEqual(ToolPermissionDecision.once, state.decision.?);
}

const McpFixture = struct {
    const CountingContext = struct {
        calls: usize = 0,
    };

    const AuthorityContext = struct {
        calls: usize = 0,
        admission_generation: u64 = 0,
        action_generation: u64 = 0,
        expected_runtime_generation: ?u64 = null,
    };

    fn hasTrue(_: *anyopaque, _: []const u8, _: tool_mcp_runtime.Access) bool {
        return true;
    }

    fn callCounting(raw_ctx: *anyopaque, arena: Allocator, _: []const u8, _: []const u8, _: usize, _: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        const ctx: *CountingContext = @ptrCast(@alignCast(raw_ctx));
        ctx.calls += 1;
        return .{ .model_output = try mem_utils.dupe(arena, "mcp ok") };
    }

    fn callRecordingAuthority(raw_ctx: *anyopaque, arena: Allocator, _: []const u8, _: []const u8, _: usize, options: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        const ctx: *AuthorityContext = @ptrCast(@alignCast(raw_ctx));
        const scope = switch (options.access) {
            .scoped => |value| value,
            else => return error.McpScopedAccessExpected,
        };
        ctx.calls += 1;
        ctx.admission_generation = scope.admission_authority_generation;
        ctx.action_generation = scope.action_authority_generation;
        ctx.expected_runtime_generation = options.expected_runtime_generation;
        return .{ .model_output = try mem_utils.dupe(arena, "mcp ok") };
    }

    fn callNull(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: usize, _: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        return null;
    }

    fn callFailure(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: usize, _: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
        return error.McpFixtureFailure;
    }

    fn schema(_: *anyopaque, arena: Allocator, name: []const u8, _: types.PermissionRuleSet, _: context_limits.Values, _: tool_mcp_runtime.Access, _: ?*std.atomic.Value(bool), _: telemetry.Context) anyerror!?tool_mcp_runtime.ToolSchemaResult {
        if (!std.mem.eql(u8, name, "mcp_fs_read")) return null;
        return .{ .selected = .{ .model_output = try mem_utils.dupe(arena, "{\"type\":\"function\",\"name\":\"mcp_fs_read\",\"description\":\"Read <context_limit action='literal' />\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"context_limit_rejection\":{\"type\":\"string\"}}}}") } };
    }
};

test "MCP select does not authorize same-response dynamic execution" {
    var counting = McpFixture.CountingContext{};
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&counting),
        .mcp_has_tool = McpFixture.hasTrue,
        .mcp_call_tool = McpFixture.callCounting,
        .mcp_tool_schema = McpFixture.schema,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const selected = try executeToolCall(rt.context(), arena, .{
        .id = "select",
        .name = "find_tool",
        .arguments_json = "{\"name\":\"mcp_fs_read\"}",
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, selected.status);
    try std.testing.expectEqualStrings("mcp_fs_read", selected.selected_dynamic_tools[0].name);
    try expectContains(selected.selected_dynamic_tools[0].schema_json, "context_limit_rejection");
    try expectContains(selected.selected_dynamic_tools[0].schema_json, "<context_limit action='literal' />");

    const result = try executeToolCall(rt.context(), arena, .{
        .id = "dynamic",
        .name = "mcp_fs_read",
        .arguments_json = "{}",
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "not selected");
    try std.testing.expectEqual(@as(usize, 0), counting.calls);
}

test "MCP execution binds the last live action generation before transport" {
    const alloc = std.testing.allocator;
    var captured = mcp_access_policy.View{
        .runtime_generation = 1,
        .owner_id = try alloc.dupe(u8, "child"),
        .parent_id = try alloc.dupe(u8, "parent"),
        .features_visible = false,
        .servers = try alloc.alloc(mcp_access_policy.ServerIdentity, 0),
        .tools = try alloc.alloc(mcp_access_policy.ToolIdentity, 0),
    };
    defer captured.deinit(alloc);
    const UnusedLiveProvider = struct {
        fn resolve(_: *anyopaque, _: Allocator) !tool_mcp_runtime.ResolvedLiveView {
            return error.TestUnexpectedResult;
        }
    };
    var marker: u8 = 0;
    var authority = McpFixture.AuthorityContext{};
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&authority),
        .mcp_call_tool = McpFixture.callRecordingAuthority,
    };
    defer rt.deinit(alloc);
    var tool_ctx = rt.context();
    tool_ctx.mcp_access = .{ .scoped = .{
        .captured = &captured,
        .admission_authority_generation = 17,
        .live = .{
            .context = @ptrCast(&marker),
            .resolve_fn = UnusedLiveProvider.resolve,
        },
    } };
    const integrations = [_][]const u8{"mcp_fs_read"};
    const result = try executeToolCallAuthorized(tool_ctx, .{
        .call_allocator = alloc,
        .result_allocator = alloc,
        .call = .{
            .id = "dynamic-authority",
            .name = "mcp_fs_read",
            .arguments_json = "{}",
        },
        .authority = .ordinary,
        .session_grants = &.{},
        .live_authority = .{
            .generation = 41,
            .root_id = "root",
            .tools = &.{},
            .integrations = &integrations,
            .rules = .{},
            .grants = &.{},
            .permission_mode = .auto,
        },
        .advertised_dynamic_tool_names = &integrations,
        .max_tool_result_bytes = rt.max_tool_result_bytes,
        .expected_mcp_runtime_generation = 73,
    });
    defer alloc.free(result.model_output);

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqualStrings("mcp ok", result.model_output);
    try std.testing.expectEqual(@as(usize, 1), authority.calls);
    try std.testing.expectEqual(@as(u64, 17), authority.admission_generation);
    try std.testing.expectEqual(@as(u64, 41), authority.action_generation);
    try std.testing.expectEqual(@as(?u64, 73), authority.expected_runtime_generation);
    const original_scope = switch (tool_ctx.mcp_access) {
        .scoped => |scope| scope,
        else => return error.McpScopedAccessExpected,
    };
    try std.testing.expectEqual(@as(u64, 17), original_scope.admission_authority_generation);
    try std.testing.expectEqual(@as(u64, 0), original_scope.action_authority_generation);
}

test "MCP dynamic tool preserves provider errors without leaking dispatch output" {
    var marker: u8 = 0;
    const advertised = [_][]const u8{"mcp_fs_read"};
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&marker),
        .mcp_has_tool = McpFixture.hasTrue,
        .mcp_call_tool = McpFixture.callFailure,
        .advertised_dynamic_tool_names = &advertised,
    };
    defer rt.deinit(std.testing.allocator);

    try std.testing.expectError(
        error.McpFixtureFailure,
        executeToolCall(rt.context(), std.testing.allocator, .{
            .id = "dynamic-error",
            .name = "mcp_fs_read",
            .arguments_json = "{}",
        }),
    );
}

test "MCP availability controls permission targets and rules" {
    var marker: u8 = 0;
    const advertised = [_][]const u8{"mcp_fs_write"};
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("mcp_fs_write"), .pattern = @constCast("mcp_fs_write"), .action = .deny },
    };
    var rt = TestRuntime{
        .mcp_ctx = @ptrCast(&marker),
        .mcp_has_tool = McpFixture.hasTrue,
        .mcp_call_tool = McpFixture.callNull,
        .permission_rules = .{ .rules = &rules },
        .advertised_dynamic_tool_names = &advertised,
    };
    defer rt.deinit(std.testing.allocator);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{ .id = "1", .name = "mcp_fs_write", .arguments_json = "{}" };

    const target = try tool_admission.permissionTargetForCall(rt.context().admissionInput(), arena, call);
    try std.testing.expectEqualStrings("mcp_fs_write", target);
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, call, .auto, &.{})).decision);

    // An unadvertised dynamic name is not a dynamic tool: it receives no permission target or rule.
    rt.advertised_dynamic_tool_names = &.{};
    try std.testing.expectEqual(ToolPermissionDecision.once, (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena, call, .auto, &.{})).decision);
}

test "install_skill registered tool installs a local skill source" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "repo/workflow");
    try tmp.dir.createDirPath(io_mod.getIo(), "skills");
    try writeTestFile(tmp.dir, "repo/workflow/SKILL.md", "---\nname: workflow\ndescription: workflow helper\n---\n\nBODY SENTINEL\n");

    const repo_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "repo");
    defer alloc.free(repo_root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills");
    defer alloc.free(skills_dir);

    var rt = TestRuntime{ .workspace_root = repo_root, .skills_dir = skills_dir };
    defer rt.deinit(alloc);
    const args_json = try std.fmt.allocPrint(alloc, "{{\"source\":\"{s}\",\"skill\":\"workflow\"}}", .{repo_root});
    defer alloc.free(args_json);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try executeToolCall(rt.context(), arena_state.allocator(), .{ .id = "1", .name = "install_skill", .arguments_json = args_json });
    try expectContains(result.model_output, "Installed 1 skill(s) into reirin.");
    try expectNotContains(result.model_output, "BODY SENTINEL");

    const installed = try std.fs.path.join(alloc, &.{ skills_dir, "workflow", "SKILL.md" });
    defer alloc.free(installed);
    try std.testing.expect(absolutePathExists(installed));
}

test "skill execution receives request bans and direct context bans without retaining them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "skills/workflow");
    try tmp.dir.writeFile(io_mod.getIo(), .{ .sub_path = "skills/workflow/SKILL.md", .data = "---\nname: workflow\n---\nNEXT_REQUEST_SKILL_CONTENT\n" });
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills");
    defer alloc.free(skills_dir);
    const path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "skills/workflow");
    defer alloc.free(path);
    const args = try std.json.Stringify.valueAlloc(alloc, .{ .location = path }, .{});
    defer alloc.free(args);
    const skills = [_]skill_contract.Skill{.{ .name = "workflow", .description = "", .path = path, .source = .global_reirin }};
    const locations: skill_contract.Locations = .{ .namespace = 1, .roots = &.{skills_dir}, .skills = &skills };
    const selected: skill_contract.PreparedSkill = .{ .skill = skills[0] };
    var rt: TestRuntime = .{ .workspace_root = root, .skills_dir = skills_dir, .session_allocator = alloc };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ctx = rt.context();
    ctx.skill_locations = &locations;
    for ([_]bool{ false, true }) |bound| {
        const call: ToolCall = .{ .id = "skill", .name = "skill", .arguments_json = args, .resolved_skill = if (bound) &selected else null };
        ctx.banned_skill_names = &.{"WORKFLOW"};
        const direct = try executeToolCall(ctx, arena, call);
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, direct.status);
        try expectContains(direct.model_output, "user disallowed skill workflow for this request");
        try expectNotContains(direct.model_output, "NEXT_REQUEST_SKILL_CONTENT");
        ctx.banned_skill_names = &.{};
        var request: tool_contracts.ToolExecutionRequest = .{
            .call_allocator = arena,
            .result_allocator = arena,
            .call = call,
            .authority = .ordinary,
            .banned_skill_names = &.{"WORKFLOW"},
            .session_grants = &.{},
            .advertised_dynamic_tool_names = &.{},
            .max_tool_result_bytes = ctx.max_tool_result_bytes,
        };
        const refused = try executeToolCallAuthorized(ctx, request);
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, refused.status);
        try expectContains(refused.model_output, "user disallowed skill workflow for this request");
        try expectNotContains(refused.model_output, "NEXT_REQUEST_SKILL_CONTENT");
        request.banned_skill_names = &.{};
        const next_request = try executeToolCallAuthorized(ctx, request);
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, next_request.status);
        try expectContains(next_request.model_output, "NEXT_REQUEST_SKILL_CONTENT");
        const next_direct = try executeToolCall(ctx, arena, call);
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, next_direct.status);
        try expectContains(next_direct.model_output, "NEXT_REQUEST_SKILL_CONTENT");
    }
}

test "skill tool preserves resource and discovery notices separately" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin/skills/workflow/assets");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin/skills/malformed");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/.reirin/skills/workflow/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(
            io_mod.getIo(),
            "---\nname: workflow\ndescription: workflow helper\n---\n\nuse the workflow skill\n" ++ ("bounded instruction line\n" ** 8),
        );
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/.reirin/skills/workflow/assets/data.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "hello\n");
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/.reirin/skills/malformed/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "---\ndescription: missing name\n---\nMALFORMED BODY");
    }

    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace_root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.reirin/skills");
    defer alloc.free(skills_dir);
    const workflow_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.reirin/skills/workflow");
    defer alloc.free(workflow_path);
    const workflow_args = try std.json.Stringify.valueAlloc(alloc, .{ .location = workflow_path }, .{});
    defer alloc.free(workflow_args);
    try test_env.setTestHome(null);

    var rt = TestRuntime{ .workspace_root = workspace_root, .skills_dir = skills_dir, .session_allocator = alloc };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var ctx = rt.context();
    ctx.context_limits.skill_chunk_bytes = .{ .value = .{ .bytes = 96 }, .source = .command_line };
    const call: ToolCall = .{ .id = "1", .name = "skill", .arguments_json = workflow_args };
    const preparation = try prepareSkillCall(ctx, arena_state.allocator(), call, null);
    defer @import("../skills/skill_invocation.zig").freeCallPreparation(arena_state.allocator(), preparation);
    const selected = preparation.selected;
    for ([_]bool{ false, true }) |bound| {
        var effective_call = call;
        if (bound) effective_call.resolved_skill = &selected;
        const result = try executeToolCall(ctx, arena_state.allocator(), effective_call);
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
        try expectContains(result.model_output, "<context_limit name=\"skill_chunk_bytes\" action=\"blocked\"");
        try expectNotContains(result.model_output, "use the workflow skill");
        try expectNotContains(result.model_output, "assets/data.txt");
        try std.testing.expect(result.system_notice == null);
        try std.testing.expectEqual(@as(usize, 1), result.context_notices.len);
        try expectContains(result.context_notices[0], "skill_chunk_bytes");
        try std.testing.expectEqual(@as(usize, 1), result.skill_discovery_notices.len);
        try expectContains(result.skill_discovery_notices[0].canonical_text, "skill discovery warning:");
        try std.testing.expectEqual(@as(usize, 1), result.skill_discovery_notices[0].diagnostics.len);
        try std.testing.expectEqual(skill_contract.InvalidMetadataCause.missing_name, result.skill_discovery_notices[0].diagnostics[0].cause.invalid_metadata);
    }
}

test "skill tool loads the exact advertised duplicate location and rejects untrusted locations" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io_mod.getIo(), "home/workspace/.agents/skills/workflow/assets");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/.reirin/skills/workflow/assets");
    try tmp.dir.createDirPath(io_mod.getIo(), "home/outside/workflow/assets");
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/workspace/.agents/skills/workflow/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "---\nname: workflow\ndescription: workspace workflow\n---\n\nWORKSPACE BODY A\n");
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/workspace/.agents/skills/workflow/assets/a-only.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "WORKSPACE COMPANION A\n");
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/.reirin/skills/workflow/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "---\nname: workflow\ndescription: managed workflow\n---\n\nMANAGED BODY B\n");
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/.reirin/skills/workflow/assets/b-only.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "MANAGED COMPANION B\n");
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/outside/workflow/SKILL.md", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "---\nname: workflow\ndescription: outside workflow\n---\n\nOUTSIDE BODY SENTINEL\n");
    }
    {
        var file = try tmp.dir.createFile(io_mod.getIo(), "home/outside/workflow/assets/outside-only.txt", .{});
        defer file.close(io_mod.getIo());
        try file.writeStreamingAll(io_mod.getIo(), "OUTSIDE COMPANION SENTINEL\n");
    }

    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/workspace");
    defer alloc.free(workspace_root);
    const skills_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.reirin/skills");
    defer alloc.free(skills_dir);
    const managed_skill = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/.reirin/skills/workflow");
    defer alloc.free(managed_skill);
    const outside_skill = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home/outside/workflow");
    defer alloc.free(outside_skill);
    try test_env.setTestHome(null);
    defer test_env.setTestHome(null) catch {};

    var rt = TestRuntime{ .workspace_root = workspace_root, .skills_dir = skills_dir, .session_allocator = alloc };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const exact_managed_args = try std.json.Stringify.valueAlloc(arena, .{ .location = managed_skill }, .{});
    const exact = try executeToolCall(rt.context(), arena, .{ .id = "exact", .name = "skill", .arguments_json = exact_managed_args });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, exact.status);
    try expectContains(exact.model_output, "MANAGED BODY B");
    try expectNotContains(exact.model_output, "b-only.txt");
    try expectNotContains(exact.model_output, "WORKSPACE BODY A");
    try expectNotContains(exact.model_output, "a-only.txt");

    const duplicate = try executeToolCall(rt.context(), arena, .{ .id = "duplicate", .name = "skill", .arguments_json = exact_managed_args });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, duplicate.status);
    try expectContains(duplicate.model_output, "MANAGED BODY B");
    try expectNotContains(duplicate.model_output, "already loaded");

    const outside_args = try std.json.Stringify.valueAlloc(arena, .{ .location = outside_skill }, .{});
    const outside = try executeToolCall(rt.context(), arena, .{ .id = "outside", .name = "skill", .arguments_json = outside_args });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, outside.status);
    try expectNotContains(outside.model_output, "OUTSIDE BODY SENTINEL");
    try expectNotContains(outside.model_output, "outside-only.txt");
}

test "supplied session grant authorizes skill in a fresh session" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();

    var rt = TestRuntime{};
    defer rt.deinit(alloc);

    const grants = [_]PermissionGrant{
        .{ .tool_name = @constCast("skill"), .target_path = @constCast("workflow") },
    };
    const prepared: skill_contract.PreparedSkill = .{ .skill = .{
        .name = "workflow",
        .description = "",
        .path = "/skills/workflow",
        .source = .global_reirin,
    } };
    const decision = (try tool_admission.requestPermissionOutcome(rt.context().admissionInput(), arena_state.allocator(), .{
        .id = "1",
        .name = "skill",
        .arguments_json = "{\"location\":\"/skills/workflow\"}",
        .resolved_skill = &prepared,
    }, .ask, &grants)).decision;

    try std.testing.expectEqual(ToolPermissionDecision.once, decision);
}

const vision_test_registry_tools = [_]tool_dispatch.Tool{test_builtin_tools.look};

const LookGatewayResponse = struct {
    status: std.http.Status = .ok,
    content: ?[]const u8 = null,
    usage: types.Usage = .{},
    generation_id: ?[]const u8 = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
};

const vision_test_definition: test_configured_provider.Definition = .{
    .id = "local",
    .protocol = .@"openai-responses",
    .base_url = "http://127.0.0.1:1/v1",
    .auth = .none,
};

/// look requests serialize through the configured Responses codec, which
/// carries verified images and structured response formats.
fn visionTestCodec() agent_stream_provider.Provider {
    return test_responses_adapter.bundle(&vision_test_definition).agent_stream.?;
}

const LookGatewayFixture = struct {
    alloc: Allocator,
    responses: []const LookGatewayResponse,
    allocation_probe: ?*std.testing.FailingAllocator = null,
    allocation_index_at_stream: ?usize = null,
    payloads: std.ArrayList([]u8) = .empty,
    call_count: usize = 0,
    cancel_after_call: ?usize = null,
    last_api_key: []const u8 = "",
    last_model: []const u8 = "",
    last_retry_count: usize = 0,

    fn deinit(self: *LookGatewayFixture) void {
        for (self.payloads.items) |payload| mem_utils.free(self.alloc, payload);
        self.payloads.deinit(self.alloc);
    }

    fn provider(self: *LookGatewayFixture) agent_stream_provider.Provider {
        var result = visionTestCodec();
        result.context = self;
        result.stream_fn = stream;
        return result;
    }

    fn stream(
        context: ?*anyopaque,
        _: Allocator,
        request: agent_stream_provider.ModelRequest,
    ) anyerror!agent_stream_provider.Result {
        const self: *LookGatewayFixture = @ptrCast(@alignCast(context.?));
        if (self.allocation_probe) |probe| {
            self.allocation_index_at_stream = probe.alloc_index;
        }
        const response_index = self.call_count;
        self.call_count += 1;
        const payload = (try visionTestCodec().buildRequest(self.alloc, request.data())).?;
        defer mem_utils.free(self.alloc, payload);
        try self.payloads.append(self.alloc, try mem_utils.dupe(self.alloc, payload));
        self.last_api_key = request.credential.secret() orelse "";
        self.last_model = request.model;
        self.last_retry_count = request.retry_count;
        if (self.cancel_after_call == self.call_count) request.cancel_flag.store(true, .seq_cst);
        if (response_index >= self.responses.len) return error.UnexpectedLookGatewayCall;
        const response = self.responses[response_index];
        try request.admission.admit();
        request.delivery.markPossiblySent();
        if (response.status != .ok) return .{ .failed = .{ .kind = .provider_error } };
        const credential_source = request.credential.credentialSource() orelse
            return error.MissingCredentialSource;
        return .{ .completed = .{
            .completion = .{
                .content = response.content,
                .generation_id = response.generation_id,
                .finish_reason = .stop,
                .usage = response.usage,
            },
            .usage = .{ .deferred = .{
                .provider = model_provider.ProviderId.named("local"),
                .generation_id = response.generation_id orelse "gen_test",
                .scope = "https://provider.example",
                .credential_source = credential_source,
                .credential_identity = credential_authority.derive(credential_source),
            } },
        } };
    }
};

fn makeVisionCatalog(
    alloc: Allocator,
    dir: std.Io.Dir,
    count: usize,
) ![]types.ImageAttachment {
    const catalog = try alloc.alloc(types.ImageAttachment, count);
    errdefer mem_utils.free(alloc, catalog);
    var initialized: usize = 0;
    errdefer for (catalog[0..initialized]) |image| types.freeImageAttachment(alloc, image);
    const root = try io_mod.dirRealpathAlloc(alloc, dir, ".");
    defer mem_utils.free(alloc, root);
    const snapshot_dir = try std.fs.path.join(alloc, &.{ root, "snapshots" });
    defer mem_utils.free(alloc, snapshot_dir);
    for (catalog, 0..) |*image, index| {
        const name = try std.fmt.allocPrint(alloc, "vision-{d}.png", .{index + 1});
        defer mem_utils.free(alloc, name);
        try dir.writeFile(io_mod.getIo(), .{ .sub_path = name, .data = "\x89PNG\r\n\x1a\nimage bytes" });
        const path = try io_mod.dirRealpathAlloc(alloc, dir, name);
        var path_owned = true;
        errdefer if (path_owned) mem_utils.free(alloc, path);
        const media_type = try mem_utils.dupe(alloc, "image/png");
        var media_type_owned = true;
        errdefer if (media_type_owned) mem_utils.free(alloc, media_type);
        image.* = .{ .id = index + 1, .path = path, .media_type = media_type };
        path_owned = false;
        media_type_owned = false;
        var image_initialized = false;
        errdefer if (!image_initialized) types.freeImageAttachment(alloc, image.*);
        try image_attachments.captureImageSnapshot(alloc, image, snapshot_dir);
        initialized += 1;
        image_initialized = true;
    }
    return catalog;
}

fn visionArgs(alloc: Allocator, image_ids: []const usize, focus: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"image_ids\":");
    try std.json.Stringify.value(image_ids, .{}, &out.writer);
    try out.writer.writeAll(",\"focus\":");
    try std.json.Stringify.value(focus, .{}, &out.writer);
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn visionProviderSuccess(alloc: Allocator, image_ids: []const usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"images\":[");
    for (image_ids, 0..) |image_id, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print(
            "{{\"image_id\":{d},\"status\":\"ok\",\"summary\":\"evidence {d}\",\"visible_text\":[],\"details\":[]}}",
            .{ image_id, image_id },
        );
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

fn visionProviderSuccessReversed(alloc: Allocator, image_ids: []const usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"images\":[");
    var index = image_ids.len;
    while (index > 0) {
        index -= 1;
        if (index + 1 < image_ids.len) try out.writer.writeByte(',');
        const image_id = image_ids[index];
        try out.writer.print(
            "{{\"image_id\":{d},\"status\":\"ok\",\"summary\":\"evidence {d}\",\"visible_text\":[],\"details\":[]}}",
            .{ image_id, image_id },
        );
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

fn executeVisionForTest(
    rt: *TestRuntime,
    alloc: Allocator,
    args_json: []const u8,
    catalog: []const types.ImageAttachment,
) !ToolExecutionResult {
    return executeToolCallAuthorized(rt.context(), .{
        .call_allocator = alloc,
        .result_allocator = alloc,
        .call = .{ .id = "vision-call", .name = "look", .arguments_json = args_json },
        .authority = .ordinary,
        .authorized_image_catalog = catalog,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = rt.max_tool_result_bytes,
    });
}

fn executeLookPathForTest(
    rt: *TestRuntime,
    alloc: Allocator,
    args_json: []const u8,
    canonical_paths: []const []const u8,
) !ToolExecutionResult {
    const targets = try alloc.alloc(
        command_admission.LookPathExecutionTarget,
        canonical_paths.len,
    );
    var initialized: usize = 0;
    defer {
        for (targets[0..initialized]) |target| {
            mem_utils.free(alloc, @constCast(target.canonical_path));
        }
        mem_utils.free(alloc, targets);
    }
    for (canonical_paths, targets) |path, *target| {
        var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{
            .allow_directory = false,
            .follow_symlinks = false,
        });
        defer file.close(io_mod.getIo());
        const stat = try file.stat(io_mod.getIo());
        target.* = .{
            .canonical_path = try mem_utils.dupe(alloc, path),
            .identity = pathing.fileIdentity(
                try pathing.descriptorDevice(file.handle),
                stat,
            ),
        };
        initialized += 1;
    }
    return executeLookPathTargetsForTest(rt, alloc, args_json, targets);
}

fn executeLookPathTargetsForTest(
    rt: *TestRuntime,
    alloc: Allocator,
    args_json: []const u8,
    targets: []const command_admission.LookPathExecutionTarget,
) !ToolExecutionResult {
    return executeToolCallAuthorized(rt.context(), .{
        .call_allocator = alloc,
        .result_allocator = alloc,
        .call = .{ .id = "vision-call", .name = "look", .arguments_json = args_json },
        .authority = .{ .look_paths = .{ .targets = targets } },
        .authorized_image_catalog = &.{},
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = rt.max_tool_result_bytes,
    });
}

test "Codex look calls fail before provider access" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 1);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const provider_json = try visionProviderSuccess(alloc, &.{1});
    defer alloc.free(provider_json);
    const responses = [_]LookGatewayResponse{.{ .content = provider_json }};
    var fixture = LookGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .provider = model_provider.ProviderId.named("remote"),
        .provider_capabilities = .{},
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = alloc,
    };
    defer rt.deinit(alloc);
    const args = try visionArgs(alloc, &.{1}, "Read the image");
    defer alloc.free(args);

    const result = try executeVisionForTest(&rt, alloc, args, catalog);
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expectEqualStrings("Unsupported tool: look", result.model_output);
    try std.testing.expectEqual(@as(usize, 0), fixture.call_count);
}

fn visionRequestAllocationCount(args_json: []const u8) !usize {
    var probe = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .resize_fail_index = 0 },
    );
    const alloc = probe.allocator();
    const request = try tool_contracts.look.parse_look_request(alloc, args_json);
    request.deinit(alloc);
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);
    return probe.alloc_index;
}

fn visionProviderParseAllocationCount(provider_json: []const u8) !usize {
    var probe = std.testing.FailingAllocator.init(
        std.testing.allocator,
        .{ .resize_fail_index = 0 },
    );
    const alloc = probe.allocator();
    const parsed = try tool_contracts.look.parse_look_provider_result(
        alloc,
        provider_json,
        provider_json.len,
    );
    parsed.deinit(alloc);
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);
    return probe.alloc_index;
}

fn visionAllocationIndexAtGateway(
    catalog: []const types.ImageAttachment,
    args_json: []const u8,
    provider_json: []const u8,
) !usize {
    const base = std.testing.allocator;
    var probe = std.testing.FailingAllocator.init(
        base,
        .{ .resize_fail_index = 0 },
    );
    const responses = [_]LookGatewayResponse{.{ .content = provider_json }};
    var fixture = LookGatewayFixture{
        .alloc = base,
        .responses = &responses,
        .allocation_probe = &probe,
    };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = base,
        .context_limits = .{ .image_adapter_output_bytes = .{
            .value = .{ .bytes = 64 * 1024 },
            .source = .command_line,
        } },
    };
    defer rt.deinit(base);
    const alloc = probe.allocator();

    const result = try executeVisionForTest(&rt, alloc, args_json, catalog);
    mem_utils.free(alloc, @constCast(result.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);
    return fixture.allocation_index_at_stream orelse error.TestExpectedEqual;
}

const OneShotFailingAllocator = struct {
    failing: std.testing.FailingAllocator,

    fn init(alloc: Allocator, fail_index: usize) OneShotFailingAllocator {
        return .{ .failing = .init(alloc, .{
            .fail_index = fail_index,
            .resize_fail_index = 0,
        }) };
    }

    fn allocator(self: *OneShotFailingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn allocate(
        raw: *anyopaque,
        len: usize,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) ?[*]u8 {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(raw));
        const result = self.failing.allocator().rawAlloc(
            len,
            alignment,
            return_address,
        );
        if (result == null and self.failing.has_induced_failure) {
            self.failing.fail_index = std.math.maxInt(usize);
        }
        return result;
    }

    fn resize(
        raw: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) bool {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(raw));
        return self.failing.allocator().rawResize(
            memory,
            alignment,
            new_len,
            return_address,
        );
    }

    fn remap(
        raw: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        return_address: usize,
    ) ?[*]u8 {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(raw));
        return self.failing.allocator().rawRemap(
            memory,
            alignment,
            new_len,
            return_address,
        );
    }

    fn free(
        raw: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        return_address: usize,
    ) void {
        const self: *OneShotFailingAllocator = @ptrCast(@alignCast(raw));
        self.failing.allocator().rawFree(memory, alignment, return_address);
    }
};

fn expectVisionOutOfMemoryAt(
    fail_index: usize,
    expected_gateway_calls: usize,
    catalog: []const types.ImageAttachment,
    args_json: []const u8,
    provider_json: []const u8,
) !void {
    const base = std.testing.allocator;
    var failing = OneShotFailingAllocator.init(base, fail_index);
    const responses = [_]LookGatewayResponse{.{ .content = provider_json }};
    var fixture = LookGatewayFixture{ .alloc = base, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = base,
        .context_limits = .{ .image_adapter_output_bytes = .{
            .value = .{ .bytes = 64 * 1024 },
            .source = .command_line,
        } },
    };
    defer rt.deinit(base);
    const alloc = failing.allocator();

    if (executeVisionForTest(&rt, alloc, args_json, catalog)) |result| {
        mem_utils.free(alloc, @constCast(result.model_output));
        if (result.interactive_notice != null or result.system_notice != null) {
            return error.OutOfMemoryProducedVisionNotice;
        }
        return error.OutOfMemoryReturnedLookResult;
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
    }
    try std.testing.expect(failing.failing.has_induced_failure);
    try std.testing.expectEqual(expected_gateway_calls, fixture.call_count);
    try std.testing.expectEqual(
        failing.failing.allocated_bytes,
        failing.failing.freed_bytes,
    );
}

test "look runtime propagates allocation failures at every stage and releases the parsed owner" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 1);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const args_json = "{\"image_ids\":[1],\"focus\":\"inspect\"}";

    const empty_provider_json = "{\"images\":[]}";
    try expectVisionOutOfMemoryAt(0, 0, catalog, args_json, empty_provider_json);
    try expectVisionOutOfMemoryAt(
        try visionRequestAllocationCount(args_json),
        0,
        catalog,
        args_json,
        empty_provider_json,
    );

    const provider_json = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"read\",\"visible_text\":[],\"details\":[]}]}";
    const stream_alloc_index = try visionAllocationIndexAtGateway(catalog, args_json, provider_json);
    const transfer_capacity_fail_index = stream_alloc_index +
        1 +
        try visionProviderParseAllocationCount(provider_json);
    for ([_]usize{ stream_alloc_index, stream_alloc_index + 1, transfer_capacity_fail_index }) |fail_index| {
        try expectVisionOutOfMemoryAt(fail_index, 1, catalog, args_json, provider_json);
    }
}

test "look authorized catalog retains historical access outside budgeted model history" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const source_images = try makeVisionCatalog(alloc, tmp.dir, 1);
    defer types.freeImageAttachmentSlice(alloc, source_images);
    source_images[0].id = 41;
    const history = [_]types.HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("historical turn"), .images = source_images },
            .assistant = @constCast("historical answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("newer turn without images") },
            .assistant = @constCast("newer answer"),
        } },
    };
    const catalog = try session_runtime.collect_image_catalog(alloc, &history, &.{});
    defer types.freeImageAttachmentSlice(alloc, catalog);
    var budget_arena_state = std.heap.ArenaAllocator.init(alloc);
    defer budget_arena_state.deinit();
    var budgeted_messages: std.ArrayList(ChatMessage) = .empty;
    try session_runtime.appendHistoryChatMessages(
        budget_arena_state.allocator(),
        &budgeted_messages,
        history[1..],
    );
    for (budgeted_messages.items) |message| {
        try std.testing.expectEqual(@as(usize, 0), message.images.len);
    }

    const provider_json = try visionProviderSuccess(alloc, &.{41});
    defer alloc.free(provider_json);
    const responses = [_]LookGatewayResponse{.{ .content = provider_json }};
    var fixture = LookGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = alloc,
    };
    defer rt.deinit(alloc);

    const result = try executeVisionForTest(
        &rt,
        alloc,
        "{\"image_ids\":[41],\"focus\":\"inspect historical evidence\"}",
        catalog,
    );
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try expectContains(result.model_output, "\"image_id\":41");
    try std.testing.expectEqual(@as(usize, 1), fixture.call_count);
}

test "look runtime resolves historical authorized images and batches twenty as eight eight four" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 20);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const requested = [_]usize{ 20, 1, 19, 2, 18, 3, 17, 4, 16, 5, 15, 6, 14, 7, 13, 8, 12, 9, 11, 10 };
    const first = try visionProviderSuccessReversed(alloc, requested[0..8]);
    defer alloc.free(first);
    const second = try visionProviderSuccessReversed(alloc, requested[8..16]);
    defer alloc.free(second);
    const third = try visionProviderSuccessReversed(alloc, requested[16..20]);
    defer alloc.free(third);
    const responses = [_]LookGatewayResponse{
        .{ .content = first, .usage = .{ .input_tokens = 2, .output_tokens = 3 } },
        .{
            .content = second,
            .usage = .{ .input_tokens = 5, .output_tokens = 7 },
            .generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAW",
        },
        .{
            .content = third,
            .usage = .{ .input_tokens = 11, .output_tokens = 13 },
            .generation_id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAX",
        },
    };
    var fixture = LookGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .api_key = "gateway-key",
        .gateway_retry_count = 2,
        .gateway_chat_url = "https://gateway.invalid/chat",
        .session_allocator = alloc,
        .context_limits = .{ .image_adapter_output_bytes = .{
            .value = .{ .bytes = 64 * 1024 },
            .source = .command_line,
        } },
    };
    defer rt.deinit(alloc);
    const args = try visionArgs(alloc, &requested, "Read the build state");
    defer alloc.free(args);

    const result = try executeVisionForTest(&rt, alloc, args, catalog);
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqual(@as(usize, 3), fixture.call_count);
    try std.testing.expectEqual(@as(usize, 8), std.mem.count(u8, fixture.payloads.items[0], "\"type\":\"input_image\""));
    try std.testing.expectEqual(@as(usize, 8), std.mem.count(u8, fixture.payloads.items[1], "\"type\":\"input_image\""));
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, fixture.payloads.items[2], "\"type\":\"input_image\""));
    // The look request uses vision_model's route, never the main model or key.
    try std.testing.expectEqualStrings("vision-model", fixture.last_model);
    try std.testing.expectEqualStrings("", fixture.last_api_key);
    try std.testing.expectEqual(@as(usize, 2), fixture.last_retry_count);
    try expectContains(fixture.payloads.items[0], "Read the build state");
    try expectContains(fixture.payloads.items[0], "data:image/png;base64,");
    for (fixture.payloads.items) |payload| {
        for (catalog) |image| try expectNotContains(payload, image.path);
    }
    var previous_offset: usize = 0;
    for (requested) |image_id| {
        const needle = try std.fmt.allocPrint(alloc, "\"image_id\":{d}", .{image_id});
        defer alloc.free(needle);
        const relative = std.mem.findPos(u8, result.model_output, previous_offset, needle) orelse return error.TestExpectedEqual;
        previous_offset = relative + needle.len;
    }
    try std.testing.expectEqual(@as(u64, 18), result.inner_usage.?.input_tokens);
    try std.testing.expectEqual(@as(u64, 23), result.inner_usage.?.output_tokens);
    var usage_snapshot = try rt.session.usage.snapshot(alloc);
    defer usage_snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), usage_snapshot.pending.len);
}

test "look runtime rejects unauthorized ids and path sources without authority before provider access" {
    const alloc = std.testing.allocator;
    var fixture = LookGatewayFixture{ .alloc = alloc, .responses = &.{} };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .workspace_root = "/tmp",
    };
    defer rt.deinit(alloc);

    const result = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[91],\"focus\":\"inspect\"}", &.{});
    defer alloc.free(@constCast(result.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "UnauthorizedImageId");

    try std.testing.expectError(
        error.InvalidLookExecutionAuthority,
        executeVisionForTest(
            &rt,
            alloc,
            "{\"paths\":[\"unapproved.png\"],\"focus\":\"inspect\"}",
            &.{},
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), fixture.call_count);
}

test "look runtime loads approved paths into a transient authorized catalog" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "photo.png",
        .data = "\x89PNG\r\n\x1a\nimage bytes",
    });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "photo.png");
    defer alloc.free(source_path);
    const provider_json = try visionProviderSuccess(alloc, &.{1});
    defer alloc.free(provider_json);
    const responses = [_]LookGatewayResponse{.{ .content = provider_json }};
    var fixture = LookGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .workspace_root = workspace,
        .session_allocator = alloc,
        .context_limits = .{ .image_adapter_output_bytes = .{
            .value = .{ .bytes = 64 * 1024 },
            .source = .command_line,
        } },
    };
    defer rt.deinit(alloc);

    const result = try executeLookPathForTest(
        &rt,
        alloc,
        "{\"paths\":[\"photo.png\"],\"focus\":\"inspect\"}",
        &.{source_path},
    );
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try expectContains(result.model_output, "\"image_id\":1");
    try std.testing.expectEqual(@as(usize, 1), fixture.call_count);
    try expectContains(fixture.payloads.items[0], "\"type\":\"input_image\"");
    try expectNotContains(fixture.payloads.items[0], source_path);
}

test "look runtime returns bounded failures for unavailable approved paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "removed.png",
        .data = "\x89PNG\r\n\x1a\nimage bytes",
    });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const removed_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "removed.png");
    defer alloc.free(removed_path);
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), removed_path, .{
        .follow_symlinks = false,
    });
    const stat = try file.stat(io_mod.getIo());
    const target: command_admission.LookPathExecutionTarget = .{
        .canonical_path = removed_path,
        .identity = pathing.fileIdentity(
            try pathing.descriptorDevice(file.handle),
            stat,
        ),
    };
    file.close(io_mod.getIo());
    try tmp.dir.deleteFile(io_mod.getIo(), "removed.png");

    var fixture = LookGatewayFixture{ .alloc = alloc, .responses = &.{} };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .workspace_root = workspace,
    };
    defer rt.deinit(alloc);

    const result = try executeLookPathTargetsForTest(
        &rt,
        alloc,
        "{\"paths\":[\"removed.png\"],\"focus\":\"inspect\"}",
        &.{target},
    );
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "FileNotFound");
    try std.testing.expectEqual(@as(usize, 0), fixture.call_count);
}

test "look runtime propagates cancellation while preparing approved paths" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "photo.png",
        .data = "\x89PNG\r\n\x1a\nimage bytes",
    });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "photo.png");
    defer alloc.free(source_path);
    var fixture = LookGatewayFixture{ .alloc = alloc, .responses = &.{} };
    defer fixture.deinit();
    var cancel_flag = std.atomic.Value(bool).init(true);
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .workspace_root = workspace,
        .cancel_flag = &cancel_flag,
    };
    defer rt.deinit(alloc);

    try std.testing.expectError(
        error.Cancelled,
        executeLookPathForTest(
            &rt,
            alloc,
            "{\"paths\":[\"photo.png\"],\"focus\":\"inspect\"}",
            &.{source_path},
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), fixture.call_count);
}

test "look runtime preserves partial success and exact total outage notices" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 2);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const partial_json =
        "{\"images\":[" ++
        "{\"image_id\":1,\"status\":\"ok\",\"summary\":\"read\",\"visible_text\":[],\"details\":[]}]}";
    // The malformed response is scripted twice because a structurally invalid
    // successful response is retried once. The outage before it is not retried.
    const responses = [_]LookGatewayResponse{
        .{ .content = partial_json },
        .{ .status = .service_unavailable },
        .{ .content = "not-json" },
        .{ .content = "not-json" },
    };
    var fixture = LookGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = alloc,
    };
    defer rt.deinit(alloc);

    const partial = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[1,2],\"focus\":\"inspect\"}", catalog);
    defer alloc.free(@constCast(partial.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, partial.status);
    try std.testing.expect(partial.interactive_notice == null);
    try expectContains(partial.model_output, "\"status\":\"ok\"");
    try expectContains(partial.model_output, "\"code\":\"missing_provider_record\"");
    try expectContains(partial.model_output, "\"retryable\":true");
    try std.testing.expect(partial.status_detail == null);
    try std.testing.expectEqual(@as(usize, 1), fixture.call_count);

    const outage = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[1],\"focus\":\"inspect\"}", catalog);
    defer alloc.free(@constCast(outage.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, outage.status);
    const outage_tip = try outage.interactive_notice.?.body.render(alloc, .en);
    defer alloc.free(outage_tip);
    try std.testing.expectEqualStrings(look_executor.outage_tip, outage_tip);
    try std.testing.expectEqualStrings(look_executor.outage_system_notice, outage.system_notice.?);
    try expectContains(outage.model_output, "\"code\":\"look_unavailable\"");
    try std.testing.expectEqualStrings("look is unavailable right now", outage.status_detail.?);
    try expectContains(outage.system_notice.?, "None of the requested images were read");
    try expectContains(outage.system_notice.?, "retry look");
    try expectContains(outage.system_notice.?, "change strategy");
    try expectContains(outage.system_notice.?, "without making visual claims");
    try std.testing.expectEqual(@as(usize, 2), fixture.call_count);

    const malformed = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[2],\"focus\":\"inspect\"}", catalog);
    defer alloc.free(@constCast(malformed.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, malformed.status);
    try expectContains(malformed.model_output, "\"code\":\"provider_response_invalid\"");
    try expectContains(malformed.model_output, "\"retryable\":true");
    try std.testing.expectEqualStrings("provider response stayed invalid after one retry", malformed.status_detail.?);
    try std.testing.expect(malformed.interactive_notice == null);
    try std.testing.expect(malformed.system_notice == null);
    try std.testing.expectEqual(@as(usize, 4), fixture.call_count);
}

test "look runtime classifies an empty successful provider result as invalid" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 1);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const responses = [_]LookGatewayResponse{
        .{ .content = "{\"images\":[]}" },
        .{ .content = "{\"images\":[]}" },
    };
    var fixture = LookGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = alloc,
    };
    defer rt.deinit(alloc);

    const result = try executeVisionForTest(
        &rt,
        alloc,
        "{\"image_ids\":[1],\"focus\":\"inspect\"}",
        catalog,
    );
    defer alloc.free(@constCast(result.model_output));

    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    try expectContains(result.model_output, "\"code\":\"provider_response_invalid\"");
    try std.testing.expectEqualStrings("provider response stayed invalid after one retry", result.status_detail.?);
    try std.testing.expect(
        std.mem.find(u8, result.model_output, "\"image_id\":1") != null,
    );
    try std.testing.expect(result.interactive_notice == null);
    try std.testing.expect(result.system_notice == null);
    // An empty successful response is structurally invalid, so it earns the single retry.
    try std.testing.expectEqual(@as(usize, 2), fixture.call_count);
}

test "look runtime honors configured provider bounds without a hidden twenty KiB ceiling" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const catalog = try makeVisionCatalog(alloc, tmp.dir, 1);
    defer types.freeImageAttachmentSlice(alloc, catalog);
    const evidence = "x" ** 3500;
    var large_out: std.Io.Writer.Allocating = .init(alloc);
    defer large_out.deinit();
    try large_out.writer.writeAll("{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"large\",\"visible_text\":[");
    for (0..7) |index| {
        if (index > 0) try large_out.writer.writeByte(',');
        try std.json.Stringify.value(evidence, .{}, &large_out.writer);
    }
    try large_out.writer.writeAll("],\"details\":[]}]}");
    const large_json = try large_out.toOwnedSlice();
    defer alloc.free(large_json);
    try std.testing.expect(large_json.len > 20 * 1024);
    const responses = [_]LookGatewayResponse{
        .{ .content = large_json },
        .{ .content = large_json },
        .{ .content = large_json },
    };
    var fixture = LookGatewayFixture{ .alloc = alloc, .responses = &responses };
    defer fixture.deinit();
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .session_allocator = alloc,
        .context_limits = .{ .image_adapter_output_bytes = .{
            .value = .{ .bytes = large_json.len },
            .source = .command_line,
        } },
    };
    defer rt.deinit(alloc);

    const accepted = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[1],\"focus\":\"inspect\"}", catalog);
    defer alloc.free(@constCast(accepted.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, accepted.status);
    try std.testing.expectEqual(@as(usize, 1), fixture.call_count);
    rt.context_limits.image_adapter_output_bytes.value = .{ .bytes = large_json.len - 1 };
    const rejected = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[1],\"focus\":\"inspect\"}", catalog);
    defer alloc.free(@constCast(rejected.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, rejected.status);
    try expectContains(rejected.model_output, "\"code\":\"output_limit_exceeded\"");
    try expectContains(rejected.model_output, "Call look again with a narrower focus or fewer images.");
    try std.testing.expectEqualStrings("response exceeded the configured output budget", rejected.status_detail.?);
    try std.testing.expectEqual(@as(usize, 2), fixture.call_count);
    rt.context_limits.image_adapter_output_bytes.value = .off;
    const unbounded = try executeVisionForTest(&rt, alloc, "{\"image_ids\":[1],\"focus\":\"inspect\"}", catalog);
    defer alloc.free(@constCast(unbounded.model_output));
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, unbounded.status);
    try std.testing.expectEqual(@as(usize, 3), fixture.call_count);
}

test "look cancellation stops later batches and does not surface the outage tip" {
    const alloc = std.testing.allocator;
    // Cancellation needs the real eight-plus-one batch boundary, not nine
    // durable snapshot publications. Capture genuine authorized bytes in memory.
    var catalog: [9]types.ImageAttachment = undefined;
    var initialized: usize = 0;
    defer for (catalog[0..initialized]) |image| types.freeImageAttachment(alloc, image);
    for (&catalog, 0..) |*image, index| {
        image.* = try image_attachments.captureInlineImageBytesInMemory(
            alloc,
            index + 1,
            "image/png",
            "\x89PNG\r\n\x1a\nimage bytes",
        );
        initialized += 1;
    }
    const first = try visionProviderSuccess(alloc, &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    defer alloc.free(first);
    const responses = [_]LookGatewayResponse{.{ .content = first }};
    var fixture = LookGatewayFixture{
        .alloc = alloc,
        .responses = &responses,
        .cancel_after_call = 1,
    };
    defer fixture.deinit();
    var cancel_flag = std.atomic.Value(bool).init(false);
    var rt = TestRuntime{
        .agent_stream_provider = fixture.provider(),
        .tool_registry = .{ .tools = vision_test_registry_tools[0..] },
        .cancel_flag = &cancel_flag,
        .session_allocator = alloc,
        .context_limits = .{ .image_adapter_output_bytes = .{
            .value = .{ .bytes = 64 * 1024 },
            .source = .command_line,
        } },
    };
    defer rt.deinit(alloc);

    try std.testing.expectError(
        error.Cancelled,
        executeVisionForTest(
            &rt,
            alloc,
            "{\"image_ids\":[1,2,3,4,5,6,7,8,9],\"focus\":\"inspect\"}",
            &catalog,
        ),
    );
    try std.testing.expectEqual(@as(usize, 1), fixture.call_count);
}

fn readActionPolicyForTest(raw: *anyopaque, alloc: Allocator) !ReadActionPolicy {
    const ctx: *const Context = @ptrCast(@alignCast(raw));
    var rules = try types.dupePermissionRuleSet(alloc, ctx.permission_rules);
    errdefer rules.deinit(alloc);
    const grants = try types.dupePermissionGrantSlice(alloc, if (ctx.session_grants.len != 0) ctx.session_grants else ctx.permission_grants);
    errdefer types.freePermissionGrantSlice(alloc, grants);
    return .{ .mode = ctx.permission_mode, .rules = rules, .grants = grants, .state = try ctx.session.snapshotPermissionState(alloc) };
}

test "desktop admission adapter denies unresolved ask and unavailable auto review" {
    const alloc = std.testing.allocator;
    var rt: TestRuntime = .{ .interactive = false };
    defer rt.deinit(alloc);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var ctx = rt.context();
    const action = "{\"action\":\"type\",\"machine\":\"buildbox\",\"text\":\"exact unmasked text\"}";
    const ask = try admitDesktopAction(&ctx, arena.allocator(), action, "buildbox/org.example.Editor", "Document", false);
    try std.testing.expect(ask.denial != null);
    try std.testing.expect(!ask.review_feedback);
    ctx.permission_mode = .auto;
    const automatic = try admitDesktopAction(&ctx, arena.allocator(), action, "buildbox/org.example.Editor", "Document", false);
    try std.testing.expect(automatic.denial != null);
    try std.testing.expect(automatic.review_feedback);
    ctx.permission_mode = .full_access;
    const full_access = try admitDesktopAction(&ctx, arena.allocator(), action, "buildbox/org.example.Editor", "Document", false);
    try std.testing.expect(full_access.denial == null);
    try std.testing.expect(!full_access.review_feedback);
    ctx.lifecycle_scope.kind = .subagent;
    const child = try admitDesktopAction(&ctx, arena.allocator(), action, "buildbox/org.example.Editor", "Document", false);
    try std.testing.expect(child.denial != null);
}

test "desktop admission adapter refreshes ordinary session grants for every action" {
    const alloc = std.testing.allocator;
    const Authority = struct {
        calls: usize = 0,
        granted: bool = false,

        fn resolve(raw: *anyopaque, arena: Allocator) !ReadActionPolicy {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            const grants = try arena.alloc(PermissionGrant, if (self.granted) 1 else 0);
            if (self.granted) grants[0] = .{
                .tool_name = try arena.dupe(u8, "desktop(input)"),
                .target_path = try arena.dupe(u8, "buildbox/org.example.Editor"),
            };
            return .{ .mode = .ask, .rules = .{}, .grants = grants, .state = .{} };
        }
    };
    var rt: TestRuntime = .{ .interactive = false };
    defer rt.deinit(alloc);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var authority: Authority = .{};
    var ctx = rt.context();
    ctx.read_action_authority = .{ .context = &authority, .resolve_fn = Authority.resolve };
    const action = "{\"action\":\"key\",\"machine\":\"buildbox\",\"chord\":\"ctrl+s\"}";
    try std.testing.expect((try admitDesktopAction(&ctx, arena.allocator(), action, "buildbox/org.example.Editor", "Document", false)).denial != null);
    authority.granted = true;
    try std.testing.expect((try admitDesktopAction(&ctx, arena.allocator(), action, "buildbox/org.example.Editor", "Renamed document", false)).denial == null);
    try std.testing.expect((try admitDesktopAction(&ctx, arena.allocator(), action, "buildbox/org.example.Other", "Document", false)).denial != null);
    try std.testing.expect((try admitDesktopAction(&ctx, arena.allocator(), action, "laptop/org.example.Editor", "Document", false)).denial != null);
    try std.testing.expectEqual(@as(usize, 5), authority.calls);
}

test "desktop admission bridge Always preserves the exact machine app grant" {
    const Authority = struct {
        engine: permissions.PermissionEngine = .{},
        grant_calls: usize = 0,

        fn resolve(raw: *anyopaque, arena: Allocator) !ReadActionPolicy {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const grants = try arena.alloc(PermissionGrant, self.engine.grants.items.len);
            for (self.engine.grants.items, grants) |source, *grant| grant.* = .{
                .tool_name = try arena.dupe(u8, source.tool_name),
                .target_path = try arena.dupe(u8, source.target_path),
            };
            return .{ .mode = .ask, .rules = .{}, .grants = grants, .state = .{} };
        }

        fn retain(raw: *anyopaque, tool_name: []const u8, target: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.grant_calls += 1;
            try self.engine.allow(std.testing.allocator, tool_name, target);
        }
    };
    const Prompt = struct {
        calls: usize = 0,

        fn request(raw: *anyopaque, alloc: Allocator, request_value: permission_request.PermissionRequest, call: ToolCall, _: ?*const diff_mod.FileReview, grant_offer: ?[]const PermissionGrant) !permission_request.OwnedPermissionResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            try std.testing.expectEqualStrings("desktop(input)", call.name);
            try std.testing.expectEqualStrings("buildbox/org.example.Editor", request_value.desktop.?.grant_target);
            try std.testing.expectEqual(@as(usize, 1), grant_offer.?.len);
            try std.testing.expectEqualStrings("desktop(input)", grant_offer.?[0].tool_name);
            try std.testing.expectEqualStrings("buildbox/org.example.Editor", grant_offer.?[0].target_path);
            return permission_request.OwnedPermissionResponse.init(alloc, .always, null);
        }
    };
    const alloc = std.testing.allocator;
    var rt: TestRuntime = .{ .interactive = false };
    defer rt.deinit(alloc);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var authority: Authority = .{};
    defer authority.engine.deinit(alloc);
    var prompt: Prompt = .{};
    var computer = computer_runtime_mod.Runtime.init(alloc, .{});
    defer computer.deinit();
    var ctx = rt.context();
    ctx.computer_runtime = &computer;
    ctx.read_action_authority = .{ .context = &authority, .resolve_fn = Authority.resolve, .grant_fn = Authority.retain };
    ctx.permission_prompter = .{ .context = &prompt, .request_fn = Prompt.request };
    const bridge = typedDispatchContext(&ctx, a).computer_admission.?;
    const focus = "{\"action\":\"focus\",\"machine\":\"buildbox\",\"window\":41}";
    try std.testing.expect((try bridge.check_fn(bridge.context, a, focus, "buildbox/org.example.Editor", "Document", false)).denial == null);
    try std.testing.expectEqual(@as(usize, 1), authority.grant_calls);
    try std.testing.expectEqualStrings("buildbox/org.example.Editor", authority.engine.grants.items[0].target_path);
    ctx.permission_prompter = null;
    const key = "{\"action\":\"key\",\"machine\":\"buildbox\",\"chord\":\"ctrl+s\"}";
    try std.testing.expect((try bridge.check_fn(bridge.context, a, key, "buildbox/org.example.Editor", "Renamed document", false)).denial == null);
    const other_machine = "{\"action\":\"key\",\"machine\":\"laptop\",\"chord\":\"ctrl+s\"}";
    try std.testing.expect((try bridge.check_fn(bridge.context, a, other_machine, "laptop/org.example.Editor", "Document", false)).denial != null);
    try std.testing.expect((try bridge.check_fn(bridge.context, a, key, "buildbox/org.example.Other", "Document", false)).denial != null);
    const observe = "{\"action\":\"observe\",\"machine\":\"buildbox\"}";
    try std.testing.expect((try bridge.check_fn(bridge.context, a, observe, "buildbox/org.example.Editor", "Document", true)).denial != null);
    try std.testing.expectEqual(@as(usize, 1), authority.grant_calls);
    try std.testing.expectEqual(@as(usize, 1), prompt.calls);
}

test "native computer availability requires root enablement matching capability and desktop policy" {
    var rt: TestRuntime = .{ .interactive = false };
    defer rt.deinit(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const call: ToolCall = .{ .id = "native", .name = "screenshot", .arguments_json = "{}", .native = .{ .kind = .anthropic_toolset, .raw_json = "{\"toolset_name\":\"computer\",\"name\":\"screenshot\"}" } };
    var ctx = rt.context();
    ctx.model = "configured-native-model";
    ctx.provider_capabilities.protocol = .@"anthropic-messages";
    ctx.computer_override = .anthropic_toolset;
    ctx.tool_registry = .{ .tools = &.{test_builtin_tools.desktop} };
    try std.testing.expect((try checkToolAvailability(ctx, alloc, call)) != null);
    const disabled = try executeToolCall(ctx, alloc, call);
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, disabled.status);
    try std.testing.expectEqual(types.NativeComputerKind.anthropic_toolset, disabled.tool_result_memory.?.native.?.kind);
    try std.testing.expectEqual(@as(usize, 0), disabled.tool_result_memory.?.tool_images.len);
    var computer = computer_runtime_mod.Runtime.init(std.testing.allocator, .{});
    defer computer.deinit();
    ctx.computer_runtime = &computer;
    try std.testing.expect((try validateToolCall(ctx, alloc, call)) == .valid);
    try std.testing.expect((try checkToolAvailability(ctx, alloc, call)) == null);
    try std.testing.expect(typedDispatchContext(&ctx, alloc).native_computer);
    ctx.tool_call_mode = .code;
    try std.testing.expect((try checkToolAvailability(ctx, alloc, call)) != null);
    try std.testing.expect(!typedDispatchContext(&ctx, alloc).native_computer);
    ctx.tool_call_mode = .native;
    ctx.lifecycle_scope.kind = .subagent;
    try std.testing.expect((try checkToolAvailability(ctx, alloc, call)) != null);
    ctx.lifecycle_scope.kind = .ask;
    ctx.provider_capabilities.protocol = .@"openai-chat-completions";
    try std.testing.expect((try checkToolAvailability(ctx, alloc, call)) != null);
    ctx.provider_capabilities.protocol = .@"anthropic-messages";
    var rules = [_]types.PermissionRule{.{ .permission = @constCast("desktop"), .pattern = @constCast("*"), .action = .deny }};
    ctx.permission_rules = .{ .rules = &rules };
    try std.testing.expect((try checkToolAvailability(ctx, alloc, call)) != null);
    ctx.permission_rules = .{};
    var wrong_namespace = call;
    wrong_namespace.native.?.raw_json = "{\"toolset_name\":\"browser\",\"name\":\"screenshot\"}";
    const rejected = try executeToolCall(ctx, alloc, wrong_namespace);
    try std.testing.expectEqualStrings("Unsupported native toolset namespace: expected computer.", rejected.model_output);
}

test "native computer availability uses configured mode and raw metadata override" {
    var rt: TestRuntime = .{ .interactive = false };
    defer rt.deinit(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var computer = computer_runtime_mod.Runtime.init(std.testing.allocator, .{});
    defer computer.deinit();
    var ctx = rt.context();
    ctx.computer_runtime = &computer;
    ctx.tool_registry = .{ .tools = &.{test_builtin_tools.desktop} };
    const cases = [_]struct {
        protocol: ?configured_provider.Protocol,
        model: []const u8 = "configured-native-model",
        mode: computer_native_tools.ComputerNativeTools,
        override: ?model_capabilities.Computer = null,
        kind: types.NativeComputerKind = .anthropic_toolset,
        available: bool,
    }{
        .{ .protocol = .@"anthropic-messages", .mode = .on, .available = false },
        .{ .protocol = .@"anthropic-messages", .model = "claude-sonnet-5", .mode = .on, .available = true },
        .{ .protocol = .@"anthropic-messages", .model = "claude-sonnet-5", .mode = .off, .available = false },
        .{ .protocol = .@"anthropic-messages", .mode = .off, .override = .anthropic_toolset, .available = true },
        .{ .protocol = .@"anthropic-messages", .model = "claude-sonnet-5", .mode = .on, .override = .none, .available = false },
        .{ .protocol = .@"openai-responses", .model = "gpt-5.4", .mode = .on, .kind = .openai_computer, .available = true },
        .{ .protocol = .@"openai-responses", .model = "gpt-5.4", .mode = .off, .kind = .openai_computer, .available = false },
        .{ .protocol = .@"openai-responses", .model = "gpt-5.4", .mode = .on, .override = .anthropic_toolset, .kind = .openai_computer, .available = false },
        .{ .protocol = .@"openai-chat-completions", .model = "gpt-5.4", .mode = .on, .kind = .openai_computer, .available = false },
        .{ .protocol = null, .model = "claude-sonnet-5", .mode = .on, .available = false },
    };
    for (cases) |case| {
        ctx.provider_capabilities.protocol = case.protocol;
        ctx.model = case.model;
        ctx.computer_native_tools = case.mode;
        ctx.computer_override = case.override;
        const call: ToolCall = .{
            .id = "native-mode",
            .name = if (case.kind == .anthropic_toolset) "screenshot" else "computer",
            .arguments_json = "{}",
            .native = .{
                .kind = case.kind,
                .raw_json = if (case.kind == .anthropic_toolset) "{\"toolset_name\":\"computer\",\"name\":\"screenshot\"}" else "{}",
            },
        };
        try std.testing.expectEqual(case.available, (try checkToolAvailability(ctx, alloc, call)) == null);
    }
}

test "native computer execution preserves exact halt before later preflight errors" {
    var rt: TestRuntime = .{ .interactive = false };
    defer rt.deinit(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const first: ToolCall = .{ .id = "failed", .name = "left_click", .arguments_json = "{}", .native = .{ .kind = .anthropic_toolset, .raw_json = "{\"toolset_name\":\"computer\"}" } };
    const later: ToolCall = .{ .id = "later", .name = "type", .arguments_json = "{}", .native = .{ .kind = .anthropic_toolset, .raw_json = "{\"toolset_name\":\"computer\"}" } };
    var ctx = rt.context();
    ctx.current_turn_messages = &.{
        .{ .role = .assistant, .tool_calls = &.{ first, later } },
        .{ .role = .tool, .tool_call_id = first.id, .tool_result_status = .failure, .content = "no_snapshot" },
    };
    const halted = try executeToolCall(ctx, arena.allocator(), later);
    try std.testing.expectEqualStrings(native_halt_text, halted.model_output);
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, halted.status);
    try std.testing.expectEqual(types.NativeComputerKind.anthropic_toolset, halted.tool_result_memory.?.native.?.kind);
    const next: ToolCall = .{ .id = "next-response", .name = "screenshot", .arguments_json = "{}", .native = later.native };
    ctx.current_turn_messages = &.{.{ .role = .assistant, .tool_calls = &.{next} }};
    const fresh = try executeToolCall(ctx, arena.allocator(), next);
    try std.testing.expect(!std.mem.eql(u8, native_halt_text, fresh.model_output));
}

test "native computer pending safety checks require input admission even for screenshot" {
    var rt: TestRuntime = .{ .interactive = false };
    defer rt.deinit(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = rt.context();
    var rules = [_]types.PermissionRule{
        .{ .permission = @constCast("desktop(observe)"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("desktop(input)"), .pattern = @constCast("*"), .action = .deny },
    };
    ctx.permission_rules = .{ .rules = &rules };
    const screenshot = "{\"action\":\"observe\",\"machine\":\"buildbox\",\"tree\":false}";
    const app = "buildbox/org.example.Editor";
    var admission: NativeAdmission = .{ .ctx = &ctx, .safety_checks = "[{\"id\":\"check_1\",\"code\":\"sensitive_domain\",\"message\":\"Confirm access\"}]" };
    try std.testing.expect((try admitDesktopAction(@ptrCast(&ctx), arena.allocator(), screenshot, app, "Document", true)).denial == null);
    const denied = try NativeAdmission.check(&admission, arena.allocator(), screenshot, app, "Document", true);
    try std.testing.expect(denied.denial != null);
    try std.testing.expect(!admission.safety_admitted);
    rules[1].action = .allow;
    const allowed = try NativeAdmission.check(&admission, arena.allocator(), screenshot, app, "Document", true);
    try std.testing.expect(allowed.denial == null);
    try std.testing.expect(admission.safety_admitted);
}

test "finish never requests permission and executes in native and host-only runtimes" {
    const alloc = std.testing.allocator;
    const capture_mod = @import("../agent/runtime/turn_capture.zig");
    var rules = [_]types.PermissionRule{.{
        .permission = @constCast("finish"),
        .pattern = @constCast("*"),
        .action = .deny,
    }};
    for ([_]PermissionMode{ .ask, .auto, .full_access }) |mode| {
        var rt = TestRuntime{
            .tool_registry = test_builtin_tools.registry,
            .permission_mode = mode,
            .permission_rules = .{ .rules = &rules },
            .interactive = false,
        };
        defer rt.deinit(alloc);
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var capture = capture_mod.TurnCapture.init(alloc);
        defer capture.deinit();
        const ctx = rt.context();
        const call: ToolCall = .{
            .id = "finish",
            .name = "finish",
            .arguments_json = "{\"status\":\"done\",\"summary\":\"finished\"}",
        };
        const permission = try tool_admission.requestPermissionOutcome(ctx.admissionInput(), arena, call, mode, &.{});
        try std.testing.expectEqual(ToolPermissionDecision.once, permission.decision);
        try std.testing.expect(permission.execution_authority.? == .ordinary);
        const request: tool_contracts.ToolExecutionRequest = .{
            .turn_capture = &capture,
            .call_allocator = arena,
            .result_allocator = arena,
            .call = call,
            .authority = .ordinary,
            .permission_mode = mode,
            .session_grants = &.{},
            .advertised_dynamic_tool_names = &.{},
            .max_tool_result_bytes = tool_result_limits.default_max_tool_result_bytes,
        };
        const native = try executeToolCallAuthorized(ctx, request);
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, native.status);
        try std.testing.expect(!native.finish_turn);
        try std.testing.expect(capture.hasFinish());
        capture.reset();
        const hosted = try executeHostToolCallAuthorized(ctx, request);
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, hosted.status);
        try std.testing.expect(capture.hasFinish());
    }
}

test "restricted workspace dispatch requires executor exact shell capability and authorization" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Boundary = struct {
        var calls: usize = 0;

        fn execute(result_alloc: Allocator, command: []const u8, cwd: []const u8, timeout_ms: u32) @typeInfo(@typeInfo(@FieldType(js_host_workspace.Executor, "execute_fn")).pointer.child).@"fn".return_type.? {
            if (!std.mem.eql(u8, command, "printf injected-only > marker.txt") or
                !std.mem.eql(u8, cwd, "/workspace") or timeout_ms != 30_000) return error.InvalidWorkspaceInput;
            calls += 1;
            return command_contract.formatCommandResult(result_alloc, .{
                .command = command,
                .cwd = cwd,
                .status = .{ .exit_code = 0 },
                .stdout_display = "injected workspace result",
                .stderr_display = "",
                .stdout_bytes = "injected workspace result".len,
                .stderr_bytes = 0,
                .duration_ms = 0,
            });
        }
    };
    Boundary.calls = 0;
    var rt: TestRuntime = .{
        .workspace_root = "/workspace",
        .tool_registry = @import("../../builtins/browser_workspace_tools.zig").selectToolSet(false, true).registry,
        .permission_mode = .auto,
        .host_sandbox_default = .allow_sandboxed,
        .interactive = false,
    };
    defer rt.deinit(alloc);
    var ctx = rt.context();
    const call: ToolCall = .{
        .id = "workspace-command",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"printf injected-only > marker.txt\"}",
    };
    const permission = try tool_admission.requestPermissionOutcome(ctx.admissionInput(), arena, call, .auto, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.once, permission.decision);
    var request: tool_contracts.ToolExecutionRequest = .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = call,
        .authority = permission.execution_authority.?,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = 64 * 1024,
    };
    // Minimal core/NAPI behavior: the browser-shaped spec grants nothing by itself.
    try std.testing.expectError(error.InvalidToolArguments, executeHostToolCallAuthorized(ctx, request));
    try std.testing.expectEqual(@as(usize, 0), Boundary.calls);

    ctx.workspace_executor = .{ .execute_fn = Boundary.execute };
    request.authority = .ordinary;
    try std.testing.expectError(error.InvalidRunCommandExecutionAuthority, executeHostToolCallAuthorized(ctx, request));
    try std.testing.expectEqual(@as(usize, 0), Boundary.calls);
    request.authority = permission.execution_authority.?;
    const result = try executeHostToolCallAuthorized(ctx, request);
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try expectContains(result.model_output, "injected workspace result");
    try expectContains(result.command_result_json.?, "\"exit_code\":0");
    try std.testing.expectEqual(@as(usize, 1), Boundary.calls);

    var untrusted_shell = ctx.tool_registry.lookup("shell").?.*;
    untrusted_shell.captured_command_host = .native;
    ctx.tool_registry = .{ .tools = &.{untrusted_shell} };
    try std.testing.expectError(error.InvalidToolArguments, executeHostToolCallAuthorized(ctx, request));
    try std.testing.expectEqual(@as(usize, 1), Boundary.calls);

    // An unrelated supplied file tool retains the existing host callback path,
    // even when this context also owns a workspace executor.
    const HostBoundary = struct {
        fn executeHostTool(raw: *anyopaque, result_alloc: Allocator, name: []const u8, _: []const u8, _: usize, _: ?*std.atomic.Value(bool)) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
            const count: *usize = @ptrCast(@alignCast(raw));
            count.* += 1;
            return .{ .success = try result_alloc.dupe(u8, name) };
        }
    };
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, "[{\"name\":\"read_file\",\"description\":\"Embedding file access\",\"inputSchema\":{\"type\":\"object\"}}]", .{});
    var host_tools = try @import("host_tool_runtime.zig").Runtime.initWithProviderRegistry(alloc, parsed.value, .{});
    defer host_tools.deinit();
    var host_calls: usize = 0;
    ctx.tool_registry = .{ .tools = host_tools.tools };
    ctx.host_tool_provider = .{ .context = &host_calls, .call_fn = HostBoundary.executeHostTool };
    request.call = .{ .id = "host-file", .name = "read_file", .arguments_json = "{}" };
    request.authority = .ordinary;
    const host_result = try executeHostToolCallAuthorized(ctx, request);
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, host_result.status);
    try std.testing.expectEqualStrings("read_file", host_result.model_output);
    try std.testing.expectEqual(@as(usize, 1), host_calls);
    try std.testing.expectEqual(@as(usize, 1), Boundary.calls);
}

const AskModelRuntimeFixture = struct {
    expected_model: []const u8,
    expected_credential: types.CredentialLease,
    calls: usize = 0,

    fn provider(self: *@This()) agent_stream_provider.Provider {
        var stream = visionTestCodec();
        stream.context = self;
        stream.stream_fn = streamRequest;
        return stream;
    }

    fn bundle(raw: *anyopaque, _: *const configured_provider.Definition) provider_set.Bundle {
        const self: *@This() = @ptrCast(@alignCast(raw));
        return .{ .agent_stream = self.provider() };
    }

    fn streamRequest(raw: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        try std.testing.expectEqualStrings(self.expected_model, request.model);
        try std.testing.expectEqualStrings(self.expected_credential.secret() orelse "", request.credential.secret() orelse "");
        try std.testing.expectEqual(self.expected_credential.credentialSource(), request.credential.credentialSource());
        try std.testing.expectEqualStrings(self.expected_credential.accountId() orelse "", request.credential.accountId() orelse "");
        try std.testing.expectEqual(types.ToolChoice.none, request.tool_choice);
        try std.testing.expectEqual(@as(usize, 0), request.tools.advertised_names.len);
        try std.testing.expectEqual(@as(usize, 1), request.messages.len);
        try request.admission.admit();
        request.delivery.markPossiblySent();
        return .{ .completed = .{ .completion = .{
            .content = "generated",
            .finish_reason = .stop,
            .usage = .{ .input_tokens = 2, .output_tokens = 3 },
        } } };
    }
};

test "ask_model runtime preserves active defaults and resolves plain or configured model overrides" {
    const alloc = std.testing.allocator;
    for ([_]?[]const u8{ null, "plain-subcall", "vision/routed-subcall" }) |override| {
        var home: test_env.LeaseHome = undefined;
        try home.install(alloc);
        defer home.deinit(alloc);
        const settings = try std.json.Stringify.valueAlloc(alloc, .{
            .providers = .{ .profile = .{ .protocol = "openai-responses", .base_url = "http://127.0.0.1:1/v1", .auth = .{ .type = "none" } } },
            .model = "profile/profile-default",
            .code_llm_model = override,
        }, .{});
        defer alloc.free(settings);
        try test_env.writeTempFile(&home.tmp, ".reirin/settings.json", settings);
        const routed = if (override) |value| std.mem.startsWith(u8, value, "vision/") else false;
        const expected_model = if (routed) "routed-subcall" else override orelse "session-selected";
        const active_credential: types.CredentialLease = .{ .direct = .{
            .secret_bytes = "active-key",
            .source = .configured,
            .account_id = "active-account",
        } };
        var active = AskModelRuntimeFixture{ .expected_model = expected_model, .expected_credential = active_credential };
        var alternate = AskModelRuntimeFixture{ .expected_model = "routed-subcall", .expected_credential = .{ .direct = .{ .source = .configured } } };
        var rt = TestRuntime{
            .tool_registry = .{ .tools = &.{test_builtin_tools.ask_model} },
            .model = "session-selected",
            .api_key = "active-key",
            .agent_stream_provider = active.provider(),
            .workspace_root = home.root,
        };
        defer rt.deinit(alloc);
        var ctx = rt.context();
        ctx.tool_call_mode = .code;
        ctx.credential_source = .configured;
        ctx.account_id = "active-account";
        ctx.provider_set.host_configured = .{ .context = &alternate, .bundle_fn = AskModelRuntimeFixture.bundle };
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const result = try executeToolCall(ctx, arena, .{
            .id = "ask_model-route",
            .name = "ask_model",
            .arguments_json = "{\"prompt\":\"summarize\",\"input\":[true,null,42]}",
        });
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
        try std.testing.expectEqualStrings("generated", result.model_output);
        try std.testing.expectEqual(@as(usize, if (routed) 0 else 1), active.calls);
        try std.testing.expectEqual(@as(usize, if (routed) 1 else 0), alternate.calls);
        try std.testing.expectEqual(@as(u64, 2), result.inner_usage.?.input_tokens);
        try std.testing.expectEqual(@as(u64, 3), result.inner_usage.?.output_tokens);
        const memory = result.tool_result_memory orelse return error.TestExpectedAskModelCodeResult;
        const code_result = memory.code_result orelse return error.TestExpectedAskModelCodeResult;
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, code_result, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(expected_model, parsed.value.object.get("model").?.string);
        try std.testing.expectEqualStrings("generated", parsed.value.object.get("text").?.string);
    }
}

test "ask_model runtime rejects native validation availability and authorized execution" {
    const alloc = std.testing.allocator;
    var fixture = AskModelRuntimeFixture{ .expected_model = "unused", .expected_credential = .host_managed };
    var rt = TestRuntime{
        .tool_registry = .{ .tools = &.{test_builtin_tools.ask_model} },
        .agent_stream_provider = fixture.provider(),
    };
    defer rt.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{ .id = "native-ask-model", .name = "ask_model", .arguments_json = "{\"prompt\":\"generate\"}" };
    const ctx = rt.context();
    const validation = try validateToolCall(ctx, arena, call);
    try std.testing.expect(validation == .failure);
    try std.testing.expect((try checkToolAvailability(ctx, arena, call)) != null);
    for ([_]bool{ false, true }) |classification_complete| {
        const result = try executeToolCallAuthorized(ctx, .{
            .call_allocator = arena,
            .result_allocator = arena,
            .call = call,
            .authority = .ordinary,
            .classification_complete = classification_complete,
            .session_grants = &.{},
            .advertised_dynamic_tool_names = &.{},
            .max_tool_result_bytes = 64 * 1024,
        });
        try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.failure, result.status);
    }
    try std.testing.expectEqual(@as(usize, 0), fixture.calls);
}

test "ask_model runtime preserves a host-managed active credential" {
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var fixture = AskModelRuntimeFixture{ .expected_model = "host-model", .expected_credential = .host_managed };
    var rt = TestRuntime{
        .tool_registry = .{ .tools = &.{test_builtin_tools.ask_model} },
        .model = "host-model",
        .api_key = "must-not-be-sent",
        .agent_stream_provider = fixture.provider(),
        .workspace_root = home.root,
    };
    defer rt.deinit(alloc);
    var ctx = rt.context();
    ctx.tool_call_mode = .code;
    ctx.credential_source = .host_managed;
    ctx.account_id = "must-not-be-sent";
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const result = try executeToolCall(ctx, arena_state.allocator(), .{
        .id = "ask_model-host-managed",
        .name = "ask_model",
        .arguments_json = "{\"prompt\":\"generate\"}",
    });
    try std.testing.expectEqual(tool_contracts.ToolExecutionStatus.success, result.status);
    try std.testing.expectEqual(@as(usize, 1), fixture.calls);
}
