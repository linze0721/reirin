const std = @import("std");
const mem_utils = @import("../../shared/mem_utils.zig");
const managed_execution = @import("../../execution/managed_execution.zig");
const config_runtime = @import("../../config/config_runtime.zig");
const io_mod = @import("../../shared/io.zig");
const host_target = @import("../../hosts/target.zig");
const jsonrpc = @import("../../shared/jsonrpc.zig");
const acp_types = @import("types.zig");
const sessions = @import("sessions.zig");
const prompt_handler = @import("prompt.zig");
const prompt_test_controls = @import("prompt_test_controls.zig");
const startup_config = @import("startup_config.zig");
const app_runtime_setup = @import("../../app/app_runtime_setup.zig");
const builtin_skills = @import("../../../builtins/skills.zig");
const builtin_tools = @import("../../../builtins/tools.zig");
const credentials = @import("../../auth/credentials.zig");
const secret = @import("../../auth/secret.zig");
const auth_runtime = @import("../../auth/auth_runtime.zig");
const model_provider = @import("../../config/model_provider.zig");
const telemetry = @import("../../telemetry/telemetry.zig");
const gateway_provider = @import("../../providers/gateway_provider.zig");
const model_catalog = @import("../../providers/model_catalog.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const hooks = @import("../../hooks/hooks.zig");
const mcp_runtime = @import("../../mcp/mcp_runtime.zig");
const mode_registry = @import("../../modes/mode_registry.zig");
const skill_runtime = @import("../../skills/skill_runtime.zig");
const session_codec = @import("../../session/session_codec.zig");
const session_store = @import("../../session/session_store.zig");
const session_runtime = @import("../../session/session.zig");
const worker_runtime = @import("../../agent/worker_runtime.zig");
const terminal_client_runtime = @import("../../terminal/client.zig");
const computer_machines = @import("../../computer/machines.zig");
const computer_runtime = @import("../../computer/runtime.zig");
const subagent_tool_host = @import("../../subagent/tool_host.zig");
const subagent_authority = @import("../../subagent/authority.zig");
const types = @import("../../shared/types.zig");
const output_style = @import("../../config/output_style.zig");
const i18n = @import("../../i18n/i18n.zig");
const context_contract = @import("../../workspace/context_contract.zig");
const workspace_access = @import("../../workspace/workspace_access.zig");
const web_fetch_runtime = @import("../../tooling/web_fetch_runtime.zig");
const web_search_runtime = @import("../../tooling/web_search_runtime.zig");
const elicitation = @import("../../mcp/elicitation.zig");
const tool_mcp_runtime = @import("../../tooling/tool_mcp_runtime.zig");
const permissions = @import("../../permissions/permissions.zig");
const host_tool_runtime = @import("../../tooling/host_tool_runtime.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_set = @import("../../tooling/tool_set.zig");
const agent_checkpoint = @import("../../agent/runtime/checkpoint.zig");
const libreirin_steering = @import("libreirin_steering.zig");
const orchestration = @import("orchestration.zig");
const turn_capture = @import("../../agent/runtime/turn_capture.zig");
const committed_files = @import("../../tooling/committed_files.zig");
const session_host = @import("../../host/session_host.zig");
const interaction_broker = @import("../../host/interactions.zig");
const session_environment = @import("../../host/environment.zig");
const background_runtime = @import("../../host/background.zig");
const side_services = @import("side_services.zig");

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;
const writeJsonStr = jsonrpc.writeJsonStr;
const legacy_url_completion_timeout_ms: i64 = 10 * 60 * 1000;

const SessionTargetDecision = enum {
    exact,
    missing,
    inactive,
    mismatch,
};

fn decideSessionTarget(active_session_id: ?[]const u8, supplied: ?std.json.Value) SessionTargetDecision {
    const active = active_session_id orelse return .inactive;
    const value = supplied orelse return .missing;
    if (value != .string or value.string.len == 0) return .missing;
    return if (std.mem.eql(u8, active, value.string)) .exact else .mismatch;
}

pub const Config = @import("config.zig").Config;

pub const OutboundKind = enum {
    permission,
    elicitation,
    host_tool,
};

pub const OutboundResponse = struct {
    result_json: ?[]u8 = null,
    error_json: ?[]u8 = null,
    cancelled: bool = false,

    pub fn deinit(self: *OutboundResponse, alloc: Allocator) void {
        if (self.result_json) |value| mem_utils.free(alloc, value);
        if (self.error_json) |value| mem_utils.free(alloc, value);
        self.* = undefined;
    }
};

pub const OutboundTarget = struct {
    connection_id: u64,
    /// Borrowed until the originating prompt joins; never copy a writer mutex.
    writer: *jsonrpc.Writer,
};

const PendingOutbound = struct {
    kind: OutboundKind,
    target: ?OutboundTarget = null,
    response: ?OutboundResponse = null,
};

const max_pending_outbound = 32;

const PendingLegacyUrl = struct {
    server_name: []u8,
    source_id: []u8,
    acp_id: []u8,
    session_id: []u8,
    tool_call_id: []u8,
    binding: elicitation.Binding,
    accepted: bool = false,
    completed: bool = false,

    fn deinit(self: *PendingLegacyUrl, alloc: Allocator) void {
        mem_utils.free(alloc, self.server_name);
        mem_utils.free(alloc, self.source_id);
        mem_utils.free(alloc, self.acp_id);
        mem_utils.free(alloc, self.session_id);
        mem_utils.free(alloc, self.tool_call_id);
        self.* = undefined;
    }
};

/// Connection negotiation is captured by value at admission, not session state.
pub const ClientCapabilities = struct {
    fs_read: bool = false,
    fs_write: bool = false,
    terminal: bool = false,
    elicitation: elicitation.Capabilities = .{},
    orchestration: bool = false,
    visuals: bool = false,
    kitty_graphics: bool = false,
    sixel: bool = false,

    pub fn fromRuntime(state: *const ServerState) ClientCapabilities {
        return .{
            .fs_read = state.client_fs_read,
            .fs_write = state.client_fs_write,
            .terminal = state.client_terminal,
            .elicitation = state.client_elicitation,
            .orchestration = state.orchestration,
            .visuals = state.client_visuals,
            .kitty_graphics = state.client_kitty_graphics,
            .sixel = state.client_sixel,
        };
    }
};

pub const ActivePrompt = struct {
    state: *ServerState,
    alloc: Allocator,
    msg: jsonrpc.Message,
    /// Mode and permission policy captured when the prompt was dispatched.
    /// Mid-turn mode changes apply to the next prompt, never the running one.
    mode: []const u8,
    permission_mode: types.PermissionMode,
    client_capabilities: ClientCapabilities = .{},
    limits: orchestration.Limits = .{},
    received_ms: i64,
    capture: turn_capture.TurnCapture,
    committed: committed_files.Ledger = .{},
    deadline_state: std.atomic.Value(u8) = .init(0),
    thread: if (host_target.is_wasm) void else std.Thread = if (host_target.is_wasm) {} else undefined,
    reapable: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    admission_rejection: ?jsonrpc.RpcError = null,
    root: ?*background_runtime.Root = null,
    changed_files: [][]u8 = &.{},
    response_writer: ?jsonrpc.Writer = null,
    sender_context: ?*anyopaque = null,
    connection_id: ?u64 = null,
    /// Submission ownership is independent of ACP response routing. Native
    /// draft roots have an origin but publish through session events.
    origin_connection_id: ?u64 = null,
    submitted_draft: ?@import("../../host/drafts.zig").Snapshot = null,
    prepared_input: ?prompt_handler.ParsedPromptInput = null,
    prepared_image_catalog: ?[]types.ImageAttachment = null,
    prepared_context: ?context_contract.GatheredContextSnapshot = null,
    /// Staged before durable draft consumption and retained across all rich
    /// same-owner prompts. Abort and final execution each release it once.
    workspace_writer: ?@import("../../workspace/workspace_coordination.zig").Lease = null,
    workspace_prepared: bool = false,
    workspace_capture_failure: ?anyerror = null,
};

pub const ServerState = struct {
    configured_providers: @import("../../config/configured_provider.zig").Registry = .{},
    alloc: Allocator,
    cfg: Config,
    writer: jsonrpc.Writer,
    initialized: bool = false,
    /// Borrowed output; the caller owns any diagnostic transferred on rejection.
    startup_config_diagnostic: ?*?config_runtime.ConfigDiagnostic = null,
    client_fs_read: bool = false,
    client_fs_write: bool = false,
    client_terminal: bool = false,
    client_elicitation: elicitation.Capabilities = .{},
    orchestration: bool = false,
    client_visuals: bool = false,
    client_kitty_graphics: bool = false,
    client_sixel: bool = false,
    workspace_root: []u8 = &.{},
    workspace_access: workspace_access.WorkspaceAccess = .{},
    api_key: []u8 = &.{},
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]u8 = null,
    selected_model: []u8 = &.{},
    provider: model_provider.ProviderId = .unselected,
    configured_model: []u8 = &.{},
    process_model_override: bool = false,
    process_provider_override: bool = false,
    permission_mode: types.PermissionMode = .ask,
    permission_rules: types.PermissionRuleSet = .{},
    agent_step_limit: usize = 0,
    max_tool_result_bytes: usize = 64 * 1024,
    context_limits: config_runtime.context_limits.Values = .{},
    fast_mode: bool = false,
    effort: types.ReasoningEffort = .auto,
    output_style: output_style.Style = .result_first,
    output_style_explicit: bool = false,
    language: i18n.Language = .auto,
    locale: i18n.Locale = .en,
    compaction_strategy: config_runtime.compaction_strategy.Strategy = .summary,
    auto_compaction: bool = true,
    compaction_trigger_k: ?u32 = null,
    snapcompact_overflow: config_runtime.snapcompact_overflow.Policy = .summarize,
    tool_call_mode: config_runtime.tool_call_mode.Mode = .native,
    computer_use: bool = false,
    computer_virtual_desktop: bool = false,
    update_check: bool = true,
    /// Profile `session_search`; feature services resolve it live.
    session_search: bool = false,
    /// Profile `architecture`; opt-in gateway architecture/impact reports.
    architecture: bool = false,
    /// Profile `shinu`; opt-in gateway isolated remote VM tool.
    shinu: bool = false,
    computer_native_tools: config_runtime.computer_native_tools.ComputerNativeTools = .off,
    code_language: config_runtime.code_language.Language = .javascript,
    speculation: bool = true,
    cot_review: bool = false,
    /// Profile `progress_tracker`; background async progress tracker side agent.
    progress_tracker: bool = false,
    /// Live reviewer source: carries `review_engine` and the one cloud
    /// fallback notice per session; its model path falls back to the
    /// session provider's reviewer.
    review_model: @import("../../providers/provider_set.zig").ReviewModel = .{},
    context_enabled: bool = true,
    model_requests_blocked: bool = false,
    notifications: @import("../../notifications/notification_contract.zig").Preferences = .{},
    file_snapshots: bool = false,
    workspace_capture: @import("workspace_capture.zig").Service = .{},
    side_services: side_services.Service = .{},
    cooperative_transport_context: ?*anyopaque = null,
    cooperative_transport_pulse_fn: ?*const fn (*anyopaque) anyerror!void = null,
    active_session: ?session_host.State = null,
    /// In-process host admission retains the original storage failure, not an ACP display string.
    last_session_restore_error: ?anyerror = null,
    active_prompt: ?*ActivePrompt = null,
    subagent_authority_mutex: std.Io.Mutex = .init,
    skills: skill_runtime.Runtime = .{},
    context_snapshot: context_contract.GatheredContextSnapshot = .{},
    worker: worker_runtime.WorkerRuntime = .{},
    terminal_client: terminal_client_runtime.Runtime = .{},
    managed_executions: ?*managed_execution.SharedRuntime = null,
    subagent_store: ?session_store.Store = null,
    /// Dispatch-owned readers: child_snapshot, block_detail, command usage,
    /// cancellation and initialization. Prompt/tool contexts and background
    /// bindings borrow for the joined root lifetime. Maintenance liveness,
    /// children/crew and checkpoint probes use SessionHost.withSubagentHost.
    dispatch_subagent_host: ?*subagent_tool_host.Runtime = null,
    capability_resolver: gateway_provider.CapabilityResolver = .{},
    model_cache: ?@import("model_cache.zig").Runtime = null,
    mcp_catalog_baseline: @import("../../mcp/model_catalog.zig").Baseline = .{},
    terminate_connection: bool = false,
    web_fetch_runtime: web_fetch_runtime.Runtime = web_fetch_runtime.Runtime.init(.{}),
    web_search_runtime: web_search_runtime.Runtime = web_search_runtime.Runtime.init(.{}),
    lifecycle_runtime: hooks.Runtime = hooks.Runtime.init(std.heap.c_allocator),
    lifecycle_view: hooks.RuntimeView = hooks.RuntimeView.empty(),
    host_tools: host_tool_runtime.Runtime = .{},
    host_instructions: []u8 = &.{},
    composed_host_tools: []tool_dispatch.Tool = &.{},
    composed_host_tool_order: [][]const u8 = &.{},
    outbound_mutex: std.Io.Mutex = .init,
    outbound_cond: std.Io.Condition = .init,
    next_outbound_request_id: u64 = 1,
    /// Registry-owned sequence prevents cross-session response id collisions.
    outbound_request_ids: ?*std.atomic.Value(u64) = null,
    pending_outbound: std.AutoHashMapUnmanaged(u64, PendingOutbound) = .empty,
    legacy_url_mutex: std.Io.Mutex = .init,
    pending_legacy_urls: std.ArrayListUnmanaged(PendingLegacyUrl) = .empty,
    interaction_broker: ?*interaction_broker.Broker = null,
    environment: ?*const session_environment.Environment = null,
    output_context: ?*anyopaque = null,
    output_event_fn: ?*const fn (*anyopaque, worker_runtime.WorkerEvent) anyerror!void = null,
    command_host: ?*session_host.SessionHost = null,
    change_tracker: ?*@import("../../workspace/change_tracker.zig").ChangeTracker = null,
    host_turn_id: ?u64 = null,
    output_finished_fn: ?*const fn (*anyopaque, ?u64) void = null,

    pub fn ensureManagedExecutions(self: *ServerState) !void {
        if (self.managed_executions != null) return;
        self.managed_executions = try managed_execution.SharedRuntime.create(self.alloc);
    }

    pub fn managedExecutions(self: *ServerState) *managed_execution.Runtime {
        return &self.managed_executions.?.runtime;
    }

    pub fn deinit(self: *ServerState) void {
        if (comptime !host_target.is_wasm) self.side_services.requestStop();
        reapActivePrompt(self, true);
        if (comptime !host_target.is_wasm) self.side_services.deinit();
        if (comptime !host_target.is_wasm) {
            if (self.model_cache) |*cache| cache.deinit();
            self.model_cache = null;
        }
        if (comptime !host_target.is_wasm) self.workspace_capture.deinit(self.alloc);
        if (self.managed_executions) |shared| shared.release();
        self.managed_executions = null;
        self.mcp_catalog_baseline.deinit(self.alloc);
        self.terminal_client.deinit();
        closeActiveSession(self) catch |err| {
            telemetry.log(
                .err,
                "session",
                .{},
                "failed to flush ACP session usage during shutdown err={s}",
                .{@errorName(err)},
            );
        };
        self.workspace_access.deinit(self.alloc);
        if (self.workspace_root.len > 0) mem_utils.free(self.alloc, self.workspace_root);
        if (self.api_key.len > 0) secret.zeroAndFree(self.alloc, self.api_key);
        if (self.account_id) |account_id| mem_utils.free(self.alloc, account_id);
        if (self.selected_model.len > 0) mem_utils.free(self.alloc, self.selected_model);
        if (self.configured_model.len > 0) mem_utils.free(self.alloc, self.configured_model);
        self.permission_rules.deinit(self.alloc);
        self.skills.deinit(self.alloc);
        self.context_snapshot.deinit(self.alloc);
        self.worker.deinit(std.heap.c_allocator);
        self.web_fetch_runtime.deinit(self.alloc);
        self.lifecycle_runtime.deinit();
        self.host_tools.deinit();
        if (self.composed_host_tools.len > 0) self.alloc.free(self.composed_host_tools);
        if (self.composed_host_tool_order.len > 0) self.alloc.free(self.composed_host_tool_order);
        if (self.host_instructions.len > 0) mem_utils.free(self.alloc, self.host_instructions);
        self.capability_resolver.deinit(self.alloc);
        var pending = self.pending_outbound.valueIterator();
        while (pending.next()) |entry| {
            if (entry.response) |*response| response.deinit(self.alloc);
        }
        self.pending_outbound.deinit(self.alloc);
        clearPendingLegacyUrls(self);
        self.pending_legacy_urls.deinit(self.alloc);
        self.configured_providers.deinit(self.alloc);
    }
};

/// Transfers credential storage after the caller has stopped its prior borrowers.
pub fn adoptServerCredential(state: *ServerState, credential: *credentials.Credential) void {
    if (state.active_session) |*active| active.api_key = &.{};
    if (state.api_key.len > 0) secret.zeroAndFree(state.alloc, state.api_key);
    if (state.account_id) |account_id| state.alloc.free(account_id);

    state.api_key = credential.token;
    credential.token = &.{};
    state.credential_source = credential.source;
    state.account_id = credential.account_id;
    credential.account_id = null;
    if (state.active_session) |*active| {
        active.api_key = state.api_key;
        active.credential_source = state.credential_source;
        active.account_id = state.account_id;
        if (comptime !host_target.is_wasm) {
            active.session_rt.usage.clearReconciliationCredential();
        }
    }
}

/// Drops the process credential after the caller has stopped its prior
/// borrowers, so a route without its own credential never borrows another's.
pub fn releaseServerCredential(state: *ServerState) void {
    if (state.active_session) |*active| {
        active.api_key = &.{};
        active.credential_source = null;
        active.account_id = null;
    }
    if (state.api_key.len > 0) secret.zeroAndFree(state.alloc, state.api_key);
    if (state.account_id) |account_id| state.alloc.free(account_id);
    state.api_key = &.{};
    state.credential_source = null;
    state.account_id = null;
}

/// Ensures the process and active ACP session use a credential authorized for
/// the final model route. Returns false when that route has no credential.
pub fn selectCredentialForProvider(
    state: *ServerState,
    provider: model_provider.ProviderId,
) !bool {
    if (state.cfg.auth_mode == .host_managed) {
        state.credential_source = .host_managed;
        state.account_id = null;
        if (state.active_session) |*active| {
            active.credential_source = .host_managed;
            active.api_key = &.{};
            active.account_id = null;
        }
        return true;
    }
    var prepared = prepareCredentialForProvider(state, provider) catch |err| {
        if (err == error.ProviderCredentialUnavailable) return false;
        return err;
    };
    defer if (prepared) |*credential| credential.deinit(state.alloc);
    if (prepared) |*credential| adoptServerCredential(state, credential);
    return true;
}

/// Stages authorization without changing any in-flight credential storage.
/// Configured credentials are re-read from the profile store for each route
/// change. The caller owns a non-null credential.
pub fn prepareCredentialForProvider(state: *ServerState, provider: model_provider.ProviderId) !?credentials.Credential {
    if (state.cfg.auth_mode == .host_managed) return null;
    if (state.cfg.startup_snapshot != null) {
        // Rebuilt ACP admission retains INITIALIZE's provider policy through
        // restore; credentials come from the requesting client's profile.
        const resolution = credentials.resolveFromRegistry(state.alloc, state.configured_providers, provider) catch |err| {
            if (err == error.OutOfMemory) return err;
            return auth_runtime.preparationError(auth_runtime.classifyCredentialFailure(.configured, err)) orelse error.ProviderCredentialUnavailable;
        };
        if (resolution.failure) |failure| {
            return auth_runtime.preparationError(auth_runtime.classifyCredentialFailure(failure.source, failure.err)) orelse error.ProviderCredentialUnavailable;
        }
        return resolution.credential orelse error.ProviderCredentialUnavailable;
    }
    return (try auth_runtime.prepareCredential(state.alloc, provider)) orelse
        error.ProviderCredentialUnavailable;
}

/// Captures only this root's model metadata, without allocation, provider I/O,
/// or retaining slices into a catalog that another selection can invalidate.
pub fn availableRootModelCapabilities(state: *ServerState, provider: model_provider.ProviderId, model: []const u8) model_capabilities.Capabilities {
    const bundle = state.cfg.provider_set.select(provider);
    var capabilities = state.capability_resolver.available(model, bundle.fallbackModelCapabilities(model));
    if (state.model_cache) |*cache| if (cache.metadataForModel(model)) |metadata| {
        capabilities = model_capabilities.mergeCapabilities(capabilities, metadata);
    };
    return capabilities;
}
/// Creates only host-owned state; relay sessions stay lazy until an action.
pub fn configureComputerRuntime(state: *ServerState) !bool {
    if (!state.computer_use) return false;
    const active = if (state.active_session) |*session| session else return false;
    if (active.writable) |*writable| {
        if (writable.external_prompt_origin == .persistent_child) return false;
    }
    if (comptime host_target.is_wasm) return true;
    if (active.computer_runtime != null) return true;
    const runtime = try state.alloc.create(computer_runtime.Runtime);
    runtime.* = computer_runtime.Runtime.init(state.alloc, .{
        .virtual_desktop = state.computer_virtual_desktop,
        .allow_local = @import("builtin").os.tag == .linux or @import("builtin").os.tag == .macos,
    });
    active.computer_runtime = runtime;
    return true;
}

/// Hook invocations from a daemon-hosted session carry main's TUI scope;
/// plain ACP sessions keep the ACP scope.
pub fn hookScopeKind(state: *const ServerState) hooks.ScopeKind {
    return if (state.cfg.interactive_admission) .interactive else .acp;
}

fn postTurnEndComputer(raw: *anyopaque, input: hooks.PostTurnEndInput) hooks.HandlerError!void {
    if (comptime host_target.is_wasm) return;
    switch (input.invocation.scope.kind) {
        .acp, .interactive => {},
        .ask, .subagent => return,
    }
    const state: *ServerState = @ptrCast(@alignCast(raw));
    const active = if (state.active_session) |*session| session else return;
    const session_id = input.invocation.scope.session_id orelse return;
    if (!std.mem.eql(u8, session_id, active.session_id)) return;
    const turn_id = input.invocation.turn_id orelse return;
    if (active.computer_runtime) |runtime| runtime.releaseAllForTurn(turn_id);
}

pub fn releaseActiveSession(state: *ServerState) !void {
    clearPendingLegacyUrls(state);
    if (comptime !host_target.is_wasm) state.workspace_capture.wait();
    const active = if (state.active_session) |*session| session else return;
    disableSubagentHost(state);
    if (comptime !host_target.is_wasm) {
        if (active.computer_runtime) |runtime| runtime.shutdown();
    }
    if (comptime !host_target.is_wasm) {
        active.session_rt.usage.cancelReconciliation();
        active.session_rt.usage.finishProfilePublicationsBeforeShutdown();
        flushActiveSessionUsage(state) catch |err| {
            active.session_rt.usage.clearReconciliationCredential();
            return err;
        };
        active.session_rt.usage.configurePublicationSink(null);
        active.session_rt.usage.configureCheckpointSink(null);
    }
    destroyActiveSession(state);
}

/// All borrowers have joined after a failed terminal write. Preserve the last
/// durable checkpoint and release its lease without another persistence attempt.
pub fn abandonActiveSession(state: *ServerState) void {
    clearPendingLegacyUrls(state);
    if (comptime !host_target.is_wasm) state.workspace_capture.wait();
    const active = if (state.active_session) |*session| session else return;
    disableSubagentHost(state);
    if (comptime !host_target.is_wasm) {
        if (active.computer_runtime) |runtime| runtime.shutdown();
        active.session_rt.usage.cancelReconciliation();
        active.session_rt.usage.finishProfilePublicationsBeforeShutdown();
        active.session_rt.usage.configurePublicationSink(null);
        active.session_rt.usage.configureCheckpointSink(null);
    }
    destroyActiveSession(state);
}

fn closeActiveSession(state: *ServerState) !void {
    if (comptime !host_target.is_wasm) state.workspace_capture.wait();
    const active = if (state.active_session) |*session| session else return;
    disableSubagentHost(state);
    if (comptime !host_target.is_wasm) {
        if (active.computer_runtime) |runtime| runtime.shutdown();
    }
    if (comptime !host_target.is_wasm) {
        active.session_rt.usage.cancelReconciliation();
        active.session_rt.usage.finishProfilePublicationsBeforeShutdown();
        flushActiveSessionUsage(state) catch |err| {
            destroyActiveSession(state);
            return err;
        };
        active.session_rt.usage.configurePublicationSink(null);
        active.session_rt.usage.configureCheckpointSink(null);
    }
    destroyActiveSession(state);
}

fn destroyActiveSession(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    state.mcp_catalog_baseline.deinit(state.alloc);
    if (comptime !host_target.is_wasm) {
        if (active.computer_runtime) |runtime| {
            runtime.deinit();
            state.alloc.destroy(runtime);
        }
    }
    if (active.title_task) |task| {
        telemetry.event(.info, "session", "title_generation_dropped", .{}, "reason=session_release", .{});
        task.destroy();
    }
    state.alloc.free(active.session_id);
    state.review_model.resetSession();
    state.alloc.free(active.model);
    active.steering.deinit(state.alloc);
    types.freePermissionGrantSlice(state.alloc, active.session_grants);
    if (comptime !host_target.is_wasm) {
        if (active.mcp) |runtime| {
            runtime.retireAndWait();
            if (runtime.process_exiting.load(.acquire)) runtime.deinitForProcessExit() else runtime.deinit();
            state.alloc.destroy(runtime);
        }
    }
    active.session_rt.deinit(state.alloc);
    if (active.writable) |*writable| writable.deinit(state.alloc);
    if (active.store) |*store| store.deinit(state.alloc);
    if (active.wasm_state) |*wasm_state| wasm_state.deinit(state.alloc);
    if (active.wasm_revision) |revision| state.alloc.free(revision);
    state.active_session = null;
}

pub fn enableSubagentHost(state: *ServerState) void {
    disableSubagentHost(state);
    const active = if (state.active_session) |*session| session else return;
    if (active.writable == null) return;
    state.subagent_store = session_store.Store.init(state.alloc, state.workspace_root) catch |err| {
        telemetry.log(.warn, "acp", .{}, "subagent host store unavailable session={s} err={s}", .{ active.session_id, @errorName(err) });
        return;
    };
    const child_host = subagent_tool_host.Runtime.create(
        state.alloc,
        &state.subagent_store.?,
        active.session_id,
        .{ .context = state, .resolve_fn = resolveSubagentAuthority },
        .{
            .context = state,
            .run_fn = prompt_handler.runSubagentChild,
            .status_observer = if (state.command_host) |host| .{ .ctx = host, .notify_fn = session_host.SessionHost.requestMaintenanceFromContext } else null,
            .ui_notifications = false,
        },
    ) catch |err| {
        telemetry.log(.warn, "acp", .{}, "subagent host unavailable session={s} err={s}", .{ active.session_id, @errorName(err) });
        state.subagent_store.?.deinit(state.alloc);
        state.subagent_store = null;
        return;
    };
    if (state.command_host) |host| host.publishSubagentHost(child_host) else state.dispatch_subagent_host = child_host;
}

fn resolveSubagentAuthority(
    raw: ?*anyopaque,
    alloc: Allocator,
    root_id: []const u8,
) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
    const state: *ServerState = @ptrCast(@alignCast(raw.?));
    const active = if (state.active_session) |*value| value else return error.HostAuthorityUnavailable;
    if (!std.mem.eql(u8, active.session_id, root_id)) {
        return error.HostAuthorityUnavailable;
    }
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    const integrations = if (active.mcp) |mcp|
        mcp.snapshotToolNames(alloc, active.permission_rules)
    else
        alloc.alloc([]u8, 0);
    const owned_integrations = integrations catch return error.OutOfMemory;
    defer {
        for (owned_integrations) |name| mem_utils.free(alloc, name);
        mem_utils.free(alloc, owned_integrations);
    }
    var mcp_view = if (active.mcp) |mcp|
        try mcp.snapshotAccessView(
            alloc,
            root_id,
            root_id,
            active.permission_rules,
            state.cfg.mode_registry.toolAllowed(builtin_tools.advertisement_set, active.mode, "mcp_features") and
                !permissions.rulesDenyAllTargetsForTool(active.permission_rules, "mcp_features"),
        )
    else
        null;
    defer if (mcp_view) |*view| view.deinit(alloc);
    var permission_state = active.session_rt.snapshotPermissionState(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.HostAuthorityUnavailable,
    };
    defer permission_state.deinit(alloc);
    return subagent_tool_host.captureHostAuthorityWithMcpView(
        alloc,
        .{
            .tool_set = builtin_tools.advertisement_set,
            .mode = .{
                .active = .{
                    .registry = state.cfg.mode_registry,
                    .id = active.mode,
                },
            },
        },
        owned_integrations,
        active.permission_rules,
        active.session_grants,
        permission_state,
        if (mcp_view) |*view| view else null,
    );
}

