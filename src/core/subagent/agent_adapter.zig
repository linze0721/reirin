const std = @import("std");
const test_tier = @import("test_tier");
const skill_contract = @import("../skills/skill_contract.zig");
const skill_invocation = @import("../skills/skill_invocation.zig");
const agent_runtime = @import("../agent/agent_runtime.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const model_provider = @import("../config/model_provider.zig");
const tool_call_mode = @import("../config/tool_call_mode.zig");
const computer_native_tools = @import("../config/computer_native_tools.zig");
const code_language = @import("../config/code_language.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const provider_set = @import("../providers/provider_set.zig");
const auto_classifier = @import("../permissions/auto_classifier.zig");
const command_admission = @import("../permissions/command_admission.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const file_mutation = @import("../tooling/file_mutation.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");
const tool_result_errors = @import("../tooling/tool_result_errors.zig");
const model_tool_schema = @import("../tooling/model_tool_schema.zig");
const tool_runtime = @import("../tooling/tool_runtime.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const web_search_runtime = @import("../tooling/web_search_runtime.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const model_catalog = @import("../mcp/model_catalog.zig");
const context_contract = @import("../workspace/context_contract.zig");
const hooks = @import("../hooks/hooks.zig");
const execution_memory = @import("../agent/execution_memory.zig");
const gateway_error_format = @import("../shared/gateway_error_format.zig");
const otel = @import("../telemetry/telemetry.zig");
const collections = @import("../shared/collections.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const io_mod = @import("../shared/io.zig");
const workspace_coordination = @import("../workspace/workspace_coordination.zig");
const session_codec = @import("../session/session_codec.zig");
const types = @import("../shared/types.zig");
const diff_mod = @import("../output/diff.zig");
const domain = @import("domain.zig");
const execution = @import("execution.zig");
const tool_host = @import("tool_host.zig");
const builtins = @import("../../builtins/tools.zig");
const review_scope = @import("../agent/runtime/review_scope.zig");

const Allocator = std.mem.Allocator;

pub const Config = struct {
    host: *tool_host.Runtime,
    tool_context: tool_runtime.Context,
    provider_set: provider_set.Set,
    system_prompt: []const u8,
    model_prompt_overlay: ?[]const u8 = null,
    git_style_prompt: []const u8 = "",
    auto_compaction: bool = true,
    compaction_trigger_tokens: ?usize = null,
    tool_call_mode: tool_call_mode.Mode = .native,
    computer_native_tools: computer_native_tools.ComputerNativeTools = .off,
    code_language: code_language.Language = .javascript,
    speculation: bool = true,
    skill_catalog: skill_invocation.Catalog = .{ .skills = &.{} },
    advertised_tool_names: []const []const u8 = &.{},
    advertised_functions: []const model_tool_schema.FunctionSchema = &.{},
    custom_tool_guidance: []const u8 = "",
    context_registry: context_contract.Registry,
    context_enabled: bool,
    project_context: []const u8 = "",
    lifecycle_view: hooks.RuntimeView = hooks.RuntimeView.empty(),
};

const Context = struct {
    config: Config,
    turn: *execution.TurnContext,
    admission: domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
    subagent_id: u64,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    turn_outcome: ?types.TurnPresentationOutcome = null,

    fn toolContext(self: *Context) tool_runtime.Context {
        var result = self.config.tool_context;
        result.worker = self.turn.workerRuntime();
        result.session = self.turn.sessionRuntime();
        result.cancel_flag = self.cancel;
        result.permission_mode = self.admission.permission_mode;
        result.permission_grants = self.admission.grants;
        result.session_grants = self.admission.grants;
        result.permission_rules = self.admission.rules;
        result.permission_state_override = &self.admission.permission_state;
        result.advertised_dynamic_tool_names = self.admission.integration_names;
        result.mcp_access = if (self.admission.mcp_view) |*view|
            .{ .scoped = .{
                .captured = view,
                .admission_authority_generation = self.admission.authority_generation,
                .live = .{ .context = self, .resolve_fn = resolveLiveMcpView },
            } }
        else
            .disabled;
        result.subagent_host = self.config.host;
        result.subagent_caller_id = self.turn.child_id;
        result.subagent_work_id = self.turn.active_work_id;
        result.root_turn_id = self.admission.root_turn_id;
        // Nested children are not parent-visible calls; only direct children feed the graph.
        result.progress_graph = null;
        // Desktop input is a root-session capability, never inherited by children.
        result.computer_runtime = null;
        result.interactive = false;
        result.output_chunk_ctx = self;
        result.on_output_chunk = pushLiveOutputChunk;
        result.web_search_progress_ctx = null;
        result.on_web_search_progress = null;
        result.web_fetch_progress_ctx = null;
        result.on_web_fetch_progress = null;
        result.lifecycle_view = self.config.lifecycle_view;
        result.lifecycle_scope = .{
            .kind = .subagent,
            .workspace_root = result.workspace_root,
            .session_id = self.turn.child_id,
            .subagent_id = self.subagent_id,
        };
        return result;
    }

    fn resolveLiveMcpView(
        raw: *anyopaque,
        alloc: Allocator,
    ) !tool_mcp_runtime.ResolvedLiveView {
        const self: *Context = @ptrCast(@alignCast(raw));
        var authority = try self.turn.resolveLiveAuthority(alloc);
        defer authority.deinit(alloc);
        const view = authority.mcp_view orelse return error.McpRuntimeUnavailable;
        authority.mcp_view = null;
        return .{
            .authority_generation = mcp_access.authorityGeneration(view),
            .action_authority_generation = authority.generation,
            .view = view,
        };
    }
};

pub fn run(
    config: Config,
    turn: *execution.TurnContext,
    message: domain.QueuedMessage,
    admission: domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) execution.ServiceError!execution.RunOutcome {
    var arena_state = std.heap.ArenaAllocator.init(turn.alloc);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    var invoke_parent = turn.telemetry_ctx;
    invoke_parent.turn_id = otel.nextTurnId();
    invoke_parent.step_id = 0;
    invoke_parent.subagent_id = otel.nextSubagentId();
    const child_name = turn.agent_name orelse turn.child_id orelse "subagent";
    const invoke_name = try std.fmt.allocPrint(arena, "invoke_agent {s}", .{child_name});
    var invoke_span = otel.startSpan(invoke_name, invoke_parent, .internal);
    defer invoke_span.end();
    errdefer |err| invoke_span.fail(@errorName(err));
    var invoke_outcome: []const u8 = "failed";
    defer invoke_span.attr("reirin.outcome", invoke_outcome);
    invoke_span.attr("gen_ai.operation.name", "invoke_agent");
    invoke_span.attr("gen_ai.agent.name", child_name);
    invoke_span.attr("reirin.child_id", turn.child_id);
    invoke_span.attr("reirin.parent_id", admission.parent_id);
    invoke_span.attr("reirin.work_id", turn.active_work_id);
    const trace_context = invoke_span.context();
    var writer_lease = workspace_coordination.acquire_writer(turn.alloc, config.tool_context.workspace_root) catch |err| {
        otel.log(.err, "subagent", trace_context, "workspace writer admission failed err={s}", .{@errorName(err)});
        if (err == error.OutOfMemory) return error.OutOfMemory;
        turn.setFailureDiagnostic("workspace_writer_admission_failed", @errorName(err));
        return error.AdmissionFailed;
    };
    defer writer_lease.release();
    var routed_credential: ?credentials.Credential = null;
    defer if (routed_credential) |*credential| credential.deinit(turn.alloc);
    var routed_config = config;
    routed_config.tool_context.session_child_capability = turn.childCapability() catch |err| {
        turn.setFailureDiagnostic("child_capability_unavailable", @errorName(err));
        return error.ProviderFailed;
    };
    const provider = config.provider_set.select(admission.provider);
    routed_config.tool_context.agent_stream_provider = provider.agent_stream_or_unavailable();
    routed_config.tool_context.permission_reviewer_provider = provider.permission_reviewer;
    routed_config.tool_context.auto_classifier = auto_classifier.Classifier.disabled();
    if (config.tool_context.credential_source != .host_managed) {
        routed_credential = auth_runtime.prepareCredential(
            turn.alloc,
            admission.provider,
        ) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            turn.setFailureDiagnostic("model_credential_resolution_failed", @errorName(err));
            return error.ProviderFailed;
        };
        const credential = if (routed_credential) |*value| value else {
            turn.setFailureDiagnostic("model_credential_missing", admission.model);
            return error.ProviderFailed;
        };
        routed_config.tool_context.api_key = credential.token;
        routed_config.tool_context.credential_source = credential.source;
        routed_config.tool_context.account_id = credential.accountId();
    }
    routed_config.tool_context.model = admission.model;
    routed_config.tool_context.provider = admission.provider;
    routed_config.tool_context.provider_capabilities = config.provider_set.select(admission.provider).capabilities;
    otel.log(
        .info,
        "subagent",
        trace_context,
        "child turn routed child_id={s} provider={s} model={s} effort={s}",
        .{
            turn.child_id orelse "unknown",
            admission.provider.label(),
            admission.model,
            admission.effort.label(),
        },
    );
    var child_search = web_search_runtime.Runtime.init(.{});
    routed_config.tool_context.web_search_backend = if (routed_config.tool_context.provider_capabilities.reirin_search)
        child_search.configureFromSet(config.provider_set, &turn.sessionRuntime().usage, turn.alloc)
    else
        null;
    routed_config.tool_context.web_search_runtime_ready = routed_config.tool_context.web_search_backend != null;
    if (!turn.workerRuntime().beginDirectProcessing(trace_context.turn_id)) {
        return error.ProviderFailed;
    }
    defer turn.workerRuntime().finishProcessing();
    try turn.workerReady();
    var context = Context{
        .config = routed_config,
        .turn = turn,
        .admission = admission,
        .cancel = cancel,
        .subagent_id = trace_context.subagent_id,
    };
    defer invoke_outcome = if (context.turn_outcome) |outcome| @tagName(outcome) else "failed";
    const recovery_checkpoint = turn.prepareRecoveryForActiveWork(arena) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        turn.setFailureDiagnostic("recovery_admission_failed", @errorName(err));
        return error.ProviderFailed;
    };
    const history = turn.sessionRuntime().snapshotHistory(arena) catch return error.OutOfMemory;
    var forked_snapshot: ?review_scope.Snapshot = null;
    defer if (forked_snapshot) |*snap| snap.deinit();
    var use_forked_prefix = false;
    const child_provider_caps = config.provider_set.select(admission.provider).capabilities;
    if (history.len == 0 and recovery_checkpoint == null) {
        if (config.tool_context.session.agent.review_snapshot() catch null) |snap| {
            const same_provider = if (snap.provider.provider_id) |pid| pid.eql(admission.provider) else false;
            const same_model = std.mem.eql(u8, snap.data.model, admission.model);
            // A code-mode parent's instructions already carry its pinned
            // code-mode prompt; the child reuses them only in the same mode.
            const snap_code_mode = snap.data.tools.advertised_names.len == 1 and std.mem.eql(u8, snap.data.tools.advertised_names[0], "code_action");
            const same_mode = snap_code_mode == (config.tool_call_mode == .code);
            // Chat-completions thinking templates strip prior reasoning blocks
            // whenever a new user prompt is appended, breaking prefix reuse
            // while still leaking long parent history into the child.
            const chat_completions_thinking = child_provider_caps.protocol == .@"openai-chat-completions" and hasProviderReplay(snap.data.messages);
            if (same_provider and same_model and same_mode and !chat_completions_thinking and snap.data.messages.len > 0 and snap.data.instructions.len > 0) {
                forked_snapshot = snap;
                use_forked_prefix = true;
            } else {
                var owned = snap;
                owned.deinit();
            }
        }
    }
    const overlay_prefix = "<subagent_instructions>\nConstraints tagged [assumption] are the parent's inference; report conflicts with the goal or evidence instead of designing around them.\n";
    const effective_prompt = if (use_forked_prefix and message.system_prompt_overlay.len != 0)
        try std.fmt.allocPrint(arena, "{s}{s}\n</subagent_instructions>\n\n{s}", .{ overlay_prefix, message.system_prompt_overlay, message.content })
    else
        mem_utils.dupe(arena, message.content) catch return error.OutOfMemory;
    const prompt = worker_runtime.QueuedPrompt{
        .turn_id = trace_context.turn_id,
        .prompt = effective_prompt,
        .images = &.{},
        .model = mem_utils.dupe(arena, admission.model) catch return error.OutOfMemory,
        .provider = admission.provider,
        .api_key = mem_utils.dupe(arena, routed_config.tool_context.api_key) catch return error.OutOfMemory,
        .credential_source = routed_config.tool_context.credential_source,
        .account_id = if (routed_config.tool_context.account_id) |account_id|
            mem_utils.dupe(arena, account_id) catch return error.OutOfMemory
        else
            null,
        .permission_mode = admission.permission_mode,
        .history = history,
        .unversioned_history_count = turn.sessionRuntime().unversionedHistoryEnd(),
        .root_user_intent_context = if (message.root_user_intent_context.len > 0)
            mem_utils.dupe(arena, message.root_user_intent_context) catch return error.OutOfMemory
        else
            &.{},
        .grants = types.dupePermissionGrantSlice(arena, admission.grants) catch return error.OutOfMemory,
        .agent_settings = .{
            .max_tool_result_bytes = config.tool_context.max_tool_result_bytes,
            .fast_mode = config.tool_context.fast_mode,
            .effort = admission.effort,
        },
        .recovery_checkpoint = recovery_checkpoint,
        .recovery_source_already_presented = recovery_checkpoint != null,
    };
    const child_tool_names = config.advertised_tool_names;
    const child_functions = try childControlFunctions(arena, config.advertised_functions);
    const child_system_prompt = if (message.system_prompt_overlay.len == 0)
        config.system_prompt
    else
        try std.fmt.allocPrint(arena, "{s}\n\n{s}{s}\n</subagent_instructions>", .{ config.system_prompt, overlay_prefix, message.system_prompt_overlay });
    const deps = runtimeDeps(&context);
    // Live child projections accept output only inside an open prompt, the
    // same lifecycle the hosted root publishes before it executes.
    turn.observeEvent(.{ .begin_prompt = prompt.borrowedUserTurn() });
    agent_runtime.processAgentPrompt(
        &turn.sessionRuntime().agent,
        &deps,
        null,
        .{
            .view = config.lifecycle_view,
            .scope = .{
                .kind = .subagent,
                .workspace_root = config.tool_context.workspace_root,
                .session_id = turn.child_id,
                .subagent_id = trace_context.subagent_id,
            },
            .outcome_allocator = turn.alloc,
        },
        .{
            .system_prompt = child_system_prompt,
            .locale = config.tool_context.locale,
            .model_prompt_overlay = config.model_prompt_overlay,
            .git_style_prompt = config.git_style_prompt,
            .auto_compaction = config.auto_compaction,
            .compaction_trigger_tokens = config.compaction_trigger_tokens,
            .tool_call_mode = config.tool_call_mode,
            .computer_native_tools = config.computer_native_tools,
            .code_language = config.code_language,
            .speculation = config.speculation,
            .skill_catalog = config.skill_catalog,
            .gateway_retry_count = config.tool_context.gateway_retry_count,
            .gateway_chat_url = config.tool_context.gateway_chat_url,
            .advertised_tool_names = child_tool_names,
            .advertised_functions = child_functions,
            .provider_capabilities = config.provider_set.select(admission.provider).capabilities,
            .custom_tool_guidance = config.custom_tool_guidance,
            .agent_step_limit = config.tool_context.agent_step_limit,
            .max_tool_result_bytes = config.tool_context.max_tool_result_bytes,
            .cancel_flag = cancel,
            .fast_mode = config.tool_context.fast_mode,
            .effort = admission.effort,
            .workspace_root = config.tool_context.workspace_root,
            .access_scope = config.tool_context.access_scope,
            .origin = .subagent,
            .guide_response_language = !use_forked_prefix,
            .forked_parent_prefix = if (use_forked_prefix) &forked_snapshot.? else null,
            .root_user_intent_context = prompt.root_user_intent_context,
            .root_user_messages = message.root_user_messages,
            .root_user_evidence_complete = message.root_user_evidence_complete,
            .session_child_capability = routed_config.tool_context.session_child_capability,
            .subagent_id = trace_context.subagent_id,
            .telemetry_ctx = invoke_span.context(),
            .context_limits = config.tool_context.context_limits,
        },
        prompt,
    ) catch |err| {
        const mapped: execution.ServiceError!execution.RunOutcome = switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Cancelled => error.Cancelled,
            else => error.ProviderFailed,
        };
        turn.setFailureDiagnostic("agent_turn_failed", @errorName(err));
        otel.event(.err, "subagent", "child_execution_failed", trace_context, "child_id={s} err={s}", .{ turn.child_id orelse "unknown", @errorName(err) });
        return mapped;
    };
    return finalRunOutcome(context.turn_outcome);
}

fn finalRunOutcome(outcome: ?types.TurnPresentationOutcome) error{ProviderFailed}!execution.RunOutcome {
    return switch (outcome orelse return error.ProviderFailed) {
        .completed => .completed,
        .failed => error.ProviderFailed,
        .interrupted, .paused => .paused,
    };
}

fn childControlFunctions(
    alloc: Allocator,
    functions: []const model_tool_schema.FunctionSchema,
) ![]const model_tool_schema.FunctionSchema {
    const narrowed = try alloc.dupe(model_tool_schema.FunctionSchema, functions);
    for (narrowed) |*function| {
        if (std.mem.eql(u8, function.name, "subagent")) {
            function.* = builtins.childSubagentSchema();
        }
    }
    return narrowed;
}

fn runtimeDeps(context: *Context) agent_runtime.AgentRuntimeDeps {
    return .{
        .ctx = context,
        .locale = context.config.tool_context.locale,
        .agent_stream_provider = context.config.tool_context.agent_stream_provider,
        .tool_registry = context.config.tool_context.tool_registry,
        .context_registry = context.config.context_registry,
        .context_enabled = context.config.context_enabled,
        .available_model_capabilities = availableModelCapabilities,
        .resolve_model_capabilities = resolveModelCapabilities,
        .finalize_turn = finalizeTurn,
        .take_steering_boundary = takeChildSteeringBoundary,
        .release_agent_terminal_lease = releaseAgentTerminalLease,
        .live_tool_authority = context.turn.liveToolAuthorityProvider(),
        .append_runtime_context = appendRuntimeContext,
        .turn_runtime_context = turnRuntimeContext,
        .append_static_context = appendStaticContext,
        .validate_tool_call = validateToolCall,
        .snapshot_mcp_definition = snapshotMcpDefinition,
        .prepare_skill_call = prepareSkillCall,
        .check_tool_availability = checkToolAvailability,
        .request_tool_permission = requestToolPermission,
        .request_prepared_file_mutation_permission = requestPreparedFileMutationPermission,
        .resolve_tool_action_display_target = resolveToolActionDisplayTarget,
        .describe_tool_action = describeToolAction,
        .describe_tool_action_completed = describeToolAction,
        .describe_tool_action_denied = describeToolActionDenied,
        .permission_target_for_call = permissionTargetForCall,
        .execute_tool_call = executeToolCall,
        .allows_speculation = allowsSpeculation,
        .publish_speculation_hit = executeToolCall,
        .publish_committed_file_handoff = publishCommittedFileHandoff,
        .propagate_history_turn = propagateHistoryTurn,
        .commit_context_compaction = .{ .commit = commitContextCompaction },
        .recovery_checkpoint = .{
            .set = setRecoveryCheckpoint,
            .clear = clearRecoveryCheckpoint,
        },
        .propagate_grant = discardGrant,
        .push_event = pushLiveEvent,
        .push_text = pushLiveText,
        .push_tool_lifecycle = pushLiveToolLifecycle,
        .push_diff_block = pushLiveDiff,
        .push_system_notice = pushLiveNotice,
        .push_route_recovery_status = pushLiveRouteRecoveryStatus,
        .push_command_output_complete = pushLiveCommandOutputComplete,
        .push_http_error = captureHttpError,
        .format_tool_execution_error = formatToolExecutionError,
        .report_usage = reportUsage,
        .usage = &context.turn.sessionRuntime().usage,
        .usage_allocator = context.turn.alloc,
    };
}

fn availableModelCapabilities(raw: *anyopaque, model: []const u8) model_capabilities.Capabilities {
    const context: *Context = @ptrCast(@alignCast(raw));
    const provider = context.config.provider_set.select(context.admission.provider);
    if (provider.model_catalog) |catalog| {
        if (catalog.lookupCapabilities(model)) |capabilities| return capabilities;
    }
    return model_capabilities.capabilitiesForModel(model);
}

fn resolveModelCapabilities(raw: *anyopaque, arena: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
    const context: *Context = @ptrCast(@alignCast(raw));
    if (context.cancel.load(.seq_cst)) return error.Cancelled;
    // Prefer the host's shared resolver: it waits for the provider catalog and
    // merges the loaded model cache, so gateway-hosted children resolve the
    // same capabilities as the parent. The provider bundle's synchronous
    // lookup is empty for providers that only fetch asynchronously (gateway),
    // which previously left every gateway child at "unknown" support.
    if (context.config.tool_context.model_capability_resolver) |resolver| {
        return resolver.resolve(arena, model);
    }
    return availableModelCapabilities(raw, model);
}

test "child runtime capability callbacks preserve fallback and child cancellation" {
    const catalog = @import("../providers/model_catalog.zig");
    const Fixture = struct {
        fetches: usize = 0,
        lookups: usize = 0,
        resolutions: usize = 0,

        fn fetch(raw: ?*anyopaque, _: Allocator, _: catalog.FetchInput) Allocator.Error!catalog.ProviderResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.fetches += 1;
            return .{ .failure = .{ .category = .runtime } };
        }
        fn lookup(raw: ?*anyopaque, model: []const u8) model_capabilities.Capabilities {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.lookups += 1;
            return if (std.mem.eql(u8, model, "child-model")) .{ .context_window = 32768, .max_output_tokens = 512 } else .{};
        }
        fn resolveCapabilities(raw: *anyopaque, _: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.resolutions += 1;
            return if (std.mem.eql(u8, model, "child-model")) .{ .supports_vision = true, .image_input_support = .native } else .{};
        }
        fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}
    };
    const alloc = std.testing.allocator;
    var turn = execution.TurnContext{
        .alloc = alloc,
        .runtime = .{},
        .managed_executions = @import("../execution/managed_execution.zig").Runtime.init(alloc),
        .loaded = undefined,
    };
    defer turn.deinit();
    var admission = try domain.captureAdmission(alloc, .{ .parent_id = "capability-parent", .source_id = "capability-parent", .model = "parent-model", .effort = .auto });
    defer admission.deinit(alloc);
    var fixture: Fixture = .{};
    var cancel = std.atomic.Value(bool).init(false);
    var parent_cancel = std.atomic.Value(bool).init(false);
    const registry = context_contract.Registry{ .default_provider = context_contract.empty_provider };
    var context = Context{
        .config = .{
            .host = undefined,
            .tool_context = .{
                .workspace_root = "capability-workspace",
                .ignored_list_entries = &.{},
                .max_list_entries = 100,
                .max_read_file_bytes = 65536,
                .max_read_file_lines = 400,
                .max_read_file_line_len = 2000,
                .max_command_output_bytes = 65536,
                .api_key = "",
                .model = "parent-model",
                .provider = model_provider.ProviderId.named("other"),
                .gateway_retry_count = 1,
                .gateway_chat_url = "",
                .agent_step_limit = 8,
                .permission_mode = .ask,
                .permission_grants = &.{},
                .permission_rules = .{},
                .worker = turn.workerRuntime(),
                .session = turn.sessionRuntime(),
                .context_registry = registry,
                .output_chunk_ctx = &fixture,
                .on_output_chunk = Fixture.output,
                .cancel_flag = &parent_cancel,
            },
            .provider_set = .{ .host_bundle = .{ .model_catalog = .{ .context = &fixture, .fetch_fn = Fixture.fetch } } },
            .system_prompt = "",
            .context_registry = registry,
            .context_enabled = false,
        },
        .turn = &turn,
        .admission = admission,
        .cancel = &cancel,
        .subagent_id = 1,
    };
    const deps = runtimeDeps(&context);
    const fallback = model_capabilities.capabilitiesForModel("legacy-fast");
    try std.testing.expectEqualDeep(fallback, deps.available_model_capabilities(deps.ctx, "legacy-fast"));
    try std.testing.expectEqualDeep(fallback, try deps.resolve_model_capabilities(deps.ctx, alloc, "legacy-fast"));
    context.config.provider_set.host_bundle.?.model_catalog.?.lookup_capabilities_fn = Fixture.lookup;
    const available = deps.available_model_capabilities(deps.ctx, "child-model");
    try std.testing.expectEqual(@as(?u32, 512), available.max_output_tokens);
    try std.testing.expectEqual(@as(?u32, 32768), available.context_window);
    try std.testing.expectEqualDeep(available, try deps.resolve_model_capabilities(deps.ctx, alloc, "child-model"));
    try std.testing.expectEqualDeep(model_capabilities.Capabilities{}, deps.available_model_capabilities(deps.ctx, "unknown-fast"));
    context.config.tool_context.model_capability_resolver = .{ .ctx = &fixture, .resolve_fn = Fixture.resolveCapabilities };
    const resolved = try deps.resolve_model_capabilities(deps.ctx, alloc, "child-model");
    try std.testing.expectEqual(model_capabilities.ImageInputSupport.native, resolved.image_input_support);
    try std.testing.expectEqual(@as(usize, 1), fixture.resolutions);
    try std.testing.expectEqual(@as(?u32, 512), deps.available_model_capabilities(deps.ctx, "child-model").max_output_tokens);
    const lookups = fixture.lookups;
    cancel.store(true, .seq_cst);
    try std.testing.expectError(error.Cancelled, deps.resolve_model_capabilities(deps.ctx, alloc, "child-model"));
    try std.testing.expectEqual(lookups, fixture.lookups);
    try std.testing.expect(!parent_cancel.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), fixture.resolutions);
    try std.testing.expectEqual(@as(usize, 0), fixture.fetches);
}

