const std = @import("std");
const acp = @import("engine/runtime.zig");
const acp_adapter = @import("acp.zig");
const jsonrpc = @import("../shared/jsonrpc.zig");
const libreirin_steering = @import("engine/libreirin_steering.zig");
const agent_runtime = @import("../agent/agent_runtime.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const types = @import("../shared/types.zig");
const io_mod = @import("../shared/io.zig");
const session_store = @import("../session/session_store.zig");
const session_codec = @import("../session/session_codec.zig");
const session_log = @import("../session/session_log.zig");
const session_runtime = @import("../session/session.zig");
const session_title_generation = @import("../session/session_title_generation.zig");
const session_display_metadata = @import("../session/session_display_metadata.zig");
const model_provider = @import("../config/model_provider.zig");
const mcp_runtime = @import("../mcp/mcp_runtime.zig");
const computer_runtime = @import("../computer/runtime.zig");
const i18n = @import("../i18n/i18n.zig");
const environment_mod = @import("environment.zig");
const event_log = @import("event_log.zig");
const transcript_mod = @import("transcript.zig");
const background_projection = @import("background_projection.zig");
const encode = @import("encode.zig");
const interactions_mod = @import("interactions.zig");
const drafts_mod = @import("drafts.zig");
const queries = @import("queries.zig");
const command_runtime = @import("command_runtime.zig");
const command_services = @import("command_services.zig");
const command_policy = @import("command_policy.zig");
const command_workspace = @import("command_workspace.zig");
const command_extensions = @import("command_extensions.zig");
const mcp_menu = @import("mcp_menu.zig");
const command_extension_state = @import("command_extension_state.zig");
const command_wizards = @import("command_wizards.zig");
const admission_mod = @import("admission.zig");
const session_tree = @import("../session/session_tree.zig");
const checkpoint_policy = @import("../workspace/checkpoint_policy.zig");
const host_mod = @import("host.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const permissions = @import("../permissions/permissions.zig");
const background_mod = @import("background.zig");
const localized_text = @import("../i18n/localized_text.zig");
const statusline_identity = @import("../workspace/statusline_identity.zig");
const crew_collector = @import("../crew/collector.zig");
const crew_runtime = @import("crew.zig");
const crew_model = @import("../crew/model.zig");
const crew_snapshot = @import("../crew/snapshot.zig");
const progress_graph = @import("../progress/progress_graph.zig");
const progress_projection = @import("progress_projection.zig");
const history_mod = @import("history.zig");
const conversation_history = @import("conversation_history.zig");
const block_detail = @import("block_detail.zig");
const approval_registry = @import("../subagent/approval_registry.zig");
const permission_request = @import("../permissions/permission_request.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const hooks = @import("../hooks/hooks.zig");
const visual_mod = @import("../visual/root.zig");
const whiteboard_mod = @import("../whiteboard/root.zig");
const whiteboard_runtime = @import("whiteboard_runtime.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");

const PendingAttention = struct { turn_id: u64, kind: hooks.AttentionKind };

const PendingTree = struct {
    prepared: queries.PreparedTreeRestore,
    interaction_id: []u8,

    fn deinit(self: *PendingTree, alloc: Allocator) void {
        self.prepared.deinit();
        alloc.free(self.interaction_id);
    }
};

/// One child approval relayed from the subagent registry into the broker.
const ChildApprovalRelay = struct {
    interaction_id: []u8,
    request_id: []u8,
    child_id: []u8,
    work_id: []u8,
    root_turn_id: u64,
    display_id: u64,
    label: []u8,

    fn deinit(self: *ChildApprovalRelay, alloc: Allocator) void {
        alloc.free(self.interaction_id);
        alloc.free(self.request_id);
        alloc.free(self.child_id);
        alloc.free(self.work_id);
        alloc.free(self.label);
    }
};

pub const CancelKind = enum { background, child };
const Allocator = std.mem.Allocator;

/// Tracks the optional owning thread only in checked builds. The atomic uses
/// zero for no owner and Thread.Id + 1 for an owner, including thread zero on
/// single-threaded targets; the underlying mutex remains the synchronization.
const ModelMutex = struct {
    const checked = @import("builtin").mode == .Debug or @import("builtin").mode == .ReleaseSafe;
    inner: std.Io.Mutex = .init,
    owner: if (checked) std.atomic.Value(usize) else void = if (checked) .init(0) else {},

    pub const init: ModelMutex = .{};

    fn currentThreadKey() usize {
        const thread_id: std.Thread.Id = if (@import("builtin").single_threaded) 0 else std.Thread.getCurrentId();
        return @as(usize, @intCast(thread_id)) + 1;
    }

    pub fn lockUncancelable(self: *ModelMutex, io: std.Io) void {
        if (comptime checked) std.debug.assert(self.owner.load(.acquire) != currentThreadKey());
        self.inner.lockUncancelable(io);
        if (comptime checked) self.owner.store(currentThreadKey(), .release);
    }

    pub fn unlock(self: *ModelMutex, io: std.Io) void {
        if (comptime checked) {
            self.assertHeldByCurrentThread();
            self.owner.store(0, .release);
        }
        self.inner.unlock(io);
    }

    pub fn assertHeldByCurrentThread(self: *const ModelMutex) void {
        if (comptime checked) std.debug.assert(self.owner.load(.acquire) == currentThreadKey());
    }

    /// Null means ownership tracking was compiled out; callers must not infer
    /// that locking is safe and should defer reentrant work instead.
    pub fn heldByCurrentThread(self: *const ModelMutex) ?bool {
        if (comptime checked) return self.owner.load(.acquire) == currentThreadKey();
        return null;
    }
};

/// Test-only interleaving point; production builds compile the fields out.
pub const TestHook = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque, *SessionHost) void,
};

const ChildHostBorrowFrame = struct {
    owner: *SessionHost,
    thread_id: std.Thread.Id,
    previous: ?*const ChildHostBorrowFrame,
};
threadlocal var child_host_borrow_frame: ?*const ChildHostBorrowFrame = null;

/// Queries answer only their requesting connection, so they never retain the
/// session: park sets `query_cancel` and joins them before release.
const QueryTask = struct {
    host: *SessionHost,
    connection_id: u64,
    request_id: jsonrpc.RequestId,
    /// Null is the contextual suggestion; otherwise a read-only menu query
    /// or async whiteboard ASR/Co-Drawer request with its own copy of params.
    menu: ?MenuQuery = null,
    whiteboard: ?WhiteboardQuery = null,
    thread: ?std.Thread = null,
    started: bool = false,
    done: std.atomic.Value(bool) = .init(false),

    const MenuQuery = struct {
        kind: mcp_menu.Query,
        locale: i18n.Locale,
        params: std.json.Parsed(std.json.Value),
    };

    const WhiteboardQuery = struct {
        kind: enum { transcribe, codraw },
        params: std.json.Parsed(std.json.Value),
    };

    fn run(self: *QueryTask) void {
        self.started = true;
        defer self.done.store(true, .release);
        if (self.host.query_cancel.load(.acquire)) return;
        var arena = std.heap.ArenaAllocator.init(self.host.alloc);
        defer arena.deinit();
        const alloc = arena.allocator();
        var binding = self.host.environment.bind();
        defer binding.deinit();
        const outcome = if (self.menu) |menu|
            mcp_menu.query(self.host, alloc, menu.locale, menu.kind, menu.params.value)
        else if (self.whiteboard) |wb| switch (wb.kind) {
            .transcribe => whiteboard_runtime.transcribe(self.host, alloc, wb.params.value),
            .codraw => whiteboard_runtime.codraw(self.host, alloc, wb.params.value),
        } else command_runtime.suggest(self.host, alloc);
        const result = outcome catch |err| {
            var writer = jsonrpc.Writer.initCallback(self, send);
            writer.writeError(alloc, self.request_id, .{ .code = if (err == error.InvalidParams) jsonrpc.ErrorCode.invalid_params else jsonrpc.ErrorCode.internal_error, .message = @errorName(err) }) catch {};
            return;
        };
        var writer = jsonrpc.Writer.initCallback(self, send);
        writer.writeResponse(alloc, self.request_id, result) catch {};
    }

    fn send(raw: ?*anyopaque, bytes: []const u8) !void {
        const self: *QueryTask = @ptrCast(@alignCast(raw.?));
        self.host.mutex.lockUncancelable(io_mod.getIo());
        defer self.host.mutex.unlock(io_mod.getIo());
        const connection = self.host.connections.get(self.connection_id) orelse return;
        try connection.send_fn(connection.ctx, std.mem.trimEnd(u8, bytes, "\r\n"));
    }

    fn deinit(self: *QueryTask, alloc: Allocator) void {
        if (comptime !@import("builtin").single_threaded) {
            if (self.thread) |thread| thread.join();
        }
        if (self.request_id == .string) alloc.free(self.request_id.string);
        if (self.menu) |*menu| menu.params.deinit();
        if (self.whiteboard) |*wb| wb.params.deinit();
        alloc.destroy(self);
    }
};

const MaintenanceTask = struct {
    host: *SessionHost,
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *MaintenanceTask) void {
        defer self.done.store(true, .release);
        while (true) {
            self.host.maintenance_requested.store(false, .release);
            self.host.publishInteractionWaitTransitions() catch |err| {
                self.host.notice(.{ .literal = @errorName(err) }, "error", "session_maintenance_failed") catch {};
            };
            self.host.dispatchPendingAttention();
            if (!self.host.query_cancel.load(.acquire)) self.host.pollCommands() catch |err| {
                self.host.notice(.{ .literal = @errorName(err) }, "error", "session_maintenance_failed") catch {};
            };
            self.host.maintenance_scheduled.store(false, .release);
            if (!self.host.maintenance_requested.load(.acquire) or self.host.query_cancel.load(.acquire)) break;
            if (self.host.maintenance_scheduled.swap(true, .acq_rel)) break;
        }
    }

    fn deinit(self: *MaintenanceTask, alloc: Allocator) void {
        if (comptime !@import("builtin").single_threaded) {
            if (self.thread) |thread| thread.join();
        }
        alloc.destroy(self);
    }
};

/// The writable session and all state borrowed by the ACP runtime have one owner.
/// Transport adapters may borrow this state, but never acquire another writer.
pub const State = struct {
    session_id: []u8,
    store: ?session_store.Store = null,
    writable: ?session_store.LoadedWritableSession = null,
    /// Only a fresh model-less launch may activate persistence on selection.
    /// A degraded storage failure stays memory-only for its entire lifetime.
    deferred_model_persistence: bool = false,
    wasm_state: ?session_codec.DurableSessionState = null,
    wasm_revision: ?[]u8 = null,
    interaction_broker: ?*interactions_mod.Broker = null,
    session_write_mutex: std.Io.Mutex = .init,
    model: []u8,
    provider: model_provider.ProviderId = .unselected,
    mode: []const u8,
    workspace_root: []const u8,
    api_key: []const u8,
    credential_source: ?types.CredentialSource = null,
    account_id: ?[]const u8 = null,
    agent_step_limit: usize,
    max_tool_result_bytes: usize,
    fast_mode: bool,
    effort: types.ReasoningEffort,
    permission_mode: types.PermissionMode,
    permission_rules: types.PermissionRuleSet,
    session_grants: []types.PermissionGrant = &.{},
    session_rt: session_runtime.SessionRuntime,
    title_task: ?*session_title_generation.Task = null,
    /// Outcome of the latest title attempt, kept for `/trace` diagnostics.
    title_generation_last: session_title_generation.LastResult = .{},
    title_task_mutex: std.Io.Mutex = .init,
    mcp: ?*mcp_runtime.McpRuntime = null,
    mcp_source: enum { native, acp_supplied } = .native,
    computer_runtime: ?*computer_runtime.Runtime = null,
    cancel_flag: std.atomic.Value(bool),
    pending_prompt_id: ?jsonrpc.RequestId,
    steering: libreirin_steering.Runtime = .{},

    pub fn retainGrant(self: *State, alloc: Allocator, tool_name: []const u8, target_path: []const u8) !void {
        for (self.session_grants) |grant| {
            if (std.mem.eql(u8, grant.tool_name, tool_name) and
                std.mem.eql(u8, grant.target_path, target_path)) return;
        }
        const name = try alloc.dupe(u8, tool_name);
        errdefer alloc.free(name);
        const target = try alloc.dupe(u8, target_path);
        errdefer alloc.free(target);
        const next = try alloc.alloc(types.PermissionGrant, self.session_grants.len + 1);
        @memcpy(next[0..self.session_grants.len], self.session_grants);
        next[next.len - 1] = .{ .tool_name = name, .target_path = target };
        if (self.session_grants.len > 0) alloc.free(self.session_grants);
        self.session_grants = next;
    }
};

/// In-process frontends retain their presentation-specific product state here.
/// It has the same environment lifetime as a daemon-owned session.
pub fn InProcess(comptime ProductState: type) type {
    return struct {
        state: ProductState,
        environment: environment_mod.Environment,

        pub fn init(alloc: Allocator, state: ProductState) !@This() {
            return .{ .state = state, .environment = try environment_mod.Environment.init(alloc, null) };
        }

        pub fn deinit(self: *@This()) void {
            self.environment.deinit();
        }
    };
}

/// The single root-turn execution seam for daemon, ACP, TUI and ask adapters.
pub fn execute(
    agent: *agent_runtime.Agent,
    deps: *const agent_runtime.AgentRuntimeDeps,
    semantic: ?agent_runtime.SemanticPresentationSink,
    lifecycle: agent_runtime.LifecycleContext,
    config: agent_runtime.Config,
    prompt: worker_runtime.QueuedPrompt,
) !void {
    return agent_runtime.processAgentPrompt(agent, deps, semantic, lifecycle, config, prompt);
}

pub const Connection = struct {
    id: u64,
    ctx: ?*anyopaque,
    send_fn: *const fn (?*anyopaque, []const u8) anyerror!void,
    /// Reserves delivery before publication; the returned token owns its transport lifetime.
    prepare_fn: *const fn (?*anyopaque, []const u8) anyerror!@import("../shared/prepared_send.zig").PreparedSend,
    locale: i18n.Locale = .en,
    /// Borrowed until detach, just like the transport callback context.
    profile_locale: ?*const std.atomic.Value(i18n.Locale) = null,
    acp: bool = false,
    client_capabilities: acp.ClientCapabilities = .{},
    presentation: @import("settings.zig").Presentation = .display,

    pub fn currentLocale(self: Connection) i18n.Locale {
        return if (self.profile_locale) |current| current.load(.acquire) else self.locale;
    }
};

pub const AcpClient = struct {
    connection_id: u64,
    capabilities: acp.ClientCapabilities,
};

pub const CreateOptions = struct {
    workspace_root: []const u8,
    blobs: ?*queries.BlobStore = null,
    model: ?[]const u8 = null,
    permission_mode: ?types.PermissionMode = null,
    environment: ?*const std.process.Environ.Map = null,
    initialize_params: ?[]const u8 = null,
    /// Request-owned; initialize takes an independent copy before returning.
    startup_snapshot: ?*@import("engine/startup_config.zig").StartupState = null,
    /// Borrowed request input is copied into the session's configuration arena.
    acp_params: ?[]const u8 = null,
    acp_request_id: ?jsonrpc.RequestId = null,
    /// Borrowed only until create/load returns; receives canonical ACP frames.
    acp_output: ?*std.Io.Writer = null,
    acp_resume: bool = false,
    acp_client: ?AcpClient = null,
    launch: ?acp.Config.LaunchOverrides = null,
    log_file: ?[]const u8 = null,
    context_limit_overrides: ?[]const @import("../config/config_runtime.zig").context_limits.Override = null,
    additional_directories: ?[]const []const u8 = null,
    saved_directories_suppressed: ?bool = null,
    /// On startup rejection, caller owns this diagnostic with the host allocator.
    config_diagnostic: ?*?@import("../config/config_runtime.zig").ConfigDiagnostic = null,
    /// Borrowed; the opened session retains this process group instead of a
    /// fresh one, so a client's live shell handles survive session switches.
    managed_executions: ?*managed_execution.SharedRuntime = null,
};

pub const LoadOptions = struct {
    session_id: []const u8,
    workspace_root: []const u8,
    blobs: ?*queries.BlobStore = null,
    model: ?[]const u8 = null,
    permission_mode: ?types.PermissionMode = null,
    environment: ?*const std.process.Environ.Map = null,
    initialize_params: ?[]const u8 = null,
    startup_snapshot: ?*@import("engine/startup_config.zig").StartupState = null,
    acp_params: ?[]const u8 = null,
    acp_request_id: ?jsonrpc.RequestId = null,
    acp_output: ?*std.Io.Writer = null,
    acp_resume: bool = false,
    acp_client: ?AcpClient = null,
    launch: ?acp.Config.LaunchOverrides = null,
    log_file: ?[]const u8 = null,
    context_limit_overrides: ?[]const @import("../config/config_runtime.zig").context_limits.Override = null,
    additional_directories: ?[]const []const u8 = null,
    saved_directories_suppressed: ?bool = null,
    /// On startup rejection, caller owns this diagnostic with the host allocator.
    config_diagnostic: ?*?@import("../config/config_runtime.zig").ConfigDiagnostic = null,
    /// Borrowed; see `CreateOptions.managed_executions`.
    managed_executions: ?*managed_execution.SharedRuntime = null,
};

pub const Liveness = struct {
    attached: usize = 0,
    turns: usize = 0,
    background: usize = 0,
    interactions: usize = 0,
    retained_work: bool = false,
    /// Session command services (/review, /plan, ...). Like main's
    /// in-process jobs, they end with the last client's close; only idle
    /// parking and daemon keep-alive wait for them.
    services: bool = false,

    pub fn active(self: Liveness) bool {
        return self.retainsSession() or self.services;
    }

    /// Work that outlives the closing client and keeps the writer open.
    pub fn retainsSession(self: Liveness) bool {
        return self.attached != 0 or self.turns != 0 or self.background != 0 or self.interactions != 0 or self.retained_work;
    }
};

const BlobOwner = struct {
    // session_layout validates session identities to at most 255 bytes.
    session_id: [255]u8 = undefined,
    len: u8,
    persistent: bool,

    fn id(self: *const BlobOwner) []const u8 {
        return self.session_id[0..self.len];
    }
};