pub fn disableSubagentHost(state: *ServerState) void {
    const retiring = if (state.command_host) |host| retiring: {
        host.assertSubagentRootsJoined();
        break :retiring host.detachSubagentHost();
    } else retiring: {
        const child = state.dispatch_subagent_host;
        state.dispatch_subagent_host = null;
        break :retiring child;
    };
    // Keep the backing store stable until retired workers have joined.
    if (retiring) |host| host.deinit();
    if (state.subagent_store) |*store| {
        store.deinit(state.alloc);
        state.subagent_store = null;
    }
}

fn flushActiveSessionUsage(state: *ServerState) !void {
    const active = if (state.active_session) |*session| session else return;
    const writable = if (active.writable) |*value| value else return;
    if (!active.session_rt.usage.isDirty()) return;

    const usage_snapshot = try active.session_rt.usage.snapshot(state.alloc);
    defer {
        var owned = usage_snapshot;
        owned.deinit(state.alloc);
    }
    const store = if (active.store) |*value|
        value
    else
        return error.SessionPersistenceUnavailable;
    const recovery_checkpoint = try store.prepareUsageRecoveryCheckpoint(
        state.alloc,
        writable,
        usage_snapshot,
    );
    _ = try writable.appendEvent(
        state.alloc,
        .{ .usage_checkpointed = .{ .usage = usage_snapshot } },
        recovery_checkpoint.timestamp_ms,
    );
    try store.finishUsageRecoveryCheckpoint(
        writable.active_id,
        recovery_checkpoint,
    );
    active.session_rt.usage.markClean(usage_snapshot);
}