fn takeChildSteeringBoundary(
    raw: *anyopaque,
    arena: Allocator,
    turn_id: u64,
    kind: worker_runtime.SteeringBoundaryKind,
) !worker_runtime.SteeringBoundaryResult {
    const context: *Context = @ptrCast(@alignCast(raw));
    if (context.cancel.load(.seq_cst)) return if (kind == .cancelled) .interrupt else .none;
    return context.turn.workerRuntime().takeSteeringBoundaryInto(context.turn.alloc, arena, turn_id, kind);
}

fn releaseAgentTerminalLease(raw: *anyopaque, session_id: []const u8) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.release_agent_terminal_lease(context.toolContext(), session_id);
}

fn finalizeTurn(
    raw: *anyopaque,
    turn_id: u64,
    outcome: types.TurnPresentationOutcome,
    _: ?types.ProviderCompletionDisposition,
) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn_outcome = outcome;
    context.turn.appendLiveEvent(.{ .tool_lifecycle = .{ .turn_finished = .{
        .turn_id = turn_id,
        .outcome = outcome,
    } } });
}

fn transientContextInput(context: *Context) context_contract.TransientContextInput {
    const tool_ctx = context.toolContext();
    return .{
        .workspace_root = tool_ctx.workspace_root,
        .access_scope = tool_ctx.access_scope,
        .interactive = false,
        .permission_mode = context.admission.permission_mode,
    };
}

