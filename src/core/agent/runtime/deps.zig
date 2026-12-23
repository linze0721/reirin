const std = @import("std");
const i18n = @import("../../i18n/i18n.zig");
const skill_contract = @import("../../skills/skill_contract.zig");
const skill_presentation = @import("../../skills/skill_presentation.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const session_usage = @import("../../session/session_usage.zig");
const session_codec = @import("../../session/session_codec.zig");
const command_admission = @import("../../permissions/command_admission.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const types = @import("../../shared/types.zig");
const worker_runtime = @import("../worker_runtime.zig");
const file_mutation = @import("../../tooling/file_mutation.zig");
const tool_admission = @import("../../tooling/tool_admission.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_contracts = @import("tool_contracts.zig");
const context_contract = @import("../../workspace/context_contract.zig");
const compaction_activity = @import("../../output/compaction_activity.zig");
const computer_protocol = @import("../../computer/protocol.zig");
const telemetry = @import("../../telemetry/telemetry.zig");
const closeout_gate = @import("closeout_gate.zig");
const visual_schema = @import("../../visual/schema.zig");

pub const VisualStreamEvent = struct {
    visual_id: []const u8,
    title: []const u8 = "",
    summary: []const u8 = "",
    placement: visual_schema.Placement = .inline_card,
    mode: visual_schema.Mode = .interactive,
    scene_json: ?[]const u8 = null,
    state_json: ?[]const u8 = null,
    script: ?[]const u8 = null,
    tick_ms: ?u64 = null,
    complete: bool = false,
};

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const WorkerEvent = worker_runtime.WorkerEvent;

const DeferredToolCompletion = tool_contracts.DeferredToolCompletion;
const DiffEntryPayload = tool_contracts.DiffEntryPayload;
const ToolCallValidationResult = tool_contracts.ToolCallValidationResult;
const ToolExecutionRequest = tool_contracts.ToolExecutionRequest;
const ToolExecutionResult = tool_contracts.ToolExecutionResult;
const TransportPublicationOutcome = tool_contracts.TransportPublicationOutcome;
pub const LiveToolAuthority = tool_contracts.LiveToolAuthority;

/// Borrows checkpoint slices only for the call. A sink must synchronously copy
/// or serialize anything it retains, including when a save fails.
pub const RecoveryCheckpointEffect = struct {
    set: *const fn (ctx: *anyopaque, checkpoint: session_codec.RecoveryCheckpoint) anyerror!void,
    /// Terminally dead turns clear the durable checkpoint so a later resume
    /// cannot resurrect a turn the product already called stopped.
    clear: *const fn (ctx: *anyopaque) anyerror!void,
};

/// Presentation only. Called outside history publication's worker critical section.
pub const CompactionActivityEffect = struct {
    begin: *const fn (ctx: *anyopaque, origin: compaction_activity.Origin, turn_id: ?u64) compaction_activity.OperationId,
    running: *const fn (ctx: *anyopaque, id: compaction_activity.OperationId, stage: compaction_activity.Stage) void,
    settle: *const fn (ctx: *anyopaque, id: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void,
};

pub const ContextCompactionCommitEffect = struct {
    commit: *const fn (
        ctx: *anyopaque,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: ?types.AssistantHistoryTurn,
        retained_from: ?types.ContextHistoryCut,
    ) anyerror!void,
};

pub const LiveToolAuthorityDecision = enum {
    allow,
    ask,
    deny,
    unavailable,
};

pub const ResolvedLiveToolAuthority = struct {
    authority: LiveToolAuthority,
    decision: LiveToolAuthorityDecision,
};

/// Child-only provider. Any returned slices borrow `alloc`, whose action arena
/// remains alive through permission admission and tool execution.
pub const LiveToolAuthorityProvider = struct {
    context: *anyopaque,
    resolve_fn: *const fn (
        *anyopaque,
        Allocator,
        ToolCall,
        []const u8,
        []const u8,
        tool_dispatch.PermissionTargetKind,
    ) anyerror!ResolvedLiveToolAuthority,

    pub fn resolve(
        self: LiveToolAuthorityProvider,
        alloc: Allocator,
        call: ToolCall,
        workspace_root: []const u8,
        target: []const u8,
        target_kind: tool_dispatch.PermissionTargetKind,
    ) !ResolvedLiveToolAuthority {
        return self.resolve_fn(
            self.context,
            alloc,
            call,
            workspace_root,
            target,
            target_kind,
        );
    }
};

pub const ToolActivityPhase = enum { started, succeeded, failed, denied };

pub const ToolActivityRecorder = struct {
    context: *anyopaque,
    record_fn: *const fn (
        *anyopaque,
        []const u8,
        []const u8,
        ToolActivityPhase,
    ) anyerror!void,

    pub fn record(
        self: ToolActivityRecorder,
        call_id: []const u8,
        tool_name: []const u8,
        phase: ToolActivityPhase,
    ) !void {
        return self.record_fn(self.context, call_id, tool_name, phase);
    }
};

fn acknowledgePromptFinalization(_: *anyopaque, _: u64, _: types.TurnPresentationOutcome, _: ?types.ProviderCompletionDisposition) !void {}
fn discardToolLifecycle(_: *anyopaque, _: types.ToolLifecycleEvent) !void {}
fn discardRouteRecoveryStatus(_: *anyopaque, _: types.RouteRecoveryStatus) !void {}
fn localAvailableModelCapabilities(_: *anyopaque, model: []const u8) model_capabilities.Capabilities {
    return model_capabilities.capabilitiesForModel(model);
}
fn localModelCapabilities(_: *anyopaque, _: Allocator, model: []const u8) !model_capabilities.Capabilities {
    return model_capabilities.capabilitiesForModel(model);
}

pub const RouteRecoveryDecision = enum {
    disable_fast,
    switch_model,
    cancel,
};

pub const ParentTurnDeliveryAck = struct {
    child_id: []const u8,
    target_session_id: []const u8,
    through_sequence: u64,
    delivery_id: []const u8,
    start_offset: u64,
    total_bytes: u64,
};

/// One pending child result or feedback receipt for the parent. The runtime
/// appends it at the conversation tail as a `child_result` host reminder
/// whose id is `id`, so the same delivery is never projected twice and a
/// definitely-unsent retry repeats the exact bytes.
pub const ParentTurnDelivery = struct {
    /// Stable delivery id: equal across prepares of the same pending item.
    id: []const u8,
    /// Reminder body without the `<system-reminder>` envelope.
    text: []const u8,
    ack: ParentTurnDeliveryAck,
};

/// Slices are owned by the allocator passed to `prepare_parent_turn_context`
/// and remain valid until that allocator is reset or deinitialized. The caller
/// must finish every acknowledgement callback before ending that lifetime;
/// acknowledgement callbacks borrow these slices only for the callback.
/// Only deliveries not yet acknowledged are returned.
pub const PreparedParentTurnContext = struct {
    deliveries: []const ParentTurnDelivery,
};

pub const RouteRecoveryRequest = struct {
    /// Captured human prompt language, not model instructions or persisted recovery data.
    locale: i18n.Locale = .en,
    selected_model: []const u8,
    route_model: []const u8,
    fast_mode: bool,
    replay_safe: bool,
    finish_reason: types.ProviderFinishReason,
    semantic_attempts: usize,
    unsafe_no_retry_reason: ?types.RouteRecoveryUnsafeReason = null,
    provider_failure_detail: ?[]const u8 = null,
};

/// Ordered text emitted by the agent runtime. Payloads are borrowed for the
/// duration of the callback.
pub const TextEmission = union(enum) {
    assistant_started,
    assistant_source: []const u8,
    assistant_rendered: []const u8,
    assistant_restarted: []const u8,
    operational: []const u8,
};

/// Accent colors for diff add/remove markers. Named fields so the two styles
/// cannot be swapped silently at a call site. Empty means the neutral accent.
pub const DiffMarkerStyles = struct {
    added: []const u8 = "",
    removed: []const u8 = "",
};

pub const AgentRuntimeDeps = struct {
    ctx: *anyopaque,
    /// Optional per-prompt owned result, reset by processAgentPrompt.
    turn_capture: ?*@import("turn_capture.zig").TurnCapture = null,
    locale: i18n.Locale = .en,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    flush_assistant_stream_per_content_chunk: bool = false,
    render_assistant_text: bool = true,
    cooperative_transport_pulse: ?agent_stream_provider.CooperativePulse = null,
    tool_registry: tool_dispatch.Registry = .{},
    /// Returns the active machine's display without capturing a screenshot.
    active_computer_display: ?*const fn (ctx: *anyopaque, alloc: Allocator) anyerror!?computer_protocol.Display = null,
    context_registry: ?context_contract.Registry = null,
    context_enabled: bool = false,
    live_tool_authority: ?LiveToolAuthorityProvider = null,
    /// Samples host-owned root permission mode at an action boundary.
    snapshot_root_permission_mode: ?*const fn (ctx: *anyopaque) PermissionMode = null,
    tool_activity_recorder: ?ToolActivityRecorder = null,
    finalize_turn: *const fn (ctx: *anyopaque, turn_id: u64, outcome: types.TurnPresentationOutcome, disposition: ?types.ProviderCompletionDisposition) anyerror!void = acknowledgePromptFinalization,
    /// Classifies one observed input boundary. Continued text is arena-owned;
    /// root steering is external-user authority, child steering is parent guidance.
    /// Follow-ups are returned only at finalizing, after pending steering, and
    /// join the same turn as plain user input. Handoff leaves the prompt host-owned.
    take_steering_boundary: ?*const fn (
        ctx: *anyopaque,
        arena: Allocator,
        turn_id: u64,
        kind: worker_runtime.SteeringBoundaryKind,
    ) anyerror!worker_runtime.SteeringBoundaryResult = null,
    release_agent_terminal_lease: *const fn (ctx: *anyopaque, session_id: []const u8) anyerror!void = terminalLeaseCleanupUnavailable,
    prepare_parent_turn_context: ?*const fn (ctx: *anyopaque, arena: Allocator) anyerror!?PreparedParentTurnContext = null,
    acknowledge_parent_turn_context: ?*const fn (ctx: *anyopaque, arena: Allocator, acknowledgements: []const ParentTurnDeliveryAck) void = null,
    /// The planner checklist for the live turn, allocated in `arena`, saved
    /// with the finished turn. Null hook or result: no checklist.
    turn_checklist: ?*const fn (ctx: *anyopaque, arena: Allocator, turn_id: u64) anyerror!?types.TurnChecklist = null,
    append_runtime_context: *const fn (ctx: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) anyerror!void,
    /// Volatile per-turn runtime context block (date, git, cwd, stale-shell
    /// note) that the orchestrator stamps onto the durable user turn when it
    /// changes, instead of the provider instructions. Null or a null result
    /// means no turn context.
    turn_runtime_context: ?*const fn (ctx: *anyopaque, arena: Allocator) anyerror!?[]const u8 = null,
    append_static_context: ?*const fn (ctx: *anyopaque, arena: Allocator, project_context: ?[]const u8, messages: *std.ArrayList(ChatMessage)) anyerror!void = null,
    /// Optional read-only counterpart for root request capture. Any model-visible
    /// change reminders belong to the isolated request agent, not the host root.
    capture_static_context: ?*const fn (ctx: *anyopaque, arena: Allocator, project_context: ?[]const u8, messages: *std.ArrayList(ChatMessage), capture_agent: *@import("agent.zig").Agent) anyerror!void = null,
    validate_tool_call: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall) anyerror!ToolCallValidationResult = null,
    snapshot_mcp_definition: ?*const fn (*anyopaque, Allocator, []const u8, types.McpToolBinding) anyerror!@import("../../tooling/tool_mcp_runtime.zig").DefinitionSnapshot = null,
    prepare_skill_call: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, locations: ?*const skill_contract.Locations) anyerror!skill_contract.CallPreparation = null,
    check_tool_availability: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall) anyerror!?[]const u8 = null,
    request_tool_permission: *const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?LiveToolAuthority, revalidation: ?tool_contracts.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) anyerror!command_admission.PermissionOutcome,
    /// Admission consumes `prepared`; callers must not retry the same value through the raw callback.
    request_prepared_file_mutation_permission: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) anyerror!command_admission.PermissionOutcome = null,
    resolve_tool_action_display_target: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall) anyerror!?[]const u8 = null,
    resolve_tool_action_reflow_target: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall) anyerror!?[]const u8 = null,
    describe_tool_action: *const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) anyerror![]const u8,
    describe_tool_action_completed: *const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) anyerror![]const u8,
    describe_tool_action_denied: *const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) anyerror![]const u8,
    permission_target_for_call: *const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) anyerror![]const u8,
    execute_tool_call: *const fn (ctx: *anyopaque, request: ToolExecutionRequest) anyerror!ToolExecutionResult,
    /// Read-only, fail-closed admission; must never prompt, review, or grant.
    allows_speculation: ?*const fn (ctx: *anyopaque, request: ToolExecutionRequest) bool = null,
    /// Publishes a substituted result via the real host path without dispatching again.
    publish_speculation_hit: ?*const fn (ctx: *anyopaque, request: ToolExecutionRequest) anyerror!ToolExecutionResult = null,
    publish_committed_file_handoff: *const fn (ctx: *anyopaque, handoff: file_mutation.CommittedFileHandoff) tool_contracts.SecondaryPublicationReport,
    publish_deferred_tool_completion: ?*const fn (ctx: *anyopaque, completion: DeferredToolCompletion) TransportPublicationOutcome = null,
    propagate_history_turn: *const fn (ctx: *anyopaque, turn: HistoryTurn) anyerror!void,
    commit_context_compaction: ?ContextCompactionCommitEffect = null,
    compaction_activity: ?CompactionActivityEffect = null,
    /// Call-scoped output for the exact error returned through compaction, never retained.
    compaction_failure: ?*?compaction_activity.ErrorProvenance = null,
    recovery_checkpoint: ?RecoveryCheckpointEffect = null,
    propagate_grant: *const fn (ctx: *anyopaque, tool_name: []const u8, target_path: []const u8) anyerror!void,
    push_event: *const fn (ctx: *anyopaque, event: WorkerEvent) anyerror!void,
    push_text: *const fn (ctx: *anyopaque, emission: TextEmission) anyerror!void,
    push_reasoning_delta: ?*const fn (ctx: *anyopaque, delta: []const u8) anyerror!void = null,
    push_tool_lifecycle: *const fn (ctx: *anyopaque, event: types.ToolLifecycleEvent) anyerror!void = discardToolLifecycle,
    push_visual_stream: ?*const fn (ctx: *anyopaque, event: VisualStreamEvent) anyerror!void = null,
    push_diff_block: *const fn (ctx: *anyopaque, payload: DiffEntryPayload) anyerror!void,
    push_system_notice: *const fn (ctx: *anyopaque, text: []const u8) anyerror!void,
    push_interactive_notice: ?*const fn (ctx: *anyopaque, notice: types.SemanticNotice) anyerror!void = null,
    /// Source-limit notices use a session-scoped deduplicating path when the
    /// host provides one; ordinary system notices remain unaffected.
    push_context_notice: ?*const fn (ctx: *anyopaque, text: []const u8) anyerror!void = null,
    /// Both typed callbacks borrow their records until return. Deduplicate discovery
    /// by canonical_text, then render human bytes with the host's presentation locale.
    push_skill_discovery_notice: ?*const fn (ctx: *anyopaque, notice: skill_contract.DiscoveryNotice) anyerror!void = null,
    push_skill_load_notice: ?*const fn (ctx: *anyopaque, notice: skill_contract.ExplicitLoadNotice) anyerror!void = null,
    push_route_recovery_status: *const fn (ctx: *anyopaque, status: types.RouteRecoveryStatus) anyerror!void = discardRouteRecoveryStatus,
    /// A turn that can never recover hands the user's prompt back to the
    /// composer so nothing typed is lost. Null: host keeps the prompt as-is.
    restore_failed_prompt: ?*const fn (ctx: *anyopaque, prompt: []const u8) anyerror!void = null,
    push_command_output_complete: *const fn (ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) anyerror!void,
    /// Publishes the failure to the caller and optionally returns sanitized,
    /// locale-independent transcript text allocated in the turn arena.
    push_http_error: *const fn (ctx: *anyopaque, arena: Allocator, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource, request_path: ?[]const u8) anyerror!?@import("../../i18n/localized_text.zig").LocalizedText,
    request_route_recovery: ?*const fn (ctx: *anyopaque, arena: Allocator, request: RouteRecoveryRequest) anyerror!RouteRecoveryDecision = null,
    available_model_capabilities: *const fn (ctx: *anyopaque, model: []const u8) model_capabilities.Capabilities = localAvailableModelCapabilities,
    resolve_model_capabilities: *const fn (ctx: *anyopaque, arena: Allocator, model: []const u8) anyerror!model_capabilities.Capabilities = localModelCapabilities,
    /// Clean-context read-only closeout counterexample audit hook.
    run_closeout_audit: ?*const fn (ctx: *anyopaque, arena: Allocator, request: closeout_gate.AuditRequest) anyerror!closeout_gate.Verdict = null,
    /// Reports that the model catalog is known to be failed or unreachable, so
    /// capability drops are provenance-attributed instead of silent. Null means
    /// the host cannot tell, and capability drops stay quiet.
    model_catalog_unavailable: ?*const fn (ctx: *anyopaque) bool = null,
    format_tool_execution_error: *const fn (ctx: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) anyerror![]const u8,
    record_tool_call_rejected: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, model_output: []const u8, command_result_json: ?[]const u8) anyerror!void = null,
    /// Records a call that reached the tool's own preflight/content checks and
    /// failed them (never denied, never fully executed its effect). Kept
    /// distinct from record_tool_call_rejected so diagnostics do not report
    /// content failures as permission rejections.
    record_tool_call_failed: ?*const fn (ctx: *anyopaque, arena: Allocator, call: ToolCall, model_output: []const u8, command_result_json: ?[]const u8) anyerror!void = null,
    report_usage: ?*const fn (ctx: *anyopaque, usage: types.Usage) void = null,
    report_inner_tool_usage: ?*const fn (ctx: *anyopaque, tool_name: []const u8, usage: types.ToolUsage) void = null,
    usage: ?*session_usage.Usage = null,
    usage_allocator: Allocator = std.heap.c_allocator,
    usage_origin: session_usage.FeatureOrigin = .general,
    // Accent for the +N / -N counts in a committed file's status line.
    // Captured by value at construction; that is safe only while the marker
    // colors never change after startup (they are theme-independent).
    diff_marker_styles: DiffMarkerStyles = .{},

    pub fn pushContextNotice(self: *const AgentRuntimeDeps, text: []const u8) !void {
        if (self.push_context_notice) |push| return push(self.ctx, text);
        return self.push_system_notice(self.ctx, text);
    }

    pub fn pushSkillDiscoveryNotice(self: *const AgentRuntimeDeps, notice: skill_contract.DiscoveryNotice, telemetry_ctx: telemetry.Context) !void {
        if (self.push_skill_discovery_notice) |push| return push(self.ctx, notice);
        if (self.locale == .en) return self.pushContextNotice(notice.canonical_text);
        const body = try skill_presentation.renderDiscoveryNotice(std.heap.c_allocator, self.locale, notice, telemetry_ctx);
        defer std.heap.c_allocator.free(body);
        try self.pushContextNotice(body);
    }

    pub fn pushSkillLoadNotice(self: *const AgentRuntimeDeps, notice: skill_contract.ExplicitLoadNotice) !void {
        if (self.push_skill_load_notice) |push| return push(self.ctx, notice);
        const push = self.push_interactive_notice orelse return;
        if (notice.details) |details| try push(self.ctx, .{ .topic = "skills", .tone = .warning, .body = details, .visibility = .full_only });
        try push(self.ctx, .{ .topic = "", .tone = if (notice.failed == 0) .neutral else .warning, .body = notice.summary });
    }
};

fn terminalLeaseCleanupUnavailable(_: *anyopaque, _: []const u8) !void {
    return error.TerminalLeaseCleanupUnavailable;
}