/// Construct first, then prepareRuntime at its stable session-owned address.
pub fn runtimeState(alloc: Allocator, cfg: Config, writer: jsonrpc.Writer) ServerState {
    return .{
        .alloc = alloc,
        .cfg = cfg,
        .writer = writer,
        .web_search_runtime = web_search_runtime.Runtime.init(.{ .provider = null }),
        .terminal_client = terminal_client_runtime.Runtime.init(cfg.process_provider),
        .lifecycle_runtime = hooks.Runtime.init(alloc),
    };
}

pub fn prepareRuntime(state: *ServerState) !void {
    try state.ensureManagedExecutions();
    if (comptime !host_target.is_wasm) {
        if (!state.cfg.minimal_kernel) try state.side_services.registerLifecycle(&state.lifecycle_runtime);
    }
    try state.lifecycle_runtime.registerPostTurnEnd(.{
        .name = "reirin.computer.release_all",
        .ctx = state,
        .run = postTurnEndComputer,
    });
    state.lifecycle_view = state.lifecycle_runtime.freeze();
}

pub fn promptRunning(state: *const ServerState) bool {
    const active = state.active_prompt orelse return false;
    return !active.reapable.load(.acquire);
}

pub fn cancelRuntime(state: *ServerState) void {
    handleCancel(state, true);
}

pub fn reapRuntime(state: *ServerState) void {
    reapActivePrompt(state, false);
    if (state.command_host) |host| host.reapCompletedRoots();
}

pub fn emitOutput(state: *ServerState, event: worker_runtime.WorkerEvent) !void {
    if (state.output_event_fn) |callback| try callback(state.output_context.?, event);
}

fn parsePermissionDecision(root: std.json.Value) ?types.ToolPermissionDecision {
    if (root != .object) return null;
    const outcome = root.object.get("outcome") orelse return null;
    if (outcome != .object) return null;
    const kind = outcome.object.get("outcome") orelse return null;
    if (kind != .string) return null;
    if (std.mem.eql(u8, kind.string, "cancelled")) return .deny;
    if (!std.mem.eql(u8, kind.string, "selected")) return null;
    const option = outcome.object.get("optionId") orelse return null;
    if (option != .string) return null;
    if (std.mem.eql(u8, option.string, "allow_once")) return .once;
    if (std.mem.eql(u8, option.string, "allow_always")) return .always;
    if (std.mem.eql(u8, option.string, "reject_once")) return .deny;
    return null;
}

pub fn beginOutboundRequest(state: *ServerState, kind: OutboundKind, target: ?OutboundTarget) !?u64 {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    if (state.pending_outbound.count() >= max_pending_outbound) return null;
    const id = if (state.outbound_request_ids) |ids| ids.fetchAdd(1, .monotonic) else state.next_outbound_request_id;
    if (id > @as(u64, @intCast(std.math.maxInt(i64)))) return null;
    if (state.outbound_request_ids == null) state.next_outbound_request_id += 1;
    try state.pending_outbound.put(state.alloc, id, .{ .kind = kind, .target = target });
    return id;
}

pub fn awaitOutboundResponse(state: *ServerState, id: u64, kind: OutboundKind) ?OutboundResponse {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    while (true) {
        const pending = state.pending_outbound.getPtr(id) orelse return null;
        if (pending.kind != kind) return null;
        if (pending.response) |response| {
            _ = state.pending_outbound.remove(id);
            return response;
        }
        state.outbound_cond.wait(io_mod.getIo(), &state.outbound_mutex) catch |err| {
            telemetry.log(.warn, "acp", .{}, "outbound response wait failed id={d} err={s}", .{ id, @errorName(err) });
            _ = cancelOutboundRequestLocked(state, id);
        };
    }
}

pub fn cancelOutboundRequest(state: *ServerState, id: u64) void {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    const writer = if (state.pending_outbound.get(id)) |pending| if (pending.target) |target| target.writer else &state.writer else &state.writer;
    const changed = cancelOutboundRequestLocked(state, id);
    state.outbound_mutex.unlock(io_mod.getIo());
    if (changed) publishRequestCancellation(state, id, writer);
}

fn cancelOutboundRequestLocked(state: *ServerState, id: u64) bool {
    const pending = state.pending_outbound.getPtr(id) orelse return false;
    if (pending.response != null) return false;
    pending.response = .{ .cancelled = true };
    state.outbound_cond.broadcast(io_mod.getIo());
    return true;
}

fn cancelPendingOutbound(state: *ServerState, notify_client: bool) void {
    cancelClientOutbound(state, null, notify_client);
}

pub fn cancelClientOutbound(state: *ServerState, connection_id: ?u64, notify_client: bool) void {
    var cancelled_ids: [max_pending_outbound]u64 = undefined;
    var cancelled_writers: [max_pending_outbound]*jsonrpc.Writer = undefined;
    var cancelled_count: usize = 0;
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    var pending = state.pending_outbound.iterator();
    while (pending.next()) |entry| {
        if (entry.value_ptr.response != null) continue;
        if (connection_id) |id| {
            const target = entry.value_ptr.target orelse continue;
            if (target.connection_id != id) continue;
        }
        entry.value_ptr.response = .{ .cancelled = true };
        cancelled_ids[cancelled_count] = entry.key_ptr.*;
        cancelled_writers[cancelled_count] = if (entry.value_ptr.target) |target| target.writer else &state.writer;
        cancelled_count += 1;
    }
    state.outbound_cond.broadcast(io_mod.getIo());
    state.outbound_mutex.unlock(io_mod.getIo());

    if (!notify_client) return;
    for (cancelled_ids[0..cancelled_count], 0..) |id, index| publishRequestCancellation(state, id, cancelled_writers[index]);
}

fn publishRequestCancellation(state: *ServerState, id: u64, writer: *jsonrpc.Writer) void {
    var params: std.Io.Writer.Allocating = .init(state.alloc);
    defer mem_utils.deinitWriter(&params);
    params.writer.print("{{\"requestId\":{d}}}", .{id}) catch |err| {
        telemetry.log(.warn, "acp", .{}, "request cancellation serialization failed id={d} err={s}", .{ id, @errorName(err) });
        return;
    };
    writer.writeNotification(
        state.alloc,
        "$/cancel_request",
        params.writer.buffered(),
    ) catch |err| {
        telemetry.log(.warn, "acp", .{}, "request cancellation publication failed id={d} err={s}", .{ id, @errorName(err) });
    };
}

pub fn reserveLegacyUrl(
    state: *ServerState,
    origin: tool_mcp_runtime.InputOrigin,
    source_id: []const u8,
    acp_id: []const u8,
    session_id: []const u8,
    tool_call_id: []const u8,
) !bool {
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer state.legacy_url_mutex.unlock(io_mod.getIo());
    const now_ms = io_mod.awakeMillis();
    var pending_index: usize = 0;
    while (pending_index < state.pending_legacy_urls.items.len) {
        const pending = &state.pending_legacy_urls.items[pending_index];
        const stale_generation = std.mem.eql(u8, pending.server_name, origin.server_name) and
            (pending.binding.runtime_generation != origin.runtime_generation or
                pending.binding.connection_generation != origin.connection_generation or
                pending.binding.client_generation != origin.client_generation or
                pending.binding.auth_generation != origin.auth_generation);
        if (pending.binding.deadline_ms >= now_ms and !stale_generation) {
            pending_index += 1;
            continue;
        }
        var expired = state.pending_legacy_urls.swapRemove(pending_index);
        expired.deinit(state.alloc);
    }
    if (state.pending_legacy_urls.items.len >= max_pending_outbound) return false;
    for (state.pending_legacy_urls.items) |pending| {
        if (std.mem.eql(u8, pending.server_name, origin.server_name) and
            std.mem.eql(u8, pending.source_id, source_id)) return false;
    }

    const server_name = try state.alloc.dupe(u8, origin.server_name);
    errdefer state.alloc.free(server_name);
    const owned_source_id = try state.alloc.dupe(u8, source_id);
    errdefer state.alloc.free(owned_source_id);
    const owned_acp_id = try state.alloc.dupe(u8, acp_id);
    errdefer state.alloc.free(owned_acp_id);
    const owned_session_id = try state.alloc.dupe(u8, session_id);
    errdefer state.alloc.free(owned_session_id);
    const owned_tool_call_id = try state.alloc.dupe(u8, tool_call_id);
    errdefer state.alloc.free(owned_tool_call_id);
    try state.pending_legacy_urls.append(state.alloc, .{
        .server_name = server_name,
        .source_id = owned_source_id,
        .acp_id = owned_acp_id,
        .session_id = owned_session_id,
        .tool_call_id = owned_tool_call_id,
        .binding = .{
            .server_name = server_name,
            .scope = .{ .acp_session = .{
                .session_id = owned_session_id,
                .tool_call_id = owned_tool_call_id,
            } },
            .runtime_generation = origin.runtime_generation,
            .connection_generation = origin.connection_generation,
            .client_generation = origin.client_generation,
            .catalog_generation = origin.catalog_generation,
            .request_generation = origin.request_generation,
            .auth_generation = origin.auth_generation,
            .deadline_ms = std.math.add(i64, now_ms, legacy_url_completion_timeout_ms) catch
                std.math.maxInt(i64),
        },
    });
    return true;
}

pub fn removeLegacyUrl(
    state: *ServerState,
    acp_id: []const u8,
) void {
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer state.legacy_url_mutex.unlock(io_mod.getIo());
    for (state.pending_legacy_urls.items, 0..) |pending, index| {
        if (!std.mem.eql(u8, pending.acp_id, acp_id)) continue;
        var removed = state.pending_legacy_urls.swapRemove(index);
        removed.deinit(state.alloc);
        return;
    }
}

fn acceptLegacyUrl(
    state: *ServerState,
    origin: tool_mcp_runtime.InputOrigin,
    acp_id: []const u8,
) tool_mcp_runtime.LegacyUrlAcceptTransition {
    var owned_acp_id: ?[]u8 = null;
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    const result = result: for (state.pending_legacy_urls.items, 0..) |*pending, index| {
        if (!std.mem.eql(u8, pending.acp_id, acp_id)) continue;
        if (pending.binding.runtime_generation != origin.runtime_generation or
            pending.binding.connection_generation != origin.connection_generation or
            pending.binding.client_generation != origin.client_generation or
            pending.binding.catalog_generation != origin.catalog_generation or
            pending.binding.request_generation != origin.request_generation or
            pending.binding.auth_generation != origin.auth_generation)
        {
            break :result tool_mcp_runtime.LegacyUrlAcceptTransition.missing;
        }
        pending.accepted = true;
        if (!pending.completed) {
            break :result tool_mcp_runtime.LegacyUrlAcceptTransition.awaiting_completion;
        }
        var removed = state.pending_legacy_urls.swapRemove(index);
        owned_acp_id = removed.acp_id;
        removed.acp_id = &.{};
        removed.deinit(state.alloc);
        break :result tool_mcp_runtime.LegacyUrlAcceptTransition{ .completed = owned_acp_id.? };
    } else tool_mcp_runtime.LegacyUrlAcceptTransition.missing;
    state.legacy_url_mutex.unlock(io_mod.getIo());
    return result;
}

fn clearPendingLegacyUrls(state: *ServerState) void {
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer state.legacy_url_mutex.unlock(io_mod.getIo());
    for (state.pending_legacy_urls.items) |*pending| pending.deinit(state.alloc);
    state.pending_legacy_urls.clearRetainingCapacity();
}

pub fn legacyUrlCompletionSink(state: *ServerState) tool_mcp_runtime.LegacyUrlCompletionSink {
    return .{
        .context = @ptrCast(state),
        .accept = acceptLegacyUrlFromSink,
        .consume = consumeLegacyUrlCompletion,
        .publish = publishLegacyUrlCompletionFromSink,
    };
}

fn acceptLegacyUrlFromSink(
    raw_context: *anyopaque,
    origin: tool_mcp_runtime.InputOrigin,
    acp_id: []const u8,
) tool_mcp_runtime.LegacyUrlAcceptTransition {
    const state: *ServerState = @ptrCast(@alignCast(raw_context));
    return acceptLegacyUrl(state, origin, acp_id);
}

fn consumeLegacyUrlCompletion(
    raw_context: *anyopaque,
    completion: tool_mcp_runtime.LegacyUrlCompletion,
) tool_mcp_runtime.LegacyUrlConsumeTransition {
    const state: *ServerState = @ptrCast(@alignCast(raw_context));
    var acp_id: ?[]u8 = null;
    var matched = false;
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    for (state.pending_legacy_urls.items, 0..) |*pending, index| {
        if (!std.mem.eql(u8, pending.server_name, completion.server_name) or
            !std.mem.eql(u8, pending.source_id, completion.elicitation_id)) continue;
        if (pending.binding.runtime_generation != completion.runtime_generation or
            pending.binding.connection_generation != completion.connection_generation or
            pending.binding.client_generation != completion.client_generation or
            pending.binding.auth_generation != completion.auth_generation) break;
        const transition = elicitation.decideTransition(
            .pending,
            pending.binding,
            .{
                .server_name = completion.server_name,
                .scope = pending.binding.scope,
                .runtime_generation = completion.runtime_generation,
                .connection_generation = completion.connection_generation,
                .client_generation = completion.client_generation,
                .catalog_generation = pending.binding.catalog_generation,
                .request_generation = pending.binding.request_generation,
                .auth_generation = completion.auth_generation,
            },
            io_mod.awakeMillis(),
            true,
        );
        matched = true;
        switch (transition) {
            .consume => {
                if (pending.accepted) {
                    var removed = state.pending_legacy_urls.swapRemove(index);
                    acp_id = removed.acp_id;
                    removed.acp_id = &.{};
                    removed.deinit(state.alloc);
                } else {
                    pending.completed = true;
                }
            },
            .reject => {
                var removed = state.pending_legacy_urls.swapRemove(index);
                removed.deinit(state.alloc);
            },
        }
        break;
    }
    state.legacy_url_mutex.unlock(io_mod.getIo());

    return if (matched)
        .{ .consumed = acp_id }
    else
        .missing;
}