fn appendRuntimeContext(raw: *anyopaque, arena: Allocator, messages: *std.ArrayList(types.ChatMessage)) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    try context.config.context_registry.appendDefaultTransient(transientContextInput(context), arena, messages);
}

fn turnRuntimeContext(raw: *anyopaque, arena: Allocator) !?[]const u8 {
    const context: *Context = @ptrCast(@alignCast(raw));
    return context.config.context_registry.defaultTurnContext(transientContextInput(context), arena);
}

fn appendStaticContext(raw: *anyopaque, arena: Allocator, project_context: ?[]const u8, messages: *std.ArrayList(types.ChatMessage)) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    try context.config.context_registry.appendDefaultStatic(.{
        .project_context = project_context orelse context.config.project_context,
    }, arena, messages);
    var snapshot = try snapshotModelCatalogForView(
        arena,
        if (context.admission.mcp_view) |*view| view else null,
    );
    defer snapshot.deinit(arena);
    if (snapshot.servers.len == 0) return;
    const section = try model_catalog.render(arena, snapshot);
    if (section.text.len > 0) {
        try messages.append(arena, .{ .role = .system, .content = section.text });
    }
    if (section.notice) |notice| try pushLiveNotice(raw, notice);
}

fn snapshotModelCatalogForView(
    alloc: Allocator,
    maybe_view: ?*const mcp_access.View,
) !model_catalog.Snapshot {
    const view = maybe_view orelse return model_catalog.Snapshot.empty(alloc);
    const servers = try alloc.alloc(model_catalog.ServerSummary, view.servers.len);
    var initialized: usize = 0;
    errdefer {
        for (servers[0..initialized]) |server| mem_utils.free(alloc, server.name);
        mem_utils.free(alloc, servers);
    }
    for (view.servers, 0..) |server, index| {
        var tool_count: usize = 0;
        for (view.tools) |tool| {
            if (std.mem.eql(u8, tool.server_name, server.name)) tool_count += 1;
        }
        servers[index] = .{
            .name = try mem_utils.dupe(alloc, server.name),
            .availability = .ready,
            .tool_count = tool_count,
        };
        initialized += 1;
    }
    return .{ .servers = servers };
}