pub const SessionHost = struct {
    alloc: Allocator,
    runtime: acp.ServerState,
    initial_cfg: ?acp.Config = null,
    environment: environment_mod.Environment,
    config_arena: ?std.heap.ArenaAllocator = null,
    events: event_log.EventLog,
    transcript: transcript_mod.TranscriptModel,
    background_presentations: background_projection.State = .{},
    interactions: interactions_mod.Broker,
    drafts: ?drafts_mod.Store = null,
    prompt_history: history_mod.Runtime = .{},
    blobs: ?*queries.BlobStore = null,
    memory_blobs: ?queries.BlobStore = null,
    pending_creation_warning: ?anyerror = null,
    blob_owner: ?BlobOwner = null,
    detail_binding: ?block_detail.Binding = null,
    file_completions: queries.FileCompletions = .{},
    command_services: command_services.State = .{},
    daemon_update: ?*@import("../update/service.zig").Daemon = null,
    backgrounds: background_mod.Runtime = .{},
    crew: crew_collector.Collector = .{},
    /// Every visual of this session. Guarded by `mutex`.
    visuals: visual_mod.VisualStore = .init(std.mem.Allocator.failing, null),
    /// Shared voice + co-drawing whiteboard for this session. Guarded by `mutex`.
    whiteboard: whiteboard_mod.WhiteboardStore = .init(std.mem.Allocator.failing),
    /// Live blocking interaction per visual id; both strings owned.
    visual_interactions: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Lazy per-session ticker thread driving active `tick_ms` animations.
    visual_ticker_mutex: std.Io.Mutex = .init,
    visual_ticker_wake: std.Io.Event = .unset,
    visual_ticker_thread: ?std.Thread = null,
    visual_ticker_stop: std.atomic.Value(bool) = .init(false),
    crew_mutex: std.Io.Mutex = .init,
    /// Maintenance borrows are counted by withSubagentHost. Its callbacks may
    /// read bounded local state, but never acquire dispatch/crew/host/broker
    /// locks, join tasks, or perform network waits. Dispatch/root-owned access
    /// instead relies on dispatch serialization and join-before-disable.
    subagent_host_mutex: std.Io.Mutex = .init,
    subagent_host_condition: std.Io.Condition = .init,
    subagent_host_borrowers: usize = 0,
    crew_roster: crew_model.Roster = .{},
    crew_stream: types.StreamState = .{},
    crew_worker_error: bool = false,
    crew_last_state: ?[]u8 = null,
    statusline_workspace: statusline_identity.Runtime = .{},
    statusline_workspace_buf: [std.fs.max_path_bytes * 4 + 515]u8 = undefined,
    statusline_published_workspace: ?u64 = null,
    last_foreground_context_tokens: ?u64 = null,
    status_compaction_root_id: u64 = 0,
    status_compaction_revision: u64 = 0,
    status_compaction_visible: bool = false,
    status_manual_compacting: bool = false,
    status_manual_elapsed_seconds: ?u64 = null,
    status_root_waiting: bool = false,
    status_cancelling: bool = false,
    /// Latest command-service sample. pollStatus takes it outside `mutex`
    /// (services publish notices under their own locks) and installs it
    /// under `mutex`; status projections advance its clocks in place.
    status_services_arena: ?std.heap.ArenaAllocator = null,
    status_services: []transcript_mod.ServiceProgress = &.{},
    status_services_sampled_ms: i64 = 0,
    /// Published service identity, excluding the client-advanced elapsed clock.
    status_services_fingerprint: u64 = servicesFingerprint(&.{}),
    // Two coalescing slots for actual wait edges, independent of dispatch work.
    wait_status_pending: std.atomic.Value(bool) = .init(false),
    wait_background_pending: std.atomic.Value(bool) = .init(false),
    progress_revision: progress_projection.Revision = .{},
    child_detail_revision: u64 = 0,
    /// Touched only by pollCommands, which never runs concurrently.
    child_approval: ?ChildApprovalRelay = null,
    /// AttentionRequired checkpoints queued by receiveInteraction for the
    /// maintenance pass. Leaf lock: taken under the broker (and, for a
    /// permission, the worker) mutex, and nothing is acquired inside it.
    attention_mutex: std.Io.Mutex = .init,
    pending_attention: std.ArrayList(PendingAttention) = .empty,
    pending_settings: command_runtime.PendingSettings = @splat(false),
    /// This launch's explicit permission-mode choice (`/permissions`, Settings).
    /// A session choice takes precedence over the shared profile.
    chosen_permission_mode: ?types.PermissionMode = null,
    /// The prompt of a foreground turn that failed for good, owned until the
    /// maintenance tick hands it back to an empty draft (main's composer
    /// restore). Guarded by `mutex`; the root thread never takes dispatch_mutex.
    failed_prompt: ?[]u8 = null,
    query_tasks: std.ArrayList(*QueryTask) = .empty,
    query_jobs: std.atomic.Value(usize) = .init(0),
    query_cancel: std.atomic.Value(bool) = .init(false),
    /// One pollCommands body at a time. Polls are not joinable workers: the
    /// registry's main thread, maintenance and request handlers all poll, so
    /// quiesce publishes query_cancel and waits here until the active poll
    /// leaves; a later poll observes query_cancel (both sides seq_cst).
    polling: std.atomic.Value(bool) = .init(false),
    polling_mutex: std.Io.Mutex = .init,
    polling_done: std.Io.Condition = .init,
    snapshot_sampled_hook: if (@import("builtin").is_test) ?TestHook else void = if (@import("builtin").is_test) null else {},
    poll_fence_hook: if (@import("builtin").is_test) ?TestHook else void = if (@import("builtin").is_test) null else {},
    cooperative_polling: bool = false,
    background_revision: std.atomic.Value(u64) = .init(0),
    pending_draft: ?drafts_mod.Snapshot = null,
    pending_presentation_id: ?[]const u8 = null,
    pending_recovery_turn_id: std.atomic.Value(u64) = .init(0),
    queued_drafts: std.ArrayList(drafts_mod.Snapshot) = .empty,
    maintenance_tasks: std.ArrayList(*MaintenanceTask) = .empty,
    maintenance_mutex: std.Io.Mutex = .init,
    maintenance_requested: std.atomic.Value(bool) = .init(false),
    maintenance_scheduled: std.atomic.Value(bool) = .init(false),
    accept_maintenance: std.atomic.Value(bool) = .init(false),
    parked_grants: []types.PermissionGrant = &.{},
    parked_mode: ?[]const u8 = null,
    parked_permission_mode: ?types.PermissionMode = null,
    quiesced: bool = false,
    remember_fresh_session: bool = false,
    reap_mutex: std.Io.Mutex = .init,
    command_connection: ?u64 = null,
    /// `/new` is connection-directed; only its requester can complete the question.
    new_question_mutex: std.Io.Mutex = .init,
    pending_new: ?struct { connection_id: u64, id: []const u8 } = null,
    resume_submission_fn: ?*const fn (*anyopaque, *SessionHost, u64, []const u8) anyerror!void = null,
    fail_submission_fn: ?*const fn (*anyopaque, *SessionHost, u64, ?jsonrpc.RequestId, anyerror) anyerror!void = null,
    command_policy: command_policy.State = .{},
    command_extensions: command_extension_state.State = .{},
    command_wizards: ?*command_wizards.State = null,
    admission: ?*admission_mod.State = null,
    pending_tree: ?PendingTree = null,
    title: []const u8 = "",
    title_origin: session_display_metadata.TitleOrigin = .untitled_fallback,
    connections: std.AutoHashMapUnmanaged(u64, Connection) = .empty,
    mutex: ModelMutex = .init,
    dispatch_mutex: std.Io.Mutex = .init,
    capture: bool = true,
    captured_error: ?anyerror = null,
    capture_output: ?*std.Io.Writer = null,
    capture_initialize: bool = false,
    turn_id: u64 = 0,
    started_root_id: ?u64 = null,
    wire_turn_id: [32]u8 = undefined,
    wire_turn_id_len: usize = 0,
    response_connection: ?u64 = null,
    new_session_context: ?*anyopaque = null,
    new_session_fn: ?*const fn (*anyopaque, *SessionHost) anyerror!*SessionHost = null,
    fork_fn: ?*const fn (*anyopaque, *SessionHost, ?u64) anyerror!*SessionHost = null,
    setting_changed_fn: ?*const fn (*anyopaque, *SessionHost, []const u8) anyerror!void = null,
    checkpoint_engine: permissions.PermissionEngine = .{},
    checkpoint_guard: checkpoint_policy.Policy.Guard = undefined,
    workspace_epoch: u64 = 0,
    running: std.atomic.Value(bool) = .init(false),
    idle_since_ms: ?i64 = null,
    daemon_event_ctx: ?*anyopaque = null,
    daemon_event_fn: ?*const fn (*anyopaque, []const u8) void = null,

    pub fn create(alloc: Allocator, cfg: acp.Config, options: CreateOptions) !*SessionHost {
        return open(alloc, cfg, options, null);
    }

    pub fn load(alloc: Allocator, cfg: acp.Config, options: LoadOptions) !*SessionHost {
        return open(alloc, cfg, .{
            .workspace_root = options.workspace_root,
            .blobs = options.blobs,
            .model = options.model,
            .permission_mode = options.permission_mode,
            .environment = options.environment,
            .initialize_params = options.initialize_params,
            .startup_snapshot = options.startup_snapshot,
            .acp_params = options.acp_params,
            .acp_request_id = options.acp_request_id,
            .acp_output = options.acp_output,
            .acp_resume = options.acp_resume,
            .acp_client = options.acp_client,
            .launch = options.launch,
            .log_file = options.log_file,
            .context_limit_overrides = options.context_limit_overrides,
            .additional_directories = options.additional_directories,
            .saved_directories_suppressed = options.saved_directories_suppressed,
            .config_diagnostic = options.config_diagnostic,
            .managed_executions = options.managed_executions,
        }, options.session_id);
    }

    fn open(alloc: Allocator, cfg: acp.Config, options: CreateOptions, session_id: ?[]const u8) !*SessionHost {
        const self = try alloc.create(SessionHost);
        errdefer alloc.destroy(self);
        var effective_cfg = cfg;
        effective_cfg.workspace_root_override = options.workspace_root;
        effective_cfg.startup_snapshot = options.startup_snapshot;
        if (options.model) |model| effective_cfg.model_override = model;
        effective_cfg.interactive_admission = options.acp_params == null;
        effective_cfg.allow_non_durable_create = session_id == null and options.acp_params == null and !@import("../hosts/target.zig").is_wasm;
        self.* = .{
            .alloc = alloc,
            .runtime = acp.runtimeState(alloc, effective_cfg, jsonrpc.Writer.initCallback(self, receiveAcp)),
            .initial_cfg = cfg,
            .environment = try environment_mod.Environment.init(alloc, options.environment),
            .events = event_log.EventLog.init(alloc),
            .visuals = .init(alloc, if (visual_mod.sandbox.supported) visual_mod.sandbox.runner() else null),
            .whiteboard = whiteboard_mod.WhiteboardStore.init(alloc),
            .transcript = transcript_mod.TranscriptModel.init(alloc),
            .blobs = options.blobs,
            .interactions = interactions_mod.Broker.init(alloc, ""),
            .remember_fresh_session = session_id == null and !@import("../hosts/target.zig").is_wasm,
        };
        self.initial_cfg.?.startup_snapshot = null;
        errdefer self.deinit();
        self.config_arena = std.heap.ArenaAllocator.init(alloc);
        try self.prepareConfiguredRuntime(options);
        if (options.managed_executions) |shared| self.shareManagedExecutions(shared);
        const config_alloc = self.config_arena.?.allocator();
        var binding = self.environment.bind();
        defer binding.deinit();
        self.capture_output = options.acp_output;
        defer self.capture_output = null;
        self.capture_initialize = true;
        defer self.capture_initialize = false;
        defer self.runtime.cfg.startup_snapshot = null;
        try self.invokeRaw("initialize", options.initialize_params orelse "{\"protocolVersion\":1,\"clientCapabilities\":{}}", options.acp_request_id orelse .{ .integer = 0 }, null);
        self.runtime.cfg.startup_snapshot = null;
        self.capture_initialize = false;
        if (!self.runtime.initialized) return error.ProviderUnavailable;
        if (options.permission_mode) |mode| {
            self.runtime.permission_mode = mode;
            self.chosen_permission_mode = mode;
        }
        const acp_params = if (options.acp_params) |params| try config_alloc.dupe(u8, params) else null;
        if (acp_params) |params| {
            try self.invokeRaw(if (session_id == null) "session/new" else if (options.acp_resume) "session/resume" else "session/load", params, options.acp_request_id, options.acp_client);
        } else if (session_id) |requested_id| {
            try self.invoke("session/load", .{ .sessionId = requested_id, .cwd = options.workspace_root, .mcpServers = &.{} });
        } else {
            try self.invoke("session/new", .{ .cwd = options.workspace_root, .mcpServers = &.{} });
        }
        const active = self.state() orelse return error.SessionNotFound;
        active.mcp_source = if (options.acp_params != null) .acp_supplied else .native;
        if (active.store == null and active.wasm_state == null) {
            if (active.deferred_model_persistence) {
                if (self.runtime.cfg.home_override orelse self.environment.map().get("HOME")) |home| {
                    if (@import("../config/settings_store.zig").Store.initFromHome(alloc, home, .read_only)) |opened| {
                        var profile = opened;
                        profile.deinit(alloc);
                    } else |err| switch (err) {
                        error.DurablePathUnsafe, error.PrivateStatePermissionsUnsupported => {
                            try @import("engine/sessions.zig").reportNonDurableCreateFailure(&self.runtime, err, false);
                            active.deferred_model_persistence = false;
                        },
                        else => return err,
                    }
                }
            }
            if (!active.deferred_model_persistence) try self.ensureMemoryBlobs();
        }
        try crew_runtime.initialize(self);
        self.interactions.deinit();
        self.interactions = interactions_mod.Broker.init(alloc, active.session_id);
        self.interactions.cooperative_pulse = cfg.cooperative_transport_pulse;
        self.interactions.setSink(.{ .ctx = self, .event_fn = receiveInteraction, .wait_fn = interactionWaitChanged });
        active.interaction_broker = &self.interactions;
        self.runtime.cfg.workspace_root_override = self.runtime.workspace_root;
        self.runtime.cfg.model_override = null;
        try self.refreshTitle();
        if (active.writable) |*writable| try self.transcript.setSession(try writable.childCapability(), active.workspace_root);
        if (!self.runtime.cfg.minimal_kernel) try command_extensions.initialize(self);
        if (active.store) |store| {
            const dir = try session_store.sessionDirPath(alloc, store.sessions_dir, active.session_id);
            defer alloc.free(dir);
            self.drafts = try drafts_mod.Store.open(alloc, dir);
        }
        if (self.drafts == null) self.drafts = drafts_mod.Store.initMemory(alloc);
        self.restoreVisuals();
        self.restoreWhiteboard();
        try self.initializeBackgrounds();
        try self.rebuildTranscript(false);
        try self.prepareRecoveryOnOpen();
        self.capture = false;
        if (self.pending_creation_warning) |err| {
            self.pending_creation_warning = null;
            try @import("engine/sessions.zig").reportNonDurableCreateFailure(&self.runtime, err, true);
        }
        self.idle_since_ms = io_mod.milliTimestamp();
        try command_wizards.startup(self);
        self.accept_maintenance.store(true, .release);
        if (self.maintenance_requested.load(.acquire)) self.requestMaintenance();
        return self;
    }

    /// Deinitializes members; the registry owns and frees the stable host allocation.
    pub fn deinit(self: *SessionHost) void {
        self.quiesce(true) catch |err| telemetry.log(.err, "host", .{}, "session shutdown failed err={s}", .{@errorName(err)});
        if (self.blobs) |blobs| if (self.blob_owner) |*owner| {
            if (!owner.persistent) blobs.releaseSession(owner.id()) catch |err| {
                telemetry.log(.err, "host", .{}, "unsaved session blob release failed err={s}", .{@errorName(err)});
            };
        };
        if (self.title.len != 0) self.alloc.free(self.title);
        self.statusline_workspace.deinit(self.alloc);
        if (self.status_services_arena) |*arena| arena.deinit();
        self.status_services_arena = null;
        self.status_services = &.{};
        self.crew.flush();
        self.crew.deinit();
        if (self.crew_last_state) |bytes| self.alloc.free(bytes);
        types.freePermissionGrantSlice(self.alloc, self.parked_grants);
        self.runtime.deinit();
        self.connections.deinit(self.alloc);
        if (self.drafts) |*drafts| drafts.deinit();
        if (self.failed_prompt) |prompt| self.alloc.free(prompt);
        self.prompt_history.deinit(self.alloc);
        self.interactions.deinit();
        self.pending_attention.deinit(self.alloc);
        if (self.child_approval) |*relay| relay.deinit(self.alloc);
        self.transcript.deinit();
        self.visuals.deinit();
        self.whiteboard.deinit();
        {
            var bindings = self.visual_interactions.iterator();
            while (bindings.next()) |entry| {
                self.alloc.free(entry.key_ptr.*);
                self.alloc.free(entry.value_ptr.*);
            }
            self.visual_interactions.deinit(self.alloc);
        }
        self.background_presentations.deinit(self.alloc);
        if (self.memory_blobs) |*blobs| blobs.deinit();
        self.events.deinit();
        self.environment.deinit();
        if (self.config_arena) |*arena| arena.deinit();
    }

    /// The selected backend stays at this stable host address through teardown.
    pub fn memoryBlobStore(self: *SessionHost) ?*queries.BlobStore {
        return if (self.memory_blobs) |*blobs| blobs else null;
    }

    /// Caller owns dispatch, before taking a session-write lock. Existing
    /// attachments keep their original backend and stable blob identities.
    pub fn ensureMemoryBlobs(self: *SessionHost) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.memory_blobs != null) return;
        const active = self.state() orelse return error.SessionNotFound;
        const draft = if (self.drafts) |*value| value else null;
        if (draft) |store| store.mutex.lockUncancelable(io_mod.getIo());
        defer if (draft) |store| store.mutex.unlock(io_mod.getIo());
        if (draft) |store| {
            std.debug.assert(store.dir == null);
            if (store.current.draft.attachments.len != 0) return;
        }
        self.memory_blobs = queries.BlobStore.init(self.alloc);
        var nonce: [8]u8 = undefined;
        io_mod.getIo().random(&nonce);
        self.memory_blobs.?.nonce = std.mem.readInt(u64, &nonce, .little);
        self.blobs = self.memoryBlobStore();
        if (draft) |store| if (store.blobs != null) {
            store.blobs = self.blobs;
        };
        self.detail_binding = block_detail.Binding.init(self.blobs.?, active.session_id, active.session_id);
        self.transcript.setDetailRetainer(self.detail_binding.?.retainer());
    }

    pub fn shutdown(self: *SessionHost) !void {
        try self.quiesce(true);
    }

    fn quiesce(self: *SessionHost, comptime persist_usage: bool) !void {
        var binding = self.environment.bind();
        defer binding.deinit();
        // Shutdown may precede destruction, so retain ownership before the
        // active state disappears. Capturing this bounded identity cannot fail
        // and must never prevent cancellation or worker joins under OOM.
        if (self.blobs != null and self.blob_owner == null) {
            if (self.state()) |active| {
                std.debug.assert(active.session_id.len <= 255);
                self.blob_owner = .{ .len = @intCast(active.session_id.len), .persistent = active.writable != null or active.wasm_state != null };
                @memcpy(self.blob_owner.?.session_id[0..active.session_id.len], active.session_id);
            }
        }
        if (!self.quiesced) {
            // Stop flags -> wake waiters -> join every task -> free what they read.
            self.query_cancel.store(true, .seq_cst);
            self.accept_maintenance.store(false, .release);
            self.interactions.cancelAll();
            command_services.requestStop(self);
            self.runtime.side_services.requestStop();
            // ACP permission and elicitation waits use the outbound condition,
            // not the broker. Wake them before joining any hosted root.
            acp.cancelRuntime(&self.runtime);
            self.backgrounds.requestShutdown();
            // A poll running on another thread (registry tick, request handler)
            // reads command services, side services and roots freed below.
            self.stopVisualTicker();
            self.awaitPollExit();
            self.maintenance_mutex.lockUncancelable(io_mod.getIo());
            for (self.maintenance_tasks.items) |task| task.deinit(self.alloc);
            self.maintenance_tasks.deinit(self.alloc);
            self.maintenance_tasks = .empty;
            self.maintenance_mutex.unlock(io_mod.getIo());
            // Queued checkpoints name turns of the runtime torn down below.
            self.attention_mutex.lockUncancelable(io_mod.getIo());
            self.pending_attention.clearAndFree(self.alloc);
            self.attention_mutex.unlock(io_mod.getIo());
            for (self.query_tasks.items) |task| task.deinit(self.alloc);
            self.query_tasks.deinit(self.alloc);
            self.query_tasks = .empty;
            self.backgrounds.join();
            acp.cancelAndReapActivePrompt(&self.runtime);
            self.runtime.workspace_capture.wait();
            // Maintenance crew sampling and read-only queries borrow this host.
            acp.disableSubagentHost(&self.runtime);
            self.runtime.side_services.deinit();
            self.backgrounds.deinit();
            self.command_policy.deinit(self.alloc);
            self.command_extensions.deinit(self.alloc);
            if (self.command_wizards) |wizard| wizard.deinit();
            self.command_wizards = null;
            if (self.admission) |admission| admission.deinit();
            self.admission = null;
            command_services.deinit(self);
            self.command_services = .{};
            self.file_completions.deinit(self.alloc);
            self.file_completions = .{};
            if (self.child_approval) |*relay| relay.deinit(self.alloc);
            self.child_approval = null;
            if (self.pending_tree) |*pending| pending.deinit(self.alloc);
            self.pending_tree = null;
            if (self.pending_draft) |*draft| draft.deinit();
            self.pending_draft = null;
            self.pending_recovery_turn_id.store(0, .release);
            for (self.queued_drafts.items) |*draft| draft.deinit();
            self.queued_drafts.deinit(self.alloc);
            self.queued_drafts = .empty;
            self.runtime.terminal_client.deinit();
            self.runtime.terminal_client = @import("../terminal/client.zig").Runtime.init(self.runtime.cfg.process_provider);
            self.quiesced = true;
        }
        // A failed usage flush retains the writer. Retry its release without
        // destroying the already joined workers and command resources again.
        if (persist_usage) try acp.releaseActiveSession(&self.runtime) else acp.abandonActiveSession(&self.runtime);
        if (self.memoryBlobStore()) |blobs| if (self.blob_owner) |owner| try blobs.releaseSession(owner.id());
        self.unloadColdState();
    }

    /// Releases heavy presentation, replay, interaction, and crew caches once
    /// the active runtime has been released. `reopen` rebuilds all of them
    /// from durable session history and visuals.json; `events.clear()` keeps
    /// `last_seq` monotonic and advances `snapshot_watermark = last_seq`.
    fn unloadColdState(self: *SessionHost) void {
        self.crew_mutex.lockUncancelable(io_mod.getIo());
        self.crew.flush();
        self.crew.deinit();
        self.crew = .{};
        self.crew_roster = .{};
        self.crew_stream = .{};
        self.crew_worker_error = false;
        if (self.crew_last_state) |bytes| self.alloc.free(bytes);
        self.crew_last_state = null;
        self.crew_mutex.unlock(io_mod.getIo());

        self.interactions.deinit();
        self.interactions = interactions_mod.Broker.init(self.alloc, "");

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.events.clear();
        const tool_registry = self.transcript.tool_registry;
        self.transcript.deinit();
        self.transcript = transcript_mod.TranscriptModel.init(self.alloc);
        self.transcript.tool_registry = tool_registry;
        self.detail_binding = null;
        self.visuals.deinit();
        self.visuals = .init(self.alloc, if (visual_mod.sandbox.supported) visual_mod.sandbox.runner() else null);
        self.whiteboard.deinit();
        self.whiteboard = whiteboard_mod.WhiteboardStore.init(self.alloc);
        {
            var bindings = self.visual_interactions.iterator();
            while (bindings.next()) |entry| {
                self.alloc.free(entry.key_ptr.*);
                self.alloc.free(entry.value_ptr.*);
            }
            self.visual_interactions.deinit(self.alloc);
            self.visual_interactions = .empty;
        }
        if (self.status_services_arena) |*arena| arena.deinit();
        self.status_services_arena = null;
        self.status_services = &.{};
        self.status_services_sampled_ms = 0;
        self.status_services_fingerprint = servicesFingerprint(&.{});
        if (self.failed_prompt) |prompt| self.alloc.free(prompt);
        self.failed_prompt = null;
        self.statusline_workspace.deinit(self.alloc);
        self.statusline_workspace = .{};
        self.statusline_published_workspace = null;
    }

    /// Releases remaining session-owned resources after durable removal while
    /// leaving the shell valid for immediate `state() == null` inspection until
    /// the registry evicts and destroys the entry.
    pub fn releaseRemovedResources(self: *SessionHost) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.connections.deinit(self.alloc);
        self.connections = .empty;
        self.background_presentations.deinit(self.alloc);
        self.background_presentations = .{};
        if (self.title.len != 0) {
            self.alloc.free(self.title);
            self.title = "";
        }
        self.mutex.unlock(io_mod.getIo());
        if (self.drafts) |*drafts| {
            drafts.deinit();
            self.drafts = null;
        }
        self.prompt_history.deinit(self.alloc);
        self.prompt_history = .{};
        types.freePermissionGrantSlice(self.alloc, self.parked_grants);
        self.parked_grants = &.{};
        if (self.memory_blobs) |*blobs| {
            if (self.blobs == blobs) self.blobs = null;
            blobs.deinit();
            self.memory_blobs = null;
        }
    }

    pub fn requestMaintenance(self: *SessionHost) void {
        if (self.query_cancel.load(.acquire)) return;
        self.maintenance_requested.store(true, .release);
        if (!self.accept_maintenance.load(.acquire)) return;
        if (comptime @import("builtin").single_threaded) return;
        if (self.runtime.cfg.cooperative) return;
        if (self.maintenance_scheduled.swap(true, .acq_rel)) return;
        self.maintenance_mutex.lockUncancelable(io_mod.getIo());
        defer self.maintenance_mutex.unlock(io_mod.getIo());
        if (self.query_cancel.load(.acquire)) {
            self.maintenance_scheduled.store(false, .release);
            return;
        }
        reapFinished(MaintenanceTask, self.alloc, &self.maintenance_tasks);
        const task = self.alloc.create(MaintenanceTask) catch {
            self.maintenance_scheduled.store(false, .release);
            return;
        };
        task.* = .{ .host = self };
        self.maintenance_tasks.ensureUnusedCapacity(self.alloc, 1) catch {
            self.alloc.destroy(task);
            self.maintenance_scheduled.store(false, .release);
            return;
        };
        task.thread = io_mod.spawnThread(.{}, MaintenanceTask.run, .{task}) catch {
            self.alloc.destroy(task);
            self.maintenance_scheduled.store(false, .release);
            return;
        };
        self.maintenance_tasks.appendAssumeCapacity(task);
    }

    pub fn requestMaintenanceFromContext(raw: *anyopaque) void {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        self.requestMaintenance();
    }

    /// Caller holds the list's lock. Joins and frees tasks whose run has
    /// returned, so a live session retains only workers still running.
    fn reapFinished(comptime Task: type, alloc: Allocator, tasks: *std.ArrayList(*Task)) void {
        var index: usize = 0;
        while (index < tasks.items.len) {
            const task = tasks.items[index];
            if (!task.done.load(.acquire)) {
                index += 1;
                continue;
            }
            _ = tasks.swapRemove(index);
            task.deinit(alloc);
        }
    }

    /// Caller has published query_cancel (seq_cst). A pollCommands that set
    /// `polling` before that store is still reading what quiesce frees, so
    /// wait for it; any later poll observes query_cancel and returns early.
    fn awaitPollExit(self: *SessionHost) void {
        self.polling_mutex.lockUncancelable(io_mod.getIo());
        defer self.polling_mutex.unlock(io_mod.getIo());
        while (self.polling.load(.seq_cst)) self.polling_done.waitUncancelable(io_mod.getIo(), &self.polling_mutex);
    }

    fn leavePoll(self: *SessionHost) void {
        self.polling_mutex.lockUncancelable(io_mod.getIo());
        defer self.polling_mutex.unlock(io_mod.getIo());
        self.polling.store(false, .seq_cst);
        self.polling_done.broadcast(io_mod.getIo());
    }

    fn interactionWaitChanged(raw: *anyopaque, cancel_flag: *const std.atomic.Value(bool), entering: bool) void {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        var changed = false;
        self.backgrounds.coordinator.mutex.lockUncancelable(io_mod.getIo());
        for (self.backgrounds.roots.items) |root| {
            if (&root.state.cancel_flag != cancel_flag) continue;
            const now_ms = io_mod.milliTimestamp();
            var wait_transition = false;
            if (entering) {
                wait_transition = root.pending_interactions.fetchAdd(1, .acq_rel) == 0;
                if (wait_transition) root.interaction_wait_started_ms = now_ms;
            } else {
                wait_transition = root.pending_interactions.fetchSub(1, .acq_rel) == 1;
                if (wait_transition) {
                    root.interaction_wait_elapsed_ms +|= @max(0, now_ms -| root.interaction_wait_started_ms);
                    root.interaction_wait_started_ms = 0;
                }
            }
            if (wait_transition) {
                if (root.owner.was_backgrounded and root.owner.state != .foreground_running)
                    self.wait_background_pending.store(true, .release)
                else
                    self.wait_status_pending.store(true, .release);
            }
            changed = true;
            break;
        }
        self.backgrounds.coordinator.mutex.unlock(io_mod.getIo());
        if (changed) {
            _ = self.backgrounds.generation.fetchAdd(1, .acq_rel);
            self.requestMaintenance();
        }
    }

    fn rootWasCancelled(self: *SessionHost, root_id: u64) bool {
        self.backgrounds.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.backgrounds.coordinator.mutex.unlock(io_mod.getIo());
        for (self.backgrounds.roots.items) |root| {
            if (root.owner.id == root_id and root.owner.context == @as(*anyopaque, @ptrCast(root))) return root.state.cancel_flag.load(.acquire);
        }
        return false;
    }

    /// Callbacks cannot re-enter restore/disable on their borrowing thread or
    /// wait for dispatch-owned work. No child-host pointer may escape.
    pub fn withSubagentHost(self: *SessionHost, context: anytype, comptime callback: anytype) @TypeOf(callback(context, @as(?*@import("../subagent/tool_host.zig").Runtime, null))) {
        self.subagent_host_mutex.lockUncancelable(io_mod.getIo());
        const child = self.runtime.dispatch_subagent_host;
        if (child != null) self.subagent_host_borrowers += 1;
        self.subagent_host_mutex.unlock(io_mod.getIo());
        if (child == null) return callback(context, null);
        const safety = @import("builtin").mode == .Debug or @import("builtin").mode == .ReleaseSafe;
        var frame: if (safety) ChildHostBorrowFrame else void = if (safety) .{
            .owner = self,
            .thread_id = if (@import("builtin").single_threaded) 0 else std.Thread.getCurrentId(),
            .previous = child_host_borrow_frame,
        } else {};
        if (safety) child_host_borrow_frame = &frame;
        defer {
            if (safety) child_host_borrow_frame = frame.previous;
            self.subagent_host_mutex.lockUncancelable(io_mod.getIo());
            self.subagent_host_borrowers -= 1;
            if (self.subagent_host_borrowers == 0) self.subagent_host_condition.broadcast(io_mod.getIo());
            self.subagent_host_mutex.unlock(io_mod.getIo());
        }
        return callback(context, child);
    }

    pub fn assertSubagentRootsJoined(self: *SessionHost) void {
        if (@import("builtin").mode != .Debug and @import("builtin").mode != .ReleaseSafe) return;
        self.backgrounds.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.backgrounds.coordinator.mutex.unlock(io_mod.getIo());
        for (self.backgrounds.roots.items) |root| {
            std.debug.assert(!root.owner.hasThread());
            std.debug.assert(!root.owner.state.live());
        }
    }

    /// Caller owns dispatch and has joined roots. Detach forbids acquisitions
    /// before waiting; the caller destroys the retired host after return.
    pub fn detachSubagentHost(self: *SessionHost) ?*@import("../subagent/tool_host.zig").Runtime {
        if (@import("builtin").mode == .Debug or @import("builtin").mode == .ReleaseSafe) {
            var frame = child_host_borrow_frame;
            while (frame) |borrow| : (frame = borrow.previous) {
                std.debug.assert(borrow.thread_id == if (@import("builtin").single_threaded) 0 else std.Thread.getCurrentId());
                std.debug.assert(borrow.owner != self);
            }
        }
        self.subagent_host_mutex.lockUncancelable(io_mod.getIo());
        defer self.subagent_host_mutex.unlock(io_mod.getIo());
        const retiring = self.runtime.dispatch_subagent_host;
        self.runtime.dispatch_subagent_host = null;
        self.subagent_host_condition.broadcast(io_mod.getIo());
        while (self.subagent_host_borrowers != 0) self.subagent_host_condition.waitUncancelable(io_mod.getIo(), &self.subagent_host_mutex);
        return retiring;
    }

    pub fn publishSubagentHost(self: *SessionHost, child: *@import("../subagent/tool_host.zig").Runtime) void {
        self.subagent_host_mutex.lockUncancelable(io_mod.getIo());
        defer self.subagent_host_mutex.unlock(io_mod.getIo());
        std.debug.assert(self.runtime.dispatch_subagent_host == null and self.subagent_host_borrowers == 0);
        child.approvals.setObserver(.{ .ctx = self, .notify_fn = requestMaintenanceFromContext });
        self.runtime.dispatch_subagent_host = child;
    }

    /// A child's approval waits in the subagent registry. The first pending
    /// one is relayed into the broker so every client can answer it, and the
    /// answer is routed back; a cancelled interaction denies, as in main.
    fn pollChildApproval(self: *SessionHost) !void {
        const ChildHost = @import("../subagent/tool_host.zig").Runtime;
        if (self.child_approval) |*relay| settle: {
            const Answer = union(enum) { pending, answered: interactions_mod.Response, cancelled, closed };
            const answer: Answer = if (self.interactions.take(self.alloc, relay.interaction_id)) |taken|
                if (taken) |value| .{ .answered = value } else .pending
            else |err| switch (err) {
                error.Canceled => .cancelled,
                // The broker was replaced; the request is offered again.
                error.InteractionClosed => .closed,
                else => return err,
            };
            switch (answer) {
                .closed => {},
                .pending => {
                    const live = self.withSubagentHost(relay.request_id, struct {
                        fn read(request_id: []const u8, child: ?*ChildHost) bool {
                            return if (child) |host| host.approvals.hasRequest(request_id) else false;
                        }
                    }.read);
                    if (live) break :settle;
                    // The child's work ended or moved on; retire its prompt.
                    self.interactions.discard(relay.interaction_id);
                },
                .answered, .cancelled => {
                    var decision = switch (answer) {
                        .answered => |value| blk: {
                            var response = value;
                            defer response.deinit();
                            break :blk try interactions_mod.Broker.permissionResponse(self.alloc, response);
                        },
                        else => permission_request.OwnedPermissionResponse.init(self.alloc, .deny, null),
                    };
                    defer decision.deinit();
                    const Resolve = struct { relay: *const ChildApprovalRelay, decision: *const permission_request.OwnedPermissionResponse };
                    const resolved = self.withSubagentHost(Resolve{ .relay = relay, .decision = &decision }, struct {
                        fn resolve(args: Resolve, child: ?*ChildHost) approval_registry.Error!approval_registry.ResolveResult {
                            const host = child orelse return error.RegistryClosed;
                            return host.resolveApproval(.{
                                .root_turn_id = args.relay.root_turn_id,
                                .request_id = args.relay.request_id,
                                .child_id = args.relay.child_id,
                                .work_id = args.relay.work_id,
                                .decision = args.decision.decision,
                                .feedback = args.decision.feedback,
                            });
                        }
                    }.resolve) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => blk: {
                            telemetry.log(.info, "subagent", .{}, "relayed approval response dropped child_id={s} outcome={s}", .{ relay.child_id, @errorName(err) });
                            break :blk .rejected;
                        },
                    };
                    // `/crew` models the main agent only: a background root's
                    // child approvals never count.
                    if (resolved == .accepted and !decision.decision.isDenied() and self.backgrounds.coordinator.foregroundId() == relay.root_turn_id) {
                        self.crew.approvalGranted(relay.display_id, relay.label);
                    }
                },
            }
            relay.deinit(self.alloc);
            self.child_approval = null;
        }
        if (self.child_approval != null) return;
        var pending = (try self.withSubagentHost(self.alloc, struct {
            fn read(alloc: Allocator, child: ?*ChildHost) !?approval_registry.PendingRequest {
                const host = child orelse return null;
                return host.pendingApprovalRequest(alloc);
            }
        }.read)) orelse return;
        defer pending.deinit(self.alloc);
        const request = pending.request.view();
        const child_work = request.child_work.?;
        const interaction_id = try self.interactions.openPermission(self.alloc, request, .{ .id = "", .name = "", .arguments_json = "" }, null, .{});
        errdefer self.interactions.discard(interaction_id);
        var relay: ChildApprovalRelay = .{
            .interaction_id = try self.alloc.dupe(u8, interaction_id),
            .request_id = &.{},
            .child_id = &.{},
            .work_id = &.{},
            .root_turn_id = request.root_turn_id,
            .display_id = request.id,
            .label = &.{},
        };
        errdefer relay.deinit(self.alloc);
        relay.request_id = try self.alloc.dupe(u8, child_work.request_id);
        relay.child_id = try self.alloc.dupe(u8, child_work.child_id);
        relay.work_id = try self.alloc.dupe(u8, child_work.work_id);
        relay.label = try self.alloc.dupe(u8, request.label);
        self.child_approval = relay;
    }

    pub fn state(self: *SessionHost) ?*State {
        return if (self.runtime.active_session) |*active| active else null;
    }

    /// Caller holds dispatch_mutex, but not either model/write mutex. Selection
    /// has already staged its model string; a returned post-rename error still
    /// requires that infallible model/provider commit by the caller.
    pub fn activateModelStorage(self: *SessionHost, provider: model_provider.ProviderId, model: []const u8, fast_mode: bool) !?error{DurableReplacePostRenameFailed} {
        const active = self.state() orelse return error.SessionNotFound;
        std.debug.assert(active.deferred_model_persistence and active.store == null and active.writable == null);
        std.debug.assert(active.session_rt.agent.history.items.len == 0 and self.backgrounds.roots.items.len == 0);
        if (!provider.isSelected()) return error.InvalidProvider;
        try session_codec.validateModelPreference(model);
        var store = (if (self.runtime.cfg.home_override) |home|
            session_store.Store.initFromHome(self.alloc, home, active.workspace_root)
        else
            session_store.Store.init(self.alloc, active.workspace_root)) catch |err| {
            if (err == error.OutOfMemory) return err;
            try @import("engine/sessions.zig").reportNonDurableCreateFailure(&self.runtime, err, false);
            try self.ensureMemoryBlobs();
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            active.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer active.session_write_mutex.unlock(io_mod.getIo());
            active.deferred_model_persistence = false;
            return null;
        };
        var store_owned = true;
        defer if (store_owned) store.deinit(self.alloc);
        var usage = try active.session_rt.usage.snapshot(self.alloc);
        defer usage.deinit(self.alloc);
        var permission_state = try active.session_rt.snapshotPermissionState(self.alloc);
        defer permission_state.deinit(self.alloc);
        const now = io_mod.milliTimestamp();
        var writable = store.startWritableSession(self.alloc, .{
            .id = active.session_id,
            .origin_workspace_root = @constCast(active.workspace_root),
            .workspace_root = @constCast(active.workspace_root),
            .created_at_ms = now,
            .updated_at_ms = now,
            .conversation_language = active.session_rt.languageSnapshot(),
            .preferences = .{ .provider = provider, .model = @constCast(model), .effort = active.effort, .fast_mode = fast_mode },
            .history = &.{},
            .total_input_tokens = usage.input_tokens,
            .total_output_tokens = usage.output_tokens,
            .usage = usage,
            .permission_state = permission_state,
        }) catch |err| {
            if (err == error.OutOfMemory) return err;
            try @import("engine/sessions.zig").reportNonDurableCreateFailure(&self.runtime, err, true);
            try self.ensureMemoryBlobs();
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            active.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer active.session_write_mutex.unlock(io_mod.getIo());
            active.deferred_model_persistence = false;
            return null;
        };
        var writable_owned = true;
        defer if (writable_owned) {
            _ = store.discardPristineStartedSession(self.alloc, &writable);
        };
        const dir = try session_store.sessionDirPath(self.alloc, store.sessions_dir, active.session_id);
        defer self.alloc.free(dir);
        const capability = try writable.childCapability();
        var background_store = try @import("../session/background_turn_store.zig").Store.init(self.alloc, &writable, active.session_id);
        var background_owned = true;
        defer if (background_owned) background_store.deinit();
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            try self.transcript.setSession(null, active.workspace_root);
        }
        // Publish the exact in-memory draft last. After this returns authority,
        // every remaining transfer is infallible, including an uncertain sync.
        const persistence_error = try self.drafts.?.persistTo(dir);
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            active.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer active.session_write_mutex.unlock(io_mod.getIo());
            active.store = store;
            store_owned = false;
            active.writable = writable;
            writable_owned = false;
            active.deferred_model_persistence = false;
            self.backgrounds.store.?.deinit();
            self.backgrounds.store = background_store;
            background_owned = false;
            self.backgrounds.store.?.rebindCanonical(&active.writable.?);
            self.backgrounds.binding.?.writable = &active.writable.?;
            self.transcript.capability = capability;
        }
        active.session_rt.configureWebFetchArtifacts(self.alloc, dir);
        acp.enableSubagentHost(&self.runtime);
        self.backgrounds.binding.?.subagent_host = self.runtime.dispatch_subagent_host;
        return persistence_error;
    }

    pub fn id(self: *SessionHost) []const u8 {
        return self.state().?.session_id;
    }

    pub fn attach(self: *SessionHost, connection: Connection) !void {
        var needs_ticker = false;
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            try self.connections.put(self.alloc, connection.id, connection);
            self.idle_since_ms = null;
            if (self.visuals.nextTickDeadlineMs(io_mod.milliTimestamp()) != null) needs_ticker = true;
        }
        if (needs_ticker) self.ensureVisualTicker() else self.wakeVisualTicker();
    }

    pub fn hasTerminalConnection(self: *SessionHost) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var connected = self.connections.valueIterator();
        while (connected.next()) |client| {
            if (!client.acp and client.presentation == .terminal) return true;
        }
        return false;
    }

    pub fn hasConnection(self: *SessionHost, connection_id: u64) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.connections.contains(connection_id);
    }

    pub fn detach(self: *SessionHost, connection_id: u64) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.background_presentations.detach(connection_id);
        return self.connections.remove(connection_id);
    }

    /// Cancels only this connection's foreground prompt. EOF/explicit cancel
    /// finish gracefully; raw connection loss retains durable recovery state.
    /// Other clients' roots and broker interactions survive.
    pub fn cancelConnectionPrompt(self: *SessionHost, connection_id: u64, reason: background_mod.StopReason) !void {
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer self.dispatch_mutex.unlock(io_mod.getIo());
        var binding = self.environment.bind();
        defer binding.deinit();
        if (self.backgrounds.foreground()) |root| {
            const active: ?*acp.ActivePrompt = if (root.context) |context| @ptrCast(@alignCast(context)) else null;
            if (active != null and active.?.origin_connection_id == connection_id) {
                root.recordStopReason(reason);
                _ = self.backgrounds.cancelForeground();
                // Wake only this client's ACP permission/elicitation waits.
                // Broker cancellation follows the owned root's cancel flag.
                acp.cancelClientOutbound(&self.runtime, connection_id, false);
                self.reap_mutex.lockUncancelable(io_mod.getIo());
                defer self.reap_mutex.unlock(io_mod.getIo());
                if (comptime !@import("builtin").single_threaded) {
                    if (root.owner.takeThread()) |thread| {
                        @import("engine/prompt_test_controls.zig").noteReapBeforeJoin();
                        thread.join();
                    }
                }
            }
        }
        acp.reapRuntime(&self.runtime);
        // A failed terminal may already have cleared the foreground slot.
        // Joined root contexts retain the submitting owner and original cause.
        self.backgrounds.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.backgrounds.admission_mutex.unlock(io_mod.getIo());
        for (self.backgrounds.roots.items) |root| {
            const active: *acp.ActivePrompt = @ptrCast(@alignCast(root.context orelse continue));
            if (active.origin_connection_id != connection_id or root.owner.was_backgrounded) continue;
            if (root.owner.worker.interactiveAdmissionSnapshot() == .finalization_failed) {
                const failure = root.failure orelse error.TurnFinalizationDeliveryFailed;
                telemetry.log(.err, "session", root.telemetry_context, "shutdown finished prompt persistence failed err={s}", .{@errorName(failure)});
                return failure;
            }
        }
    }

    /// Called after cancellation under dispatch_mutex, before replacing any
    /// resources borrowed by the admitted foreground root.
    pub fn joinCancelledForegroundRoot(self: *SessionHost) void {
        if (comptime @import("builtin").single_threaded) return;
        {
            self.reap_mutex.lockUncancelable(io_mod.getIo());
            defer self.reap_mutex.unlock(io_mod.getIo());
            if (self.backgrounds.foreground()) |root| {
                if (root.owner.takeThread()) |thread| thread.join();
            }
        }
        // Completion may clear the foreground slot before cancellation reads it.
        self.reapCompletedRoots();
    }

    pub fn liveness(self: *SessionHost) Liveness {
        const pending = self.interactions.pendingCount();
        const roots = self.backgrounds.liveness();
        const services_active = command_services.active(self);
        const wizards_active = command_wizards.active(self) or admission_mod.active(self);
        const extensions_active = self.command_extensions.busy();
        const child_work = self.withSubagentHost({}, struct {
            fn read(_: void, child: ?*@import("../subagent/tool_host.zig").Runtime) bool {
                return if (child) |host| host.managed.hasRunningWork() else false;
            }
        }.read);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return .{
            .attached = self.connections.count(),
            .turns = roots.foreground,
            .background = roots.background + roots.queued,
            .interactions = pending,
            .retained_work = child_work or self.hasPendingRecovery() or self.query_jobs.load(.acquire) != 0 or wizards_active or extensions_active,
            .services = services_active,
        };
    }

    /// Creation and a quiesced plain-ACP rebuild install the same runtime owners.
    fn prepareConfiguredRuntime(self: *SessionHost, options: anytype) !void {
        const config_alloc = self.config_arena.?.allocator();
        if (options.launch) |launch| {
            self.runtime.cfg.launch = launch;
            if (launch.model) |model| self.runtime.cfg.launch.model = try config_alloc.dupe(u8, model);
        }
        if (options.context_limit_overrides) |limits| self.runtime.cfg.context_limit_overrides = try config_alloc.dupe(@import("../config/config_runtime.zig").context_limits.Override, limits);
        if (options.additional_directories) |directories| {
            const owned = try config_alloc.alloc([]const u8, directories.len);
            for (directories, owned) |directory, *destination| destination.* = try config_alloc.dupe(u8, directory);
            self.runtime.cfg.additional_directories = owned;
        }
        if (options.saved_directories_suppressed) |suppressed| self.runtime.cfg.saved_directories_suppressed = suppressed;
        try self.environment.setLogPath(options.log_file orelse self.runtime.cfg.log_file);
        self.runtime.cfg.log_file = self.environment.log_path;
        try acp.prepareRuntime(&self.runtime);
        self.runtime.interaction_broker = &self.interactions;
        self.runtime.output_context = self;
        self.runtime.output_event_fn = receiveWorkerEvent;
        self.runtime.environment = &self.environment;
        self.runtime.startup_config_diagnostic = options.config_diagnostic;
        self.runtime.command_host = self;
        self.runtime.change_tracker = &self.command_services.change_tracker;
        self.runtime.output_finished_fn = promptFinished;
        if (self.runtime.cfg.cooperative_transport_pulse) |pulse| {
            self.runtime.cooperative_transport_context = pulse.ctx;
            self.runtime.cooperative_transport_pulse_fn = pulse.run;
        }
    }

    pub fn reopen(self: *SessionHost, options: LoadOptions) !void {
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer self.dispatch_mutex.unlock(io_mod.getIo());
        if (self.state() != null) return;
        // A plain ACP snapshot or a client's captured environment is that
        // launch's process configuration (provider, model, credentials), so it
        // rebuilds the runtime instead of reusing a previous client's choices.
        const reinitialize = options.startup_snapshot != null or options.environment != null;
        if (reinitialize) {
            std.debug.assert(self.quiesced);
            std.debug.assert(!self.backgrounds.liveness().active());
            std.debug.assert(self.interactions.pendingCount() == 0);
            self.mutex.lockUncancelable(io_mod.getIo());
            std.debug.assert(self.connections.count() == 0);
            self.mutex.unlock(io_mod.getIo());
            const environment = try environment_mod.Environment.init(self.alloc, options.environment);
            const outbound_request_ids = self.runtime.outbound_request_ids;
            self.runtime.deinit();
            self.environment.deinit();
            self.environment = environment;
            self.chosen_permission_mode = null;
            var cfg = self.initial_cfg.?;
            cfg.workspace_root_override = options.workspace_root;
            cfg.startup_snapshot = options.startup_snapshot;
            cfg.interactive_admission = false;
            if (options.model) |model| cfg.model_override = model;
            self.runtime = acp.runtimeState(self.alloc, cfg, jsonrpc.Writer.initCallback(self, receiveAcp));
            self.runtime.outbound_request_ids = outbound_request_ids;
        }
        // Request-arena copy; restore is synchronous within routeAcpSession.
        defer self.runtime.cfg.startup_snapshot = null;
        var binding = self.environment.bind();
        defer binding.deinit();
        self.capture = true;
        defer self.capture = false;
        self.quiesced = false;
        self.runtime.cfg.interactive_admission = options.acp_params == null;
        errdefer self.quiesce(true) catch |err| telemetry.log(.err, "host", .{}, "session reopen cleanup failed err={s}", .{@errorName(err)});
        self.capture_output = options.acp_output;
        defer self.capture_output = null;
        // Quiescence joins side workers but deliberately latches their stop bit.
        // Frozen lifecycle handlers retain this field's address across reopen.
        self.runtime.side_services = .{};
        if (reinitialize) {
            if (self.config_arena) |*arena| _ = arena.reset(.free_all);
            try self.prepareConfiguredRuntime(options);
            self.capture_initialize = true;
            defer self.capture_initialize = false;
            try self.invokeRaw("initialize", options.initialize_params orelse "{\"protocolVersion\":1,\"clientCapabilities\":{}}", options.acp_request_id orelse .{ .integer = 0 }, null);
            if (!self.runtime.initialized) return error.ProviderUnavailable;
            self.runtime.cfg.workspace_root_override = self.runtime.workspace_root;
            self.runtime.cfg.model_override = null;
            if (options.permission_mode) |mode| {
                self.runtime.permission_mode = mode;
                self.chosen_permission_mode = mode;
            }
        }
        if (options.managed_executions) |shared| self.shareManagedExecutions(shared);
        if (options.acp_params) |params| {
            const owned = try self.config_arena.?.allocator().dupe(u8, params);
            try self.invokeRaw(if (options.acp_resume) "session/resume" else "session/load", owned, options.acp_request_id, options.acp_client);
        } else {
            try self.invoke("session/load", .{ .sessionId = options.session_id, .cwd = options.workspace_root, .mcpServers = &.{} });
        }
        const active = self.state() orelse return error.SessionNotFound;
        active.mcp_source = if (options.acp_params != null) .acp_supplied else .native;
        if (comptime !@import("../hosts/target.zig").is_wasm) {
            if (self.drafts) |*prior| if (active.store) |store| {
                const dir = try session_store.sessionDirPath(self.alloc, store.sessions_dir, active.session_id);
                defer self.alloc.free(dir);
                if (prior.indeterminate) {
                    var restored = try drafts_mod.Store.open(self.alloc, dir);
                    errdefer restored.deinit();
                    if (self.blobs) |blobs| try restored.bindBlobs(blobs, active.session_id);
                    prior.deinit();
                    self.drafts = restored;
                } else if (prior.dir == null) try prior.reattachDirectory(dir);
            };
        }
        if (comptime !@import("../hosts/target.zig").is_wasm) {
            self.runtime.side_services.setPlannerEnabled(self.runtime.progress_tracker);
            if (!self.runtime.cfg.minimal_kernel and self.runtime.cfg.interactive_admission) {
                try self.runtime.side_services.configure(self.alloc);
                self.runtime.side_services.startSession(active.session_id);
            }
        }
        try crew_runtime.initialize(self);
        self.interactions.deinit();
        self.interactions = interactions_mod.Broker.init(self.alloc, active.session_id);
        self.interactions.cooperative_pulse = self.runtime.cfg.cooperative_transport_pulse;
        self.interactions.setSink(.{ .ctx = self, .event_fn = receiveInteraction, .wait_fn = interactionWaitChanged });
        active.interaction_broker = &self.interactions;
        types.freePermissionGrantSlice(self.alloc, active.session_grants);
        active.session_grants = self.parked_grants;
        self.parked_grants = &.{};
        if (options.acp_params == null) {
            if (self.parked_mode) |mode| active.mode = mode;
            if (self.parked_permission_mode) |mode| active.permission_mode = mode;
        }
        self.parked_mode = null;
        self.parked_permission_mode = null;
        self.restoreVisuals();
        self.restoreWhiteboard();
        try self.initializeBackgrounds();
        if (active.writable) |*writable| try self.transcript.setSession(try writable.childCapability(), active.workspace_root);
        try self.rebuildTranscript(false);
        try self.prepareRecoveryOnOpen();
        try self.refreshTitle();
        self.idle_since_ms = null;
        self.query_cancel.store(false, .release);
        if (!self.runtime.cfg.minimal_kernel) try command_extensions.initialize(self);
        self.capture = false;
        try command_wizards.startupLocked(self);
        self.accept_maintenance.store(true, .release);
        if (self.maintenance_requested.load(.acquire)) self.requestMaintenance();
    }

    fn prepareRecoveryOnOpen(self: *SessionHost) !void {
        self.pending_recovery_turn_id.store(0, .release);
        if (!self.runtime.cfg.interactive_admission) return;
        const current = self.state() orelse return;
        const policy: struct { turn_id: u64, unclean: bool, uncertain: bool } = policy: {
            current.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer current.session_write_mutex.unlock(io_mod.getIo());
            const writable = if (current.writable) |*value| value else return;
            const checkpoint = writable.state.recovery_checkpoint orelse return;
            if (checkpoint.cause == .compaction_prepared) {
                telemetry.event(.debug, "session", "auto_continue_skipped", .{ .session_id = self.id() }, "cause=compaction_prepared", .{});
                return;
            }
            const unclean = writable.log.previous_owner_died or session_log.recoveryWasAsked(&writable.log.dir);
            if (unclean) session_log.markRecoveryAsked(self.alloc, &writable.log.dir);
            break :policy .{ .turn_id = checkpoint.turn_id, .unclean = unclean, .uncertain = checkpoint.tool_state == .uncertain };
        };
        if (policy.unclean) {
            telemetry.event(.info, "session", "auto_continue_suppressed", .{ .session_id = self.id(), .turn_id = policy.turn_id }, "reason=unclean_exit turn_id={d}", .{policy.turn_id});
            try self.notice(localized_text.text(.app_sessions, "recovery_unclean"), "warning", "recovery");
            return;
        }
        self.pending_recovery_turn_id.store(policy.turn_id, .release);
        try self.notice(localized_text.text(.app_sessions, if (policy.uncertain) "recovery_paused_uncertain" else "recovery_paused"), "warning", "recovery");
        self.requestMaintenance();
    }

    pub fn hasPendingRecovery(self: *const SessionHost) bool {
        return self.pending_recovery_turn_id.load(.acquire) != 0;
    }

    /// Caller holds dispatch_mutex. Only an unadorned control phrase resumes
    /// preserved work; new content retains ordinary interrupted-turn closure.
    pub fn continuesPausedRecovery(self: *SessionHost, draft: drafts_mod.Draft) bool {
        if (draft.attachments.len != 0 or draft.skills.len != 0 or !std.ascii.eqlIgnoreCase(std.mem.trim(u8, draft.text, " \t\r\n"), "continue")) return false;
        if (self.running.load(.acquire) or self.backgrounds.foreground() != null) return false;
        const current = self.state() orelse return false;
        current.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer current.session_write_mutex.unlock(io_mod.getIo());
        const writable = if (current.writable) |*value| value else return false;
        const checkpoint = writable.state.recovery_checkpoint orelse return false;
        return checkpoint.cause != .compaction_prepared;
    }

    fn maybeContinueRecoveryLocked(self: *SessionHost) !void {
        const turn_id = self.pending_recovery_turn_id.load(.acquire);
        if (turn_id == 0 or self.running.load(.acquire) or self.backgrounds.foreground() != null or self.pending_tree != null or self.command_services.compacting.load(.acquire) or admission_mod.hasPendingSubmission(self) or self.interactions.pendingCount() != 0) return;
        const current = self.state() orelse return;
        const current_turn = current_turn: {
            current.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer current.session_write_mutex.unlock(io_mod.getIo());
            const writable = if (current.writable) |*value| value else break :current_turn null;
            const checkpoint = writable.state.recovery_checkpoint orelse break :current_turn null;
            break :current_turn if (checkpoint.cause != .compaction_prepared) @as(?u64, checkpoint.turn_id) else null;
        };
        if (current_turn != turn_id) {
            self.pending_recovery_turn_id.store(0, .release);
            return;
        }
        const started = self.continueRecoveryLocked() catch |err| {
            self.pending_recovery_turn_id.store(0, .release);
            telemetry.event(.err, "session", "auto_continue_failed", .{ .session_id = self.id(), .turn_id = turn_id }, "err={s}", .{@errorName(err)});
            try self.notice(localized_text.text(.app_sessions, if (err == error.MissingApiKey) "recovery_sign_in" else "recovery_retry_resume"), "warning", "recovery");
            return;
        };
        if (started) self.pending_recovery_turn_id.store(0, .release);
    }

    fn continueRecoveryLocked(self: *SessionHost) !bool {
        var binding = self.environment.bind();
        defer binding.deinit();
        if (!try command_wizards.prepareRecoveryLocked(self)) {
            if (command_wizards.active(self)) return false;
            return error.MissingApiKey;
        }
        const active = try self.prepareBlocksPrompt("[]", true);
        errdefer acp.destroyHostedPrompt(active);
        var prepared = try self.prepareAcpPrompt(active, null, false);
        defer prepared.deinit();
        _ = prepared.commitPrompt();
        return true;
    }

    /// Reuses canonical ACP restoration for an exclusive view. Shared views
    /// replay through an origin writer and cannot replace product authority.
    pub fn restoreAcpFor(self: *SessionHost, client: *const Connection, msg: *jsonrpc.Message, writer: *jsonrpc.Writer) !bool {
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer self.dispatch_mutex.unlock(io_mod.getIo());
        self.mutex.lockUncancelable(io_mod.getIo());
        var shared = self.connections.count() > @intFromBool(self.connections.contains(client.id));
        self.mutex.unlock(io_mod.getIo());
        const roots = self.backgrounds.liveness();
        if (roots.background != 0 or roots.queued != 0) shared = true;
        if (self.backgrounds.foreground()) |root| {
            const active: ?*acp.ActivePrompt = if (root.context) |context| @ptrCast(@alignCast(context)) else null;
            if (active == null or active.?.connection_id != client.id) shared = true;
        }
        var binding = self.environment.bind();
        defer binding.deinit();
        self.runtime.last_session_restore_error = error.SessionRuntimeRejected;
        if (self.command_extensions.busy()) {
            try writer.writeError(self.alloc, msg.id, .{ .code = jsonrpc.ErrorCode.internal_error, .message = "Session is busy" });
            return false;
        }
        const sessions = @import("engine/sessions.zig");
        if (comptime @import("../hosts/target.zig").is_wasm) {
            if (std.mem.eql(u8, msg.method, "session/resume")) {
                try writer.writeError(self.alloc, msg.id, .{ .code = jsonrpc.ErrorCode.method_not_found, .message = "Method not available in the web core yet" });
            } else {
                try sessions.handleLoadWasmSessionForClient(&self.runtime, self.alloc, msg, writer);
            }
        } else if (shared) {
            try sessions.handleSharedRestoreSession(&self.runtime, self.alloc, msg, writer, client.currentLocale());
        } else {
            try sessions.handleRestoreForClient(&self.runtime, self.alloc, msg, if (std.mem.eql(u8, msg.method, "session/load")) .load else .reconnect, client.client_capabilities.elicitation, writer);
        }
        return self.runtime.last_session_restore_error == null;
    }

    pub fn dispatchFor(self: *SessionHost, connection_id: u64, msg: *jsonrpc.Message) !void {
        if (std.mem.eql(u8, msg.method, "session/prompt")) try self.pollCommands();
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer self.dispatch_mutex.unlock(io_mod.getIo());
        self.mutex.lockUncancelable(io_mod.getIo());
        const connection = self.connections.get(connection_id);
        self.mutex.unlock(io_mod.getIo());
        const capabilities = (connection orelse return error.SessionNotFound).client_capabilities;
        var binding = self.environment.bind();
        defer binding.deinit();
        self.response_connection = connection_id;
        defer self.response_connection = null;
        try acp_adapter.dispatchForClient(&self.runtime, msg, connection_id, capabilities);
        if (std.mem.eql(u8, msg.method, "session/prompt") and self.runtime.host_turn_id == null and self.backgrounds.foreground() == null) self.running.store(false, .release);
        // Attached clients learn ACP mode/model/effort changes as `/permissions` ones.
        if (std.mem.eql(u8, msg.method, "session/set_mode") or std.mem.eql(u8, msg.method, "session/set_config_option")) try self.publishConfig();
    }

    /// Advances queued work without a worker thread. Provider pulses may admit
    /// control messages but cannot recursively execute another queued task.
    pub fn poll(self: *SessionHost) !void {
        if (!self.runtime.cfg.cooperative and !@import("builtin").single_threaded) return self.pollCommands();
        if (self.cooperative_polling or self.query_cancel.load(.acquire)) return;
        self.cooperative_polling = true;
        defer self.cooperative_polling = false;
        _ = self.maintenance_requested.swap(false, .acq_rel);
        try self.publishInteractionWaitTransitions();
        self.dispatchPendingAttention();
        try self.pollCommands();
        if (self.query_tasks.items.len != 0) {
            const task = self.query_tasks.items[0];
            if (!task.started) task.run();
            if (task.done.load(.acquire)) {
                _ = self.query_tasks.orderedRemove(0);
                task.deinit(self.alloc);
            }
        }
        self.backgrounds.poll();
        try self.pollCommands();
    }

    /// Called under dispatch_mutex by the ACP adapter after target validation.
    pub fn cancelAcpSession(self: *SessionHost, connection_id: ?u64) void {
        const root = self.backgrounds.foreground() orelse return;
        const active: *acp.ActivePrompt = @ptrCast(@alignCast(root.context orelse return));
        if (connection_id != null and active.connection_id != connection_id) return;
        _ = self.backgrounds.cancelForeground();
        acp.cancelClientOutbound(&self.runtime, connection_id, true);
    }

    pub fn cancelAcpRequest(self: *SessionHost, connection_id: ?u64, request_id: jsonrpc.RequestId) void {
        if (!self.ownsAcpRequest(connection_id, request_id)) return;
        self.cancelAcpSession(connection_id);
    }

    pub fn ownsAcpRequest(self: *SessionHost, connection_id: ?u64, request_id: jsonrpc.RequestId) bool {
        const root = self.backgrounds.foreground() orelse return false;
        const active: *acp.ActivePrompt = @ptrCast(@alignCast(root.context orelse return false));
        if (connection_id != null and active.connection_id != connection_id) return false;
        const active_id = active.msg.id orelse return false;
        return acp_adapter.requestIdsEqual(active_id, request_id);
    }

    pub fn pollCommands(self: *SessionHost) !void {
        if (self.polling.swap(true, .seq_cst)) return;
        defer self.leavePoll();
        if (comptime @import("builtin").is_test) if (self.poll_fence_hook) |hook| hook.run(hook.ctx, self);
        if (self.query_cancel.load(.seq_cst)) return;
        if (self.state() == null) return;
        try command_runtime.poll(self);
        try admission_mod.poll(self);
        try self.pollStatus();
        try self.pollVisualTicks(io_mod.milliTimestamp());
        const children_changed = self.withSubagentHost({}, struct {
            fn read(_: void, child: ?*@import("../subagent/tool_host.zig").Runtime) bool {
                return if (child) |host| host.managed.takeStatusChanged() else false;
            }
        }.read);
        if (children_changed) try self.publishChildren();
        try self.pollChildApproval();
        {
            self.dispatch_mutex.lockUncancelable(io_mod.getIo());
            defer self.dispatch_mutex.unlock(io_mod.getIo());
            try self.restoreFailedPromptLocked();
            try self.pollTree();
            try self.file_completions.poll(self.alloc);
        }
        const revision = self.backgrounds.revision();
        if (revision != self.background_revision.load(.acquire)) {
            try self.publishBackground();
            self.background_revision.store(revision, .release);
        }
        try self.publishCrew(false);
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer self.dispatch_mutex.unlock(io_mod.getIo());
        try self.maybeContinueRecoveryLocked();
        if (self.pending_tree == null and !self.command_services.compacting.load(.acquire) and !admission_mod.hasPendingSubmission(self)) if (try self.backgrounds.takeFollowUp(self.alloc)) |queued| {
            var follow_up = queued;
            self.pending_presentation_id = follow_up.presentation_id;
            defer self.pending_presentation_id = null;
            if (follow_up.presentation_id != null and self.queued_drafts.items.len != 0) self.pending_draft = self.queued_drafts.orderedRemove(0);
            _ = self.submitBlocksLocked(follow_up.blocks) catch |err| {
                if (self.pending_draft) |draft| {
                    self.queued_drafts.insertAssumeCapacity(0, draft);
                    self.pending_draft = null;
                }
                try self.backgrounds.returnFollowUp(follow_up);
                return err;
            };
            follow_up.deinit(self.alloc);
        };
        try self.maybeReportBackgroundLocked();
    }

    fn maybeReportBackgroundLocked(self: *SessionHost) !void {
        // Plain ACP has no unsolicited turns; pending child results wait for
        // the client's next session/prompt, as they did before the daemon.
        if (!self.runtime.cfg.interactive_admission) return;
        if (self.running.load(.acquire) or self.backgrounds.foreground() != null or self.pending_tree != null or self.pending_draft != null or self.command_services.compacting.load(.acquire) or admission_mod.hasPendingSubmission(self) or self.interactions.pendingCount() != 0) return;
        if (self.hasPendingRecovery()) return;
        if (self.state()) |current| {
            current.session_write_mutex.lockUncancelable(io_mod.getIo());
            const paused = if (current.writable) |*writable| writable.state.recovery_checkpoint != null else false;
            current.session_write_mutex.unlock(io_mod.getIo());
            if (paused) return;
        }
        const background_ready = try self.backgrounds.hasPendingReports();
        const child_ready = if (comptime @import("builtin").single_threaded) false else if (!background_ready) ready: {
            const child = self.runtime.dispatch_subagent_host orelse break :ready false;
            break :ready try child.hasReadyResult();
        } else false;
        if (!background_ready and !child_ready) return;
        const store = if (self.drafts) |*value| value else return;
        if (!try store.isEmpty()) return;
        const report = try types.hostReminderText(self.alloc, "Report the completed background turns and subagent results to the user.");
        defer self.alloc.free(report);
        const blocks = try std.json.Stringify.valueAlloc(self.alloc, .{.{ .type = "text", .text = report }}, .{});
        defer self.alloc.free(blocks);
        const active = try self.prepareBlocksPrompt(blocks, false);
        errdefer acp.destroyHostedPrompt(active);
        var binding = self.environment.bind();
        defer binding.deinit();
        var prepared = try self.prepareAcpPrompt(active, null, true);
        defer prepared.deinit();
        _ = prepared.commitPrompt();
    }

    /// Navigation shares the stable process owner, never copies live runtime state.
    pub fn inheritManagedExecutions(self: *SessionHost, previous: *SessionHost) void {
        self.shareManagedExecutions(previous.runtime.managed_executions.?);
    }

    fn shareManagedExecutions(self: *SessionHost, shared: *managed_execution.SharedRuntime) void {
        if (self.runtime.managed_executions == shared) return;
        const retained = shared.retain();
        if (self.runtime.managed_executions) |old| old.release();
        self.runtime.managed_executions = retained;
    }

    pub fn newSession(self: *SessionHost) !*SessionHost {
        const callback = self.new_session_fn orelse return error.SessionRegistryUnavailable;
        return callback(self.new_session_context.?, self);
    }

    pub fn fork(self: *SessionHost, entry_id: ?u64) !*SessionHost {
        const callback = self.fork_fn orelse return error.SessionRegistryUnavailable;
        return callback(self.new_session_context.?, self, entry_id);
    }

    pub fn rename(self: *SessionHost, raw: []const u8) !void {
        const title = try session_display_metadata.validateTitle(raw);
        const active = self.state() orelse return error.SessionNotFound;
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        const writable = if (active.writable) |*value| value else return error.SessionPersistenceUnavailable;
        _ = try writable.renameConversation(self.alloc, title);
        try self.refreshTitle();
        self.notifySummary();
    }

    pub fn refreshTitle(self: *SessionHost) !void {
        const active = self.state() orelse return;
        const writable = if (active.writable) |*value| value else return;
        var origin: session_display_metadata.TitleOrigin = .literal;
        var next = try writable.conversationTitle(self.alloc) orelse derived: {
            const display = try session_display_metadata.deriveFromHistory(self.alloc, active.session_rt.agent.history.items);
            origin = display.title_origin;
            if (display.preview) |preview| self.alloc.free(preview);
            if (display.origin_workspace_root) |root| self.alloc.free(root);
            break :derived display.title;
        };
        errdefer self.alloc.free(next);
        var length: usize = 0;
        for (next) |byte| {
            if (byte < 0x20 or byte == 0x7f) continue;
            next[length] = byte;
            length += 1;
        }
        if (length != next.len) next = try self.alloc.realloc(next, length);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.title.len != 0) self.alloc.free(self.title);
        self.title = next;
        self.title_origin = origin;
    }

    fn configValue(self: *SessionHost, alloc: Allocator) !std.json.Value {
        const active = self.state() orelse return error.SessionNotFound;
        var paths: std.ArrayList([]const u8) = .empty;
        try paths.append(alloc, active.workspace_root);
        for (self.runtime.workspace_access.entries) |entry| if (entry.active) try paths.append(alloc, entry.path);
        return @import("snapshot_value.zig").borrow(alloc, .{
            .model = active.model,
            .provider = active.provider.label(),
            .effort = active.effort.label(),
            .fast_mode = active.fast_mode,
            .permission_mode = permissions.permissionModeLabel(active.permission_mode),
            .full_access_acknowledged = try command_policy.fullAccessAcknowledged(self, alloc),
            // False drives the terminal footer's "/provider to connect" hint.
            .credential_ready = self.runtime.cfg.auth_mode == .host_managed or active.credential_source != null,
            .workspaces = paths.items,
            .notifications = self.runtime.notifications,
        }, .{});
    }

    fn writeConfig(self: *SessionHost, writer: *std.Io.Writer) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        try std.json.Stringify.value(try self.configValue(arena.allocator()), .{}, writer);
    }

    pub fn publishConfig(self: *SessionHost) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"type\":\"config\",\"config\":");
        try self.writeConfig(&out.writer);
        try out.writer.writeByte('}');
        self.workspace_epoch +%= 1;
        var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, out.written(), .{});
        defer parsed.deinit();
        try self.publishEventLocked(parsed.value);
        try self.publishStatusLocked();
    }

    /// Adopts the foreground progress graph as one publication.
    /// The sampler calls this without holding the transcript mutex.
    pub fn adoptProgress(self: *SessionHost, graph_snapshot: *const progress_graph.Snapshot) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const revision = progress_projection.Revision.from(graph_snapshot);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (graph_snapshot.turn_id != 0 and graph_snapshot.turn_id != self.turn_id) return;
        if (self.progress_revision.eql(revision)) return;
        const progress = try progress_projection.project(arena.allocator(), graph_snapshot);
        try self.transcript.setProgress(progress);
        defer self.transcript.clearEvents();
        try self.flushTranscriptEventsLocked();
        try self.publishStatusLocked();
        self.progress_revision = revision;
    }

    pub fn checkpointPolicy(self: *SessionHost) !checkpoint_policy.Policy {
        const active = self.state() orelse return error.SessionNotFound;
        self.checkpoint_guard = .{ .ctx = self, .enter = enterPolicy, .leave = leavePolicy };
        return .{ .engine = &self.checkpoint_engine, .session = &active.session_rt.permission_state, .workspace_root = active.workspace_root, .guard = &self.checkpoint_guard };
    }

    fn enterPolicy(raw: *anyopaque) void {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        self.runtime.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        const active = self.state().?;
        active.session_rt.permission_state_lock.lockUncancelable(io_mod.getIo());
        self.checkpoint_engine.mode = active.permission_mode;
        self.checkpoint_engine.rules = active.permission_rules;
        self.checkpoint_engine.grants.items = active.session_grants;
    }

    fn leavePolicy(raw: *anyopaque) void {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        self.state().?.session_rt.permission_state_lock.unlock(io_mod.getIo());
        self.runtime.subagent_authority_mutex.unlock(io_mod.getIo());
    }

    pub fn sessionQueries(self: *SessionHost, alloc: Allocator) !queries.SessionQueries {
        const active = self.state() orelse return error.SessionNotFound;
        if (self.running.load(.acquire)) return error.SessionBusy;
        self.runtime.workspace_capture.wait();
        return .{ .alloc = alloc, .store = active.store orelse return error.SessionPersistenceUnavailable, .writer = if (active.writable) |*value| value else return error.SessionPersistenceUnavailable, .workspace_root = active.workspace_root, .policy = try self.checkpointPolicy() };
    }

    const visuals_file = "visuals.json";
    const whiteboard_file = "whiteboard.json";
    /// Larger scenes travel as a blob instead of inline on blocks and events.
    pub const visual_inline_scene_bytes = 256 * 1024;

    fn restoreWhiteboard(self: *SessionHost) void {
        self.restoreWhiteboardFallible() catch |err| telemetry.log(.warn, "host", .{ .session_id = self.id() }, "whiteboard restore failed err={s}", .{@errorName(err)});
    }

    fn restoreWhiteboardFallible(self: *SessionHost) !void {
        const dir_path = try self.sessionDir(self.alloc) orelse return;
        defer self.alloc.free(dir_path);
        var dir = try io_mod.openDirAbsoluteNoFollow(dir_path, .{});
        defer dir.close(io_mod.getIo());
        var file = io_mod.openExistingRegularFile(dir, whiteboard_file, .read_only) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer file.close(io_mod.getIo());
        const bytes = try io_mod.readFileToEnd(self.alloc, &file, 16 * 1024 * 1024);
        defer self.alloc.free(bytes);
        try self.whiteboard.importJson(bytes);
    }

    /// Caller holds `mutex`.
    pub fn persistWhiteboardLocked(self: *SessionHost) void {
        self.persistWhiteboardFallible() catch |err| telemetry.log(.warn, "host", .{ .session_id = self.id() }, "whiteboard persistence failed err={s}", .{@errorName(err)});
    }

    fn persistWhiteboardFallible(self: *SessionHost) !void {
        const dir_path = try self.sessionDir(self.alloc) orelse return;
        defer self.alloc.free(dir_path);
        const bytes = try self.whiteboard.exportJson(self.alloc, null);
        defer self.alloc.free(bytes);
        var dir: io_mod.VerifiedDir = .{ .dir = try io_mod.openDirAbsoluteNoFollow(dir_path, .{}) };
        defer dir.close();
        try io_mod.durableReplaceVerified(self.alloc, &dir, whiteboard_file, bytes);
    }

    /// Caller holds `mutex`. Broadcasts the updated whiteboard state to all attached
    /// clients and persists `whiteboard.json`.
    pub fn publishWhiteboardLocked(self: *SessionHost, effective_asr_url: ?[]const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const board_json = try self.whiteboard.exportJson(a, effective_asr_url);
        const event_json = try std.fmt.allocPrint(a, "{{\"type\":\"whiteboard\",\"whiteboard\":{s}}}", .{board_json});
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, event_json, .{ .allocate = .alloc_always });
        try self.publishEventLocked(parsed);
        self.persistWhiteboardLocked();
    }

    fn sessionDir(self: *SessionHost, alloc: Allocator) !?[]u8 {
        const active = self.state() orelse return null;
        const store = active.store orelse return null;
        return try session_store.sessionDirPath(alloc, store.sessions_dir, active.session_id);
    }

    /// Loads `<session_dir>/visuals.json` once at open. A damaged file is
    /// logged and ignored: visuals are presentation, never conversation.
    fn restoreVisuals(self: *SessionHost) void {
        self.restoreVisualsFallible() catch |err| telemetry.log(.warn, "host", .{ .session_id = self.id() }, "visual restore failed err={s}", .{@errorName(err)});
    }

    fn restoreVisualsFallible(self: *SessionHost) !void {
        const dir_path = try self.sessionDir(self.alloc) orelse return;
        defer self.alloc.free(dir_path);
        var dir = try io_mod.openDirAbsoluteNoFollow(dir_path, .{});
        defer dir.close(io_mod.getIo());
        var file = io_mod.openExistingRegularFile(dir, visuals_file, .read_only) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer file.close(io_mod.getIo());
        const bytes = try io_mod.readFileToEnd(self.alloc, &file, 64 * 1024 * 1024);
        defer self.alloc.free(bytes);
        try self.visuals.importStateJson(bytes);
    }

    /// Caller holds `mutex`. Durable sessions replace `visuals.json`; failures
    /// are logged because the live store and transcript remain authoritative.
    pub fn persistVisualsLocked(self: *SessionHost) void {
        self.persistVisualsFallible() catch |err| telemetry.log(.warn, "host", .{ .session_id = self.id() }, "visual persistence failed err={s}", .{@errorName(err)});
    }

    fn persistVisualsFallible(self: *SessionHost) !void {
        const dir_path = try self.sessionDir(self.alloc) orelse return;
        defer self.alloc.free(dir_path);
        const bytes = try self.visuals.exportStateJson(self.alloc);
        defer self.alloc.free(bytes);
        var dir: io_mod.VerifiedDir = .{ .dir = try io_mod.openDirAbsoluteNoFollow(dir_path, .{}) };
        defer dir.close();
        try io_mod.durableReplaceVerified(self.alloc, &dir, visuals_file, bytes);
    }

    /// Inline scene, or the id of a durable blob holding a large one.
    pub const VisualScene = union(enum) { inline_json: []const u8, blob_id: []const u8 };

    /// Caller holds `mutex`. A blob id is owned by `alloc`.
    pub fn visualScene(self: *SessionHost, alloc: Allocator, record: *const visual_mod.VisualRecord) !VisualScene {
        if (record.scene_json.len <= visual_inline_scene_bytes) return .{ .inline_json = record.scene_json };
        const blobs = self.blobs orelse return error.BlobStoreUnavailable;
        const ref = try blobs.importBytesForOwner(.{ .session_id = self.id(), .entity_id = record.visual_id, .lifetime = .durable }, "application/json", null, record.scene_json);
        return .{ .blob_id = try alloc.dupe(u8, ref.blob_id) };
    }

    /// Caller holds `mutex`. Values in the block are owned by `arena`.
    fn visualBlock(self: *SessionHost, arena: Allocator, record: *const visual_mod.VisualRecord) !transcript_mod.Block {
        const scene = try self.visualScene(arena, record);
        return .{
            .block_id = try std.fmt.allocPrint(arena, "visual-{s}", .{record.visual_id}),
            .kind = .visual,
            .turn_id = if (self.turn_id != 0) try std.fmt.allocPrint(arena, "t{d}", .{self.turn_id}) else null,
            .created_at_ms = io_mod.milliTimestamp(),
            .title = .{ .literal = record.title },
            .visual_id = record.visual_id,
            .summary = record.summary,
            .placement = record.placement.wireName(),
            .mode = record.mode.wireName(),
            .state_rev = record.state_rev,
            .has_script = record.has_script,
            .closed = record.closed,
            .streaming = if (record.streaming) true else null,
            .scene = switch (scene) {
                .inline_json => |json| try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{ .allocate = .alloc_always }),
                .blob_id => null,
            },
            .scene_blob_id = switch (scene) {
                .inline_json => null,
                .blob_id => |blob_id| blob_id,
            },
            .visual_state = try std.json.parseFromSliceLeaky(std.json.Value, arena, record.state_json, .{ .allocate = .alloc_always }),
            .interaction_id = self.visual_interactions.get(record.visual_id),
            .tick_ms = record.tick_ms,
            .data_sources = record.snapshots.names(),
        };
    }

    /// Caller holds `mutex`. Upserts the record's block without publishing.
    fn upsertVisualLocked(self: *SessionHost, record: *const visual_mod.VisualRecord) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        try self.transcript.upsertVisualBlock(try self.visualBlock(arena.allocator(), record));
    }

    /// Caller holds `mutex` (or owns startup). Projects every restored visual.
    fn projectVisuals(self: *SessionHost) !void {
        const records = try self.visuals.list(self.alloc);
        defer self.alloc.free(records);
        for (records) |record| try self.upsertVisualLocked(record);
    }

    /// Caller holds `mutex`. Publishes the record's block, its
    /// `visual_state_changed` event, and persists the store.
    pub fn publishVisualLocked(self: *SessionHost, record: *const visual_mod.VisualRecord, error_text: ?[]const u8) !void {
        try self.upsertVisualLocked(record);
        {
            defer self.transcript.clearEvents();
            try self.flushTranscriptEventsLocked();
        }
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var event: std.json.ObjectMap = .empty;
        try event.put(a, "type", .{ .string = "visual_state_changed" });
        try event.put(a, "visual_id", .{ .string = record.visual_id });
        try event.put(a, "state_rev", .{ .integer = @intCast(record.state_rev) });
        switch (try self.visualScene(a, record)) {
            .inline_json => |json| try event.put(a, "scene", try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{})),
            .blob_id => |blob_id| try event.put(a, "scene_blob_id", .{ .string = blob_id }),
        }
        try event.put(a, "state", try std.json.parseFromSliceLeaky(std.json.Value, a, record.state_json, .{}));
        try event.put(a, "closed", .{ .bool = record.closed });
        if (error_text) |text| try event.put(a, "error", .{ .string = text });
        try self.publishEventLocked(.{ .object = event });
        self.persistVisualsLocked();
    }

    /// Caller holds `mutex`. Propagates session shared-state changes to all
    /// subscribed visuals and publishes each updated visual.
    pub fn propagateSharedVisualsLocked(self: *SessionHost, exclude_visual_id: ?[]const u8) !void {
        const affected = try self.visuals.propagateShared(self.alloc, exclude_visual_id);
        defer self.alloc.free(affected);
        for (affected) |rec| try self.publishVisualLocked(rec, null);
    }

    /// Projects a progressively streamed visual (from either `visual` tool call
    /// arguments or an inline `<reirin-visual>` block) into the session store
    /// and transcript without blocking on turn completion.
    pub fn projectStreamingVisual(self: *SessionHost, ev: @import("../agent/runtime/deps.zig").VisualStreamEvent) !void {
        var needs_ticker = false;
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            const scene_val: ?std.json.Value = if (ev.scene_json) |sj|
                std.json.parseFromSliceLeaky(std.json.Value, a, sj, .{ .allocate = .alloc_always }) catch null
            else
                null;
            const state_val: ?std.json.Value = if (ev.state_json) |stj|
                std.json.parseFromSliceLeaky(std.json.Value, a, stj, .{ .allocate = .alloc_always }) catch null
            else
                null;
            const prev_shared_rev = self.visuals.shared_rev;
            const outcome = self.visuals.upsertStreaming(.{
                .visual_id = ev.visual_id,
                .title = ev.title,
                .summary = ev.summary,
                .placement = ev.placement,
                .mode = ev.mode,
                .scene = scene_val,
                .state = state_val,
                .script = ev.script,
                .tick_ms = ev.tick_ms,
                .complete = ev.complete,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return,
            };
            switch (outcome) {
                .rejected => |diag| {
                    defer diag.deinit(self.alloc);
                    if (ev.complete) {
                        if (self.visuals.get(ev.visual_id)) |existing| {
                            try self.publishVisualLocked(existing, diag.message);
                        }
                    }
                    return;
                },
                .ok => |record| {
                    try self.publishVisualLocked(record, null);
                    if (self.visuals.shared_rev != prev_shared_rev) {
                        try self.propagateSharedVisualsLocked(record.visual_id);
                    }
                    if (self.visuals.effectiveTickMs(record) != null) needs_ticker = true;
                },
            }
        }
        if (needs_ticker) self.ensureVisualTicker() else self.wakeVisualTicker();
    }

    /// Finalizes any visuals still marked `streaming` when a turn settles,
    /// cancels, or fails so no card stays stuck showing a Streaming badge.
    fn finalizeStreamingVisuals(self: *SessionHost) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const settled = try self.visuals.finalizeAllStreaming(self.alloc);
        defer self.alloc.free(settled);
        for (settled) |record| try self.publishVisualLocked(record, null);
    }

    /// Advances every active `tick_ms` visual whose deadline is due at `now_ms`.
    pub fn pollVisualTicks(self: *SessionHost, now_ms: i64) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.visuals.nextTickDeadlineMs(now_ms) == null) return;
        const updated = try self.visuals.tickDue(self.alloc, now_ms);
        defer self.alloc.free(updated);
        for (updated) |record| try self.publishVisualLocked(record, null);
    }

    pub fn ensureVisualTicker(self: *SessionHost) void {
        if (comptime @import("builtin").single_threaded) return;
        if (self.runtime.cfg.cooperative) return;
        self.visual_ticker_mutex.lockUncancelable(io_mod.getIo());
        defer self.visual_ticker_mutex.unlock(io_mod.getIo());
        if (self.query_cancel.load(.seq_cst) or self.visual_ticker_stop.load(.acquire)) return;
        if (self.visual_ticker_thread == null) {
            self.visual_ticker_thread = std.Thread.spawn(.{}, visualTickerMain, .{self}) catch null;
        }
        self.visual_ticker_wake.set(io_mod.getIo());
    }

    pub fn wakeVisualTicker(self: *SessionHost) void {
        if (comptime @import("builtin").single_threaded) return;
        self.visual_ticker_wake.set(io_mod.getIo());
    }

    fn stopVisualTicker(self: *SessionHost) void {
        if (comptime @import("builtin").single_threaded) return;
        self.visual_ticker_mutex.lockUncancelable(io_mod.getIo());
        self.visual_ticker_stop.store(true, .seq_cst);
        self.visual_ticker_wake.set(io_mod.getIo());
        const thread = self.visual_ticker_thread;
        self.visual_ticker_thread = null;
        self.visual_ticker_mutex.unlock(io_mod.getIo());
        if (thread) |t| t.join();
        self.visual_ticker_stop.store(false, .release);
        self.visual_ticker_wake.reset();
    }

    fn visualTickerMain(self: *SessionHost) void {
        while (!self.visual_ticker_stop.load(.acquire) and !self.query_cancel.load(.acquire)) {
            self.visual_ticker_wake.reset();
            if (self.visual_ticker_stop.load(.acquire) or self.query_cancel.load(.acquire)) break;
            const now_ms = io_mod.milliTimestamp();
            const next_deadline: ?i64 = blk: {
                self.mutex.lockUncancelable(io_mod.getIo());
                defer self.mutex.unlock(io_mod.getIo());
                if (self.connections.count() == 0) break :blk null;
                break :blk self.visuals.nextTickDeadlineMs(now_ms);
            };
            if (next_deadline) |deadline| {
                if (now_ms >= deadline) {
                    self.pollVisualTicks(now_ms) catch {};
                    continue;
                }
                const wait_ms: i64 = @max(deadline - now_ms, 1);
                self.visual_ticker_wake.waitTimeout(io_mod.getIo(), .{
                    .duration = .{ .clock = .awake, .raw = .fromMilliseconds(wait_ms) },
                }) catch {};
            } else {
                // Idle (no attached clients or all ticking visuals paused/closed): sleep until woken.
                self.visual_ticker_wake.waitUncancelable(io_mod.getIo());
            }
        }
    }

    /// Bridge for the `visual` tool, borrowed by this session's tool runtime.
    pub fn visualHostBridge(self: *SessionHost) tool_dispatch.VisualHostBridge {
        return .{ .context = self, .allocator = self.alloc, .execute_fn = executeVisualTool };
    }

    fn executeVisualTool(raw: *anyopaque, ctx: tool_dispatch.DispatchContext, request: tool_dispatch.VisualRequest) anyerror!tool_dispatch.VisualOutcome {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        var needs_ticker = false;
        const step: union(enum) {
            done: tool_dispatch.VisualOutcome,
            blocking: BlockingVisual,
        } = blk: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            const prev_shared_rev = self.visuals.shared_rev;
            const outcome: visual_mod.store.Outcome = switch (request) {
                .create => |params| try self.visuals.create(params),
                .update => |value| try self.visuals.update(value.visual_id, value.params),
                .patch => |value| try self.visuals.patch(value.visual_id, value.ops, value.base_rev),
                .close => |visual_id| .{ .ok = try self.visuals.close(visual_id) },
            };
            const record = switch (outcome) {
                .rejected => |diag| {
                    defer diag.deinit(self.alloc);
                    break :blk .{ .done = .{ .rejected = .{ .path = try ctx.allocator.dupe(u8, diag.path), .message = try ctx.allocator.dupe(u8, diag.message) } } };
                },
                .ok => |record| record,
            };
            try self.publishVisualLocked(record, null);
            if (self.visuals.shared_rev != prev_shared_rev) {
                try self.propagateSharedVisualsLocked(record.visual_id);
            }
            if (self.visuals.effectiveTickMs(record) != null) needs_ticker = true;
            if (record.mode != .blocking or record.closed or request == .patch) {
                break :blk .{ .done = .{ .ok = .{ .state_rev = record.state_rev, .summary = try ctx.allocator.dupe(u8, record.summary) } } };
            }
            break :blk .{ .blocking = .{
                .visual_id = try ctx.allocator.dupe(u8, record.visual_id),
                .title = try ctx.allocator.dupe(u8, record.title),
                .state_rev = record.state_rev,
                .summary = try ctx.allocator.dupe(u8, record.summary),
                .secret_fields = try secretFields(ctx.allocator, record.scene_json),
            } };
        };
        if (needs_ticker) self.ensureVisualTicker() else self.wakeVisualTicker();
        return switch (step) {
            .done => |outcome| outcome,
            .blocking => |blocking| self.awaitVisualInteraction(ctx, blocking),
        };
    }

    const BlockingVisual = struct { visual_id: []const u8, title: []const u8, state_rev: u64, summary: []const u8, secret_fields: []const []const u8 };

    /// Ids of every secret `text_input` in the scene, owned by `alloc`.
    fn secretFields(alloc: Allocator, scene_json: []const u8) ![]const []const u8 {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const scene = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), scene_json, .{});
        var names: std.ArrayList([]const u8) = .empty;
        const Collect = struct {
            alloc: Allocator,
            names: *std.ArrayList([]const u8),
            failed: bool = false,

            fn visit(collect: *@This(), item: std.json.ObjectMap) void {
                if (!visual_mod.schema.isSecretControl(item)) return;
                const control_id = item.get("id") orelse return;
                if (control_id != .string) return;
                const owned = collect.alloc.dupe(u8, control_id.string) catch {
                    collect.failed = true;
                    return;
                };
                collect.names.append(collect.alloc, owned) catch {
                    collect.alloc.free(owned);
                    collect.failed = true;
                };
            }
        };
        var collect: Collect = .{ .alloc = alloc, .names = &names };
        visual_mod.schema.walkControls(scene, 0, &collect, Collect.visit);
        if (collect.failed) return error.OutOfMemory;
        return names.toOwnedSlice(alloc);
    }

    /// Opens the blocking interaction, waits (honoring cancellation), then
    /// clears the block's `interaction_id` and republishes it.
    fn awaitVisualInteraction(self: *SessionHost, ctx: tool_dispatch.DispatchContext, blocking: BlockingVisual) anyerror!tool_dispatch.VisualOutcome {
        const bridge = ctx.visual_host.?;
        defer {
            ctx.allocator.free(blocking.visual_id);
            ctx.allocator.free(blocking.title);
            for (blocking.secret_fields) |name| ctx.allocator.free(name);
            ctx.allocator.free(blocking.secret_fields);
        }
        errdefer ctx.allocator.free(blocking.summary);
        var block_id_buffer: [160]u8 = undefined;
        const block_id = try std.fmt.bufPrint(&block_id_buffer, "visual-{s}", .{blocking.visual_id});
        const interaction_id = try self.interactions.openVisual(ctx.allocator, blocking.visual_id, blocking.state_rev, block_id, blocking.title, blocking.secret_fields, .{
            .root_turn_id = bridge.root_turn_id,
            .tool_call_id = if (ctx.tool_call_id.len != 0) ctx.tool_call_id else null,
        });
        try self.setVisualInteraction(blocking.visual_id, interaction_id);
        defer self.setVisualInteraction(blocking.visual_id, null) catch |err| telemetry.log(.warn, "host", .{ .session_id = self.id() }, "visual interaction release failed err={s}", .{@errorName(err)});
        var response = self.interactions.wait(ctx.allocator, interaction_id, ctx.cancel_flag) catch |err| switch (err) {
            error.Canceled, error.InteractionClosed => return error.Cancelled,
            else => return err,
        };
        defer response.deinit();
        return .{ .ok = .{
            .state_rev = blocking.state_rev,
            .summary = blocking.summary,
            .interaction_response = try interactions_mod.Broker.visualResponse(ctx.allocator, &response, blocking.secret_fields),
        } };
    }

    /// Binds or clears the live interaction shown on a visual's block. The
    /// binding is presentation only: an interaction never survives restart.
    fn setVisualInteraction(self: *SessionHost, visual_id: []const u8, interaction_id: ?[]const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.visual_interactions.fetchRemove(visual_id)) |old| {
            self.alloc.free(old.key);
            self.alloc.free(old.value);
        }
        if (interaction_id) |bound_id| {
            const key = try self.alloc.dupe(u8, visual_id);
            errdefer self.alloc.free(key);
            const value = try self.alloc.dupe(u8, bound_id);
            errdefer self.alloc.free(value);
            try self.visual_interactions.put(self.alloc, key, value);
        }
        const record = self.visuals.get(visual_id) orelse return;
        try self.upsertVisualLocked(record);
        defer self.transcript.clearEvents();
        try self.flushTranscriptEventsLocked();
    }

    /// Caller holds mutex or exclusively owns startup. Match root publication's
    /// existing model -> session-write lock order; never acquire another writer.
    fn rebuildTranscript(self: *SessionHost, preserve_queue: bool) !void {
        const active = self.state() orelse return error.SessionNotFound;
        if (self.blobs) |blobs| {
            self.detail_binding = block_detail.Binding.init(blobs, active.session_id, active.session_id);
            self.transcript.setDetailRetainer(self.detail_binding.?.retainer());
        }
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        try conversation_history.project(self.alloc, active, &self.transcript, preserve_queue);
        // Visuals are session records, not history: project them after it.
        try self.projectVisuals();
    }

    pub fn installNavigation(self: *SessionHost, navigation: *session_tree.Navigation) !void {
        const active = self.state() orelse return error.SessionNotFound;
        const writable = if (active.writable) |*value| value else return error.SessionPersistenceUnavailable;
        try active.session_rt.agent.restoreHistory(self.alloc, writable.state.history);
        writable.releaseHydrationHistory(self.alloc);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.rebuildTranscript(false);
        if (navigation.editor_user) |user| {
            if (self.drafts) |*store| {
                var prior = try store.snapshot(self.alloc);
                defer prior.deinit();
                _ = try store.update(prior.draft.revision, user.text, prior.draft.attachments, prior.draft.skills, if (std.mem.eql(u8, user.text, prior.draft.text)) prior.draft.skill_tokens else &.{}, prior.draft.skill_paths);
                // Attached clients install the restored message from the
                // ordinary draft event; the snapshot alone reaches only new
                // attachments. Host-originated rewrites use origin 0, and the
                // client store rejects a draft event without an origin.
                var restored = try store.snapshot(self.alloc);
                defer restored.deinit();
                const json = try std.json.Stringify.valueAlloc(self.alloc, .{ .type = "draft", .draft = restored.draft, .origin_connection_id = @as(u64, 0) }, .{});
                defer self.alloc.free(json);
                var event = try std.json.parseFromSlice(std.json.Value, self.alloc, json, .{});
                defer event.deinit();
                try self.publishEventLocked(event.value);
            }
        }
    }

    /// Caller holds dispatch_mutex, which orders this against client draft
    /// writes. Like main, a draft typed while the doomed turn retried wins.
    fn restoreFailedPromptLocked(self: *SessionHost) !void {
        const prompt = blk: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            const taken = self.failed_prompt orelse return;
            self.failed_prompt = null;
            break :blk taken;
        };
        defer self.alloc.free(prompt);
        const store = if (self.drafts) |*value| value else return;
        if (!try store.isEmpty()) {
            telemetry.event(.info, "session", "restore_failed_prompt_skipped", .{ .session_id = self.id() }, "reason=draft_occupied", .{});
            return;
        }
        var prior = try store.snapshot(self.alloc);
        defer prior.deinit();
        _ = try store.update(prior.draft.revision, prompt, &.{}, &.{}, null, null);
        var restored = try store.snapshot(self.alloc);
        defer restored.deinit();
        // Host-originated, like a navigation restore: origin 0.
        try self.publish(.{ .type = "draft", .draft = restored.draft, .origin_connection_id = @as(u64, 0) });
    }

    pub fn applyTreeAction(self: *SessionHost, action: queries.TreeAction) !?[]const u8 {
        if (self.pending_tree != null) return error.InteractionPending;
        const service = try self.sessionQueries(self.alloc);
        var result = try service.treeAction(action);
        switch (result) {
            .none => return null,
            .navigation => |*navigation| {
                defer navigation.deinit(self.alloc);
                try self.installNavigation(navigation);
                try self.publish(.{ .type = "blocks_reset", .blocks = self.transcript.blocks.items });
                return null;
            },
            .confirmation => |prepared| {
                var owned = prepared;
                errdefer owned.deinit();
                var out = std.Io.Writer.Allocating.init(self.alloc);
                defer out.deinit();
                try std.json.Stringify.value(.{ .prompt = localized_text.text(.app_commands, "host_restore_prompt"), .confirm_label = localized_text.text(.app_commands, "host_restore_label"), .danger = true, .typed_confirmation = "RESTORE" }, .{}, &out.writer);
                var payload = try std.json.parseFromSlice(std.json.Value, self.alloc, out.written(), .{});
                defer payload.deinit();
                const interaction_id = try self.interactions.open(.{ .kind = .confirm, .scope = .{ .app = .restore_confirm }, .title = localized_text.text(.app_commands, "host_restore_title"), .payload = payload.value });
                self.pending_tree = .{ .prepared = owned, .interaction_id = try self.alloc.dupe(u8, interaction_id) };
                return self.pending_tree.?.interaction_id;
            },
        }
    }

    pub fn treeAction(self: *SessionHost, alloc: Allocator, connection: *host_mod.Connection, request_id: ?jsonrpc.RequestId, params: std.json.Value) !void {
        const parsed = try std.json.parseFromValue(queries.TreeAction, alloc, params, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        const interaction_id = try self.applyTreeAction(parsed.value);
        var out = std.Io.Writer.Allocating.init(alloc);
        defer out.deinit();
        if (interaction_id) |value| try std.json.Stringify.value(.{ .interaction_id = value }, .{}, &out.writer) else try out.writer.writeAll("{}");
        var writer = jsonrpc.Writer.initCallback(connection, sendHostConnection);
        try writer.writeResponse(alloc, request_id, out.written());
    }

    fn pollTree(self: *SessionHost) !void {
        const pending = if (self.pending_tree) |*value| value else return;
        var response = (self.interactions.take(self.alloc, pending.interaction_id) catch |err| {
            if (err == error.Canceled or err == error.InteractionClosed) {
                pending.deinit(self.alloc);
                self.pending_tree = null;
                return;
            }
            return err;
        }) orelse return;
        defer response.deinit();
        defer {
            pending.deinit(self.alloc);
            self.pending_tree = null;
        }
        const object = response.value.value.object;
        const confirmed = object.get("confirmed") orelse return error.InvalidParams;
        if (confirmed != .bool or !confirmed.bool) return;
        const typed = object.get("typed") orelse return error.InvalidParams;
        if (typed != .string) return error.InvalidParams;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        // Outcomes reach every client as localized notices; the code lets a
        // tree browser close on success or return to its attestation.
        var outcome = pending.prepared.apply(typed.string, !self.running.load(.acquire), try self.checkpointPolicy()) catch |err| {
            try self.appNotice(try localized_text.formatTuple(a, .app_sessions, "navigation_failed", .{@errorName(err)}), "warning", "workspace_restore_failed", .compact_and_full);
            return;
        };
        defer outcome.deinit(self.alloc);
        const storage_root = pending.prepared.workspace.storage_root;
        switch (outcome.workspace) {
            .recovery_required => |failure| {
                const receipt = failure.receipt;
                try self.appNotice(try localized_text.formatTuple(a, .app_sessions, "restore_needs_recovery", .{ @errorName(failure.cause), receipt.backup.id, storage_root, receipt.journal_name, receipt.backup.id }), "error", "workspace_restore_failed", .compact_and_full);
                self.cancelLocked();
                try acp.releaseActiveSession(&self.runtime);
                return error.WorkspaceRecoveryRequired;
            },
            .restored => {},
        }
        if (outcome.navigation) |*navigation| try self.installNavigation(navigation);
        try self.publish(.{ .type = "blocks_reset", .blocks = self.transcript.blocks.items });
        const receipt = outcome.workspace.restored;
        const verb = localized_text.text(.app_sessions, if (pending.prepared.recovery) "recovered" else "restored");
        try self.appNotice(try localized_text.formatTuple(a, .app_sessions, "workspace_restored", .{ verb, receipt.backup.id, storage_root, receipt.journal_name, receipt.backup.id }), "info", "workspace_restored", .compact_and_full);
    }

    fn sendHostConnection(raw: ?*anyopaque, bytes: []const u8) !void {
        const connection: *host_mod.Connection = @ptrCast(@alignCast(raw.?));
        try connection.send_fn(connection.ctx, std.mem.trimEnd(u8, bytes, "\r\n"));
    }

    fn initializeBackgrounds(self: *SessionHost) !void {
        const active = self.state() orelse return error.SessionNotFound;
        self.backgrounds = try background_mod.Runtime.init(self.alloc, .{
            .session_id = active.session_id,
            .session = &active.session_rt,
            .writable = if (active.writable) |*writable| writable else null,
            .canonical_session = active,
            .write_mutex = &active.session_write_mutex,
            .subagent_host = self.runtime.dispatch_subagent_host,
            .environment = self.environment.map(),
            .authority_mutex = &self.runtime.subagent_authority_mutex,
            .completion_context = self,
            .completion_fn = rootSettled,
            .durable_work_context = self,
            .durable_work_fn = rememberFreshSession,
            .foreground_released_context = self,
            .foreground_released_fn = rootForegroundReleased,
            .output_context = self,
            .output_fn = rootFailureOutput,
            .wake_observer = .{ .ctx = self, .notify_fn = requestMaintenanceFromContext },
            .cooperative = self.runtime.cfg.cooperative,
        });
        self.backgrounds.followup_discarded_context = self;
        self.backgrounds.followup_discarded_fn = discardQueuedUser;
        self.runtime.worker.wake_observer = .{ .ctx = self, .notify_fn = requestMaintenanceFromContext };
        self.runtime.worker.ui_notifications = false;
        if (self.runtime.dispatch_subagent_host) |child_host| {
            child_host.managed.status_observer = .{ .ctx = self, .notify_fn = requestMaintenanceFromContext };
            child_host.managed.ui_notifications = false;
        }
    }

    fn rootForegroundReleased(raw: *anyopaque, root_id: u64) void {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        self.runtime.side_services.detach(root_id);
        if (!self.rootWasCancelled(root_id)) return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.transcript.cancelTurn(root_id) catch |err| {
            telemetry.log(.err, "host", .{ .turn_id = root_id }, "cancel projection failed err={s}", .{@errorName(err)});
            return;
        };
        defer self.transcript.clearEvents();
        self.flushTranscriptEventsLocked() catch |err| telemetry.log(.err, "host", .{ .turn_id = root_id }, "cancel projection publication failed err={s}", .{@errorName(err)});
    }

    fn rootFailureOutput(raw: *anyopaque, root_id: u64, event: worker_runtime.WorkerEvent) !void {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        try self.emitRootOutput(root_id, event);
    }

    fn rootSettled(raw: *anyopaque, root_id: u64, was_backgrounded: bool, outcome: @import("../agent/root_turn_coordinator.zig").State) void {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        self.publishRootSettlement(root_id, was_backgrounded, outcome) catch |err| {
            if (self.backgrounds.coordinator.find(root_id)) |owner| owner.worker.latchFinalizationFailure(.{ .turn_id = root_id, .outcome = .failed });
            self.backgrounds.requestShutdown();
            telemetry.log(.err, "host", .{ .turn_id = root_id }, "root terminal publication failed err={s}", .{@errorName(err)});
            return;
        };
        self.crew.flush();
        const revision = self.backgrounds.revision();
        self.publishBackground() catch return;
        self.background_revision.store(revision, .release);
        self.notifySummary();
        self.requestMaintenance();
    }

    fn publishRootSettlement(self: *SessionHost, root_id: u64, was_backgrounded: bool, outcome: @import("../agent/root_turn_coordinator.zig").State) !void {
        const owner = self.backgrounds.coordinator.find(root_id) orelse return error.TurnNotRunning;
        const root: *background_mod.Root = @ptrCast(@alignCast(owner.context.?));
        // Read before the host mutex: output callbacks acquire it while holding
        // the root's output mutex. The completed owner remains alive until join.
        const projection_failed = root.outputFailure() != null;
        const activity = owner.worker.compactionActivitySnapshot();
        const cancelled = root.state.cancel_flag.load(.acquire);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.turn_id == root_id and !was_backgrounded and projection_failed) {
            const canonical = self.state() orelse return error.SessionNotFound;
            canonical.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer canonical.session_write_mutex.unlock(io_mod.getIo());
            try conversation_history.project(self.alloc, canonical, &self.transcript, true);
            defer self.transcript.clearEvents();
            try self.publishValueLocked(.{ .type = "blocks_reset", .blocks = self.transcript.blocks.items });
        }
        var buffer: [32]u8 = undefined;
        const wire = try std.fmt.bufPrint(&buffer, "t{d}", .{root_id});
        const wire_outcome = switch (outcome) {
            .completed => "completed",
            .cancelled => "cancelled",
            .interrupted => if (cancelled) "cancelled" else "failed",
            else => "failed",
        };
        // Coordinator completion alone is not client completion. Serialize the
        // authoritative terminal first, then expose idle to events/snapshots.
        try self.publishValueLocked(.{ .type = "turn_finished", .turn_id = wire, .outcome = wire_outcome });
        if (was_backgrounded and cancelled) self.background_presentations.remove(self.alloc, root_id);
        if (self.started_root_id == root_id) self.started_root_id = null;
        if (self.turn_id == root_id) {
            self.running.store(false, .release);
            self.runtime.host_turn_id = null;
            if (!was_backgrounded) {
                self.runtime.worker.adoptCompactionActivity(activity);
                // In-turn compaction feedback (cancelled, failed) outlives the
                // root; the client shows it as transient footer feedback.
                if (activity.operation) |operation| if (!operation.active() and operation.visible(io_mod.milliTimestamp())) {
                    if (@import("../output/activity_status.zig").compactionLabel(activity, io_mod.milliTimestamp())) |message| {
                        const level = switch (operation.phase.terminal.outcome) {
                            .cancelled => "cancel",
                            .failed => "error",
                            else => "warning",
                        };
                        try self.publishValueLocked(.{ .type = "notice", .level = level, .text = localized_text.text(.output, @tagName(message)), .code = "compact" });
                    }
                };
                self.crew.finishTurn(root_id, switch (outcome) {
                    .completed => .completed,
                    .cancelled, .interrupted => .interrupted,
                    else => .failed,
                });
                self.crew_stream.active = false;
            }
        }
        // A background finish must report the actual still-live foreground.
        try self.publishStatusLocked();
    }

    fn publishValueLocked(self: *SessionHost, payload: anytype) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try std.json.Stringify.value(payload, .{}, &out.writer);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, out.written(), .{});
        defer parsed.deinit();
        try self.publishEventLocked(parsed.value);
    }

    pub fn notifySummary(self: *SessionHost) void {
        const callback = self.daemon_event_fn orelse return;
        const ctx = self.daemon_event_ctx orelse return;
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        out.writer.writeAll("{\"type\":\"session_changed\",\"session\":") catch return;
        self.summary(&out.writer, null) catch return;
        out.writer.writeByte('}') catch return;
        callback(ctx, out.written());
    }

    const ChildrenProjection = struct {
        children: []const transcript_mod.Child,
        activity: []const transcript_mod.Activity,
        revision: u64,
    };

    /// All returned data belongs to the caller's arena; sampling never publishes.
    fn childProjection(self: *SessionHost, alloc: Allocator) !?ChildrenProjection {
        const loaded = (try self.withSubagentHost(alloc, struct {
            fn read(allocator: Allocator, child: ?*@import("../subagent/tool_host.zig").Runtime) !?struct { registry: @import("../subagent/child_state.zig").Registry, live: []@import("../subagent/tool_host.zig").Runtime.LiveChild, revision: u64 } {
                const host = child orelse return null;
                return .{ .registry = try host.managed.state_store.load(allocator), .live = try host.liveChildren(allocator), .revision = host.child_detail_revision.load(.acquire) };
            }
        }.read)) orelse return null;
        const registry = loaded.registry;
        var children: std.ArrayList(transcript_mod.Child) = .empty;
        for (registry.children) |child| {
            const name = childDisplayName(child.agentName(), if (child.active) |active| active.message else null);
            try children.append(alloc, .{
                .child_id = child.id,
                .name = name,
                .session_id = child.id,
                .state = @tagName(child.phase),
                .title = if (child.active) |active| .{ .literal = active.message } else name,
                .outcome = if (child.last_outcome) |value| @tagName(value) else null,
            });
        }
        var activity: std.ArrayList(transcript_mod.Activity) = .empty;
        for (loaded.live) |*child| {
            if (child.phase != .queued and child.phase != .running and child.phase != .awaiting_approval) continue;
            const status = &child.status;
            try activity.append(alloc, .{
                .id = child.child_id,
                .kind = "subagent",
                .title = try localized_text.withTerminal(alloc, for (children.items) |entry| {
                    if (std.mem.eql(u8, entry.child_id, child.child_id)) break entry.name.?;
                } else localized_text.text(.output, "helper"), .{ .literal = status.name() }),
                .target = status.activity(),
                .elapsed_ms = status.elapsed_ms,
                .tokens = status.tokens,
                .cost = status.cost_usd,
                .steps = status.steps,
                .failed_steps = status.failed_steps,
                .last_sentence = status.output(),
                .phase = if (status.phase == .finished) "running" else @tagName(status.phase),
            });
        }
        return .{ .children = children.items, .activity = activity.items, .revision = loaded.revision };
    }

    fn childDisplayName(name: ?[]const u8, task: ?[]const u8) localized_text.LocalizedText {
        for ([_]?[]const u8{ name, task }) |candidate| if (candidate) |value| {
            if (std.mem.trim(u8, value, " \t\r\n").len != 0) return .{ .literal = value };
        };
        return localized_text.text(.output, "helper");
    }

    fn publishChildren(self: *SessionHost) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        // Sampling through publication excludes a snapshot's cutoff (crew_mutex).
        self.crew_mutex.lockUncancelable(io_mod.getIo());
        defer self.crew_mutex.unlock(io_mod.getIo());
        const projection = (try self.childProjection(arena.allocator())) orelse return;
        const children = projection.children;
        const activity = projection.activity;
        const detail_revision = projection.revision;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const old = self.transcript.children;
        if (self.child_detail_revision == detail_revision and old.len == children.len) {
            const same = for (old, children) |before, after| {
                if (!std.mem.eql(u8, before.child_id, after.child_id) or !childLabelEqual(before.name, after.name) or !std.mem.eql(u8, before.session_id, after.session_id) or !std.mem.eql(u8, before.state, after.state) or !childLabelEqual(before.title, after.title) or !optionalTextEqual(before.outcome, after.outcome)) break false;
            } else true;
            const previous_activity = self.transcript.child_activity;
            const same_activity = previous_activity.len == activity.len and for (previous_activity, activity) |before, after| {
                if (!std.mem.eql(u8, before.id, after.id) or !childLabelEqual(before.title, after.title) or !optionalTextEqual(before.target, after.target) or before.elapsed_ms != after.elapsed_ms or before.tokens != after.tokens or before.cost != after.cost or before.steps != after.steps or before.failed_steps != after.failed_steps or !optionalTextEqual(before.last_sentence, after.last_sentence) or !optionalTextEqual(before.phase, after.phase)) break false;
            } else true;
            if (same and same_activity) return;
        }
        try self.transcript.setChildren(children);
        try self.transcript.setChildActivity(activity);
        defer self.transcript.clearEvents();
        try self.flushTranscriptEventsLocked();
        self.child_detail_revision = detail_revision;
    }

    // Child labels are either literal user text or an unformatted catalog key.
    fn childLabelEqual(a: ?localized_text.LocalizedText, b: ?localized_text.LocalizedText) bool {
        const left = a orelse return b == null;
        const right = b orelse return false;
        return switch (left) {
            .literal => |text| right == .literal and std.mem.eql(u8, text, right.literal),
            .catalog => |message| right == .catalog and message.catalog == right.catalog.catalog and std.mem.eql(u8, message.id, right.catalog.id),
            .presentation => |pair| right == .presentation and childLabelEqual(pair[0], right.presentation[0]) and childLabelEqual(pair[1], right.presentation[1]),
            else => unreachable,
        };
    }

    fn optionalTextEqual(a: ?[]const u8, b: ?[]const u8) bool {
        if (a) |value| return if (b) |other| std.mem.eql(u8, value, other) else false;
        return b == null;
    }

    pub fn captureSnapshotSkills(self: *SessionHost, draft: *drafts_mod.Snapshot) !void {
        if (draft.skill_selection != null) return;
        var catalog = self.runtime.skills.acquireCatalog();
        defer catalog.deinit();
        draft.skill_selection = try @import("skill_selection.zig").capture(draft.arena.allocator(), catalog.items, draft.draft.text, draft.draft.skills, draft.draft.skill_paths);
    }

    /// Owns an unstarted prompt and its held native worker. Preparing never
    /// consumes the caller's draft; commit transfers it only after persistence.
    pub const PreparedRootDraft = struct {
        host: *SessionHost,
        active: *acp.ActivePrompt,
        root: *background_mod.Root,
        start: background_mod.PreparedStart,
        crew: crew_runtime.PreparedBegin(SessionHost),
        wire: [32]u8,
        wire_len: usize,
        committed: bool = false,
        /// Borrowed stable response bytes, available before durable consume.
        pub fn turnId(self: *const PreparedRootDraft) []const u8 {
            return self.wire[0..self.wire_len];
        }

        pub fn commit(self: *PreparedRootDraft, draft_snapshot: *drafts_mod.Snapshot) []const u8 {
            std.debug.assert(!self.committed and self.active.submitted_draft == null);
            self.active.submitted_draft = draft_snapshot.*;
            draft_snapshot.* = undefined;
            return self.commitPrompt();
        }

        fn commitPrompt(self: *PreparedRootDraft) []const u8 {
            std.debug.assert(!self.committed);
            const host = self.host;
            host.mutex.lockUncancelable(io_mod.getIo());
            host.turn_id = self.root.owner.id;
            @memcpy(host.wire_turn_id[0..self.wire_len], self.wire[0..self.wire_len]);
            host.wire_turn_id_len = self.wire_len;
            host.runtime.host_turn_id = host.turn_id;
            host.transcript.setTurnId(host.turn_id);
            self.crew.commit();
            host.running.store(true, .release);
            host.pending_recovery_turn_id.store(0, .release);
            self.committed = true;
            host.mutex.unlock(io_mod.getIo());
            {
                var binding = host.environment.bind();
                defer binding.deinit();
                telemetry.log(.debug, "worker", self.root.telemetry_context, "queued prompt bytes={d} queue_depth={d} fast_mode={s} effort={s}", .{ self.root.owner.request.len, @as(usize, 1), if (self.root.state.fast_mode) "true" else "false", self.root.state.effort.label() });
                telemetry.event(.info, "worker", "prompt_enqueue", self.root.telemetry_context, "prompt_bytes={d} delivery=prompt fast_mode={s} effort={s}", .{ self.root.owner.request.len, if (self.root.state.fast_mode) "true" else "false", self.root.state.effort.label() });
            }
            // The fresh-session durability callback may reenter host.mutex.
            // The worker cannot execute or publish until this final signal.
            self.start.commit();
            return host.wire_turn_id[0..host.wire_turn_id_len];
        }

        pub fn deinit(self: *PreparedRootDraft) void {
            self.start.deinit();
            self.crew.deinit();
            if (self.committed) return;
            self.host.retainPreparedImagesOnUncertainty(self.active, self.root);
            self.host.backgrounds.discard(self.root);
            self.active.root = null;
            acp.destroyHostedPrompt(self.active);
        }
    };

    fn retainPreparedImagesOnUncertainty(self: *SessionHost, active: *acp.ActivePrompt, root: *background_mod.Root) void {
        const canonical = self.state() orelse return;
        canonical.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer canonical.session_write_mutex.unlock(io_mod.getIo());
        const checkpoint = if (canonical.writable) |writable| writable.state.recovery_checkpoint else null;
        if (active.prepared_input) |*input| input.retain_image_snapshots = input.continue_recovery or self.backgrounds.store.?.needsRecovery() or (checkpoint != null and checkpoint.?.turn_id == root.owner.id);
    }

    fn prepareAcpPrompt(self: *SessionHost, active: *acp.ActivePrompt, draft: ?*drafts_mod.Snapshot, host_continuation: bool) !PreparedRootDraft {
        // Maintenance is not an admission fence: a client may submit directly
        // after settlement, or detach a held root and immediately start another.
        if (!host_continuation) try command_runtime.applyPendingModelLocked(self);
        const canonical = self.state() orelse return error.SessionNotFound;
        active.sender_context = self;
        active.connection_id = self.response_connection;
        if (active.origin_connection_id == null) active.origin_connection_id = self.response_connection;
        active.response_writer = jsonrpc.Writer.initCallback(active, sendHostedFrame);
        try self.runtime.ensureManagedExecutions();
        self.runtime.workspace_capture.wait();
        active.prepared_input = try @import("engine/prompt.zig").prepareHostedInput(active.alloc, canonical, active.msg.params_raw orelse return error.InvalidParams);
        errdefer {
            if (active.prepared_input) |*input| input.deinit(active.alloc);
            active.prepared_input = null;
        }
        if (!active.prepared_input.?.continue_recovery) if (draft) |value| {
            var effective_draft = value.draft;
            effective_draft.text = try admission_mod.preparedText(self, value.draft.revision, value.draft.text);
            effective_draft.skill_tokens = try admission_mod.preparedSkillTokens(value.arena.allocator(), self, value.draft.revision, value.draft.skill_tokens);
            try @import("engine/prompt.zig").applyDraftImageText(active.alloc, &active.prepared_input.?, effective_draft);
        };
        const input = active.prepared_input.?;
        if (draft) |value| try self.captureSnapshotSkills(value);
        var selection_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer selection_arena.deinit();
        var catalog = self.runtime.skills.acquireCatalog();
        defer catalog.deinit();
        const recovery = if (input.continue_recovery and canonical.writable != null) canonical.writable.?.state.recovery_checkpoint else null;
        const selection: @import("skill_selection.zig").Selection = if (recovery) |checkpoint|
            if (checkpoint.skill_selection_captured)
                .{ .names = checkpoint.user.skills, .bindings = checkpoint.skill_bindings, .ambiguities = checkpoint.skill_ambiguities }
            else
                try @import("skill_selection.zig").capture(selection_arena.allocator(), catalog.items, checkpoint.user.text, checkpoint.user.skills, null)
        else if (draft) |value|
            value.skill_selection.?
        else
            try @import("skill_selection.zig").capture(selection_arena.allocator(), catalog.items, input.text, &.{}, null);
        const draft_presentation_id = if (!input.continue_recovery and self.pending_presentation_id == null and draft != null) try self.draftPresentationId(active.alloc, draft.?.draft.revision) else null;
        defer if (draft_presentation_id) |value| active.alloc.free(value);
        const presentation_id: ?[]const u8 = self.pending_presentation_id orelse draft_presentation_id;
        // Hosted roots borrow the canonical session's runtime; initialize it before copying the state.
        _ = try acp.configureComputerRuntime(&self.runtime);
        const root = try self.backgrounds.prepare(.{
            .request = input.text,
            .continue_recovery = input.continue_recovery,
            .host_continuation = host_continuation,
            .images = input.images,
            .skills = selection.names,
            .skill_bindings = selection.bindings,
            .skill_ambiguities = selection.ambiguities,
            .presentation_id = presentation_id,
            .file_snapshots = self.runtime.file_snapshots,
            .base_state = canonical,
        });
        errdefer self.backgrounds.discard(root);
        errdefer self.retainPreparedImagesOnUncertainty(active, root);
        root.mirror_protocol = self.runtime.cfg.provider_set.select(root.state.provider).capabilities.protocol;
        root.model_capabilities = acp.availableRootModelCapabilities(&self.runtime, root.state.provider, root.state.model);
        root.model_catalog_unavailable = self.runtime.capability_resolver.state == .failed;
        root.state.steering.discarded_context = self;
        root.state.steering.discarded_fn = discardQueuedUser;
        root.follow_up.discarded_context = self;
        root.follow_up.discarded_fn = discardQueuedUser;
        active.root = root;
        errdefer active.root = null;
        active.prepared_image_catalog = try root.state.session_rt.snapshotImageCatalog(active.alloc, input.images);
        errdefer {
            if (active.prepared_image_catalog) |images| types.freeImageAttachmentSlice(active.alloc, images);
            active.prepared_image_catalog = null;
        }
        if (input.continue_recovery) if (root.checkpoint) |checkpoint| {
            const merged = try session_runtime.merge_image_catalog_history_turn(active.alloc, active.prepared_image_catalog.?, checkpoint.interruptedTurn());
            types.freeImageAttachmentSlice(active.alloc, active.prepared_image_catalog.?);
            active.prepared_image_catalog = merged;
        };
        if (active.response_writer) |*writer| root.response_writer = writer;
        if (draft) |value| try admission_mod.beforeSubmission(self, value.draft.revision, root);
        if (comptime !@import("../hosts/target.zig").is_wasm) {
            // Capture needs an exclusive checkpoint lease, before this root
            // holds its shared writer lease. Recovery keeps its old provenance.
            if (!input.continue_recovery) @import("engine/workspace_capture.zig").before(&self.runtime, &root.state, &root.workspace_capture, root.file_snapshots, false) catch |err| {
                active.workspace_capture_failure = err;
            };
            active.workspace_writer = try @import("engine/workspace_capture.zig").acquireWriter(&self.runtime, &root.state);
            active.workspace_prepared = true;
        }
        errdefer {
            if (active.workspace_writer) |*lease| lease.release();
            active.workspace_writer = null;
            active.workspace_prepared = false;
            active.workspace_capture_failure = null;
        }
        active.prepared_context = if (self.runtime.context_enabled) try self.runtime.cfg.context_registry.gatherDefaultSnapshot(active.alloc, .{
            .workspace_root = root.state.workspace_root,
            .access_scope = self.runtime.workspace_access.scope(root.state.workspace_root),
            .targets = input.targets,
            .omissions = input.omissions,
            .omission_summary = input.omission_summary,
            .context_limits = self.runtime.context_limits,
        }) else .{};
        errdefer {
            if (active.prepared_context) |*context| context.deinit(active.alloc);
            active.prepared_context = null;
        }
        self.mutex.lockUncancelable(io_mod.getIo());
        const connection = if (self.response_connection) |connection_id| self.connections.get(connection_id) else null;
        root.state.interaction_broker = if (connection != null and connection.?.acp) null else &self.interactions;
        var crew = crew_runtime.prepareBegin(self, root) catch |err| {
            self.mutex.unlock(io_mod.getIo());
            return err;
        };
        self.mutex.unlock(io_mod.getIo());
        errdefer crew.deinit();
        var wire: [32]u8 = undefined;
        const wire_id = try std.fmt.bufPrint(&wire, "t{d}", .{root.owner.id});
        const start = try self.backgrounds.prepareStart(root, active, acp.runHostedPrompt, acp.destroyHostedPrompt);
        if (canonical.writable != null) active.prepared_input.?.retainImageSnapshots();
        return .{ .host = self, .active = active, .root = root, .start = start, .crew = crew, .wire = wire, .wire_len = wire_id.len };
    }

    /// Caller holds dispatch_mutex until commit/deinit. All allocation, workspace
    /// admission and native thread spawning precede durable draft consumption.
    pub fn prepareRootDraftLocked(self: *SessionHost, draft_snapshot: *drafts_mod.Snapshot, blocks_json: []const u8, background: bool, origin_connection_id: u64) !PreparedRootDraft {
        if (self.pending_tree != null) return error.InteractionPending;
        acp.reapRuntime(&self.runtime);
        if (!background and self.running.load(.acquire)) return error.SessionBusy;
        const continue_recovery = self.continuesPausedRecovery(draft_snapshot.draft);
        const active = try self.prepareBlocksPrompt(blocks_json, continue_recovery);
        errdefer acp.destroyHostedPrompt(active);
        active.origin_connection_id = origin_connection_id;
        var binding = self.environment.bind();
        defer binding.deinit();
        // Keep the foreground handoff and exact draft admission under one
        // dispatch lease: an idle report must not claim their pending results.
        if (background) handoff: {
            _ = self.detachTurnLocked() catch |err| switch (err) {
                error.TurnNotRunning => break :handoff,
                else => return err,
            };
        }
        return self.prepareAcpPrompt(active, draft_snapshot, false);
    }

    pub fn startAcpPrompt(self: *SessionHost, active: *acp.ActivePrompt) !void {
        const draft = if (self.pending_draft) |*value| value else null;
        var prepared = try self.prepareAcpPrompt(active, draft, false);
        defer prepared.deinit();
        const record_direct = draft == null and !active.prepared_input.?.continue_recovery;
        const has_images = active.prepared_input.?.images.len != 0;
        if (draft) |value| {
            active.submitted_draft = value.*;
            self.pending_draft = null;
        }
        _ = prepared.commitPrompt();
        // Remembered-prompt storage cannot change an admitted turn's result.
        if (record_direct) self.recordAcceptedPrompt(prepared.root.owner.request, has_images);
    }

    pub fn cancelForegroundRoot(self: *SessionHost) void {
        _ = self.backgrounds.cancelForeground();
    }

    /// True when the foreground turn was waiting for connectivity and now
    /// parks with its recovery checkpoint, as main's single Esc did.
    pub fn pauseRecovery(self: *SessionHost) bool {
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer self.dispatch_mutex.unlock(io_mod.getIo());
        return self.backgrounds.pauseForegroundRecovery();
    }

    pub fn detachTurn(self: *SessionHost) ![]const u8 {
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer self.dispatch_mutex.unlock(io_mod.getIo());
        return self.detachTurnLocked();
    }

    fn detachTurnLocked(self: *SessionHost) ![]const u8 {
        const root_id = try self.backgrounds.detach() orelse return error.TurnNotRunning;
        self.running.store(false, .release);
        const owner = self.backgrounds.coordinator.find(root_id) orelse return error.TurnNotRunning;
        const root: *background_mod.Root = @ptrCast(@alignCast(owner.context orelse return error.TurnNotRunning));
        root.output_mutex.lockUncancelable(io_mod.getIo());
        defer root.output_mutex.unlock(io_mod.getIo());
        var retained = (try self.backgrounds.snapshotDetail(self.alloc, root_id)) orelse return error.TurnNotRunning;
        defer retained.deinit(self.alloc);
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            const active = self.state() orelse return error.SessionNotFound;
            _ = try self.background_presentations.retain(self.alloc, root_id, &retained, active.workspace_root, if (self.detail_binding) |*binding| binding.retainer() else null);
            self.crew.detachTurn(root_id);
            self.crew_stream.active = false;
            // The notice belongs to the root it reports, after its shown reply.
            try self.transcript.apply(.{ .semantic_notice = .{
                .topic = "background",
                .tone = .information,
                .body = localized_text.format(.app_input, "background_turn_continues", &.{.{ .unsigned = root_id }}),
            } });
            try self.transcript.retainDetachedRoot(root_id);
            try self.rebuildTranscript(true);
        }
        try self.publish(.{ .type = "blocks_reset", .blocks = self.transcript.blocks.items });
        const wire = try std.fmt.bufPrint(&self.wire_turn_id, "t{d}", .{root_id});
        self.wire_turn_id_len = wire.len;
        try self.publishBackground();
        try self.publishCrew(false);
        return self.wire_turn_id[0..self.wire_turn_id_len];
    }

    pub fn publishBackground(self: *SessionHost) !void {
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"type\":\"background\",\"background\":");
        try self.writeBackground(&out.writer);
        try out.writer.writeByte('}');
        try self.publishJson(out.written());
    }

    fn backgroundValue(alloc: Allocator, rows: []const background_mod.Row) !std.json.Value {
        var values = std.json.Array.init(alloc);
        try values.ensureTotalCapacity(rows.len);
        for (rows) |row| {
            const wire = try std.fmt.allocPrint(alloc, "t{d}", .{row.turn_id});
            const wire_state: []const u8 = if (std.mem.eql(u8, row.state, "completed")) "completed" else if (std.mem.eql(u8, row.state, "cancelled")) "cancelled" else if (std.mem.eql(u8, row.state, "failed")) "failed" else if (std.mem.eql(u8, row.state, "interrupted")) (if (row.cancel_requested) "cancelled" else "failed") else if (row.pending_interactions != 0) "waiting" else "running";
            values.appendAssumeCapacity(try @import("snapshot_value.zig").borrow(alloc, .{ .turn_id = wire, .title = row.title, .state = wire_state, .started_at_ms = row.started_at_ms }, .{}));
        }
        return .{ .array = values };
    }

    /// Caller already pins an explicitly attached parent through the registry.
    pub fn writeBackgroundSnapshot(self: *SessionHost, alloc: Allocator, locale: i18n.Locale, presentation: @import("settings.zig").Presentation, connection_id: u64, wire_id: []const u8, subscribe: bool, writer: *std.Io.Writer) !u64 {
        const root_id = try parseTurnId(wire_id);
        var buffered: std.Io.Writer.Allocating = .init(alloc);
        defer buffered.deinit();
        const cutoff = blk: {
            self.dispatch_mutex.lockUncancelable(io_mod.getIo());
            defer self.dispatch_mutex.unlock(io_mod.getIo());
            // Just like the listing, admit any durable background record. Delivery
            // marks the reminder as reported, not the transcript as unavailable.
            if (!self.backgrounds.hasSnapshotRow(root_id)) return error.InvalidParams;
            const root: ?*background_mod.Root = if (self.backgrounds.coordinator.find(root_id)) |owner| if (owner.context) |context| @ptrCast(@alignCast(context)) else null else null;
            if (root) |live| live.output_mutex.lockUncancelable(io_mod.getIo());
            defer if (root) |live| live.output_mutex.unlock(io_mod.getIo());
            // The projection keeps the detail's capability beyond this request, so
            // it comes from the session allocator, never the caller's arena.
            var detail: ?@import("../agent/root_turn_coordinator.zig").BackgroundTurnDetail = null;
            defer if (detail) |*value| value.deinit(self.alloc);
            self.mutex.lockUncancelable(io_mod.getIo());
            if (!self.background_presentations.models.contains(root_id)) {
                self.mutex.unlock(io_mod.getIo());
                detail = (try self.backgrounds.snapshotDetail(self.alloc, root_id)) orelse return error.InvalidParams;
                self.mutex.lockUncancelable(io_mod.getIo());
            }
            defer self.mutex.unlock(io_mod.getIo());
            if (!self.connections.contains(connection_id)) return error.InvalidParams;
            const active = self.state() orelse return error.SessionNotFound;
            const model = self.background_presentations.models.get(root_id) orelse try self.background_presentations.retain(self.alloc, root_id, &detail.?, active.workspace_root, if (self.detail_binding) |*binding| binding.retainer() else null);
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const cutoff = self.events.last_seq;
            const value = try @import("snapshot_value.zig").borrow(arena.allocator(), .{ .turn_id = wire_id, .seq = cutoff, .blocks = model.model.blocks.items }, .{});
            try encode.writeSnapshotFor(alloc, &buffered.writer, value, locale, presentation);
            if (subscribe) try self.background_presentations.subscribe(self.alloc, connection_id, root_id);
            break :blk cutoff;
        };
        writer.writeAll(buffered.written()) catch |err| {
            if (subscribe) {
                self.mutex.lockUncancelable(io_mod.getIo());
                defer self.mutex.unlock(io_mod.getIo());
                self.background_presentations.unsubscribe(connection_id, root_id);
            }
            return err;
        };
        return cutoff;
    }

    pub fn unsubscribeBackground(self: *SessionHost, connection_id: u64, wire_id: []const u8) !void {
        const root_id = try parseTurnId(wire_id);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.connections.contains(connection_id)) return error.InvalidParams;
        self.background_presentations.unsubscribe(connection_id, root_id);
    }

    fn writeBackground(self: *SessionHost, writer: *std.Io.Writer) !void {
        var snapshot_value = try self.backgrounds.snapshot(self.alloc);
        defer snapshot_value.deinit();
        self.mutex.lockUncancelable(io_mod.getIo());
        self.background_presentations.prune(self.alloc, snapshot_value.rows);
        self.mutex.unlock(io_mod.getIo());
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        try std.json.Stringify.value(try backgroundValue(arena.allocator(), snapshot_value.rows), .{}, writer);
    }

    pub fn reapCompletedRoots(self: *SessionHost) void {
        if (comptime @import("builtin").single_threaded) return;
        self.reap_mutex.lockUncancelable(io_mod.getIo());
        defer self.reap_mutex.unlock(io_mod.getIo());
        var index: usize = 0;
        while (true) {
            self.backgrounds.admission_mutex.lockUncancelable(io_mod.getIo());
            if (index >= self.backgrounds.roots.items.len) {
                self.backgrounds.admission_mutex.unlock(io_mod.getIo());
                break;
            }
            const root = self.backgrounds.roots.items[index];
            index += 1;
            const active: ?*acp.ActivePrompt = if (root.context) |context| @ptrCast(@alignCast(context)) else null;
            const reapable = root.owner.context == @as(*anyopaque, @ptrCast(root)) and active != null and active.?.reapable.load(.acquire);
            const thread = if (reapable) root.owner.takeThread() else null;
            self.backgrounds.admission_mutex.unlock(io_mod.getIo());
            if (thread) |value| {
                @import("engine/prompt_test_controls.zig").noteReapBeforeJoin();
                value.join();
            }
            if (reapable and !root.owner.hasThread()) {
                self.finishRootProgressGraph(root);
            }
        }
    }

    fn finishRootProgressGraph(self: *SessionHost, root: *background_mod.Root) void {
        const ready = blk: {
            self.backgrounds.coordinator.mutex.lockUncancelable(io_mod.getIo());
            defer self.backgrounds.coordinator.mutex.unlock(io_mod.getIo());
            break :blk !root.owner.state.live() and
                self.backgrounds.coordinator.foregroundId() != root.owner.id and
                root.owner.progress_graph.shared != null;
        };
        if (!ready) return;
        self.runtime.side_services.planner.backgroundTurn(root.owner.id);
        self.backgrounds.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.backgrounds.coordinator.mutex.unlock(io_mod.getIo());
        if (!root.owner.state.live() and self.backgrounds.coordinator.foregroundId() != root.owner.id) {
            root.owner.progress_graph.finish(&root.owner.progress_snapshot);
        }
    }

    pub fn resumeSubmission(self: *SessionHost, revision: u64, mode: []const u8) !void {
        const callback = self.resume_submission_fn orelse return error.SessionRegistryUnavailable;
        try callback(self.new_session_context.?, self, revision, mode);
    }

    pub fn suggestAsync(self: *SessionHost, connection_id: u64, request_id: ?jsonrpc.RequestId) !void {
        return self.queueQuery(connection_id, request_id, null, null);
    }

    /// Read-only `/mcp` and `/skills` menu data; MCP reads perform server
    /// I/O, so they never run on the dispatcher. Params are copied.
    pub fn menuQueryAsync(self: *SessionHost, connection_id: u64, request_id: ?jsonrpc.RequestId, kind: mcp_menu.Query, locale: i18n.Locale, params: std.json.Value) !void {
        if (request_id == null) return;
        const bytes = try std.json.Stringify.valueAlloc(self.alloc, params, .{});
        defer self.alloc.free(bytes);
        var owned = try std.json.parseFromSlice(std.json.Value, self.alloc, bytes, .{ .allocate = .alloc_always });
        errdefer owned.deinit();
        return self.queueQuery(connection_id, request_id, .{ .kind = kind, .locale = locale, .params = owned }, null);
    }

    /// Whiteboard ASR transcription & Co-Drawer run off the JSON-RPC dispatcher thread.
    pub fn whiteboardQueryAsync(self: *SessionHost, connection_id: u64, request_id: ?jsonrpc.RequestId, kind: @FieldType(QueryTask.WhiteboardQuery, "kind"), params: std.json.Value) !void {
        if (request_id == null) return;
        const bytes = try std.json.Stringify.valueAlloc(self.alloc, params, .{});
        defer self.alloc.free(bytes);
        var owned = try std.json.parseFromSlice(std.json.Value, self.alloc, bytes, .{ .allocate = .alloc_always });
        errdefer owned.deinit();
        return self.queueQuery(connection_id, request_id, null, .{ .kind = kind, .params = owned });
    }

    /// On success the task owns `menu`/`whiteboard`; on failure the caller still does.
    fn queueQuery(self: *SessionHost, connection_id: u64, request_id: ?jsonrpc.RequestId, menu: ?QueryTask.MenuQuery, whiteboard_q: ?QueryTask.WhiteboardQuery) !void {
        const request = request_id orelse return;
        const task = try self.alloc.create(QueryTask);
        errdefer self.alloc.destroy(task);
        task.* = .{ .host = self, .connection_id = connection_id, .request_id = switch (request) {
            .string => |text| .{ .string = try self.alloc.dupe(u8, text) },
            else => request,
        } };
        errdefer if (task.request_id == .string) self.alloc.free(task.request_id.string);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        // A finished task has sent its reply and released this mutex.
        reapFinished(QueryTask, self.alloc, &self.query_tasks);
        try self.query_tasks.ensureUnusedCapacity(self.alloc, 1);
        task.menu = menu;
        errdefer task.menu = null;
        task.whiteboard = whiteboard_q;
        errdefer task.whiteboard = null;
        if (comptime !@import("builtin").single_threaded) {
            if (!self.runtime.cfg.cooperative) task.thread = try io_mod.spawnThread(.{}, QueryTask.run, .{task});
        }
        self.query_tasks.appendAssumeCapacity(task);
    }

    fn sendHostedFrame(raw: ?*anyopaque, bytes: []const u8) !void {
        const active: *acp.ActivePrompt = @ptrCast(@alignCast(raw.?));
        const self: *SessionHost = @ptrCast(@alignCast(active.sender_context.?));
        if (active.connection_id) |connection_id| {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            const connection = self.connections.get(connection_id) orelse return;
            try connection.send_fn(connection.ctx, std.mem.trimEnd(u8, bytes, "\r\n"));
        }
    }

    pub fn dispatch(self: *SessionHost, msg: *jsonrpc.Message) !void {
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer self.dispatch_mutex.unlock(io_mod.getIo());
        var binding = self.environment.bind();
        defer binding.deinit();
        try acp_adapter.dispatchMessage(&self.runtime, msg);
    }

    pub fn submit(self: *SessionHost, text: []const u8) ![]const u8 {
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        try std.json.Stringify.value(&.{.{ .type = "text", .text = text }}, .{}, &out.writer);
        return self.submitBlocks(out.written());
    }

    pub fn submitBlocks(self: *SessionHost, blocks_json: []const u8) ![]const u8 {
        try self.pollCommands();
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer self.dispatch_mutex.unlock(io_mod.getIo());
        return self.submitBlocksLocked(blocks_json);
    }

    /// A fork retains its history's origin namespace, not its draft revisions.
    pub fn draftPresentationId(self: *SessionHost, alloc: Allocator, revision: u64) ![]u8 {
        return std.fmt.allocPrint(alloc, "draft-{s}-{d}", .{ self.id(), revision });
    }

    pub const PreparedQueuedDraft = struct {
        host: *SessionHost,
        allocator: Allocator,
        wire: ?[]const u8,
        model: transcript_mod.PreparedQueuedUser,
        publication: PreparedPublication,
        authority: union(enum) {
            steer: background_mod.PreparedSteer,
            follow_up: background_mod.PreparedFollowUp,
            rich: background_mod.PreparedRichSteering,
        },
        committed: bool = false,

        /// Consumes the prepared snapshot only after durable draft consumption.
        /// Every operation from here through publication is allocation-free.
        pub fn commit(self: *PreparedQueuedDraft, draft_snapshot: *drafts_mod.Snapshot) ?[]const u8 {
            std.debug.assert(!self.committed);
            const prompt_bytes = draft_snapshot.draft.text.len;
            const Receipt = struct { bytes: usize, depth: usize, fast_mode: bool, effort: types.ReasoningEffort, context: telemetry.Context };
            // Authority fences retain both root queues until this commit.
            // Idle ACP-block follow-ups receive their receipt at root admission,
            // after image placeholder rewriting determines the effective bytes.
            const receipt: ?Receipt = switch (self.authority) {
                .steer => |authority| .{
                    .bytes = authority.queued.turn.text.len,
                    .depth = authority.root.state.steering.messages.items.len + authority.root.follow_up.messages.items.len + authority.root.rich_steering.items.len + 1,
                    .fast_mode = authority.root.state.fast_mode,
                    .effort = authority.root.state.effort,
                    .context = authority.root.telemetry_context,
                },
                .rich => |authority| .{
                    .bytes = authority.input.?.text.len,
                    .depth = authority.root.state.steering.messages.items.len + authority.root.follow_up.messages.items.len + authority.root.rich_steering.items.len + 1,
                    .fast_mode = authority.root.state.fast_mode,
                    .effort = authority.root.state.effort,
                    .context = authority.root.telemetry_context,
                },
                .follow_up => null,
            };
            const root_id: ?u64 = switch (self.authority) {
                .steer => |authority| authority.root.owner.id,
                .rich => |authority| authority.root.owner.id,
                .follow_up => null,
            };
            switch (self.authority) {
                .steer => |*authority| {
                    _ = authority.commit(draft_snapshot);
                },
                .follow_up => |*authority| {
                    authority.commit();
                    self.host.queued_drafts.appendAssumeCapacity(draft_snapshot.*);
                    draft_snapshot.* = undefined;
                },
                .rich => |*authority| authority.commit(draft_snapshot),
            }
            self.host.transcript.commitQueuedUser(&self.model);
            self.host.transcript.clearEvents();
            self.publication.commit();
            self.committed = true;
            var binding = self.host.environment.bind();
            defer binding.deinit();
            if (receipt) |accepted| telemetry.log(.debug, "worker", accepted.context, "queued prompt bytes={d} queue_depth={d} fast_mode={s} effort={s}", .{ accepted.bytes, accepted.depth, if (accepted.fast_mode) "true" else "false", accepted.effort.label() });
            if (root_id) |root_turn_id| {
                telemetry.event(.info, "worker", "prompt_enqueue", .{ .session_id = self.host.id(), .turn_id = root_turn_id }, "prompt_bytes={d} delivery=queued", .{prompt_bytes});
            } else {
                telemetry.event(.info, "worker", "prompt_enqueue", .{ .session_id = self.host.id() }, "prompt_bytes={d} delivery=queued", .{prompt_bytes});
            }
            return self.wire;
        }

        pub fn deinit(self: *PreparedQueuedDraft) void {
            switch (self.authority) {
                inline else => |*authority| authority.deinit(),
            }
            self.publication.deinit();
            self.model.deinit(self.host.alloc);
            if (!self.committed) if (self.wire) |wire| self.allocator.free(wire);
            self.host.mutex.unlock(io_mod.getIo());
        }
    };

    /// Caller holds dispatch_mutex. The token retains host.mutex and authority
    /// queue fences until commit/deinit, so consumption cannot overtake its card.
    pub fn prepareQueuedDraftLocked(self: *SessionHost, alloc: Allocator, draft_snapshot: *drafts_mod.Snapshot, blocks: []const u8, mode: []const u8) !PreparedQueuedDraft {
        if (!std.mem.eql(u8, mode, "follow_up") and !std.mem.eql(u8, mode, "steer")) return error.InvalidParams;
        const foreground = self.backgrounds.foreground();
        const steerable = if (foreground) |root| root.owner.state.live() and !root.state.cancel_flag.load(.acquire) else false;
        // Manual /compact holds the session without a root to steer, and a
        // root can settle between the client's running snapshot and this
        // admission. Either way the message waits and runs next, as a follow-up.
        const follow_up = std.mem.eql(u8, mode, "follow_up") or !steerable;
        const queued_mode = if (follow_up) "follow_up" else mode;
        const draft = draft_snapshot.draft;
        if (draft_snapshot.skill_selection == null) {
            var catalog = self.runtime.skills.acquireCatalog();
            defer catalog.deinit();
            draft_snapshot.skill_selection = try @import("skill_selection.zig").capture(draft_snapshot.arena.allocator(), catalog.items, draft.text, draft.skills, draft.skill_paths);
        }
        const presentation_id = try self.draftPresentationId(alloc, draft.revision);
        defer alloc.free(presentation_id);
        const images = try alloc.alloc(transcript_mod.UserImage, draft.attachments.len);
        defer alloc.free(images);
        for (draft.attachments, images) |attachment, *image| image.* = .{
            .blob_id = attachment.blob_id,
            .mime_type = attachment.mime_type,
            .size = attachment.size,
            .name = attachment.name,
            .source_path = attachment.source_path,
        };
        var wire: ?[]const u8 = null;
        errdefer if (wire) |value| alloc.free(value);
        if (!steerable) {
            try self.queued_drafts.ensureUnusedCapacity(self.alloc, 1);
        } else if (!follow_up) {
            wire = try std.fmt.allocPrint(alloc, "t{d}", .{foreground.?.owner.id});
        }
        self.mutex.lockUncancelable(io_mod.getIo());
        errdefer self.mutex.unlock(io_mod.getIo());
        var prepared = try self.transcript.prepareQueuedUser(.{
            .block_id = presentation_id,
            .kind = .user,
            .text = .{ .literal = draft.text },
            .images = images,
            .skills = draft_snapshot.skill_selection.?.names,
            .skill_tokens = draft.skill_tokens,
            .queued = queued_mode,
        });
        errdefer prepared.deinit(self.alloc);
        var publication = try PreparedPublication.prepareValue(self, prepared.event, 1);
        errdefer publication.deinit();
        var authority: @FieldType(PreparedQueuedDraft, "authority") = if (!steerable)
            .{ .follow_up = try self.backgrounds.prepareFollowUp(.{ .blocks = blocks, .presentation_id = presentation_id }) }
        else if (draft.skills.len != 0 or draft.attachments.len != 0)
            .{ .rich = try self.backgrounds.prepareRichSteering(blocks, presentation_id, draft, follow_up) }
        else
            .{ .steer = try self.backgrounds.prepareSteer(.{ .text = @constCast(draft.text), .skills = draft_snapshot.skill_selection.?.names, .presentation_id = presentation_id }, follow_up) };
        if (authority == .rich and self.runtime.context_enabled) {
            errdefer authority.rich.deinit();
            const rich = &authority.rich;
            // Rich steering runs as its own later prompt; like main, it carries
            // the project context, image scopes included, from its admission.
            rich.context = try self.runtime.cfg.context_registry.gatherDefaultSnapshot(self.backgrounds.alloc, .{
                .workspace_root = rich.root.state.workspace_root,
                .access_scope = self.runtime.workspace_access.scope(rich.root.state.workspace_root),
                .targets = rich.input.?.targets,
                .omissions = rich.input.?.omissions,
                .omission_summary = rich.input.?.omission_summary,
                .context_limits = self.runtime.context_limits,
            });
        }
        return .{ .host = self, .allocator = alloc, .wire = wire, .model = prepared, .publication = publication, .authority = authority };
    }

    fn discardQueuedUser(raw: *anyopaque, presentation_id: []const u8) void {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.transcript.removeQueuedUser(presentation_id) catch |err| {
            telemetry.log(.err, "host", .{ .session_id = self.id() }, "queued user removal failed err={s}", .{@errorName(err)});
            return;
        };
        defer self.transcript.clearEvents();
        self.flushTranscriptEventsLocked() catch |err| telemetry.log(.err, "host", .{ .session_id = self.id() }, "queued user removal publication failed err={s}", .{@errorName(err)});
    }

    fn prepareBlocksPrompt(self: *SessionHost, blocks_json: []const u8, continue_recovery: bool) !*acp.ActivePrompt {
        const canonical = self.state() orelse return error.SessionNotFound;
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"sessionId\":");
        try jsonrpc.writeJsonStr(canonical.session_id, &out.writer);
        try out.writer.writeAll(",\"prompt\":");
        try out.writer.writeAll(if (continue_recovery) "[]" else blocks_json);
        if (continue_recovery) try out.writer.writeAll(",\"_meta\":{\"reirin\":{\"continueRecovery\":true}}");
        try out.writer.writeByte('}');
        const msg: jsonrpc.Message = .{ .id = .{ .integer = -1 }, .method = "session/prompt", .params_raw = out.written() };
        return acp.preparePrompt(&self.runtime, self.alloc, &msg, .{});
    }

    /// Caller holds dispatch_mutex. Submits a visual's structured action as
    /// its own user input, never touching the shared composer draft. The
    /// model sees `[Visual Action] label` plus the action JSON; transcripts
    /// show the label with `visual_action`. Returns the turn id when one
    /// started or was steered, null for a queued follow-up.
    pub fn submitVisualActionLocked(self: *SessionHost, alloc: Allocator, action: transcript_mod.VisualAction, mode: []const u8) !?[]const u8 {
        const background = std.mem.eql(u8, mode, "background");
        const steer = std.mem.eql(u8, mode, "steer");
        const follow_up = std.mem.eql(u8, mode, "follow_up");
        if (!background and !steer and !follow_up and !std.mem.eql(u8, mode, "prompt")) return error.InvalidParams;
        const text = try transcript_mod.visualActionPromptText(alloc, action);
        defer alloc.free(text);
        var blocks: std.Io.Writer.Allocating = .init(alloc);
        defer blocks.deinit();
        try std.json.Stringify.value(&.{.{ .type = "text", .text = text }}, .{}, &blocks.writer);
        acp.reapRuntime(&self.runtime);
        const steerable = if (self.backgrounds.foreground()) |root| root.owner.state.live() and !root.state.cancel_flag.load(.acquire) else false;
        if (steerable and (steer or follow_up)) {
            if (follow_up) {
                try self.backgrounds.enqueueFollowUp(.{ .blocks = blocks.written() });
                return null;
            }
            const root_id = try self.backgrounds.steer(.{ .text = text });
            return try std.fmt.allocPrint(alloc, "t{d}", .{root_id});
        }
        if (background) _ = self.detachTurnLocked() catch |err| switch (err) {
            error.TurnNotRunning => {},
            else => return err,
        };
        return try alloc.dupe(u8, try self.submitBlocksLocked(blocks.written()));
    }

    /// Caller holds dispatch_mutex across prompt preparation and publication.
    pub fn submitBlocksLocked(self: *SessionHost, blocks_json: []const u8) ![]const u8 {
        if (self.pending_tree != null) return error.InteractionPending;
        acp.reapRuntime(&self.runtime);
        if (self.running.load(.acquire)) return error.SessionBusy;
        const active = try self.prepareBlocksPrompt(blocks_json, false);
        errdefer acp.destroyHostedPrompt(active);
        var binding = self.environment.bind();
        defer binding.deinit();
        try self.startAcpPrompt(active);
        return self.wire_turn_id[0..self.wire_turn_id_len];
    }

    pub const RestoredInput = struct {
        text: []const u8,
        attachments: []const drafts_mod.BlobRef,
        skills: []const []const u8,
        skill_tokens: ?[]const drafts_mod.SkillToken = null,
        skill_paths: ?[]const drafts_mod.SkillPath = null,

        fn copy(alloc: Allocator, draft: drafts_mod.Draft) !RestoredInput {
            const text = try alloc.dupe(u8, draft.text);
            const attachments = try alloc.dupe(drafts_mod.BlobRef, draft.attachments);
            for (attachments) |*attachment| {
                attachment.blob_id = try alloc.dupe(u8, attachment.blob_id);
                attachment.mime_type = try alloc.dupe(u8, attachment.mime_type);
                if (attachment.name) |name| attachment.name = try alloc.dupe(u8, name);
                if (attachment.source_path) |path| attachment.source_path = try alloc.dupe(u8, path);
            }
            const skills = try alloc.alloc([]const u8, draft.skills.len);
            for (draft.skills, skills) |name, *owned_name| owned_name.* = try alloc.dupe(u8, name);
            const skill_tokens = if (draft.skill_tokens) |tokens| copied: {
                const owned_tokens = try alloc.dupe(drafts_mod.SkillToken, tokens);
                for (owned_tokens) |*token| {
                    token.name = try alloc.dupe(u8, token.name);
                    token.path = try alloc.dupe(u8, token.path);
                }
                break :copied owned_tokens;
            } else null;
            const skill_paths = if (draft.skill_paths) |paths| copied: {
                const owned_paths = try alloc.dupe(drafts_mod.SkillPath, paths);
                for (owned_paths) |*path| {
                    path.name = try alloc.dupe(u8, path.name);
                    path.path = try alloc.dupe(u8, path.path);
                }
                break :copied owned_paths;
            } else null;
            return .{ .text = text, .attachments = attachments, .skills = skills, .skill_tokens = skill_tokens, .skill_paths = skill_paths };
        }
    };

    pub const PreparedCancellation = struct {
        host: *SessionHost,
        allocator: Allocator,
        root: ?*background_mod.Root,
        scratch: std.heap.ArenaAllocator,
        ids: []const []const u8,
        revisions: []const u64,
        restored: []const RestoredInput,
        restore: drafts_mod.PreparedRestoreQueued,
        removals: transcript_mod.PreparedQueuedRemovals,
        publications: std.ArrayList(PreparedPublication),
        warning: ?PreparedPublication,
        draft_sequence_offset: u64,
        persistence_error: ?error{DurableReplacePostRenameFailed} = null,
        published: bool = false,
        committed: bool = false,
        owns_dispatch: bool = false,
        cancel_root: bool = true,

        pub fn restoredSnapshot(self: *const PreparedCancellation) ?*const drafts_mod.Snapshot {
            return self.restore.restoredSnapshot();
        }

        /// Every response, draft frame, removal, and warning must already have
        /// a prepared transport slot. A returned error has published nothing.
        pub fn publish(self: *PreparedCancellation) !?error{DurableReplacePostRenameFailed} {
            self.persistence_error = try self.restore.publish();
            self.published = true;
            return self.persistence_error;
        }

        /// Transfers the returned draft to the caller. All authoritative work
        /// from the durable publish through transport enqueue is infallible.
        pub fn commit(self: *PreparedCancellation, draft_publication: ?*PreparedPublication) ?drafts_mod.Snapshot {
            std.debug.assert(self.published and !self.committed);
            const restored = self.restore.commit();
            std.debug.assert((restored != null) == (draft_publication != null));
            if (restored != null and self.ids.len != 0) {
                if (self.root) |root| {
                    root.state.steering.discardRestored(self.host.alloc, self.ids);
                    root.follow_up.discardRestored(self.host.alloc, self.ids);
                    root.discardRestoredRichLocked(self.ids);
                }
                self.host.backgrounds.discardRestoredFollowUpsLocked(self.ids);
                var index: usize = 0;
                while (index < self.host.queued_drafts.items.len) {
                    const revision = self.host.queued_drafts.items[index].draft.revision;
                    const matched = for (self.revisions) |accepted_revision| {
                        if (accepted_revision == revision) break true;
                    } else false;
                    if (matched) {
                        var removed = self.host.queued_drafts.orderedRemove(index);
                        removed.deinit();
                    } else index += 1;
                }
            }
            self.host.transcript.commitQueuedRemovals(&self.removals);
            self.host.transcript.clearEvents();
            if (self.cancel_root) if (self.root) |root| {
                root.state.cancel_flag.store(true, .release);
                root.owner.worker.requestInteractiveCancel();
            };
            for (self.publications.items) |*publication| publication.commit();
            if (draft_publication) |publication| publication.commit();
            if (self.persistence_error != null) self.warning.?.commit();
            self.committed = true;
            if (!self.cancel_root and restored != null and self.ids.len != 0) {
                if (self.root) |root| {
                    var binding = self.host.environment.bind();
                    defer binding.deinit();
                    const remaining = root.state.steering.messages.items.len + root.follow_up.messages.items.len + root.rich_steering.items.len;
                    telemetry.event(.info, "worker", "prompt_steering_retracted", root.telemetry_context, "remaining={d}", .{remaining});
                }
            }
            return restored;
        }

        pub fn deinit(self: *PreparedCancellation) void {
            std.debug.assert(!self.published or self.committed);
            if (self.warning) |*warning| warning.deinit();
            for (self.publications.items) |*publication| publication.deinit();
            self.publications.deinit(self.allocator);
            self.removals.deinit(self.host.alloc);
            self.restore.deinit();
            self.scratch.deinit();
            if (self.root) |root| root.steering_boundary_mutex.unlock(io_mod.getIo());
            self.host.backgrounds.coordinator.mutex.unlock(io_mod.getIo());
            self.host.mutex.unlock(io_mod.getIo());
            if (self.owns_dispatch) self.host.dispatch_mutex.unlock(io_mod.getIo());
            if (self.committed and self.cancel_root) {
                if (self.owns_dispatch) self.host.cancel() else self.host.cancelLocked();
            }
            self.* = undefined;
        }
    };

    pub fn prepareCancellation(self: *SessionHost, alloc: Allocator) !PreparedCancellation {
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        errdefer self.dispatch_mutex.unlock(io_mod.getIo());
        var prepared = try self.prepareCancellationLocked(alloc);
        prepared.owns_dispatch = true;
        return prepared;
    }

    /// Caller holds dispatch_mutex and retains it through prepared.deinit().
    pub fn prepareCancellationLocked(self: *SessionHost, alloc: Allocator) !PreparedCancellation {
        return self.prepareDraftRestoreLocked(alloc, true);
    }

    pub fn prepareRetraction(self: *SessionHost, alloc: Allocator) !PreparedCancellation {
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        errdefer self.dispatch_mutex.unlock(io_mod.getIo());
        var prepared = try self.prepareDraftRestoreLocked(alloc, false);
        prepared.owns_dispatch = true;
        return prepared;
    }

    fn prepareDraftRestoreLocked(self: *SessionHost, alloc: Allocator, cancel_root: bool) !PreparedCancellation {
        self.mutex.lockUncancelable(io_mod.getIo());
        errdefer self.mutex.unlock(io_mod.getIo());
        self.backgrounds.coordinator.mutex.lockUncancelable(io_mod.getIo());
        errdefer self.backgrounds.coordinator.mutex.unlock(io_mod.getIo());
        const foreground = self.backgrounds.coordinator.foregroundId();
        const root: ?*background_mod.Root = if (foreground) |root_id| found: {
            for (self.backgrounds.roots.items) |value| {
                if (value.owner.id == root_id and value.owner.context == @as(*anyopaque, @ptrCast(value))) break :found value;
            }
            break :found null;
        } else null;
        if (root) |value| value.steering_boundary_mutex.lockUncancelable(io_mod.getIo());
        errdefer if (root) |value| value.steering_boundary_mutex.unlock(io_mod.getIo());
        const rich: []background_mod.RestorableDraft = if (root) |value| try value.snapshotRichDrafts(alloc) else &.{};
        defer {
            for (rich) |*value| value.original.deinit();
            alloc.free(rich);
        }
        const plain: []libreirin_steering.Entry = if (root) |value| try value.state.steering.snapshotForRestore(alloc) else &.{};
        defer {
            for (plain) |*entry| entry.deinit(alloc);
            alloc.free(plain);
        }
        const root_follow_ups: []libreirin_steering.Entry = if (root) |value| try value.follow_up.snapshotForRestore(alloc) else &.{};
        defer {
            for (root_follow_ups) |*entry| entry.deinit(alloc);
            alloc.free(root_follow_ups);
        }
        const follow_ups = try self.backgrounds.snapshotFollowUpsLocked(alloc);
        defer {
            for (follow_ups) |*value| value.deinit(alloc);
            alloc.free(follow_ups);
        }
        var scratch = std.heap.ArenaAllocator.init(alloc);
        errdefer scratch.deinit();
        const a = scratch.allocator();
        const Item = struct { draft: drafts_mod.Draft, presentation_id: []const u8, revision: u64 };
        var items: std.ArrayList(Item) = .empty;
        for (rich) |value| try items.append(a, .{ .draft = value.original.draft, .presentation_id = value.presentation_id, .revision = value.original.draft.revision });
        for (plain) |entry| {
            const original = entry.original orelse continue;
            const presentation_id = entry.turn.presentation_id orelse return error.InvalidSteeringMetadata;
            try items.append(a, .{ .draft = original.draft, .presentation_id = presentation_id, .revision = original.draft.revision });
        }
        for (root_follow_ups) |entry| {
            const original = entry.original orelse continue;
            const presentation_id = entry.turn.presentation_id orelse return error.InvalidSteeringMetadata;
            try items.append(a, .{ .draft = original.draft, .presentation_id = presentation_id, .revision = original.draft.revision });
        }
        for (self.queued_drafts.items) |draft| {
            const presentation_id = try self.draftPresentationId(a, draft.draft.revision);
            const queued = for (follow_ups) |value| {
                if (value.presentation_id) |candidate| if (std.mem.eql(u8, presentation_id, candidate)) break true;
            } else false;
            if (queued) try items.append(a, .{ .draft = draft.draft, .presentation_id = presentation_id, .revision = draft.draft.revision });
        }
        @import("../shared/sort_utils.zig").sort(Item, items.items, {}, struct {
            fn lessThan(_: void, left: Item, right: Item) bool {
                return left.revision < right.revision;
            }
        }.lessThan);
        if (!cancel_root and items.items.len != 0) {
            items.items[0] = items.items[items.items.len - 1];
            items.items.len = 1;
        }
        const drafts = try a.alloc(drafts_mod.Draft, items.items.len);
        const ids = try a.alloc([]const u8, items.items.len);
        const revisions = try a.alloc(u64, items.items.len);
        for (items.items, drafts, ids, revisions) |item, *draft, *presentation_id, *revision| {
            draft.* = item.draft;
            presentation_id.* = try a.dupe(u8, item.presentation_id);
            revision.* = item.revision;
        }
        const active: ?*acp.ActivePrompt = if (root != null and root.?.context != null) @ptrCast(@alignCast(root.?.context.?)) else null;
        var consumed: ?drafts_mod.Snapshot = if (cancel_root and items.items.len == 0 and root != null and !root.?.prompt_terminal and active != null and active.?.submitted_draft != null)
            try active.?.submitted_draft.?.dupeOriginal(alloc)
        else if (cancel_root and items.items.len == 0 and self.pending_draft != null)
            try self.pending_draft.?.dupeOriginal(alloc)
        else
            null;
        defer if (consumed) |*value| value.deinit();
        const store = if (self.drafts) |*value| value else return error.SessionNotFound;
        var restore = if (items.items.len != 0)
            try store.prepareRestoreQueued(alloc, drafts)
        else if (consumed) |draft|
            try store.prepareRestoreActive(alloc, draft.draft)
        else
            drafts_mod.PreparedRestoreQueued{};
        errdefer restore.deinit();
        const restored = try a.alloc(RestoredInput, if (restore.restoredSnapshot() == null) 0 else if (items.items.len != 0) items.items.len else 1);
        if (items.items.len != 0) {
            for (items.items, restored) |item, *copy| copy.* = try RestoredInput.copy(a, item.draft);
        } else if (restored.len != 0) {
            restored[0] = try RestoredInput.copy(a, consumed.?.draft);
        }
        var removals = try self.transcript.prepareQueuedRemovals(ids);
        errdefer removals.deinit(self.alloc);
        var publications: std.ArrayList(PreparedPublication) = .empty;
        errdefer {
            for (publications.items) |*publication| publication.deinit();
            publications.deinit(alloc);
        }
        try publications.ensureTotalCapacity(alloc, removals.events.len);
        for (removals.events, 0..) |event, index| {
            publications.appendAssumeCapacity(try PreparedPublication.prepareValue(self, event, try std.math.add(u64, @intCast(index), 1)));
        }
        const draft_sequence_offset = try std.math.add(u64, @intCast(removals.events.len), 1);
        const warning = if (restore.restoredSnapshot() != null and store.dir != null)
            try PreparedPublication.prepare(self, .{
                .type = "notice",
                .level = "warning",
                .text = localized_text.text(.app_commands, "host_error_internal"),
                .code = "internal_error",
            }, try std.math.add(u64, draft_sequence_offset, 1))
        else
            null;
        return .{
            .host = self,
            .allocator = alloc,
            .root = root,
            .scratch = scratch,
            .ids = ids,
            .revisions = revisions,
            .restored = restored,
            .restore = restore,
            .removals = removals,
            .publications = publications,
            .warning = warning,
            .draft_sequence_offset = draft_sequence_offset,
            .cancel_root = cancel_root,
        };
    }

    pub fn cancelWithDraft(self: *SessionHost, alloc: Allocator) !?drafts_mod.Snapshot {
        var prepared = try self.prepareCancellation(alloc);
        defer prepared.deinit();
        var publication: ?PreparedPublication = if (prepared.restoredSnapshot()) |restored|
            try PreparedPublication.prepare(self, .{ .type = "draft", .draft = restored.draft }, prepared.draft_sequence_offset)
        else
            null;
        defer if (publication) |*value| value.deinit();
        _ = try prepared.publish();
        return prepared.commit(if (publication) |*value| value else null);
    }

    /// Clients confirm first; the request cancels the running target at once.
    pub fn requestCancellation(self: *SessionHost, kind: CancelKind, target: []const u8) !void {
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer self.dispatch_mutex.unlock(io_mod.getIo());
        switch (kind) {
            .background => if (!self.backgrounds.cancelBackground(try parseTurnId(target))) return error.TurnNotRunning,
            .child => {
                const child_host = self.runtime.dispatch_subagent_host orelse return error.TurnNotRunning;
                if (self.backgrounds.binding) |*binding| binding.subagent_host = child_host;
                try self.backgrounds.cancelChild(target);
            },
        }
    }

    /// Only root turns (`t<N>`) are addressable; legacy history ids are not.
    fn parseTurnId(value: []const u8) !u64 {
        return transcript_mod.rootTurnId(value) orelse error.InvalidParams;
    }

    /// Like main's TUI, a permission or question that blocks a turn raises
    /// AttentionRequired once per interaction. The broker emits under its own
    /// mutex (and a permission also under the worker mutex), while handlers
    /// such as Herdr's retake the worker mutex, so the maintenance pass runs
    /// them after those locks are released.
    fn queueAttention(self: *SessionHost, kind: interactions_mod.Kind, turn_key: ?[]const u8) void {
        const attention_kind: hooks.AttentionKind = switch (kind) {
            .permission => .permission,
            .question => .question,
            else => return,
        };
        const turn_id = parseTurnId(turn_key orelse return) catch return;
        self.attention_mutex.lockUncancelable(io_mod.getIo());
        defer self.attention_mutex.unlock(io_mod.getIo());
        self.pending_attention.append(self.alloc, .{ .turn_id = turn_id, .kind = attention_kind }) catch |err| {
            telemetry.log(.err, "hooks", .{ .turn_id = turn_id }, "attention checkpoint dropped err={s}", .{@errorName(err)});
        };
    }

    /// Maintenance/cooperative entry points only, holding no host, broker,
    /// coordinator or worker lock.
    fn dispatchPendingAttention(self: *SessionHost) void {
        if (self.query_cancel.load(.acquire)) return;
        self.attention_mutex.lockUncancelable(io_mod.getIo());
        var pending = self.pending_attention;
        self.pending_attention = .empty;
        self.attention_mutex.unlock(io_mod.getIo());
        defer pending.deinit(self.alloc);
        const active = self.state() orelse return;
        for (pending.items) |checkpoint| agent_runtime.dispatchAttentionRequiredCheckpoint(.{
            .view = self.runtime.lifecycle_view,
            .scope = .{ .kind = acp.hookScopeKind(&self.runtime), .workspace_root = active.workspace_root, .session_id = active.session_id },
            .outcome_allocator = self.alloc,
            .telemetry_ctx = .{ .turn_id = checkpoint.turn_id, .session_id = active.session_id },
        }, .{ .turn_id = checkpoint.turn_id, .kind = checkpoint.kind });
    }

    pub fn cancel(self: *SessionHost) void {
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer self.dispatch_mutex.unlock(io_mod.getIo());
        self.cancelLocked();
    }

    /// Caller holds dispatch_mutex.
    pub fn cancelLocked(self: *SessionHost) void {
        self.pending_recovery_turn_id.store(0, .release);
        acp.cancelRuntime(&self.runtime);
        _ = command_services.cancel(self);
        admission_mod.cancelSubmissionLocked(self);
        self.cancelForegroundRoot();
    }

    pub fn park(self: *SessionHost) !void {
        return self.parkWithPersistence(true);
    }

    /// Close joined the owned prompt but could not persist finalization or
    /// handoff state. Retire an idle host without retrying the failed write.
    pub fn parkAfterFinalizationFailure(self: *SessionHost) !void {
        return self.parkWithPersistence(false);
    }

    fn parkWithPersistence(self: *SessionHost, comptime persist_usage: bool) !void {
        // Command services stop with the session; quiesce joins them.
        if (self.liveness().retainsSession()) return error.SessionBusy;
        if (!self.quiesced) {
            if (self.state()) |active| {
                types.freePermissionGrantSlice(self.alloc, self.parked_grants);
                self.parked_grants = active.session_grants;
                active.session_grants = &.{};
                self.parked_mode = active.mode;
                self.parked_permission_mode = active.permission_mode;
            }
        }
        try self.quiesce(persist_usage);
        // Registry entries outlive parking; only reopen may retain directories.
        if (self.drafts) |*drafts| drafts.releaseDirectory();
        self.prompt_history.deinit(self.alloc);
        self.background_presentations.deinit(self.alloc);
        if (self.blobs) |blobs| if (self.blob_owner) |*owner| {
            try blobs.parkSession(owner.id());
        };
    }

    /// A null locale retains semantic fallbacks for daemon per-connection encoding.
    pub fn summary(self: *SessionHost, writer: *std.Io.Writer, locale: ?i18n.Locale) !void {
        const active = self.state() orelse return error.SessionNotFound;
        const live = self.liveness();
        const title: localized_text.LocalizedText = if (locale) |resolved|
            .{ .literal = session_display_metadata.displayTitle(resolved, .{ .text = self.title, .origin = self.title_origin }) }
        else switch (self.title_origin) {
            .literal => .{ .literal = self.title },
            .untitled_fallback => localized_text.text(.app_sessions, "untitled"),
            .image_fallback => localized_text.text(.app_sessions, "image_title"),
        };
        try std.json.Stringify.value(.{
            .session_id = active.session_id,
            .title = title,
            .workspace_root = active.workspace_root,
            .created_at_ms = if (active.writable) |writable| writable.state.created_at_ms else 0,
            .updated_at_ms = if (active.writable) |writable| writable.state.updated_at_ms else 0,
            .running = live.turns != 0,
            .background_turns = self.backgrounds.liveness().background,
            .attention = self.interactions.turnPendingCount(),
            .model = active.model,
            .attached_clients = live.attached,
            .history_len = self.historyLen(),
        }, .{}, writer);
    }

    /// Conversation turns in the live runtime, the resume picker's turn count.
    pub fn historyLen(self: *SessionHost) usize {
        const active = self.state() orelse return 0;
        return active.session_rt.agent.history.items.len;
    }

    /// Caller owns the returned JSON result object. In-process callers have no
    /// frame ceiling; framed routes use writeSnapshot with a bounded spool.
    pub fn snapshot(self: *SessionHost, alloc: Allocator, locale: i18n.Locale) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        _ = try self.writeSnapshot(alloc, locale, .display, &out.writer);
        return out.toOwnedSlice();
    }

    /// Streams one stable snapshot directly into `writer` (such as a bounded
    /// `Spool` that spills above 8 MiB to disk) and returns its exact event
    /// cutoff without first buffering the full JSON payload in RAM.
    /// The caller must discard partial output on failure.
    ///
    /// Crew, children and broker interactions are sampled outside the model
    /// mutex but must agree with the cutoff: a client drops every event at or
    /// below it. Their publishers hold crew_mutex (crew, children) or the broker
    /// mutex (interactions) through publication, so holding both until the
    /// cutoff is taken leaves every concurrent change after the cutoff.
    pub fn writeSnapshot(self: *SessionHost, alloc: Allocator, locale: i18n.Locale, presentation: @import("settings.zig").Presentation, writer: *std.Io.Writer) !u64 {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const metadata = arena.allocator();
        self.crew_mutex.lockUncancelable(io_mod.getIo());
        defer self.crew_mutex.unlock(io_mod.getIo());
        const child_projection = try self.childProjection(metadata);
        const crew = try crew_runtime.getLocked(self, alloc, locale, .{});
        defer alloc.free(crew);
        self.interactions.mutex.lockUncancelable(io_mod.getIo());
        defer self.interactions.mutex.unlock(io_mod.getIo());
        const pending = try self.interactions.pendingValuesLocked(metadata, .{ .terminal = presentation == .terminal });
        const pending_count = self.interactions.turnPendingCount();
        if (comptime @import("builtin").is_test) if (self.snapshot_sampled_hook) |hook| hook.run(hook.ctx, self);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const active = self.state() orelse return error.SessionNotFound;
        const snapshot_value = @import("snapshot_value.zig");
        var draft: ?drafts_mod.Snapshot = if (self.drafts) |*store| try store.snapshot(alloc) else null;
        defer if (draft) |*value| value.deinit();
        var backgrounds = try self.backgrounds.snapshot(alloc);
        defer backgrounds.deinit();
        const seq = self.events.last_seq;
        // A full snapshot resamples running tool clocks, so a reattached
        // client continues each row from the call's start.
        const activity = try self.transcript.sampleActivity(metadata, if (child_projection) |children| sampled: {
            var nonchild_count: usize = 0;
            for (self.transcript.activity) |item| if (!std.mem.eql(u8, item.kind, "subagent")) {
                nonchild_count += 1;
            };
            const items = try metadata.alloc(transcript_mod.Activity, nonchild_count + children.activity.len);
            var index: usize = 0;
            for (self.transcript.activity) |item| {
                if (std.mem.eql(u8, item.kind, "subagent")) continue;
                items[index] = item;
                index += 1;
            }
            @memcpy(items[index..], children.activity);
            break :sampled items;
        } else self.transcript.activity, io_mod.milliTimestamp());
        var value = try snapshot_value.borrow(metadata, .{
            .session = .{
                .session_id = active.session_id,
                .title = session_display_metadata.displayTitle(locale, .{ .text = self.title, .origin = self.title_origin }),
                .workspace_root = active.workspace_root,
                .created_at_ms = if (active.writable) |writable| writable.state.created_at_ms else 0,
                .updated_at_ms = if (active.writable) |writable| writable.state.updated_at_ms else 0,
                .running = self.running.load(.acquire),
                .background_turns = self.backgrounds.liveness().background,
                .attention = pending_count,
                .model = active.model,
                .attached_clients = self.connections.count(),
                .history_len = active.session_rt.agent.history.items.len,
            },
            .seq = seq,
            .blocks = self.transcript.blocks.items,
            .draft = if (draft) |current| current.draft else drafts_mod.Draft{ .revision = 0, .text = "", .attachments = &.{}, .skills = &.{} },
            .status = try self.statusSnapshot(),
            .progress = self.transcript.progress,
            .activity = activity,
            .children = if (child_projection) |children| children.children else self.transcript.children,
            .usage = self.transcript.usage,
        }, .{});
        try value.object.put(metadata, "interactions", pending);
        try value.object.put(metadata, "background", try backgroundValue(metadata, backgrounds.rows));
        try value.object.put(metadata, "config", try self.configValue(metadata));
        try value.object.put(metadata, "crew", try std.json.parseFromSliceLeaky(std.json.Value, metadata, crew, .{}));
        try encode.writeSnapshotFor(alloc, writer, value, locale, presentation);
        return seq;
    }

    /// Decides replay eligibility and sends `acknowledge` then the retained
    /// events in one critical section with publication, so the ring cannot be
    /// evicted between the check and the read and no live event can reach the
    /// connection ahead of the acknowledgement. False means take a snapshot;
    /// nothing was sent.
    pub fn replay(self: *SessionHost, connection: Connection, since_seq: u64, acknowledge: anytype) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        switch (self.events.replayRaw(since_seq)) {
            .snapshot => return false,
            .events => |entries| {
                var iter = entries;
                try acknowledge.send();
                var scratch: std.heap.ArenaAllocator = .init(self.alloc);
                defer scratch.deinit();
                while (iter.next()) |entry| {
                    const line = try encode.eventJsonForWithScratch(self.alloc, &scratch, self.id(), entry, connection.currentLocale(), connection.presentation);
                    defer self.alloc.free(line);
                    try connection.send_fn(connection.ctx, line);
                }
            },
        }
        return true;
    }

    /// Caller holds mutex through preparation and commit or discard. Offsets
    /// reserve exact future sequences when an admission publishes earlier events.
    pub const PreparedPublication = struct {
        session: *SessionHost,
        logged: event_log.EventLog.PreparedAppend,
        deliveries: std.ArrayList(PreparedSend),

        const PreparedSend = @import("../shared/prepared_send.zig").PreparedSend;

        pub fn prepare(session: *SessionHost, payload: anytype, sequence_offset: u64) !PreparedPublication {
            var out = std.Io.Writer.Allocating.init(session.alloc);
            defer out.deinit();
            try std.json.Stringify.value(payload, .{}, &out.writer);
            const parsed = try std.json.parseFromSlice(std.json.Value, session.alloc, out.written(), .{});
            defer parsed.deinit();
            return prepareValue(session, parsed.value, sequence_offset);
        }

        pub fn prepareValue(session: *SessionHost, payload: std.json.Value, sequence_offset: u64) !PreparedPublication {
            var logged = try session.events.prepareAppendAt(payload, sequence_offset);
            errdefer logged.deinit();
            var deliveries: std.ArrayList(PreparedSend) = .empty;
            errdefer {
                for (deliveries.items) |*delivery| delivery.deinit();
                deliveries.deinit(session.alloc);
            }
            try deliveries.ensureTotalCapacity(session.alloc, session.connections.count());
            var iterator = session.connections.valueIterator();
            while (iterator.next()) |connection| {
                if (connection.acp) continue;
                const line = try encode.eventFor(session.alloc, session.id(), .{ .seq = logged.next_seq, .event = payload }, connection.currentLocale(), connection.presentation);
                defer session.alloc.free(line);
                deliveries.appendAssumeCapacity(try connection.prepare_fn(connection.ctx, line));
            }
            return .{ .session = session, .logged = logged, .deliveries = deliveries };
        }

        pub fn commit(self: *PreparedPublication) void {
            _ = self.session.events.commitPrepared(&self.logged);
            for (self.deliveries.items) |*delivery| delivery.commit();
        }

        pub fn deinit(self: *PreparedPublication) void {
            for (self.deliveries.items) |*delivery| delivery.deinit();
            self.deliveries.deinit(self.session.alloc);
            self.logged.deinit();
        }
    };

    pub fn publish(self: *SessionHost, payload: anytype) !void {
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        try std.json.Stringify.value(payload, .{}, &out.writer);
        try self.publishJson(out.written());
    }

    pub fn publishJson(self: *SessionHost, payload: []const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, payload, .{});
        defer parsed.deinit();
        const seq = try self.events.append(parsed.value);
        const entry: event_log.Entry = .{ .seq = seq, .event = parsed.value };
        var iterator = self.connections.valueIterator();
        while (iterator.next()) |connection| {
            if (connection.acp) continue;
            const line = try encode.eventFor(self.alloc, self.id(), entry, connection.currentLocale(), connection.presentation);
            defer self.alloc.free(line);
            connection.send_fn(connection.ctx, line) catch continue;
        }
    }

    fn invoke(self: *SessionHost, method: []const u8, params: anytype) !void {
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        try std.json.Stringify.value(params, .{}, &out.writer);
        return self.invokeRaw(method, out.written(), .{ .integer = 0 }, null);
    }

    fn invokeRaw(self: *SessionHost, method: []const u8, params: []const u8, request_id: ?jsonrpc.RequestId, client: ?AcpClient) !void {
        var message: jsonrpc.Message = .{ .id = request_id, .method = method, .params_raw = params };
        self.captured_error = null;
        if (client) |origin| {
            try acp_adapter.dispatchForClient(&self.runtime, &message, origin.connection_id, origin.capabilities);
        } else {
            try acp_adapter.dispatchMessage(&self.runtime, &message);
        }
        if (self.captured_error) |err| {
            if (std.mem.eql(u8, method, "session/load") or std.mem.eql(u8, method, "session/resume")) {
                if (self.runtime.last_session_restore_error) |restore_err| return restore_err;
            }
            return err;
        }
    }

    fn receiveAcp(raw: ?*anyopaque, bytes: []const u8) !void {
        const self: *SessionHost = @ptrCast(@alignCast(raw.?));
        const line = std.mem.trimEnd(u8, bytes, "\r\n");
        if (self.capture) {
            var message = try jsonrpc.parseMessage(self.alloc, line);
            defer jsonrpc.freeMessage(self.alloc, &message);
            if (self.capture_output) |output| {
                if (!self.capture_initialize or message.error_raw != null) try output.writeAll(bytes);
            }
            if (message.error_raw) |err_json| {
                const parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, err_json, .{});
                defer parsed.deinit();
                const message_value = parsed.value.object.get("message");
                const text = if (message_value != null and message_value.? == .string) message_value.?.string else "";
                self.captured_error = if (std.mem.eql(u8, text, "Session is busy")) error.SessionBusy else if (std.mem.eql(u8, text, "Session not found")) error.SessionNotFound else error.SessionRuntimeRejected;
            }
            return;
        }
        var parsed = try jsonrpc.parseMessage(self.alloc, line);
        defer jsonrpc.freeMessage(self.alloc, &parsed);
        if (parsed.isResponse()) {
            if (parsed.id) |request_id| {
                if (request_id == .integer and request_id.integer == -1) {
                    if (self.runtime.host_turn_id == null) self.running.store(false, .release);
                    try self.refreshTitle();
                    return;
                }
            }
        }
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var iterator = self.connections.valueIterator();
        while (iterator.next()) |connection| {
            if (parsed.isResponse()) {
                const target = self.response_connection;
                if (target == null or target.? != connection.id) continue;
            }
            if (connection.acp) connection.send_fn(connection.ctx, line) catch continue;
        }
    }

    fn promptFinished(raw: *anyopaque, root_id: ?u64) void {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        if (root_id) |finished| {
            if (finished != self.turn_id) return;
            // Hosted work still owns its end hooks and coordinator settlement.
            // Only publishRootSettlement may expose its terminal idle state.
        } else {
            self.running.store(false, .release);
            self.runtime.host_turn_id = null;
        }
        self.finalizeStreamingVisuals() catch |err| {
            telemetry.log(.warn, "host", .{ .session_id = self.id() }, "streaming visual finalization failed err={s}", .{@errorName(err)});
        };
        self.refreshTitle() catch |err| {
            telemetry.log(.warn, "host", .{ .session_id = self.id() }, "session title refresh failed err={s}", .{@errorName(err)});
        };
    }

    fn applyTranscriptEventLocked(self: *SessionHost, event: worker_runtime.WorkerEvent) !void {
        // Provider context changes never alter the visible conversation archive.
        // Compaction progress and terminal feedback use transient status/notices.
        if (event == .context_compaction) return;
        try self.transcript.apply(event);
    }

    fn applyBackgroundOutputLocked(self: *SessionHost, root_id: u64, event: worker_runtime.WorkerEvent) !void {
        const retained = if (self.background_presentations.models.get(root_id)) |existing| updated: {
            _ = try self.background_presentations.apply(root_id, event);
            break :updated existing;
        } else created: {
            var detail = (try self.backgrounds.snapshotDetail(self.alloc, root_id)) orelse return;
            defer detail.deinit(self.alloc);
            if (detail.turn.state == .cancelled) return;
            const active = self.state() orelse return error.SessionNotFound;
            break :created try self.background_presentations.retain(self.alloc, root_id, &detail, active.workspace_root, if (self.detail_binding) |*binding| binding.retainer() else null);
        };
        defer retained.model.clearEvents();
        for (retained.model.pendingEvents()) |payload| {
            if (payload != .object) continue;
            const kind = payload.object.get("type") orelse continue;
            if (kind != .string or (!std.mem.startsWith(u8, kind.string, "block_") and !std.mem.eql(u8, kind.string, "blocks_reset"))) continue;
            try self.publishBackgroundBlockLocked(root_id, payload);
        }
    }

    fn publishBackgroundBlockLocked(self: *SessionHost, root_id: u64, payload: std.json.Value) !void {
        var wire_buf: [32]u8 = undefined;
        const wire = try std.fmt.bufPrint(&wire_buf, "t{d}", .{root_id});
        var marker: std.json.ObjectMap = .empty;
        defer marker.deinit(self.alloc);
        try marker.put(self.alloc, "type", .{ .string = "background_updated" });
        try marker.put(self.alloc, "turn_id", .{ .string = wire });
        try marker.put(self.alloc, "background", .{ .bool = true });
        // Replay retains only a sequence marker, never another connection's
        // private background blocks. A reopened view takes its own snapshot.
        const seq = try self.events.append(.{ .object = marker });
        var full: std.json.ObjectMap = .empty;
        defer full.deinit(self.alloc);
        var fields = payload.object.iterator();
        while (fields.next()) |field| try full.put(self.alloc, field.key_ptr.*, field.value_ptr.*);
        try full.put(self.alloc, "turn_id", .{ .string = wire });
        try full.put(self.alloc, "background", .{ .bool = true });
        var connections = self.connections.valueIterator();
        while (connections.next()) |connection| {
            if (connection.acp) continue;
            const event: std.json.Value = .{ .object = if (self.background_presentations.subscribed(connection.id, root_id)) full else marker };
            const line = try encode.eventFor(self.alloc, self.id(), .{ .seq = seq, .event = event }, connection.currentLocale(), connection.presentation);
            defer self.alloc.free(line);
            connection.send_fn(connection.ctx, line) catch continue;
        }
    }

    pub fn emitRootOutput(self: *SessionHost, root_id: u64, event: worker_runtime.WorkerEvent) !void {
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            if (root_id != self.turn_id or self.backgrounds.coordinator.foregroundId() != root_id) {
                try self.applyBackgroundOutputLocked(root_id, event);
                const presentation_id = switch (event) {
                    .begin_prompt, .append_user_feedback => |value| value.presentation_id,
                    .begin_prompt_with_skill_bindings => |value| value.prompt.presentation_id,
                    else => null,
                };
                if (presentation_id) |identity| {
                    try self.transcript.removeQueuedUser(identity);
                    defer self.transcript.clearEvents();
                    try self.flushTranscriptEventsLocked();
                }
                return;
            }
            if (self.rootWasCancelled(root_id)) try self.transcript.cancelTurn(root_id);
            switch (event) {
                .begin_prompt, .begin_prompt_with_skill_bindings => self.transcript.setTurnId(root_id),
                .restore_failed_prompt => |prompt| {
                    const owned = try self.alloc.dupe(u8, prompt);
                    if (self.failed_prompt) |prior| self.alloc.free(prior);
                    self.failed_prompt = owned;
                },
                else => {},
            }
            crew_runtime.applyEvent(self, event);
            try self.applyTranscriptEventLocked(event);
            defer self.transcript.clearEvents();
            try self.flushTranscriptEventsLocked();
        }
        self.requestMaintenance();
    }

    fn receiveWorkerEvent(raw: *anyopaque, event: worker_runtime.WorkerEvent) !void {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            crew_runtime.applyEvent(self, event);
            try self.applyTranscriptEventLocked(event);
            defer self.transcript.clearEvents();
            try self.flushTranscriptEventsLocked();
        }
        self.requestMaintenance();
    }

    pub fn crewGet(self: *SessionHost, alloc: Allocator, locale: i18n.Locale, options: crew_snapshot.PageOptions) ![]u8 {
        return crew_runtime.get(self, alloc, locale, options);
    }

    pub fn publishCrew(self: *SessionHost, force: bool) !void {
        return crew_runtime.publish(self, force);
    }

    pub fn recordCrewCommittedFile(self: *SessionHost, root_id: u64, path: []const u8) void {
        crew_runtime.committedFile(self, root_id, path);
    }

    /// An explicit selection publishes once; later conversation activity does not.
    /// A just-created session is not a selection: like main, it is remembered
    /// only by its first durable work (`rememberFreshSession`).
    pub fn rememberSelection(self: *SessionHost) void {
        if (comptime @import("../hosts/target.zig").is_wasm) return;
        const active = self.state() orelse return;
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        const failure = if (self.remember_fresh_session) null else self.rememberSelectionLocked(active);
        active.session_write_mutex.unlock(io_mod.getIo());
        if (failure) |err| self.reportRememberFailure(err, active.session_id);
    }

    fn rememberSelectionLocked(self: *SessionHost, active: *State) ?anyerror {
        if (active.writable == null) return null;
        const store = active.store orelse return error.SessionStoreUnavailable;
        store.rememberSessionId(self.alloc, active.session_id) catch |err| return err;
        return null;
    }

    fn rememberFreshSession(raw: *anyopaque) void {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        const active = self.state() orelse return;
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        const failure = if (self.remember_fresh_session) blk: {
            self.remember_fresh_session = false;
            break :blk self.rememberSelectionLocked(active);
        } else null;
        active.session_write_mutex.unlock(io_mod.getIo());
        if (failure) |err| self.reportRememberFailure(err, active.session_id);
    }

    fn reportRememberFailure(self: *SessionHost, err: anyerror, session_id: []const u8) void {
        self.notice(localized_text.format(.app_sessions, "remember_failed", &.{ .{ .string = @errorName(err) }, .{ .string = session_id } }), "warning", "remembered_session_unavailable") catch |notice_err| {
            telemetry.log(.warn, "host", .{ .session_id = session_id }, "remember selection warning failed err={s}", .{@errorName(notice_err)});
        };
    }

    /// Settles the native exit boundary without closing the daemon-owned writer.
    /// Caller owns the returned id. Handoff never republishes the selection.
    pub fn resumeHandoff(self: *SessionHost, alloc: Allocator) !?[]u8 {
        if (comptime @import("../hosts/target.zig").is_wasm) return null;
        self.dispatch_mutex.lockUncancelable(io_mod.getIo());
        defer self.dispatch_mutex.unlock(io_mod.getIo());
        var binding = self.environment.bind();
        defer binding.deinit();
        const active = self.state() orelse return null;
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        const writable = if (active.writable) |*value| value else return null;
        try writable.requireWritable();
        if (active.session_rt.usage.isDirty()) {
            var usage = try active.session_rt.usage.snapshot(self.alloc);
            defer usage.deinit(self.alloc);
            _ = try writable.appendEvent(self.alloc, .{ .usage_checkpointed = .{ .usage = usage } }, io_mod.milliTimestamp());
            active.session_rt.usage.markClean(usage);
        }
        if (session_store.isPristineStartedSession(writable)) return null;
        return alloc.dupe(u8, writable.active_id) catch |err| {
            telemetry.log(.warn, "host", .{ .session_id = writable.active_id }, "resume handoff unavailable err={s}", .{@errorName(err)});
            return null;
        };
    }

    /// Caller serializes root/queue admission with dispatch_mutex. This is not
    /// a client write API: rejected submissions must never reach this seam.
    pub fn recordAcceptedPrompt(self: *SessionHost, text: []const u8, has_images: bool) void {
        const active = self.state() orelse return;
        var binding = self.environment.bind();
        defer binding.deinit();
        const service: history_mod.Service = .{
            .alloc = self.alloc,
            .home_dir = self.runtime.cfg.home_override orelse self.environment.map().get("HOME") orelse self.environment.map().get("USERPROFILE"),
            .workspace_root = active.workspace_root,
            .environment = self.environment.map(),
            .browser_terminal = self.runtime.cfg.browser_terminal,
        };
        const outcome = service.recordAccepted(&self.prompt_history, io_mod.milliTimestamp(), text, has_images) catch |err| {
            telemetry.log(.err, "prompt_history", .{}, "accepted history unavailable err={s}", .{@errorName(err)});
            return;
        };
        if (outcome != .warning) return;
        const err = self.prompt_history.lastAppendError() orelse return;
        self.notice(localized_text.format(.app_input, "history_failed", &.{.{ .string = @errorName(err) }}), "warning", "prompt_history_failed") catch |notice_err| {
            telemetry.log(.err, "prompt_history", .{}, "warning output failed err={s}", .{@errorName(notice_err)});
        };
    }

    pub fn notice(self: *SessionHost, text: localized_text.LocalizedText, level: []const u8, code: ?[]const u8) !void {
        try self.noticeWithVisibility(text, level, code, .compact_and_full);
    }

    pub fn noticeWithVisibility(self: *SessionHost, text: localized_text.LocalizedText, level: []const u8, code: ?[]const u8, visibility: types.NoticeVisibility) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.transcript.addHostNotice(text, level, code, visibility);
        defer self.transcript.clearEvents();
        try self.flushTranscriptEventsLocked();
    }

    /// App feedback is shown by the client outside the session event stream.
    pub fn appNotice(self: *SessionHost, text: localized_text.LocalizedText, level: []const u8, code: []const u8, visibility: types.NoticeVisibility) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var params: std.json.ObjectMap = .empty;
        try params.put(a, "session_id", .{ .string = self.id() });
        try params.put(a, "type", .{ .string = "notice" });
        try params.put(a, "text", try localized_text.semanticValue(a, text));
        try params.put(a, "level", .{ .string = level });
        try params.put(a, "code", .{ .string = code });
        try params.put(a, "visibility", .{ .string = @tagName(visibility) });
        var clients = self.connections.valueIterator();
        while (clients.next()) |connection| {
            if (connection.acp) continue;
            self.sendAppNotification(a, connection.*, "_reirin/interaction/notice", .{ .object = params }) catch continue;
        }
    }

    fn flushTranscriptEventsLocked(self: *SessionHost) !void {
        var status_changed = false;
        for (self.transcript.pendingEvents()) |payload| {
            if (payload == .object) if (payload.object.get("type")) |event_type| {
                if (event_type == .string) {
                    if (std.mem.eql(u8, event_type.string, "status")) {
                        status_changed = true;
                        continue;
                    }
                    if (std.mem.eql(u8, event_type.string, "usage") or std.mem.eql(u8, event_type.string, "progress") or std.mem.eql(u8, event_type.string, "blocks_reset")) status_changed = true;
                    if (std.mem.eql(u8, event_type.string, "turn_finished")) continue;
                    if (std.mem.eql(u8, event_type.string, "turn_started")) {
                        if (self.started_root_id == self.turn_id) continue;
                        try self.publishEventLocked(payload);
                        self.started_root_id = self.turn_id;
                        continue;
                    }
                }
            };
            try self.publishEventLocked(payload);
        }
        if (status_changed) try self.publishStatusLocked();
    }

    fn publishEventLocked(self: *SessionHost, payload: std.json.Value) !void {
        const seq = try self.events.append(payload);
        const entry: event_log.Entry = .{ .seq = seq, .event = payload };
        var iterator = self.connections.valueIterator();
        while (iterator.next()) |connection| {
            if (connection.acp) continue;
            const line = try encode.eventFor(self.alloc, self.id(), entry, connection.currentLocale(), connection.presentation);
            defer self.alloc.free(line);
            connection.send_fn(connection.ctx, line) catch continue;
        }
    }

    /// Only maintenance/cooperative entry points call this, before dispatch
    /// gates and with no coordinator, broker, or model lock inherited.
    fn publishInteractionWaitTransitions(self: *SessionHost) !void {
        if (self.query_cancel.load(.acquire)) return;
        if (!self.wait_background_pending.load(.acquire) and !self.wait_status_pending.load(.acquire)) return;
        std.debug.assert(self.mutex.heldByCurrentThread() != true);
        if (self.wait_background_pending.swap(false, .acq_rel)) {
            errdefer self.wait_background_pending.store(true, .release);
            const revision = self.backgrounds.revision();
            try self.publishBackground();
            self.background_revision.store(revision, .release);
        }
        if (self.wait_status_pending.swap(false, .acq_rel)) {
            errdefer self.wait_status_pending.store(true, .release);
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            if (self.state() == null) return;
            const foreground = self.backgrounds.foreground();
            const root_waiting = if (foreground) |root| root.pending_interactions.load(.acquire) != 0 else false;
            try self.publishStatusLocked();
            self.status_root_waiting = root_waiting;
        }
    }

    pub fn publishStatus(self: *SessionHost) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state() == null) return;
        try self.publishStatusLocked();
    }

    /// Safe during a cooperative provider pulse: publishes state only and
    /// never admits or executes another queued task.
    pub fn pollStatus(self: *SessionHost) !void {
        try self.sampleServices();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state() == null) return;
        const now_ms = io_mod.milliTimestamp();
        const foreground = self.backgrounds.foreground();
        const source = if (foreground) |root| &root.owner.worker else &self.runtime.worker;
        const snapshot_value = source.compactionActivitySnapshot();
        const root_id = if (snapshot_value.operation != null) if (foreground) |root| root.owner.id else 0 else 0;
        const visible = if (snapshot_value.operation) |operation| operation.visible(now_ms) else false;
        const manual = self.command_services.compacting.load(.acquire);
        const elapsed_seconds: ?u64 = if (manual) @as(u64, @intCast(@max(0, now_ms -| self.command_services.compact_started_ms.load(.monotonic)))) / 1000 else null;
        const root_waiting = if (foreground) |root| root.pending_interactions.load(.acquire) != 0 else false;
        var workspace_changed = false;
        if (comptime !@import("../hosts/target.zig").is_wasm) {
            const identity = self.refreshWorkspaceIdentity(self.state().?.workspace_root);
            const fingerprint = workspaceIdentityFingerprint(identity);
            workspace_changed = if (self.statusline_published_workspace) |published| published != fingerprint else true;
        }
        const root_cancelling = self.foregroundCancelling(foreground);
        const services_changed = self.status_services_fingerprint != servicesFingerprint(self.status_services);
        if (!services_changed and !workspace_changed and self.status_cancelling == root_cancelling and self.status_root_waiting == root_waiting and self.status_compaction_root_id == root_id and self.status_compaction_revision == snapshot_value.revision and self.status_compaction_visible == visible and self.status_manual_compacting == manual and self.status_manual_elapsed_seconds == elapsed_seconds) return;
        try self.publishStatusLocked();
        self.status_compaction_root_id = root_id;
        self.status_compaction_revision = snapshot_value.revision;
        self.status_compaction_visible = visible;
        self.status_manual_compacting = manual;
        self.status_manual_elapsed_seconds = elapsed_seconds;
        self.status_root_waiting = root_waiting;
    }

    fn publishStatusLocked(self: *SessionHost) !void {
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        const status = try self.statusSnapshot();
        try std.json.Stringify.value(.{ .type = "status", .status = status }, .{}, &out.writer);
        var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, out.written(), .{});
        defer parsed.deinit();
        try self.publishEventLocked(parsed.value);
        self.statusline_published_workspace = workspaceIdentityFingerprint(self.statusline_workspace.snapshot());
        self.status_cancelling = status.phase == .cancelling;
        self.status_services_fingerprint = servicesFingerprint(self.status_services);
    }

    /// Service runtimes lock their own state and may publish notices while
    /// holding it, so they are sampled before `mutex`, never under it.
    fn sampleServices(self: *SessionHost) !void {
        if (self.state() == null) return;
        var arena: std.heap.ArenaAllocator = .init(self.alloc);
        const now_ms = io_mod.awakeMillis();
        const sample = command_services.servicesProgress(self, arena.allocator(), now_ms) catch |err| {
            arena.deinit();
            // A command holds the wizard lock; keep the previous sample.
            if (err == error.ServicesBusy) return;
            return err;
        };
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.status_services_arena) |previous| previous.deinit();
        self.status_services_arena = arena;
        self.status_services = sample;
        self.status_services_sampled_ms = now_ms;
    }

    /// Changes in kind, stage, counters, or outcome republish status; the
    /// elapsed clock alone does not, because clients advance it locally.
    fn servicesFingerprint(services: []const transcript_mod.ServiceProgress) u64 {
        var hash = std.hash.Wyhash.init(0);
        for (services) |service| {
            hash.update(@tagName(service.kind));
            hash.update("\x00");
            hash.update(service.stage orelse "");
            hash.update("\x00");
            hash.update(std.mem.asBytes(&[_]u64{ service.scanned_files orelse 0, service.page orelse 0, service.total_pages orelse 0 }));
            hash.update(if (service.waiting orelse false) "w" else "-");
            if (service.outcome) |outcome| {
                hash.update("o");
                hash.update(outcome);
            }
            hash.update("\x01");
        }
        return hash.final();
    }

    fn workspaceIdentityFingerprint(identity: statusline_identity.Snapshot) u64 {
        var hash = std.hash.Wyhash.init(0);
        hash.update(identity.workspace_label);
        hash.update("\x00");
        if (identity.git_branch) |branch| hash.update(branch);
        return hash.final();
    }

    fn refreshWorkspaceIdentity(self: *SessionHost, workspace_root: []const u8) statusline_identity.Snapshot {
        self.statusline_workspace.enabled = true;
        return self.statusline_workspace.refresh(self.alloc, workspace_root) catch |err| {
            telemetry.log(.warn, "host", .{}, "workspace_identity_refresh_failed err={s}", .{@errorName(err)});
            return self.statusline_workspace.snapshot();
        };
    }

    fn foregroundCancelling(self: *SessionHost, foreground: ?*background_mod.Root) bool {
        if (foreground) |root| return root.state.cancel_flag.load(.acquire);
        return self.running.load(.acquire) and self.rootWasCancelled(self.turn_id);
    }

    fn statusSnapshot(self: *SessionHost) !transcript_mod.Status {
        const active = self.state() orelse return error.SessionNotFound;
        const now_ms = io_mod.milliTimestamp();
        var segments: transcript_mod.StatusSegments = .{};
        const foreground = self.backgrounds.foreground();
        const source = if (foreground) |root| &root.owner.worker else &self.runtime.worker;
        segments.context_used = if (foreground != null or self.runtime.worker.isProcessing())
            source.contextInputTokens()
        else
            self.last_foreground_context_tokens orelse source.contextInputTokens();
        if (segments.context_used) |used| self.last_foreground_context_tokens = used;
        const bundle = self.runtime.cfg.provider_set.select(active.provider);
        const model_window = self.runtime.capability_resolver.available(active.model, bundle.fallbackModelCapabilities(active.model)).context_window;
        segments.context_size = if (model_window) |window| @as(u64, window) else null;
        if (comptime @import("../hosts/target.zig").is_wasm) {
            segments.workspace = active.workspace_root;
        } else {
            const identity = self.refreshWorkspaceIdentity(active.workspace_root);
            segments.workspace = if (identity.git_branch) |branch|
                try std.fmt.bufPrint(&self.statusline_workspace_buf, "{s} ({s})", .{ identity.workspace_label, branch })
            else
                identity.workspace_label;
        }
        const manual_started_ms: ?i64 = if (self.command_services.compacting.load(.acquire)) self.command_services.compact_started_ms.load(.monotonic) else null;
        var status = self.transcript.status;
        const root_running = foreground != null or self.running.load(.acquire);
        if (root_running and status.phase == .idle) {
            status.phase = .thinking;
            status.label = localized_text.text(.output, "activity_thinking");
        } else if (!root_running and self.interactions.turnPendingCount() == 0) {
            status = .{ .route_recovery = status.route_recovery, .api_status = status.api_status };
        }
        if (self.status_services.len != 0) {
            // Advance the sampled clocks to this projection, in the services' own domain.
            const awake_ms = io_mod.awakeMillis();
            const advanced: u64 = @intCast(@max(0, awake_ms -| self.status_services_sampled_ms));
            for (self.status_services) |*service| service.elapsed_ms +|= advanced;
            self.status_services_sampled_ms = @max(self.status_services_sampled_ms, awake_ms);
            status.services = self.status_services;
        }
        if (foreground) |root| {
            self.backgrounds.coordinator.mutex.lockUncancelable(io_mod.getIo());
            const waiting_since_ms = root.interaction_wait_started_ms;
            const clock_ms = if (waiting_since_ms != 0) waiting_since_ms else now_ms;
            status.elapsed_ms = @intCast(@max(0, clock_ms -| root.started_at_ms -| root.interaction_wait_elapsed_ms));
            status.elapsed_running = waiting_since_ms == 0;
            self.backgrounds.coordinator.mutex.unlock(io_mod.getIo());
        }
        var projected = status.withSegments(segments).withCompaction(source.compactionActivitySnapshot(), manual_started_ms, now_ms);
        if (self.foregroundCancelling(foreground)) {
            projected.phase = .cancelling;
            projected.label = localized_text.text(.ui_transcript, "cancelling");
        }
        return projected;
    }

    fn receiveInteraction(raw: *anyopaque, event: interactions_mod.Event) void {
        const self: *SessionHost = @ptrCast(@alignCast(raw));
        defer self.requestMaintenance();
        switch (event) {
            .app_changed => self.publishAppInteractionsLocked(null) catch return,
            .opened => |opened| {
                if (opened.turn_id) |turn_key| {
                    const owning_turn_id: ?u64 = parseTurnId(turn_key) catch null;
                    if (owning_turn_id) |turn_id| {
                        self.mutex.lockUncancelable(io_mod.getIo());
                        defer self.mutex.unlock(io_mod.getIo());
                        self.transcript.finishDecisionBoundary(turn_id) catch return;
                        defer self.transcript.clearEvents();
                        self.flushTranscriptEventsLocked() catch return;
                    }
                }
                var out = std.Io.Writer.Allocating.init(self.alloc);
                defer out.deinit();
                out.writer.writeAll("{\"type\":\"interaction_opened\",\"interaction\":") catch return;
                out.writer.writeAll(opened.json) catch return;
                out.writer.writeByte('}') catch return;
                self.publishJson(out.written()) catch return;
            },
            .question_resolution => |resolution| {
                self.mutex.lockUncancelable(io_mod.getIo());
                defer self.mutex.unlock(io_mod.getIo());
                self.transcript.addQuestionResolution(resolution) catch return;
                defer self.transcript.clearEvents();
                self.flushTranscriptEventsLocked() catch return;
            },
            .resolved => |resolved| {
                if (resolved.resolution == .cancelled and resolved.origin.kind != .child and (resolved.kind == .permission or resolved.kind == .question)) if (resolved.turn_id) |turn_key| {
                    if (parseTurnId(turn_key)) |turn_id| {
                        _ = self.backgrounds.cancelForegroundInteraction(turn_id);
                    } else |_| {}
                };
                self.publish(.{ .type = "interaction_resolved", .interaction_id = resolved.interaction_id, .resolution = @tagName(resolved.resolution), .by_connection_id = resolved.by_connection_id }) catch return;
            },
            .attention, .attention_cleared => {
                if (event == .attention) self.queueAttention(event.attention.kind, event.attention.turn_id);
                if (self.daemon_event_fn) |callback| {
                    const ctx = self.daemon_event_ctx orelse return;
                    var out = std.Io.Writer.Allocating.init(self.alloc);
                    defer out.deinit();
                    switch (event) {
                        .attention => |attention| std.json.Stringify.value(.{ .type = "attention", .session_id = self.id(), .interaction_id = attention.interaction_id, .kind = attention.kind, .title = attention.title }, .{}, &out.writer) catch return,
                        .attention_cleared => |cleared| std.json.Stringify.value(.{ .type = "attention_cleared", .session_id = self.id(), .interaction_id = cleared.interaction_id }, .{}, &out.writer) catch return,
                        else => unreachable,
                    }
                    callback(ctx, out.written());
                }
            },
        }
    }

    /// Replay has no app events; refresh its unsequenced app projection.
    pub fn refreshAppInteractions(self: *SessionHost, connection_id: u64) !void {
        self.interactions.mutex.lockUncancelable(io_mod.getIo());
        defer self.interactions.mutex.unlock(io_mod.getIo());
        try self.publishAppInteractionsLocked(connection_id);
    }

    /// Called with the broker locked so changes are sent in broker order.
    fn publishAppInteractionsLocked(self: *SessionHost, only_connection: ?u64) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var display: ?std.json.Value = null;
        var terminal: ?std.json.Value = null;
        var clients = self.connections.valueIterator();
        while (clients.next()) |connection| {
            if (connection.acp or (only_connection != null and only_connection.? != connection.id)) continue;
            const is_terminal = connection.presentation == .terminal;
            const projection = if (is_terminal) &terminal else &display;
            if (projection.* == null) {
                projection.* = try self.interactions.pendingValuesLocked(a, .{ .app_only = true, .terminal = is_terminal });
            }
            var params: std.json.ObjectMap = .empty;
            try params.put(a, "session_id", .{ .string = self.id() });
            try params.put(a, "interactions", projection.*.?);
            self.sendAppNotification(a, connection.*, "_reirin/interaction/changed", .{ .object = params }) catch continue;
        }
    }

    fn sendAppNotification(self: *SessionHost, arena: Allocator, connection: Connection, method: []const u8, params: std.json.Value) !void {
        var packet: std.json.ObjectMap = .empty;
        try packet.put(arena, "jsonrpc", .{ .string = "2.0" });
        try packet.put(arena, "method", .{ .string = method });
        try packet.put(arena, "params", params);
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        try encode.writeSnapshotFor(self.alloc, &out.writer, .{ .object = packet }, connection.currentLocale(), connection.presentation);
        try connection.send_fn(connection.ctx, out.written());
    }
};