fn publishLegacyUrlCompletionFromSink(raw_context: *anyopaque, id: []u8) void {
    const state: *ServerState = @ptrCast(@alignCast(raw_context));
    publishLegacyUrlCompletion(state, id);
}

fn publishLegacyUrlCompletion(state: *ServerState, id: []u8) void {
    defer state.alloc.free(id);
    var params: std.Io.Writer.Allocating = .init(state.alloc);
    defer mem_utils.deinitWriter(&params);
    params.writer.writeAll("{\"elicitationId\":") catch |err| {
        telemetry.log(.warn, "acp", .{}, "elicitation completion serialization failed err={s}", .{@errorName(err)});
        return;
    };
    std.json.Stringify.value(id, .{}, &params.writer) catch |err| {
        telemetry.log(.warn, "acp", .{}, "elicitation completion serialization failed err={s}", .{@errorName(err)});
        return;
    };
    params.writer.writeByte('}') catch |err| {
        telemetry.log(.warn, "acp", .{}, "elicitation completion serialization failed err={s}", .{@errorName(err)});
        return;
    };
    state.writer.writeNotification(
        state.alloc,
        "elicitation/complete",
        params.writer.buffered(),
    ) catch |err| {
        telemetry.log(.warn, "acp", .{}, "elicitation completion publication failed err={s}", .{@errorName(err)});
    };
}

/// Permission compatibility wrapper over the shared outbound registry.
pub fn beginPermissionRequest(state: *ServerState, target: ?OutboundTarget) ?u64 {
    return beginOutboundRequest(state, .permission, target) catch |err| {
        telemetry.log(.warn, "acp", .{}, "permission request allocation failed err={s}", .{@errorName(err)});
        return null;
    };
}

pub fn awaitPermissionDecision(state: *ServerState, id: u64) types.ToolPermissionDecision {
    var response = awaitOutboundResponse(state, id, .permission) orelse return .deny;
    defer response.deinit(state.alloc);
    if (response.cancelled or response.error_json != null) return .deny;
    const raw = response.result_json orelse return .deny;
    const parsed = std.json.parseFromSlice(std.json.Value, state.alloc, raw, .{}) catch |err| {
        telemetry.log(.warn, "acp", .{}, "permission response parsing failed id={d} err={s}", .{ id, @errorName(err) });
        return .deny;
    };
    defer parsed.deinit();
    return parsePermissionDecision(parsed.value) orelse .deny;
}

fn libreirinSessionId(alloc: Allocator, msg: *const jsonrpc.Message) !std.json.Parsed(std.json.Value) {
    const raw = msg.params_raw orelse return error.InvalidLibreirinParams;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch
        return error.InvalidLibreirinParams;
    if (parsed.value != .object) {
        parsed.deinit();
        return error.InvalidLibreirinParams;
    }
    return parsed;
}

fn activeLibreirinSession(
    state: *ServerState,
    params: std.json.Value,
) ?*session_host.State {
    const session_id = params.object.get("sessionId") orelse return null;
    if (session_id != .string) return null;
    const active = if (state.active_session) |*session| session else return null;
    if (!std.mem.eql(u8, active.session_id, session_id.string)) return null;
    return active;
}

pub fn takeLibreirinSteering(
    state: *ServerState,
    result_alloc: Allocator,
    close_if_empty: bool,
) Allocator.Error![]types.UserTurn {
    const active = if (state.active_session) |*session| session else return &.{};
    return active.steering.takeAll(state.alloc, result_alloc, close_if_empty);
}

pub fn handleKernelCheckpoint(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libreirinSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libreirin checkpoint params",
    });
    defer parsed.deinit();
    const active = activeLibreirinSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libreirin session",
        });
    const bytes = active.session_rt.agent.checkpoint(alloc) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "libreirin checkpoint is unavailable",
        });
    defer mem_utils.free(alloc, bytes);
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
    defer mem_utils.free(alloc, encoded);
    _ = std.base64.standard.Encoder.encode(encoded, bytes);
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&response);
    try response.writer.writeAll("{\"checkpoint\":");
    try std.json.Stringify.value(encoded, .{}, &response.writer);
    try response.writer.writeByte('}');
    try state.writer.writeResponse(alloc, msg.id, response.written());
}

pub fn handleKernelRestore(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libreirinSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libreirin restore params",
    });
    defer parsed.deinit();
    const active = activeLibreirinSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libreirin session",
        });
    const checkpoint = parsed.value.object.get("checkpoint") orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing libreirin checkpoint",
        });
    if (checkpoint != .string) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libreirin checkpoint",
    });
    const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(checkpoint.string) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid libreirin checkpoint",
        });
    if (decoded_len > agent_checkpoint.max_checkpoint_bytes) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "libreirin checkpoint is too large",
        });
    }
    const bytes = try alloc.alloc(u8, decoded_len);
    defer mem_utils.free(alloc, bytes);
    std.base64.standard.Decoder.decode(bytes, checkpoint.string) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid libreirin checkpoint",
        });
    active.session_rt.agent.restoreCheckpoint(alloc, bytes) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid or non-fresh libreirin checkpoint",
        });
    try state.writer.writeResponse(alloc, msg.id, "null");
}

pub fn handleKernelSteer(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libreirinSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libreirin steer params",
    });
    defer parsed.deinit();
    const active = activeLibreirinSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libreirin session",
        });
    const text = parsed.value.object.get("text") orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing steering text",
        });
    if (text != .string) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid steering text",
    });
    active.steering.enqueue(state.alloc, .{ .text = @constCast(text.string) }) catch |err| {
        return state.writer.writeError(alloc, msg.id, .{
            .code = switch (err) {
                error.SteeringQueueFull, error.SteeringNotActive => ErrorCode.invalid_request,
                else => ErrorCode.invalid_params,
            },
            .message = switch (err) {
                error.EmptySteeringMessage => "Steering text cannot be empty",
                error.SteeringMessageTooLarge => "Steering text exceeds the 64 KiB libreirin limit",
                error.SteeringQueueFull => "Steering queue is full",
                error.SteeringNotActive => "No prompt is running",
                error.OutOfMemory => "Failed to queue steering text",
            },
        });
    };
    var update: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&update);
    try update.writer.writeAll("{\"sessionId\":");
    try writeJsonStr(active.session_id, &update.writer);
    try update.writer.writeAll(",\"update\":");
    try acp_types.writeUserMessageChunk(&update.writer, "libreirin-steering", text.string);
    try update.writer.writeByte('}');
    try state.writer.writeNotification(alloc, "session/update", update.written());
    try state.writer.writeResponse(alloc, msg.id, "null");
}

/// Allocates the prompt's request and captures dispatch policy without starting
/// execution. The caller owns the result until the root service accepts it.
pub fn preparePrompt(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message, client_capabilities: ClientCapabilities) !*ActivePrompt {
    const received_ms = if (client_capabilities.orchestration) io_mod.awakeMillis() else 0;
    const session = if (state.active_session) |*active| active else return error.SessionNotFound;
    const limits: orchestration.Limits = if (client_capabilities.orchestration) limits: {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, msg.params_raw orelse return error.InvalidParams, .{});
        defer parsed.deinit();
        break :limits orchestration.parsePromptLimits(parsed.value, true) catch return error.InvalidOrchestrationLimits;
    } else .{};
    const active = try alloc.create(ActivePrompt);
    errdefer alloc.destroy(active);
    active.* = .{
        .state = state,
        .alloc = alloc,
        .msg = try cloneMessage(alloc, msg),
        .mode = session.mode,
        .permission_mode = session.permission_mode,
        .client_capabilities = client_capabilities,
        .limits = limits,
        .received_ms = received_ms,
        .capture = turn_capture.TurnCapture.init(alloc),
    };
    return active;
}

pub fn startPrompt(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message, client_capabilities: ClientCapabilities) !void {
    if (!try requireActiveSessionTarget(state, alloc, msg)) return;
    const active = preparePrompt(state, alloc, msg, client_capabilities) catch |err| switch (err) {
        error.InvalidOrchestrationLimits => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid orchestration limits",
        }),
        else => return err,
    };
    errdefer destroyHostedPrompt(active);
    if (state.command_host) |host| {
        host.startAcpPrompt(active) catch |err| {
            const failure = try prompt_handler.hostedInputFailure(err);
            // Rejections still use the ordinary terminal worker/reaper boundary.
            active.admission_rejection = failure.rpc_error;
            if (comptime host_target.is_wasm) {
                promptWorkerMain(active);
                destroyHostedPrompt(active);
            } else {
                state.active_prompt = active;
                errdefer state.active_prompt = null;
                active.thread = try io_mod.spawnThread(.{}, promptWorkerMain, .{active});
            }
        };
        return;
    }

    const session = if (state.active_session) |*value| value else unreachable;
    session.cancel_flag.store(false, .seq_cst);
    if (state.cfg.minimal_kernel) session.steering.open(state.alloc);
    if (comptime host_target.is_wasm) {
        promptWorkerMain(active);
        destroyHostedPrompt(active);
    } else {
        state.active_prompt = active;
        errdefer state.active_prompt = null;
        active.thread = try io_mod.spawnThread(.{}, promptWorkerMain, .{active});
    }
}

fn parsedSessionTargetDecision(state: *const ServerState, root: std.json.Value) SessionTargetDecision {
    const active_id = if (state.active_session) |session| session.session_id else null;
    const supplied = if (root == .object) root.object.get("sessionId") else null;
    return decideSessionTarget(active_id, supplied);
}

fn writeSessionTargetError(
    state: *ServerState,
    alloc: Allocator,
    id: ?jsonrpc.RequestId,
    decision: SessionTargetDecision,
) !void {
    const message: []const u8 = switch (decision) {
        .exact => return,
        .inactive => "No active session",
        .missing => "Missing sessionId",
        .mismatch => "Session is not active",
    };
    try state.writer.writeError(alloc, id, .{
        .code = ErrorCode.invalid_params,
        .message = message,
    });
}

fn requireParsedActiveSessionTarget(
    state: *ServerState,
    alloc: Allocator,
    id: ?jsonrpc.RequestId,
    root: std.json.Value,
) !bool {
    const decision = parsedSessionTargetDecision(state, root);
    if (decision == .exact) return true;
    try writeSessionTargetError(state, alloc, id, decision);
    return false;
}

pub fn requireActiveSessionTarget(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !bool {
    const params = msg.params_raw orelse {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing params",
        });
        return false;
    };
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid params",
        });
        return false;
    };
    defer parsed.deinit();
    return requireParsedActiveSessionTarget(state, alloc, msg.id, parsed.value);
}

pub fn notificationTargetsActiveSession(
    state: *const ServerState,
    alloc: Allocator,
    params: ?[]const u8,
) bool {
    const raw = params orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    const decision = parsedSessionTargetDecision(state, parsed.value);
    if (decision != .exact) {
        telemetry.log(.debug, "acp", .{}, "ignored session notification target reason={s}", .{@tagName(decision)});
        return false;
    }
    return true;
}

const PromptDeadlineEvent = union(enum) { deadline: anyerror!void };

fn waitForPromptDeadline(active: *ActivePrompt, deadline_ms: u64) anyerror!void {
    const elapsed: u64 = @intCast(@max(io_mod.awakeMillis() - active.received_ms, 0));
    if (elapsed < deadline_ms) {
        try io_mod.getIo().sleep(.fromMilliseconds(@intCast(deadline_ms - elapsed)), .awake);
    }
    if (active.deadline_state.cmpxchgStrong(0, 1, .seq_cst, .seq_cst) == null) {
        if (active.root) |root| {
            _ = root.runtime.cancelRoot(root.owner.id);
        } else handleCancel(active.state, true);
    }
}

fn runPromptWithDeadline(active: *ActivePrompt) !prompt_handler.TerminalOutcome {
    var deadline_buffer: [1]PromptDeadlineEvent = undefined;
    var deadline: std.Io.Select(PromptDeadlineEvent) = .init(io_mod.getIo(), &deadline_buffer);
    if (active.limits.deadline_ms) |deadline_ms| {
        try deadline.concurrent(.deadline, waitForPromptDeadline, .{ active, deadline_ms });
    }
    defer {
        _ = active.deadline_state.cmpxchgStrong(0, 2, .seq_cst, .seq_cst);
        while (deadline.cancel()) |_| {}
    }
    return prompt_handler.handlePromptForRoot(
        active.state,
        active.alloc,
        &active.msg,
        active.mode,
        active.permission_mode,
        active.limits.max_steps,
        if (active.client_capabilities.orchestration) &active.capture else null,
        if (active.client_capabilities.orchestration or active.root != null) &active.committed else null,
        active.root,
        active.client_capabilities,
        &active.prepared_input,
    );
}

fn promptWorkerMain(active: *ActivePrompt) void {
    var environment_scope = if (active.state.environment) |environment| environment.bind() else null;
    defer if (environment_scope) |*scope| scope.deinit();
    const outcome: prompt_handler.TerminalOutcome = if (active.admission_rejection) |failure| .{ .rpc_error = failure } else runPromptWithDeadline(active) catch |err| .{
        .rpc_error = .{
            .code = ErrorCode.internal_error,
            .message = @errorName(err),
        },
    };
    if (active.state.active_session) |*session| {
        if (active.state.cfg.minimal_kernel) session.steering.close(active.state.alloc, "turn_finished");
    }
    active.reapable.store(true, .seq_cst);
    publishPromptOutcome(active, outcome) catch |err| {
        telemetry.log(.warn, "acp", .{}, "prompt outcome publication failed err={s}", .{@errorName(err)});
    };
    if (active.state.output_finished_fn) |callback| callback(active.state.output_context.?, null);
    prompt_test_controls.pauseAfterTerminalWrite() catch |err| telemetry.log(.warn, "acp", .{}, "terminal barrier failed err={s}", .{@errorName(err)});
}