fn snapshotMcpDefinition(raw: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.snapshotMcpDefinition(context.toolContext(), arena, name, known);
}

fn validateToolCall(raw: *anyopaque, arena: Allocator, call: types.ToolCall) !agent_runtime.ToolCallValidationResult {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.validateToolCall(context.toolContext(), arena, call);
}

fn checkToolAvailability(raw: *anyopaque, arena: Allocator, call: types.ToolCall) !?[]const u8 {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.checkToolAvailability(context.toolContext(), arena, call);
}

fn prepareSkillCall(raw: *anyopaque, arena: Allocator, call: types.ToolCall, locations: ?*const skill_contract.Locations) !skill_contract.CallPreparation {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_runtime.prepareSkillCall(context.toolContext(), arena, call, locations);
}

fn admissionContext(
    context: *Context,
    dynamic_names: []const []const u8,
    review: ?auto_classifier.ReviewTurnContext,
) tool_runtime.Context {
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(context.toolContext(), dynamic_names);
    tool_ctx.permission_review_turn = review;
    tool_ctx.permission_prompter = context.turn.permissionPrompter();
    return tool_ctx;
}

fn requestToolPermission(
    raw: *anyopaque,
    arena: Allocator,
    call: types.ToolCall,
    review: auto_classifier.ReviewTurnContext,
    mode: types.PermissionMode,
    grants: []const types.PermissionGrant,
    live: ?agent_runtime.LiveToolAuthority,
    revalidation: ?agent_runtime.LivePermissionRevalidation,
    dynamic_names: []const []const u8,
    mcp_review_schema_json: ?[]const u8,
) !command_admission.PermissionOutcome {
    const context: *Context = @ptrCast(@alignCast(raw));
    var tool_ctx = admissionContext(context, dynamic_names, review);
    tool_ctx.mcp_review_schema_json = mcp_review_schema_json;
    if (revalidation) |request| return switch (request) {
        .action => |action| tool_admission.revalidateLiveActionPermissionOutcome(
            tool_ctx.admissionInputWithLiveAuthority(live),
            arena,
            call,
            mode,
            grants,
            action.authority,
            action.human_approval,
        ),
    };
    return tool_admission.requestPermissionOutcome(
        tool_ctx.admissionInputWithLiveAuthority(live),
        arena,
        call,
        mode,
        grants,
    );
}

fn requestPreparedFileMutationPermission(
    raw: *anyopaque,
    arena: Allocator,
    call: types.ToolCall,
    prepared: *tool_admission.PreparedFileMutationCall,
    review: auto_classifier.ReviewTurnContext,
    mode: types.PermissionMode,
    grants: []const types.PermissionGrant,
    live: ?agent_runtime.LiveToolAuthority,
    dynamic_names: []const []const u8,
) !command_admission.PermissionOutcome {
    const context: *Context = @ptrCast(@alignCast(raw));
    const tool_ctx = admissionContext(context, dynamic_names, review);
    return tool_admission.requestPreparedFileMutationPermissionOutcome(
        tool_ctx.admissionInputWithLiveAuthority(live),
        arena,
        call,
        prepared,
        mode,
        grants,
    );
}

fn describeToolAction(raw: *anyopaque, arena: Allocator, call: types.ToolCall, file_path: ?[]const u8, _: []const []const u8) ![]const u8 {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_presentation.formatPlainAction(arena, .{
        .locale = context.config.tool_context.locale,
        .tool_registry = context.config.tool_context.tool_registry,
        .call = call,
        .workspace_root = context.config.tool_context.workspace_root,
        .display_target = file_path,
    });
}

fn resolveToolActionDisplayTarget(raw: *anyopaque, arena: Allocator, call: types.ToolCall) !?[]const u8 {
    const context: *Context = @ptrCast(@alignCast(raw));
    return tool_presentation.resolveTerminalDisplayTarget(
        arena,
        context.config.tool_context.locale,
        context.config.tool_context.tool_registry,
        context.config.tool_context.workspace_root,
        context.config.tool_context.terminal_client,
        context.config.tool_context.managed_executions,
        call,
    );
}