/// Run callback owned by the session root service, not the stdio transport.
pub fn runHostedPrompt(raw: *anyopaque, root: *background_runtime.Root) !background_runtime.Result {
    const active: *ActivePrompt = @ptrCast(@alignCast(raw));
    active.root = root;
    defer if (active.state.output_finished_fn) |callback| callback(active.state.output_context.?, root.owner.id);
    defer finishHostedWorkspace(active, root);
    var outcome: prompt_handler.TerminalOutcome = undefined;
    while (true) {
        root.failure_provenance = null;
        active.deadline_state.store(0, .seq_cst);
        outcome = runPromptWithDeadline(active) catch |err| failed: {
            root.publishFailure(err) catch |publish_err| telemetry.log(.err, "host", root.telemetry_context, "root failure publication failed err={s}", .{@errorName(publish_err)});
            break :failed .{ .rpc_error = .{ .code = ErrorCode.internal_error, .message = @errorName(err) } };
        };
        if (root.state.cancel_flag.load(.acquire) or root.owner.worker.interactiveAdmissionSnapshot() == .finalization_failed) break;
        discardPreparedPromptInputs(active);
        const promoted = root.promoteSteering(active) catch |err| {
            root.publishFailure(err) catch |publish_err| telemetry.log(.err, "host", root.telemetry_context, "rich handoff failure publication failed err={s}", .{@errorName(publish_err)});
            outcome = .{ .rpc_error = .{ .code = ErrorCode.internal_error, .message = @errorName(err) } };
            break;
        };
        if (!promoted) break;
        {
            var environment_scope = if (active.state.environment) |environment| environment.bind() else null;
            defer if (environment_scope) |*scope| scope.deinit();
            telemetry.event(.info, "worker", "prompt_steering_consumed", root.telemetry_context, "count={d}", .{@as(usize, 1)});
        }
        root.failure = null;
    }
    active.changed_files = try root.changedFiles(active.alloc);
    finishHostedWorkspace(active, root);
    active.reapable.store(true, .release);
    publishPromptOutcome(active, outcome) catch |err| telemetry.log(.warn, "acp", root.telemetry_context, "prompt outcome publication failed err={s}", .{@errorName(err)});
    prompt_test_controls.pauseAfterTerminalWrite() catch |err| telemetry.log(.warn, "acp", .{}, "terminal barrier failed err={s}", .{@errorName(err)});
    const session = &root.state;
    const history = session.session_rt.agent.history.items;
    const reply: []const u8 = if (history.len != 0 and history[history.len - 1] == .assistant) history[history.len - 1].assistant.assistant else "";
    return .{
        .outcome = if (session.cancel_flag.load(.acquire)) .cancelled else if (root.checkpoint != null) .interrupted else if (outcome == .rpc_error or active.capture.failed or (outcome == .stop_reason and outcome.stop_reason == .refused)) .failed else .completed,
        .reply = reply,
        .changed_files = active.changed_files,
    };
}

fn discardPreparedPromptInputs(active: *ActivePrompt) void {
    if (active.prepared_input) |*input| input.deinit(active.alloc);
    active.prepared_input = null;
    if (active.prepared_image_catalog) |catalog| types.freeImageAttachmentSlice(active.alloc, catalog);
    active.prepared_image_catalog = null;
    if (active.prepared_context) |*context| context.deinit(active.alloc);
    active.prepared_context = null;
}

fn finishHostedWorkspace(active: *ActivePrompt, root: *background_runtime.Root) void {
    if (!active.workspace_prepared) return;
    if (active.workspace_writer) |*lease| lease.release();
    active.workspace_writer = null;
    active.workspace_prepared = false;
    if (comptime !host_target.is_wasm) @import("workspace_capture.zig").after(active.state, &root.state, &root.workspace_capture, root);
}

pub fn destroyHostedPrompt(raw: *anyopaque) void {
    const active: *ActivePrompt = @ptrCast(@alignCast(raw));
    if (active.state.managed_executions) |managed| managed.runtime.rebind_output_context(active, null);
    jsonrpc.freeMessage(active.alloc, &active.msg);
    active.capture.deinit();
    if (active.submitted_draft) |*draft| draft.deinit();
    discardPreparedPromptInputs(active);
    if (active.workspace_writer) |*lease| lease.release();
    active.workspace_writer = null;
    active.committed.deinit(active.alloc);
    for (active.changed_files) |path| active.alloc.free(path);
    if (active.changed_files.len != 0) active.alloc.free(active.changed_files);
    active.alloc.destroy(active);
}

fn publishPromptOutcome(active: *ActivePrompt, outcome: prompt_handler.TerminalOutcome) !void {
    const writer = if (active.response_writer) |*response_writer| response_writer else &active.state.writer;
    const failed = outcome == .rpc_error or active.capture.failed;
    if (outcome == .rpc_error and
        (!active.client_capabilities.orchestration or outcome.rpc_error.code == ErrorCode.invalid_params or
            outcome.rpc_error.code == ErrorCode.invalid_request))
    {
        return writer.writeError(active.alloc, active.msg.id, outcome.rpc_error);
    }
    const session = if (active.root) |root| &root.state else if (active.state.active_session) |*value| value else return error.NoActiveSession;
    const reason: acp_types.StopReason = switch (outcome) {
        .stop_reason => |reason| reason,
        .rpc_error => if (session.cancel_flag.load(.seq_cst)) .cancelled else .end_turn,
    };
    const changed_files = if (active.client_capabilities.orchestration)
        if (active.root != null) active.changed_files else try active.committed.workspaceRelativeSnapshot(active.alloc, session.workspace_root)
    else
        &.{};
    defer if (active.client_capabilities.orchestration and active.root == null) {
        for (changed_files) |path| active.alloc.free(path);
        active.alloc.free(changed_files);
    };
    const result: ?orchestration.Result = if (active.client_capabilities.orchestration) .{
        .session_id = session.session_id,
        .outcome = orchestration.resolveOutcome(.{
            .finished = active.capture.finish != null,
            .deadline = active.deadline_state.load(.seq_cst) == 1,
            .cancelled = session.cancel_flag.load(.seq_cst),
            .step_limit = active.capture.step_limit,
            .failed = failed,
        }),
        .finish = active.capture.finish,
        .final_text = active.capture.final_text,
        .steps = active.capture.steps,
        .tool_calls = active.capture.tool_calls,
        .changed_files = changed_files,
    } else null;
    var response: std.Io.Writer.Allocating = .init(active.alloc);
    defer mem_utils.deinitWriter(&response);
    const usage: types.Usage = if (!active.client_capabilities.orchestration or active.capture.started)
        session.session_rt.agent.turn_usage
    else
        .{};
    try acp_types.writePromptResponseWithOrchestration(&response.writer, reason, usage, result);
    try writer.writeResponse(active.alloc, active.msg.id, response.writer.buffered());
}

pub fn reapActivePrompt(state: *ServerState, wait: bool) void {
    if (!host_target.is_wasm) {
        const active = state.active_prompt orelse return;
        if (!wait and !active.reapable.load(.seq_cst)) return;
        prompt_test_controls.noteReapBeforeJoin();
        active.thread.join();
        jsonrpc.freeMessage(active.alloc, &active.msg);
        active.capture.deinit();
        active.committed.deinit(active.alloc);
        active.alloc.destroy(active);
        state.active_prompt = null;
    }
}

fn cloneMessage(alloc: Allocator, msg: *const jsonrpc.Message) !jsonrpc.Message {
    var copy = jsonrpc.Message{
        .method = try mem_utils.dupe(alloc, msg.method),
    };
    errdefer jsonrpc.freeMessage(alloc, &copy);
    if (msg.params_raw) |params| copy.params_raw = try mem_utils.dupe(alloc, params);
    if (msg.id) |id| {
        copy.id = switch (id) {
            .integer => |value| .{ .integer = value },
            .string => |value| .{ .string = try mem_utils.dupe(alloc, value) },
            .null => .null,
        };
    }
    return copy;
}

fn loadConfiguredStartupState(state: *const ServerState, alloc: Allocator) !startup_config.StartupState {
    if (state.cfg.startup_snapshot) |snapshot| {
        var startup = try snapshot.dupe(alloc);
        errdefer startup.deinit(alloc);
        const workspace_root = try io_mod.realpathAlloc(alloc, state.cfg.workspace_root_override orelse snapshot.workspace_root);
        mem_utils.free(alloc, startup.workspace_root);
        startup.workspace_root = workspace_root;
        return startup;
    }

    if (state.cfg.minimal_kernel) {
        // A browser workspace has one embedding-owned root. Client cwd is not
        // authority to resolve permissions or format results against another.
        const workspace_root = if (state.cfg.browser_terminal and state.cfg.workspace_host != null)
            state.cfg.workspace_host.?.info.root()
        else
            state.cfg.workspace_root_override orelse "/";
        var startup = try startup_config.loadLibreirinStartupState(
            alloc,
            workspace_root,
            state.cfg.provider_set.host_settings_json,
            state.cfg.default_agent_step_limit,
        );
        errdefer startup.deinit(alloc);
        // Host settings name the default; a launch or connection model still wins.
        if (state.cfg.model_override orelse state.cfg.launch.model) |raw| {
            const argument = config_runtime.resolveModelArgument(startup.configured_providers, raw);
            if (argument.provider) |provider| startup.provider = provider;
            try startup.applyLaunchModelOverride(alloc, argument.model);
        }
        return startup;
    }
    // `--model provider/model` pins that provider before credentials load.
    return startup_config.loadSessionStartupState(alloc, .{
        .workspace_root = state.cfg.workspace_root_override orelse ".",
        .home_dir = if (state.cfg.workspace_root_override != null) state.cfg.home_override else null,
        .default_agent_step_limit = state.cfg.default_agent_step_limit,
        .auth_mode = state.cfg.auth_mode,
        .provider_override = state.cfg.launch.provider,
        .model_override = state.cfg.model_override orelse state.cfg.launch.model,
        .interactive = interactiveAdmission(state),
        .environment = if (state.environment) |environment| environment.map() else null,
        .config_diagnostic = state.startup_config_diagnostic,
    });
}
/// Live metadata-aware operations may use a native session broker even when a
/// plain ACP client originally opened that session with strict startup policy.
pub fn supportsNativeAdmission(state: *const ServerState) bool {
    return !host_target.is_wasm and !state.cfg.minimal_kernel and state.cfg.auth_mode == .local and state.command_host != null;
}

/// Only the current create/load operation decides whether startup may defer.
pub fn interactiveAdmission(state: *const ServerState) bool {
    return state.cfg.interactive_admission and supportsNativeAdmission(state);
}