fn describeToolActionDenied(raw: *anyopaque, arena: Allocator, call: types.ToolCall, file_path: ?[]const u8, label: []const u8, dynamic_names: []const []const u8) ![]const u8 {
    const action = try describeToolAction(raw, arena, call, file_path, dynamic_names);
    return std.fmt.allocPrint(arena, "{s}: {s}", .{ label, action });
}

fn permissionTargetForCall(raw: *anyopaque, arena: Allocator, call: types.ToolCall, dynamic_names: []const []const u8) ![]const u8 {
    const context: *Context = @ptrCast(@alignCast(raw));
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(context.toolContext(), dynamic_names);
    return tool_admission.permissionTargetForLiveAuthority(
        tool_ctx.admissionInput(),
        arena,
        call,
    );
}

fn speculativeRequest(context: *Context, request: agent_runtime.ToolExecutionRequest) !agent_runtime.ToolExecutionRequest {
    const tool_ctx = context.toolContext();
    const target = try permissionTargetForCall(context, request.call_allocator, request.call, request.advertised_dynamic_tool_names);
    const target_kind = if (tool_ctx.tool_registry.lookup(request.call.name)) |tool| tool.permission_target_kind else .none;
    const resolved = try context.turn.liveToolAuthorityProvider().resolve(request.call_allocator, request.call, tool_ctx.workspace_root, target, target_kind);
    if (resolved.decision == .deny or resolved.decision == .unavailable) return error.SpeculationNotAllowed;
    if (!collections.containsString(resolved.authority.tools, request.call.name) and !collections.containsString(resolved.authority.integrations, request.call.name)) return error.SpeculationNotAllowed;
    var admitted = request;
    admitted.live_authority = resolved.authority;
    admitted.permission_mode = resolved.authority.permission_mode;
    admitted.session_grants = resolved.authority.grants;
    return admitted;
}

fn allowsSpeculation(raw: *anyopaque, request: agent_runtime.ToolExecutionRequest) bool {
    const context: *Context = @ptrCast(@alignCast(raw));
    const admitted = speculativeRequest(context, request) catch return false;
    return tool_runtime.allowsSpeculation(context.toolContext(), admitted);
}

fn executeToolCall(raw: *anyopaque, request: agent_runtime.ToolExecutionRequest) !agent_runtime.ToolExecutionResult {
    const context: *Context = @ptrCast(@alignCast(raw));
    if (request.speculation_cancel != null) {
        return tool_runtime.executeToolCallAuthorized(context.toolContext(), try speculativeRequest(context, request));
    }
    var tool_ctx = context.toolContext();
    tool_ctx.root_user_intent_context = request.root_user_intent_context;
    tool_ctx.root_user_messages = request.root_user_messages;
    tool_ctx.root_user_evidence_complete = request.root_user_evidence_complete;
    return tool_runtime.executeToolCallAuthorized(tool_ctx, request);
}

fn propagateHistoryTurn(raw: *anyopaque, turn: types.HistoryTurn) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    try context.turn.commit(
        context.turn.active_work_id orelse return error.StaleWork,
        turn,
        context.input_tokens,
        context.output_tokens,
        io_mod.milliTimestamp(),
    );
}

fn commitContextCompaction(
    raw: *anyopaque,
    summary: types.CompactedSummaryHistoryTurn,
    active_prefix: ?types.AssistantHistoryTurn,
    retained_from: ?types.ContextHistoryCut,
) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    try context.turn.commitContextCompaction(summary, active_prefix, retained_from, io_mod.milliTimestamp());
}

fn setRecoveryCheckpoint(
    raw: *anyopaque,
    checkpoint: session_codec.RecoveryCheckpoint,
) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    try context.turn.setRecoveryCheckpoint(checkpoint, io_mod.milliTimestamp());
}

fn clearRecoveryCheckpoint(raw: *anyopaque) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    try context.turn.clearRecoveryCheckpoint(io_mod.milliTimestamp());
}

fn reportUsage(raw: *anyopaque, usage: types.Usage) void {
    const context: *Context = @ptrCast(@alignCast(raw));
    if (usage.input_tokens) |value| context.input_tokens = value;
    if (usage.output_tokens) |value| context.output_tokens = value;
    if (context.turn.live_metrics) |metrics| {
        metrics.input_tokens.store(context.input_tokens, .monotonic);
        metrics.addWorkTokens((usage.input_tokens orelse 0) +| (usage.output_tokens orelse 0));
    }
}

fn publishCommittedFileHandoff(_: *anyopaque, _: file_mutation.CommittedFileHandoff) agent_runtime.SecondaryPublicationReport {
    return .{ .diff = .skipped, .tracker = .skipped };
}

fn formatToolExecutionError(_: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    return tool_result_errors.formatToolExecutionErrorJson(arena, tool_name, err);
}

fn discardGrant(_: *anyopaque, _: []const u8, _: []const u8) !void {}
fn pushLiveText(raw: *anyopaque, emission: agent_runtime.TextEmission) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    if (context.turn.event_observer != null) {
        if (@import("../agent/root_turn_events.zig").sourceEvent(emission)) |event| context.turn.observeEvent(event);
    }
    switch (emission) {
        .assistant_started, .assistant_source, .operational => {},
        .assistant_rendered => |text| context.turn.appendLiveText(text),
        .assistant_restarted => context.turn.restartLiveText(),
    }
}
fn pushLiveNotice(_: *anyopaque, _: []const u8) !void {}

fn pushLiveToolLifecycle(
    raw: *anyopaque,
    event: types.ToolLifecycleEvent,
) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn.appendLiveEvent(.{ .tool_lifecycle = event });
}

fn pushLiveDiff(
    raw: *anyopaque,
    payload: agent_runtime.DiffEntryPayload,
) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    context.turn.appendLiveEvent(.{ .diff_block = payload });
}

fn pushLiveCommandOutputComplete(
    raw: *anyopaque,
    lifecycle_id: ?types.ToolLifecycleId,
) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn.appendLiveEvent(.{
        .command_output_complete = lifecycle_id,
    });
}

fn pushLiveRouteRecoveryStatus(
    raw: *anyopaque,
    status: types.RouteRecoveryStatus,
) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn.appendLiveEvent(.{ .route_recovery_status = status });
}

fn captureHttpError(
    raw: *anyopaque,
    _: Allocator,
    status: std.http.Status,
    detail: []const u8,
    _: ?types.CredentialSource,
    _: ?[]const u8,
) !?@import("../i18n/localized_text.zig").LocalizedText {
    const context: *Context = @ptrCast(@alignCast(raw));
    const formatted = try gateway_error_format.formatHttpErrorMessage(
        context.turn.alloc,
        status,
        detail,
    );
    defer context.turn.alloc.free(formatted);
    const masked = try execution_memory.maskTextForDisplay(context.turn.alloc, formatted);
    defer context.turn.alloc.free(masked);
    context.turn.setFailureDiagnostic("provider_http_error", masked);
    return null;
}

fn pushLiveEvent(raw: *anyopaque, event: worker_runtime.WorkerEvent) !void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn.appendLiveEvent(event);
    worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
}

fn pushLiveOutputChunk(
    raw: *anyopaque,
    lifecycle_id: ?types.ToolLifecycleId,
    stream: command_output_content.Stream,
    text: []const u8,
) anyerror!void {
    const context: *Context = @ptrCast(@alignCast(raw));
    context.turn.appendLiveEvent(.{ .command_output = .{
        .lifecycle_id = lifecycle_id,
        .stream = stream,
        .text = @constCast(text),
    } });
}