/// Plain ACP initialization validates its captured profile before any session
/// writer or product startup worker exists. Metadata-aware clients admit later.
pub fn validateAcpStartup(alloc: Allocator, cfg: Config, environment: *const std.process.Environ.Map, locale: i18n.Locale, retained: *?startup_config.StartupState) !?InitializationRejection {
    retained.* = null;
    var startup = startup_config.loadSessionStartupState(alloc, .{
        .workspace_root = cfg.workspace_root_override orelse ".",
        .home_dir = cfg.home_override,
        .default_agent_step_limit = cfg.default_agent_step_limit,
        .auth_mode = cfg.auth_mode,
        .provider_override = cfg.launch.provider,
        .model_override = cfg.model_override orelse cfg.launch.model,
        .environment = environment,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        // ACP clients cannot type /provider; name the settings file instead.
        error.NoProviderConfigured, error.ConfiguredModelNotSelected => return .{ .rpc_error = .{
            .code = ErrorCode.invalid_request,
            .message = credentials.missing_credential_message,
        } },
        else => return try startupRejection(alloc, locale, "repair_settings"),
    };
    defer startup.deinit(alloc);
    if (cfg.auth_mode == .local and startup.credential == null) return try startupRejection(alloc, locale, "missing_configured_credential");
    retained.* = startup;
    startup = .{ .agent_step_limit = startup.agent_step_limit };
    return null;
}

fn startupRejection(alloc: Allocator, locale: i18n.Locale, id: []const u8) !InitializationRejection {
    const text = @import("../../i18n/localized_text.zig").text(.app_auth, id);
    const message = try text.render(alloc, locale);
    return .{ .rpc_error = .{ .code = ErrorCode.invalid_request, .message = message }, .owned_message = message };
}

const root_control_tools = [_]tool_dispatch.Tool{
    builtin_tools.finish,
};
const root_control_tool_names = [_][]const u8{"finish"};

pub fn configureHostToolSet(state: *ServerState) !void {
    if (state.composed_host_tools.len > 0) state.alloc.free(state.composed_host_tools);
    if (state.composed_host_tool_order.len > 0) state.alloc.free(state.composed_host_tool_order);
    state.composed_host_tools = &.{};
    state.composed_host_tool_order = &.{};
    if (state.host_tools.tools.len == 0) return;
    const control_count: usize = if (state.orchestration) 1 else 0;
    const tools = try state.alloc.alloc(tool_dispatch.Tool, state.host_tools.tools.len + control_count);
    errdefer state.alloc.free(tools);
    const order = try state.alloc.alloc([]const u8, state.host_tools.order.len + control_count);
    @memcpy(tools[0..state.host_tools.tools.len], state.host_tools.tools);
    @memcpy(order[0..state.host_tools.order.len], state.host_tools.order);
    if (control_count > 0) {
        @memcpy(tools[state.host_tools.tools.len..], root_control_tools[0..control_count]);
        @memcpy(order[state.host_tools.order.len..], root_control_tool_names[0..control_count]);
    }
    state.composed_host_tools = tools;
    state.composed_host_tool_order = order;
}

pub fn hostToolSet(state: *const ServerState, orchestration_enabled: bool) tool_set.ToolSet {
    if (state.composed_host_tools.len > 0) return .{
        .registry = .{ .tools = state.composed_host_tools },
        .order = state.composed_host_tool_order,
        // Host tools keep their own mutability; only reirin's control tools are read-only.
        .read_only_tool_names = state.composed_host_tool_order[state.host_tools.order.len..],
    };
    const control_count: usize = if (orchestration_enabled) 1 else 0;
    return .{
        .registry = .{ .tools = root_control_tools[0..control_count] },
        .order = root_control_tool_names[0..control_count],
        .read_only_tool_names = root_control_tool_names[0..control_count],
    };
}

/// Applies a host-supplied reasoning effort override to sessions created after
/// initialize. A non-default effort must be one of the selected model's
/// advertised efforts whenever the catalog resolves; a catalog outage leaves
/// the override in place, matching turn-time capability fallback. Returns
/// a rejection when the override is unavailable.
fn applyEffortOverride(state: *ServerState, effort: types.ReasoningEffort) !?InitializationRejection {
    const alloc = state.alloc;
    state.effort = effort;
    if (effort.isDefault()) return null;

    const bundle = state.cfg.provider_set.select(state.provider);
    const fallback = bundle.fallbackModelCapabilities(state.selected_model);
    var capabilities: model_capabilities.Capabilities = undefined;
    if (state.cfg.minimal_kernel and state.capability_resolver.state == .idle) {
        // libreirin cores skip the startup catalog resolve; explicit effort and
        // fast overrides are the creation-time consumers that need it.
        const catalog_provider = bundle.model_catalog orelse return null;
        var catalog_cancel_flag = std.atomic.Value(bool).init(false);
        capabilities = try state.capability_resolver.resolve(alloc, catalog_provider, .{
            .access = if (state.cfg.auth_mode == .host_managed)
                .host_managed
            else
                credentials.catalogAccessForCredential(state.credential_source, state.api_key),
            .endpoint = state.cfg.gateway_models_path,
            .cancel_flag = &catalog_cancel_flag,
        }, state.selected_model, fallback);
    } else {
        capabilities = state.capability_resolver.available(state.selected_model, fallback);
    }
    // A failed catalog lookup cannot name the supported set; the turn-time
    // capability check remains the backstop.
    if (state.capability_resolver.state == .failed) return null;

    const rejection = effortOverrideRejection(alloc, capabilities, effort, state.selected_model) catch {
        return .{ .rpc_error = .{
            .code = ErrorCode.internal_error,
            .message = "Failed to validate reasoning effort",
        } };
    };
    if (rejection) |message| {
        return .{
            .rpc_error = .{ .code = ErrorCode.invalid_params, .message = message },
            .owned_message = message,
        };
    }
    return null;
}

/// Pure decision for a host-supplied effort override: returns an owned
/// rejection message naming the model's advertised efforts, or null when the
/// effort is usable. Caller frees the returned slice.
fn effortOverrideRejection(
    alloc: Allocator,
    capabilities: model_capabilities.Capabilities,
    effort: types.ReasoningEffort,
    model: []const u8,
) Allocator.Error!?[]u8 {
    if (model_capabilities.reasoningEffortSupported(capabilities, effort)) return null;
    if (capabilities.reasoning_efforts.len == 0) {
        return try mem_utils.dupe(alloc, "Reasoning effort is unavailable for the active model");
    }
    var set: std.ArrayList(u8) = .empty;
    defer set.deinit(alloc);
    for (capabilities.reasoning_efforts.slice(), 0..) |option, index| {
        if (index > 0) try set.appendSlice(alloc, ", ");
        try set.appendSlice(alloc, option.label());
    }
    return try std.fmt.allocPrint(
        alloc,
        "Reasoning effort \"{s}\" is not available for model \"{s}\" (available: {s})",
        .{ effort.label(), model, set.items },
    );
}

/// Applies a host-supplied fast-lane override to sessions created after
/// initialize. Enabling fast mode requires the selected model to offer a fast
/// path whenever the catalog resolves; a catalog outage leaves the override in
/// place, matching turn-time capability fallback. Disabling is always
/// accepted. Returns a rejection when the override is unavailable.
fn applyFastOverride(state: *ServerState, fast: bool) !?InitializationRejection {
    const alloc = state.alloc;
    state.fast_mode = fast;
    if (!fast) return null;

    const bundle = state.cfg.provider_set.select(state.provider);
    const fallback = bundle.fallbackModelCapabilities(state.selected_model);
    var capabilities: model_capabilities.Capabilities = undefined;
    if (state.cfg.minimal_kernel and state.capability_resolver.state == .idle) {
        // Shares the effort override's one-shot catalog resolve: creation is
        // the only point that can reject before any turn runs.
        const catalog_provider = bundle.model_catalog orelse return null;
        var catalog_cancel_flag = std.atomic.Value(bool).init(false);
        capabilities = try state.capability_resolver.resolve(alloc, catalog_provider, .{
            .access = if (state.cfg.auth_mode == .host_managed)
                .host_managed
            else
                credentials.catalogAccessForCredential(state.credential_source, state.api_key),
            .endpoint = state.cfg.gateway_models_path,
            .cancel_flag = &catalog_cancel_flag,
        }, state.selected_model, fallback);
    } else {
        capabilities = state.capability_resolver.available(state.selected_model, fallback);
    }
    // A failed catalog lookup cannot confirm a fast path; the turn-time
    // capability gate remains the backstop.
    if (state.capability_resolver.state == .failed) return null;

    const rejection = fastOverrideRejection(alloc, capabilities, state.selected_model) catch {
        return .{ .rpc_error = .{
            .code = ErrorCode.internal_error,
            .message = "Failed to validate fast mode",
        } };
    };
    if (rejection) |message| {
        return .{
            .rpc_error = .{ .code = ErrorCode.invalid_params, .message = message },
            .owned_message = message,
        };
    }
    return null;
}

/// Pure decision for a host-supplied fast override: returns an owned rejection
/// message naming the model, or null when the model offers a fast path. An
/// intrinsically fast model already satisfies the request. Caller frees the
/// returned slice.
fn fastOverrideRejection(
    alloc: Allocator,
    capabilities: model_capabilities.Capabilities,
    model: []const u8,
) Allocator.Error!?[]u8 {
    if (capabilities.supports_fast_mode or capabilities.intrinsic_fast) return null;
    return try std.fmt.allocPrint(alloc, "Fast mode is not available for model \"{s}\"", .{model});
}

pub fn handleCancel(state: *ServerState, notify_client: bool) void {
    if (state.command_host) |host| host.cancelForegroundRoot();
    if (state.active_session) |*session| {
        telemetry.event(.info, "interrupt", "cancel_requested", .{}, "source=acp active_tool_known=false", .{});
        session.cancel_flag.store(true, .seq_cst);
        if (state.cfg.minimal_kernel) session.steering.close(state.alloc, "cancelled");
    }
    cancelPendingOutbound(state, notify_client);
    clearPendingLegacyUrls(state);
}

pub fn cancelAndReapActivePrompt(state: *ServerState) void {
    handleCancel(state, true);
    if (state.command_host) |host| host.joinCancelledForegroundRoot();
    reapActivePrompt(state, true);
}

pub fn handleCloseSession(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid params",
        });
    defer parsed.deinit();
    const requested_id = if (parsed.value == .object)
        if (parsed.value.object.get("sessionId")) |value|
            if (value == .string and value.string.len > 0) value.string else null
        else
            null
    else
        null;
    const session_id = requested_id orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing sessionId",
        });
    const active = if (state.active_session) |*session| session else return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Session is not active",
    });
    if (!std.mem.eql(u8, active.session_id, session_id)) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Session is not active",
        });
    }

    cancelAndReapActivePrompt(state);
    closeActiveSession(state) catch |err| {
        telemetry.log(
            .err,
            "session",
            .{},
            "failed to flush ACP session usage during close session_id={s} err={s}",
            .{ session_id, @errorName(err) },
        );
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to close session cleanly",
        });
    };
    try state.writer.writeResponse(alloc, msg.id, "{}");
}

pub fn handleSetConfigOption(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Params must be object" });
    if (!try requireParsedActiveSessionTarget(state, alloc, msg.id, root)) return;

    const config_id = blk: {
        if (root.object.get("configId")) |v| {
            if (v == .string) break :blk v.string;
        }
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing configId" });
    };

    const value = blk: {
        if (root.object.get("value")) |v| {
            if (v == .string) break :blk v.string;
        }
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing value" });
    };

    if (std.mem.eql(u8, config_id, "model")) {
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        // A `provider/model` value naming another configured provider
        // switches the session to it; any other value is a model ID.
        const argument = config_runtime.resolveModelArgument(state.configured_providers, value);
        if (argument.provider) |target| if (!target.eql(session.provider)) {
            if (try switchActiveSessionProvider(state, alloc, session, target, argument.model, null)) |rpc_error| {
                return state.writer.writeError(alloc, msg.id, rpc_error);
            }
            if (state.cfg.browser_terminal) @import("../restricted.zig").persistAccepted("model", session.model);
            return writeConfigOptionsResponse(state, alloc, msg);
        };
        const model_value = argument.model;
        session_codec.validateModelPreference(model_value) catch
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid session model",
            });
        if (comptime !host_target.is_wasm) {
            if (!try selectCredentialForProvider(state, session.provider)) {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = credentials.missing_configured_credential_message,
                });
            }
        }
        if (host_target.is_wasm and session.writable == null) {
            const next_model = mem_utils.dupe(alloc, model_value) catch
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.internal_error,
                    .message = "Failed to update session model",
                });
            const previous_model = session.model;
            session.model = next_model;
            sessions.commitWasmSession(alloc, session) catch {
                session.model = previous_model;
                mem_utils.free(alloc, next_model);
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.internal_error,
                    .message = "Failed to persist session model",
                });
            };
            mem_utils.free(alloc, previous_model);
        } else {
            const persistence_error = commitActiveSessionModel(state, alloc, session, model_value) catch |err| {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = if (err == error.InvalidDurableField) ErrorCode.invalid_params else ErrorCode.internal_error,
                    .message = if (err == error.InvalidDurableField) "Invalid session model" else "Failed to persist session model",
                });
            };
            if (persistence_error != null) return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = "Failed to persist session model",
            });
        }
    } else if (std.mem.eql(u8, config_id, "provider")) {
        const parsed_provider = model_provider.parse(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid provider",
            });
        const target = parsed_provider.bind(state.configured_providers) catch
            return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Unknown or changed configured provider" });
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        if (!target.eql(session.provider)) {
            if (try switchActiveSessionProvider(state, alloc, session, target, null, null)) |rpc_error| {
                return state.writer.writeError(alloc, msg.id, rpc_error);
            }
        }
    } else if (std.mem.eql(u8, config_id, "mode")) {
        if (state.active_session) |*session| {
            state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
            defer state.subagent_authority_mutex.unlock(io_mod.getIo());
            applySessionMode(state.cfg.mode_registry, session, value);
        }
    } else if (std.mem.eql(u8, config_id, "effort")) {
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        const effort = types.ReasoningEffort.parse(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid reasoning effort",
            });
        const config = sessions.effortConfigState(state) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Reasoning effort is unavailable for the active model",
            });
        if (!sessions.effortSupportedBy(config.efforts, effort)) {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Reasoning effort is not available for the active model",
            });
        }
        commitActiveSessionEffort(alloc, session, effort) catch {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = "Failed to persist session effort",
            });
        };
    }

    if (state.cfg.browser_terminal) if (state.active_session) |active| {
        if (std.mem.eql(u8, config_id, "model")) @import("../restricted.zig").persistAccepted("model", active.model);
        if (std.mem.eql(u8, config_id, "mode") and state.cfg.mode_registry.lookup(value) != null) @import("../restricted.zig").persistAccepted("mode", active.mode);
    };
    return writeConfigOptionsResponse(state, alloc, msg);
}

fn writeConfigOptionsResponse(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    try refreshModelCatalogForOptions(state);
    const current_model = if (state.active_session) |s| s.model else state.selected_model;
    const current_mode: []const u8 = if (state.active_session) |s| s.mode else state.cfg.mode_registry.default_mode_id;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeAll("{\"configOptions\":[");
    if (comptime !host_target.is_wasm) {
        try sessions.writeProviderConfigOption(
            &out.writer,
            state.locale,
            if (state.active_session) |session| session.provider else state.provider,
            state.configured_providers.definitions,
        );
        try out.writer.writeAll(",");
    }
    try sessions.writeModelConfigOption(
        &out.writer,
        state.locale,
        current_model,
        state.capability_resolver.catalogEntries(),
    );
    try out.writer.writeAll(",");
    try sessions.writeModeConfigOption(&out.writer, state.locale, state.cfg.mode_registry, current_mode);
    if (sessions.effortConfigState(state)) |config| {
        try out.writer.writeAll(",");
        try sessions.writeEffortConfigOption(&out.writer, state.locale, config.efforts, config.current);
    }
    try out.writer.writeAll("]}");
    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
}

/// Switches the active session to `target`, discovering and saving a default
/// only when no requested or configured model exists. A rejected switch
/// returns a client-facing error and leaves the session unchanged.
pub fn switchActiveSessionProvider(
    state: *ServerState,
    alloc: Allocator,
    session: *session_host.State,
    target: model_provider.ProviderId,
    requested_model: ?[]const u8,
    prepared_credential: ?*credentials.Credential,
) !?jsonrpc.RpcError {
    if (host_target.is_wasm) {
        return .{ .code = ErrorCode.invalid_request, .message = "Provider switching is unavailable in this WASM runtime" };
    }
    if (requested_model) |model| session_codec.validateModelPreference(model) catch
        return .{ .code = ErrorCode.invalid_params, .message = "Invalid session model" };
    var staged_credential: ?credentials.Credential = if (state.cfg.auth_mode == .host_managed or prepared_credential != null)
        null
    else
        (try auth_runtime.prepareCredential(alloc, target)) orelse
            return .{ .code = ErrorCode.invalid_request, .message = credentials.missing_configured_credential_message };
    defer if (staged_credential) |*credential| credential.deinit(alloc);
    const selected_credential: ?*credentials.Credential = if (prepared_credential) |credential| credential else if (staged_credential) |*credential| credential else null;
    if (selected_credential) |credential| if (!model_provider.authorizesCredential(target, credential.source)) {
        return .{ .code = ErrorCode.invalid_request, .message = "Credential cannot authorize the selected provider" };
    };
    const catalog_provider = state.cfg.provider_set.select(target).model_catalog orelse
        return .{ .code = ErrorCode.invalid_request, .message = "Selected provider is unavailable in this host" };
    const access: credentials.CatalogAccess = if (state.cfg.auth_mode == .host_managed)
        .host_managed
    else
        credentials.catalogAccessForCredential(selected_credential.?.source, selected_credential.?.token);
    var settings = if (state.cfg.home_override) |home|
        try config_runtime.loadMergedSettingsFromHome(alloc, home, state.workspace_root)
    else
        try config_runtime.loadMergedSettings(alloc, state.workspace_root);
    defer settings.deinit(alloc);
    var discovered: ?[]u8 = null;
    defer if (discovered) |model| alloc.free(model);
    const selected_model = requested_model orelse config_runtime.defaultModel(&settings, target) orelse blk: {
        if (state.cfg.auth_mode == .host_managed) return .{ .code = ErrorCode.invalid_request, .message = "Configure a model for the selected provider" };
        const definition = state.configured_providers.get(target.label()) orelse return error.UnknownConfiguredProvider;
        discovered = config_runtime.discoverAndSaveProviderDefault(alloc, definition, state.cfg.home_override orelse io_mod.getenv("HOME")) catch |err| {
            if (err == error.OutOfMemory) return err;
            const detail = @import("../../i18n/messages/app_settings.zig").modelDiscoveryMessage(state.locale, err) orelse "Could not save the provider's default model";
            return .{ .code = ErrorCode.invalid_request, .message = detail };
        };
        break :blk discovered.?;
    };
    // Provider selection is independent of earlier prompt cancellation.
    var catalog_cancel_flag = std.atomic.Value(bool).init(false);
    const fetched = try catalog_provider.fetch(alloc, .{
        .access = access,
        .endpoint = state.cfg.gateway_models_path,
        .cancel_flag = &catalog_cancel_flag,
        .view = .picker,
    });
    var catalog = switch (fetched) {
        .catalog => |catalog| catalog,
        .failure => return .{ .code = ErrorCode.invalid_request, .message = "Failed to load provider model catalog" },
    };
    defer model_catalog.freeModelCatalog(alloc, &catalog);
    const persistence_error = commitActiveSessionProvider(state, alloc, session, target, selected_model) catch
        return .{ .code = ErrorCode.internal_error, .message = "Failed to persist session provider" };
    if (comptime !host_target.is_wasm) {
        if (state.model_cache) |*cache| {
            cache.resetForProviderChange();
            const cache_label = if (state.configured_providers.get(target.label())) |definition| definition.id else session.provider.label();
            cache.adoptSnapshot(access, cache_label, catalog.items) catch |err| telemetry.log(.warn, "catalog", .{}, "optional_cache_adoption_failed reason={s}", .{@errorName(err)});
        }
    }
    state.capability_resolver.adoptOwnedCatalog(alloc, catalog_provider, access, &catalog);
    if (selected_credential) |credential| {
        adoptServerCredential(state, credential);
    } else {
        state.credential_source = .host_managed;
        session.credential_source = .host_managed;
        session.api_key = &.{};
        session.account_id = null;
    }
    if (persistence_error != null) return .{ .code = ErrorCode.internal_error, .message = "Failed to persist session provider" };
    return null;
}