test "child search uses its own usage ledger without reconfiguring the root backend" {
    try test_tier.requireSlow();
    const configured_provider = @import("../config/configured_provider.zig");
    const stream_provider = @import("../agent/stream_provider.zig");
    const search_provider = @import("../tooling/web_search_provider.zig");
    const search_contract = @import("../tooling/web_search_contract.zig");
    const session_mod = @import("../session/session.zig");
    const session_store = @import("../session/session_store.zig");
    const session_usage = @import("../session/session_usage.zig");
    const authority = @import("authority.zig");
    const model_contract = @import("model_contract.zig");
    const backend_id = search_contract.SearchBackendId{ .value = "test.child.search" };
    const Fixture = struct {
        host: *tool_host.Runtime = undefined,
        providers: provider_set.Set = .{},
        tool_context: tool_runtime.Context = undefined,
        child_usage: ?*session_usage.Usage = null,
        model_calls: usize = 0,
        search_calls: usize = 0,
        saw_child_usage: bool = false,
        parent_telemetry_ctx: otel.Context = .{},
        saw_provider_trace: bool = false,

        fn resolve(_: ?*anyopaque, allocator: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            const rules = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("admitted-rule"), .action = .allow }};
            const grants = [_]types.PermissionGrant{.{ .tool_name = @constCast("web_search"), .target_path = @constCast("admitted-query") }};
            return authority.HostAuthority.capture(allocator, &.{"web_search"}, &.{}, .{ .rules = @constCast(&rules) }, &grants);
        }

        fn bundle(raw: *anyopaque, _: *const configured_provider.Definition) provider_set.Bundle {
            return .{ .agent_stream = .{ .context = raw, .stream_fn = stream, .build_request_fn = build } };
        }

        fn build(_: ?*anyopaque, allocator: Allocator, request: stream_provider.RequestData) ![]u8 {
            try request.validatePrompt();
            try std.testing.expectEqual(model_capabilities.Computer.none, request.tools.computer);
            return allocator.dupe(u8, "{}");
        }

        fn stream(raw: ?*anyopaque, _: Allocator, request: stream_provider.ModelRequest) !stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try std.testing.expectEqual(self.parent_telemetry_ctx.trace_id, request.trace_ctx.trace_id);
            try std.testing.expect(request.trace_ctx.subagent_id != 0);
            try std.testing.expect(!std.mem.eql(u8, &self.parent_telemetry_ctx.span_id, &request.trace_ctx.span_id));
            self.saw_provider_trace = true;
            try request.admission.admit();
            request.delivery.markPossiblySent();
            self.model_calls += 1;
            if (self.model_calls == 1) return .{ .completed = .{ .completion = .{
                .tool_calls = &.{.{ .id = "child-search", .name = "web_search", .arguments_json = "{\"query\":\"owned child search\"}" }},
                .finish_reason = .tool_calls,
            } } };
            try request.events.emit(.{ .content_delta = "CHILD_SEARCH_DONE" });
            return .{ .completed = .{ .completion = .{ .content = "CHILD_SEARCH_DONE", .finish_reason = .stop } } };
        }

        fn preferred(_: ?*anyopaque, _: search_provider.Inputs) anyerror!?[]const search_contract.SearchBackendId {
            return null;
        }

        fn search(raw: ?*anyopaque, _: Allocator, inputs: search_provider.Inputs, _: search_contract.ProviderRequest, _: ?search_contract.ProgressFn, _: ?*anyopaque) !search_contract.ProviderResponse {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.search_calls += 1;
            self.saw_child_usage = inputs.usage != null and inputs.usage == self.child_usage;
            try std.testing.expectEqualStrings("search-model", inputs.model);
            const observation = try session_usage.InvocationObservation.begin(inputs.usage, .general);
            try observation.complete(inputs.usage_allocator, inputs.model, .{
                .usage = .{ .input_tokens = 123, .output_tokens = 7 },
            }, .{ .unavailable = .possibly_billed }, null);
            return .{};
        }

        fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) anyerror!void {}

        fn child(raw: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, admission: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.child_usage = &turn.sessionRuntime().usage;
            std.testing.expectEqual(self.parent_telemetry_ctx.trace_id, turn.telemetry_ctx.trace_id) catch return error.ProviderFailed;
            std.testing.expectEqual(self.parent_telemetry_ctx.span_id, turn.telemetry_ctx.span_id) catch return error.ProviderFailed;
            const config = Config{
                .host = self.host,
                .tool_context = self.tool_context,
                .provider_set = self.providers,
                .system_prompt = "Search once, then report the result.",
                .computer_native_tools = self.tool_context.computer_native_tools,
                .advertised_tool_names = &.{"web_search"},
                .context_registry = .{ .default_provider = context_contract.empty_provider },
                .context_enabled = false,
            };
            var context = Context{ .config = config, .turn = turn, .admission = admission, .cancel = cancel, .subagent_id = 1 };
            std.testing.expect(context.toolContext().computer_runtime == null) catch return error.ProviderFailed;
            const child_context = context.toolContext();
            std.testing.expectEqual(admission.permission_mode, child_context.permission_mode) catch return error.ProviderFailed;
            std.testing.expectEqualStrings("admitted-rule", child_context.permission_rules.rules[0].pattern) catch return error.ProviderFailed;
            std.testing.expectEqualStrings("admitted-query", child_context.permission_grants[0].target_path) catch return error.ProviderFailed;
            std.testing.expect(child_context.permission_rules.rules.ptr == admission.rules.rules.ptr) catch return error.ProviderFailed;
            std.testing.expect(child_context.permission_grants.ptr == admission.grants.ptr) catch return error.ProviderFailed;
            std.testing.expect(child_context.permission_rules.rules.ptr != self.tool_context.permission_rules.rules.ptr) catch return error.ProviderFailed;
            std.testing.expect(child_context.review_model == self.tool_context.review_model) catch return error.ProviderFailed;
            return run(config, turn, message, admission, cancel);
        }
    };
    const alloc = std.testing.allocator;
    // Child runs acquire the workspace writer lease, which lives under HOME.
    var lease_home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try lease_home.install(alloc);
    defer lease_home.deinit(alloc);
    const home = lease_home.home;
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try sessions.startWritableSession(alloc, .{
        .id = @constCast("search-owner-parent"),
        .origin_workspace_root = @constCast(home),
        .workspace_root = @constCast(home),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session_mod.ConversationLanguage.literal("en"),
        .preferences = .{ .model = @constCast("parent-model"), .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    });
    defer parent.deinit(alloc);
    var parent_session: session_mod.SessionRuntime = .{};
    defer parent_session.deinit(alloc);
    var parent_worker = worker_runtime.WorkerRuntime{};
    defer parent_worker.deinit(alloc);
    var parent_computer = @import("../computer/runtime.zig").Runtime.init(alloc, .{});
    defer parent_computer.deinit();
    var definitions = try configured_provider.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-responses","base_url":"http://127.0.0.1:1/v1","auth":{"type":"none"}}}
    );
    defer definitions.deinit(alloc);
    const child_provider = try model_provider.ProviderId.named("local").bind(definitions);
    var fixture = Fixture{};
    var parent_span = otel.startSpan("execute_tool subagent", otel.rootContext(11), .internal);
    defer parent_span.end();
    fixture.parent_telemetry_ctx = parent_span.context();
    fixture.providers = .{
        .definitions = definitions.definitions,
        .search_model = .{ .provider_id = "local", .model = "search-model" },
        .host_configured = .{ .context = &fixture, .bundle_fn = Fixture.bundle },
        .search_provider = .{
            .context = &fixture,
            .policy = .{
                .preferred_backends = &.{backend_id},
                .backend_policies = &.{.{ .id = backend_id, .features = .{
                    .max_uses = .best_effort,
                    .ordered_sources = true,
                    .usage = true,
                    .terminal_incomplete = true,
                    .timeout = true,
                    .cancellation = true,
                    .result_bounds = .pass_through,
                } }},
            },
            .preferred_backends_fn = Fixture.preferred,
            .execute_fn = Fixture.search,
        },
    };
    var parent_search = web_search_runtime.Runtime.init(.{});
    const parent_backend = parent_search.configureFromSet(fixture.providers, &parent_session.usage, alloc).?;
    var live_rules = [_]types.PermissionRule{.{ .permission = @constCast("bash"), .pattern = @constCast("live-rule"), .action = .deny }};
    var review_model: provider_set.ReviewModel = .{};
    fixture.tool_context = .{
        .workspace_root = home,
        .ignored_list_entries = &.{},
        .max_list_entries = 100,
        .max_read_file_bytes = 65536,
        .max_read_file_lines = 400,
        .max_read_file_line_len = 2000,
        .max_command_output_bytes = 65536,
        .api_key = "",
        .credential_source = .host_managed,
        .model = "parent-model",
        .computer_native_tools = .on,
        .provider = child_provider,
        .provider_set = fixture.providers,
        .gateway_retry_count = 1,
        .gateway_chat_url = "",
        .agent_step_limit = 8,
        .permission_mode = .full_access,
        .permission_grants = &.{},
        .permission_rules = .{ .rules = &live_rules },
        .review_model = &review_model,
        .worker = &parent_worker,
        .session = &parent_session,
        .session_allocator = alloc,
        .computer_runtime = &parent_computer,
        .context_registry = .{ .default_provider = context_contract.empty_provider },
        .tool_registry = .{ .tools = &.{@import("../../builtins/tools.zig").web_search} },
        .web_search_backend = parent_backend,
        .web_search_runtime_ready = true,
        .output_chunk_ctx = &fixture,
        .on_output_chunk = Fixture.output,
    };
    const host = try tool_host.Runtime.create(alloc, &sessions, "search-owner-parent", .{ .resolve_fn = Fixture.resolve }, .{ .context = &fixture, .run_fn = Fixture.child });
    defer host.deinit();
    fixture.host = host;
    var request = try model_contract.validateRequest(alloc, .{ .run = .{ .task = "Search once" } });
    defer request.deinit(alloc);
    const options = tool_host.ExecuteOptions{
        .caller_id = host.root_id,
        .root_turn_id = 11,
        .telemetry_ctx = fixture.parent_telemetry_ctx,
        .invocation_id = "child-search-owner",
        .defaults = .{ .provider = child_provider, .model = "child-model", .effort = .auto, .conversation_language = session_mod.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
    };
    const result = try host.executeManaged(alloc, &request, options);
    defer alloc.free(result.body);
    try std.testing.expect(result.success);
    var wait = model_contract.Request{ .wait = .{} };
    const settled = try host.executeManaged(alloc, &wait, options);
    defer alloc.free(settled.body);
    try std.testing.expect(settled.success);
    try std.testing.expectEqual(@as(usize, 1), fixture.search_calls);
    try std.testing.expect(fixture.saw_child_usage);
    try std.testing.expect(fixture.saw_provider_trace);
    try std.testing.expect(parent_search.inputs.usage.? == &parent_session.usage);
    var root_usage = try parent_session.usage.snapshot(alloc);
    defer root_usage.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 0), root_usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 0), root_usage.output_tokens);
    const children = try host.childUsageSnapshots(alloc);
    defer {
        for (children) |*usage| usage.deinit(alloc);
        alloc.free(children);
    }
    try std.testing.expectEqual(@as(usize, 1), children.len);
    try std.testing.expectEqual(@as(u64, 123), children[0].input_tokens);
    try std.testing.expectEqual(@as(u64, 7), children[0].output_tokens);
}

fn hasProviderReplay(messages: []const types.ChatMessage) bool {
    for (messages) |message| {
        if (message.provider_replay != null) return true;
    }
    return false;
}

test "hasProviderReplay detects thinking replay on chat-completions snapshots" {
    const plain = [_]types.ChatMessage{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .content = "hello" },
    };
    try std.testing.expect(!hasProviderReplay(&plain));
    const with_replay = [_]types.ChatMessage{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .content = "hello", .provider_replay = .{
            .source = .{ .provider = model_provider.ProviderId.boundForTest("leap"), .model = "dsv4.1" },
            .parts_json = "{\"reasoning_content\":\"think\"}",
        } },
    };
    try std.testing.expect(hasProviderReplay(&with_replay));
}