pub fn refreshModelCatalogForOptions(state: *ServerState) !void {
    if (comptime host_target.is_wasm) return;
    if (state.cfg.minimal_kernel) return;
    const active = if (state.active_session) |*session| session else return;
    const provider = state.cfg.provider_set.select(active.provider).model_catalog orelse return;
    std.debug.assert(state.active_prompt == null);
    // Restoring the same session can leave its previous cancellation flag set.
    var cancel_flag = std.atomic.Value(bool).init(false);
    try state.capability_resolver.refreshIfDue(state.alloc, provider, .{
        .access = if (state.cfg.auth_mode == .host_managed)
            .host_managed
        else
            credentials.catalogAccessForCredential(active.credential_source, active.api_key),
        .endpoint = state.cfg.gateway_models_path,
        .cancel_flag = &cancel_flag,
    });
}

/// Applies an explicit persisted model at the host's next-root boundary. Unlike
/// ACP's options response/provider wizard, this does not fetch a model catalog.
/// Configured credential resolution is local; every admitted root owns a copy.
pub fn applyModelPreference(state: *ServerState, provider: model_provider.ProviderId, model: []const u8) !void {
    session_codec.validateModelPreference(model) catch return error.InvalidParams;
    const session = if (state.active_session) |*active| active else return error.SessionNotFound;
    const target = try provider.bind(state.configured_providers);
    const provider_changed = !target.eql(session.provider);
    var credential = try prepareCredentialForProvider(state, target);
    defer if (credential) |*value| value.deinit(state.alloc);
    const persistence_error = try commitActiveSessionProvider(state, state.alloc, session, target, model);
    if (credential) |*value| {
        adoptServerCredential(state, value);
    } else {
        state.credential_source = .host_managed;
        session.credential_source = .host_managed;
        session.api_key = &.{};
        session.account_id = null;
    }
    if (provider_changed) {
        state.capability_resolver.deinit(state.alloc);
        state.capability_resolver = .{};
        if (state.model_cache) |*cache| cache.invalidateProvider();
    }
    if (persistence_error) |err| return err;
}

fn commitActiveSessionProvider(
    state: *ServerState,
    alloc: Allocator,
    session: *session_host.State,
    provider: model_provider.ProviderId,
    model: []const u8,
) !?error{DurableReplacePostRenameFailed} {
    const staged_model = try mem_utils.dupe(alloc, model);
    errdefer mem_utils.free(alloc, staged_model);
    const route_changed = !session.provider.eql(provider) or !std.mem.eql(u8, session.model, model);
    var persistence_error: ?error{DurableReplacePostRenameFailed} = null;
    const initially_memory = session.writable == null;
    if (initially_memory) {
        if (!supportsNativeAdmission(state) or session.store != null) return error.SessionPersistenceUnavailable;
        if (session.deferred_model_persistence) persistence_error = try state.command_host.?.activateModelStorage(provider, model, if (route_changed) false else session.fast_mode);
    }
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (!initially_memory) {
        const writable = &session.writable.?;
        _ = try writable.appendEvent(
            alloc,
            .{ .preferences_changed = .{
                .provider = provider,
                .model = @constCast(model),
                .fast_mode = if (route_changed) false else null,
            } },
            io_mod.milliTimestamp(),
        );
    }
    mem_utils.free(alloc, session.model);
    session.model = staged_model;
    session.provider = provider;
    if (route_changed) session.fast_mode = false;
    return persistence_error;
}

fn commitActiveSessionModel(
    state: *ServerState,
    alloc: Allocator,
    session: *session_host.State,
    value: []const u8,
) !?error{DurableReplacePostRenameFailed} {
    if (session.writable) |*writable| {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        try commitSessionModel(alloc, writable, &session.model, value);
        return null;
    }
    if (!supportsNativeAdmission(state) or session.store != null) return error.SessionPersistenceUnavailable;
    const staged_model = try mem_utils.dupe(alloc, value);
    errdefer mem_utils.free(alloc, staged_model);
    const persistence_error = if (session.deferred_model_persistence)
        try state.command_host.?.activateModelStorage(session.provider, value, session.fast_mode)
    else
        null;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    mem_utils.free(alloc, session.model);
    session.model = staged_model;
    return persistence_error;
}

fn commitSessionModel(
    alloc: Allocator,
    writable: *session_store.LoadedWritableSession,
    active_model: *[]u8,
    value: []const u8,
) !void {
    const staged_model = try mem_utils.dupe(alloc, value);
    errdefer mem_utils.free(alloc, staged_model);
    _ = try writable.appendEvent(
        alloc,
        .{ .preferences_changed = .{ .model = @constCast(value) } },
        io_mod.milliTimestamp(),
    );
    mem_utils.free(alloc, active_model.*);
    active_model.* = staged_model;
}

fn commitActiveSessionEffort(
    alloc: Allocator,
    session: *session_host.State,
    effort: types.ReasoningEffort,
) !void {
    if (host_target.is_wasm and session.writable == null) {
        const previous = session.effort;
        session.effort = effort;
        sessions.commitWasmSession(alloc, session) catch |err| {
            session.effort = previous;
            return err;
        };
        return;
    }
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const writable = if (session.writable) |*active|
        active
    else
        return error.SessionPersistenceUnavailable;
    _ = try writable.appendEvent(
        alloc,
        .{ .preferences_changed = .{ .effort = effort } },
        io_mod.milliTimestamp(),
    );
    session.effort = effort;
}

pub fn handleSetMode(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();

    if (!try requireParsedActiveSessionTarget(state, alloc, msg.id, parsed.value)) return;

    var accepted_mode: ?[]const u8 = null;
    if (parsed.value == .object) {
        if (parsed.value.object.get("modeId")) |v| {
            if (v == .string) {
                if (state.active_session) |*session| {
                    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
                    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
                    applySessionMode(state.cfg.mode_registry, session, v.string);
                    if (state.cfg.mode_registry.lookup(v.string) != null) accepted_mode = session.mode;
                }
            }
        }
    }

    if (state.cfg.browser_terminal) if (accepted_mode) |mode| @import("../restricted.zig").persistAccepted("mode", mode);
    try state.writer.writeResponse(alloc, msg.id, "null");
}

pub fn applySessionMode(registry: mode_registry.Registry, session: *session_host.State, id: []const u8) void {
    const mode = registry.lookup(id) orelse return;
    session.mode = mode.id;
    session.permission_mode = mode.permission_mode;
}

test "applySessionMode uses registered mode policy and ignores unknown modes" {
    const mode_specs = [_]mode_registry.ModeSpec{
        .{ .id = "inspect", .name = "Inspect", .permission_mode = .ask },
        .{ .id = "apply", .name = "Apply", .permission_mode = .auto },
    };
    const registry = mode_registry.Registry{
        .default_mode_id = "inspect",
        .modes = mode_specs[0..],
    };
    var session = session_host.State{
        .session_id = @constCast("session"),
        .model = @constCast("model"),
        .mode = registry.default_mode_id,
        .workspace_root = "/tmp/workspace",
        .api_key = "",
        .agent_step_limit = 0,
        .max_tool_result_bytes = 0,
        .fast_mode = false,
        .effort = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{},
        .cancel_flag = std.atomic.Value(bool).init(false),
        .pending_prompt_id = null,
    };

    applySessionMode(registry, &session, "apply");
    try std.testing.expectEqualStrings("apply", session.mode);
    try std.testing.expectEqual(types.PermissionMode.auto, session.permission_mode);

    applySessionMode(registry, &session, "inspect");
    try std.testing.expectEqualStrings("inspect", session.mode);
    try std.testing.expectEqual(types.PermissionMode.ask, session.permission_mode);

    applySessionMode(registry, &session, "unknown");
    try std.testing.expectEqualStrings("inspect", session.mode);
    try std.testing.expectEqual(types.PermissionMode.ask, session.permission_mode);
}

test "ACP legacy URL publication owns partial allocations" {
    const Case = struct {
        fn run(alloc: Allocator) !void {
            var state = ServerState{
                .alloc = alloc,
                .cfg = undefined,
                .writer = jsonrpc.Writer.init(),
            };
            defer {
                clearPendingLegacyUrls(&state);
                state.pending_legacy_urls.deinit(alloc);
            }
            const reserved = try reserveLegacyUrl(
                &state,
                .{
                    .wire = .legacy_mcp_2025_11,
                    .server_name = "fixture",
                    .operation = .{ .tools_call = "echo" },
                    .connection_generation = 1,
                    .client_generation = 1,
                    .catalog_generation = 1,
                    .request_generation = 1,
                    .auth_generation = 1,
                    .deadline_ms = 1,
                },
                "legacy-id",
                "acp-id",
                "session-id",
                "tool-call-id",
            );
            try std.testing.expect(reserved);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "ACP legacy URL state requires consent and completion" {
    const alloc = std.testing.allocator;
    var state = ServerState{
        .alloc = alloc,
        .cfg = undefined,
        .writer = jsonrpc.Writer.init(),
    };
    defer {
        clearPendingLegacyUrls(&state);
        state.pending_legacy_urls.deinit(alloc);
    }
    const origin = tool_mcp_runtime.InputOrigin{
        .wire = .legacy_mcp_2025_11,
        .server_name = "fixture",
        .operation = .{ .tools_call = "echo" },
        .runtime_generation = 1,
        .connection_generation = 1,
        .client_generation = 2,
        .catalog_generation = 3,
        .request_generation = 4,
        .auth_generation = 5,
        .deadline_ms = std.math.maxInt(i64),
    };
    try std.testing.expect(try reserveLegacyUrl(
        &state,
        origin,
        "early",
        "acp-early",
        "session",
        "call",
    ));
    const sink = legacyUrlCompletionSink(&state);
    _ = sink.consume(sink.context, .{
        .server_name = "fixture",
        .elicitation_id = "early",
        .runtime_generation = 1,
        .connection_generation = 0,
        .client_generation = 1,
        .auth_generation = 4,
    });
    try std.testing.expectEqual(@as(usize, 1), state.pending_legacy_urls.items.len);
    try std.testing.expect(!state.pending_legacy_urls.items[0].completed);
    _ = sink.consume(sink.context, .{
        .server_name = "fixture",
        .elicitation_id = "early",
        .runtime_generation = 2,
        .connection_generation = 1,
        .client_generation = 2,
        .auth_generation = 5,
    });
    try std.testing.expectEqual(@as(usize, 1), state.pending_legacy_urls.items.len);
    try std.testing.expect(!state.pending_legacy_urls.items[0].completed);
    _ = sink.consume(sink.context, .{
        .server_name = "fixture",
        .elicitation_id = "early",
        .runtime_generation = 1,
        .connection_generation = 1,
        .client_generation = 2,
        .auth_generation = 5,
    });
    try std.testing.expectEqual(@as(usize, 1), state.pending_legacy_urls.items.len);
    try std.testing.expect(state.pending_legacy_urls.items[0].completed);
    try std.testing.expect(!state.pending_legacy_urls.items[0].accepted);
    removeLegacyUrl(&state, "acp-early");
    try std.testing.expectEqual(@as(usize, 0), state.pending_legacy_urls.items.len);

    try std.testing.expect(try reserveLegacyUrl(
        &state,
        origin,
        "late",
        "acp-late",
        "session",
        "call",
    ));
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlAcceptTransition.awaiting_completion,
        acceptLegacyUrl(&state, origin, "acp-late"),
    );
    try std.testing.expect(state.pending_legacy_urls.items[0].accepted);
    try std.testing.expect(!state.pending_legacy_urls.items[0].completed);
    removeLegacyUrl(&state, "acp-late");

    try std.testing.expect(try reserveLegacyUrl(
        &state,
        origin,
        "publish",
        "acp-publish",
        "session",
        "call",
    ));
    try std.testing.expectEqual(
        tool_mcp_runtime.LegacyUrlAcceptTransition.awaiting_completion,
        acceptLegacyUrl(&state, origin, "acp-publish"),
    );
    const publication = sink.consume(sink.context, .{
        .server_name = "fixture",
        .elicitation_id = "publish",
        .runtime_generation = 1,
        .connection_generation = 1,
        .client_generation = 2,
        .auth_generation = 5,
    }).consumed.?;
    defer alloc.free(publication);
    try std.testing.expectEqualStrings("acp-publish", publication);
    try std.testing.expectEqual(@as(usize, 0), state.pending_legacy_urls.items.len);

    try std.testing.expect(try reserveLegacyUrl(
        &state,
        origin,
        "old-a",
        "acp-old-a",
        "session",
        "call",
    ));
    try std.testing.expect(try reserveLegacyUrl(
        &state,
        origin,
        "old-b",
        "acp-old-b",
        "session",
        "call",
    ));
    var refreshed_catalog = origin;
    refreshed_catalog.catalog_generation = 4;
    try std.testing.expect(!try reserveLegacyUrl(
        &state,
        refreshed_catalog,
        "old-a",
        "acp-old-a-refresh",
        "session",
        "call",
    ));
    try std.testing.expectEqual(@as(usize, 2), state.pending_legacy_urls.items.len);
    var recovered = origin;
    recovered.runtime_generation = 2;
    recovered.catalog_generation = 4;
    try std.testing.expect(try reserveLegacyUrl(
        &state,
        recovered,
        "old-a",
        "acp-new",
        "session",
        "call",
    ));
    try std.testing.expectEqual(@as(usize, 1), state.pending_legacy_urls.items.len);
    try std.testing.expectEqual(@as(u64, 2), state.pending_legacy_urls.items[0].binding.runtime_generation);
    try std.testing.expectEqual(@as(u64, 1), state.pending_legacy_urls.items[0].binding.connection_generation);
    removeLegacyUrl(&state, "acp-old-a");
    try std.testing.expectEqual(@as(usize, 1), state.pending_legacy_urls.items.len);
    try std.testing.expectEqualStrings("acp-new", state.pending_legacy_urls.items[0].acp_id);
    removeLegacyUrl(&state, "acp-new");
}

fn acpModelTestState(
    alloc: Allocator,
    id: []const u8,
    workspace_root: []const u8,
) !session_codec.DurableSessionState {
    const owned_id = try mem_utils.dupe(alloc, id);
    errdefer mem_utils.free(alloc, owned_id);
    const origin_workspace_root = try mem_utils.dupe(alloc, workspace_root);
    errdefer mem_utils.free(alloc, origin_workspace_root);
    const current_workspace_root = try mem_utils.dupe(alloc, workspace_root);
    errdefer mem_utils.free(alloc, current_workspace_root);
    const model = try mem_utils.dupe(alloc, "old-model");
    errdefer mem_utils.free(alloc, model);
    const history = try alloc.alloc(session_runtime.HistoryTurn, 0);
    return .{
        .id = owned_id,
        .origin_workspace_root = origin_workspace_root,
        .workspace_root = current_workspace_root,
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = model,
            .effort = .auto,
            .fast_mode = false,
        },
        .history = history,
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
}

test "ACP usage flush preserves snapshot ownership on allocation failure" {
    const alloc = std.testing.allocator;
    var runtime: session_runtime.SessionRuntime = .{};
    var runtime_owned = true;
    defer if (runtime_owned) runtime.deinit(alloc);
    try runtime.appendAssistantHistoryTurn(alloc, "question", "answer");
    const sequence = try runtime.usage.reserveInvocation(.general);
    try runtime.usage.finishObservedInvocation(
        alloc,
        sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );

    var durable = try acpModelTestState(
        alloc,
        "acp-usage-flush",
        "/tmp/workspace",
    );
    var durable_owned = true;
    defer if (durable_owned) durable.deinit(alloc);
    durable.usage = try runtime.usage.snapshot(alloc);

    var writable: session_store.LoadedWritableSession = undefined;
    writable.state = durable;
    durable_owned = false;
    var active: session_host.State = undefined;
    active.writable = writable;
    active.session_rt = runtime;
    runtime_owned = false;
    var state: ServerState = undefined;
    state.active_session = active;
    defer {
        state.active_session.?.session_rt.deinit(alloc);
        state.active_session.?.writable.?.state.deinit(alloc);
    }

    var counting = std.testing.FailingAllocator.init(alloc, .{});
    {
        var usage = try state.active_session.?.session_rt.usage.snapshot(
            counting.allocator(),
        );
        defer usage.deinit(counting.allocator());
    }
    try std.testing.expect(counting.alloc_index > 0);

    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = counting.alloc_index - 1 },
    );
    state.alloc = failing.allocator();
    try std.testing.expectError(
        error.OutOfMemory,
        flushActiveSessionUsage(&state),
    );
    try std.testing.expect(failing.has_induced_failure);
    try std.testing.expectEqual(
        failing.allocated_bytes,
        failing.freed_bytes,
    );
}

test "ACP post-turn computer cleanup belongs to the exact root session and turn" {
    if (comptime host_target.is_wasm) return;
    const alloc = std.testing.allocator;
    const Allow = struct {
        fn check(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: []const u8, _: bool) !computer_runtime.AdmissionResult {
            return .{};
        }
    };
    var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try computer_machines.add(alloc, .{
        .name = "buildbox",
        .machine_id = "m_0123456789abcdef",
        .public_key_b64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        .platform = "linux",
        .paired_at = 1,
    });
    var runtime = computer_runtime.Runtime.init(alloc, .{ .allow_local = true });
    defer runtime.deinit();
    var admission_context: u8 = 0;
    var batch = try runtime.execute(alloc, &.{.{ .json = "{\"action\":\"windows\",\"machine\":\"local\"}", .machine = "local", .op = .windows }}, .{ .context = &admission_context, .check_fn = Allow.check }, null, 42);
    defer batch.deinit();
    try std.testing.expect(batch.results[0].failed);
    if (runtime.states.items.len == 0) return;
    const machine = runtime.states.items[0];
    try std.testing.expect(machine.client.connection == null);
    var state: ServerState = undefined;
    var active: session_host.State = undefined;
    active.session_id = @constCast("session_1");
    active.computer_runtime = &runtime;
    state.active_session = active;
    var lifecycle = hooks.Runtime.init(alloc);
    defer lifecycle.deinit();
    try lifecycle.registerPostTurnEnd(.{ .name = "reirin.computer.release_all", .ctx = &state, .run = postTurnEndComputer });
    const view = lifecycle.freeze();
    var input = hooks.PostTurnEndInput{
        .invocation = .{ .scope = .{ .kind = .subagent, .workspace_root = "/tmp/workspace", .session_id = "session_1" }, .turn_id = 42 },
        .outcome = .interrupted,
    };
    view.runPostTurnEnd(input);
    try std.testing.expectEqual(@as(?u64, 42), machine.owner_turn);
    input.invocation.scope.kind = .acp;
    input.invocation.scope.session_id = "another-session";
    view.runPostTurnEnd(input);
    try std.testing.expectEqual(@as(?u64, 42), machine.owner_turn);
    input.invocation.scope.session_id = "session_1";
    input.invocation.turn_id = 41;
    view.runPostTurnEnd(input);
    try std.testing.expectEqual(@as(?u64, 42), machine.owner_turn);
    input.invocation.turn_id = 42;
    view.runPostTurnEnd(input);
    try std.testing.expect(machine.owner_turn == null);
    try std.testing.expect(machine.client.connection == null);
}

pub const InitializationRejection = struct {
    rpc_error: jsonrpc.RpcError,
    owned_message: ?[]u8 = null,

    pub fn deinit(self: *InitializationRejection, alloc: Allocator) void {
        if (self.owned_message) |message| alloc.free(message);
        self.* = undefined;
    }
};

/// Loads product configuration, credentials, workspace, skills and model capabilities.
/// A rejection owns any dynamic advice until the caller has encoded it.
pub fn initializeRuntime(state: *ServerState) !?InitializationRejection {
    const alloc = state.alloc;
    defer state.startup_config_diagnostic = null;
    var startup = loadConfiguredStartupState(state, alloc) catch |err| {
        // Hosted admission keeps the typed failure and diagnostic rather than
        // round-tripping it through an ACP display string.
        if (err == error.InvalidProfileConfiguration and state.command_host != null) return err;
        return .{ .rpc_error = switch (err) {
            error.NoProviderConfigured, error.ConfiguredModelNotSelected => .{
                .code = ErrorCode.invalid_request,
                .message = if (state.cfg.minimal_kernel)
                    "libreirin requires providers and a \"provider/model\" model"
                else
                    credentials.missing_credential_message,
            },
            error.InvalidHostProviderSettings => .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid libreirin provider configuration",
            },
            error.InvalidProfileConfiguration => .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid profile configuration",
            },
            else => .{
                .code = ErrorCode.internal_error,
                .message = "Failed to load startup state",
            },
        } };
    };
    defer startup.deinit(alloc);
    if (!interactiveAdmission(state) and state.cfg.auth_mode == .local and startup.credential == null) {
        if (startup.credential_load_failure) |failure| {
            if (auth_runtime.preparationError(auth_runtime.classifyCredentialFailure(failure.source, failure.err))) |err| return err;
        }
    }
    if (!state.cfg.minimal_kernel) {
        try startup_config.applyWorkspaceLaunch(
            &startup,
            alloc,
            state.cfg.additional_directories,
            state.cfg.saved_directories_suppressed,
        );
    }
    for (startup.config_diagnostics) |diagnostic| {
        if (diagnostic.recovery_path != null) {
            telemetry.log(.warn, "config", .{}, "acp startup diagnostic layer={s} cause={s} recovery_available=true", .{
                @tagName(diagnostic.layer),
                @tagName(diagnostic.cause),
            });
        } else {
            telemetry.log(.warn, "config", .{}, "acp startup diagnostic layer={s} cause={s}", .{
                @tagName(diagnostic.layer),
                @tagName(diagnostic.cause),
            });
        }
    }

    state.workspace_root = startup.takeWorkspaceRoot();
    state.workspace_access = startup.takeWorkspaceAccess();

    state.selected_model = startup.takeSelectedModel();
    state.process_model_override = startup.model_source == .launch_override;
    state.provider = startup.provider;
    state.process_provider_override = state.cfg.launch.provider != null or
        (if (state.cfg.model_override orelse state.cfg.launch.model) |raw| config_runtime.resolveModelArgument(startup.configured_providers, raw).provider != null else false);
    state.configured_providers.deinit(alloc);
    state.configured_providers = startup.configured_providers;
    startup.configured_providers = .{};
    state.cfg.provider_set.definitions = state.configured_providers.definitions;
    state.cfg.provider_set.search_model = state.configured_providers.search_model;
    state.cfg.provider_set.vision_model = state.configured_providers.vision_model;
    state.configured_model = try mem_utils.dupe(alloc, startup.configured_model);

    if (state.cfg.auth_mode == .host_managed) {
        state.api_key = &.{};
        state.credential_source = .host_managed;
        state.account_id = null;
    } else if (startup.takeCredential()) |owned| {
        var startup_credential = owned;
        defer startup_credential.deinit(alloc);
        if (!model_provider.authorizesCredential(state.provider, startup_credential.source)) {
            return .{ .rpc_error = .{
                .code = ErrorCode.invalid_request,
                .message = credentials.missing_configured_credential_message,
            } };
        }
        adoptServerCredential(state, &startup_credential);
    } else if (!interactiveAdmission(state)) {
        return .{ .rpc_error = .{ .code = ErrorCode.invalid_request, .message = credentials.missing_configured_credential_message } };
    }

    state.permission_mode = startup.permission_mode;
    if (state.cfg.browser_terminal) try @import("../restricted.zig").restoreConfig(state);
    state.permission_rules = startup.takePermissionRules();
    state.agent_step_limit = startup.agent_step_limit;
    state.max_tool_result_bytes = startup.max_tool_result_bytes;
    state.context_limits = startup.context_limits;
    state.context_limits.applyCommandLine(state.cfg.context_limit_overrides);
    state.fast_mode = startup.fast_mode and
        (state.cfg.model_override == null or startup.fast_mode_source != .compiled_default);
    state.effort = startup.effort;
    state.output_style = startup.output_style;
    state.output_style_explicit = startup.output_style_explicit;
    state.language = startup.language;
    state.update_check = startup.update_check;
    state.session_search = startup.session_search;
    state.architecture = startup.architecture;
    state.shinu = startup.shinu;
    state.locale = startup.locale;
    state.compaction_strategy = startup.compaction_strategy;
    state.auto_compaction = startup.auto_compaction;
    state.compaction_trigger_k = startup.compaction_trigger_k;
    state.snapcompact_overflow = startup.snapcompact_overflow;
    state.tool_call_mode = startup.tool_call_mode;
    state.computer_use = startup.computer_use;
    state.computer_virtual_desktop = startup.computer_virtual_desktop;
    state.computer_native_tools = startup.computer_native_tools;
    state.code_language = startup.code_language;
    state.speculation = startup.speculation;
    state.cot_review = startup.cot_review;
    state.progress_tracker = startup.progress_tracker;
    // The saved reviewer applies from the first turn.
    state.review_model.set(if (startup.review_model.len > 0) startup.review_model else null, state.cfg.provider_set);
    state.review_model.setEngine(startup.review_engine);
    state.context_enabled = startup.context_enabled;
    state.model_requests_blocked = startup.model_requests_blocked;
    state.notifications = .{ .turn_end = startup.notification_turn_end, .attention_required = startup.notification_attention_required, .max = startup.notification_max };
    state.file_snapshots = startup.file_snapshots;
    if (comptime !host_target.is_wasm) {
        state.side_services.setPlannerEnabled(state.progress_tracker);
        if (!state.cfg.minimal_kernel and state.cfg.interactive_admission) try state.side_services.configure(alloc);
    }
    if (state.cfg.launch.output_style) |value| {
        state.output_style = value;
        state.output_style_explicit = true;
    }
    if (state.cfg.launch.language) |value| {
        state.language = value;
        state.locale = value.locale(startup.auto_locale);
    }

    if (comptime !host_target.is_wasm) {
        if (!state.cfg.minimal_kernel) {
            var loaded_skills = try app_runtime_setup.loadSkills(alloc, state.workspace_root, builtin_skills.root_policy);
            errdefer loaded_skills.deinit(alloc);
            skill_runtime.traceDiagnostics("acp_startup", loaded_skills.diagnostics, .{});
            try state.skills.replaceLoaded(alloc, loaded_skills.dir, loaded_skills.skills, loaded_skills.diagnostics);
            loaded_skills = .{};
        }
    }

    if (!state.cfg.minimal_kernel and state.provider.isSelected() and (state.cfg.auth_mode == .host_managed or state.credential_source != null)) {
        var catalog_cancel_flag = std.atomic.Value(bool).init(false);
        const startup_catalog = state.cfg.provider_set.select(state.provider).model_catalog orelse
            return .{ .rpc_error = .{
                .code = ErrorCode.invalid_request,
                .message = "Selected provider is unavailable in this host",
            } };
        _ = try state.capability_resolver.resolve(
            state.alloc,
            startup_catalog,
            .{
                .access = if (state.cfg.auth_mode == .host_managed)
                    .host_managed
                else
                    credentials.catalogAccessForCredential(state.credential_source, state.api_key),
                .endpoint = state.cfg.gateway_models_path,
                .cancel_flag = &catalog_cancel_flag,
            },
            state.selected_model,
            state.cfg.provider_set.select(state.provider).fallbackModelCapabilities(state.selected_model),
        );
    }

    if (state.cfg.effort_override) |raw| {
        const effort = types.ReasoningEffort.parse(raw) orelse
            return .{ .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid reasoning effort",
            } };
        if (!interactiveAdmission(state) or state.credential_source != null) {
            if (try applyEffortOverride(state, effort)) |rejection| return rejection;
        } else state.effort = effort;
    }
    if (state.cfg.effort_override == null) {
        if (state.cfg.launch.effort) |effort| {
            if (!interactiveAdmission(state) or state.credential_source != null) {
                if (try applyEffortOverride(state, effort)) |rejection| return rejection;
            } else state.effort = effort;
        }
    }

    if (state.cfg.fast_override orelse state.cfg.launch.fast) |fast| {
        if (!interactiveAdmission(state) or state.credential_source != null) {
            if (try applyFastOverride(state, fast)) |rejection| return rejection;
        } else state.fast_mode = fast;
    }
    return null;
}
