//! Session-owned root execution. The existing coordinator is the sole owner of
//! admission and completion; Store redirects one writer's sink, never opens a
//! second writable session. Shutdown joins roots before their callback contexts,
//! credentials, environment, or telemetry identity may be released.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const session_mod = @import("../session/session.zig");
const session_store = @import("../session/session_store.zig");
const session_codec = @import("../session/session_codec.zig");
const session_usage = @import("../session/session_usage.zig");
const background_store = @import("../session/background_turn_store.zig");
const coordinator_mod = @import("../agent/root_turn_coordinator.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const subagent_host = @import("../subagent/tool_host.zig");
const session_host = @import("session_host.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const compaction_activity = @import("../output/compaction_activity.zig");
const work_failure = @import("../agent/work_failure.zig");
const workspace_capture_mod = @import("engine/workspace_capture.zig");
const context_contract = @import("../workspace/context_contract.zig");
const Allocator = std.mem.Allocator;

pub const StopReason = enum(u8) { cancel, eof, connection_lost };

pub const Binding = struct {
    session_id: []const u8,
    session: *session_mod.SessionRuntime,
    writable: ?*session_store.LoadedWritableSession,
    /// Canonical owning session; borrowed for native image storage and WASM
    /// persistence, never copied into independent root execution state.
    canonical_session: ?*session_host.State = null,
    write_mutex: *std.Io.Mutex,
    authority_mutex: ?*std.Io.Mutex = null,
    subagent_host: ?*subagent_host.Runtime = null,
    environment: ?*const std.process.Environ.Map = null,
    wake_observer: ?worker_runtime.WakeObserver = null,
    completion_context: ?*anyopaque = null,
    completion_fn: ?*const fn (*anyopaque, u64, bool, coordinator_mod.State) void = null,
    durable_work_context: ?*anyopaque = null,
    durable_work_fn: ?*const fn (*anyopaque) void = null,
    foreground_released_context: ?*anyopaque = null,
    foreground_released_fn: ?*const fn (*anyopaque, u64) void = null,
    output_context: ?*anyopaque = null,
    output_fn: ?*const fn (*anyopaque, u64, worker_runtime.WorkerEvent) anyerror!void = null,
    cooperative: bool = @import("builtin").single_threaded,
};

pub const Request = struct {
    request: []const u8,
    base_state: *session_host.State,
    continue_recovery: bool = false,
    images: []const types.ImageAttachment = &.{},
    runtime_context: ?[]const u8 = null,
    host_continuation: bool = false,
    skill_bindings: []session_codec.RecoverySkillBinding = &.{},
    skills: []const []const u8 = &.{},
    skill_ambiguities: []const []const u8 = &.{},
    presentation_id: ?[]const u8 = null,
    file_snapshots: bool = false,
};

pub const RichSteering = struct {
    input: @import("engine/prompt.zig").ParsedPromptInput,
    draft: @import("drafts.zig").Snapshot,
    presentation_id: []u8,
    admission_sequence: u64,
    follow_up: bool = false,
    /// Project context as of admission; later rule edits never reach it.
    context: ?context_contract.GatheredContextSnapshot = null,

    pub fn deinit(self: *RichSteering, alloc: Allocator) void {
        self.input.deinit(alloc);
        alloc.free(self.presentation_id);
        self.draft.deinit();
        if (self.context) |*context| context.deinit(alloc);
        self.* = undefined;
    }
};

/// Holds the root's admission fence until the draft's durable consume either
/// commits or aborts. commit transfers the snapshot without allocating.
pub const PreparedRichSteering = struct {
    root: *Root,
    input: ?@import("engine/prompt.zig").ParsedPromptInput,
    presentation_id: ?[]u8,
    follow_up: bool,
    context: ?context_contract.GatheredContextSnapshot = null,

    pub fn commit(self: *PreparedRichSteering, draft: *@import("drafts.zig").Snapshot) void {
        self.root.rich_steering.appendAssumeCapacity(.{ .input = self.input.?, .draft = draft.*, .presentation_id = self.presentation_id.?, .admission_sequence = self.root.next_steering_sequence, .follow_up = self.follow_up, .context = self.context });
        self.root.next_steering_sequence += 1;
        self.input = null;
        self.presentation_id = null;
        self.context = null;
        draft.* = undefined;
    }

    pub fn deinit(self: *PreparedRichSteering) void {
        const alloc = self.root.runtime.alloc;
        if (self.input) |*value| value.deinit(alloc);
        if (self.presentation_id) |value| alloc.free(value);
        if (self.context) |*value| value.deinit(alloc);
        self.root.steering_boundary_mutex.unlock(io_mod.getIo());
        self.root.runtime.coordinator.mutex.unlock(io_mod.getIo());
        self.* = undefined;
    }
};

pub const RestorableDraft = struct {
    original: @import("drafts.zig").Snapshot,
    presentation_id: []const u8,
};

/// Result buffers stay borrowed until destroy_fn, which runs after join.
pub const Result = struct {
    outcome: coordinator_mod.State = .completed,
    reply: []const u8 = "",
    changed_files: []const []const u8 = &.{},
};
pub const RunFn = *const fn (*anyopaque, *Root) anyerror!Result;
pub const DestroyFn = *const fn (*anyopaque) void;

pub const Liveness = struct {
    foreground: usize = 0,
    background: usize = 0,
    queued: usize = 0,

    pub fn active(self: Liveness) bool {
        return self.foreground != 0 or self.background != 0 or self.queued != 0;
    }
};

pub const Row = struct {
    turn_id: u64,
    title: []const u8,
    state: []const u8,
    started_at_ms: ?i64,
    pending_interactions: usize = 0,
    cancel_requested: bool = false,
    reported: bool = false,
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    rows: []const Row,

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Root = struct {
    runtime: *Runtime,
    owner: *coordinator_mod.Owner,
    state: session_host.State,
    telemetry_context: telemetry.Context,
    base: background_store.AdmissionBoundary,
    inherited: background_store.HistoryRange,
    sink_mutex: std.Io.Mutex = .init,
    stop_reason: std.atomic.Value(u8) = .init(0),
    stream: ?*background_store.Stream = null,
    checkpoint: ?session_codec.RecoveryCheckpoint = null,
    correction: ?types.PromptCorrection = null,
    /// Immutable accepted selection, independent of mutable recovery checkpoints.
    skill_selection: @import("skill_selection.zig").Selection = .{},
    skill_selection_arena: ?std.heap.ArenaAllocator = null,
    continuation: bool = false,
    prompt_terminal: bool = false,
    steering_boundary_mutex: std.Io.Mutex = .init,
    next_steering_sequence: u64 = 1,
    /// `next_steering_sequence` when the current prompt started; the root's
    /// first prompt starts before any admission.
    prompt_start_sequence: u64 = 1,
    rich_steering: std.ArrayList(RichSteering) = .empty,
    follow_up: @import("engine/libreirin_steering.zig").Runtime = .{},
    handoff_follow_up: bool = false,
    reminders: []types.PersistedSteering = &.{},
    committed_files: @import("../tooling/committed_files.zig").Ledger = .{},
    pending_interactions: std.atomic.Value(usize) = .init(0),
    /// Root clock excludes overlapping broker waits; guarded by coordinator.mutex.
    interaction_wait_started_ms: i64 = 0,
    interaction_wait_elapsed_ms: i64 = 0,
    context: ?*anyopaque = null,
    run_fn: ?RunFn = null,
    destroy_fn: ?DestroyFn = null,
    response_writer: ?*@import("../shared/jsonrpc.zig").Writer = null,
    start_event: std.Io.Event = .unset,
    admitted: bool = false,
    execution_started: bool = false,
    admission_durable_work: bool = false,
    resumed: bool = false,
    failure: ?anyerror = null,
    failure_provenance: ?compaction_activity.ErrorProvenance = null,
    output_failure: ?anyerror = null,
    output_mutex: std.Io.Mutex = .init,
    previous: ?*Root = null,
    mirror_protocol: ?@import("../config/configured_provider.zig").Protocol = null,
    /// Value-only admission snapshot: no catalog slices or mutable resolver.
    model_capabilities: @import("../config/model_capabilities.zig").Capabilities = .{},
    model_catalog_unavailable: bool = false,
    workspace_capture: workspace_capture_mod.Turn = .{},
    file_snapshots: bool = false,
    started_at_ms: i64 = 0,

    fn current(self: *Root) bool {
        return self.owner.context == @as(*anyopaque, @ptrCast(self));
    }

    pub fn requireWritable(self: *Root) !void {
        self.sink_mutex.lockUncancelable(io_mod.getIo());
        defer self.sink_mutex.unlock(io_mod.getIo());
        if (self.stream != null) return;
        const binding = self.runtime.binding.?;
        binding.write_mutex.lockUncancelable(io_mod.getIo());
        defer binding.write_mutex.unlock(io_mod.getIo());
        if (binding.writable) |writable| try writable.requireWritable();
    }

    pub fn stopReason(self: *const Root) ?StopReason {
        const value = self.stop_reason.load(.acquire);
        return if (value == 0) null else @enumFromInt(value - 1);
    }

    /// The first stop owns persistence policy. Selecting it uses the same
    /// coordinator -> sink order as commits, before waking cancellation waits.
    pub fn recordStopReason(self: *Root, reason: StopReason) void {
        self.runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.runtime.coordinator.mutex.unlock(io_mod.getIo());
        self.recordStopReasonLocked(reason);
    }

    fn recordStopReasonLocked(self: *Root, reason: StopReason) void {
        self.sink_mutex.lockUncancelable(io_mod.getIo());
        defer self.sink_mutex.unlock(io_mod.getIo());
        _ = self.stop_reason.cmpxchgStrong(0, @intFromEnum(reason) + 1, .acq_rel, .acquire);
    }

    pub fn setRecoveryCheckpoint(self: *Root, checkpoint: session_codec.RecoveryCheckpoint) !void {
        if (checkpoint.turn_id != self.owner.id) return error.InvalidBackgroundRecovery;
        try self.requireFinalizationHealthy();
        errdefer |err| self.stopAfterPersistenceFailure(err);
        const runtime = self.runtime;
        var durable_work = false;
        // Publication may emit notices, so it runs after releasing root locks.
        defer if (durable_work) if (runtime.binding.?.durable_work_fn) |callback| callback(runtime.binding.?.durable_work_context.?);
        // Matches admission's coordinator -> sink -> canonical lock order.
        runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer runtime.coordinator.mutex.unlock(io_mod.getIo());
        self.sink_mutex.lockUncancelable(io_mod.getIo());
        defer self.sink_mutex.unlock(io_mod.getIo());
        if (self.stopReason() == .connection_lost) return;
        var admitted = checkpoint;
        admitted.user.root_turn_id = self.owner.id;
        admitted.user.skills = self.skill_selection.names;
        admitted.skill_bindings = self.skill_selection.bindings;
        admitted.skill_ambiguities = self.skill_selection.ambiguities;
        admitted.skill_selection_captured = true;
        var copy = try admitted.dupe(runtime.alloc);
        errdefer copy.deinit(runtime.alloc);
        const binding = runtime.binding.?;
        binding.write_mutex.lockUncancelable(io_mod.getIo());
        defer binding.write_mutex.unlock(io_mod.getIo());
        if (containsReminders(checkpoint, self.reminders)) {
            try runtime.store.?.attachPending(self.owner.id, copy);
            types.freePersistedSteering(runtime.alloc, self.reminders);
            self.reminders = &.{};
        }
        if (self.stream) |stream| {
            try stream.setRecoveryCheckpoint(copy);
        } else if (binding.writable) |writable| {
            _ = try writable.appendEvent(runtime.alloc, .{ .recovery_checkpoint_set = .{ .checkpoint = copy } }, io_mod.milliTimestamp());
        }
        durable_work = self.stream != null or binding.writable != null;
        if (self.checkpoint) |*prior| prior.deinit(runtime.alloc);
        self.checkpoint = copy;
    }

    pub fn clearRecoveryCheckpoint(self: *Root) !void {
        self.sink_mutex.lockUncancelable(io_mod.getIo());
        defer self.sink_mutex.unlock(io_mod.getIo());
        try self.clearCheckpointLocked();
    }

    fn clearCheckpointLocked(self: *Root) !void {
        if (self.stopReason() == .connection_lost) return;
        const binding = self.runtime.binding.?;
        if (self.stream) |stream| {
            try stream.clearRecoveryCheckpoint();
        } else {
            binding.write_mutex.lockUncancelable(io_mod.getIo());
            defer binding.write_mutex.unlock(io_mod.getIo());
            if (binding.writable) |writable| {
                if (writable.state.recovery_checkpoint != null)
                    _ = try writable.appendEvent(self.runtime.alloc, .{ .recovery_checkpoint_cleared = .{} }, io_mod.milliTimestamp());
            }
        }
        if (self.checkpoint) |*checkpoint| checkpoint.deinit(self.runtime.alloc);
        self.checkpoint = null;
    }

    /// Commits to the selected sink before either runtime sees the new turn.
    /// The execution runtime and canonical projection never share owned history.
    pub fn appendHistoryTurn(self: *Root, turn: types.HistoryTurn) !void {
        try self.requireFinalizationHealthy();
        errdefer |err| self.stopAfterPersistenceFailure(err);
        const runtime = self.runtime;
        const alloc = runtime.alloc;
        var durable_work = false;
        defer if (durable_work) if (runtime.binding.?.durable_work_fn) |callback| callback(runtime.binding.?.durable_work_context.?);
        runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer runtime.coordinator.mutex.unlock(io_mod.getIo());
        self.sink_mutex.lockUncancelable(io_mod.getIo());
        defer self.sink_mutex.unlock(io_mod.getIo());
        // Transport loss is not a user terminal. The last durable checkpoint
        // remains the sole recovery authority until a later load continues it.
        if (self.stopReason() == .connection_lost) return;
        var prepared = try self.state.session_rt.prepareHistoryEntry(alloc, turn);
        switch (prepared) {
            .assistant => |*value| value.user.root_turn_id = self.owner.id,
            .interrupted => |*value| value.user.root_turn_id = self.owner.id,
            .compacted_summary => {},
        }
        var owns_prepared = true;
        errdefer if (owns_prepared) types.freeHistoryTurn(alloc, prepared);
        const binding = runtime.binding.?;
        binding.write_mutex.lockUncancelable(io_mod.getIo());
        defer binding.write_mutex.unlock(io_mod.getIo());
        if (binding.writable) |writable| try writable.prepareHistoryTurnForCommit(alloc, &prepared);
        if (self.stream) |stream| {
            try stream.appendHistoryTurn(prepared, io_mod.milliTimestamp());
            workspace_capture_mod.committed(alloc, &self.workspace_capture, null, stream);
        } else {
            const canonical = try binding.session.prepareHistoryEntry(alloc, prepared);
            errdefer types.freeHistoryTurn(alloc, canonical);
            if (binding.writable) |writable| {
                const aggregate = binding.session.usage.tokenTotals();
                _ = try writable.appendEvent(alloc, .{ .history_turn_committed = .{
                    .conversation_language = self.state.session_rt.languageSnapshot(),
                    .total_input_tokens = aggregate.input_tokens,
                    .total_output_tokens = aggregate.output_tokens,
                    .turn = prepared,
                } }, io_mod.milliTimestamp());
            }
            workspace_capture_mod.committed(alloc, &self.workspace_capture, binding.writable, null);
            binding.session.commitPreparedHistoryEntry(alloc, canonical);
        }
        durable_work = self.stream != null or binding.writable != null;
        self.state.session_rt.commitPreparedHistoryEntry(alloc, prepared);
        owns_prepared = false;
        self.owner.history_committed = true;
        if (self.checkpoint) |*checkpoint| checkpoint.deinit(alloc);
        self.checkpoint = null;
        // confirmDelivery takes only the store's leaf metadata locks. `turn`
        // may borrow the checkpoint released above; the committed copy cannot.
        try runtime.store.?.confirmDelivery(self.owner.id, prepared);
        if (comptime @import("../hosts/target.zig").is_wasm) {
            if (self.stream == null) if (binding.canonical_session) |canonical_session| try @import("engine/sessions.zig").commitWasmSessionLocked(alloc, canonical_session, null);
        }
    }

    pub fn commitCompaction(self: *Root, summary: types.CompactedSummaryHistoryTurn, active_prefix: ?types.AssistantHistoryTurn, retained_from: ?types.ContextHistoryCut) !void {
        var attributed_prefix = active_prefix;
        if (attributed_prefix) |*prefix| prefix.user.root_turn_id = self.owner.id;
        try self.requireFinalizationHealthy();
        errdefer |err| self.stopAfterPersistenceFailure(err);
        const runtime = self.runtime;
        const alloc = runtime.alloc;
        var durable_work = false;
        defer if (durable_work) if (runtime.binding.?.durable_work_fn) |callback| callback(runtime.binding.?.durable_work_context.?);
        runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer runtime.coordinator.mutex.unlock(io_mod.getIo());
        self.sink_mutex.lockUncancelable(io_mod.getIo());
        defer self.sink_mutex.unlock(io_mod.getIo());
        const history = self.state.session_rt.agent.history.items;
        const cut = retained_from orelse types.ContextHistoryCut{ .turns = session_mod.rawHistoryTurnCount(history) };
        const replacement = try session_mod.prepareCompactedHistory(alloc, history, summary, cut);
        var owns_replacement = true;
        errdefer if (owns_replacement) types.freeHistoryTurnSlice(alloc, replacement);
        const inherited = self.inherited.afterCompaction(history, cut);
        const binding = runtime.binding.?;
        binding.write_mutex.lockUncancelable(io_mod.getIo());
        defer binding.write_mutex.unlock(io_mod.getIo());
        if (self.stream) |stream| {
            var prefix = if (attributed_prefix) |value| try types.dupeHistoryTurn(alloc, .{ .assistant = value }) else null;
            defer if (prefix) |value| types.freeHistoryTurn(alloc, value);
            if (prefix) |*value| if (binding.writable) |writable| try writable.prepareHistoryTurnForCommit(alloc, value);
            try stream.commitContextCompaction(summary, if (prefix) |value| value.assistant else null, retained_from);
        } else {
            const canonical = try session_mod.dupeHistoryTurnSlice(alloc, replacement);
            errdefer types.freeHistoryTurnSlice(alloc, canonical);
            if (binding.writable) |writable| {
                _ = try writable.commitContextCompaction(alloc, summary, attributed_prefix, retained_from, io_mod.milliTimestamp());
            }
            if (comptime @import("../hosts/target.zig").is_wasm) {
                if (binding.canonical_session) |canonical_session| try @import("engine/sessions.zig").commitWasmSessionLocked(alloc, canonical_session, canonical);
            }
            binding.session.commitCompactedHistory(alloc, canonical);
        }
        durable_work = self.stream != null or binding.writable != null;
        self.state.session_rt.commitCompactedHistory(alloc, replacement);
        owns_replacement = false;
        if (active_prefix != null) self.owner.history_committed = true;
        self.inherited = inherited;
        if (self.checkpoint) |*checkpoint| checkpoint.deinit(alloc);
        self.checkpoint = null;
        if (attributed_prefix) |prefix| try runtime.store.?.confirmDelivery(self.owner.id, .{ .assistant = prefix });
    }

    pub fn persistUsage(self: *Root, snapshot: session_usage.Snapshot) !void {
        const runtime = self.runtime;
        // Retired recovery contexts retain callback addresses, not authority to
        // republish an older cumulative usage snapshot over their continuation.
        if (!self.current()) return;
        const binding = runtime.binding.?;
        try binding.session.usage.mergeRootCheckpoint(runtime.alloc, self.owner.id, snapshot);
        self.sink_mutex.lockUncancelable(io_mod.getIo());
        defer self.sink_mutex.unlock(io_mod.getIo());
        binding.write_mutex.lockUncancelable(io_mod.getIo());
        defer binding.write_mutex.unlock(io_mod.getIo());
        if (self.stream) |stream| try stream.persistUsageCheckpoint(snapshot);
        if (binding.writable) |writable| {
            var aggregate = try binding.session.usage.snapshot(runtime.alloc);
            defer aggregate.deinit(runtime.alloc);
            _ = try writable.appendEvent(runtime.alloc, .{ .usage_checkpointed = .{ .usage = aggregate } }, io_mod.milliTimestamp());
        }
    }

    pub fn rememberChangedFile(self: *Root, path: []const u8) !void {
        const runtime = self.runtime;
        errdefer |err| {
            runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
            self.failure = err;
            runtime.coordinator.mutex.unlock(io_mod.getIo());
            self.owner.worker.latchFinalizationFailure(.{ .turn_id = self.owner.id, .outcome = .failed });
            runtime.requestShutdown();
        }
        runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer runtime.coordinator.mutex.unlock(io_mod.getIo());
        self.sink_mutex.lockUncancelable(io_mod.getIo());
        defer self.sink_mutex.unlock(io_mod.getIo());
        _ = try self.committed_files.remember(runtime.alloc, path);
        const binding = runtime.binding.?;
        binding.write_mutex.lockUncancelable(io_mod.getIo());
        defer binding.write_mutex.unlock(io_mod.getIo());
        if (self.stream) |stream| {
            try stream.updateChangedFiles(self.committed_files.paths.items);
        } else {
            try runtime.store.?.updateAdmissionChangedFiles(self.owner.id, self.committed_files.paths.items);
        }
    }

    /// Caller owns the resulting workspace-relative path slice and its strings.
    pub fn changedFiles(self: *Root, alloc: Allocator) ![][]u8 {
        self.runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.runtime.coordinator.mutex.unlock(io_mod.getIo());
        return self.committed_files.workspaceRelativeSnapshot(alloc, self.state.workspace_root);
    }

    pub fn recordEvent(self: *Root, event: worker_runtime.WorkerEvent) !void {
        try self.recordDetail(event);
        try self.owner.emitEvent(std.heap.c_allocator, event);
    }

    fn recordDetail(self: *Root, event: worker_runtime.WorkerEvent) !void {
        const runtime = self.runtime;
        {
            runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
            defer runtime.coordinator.mutex.unlock(io_mod.getIo());
            try @import("../agent/root_turn_events.zig").append(runtime.alloc, self.owner, event);
            switch (event) {
                .begin_prompt, .begin_prompt_with_skill_bindings => self.prompt_terminal = false,
                .finish_prompt => self.prompt_terminal = true,
                else => {},
            }
        }
    }

    pub fn publishFailure(self: *Root, err: anyerror) !void {
        self.failure = err;
        const body = try work_failure.body(self.runtime.alloc, .{ .prompt = .{
            .turn_id = self.owner.id,
            .prompt = self.owner.request,
            .images = &.{},
            .model = self.state.model,
            .api_key = @constCast(self.state.api_key),
            .permission_mode = self.state.permission_mode,
            .history = &.{},
            .grants = &.{},
        } }, self.failure_provenance, err) orelse return;
        defer body.deinit(self.runtime.alloc);
        try self.emitOutput(.{ .error_text = .{ .topic = "system", .tone = .@"error", .body = body } });
    }

    pub fn outputFailure(self: *Root) ?anyerror {
        self.output_mutex.lockUncancelable(io_mod.getIo());
        defer self.output_mutex.unlock(io_mod.getIo());
        return self.output_failure;
    }

    /// Retains semantic detail before attempting client projection. Only a
    /// failed/unaccepted projection needs an additional worker delivery queue.
    pub fn emitOutput(self: *Root, event: worker_runtime.WorkerEvent) !void {
        self.output_mutex.lockUncancelable(io_mod.getIo());
        defer self.output_mutex.unlock(io_mod.getIo());
        try self.recordDetail(event);
        const binding = self.runtime.binding.?;
        if (binding.output_fn) |callback| {
            if (self.output_failure == null) {
                callback(binding.output_context.?, self.owner.id, event) catch |err| {
                    self.output_failure = err;
                    telemetry.log(.err, "host", self.telemetry_context, "root projection retained for durable completion err={s}", .{@errorName(err)});
                    try self.owner.emitEvent(std.heap.c_allocator, event);
                    return error.RootOutputDeliveryFailed;
                };
                return;
            }
            try self.owner.emitEvent(std.heap.c_allocator, event);
            return error.RootOutputDeliveryFailed;
        }
        try self.owner.emitEvent(std.heap.c_allocator, event);
    }

    fn requireFinalizationHealthy(self: *Root) !void {
        if (self.owner.worker.interactiveAdmissionSnapshot() == .finalization_failed) return error.TurnFinalizationDeliveryFailed;
    }

    fn stopAfterPersistenceFailure(self: *Root, err: anyerror) void {
        self.runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
        self.failure = err;
        self.runtime.coordinator.mutex.unlock(io_mod.getIo());
        self.owner.worker.latchFinalizationFailure(.{ .turn_id = self.owner.id, .outcome = .failed });
        self.runtime.requestShutdown();
    }

    /// The boundary caller holds steering_boundary_mutex across both rich and
    /// plain queues, including the would-end decision.
    pub fn hasRichSteering(self: *Root, follow_up: bool) bool {
        return self.earliestRichSequence(follow_up) != null and !self.state.cancel_flag.load(.acquire);
    }

    pub fn earliestRichSequence(self: *Root, follow_up: bool) ?u64 {
        for (self.rich_steering.items) |queued| {
            if (queued.follow_up == follow_up) return queued.admission_sequence;
        }
        return null;
    }

    /// Rich input admitted before the current prompt started waits for that
    /// prompt's would-end boundary, and plain input queued behind it waits too.
    pub fn richSteeringDeferred(self: *Root) bool {
        const earliest = self.earliestRichSequence(false) orelse return false;
        return earliest < self.prompt_start_sequence;
    }

    /// Caller holds steering_boundary_mutex until restoration either aborts or
    /// fences cancellation. Every returned original and its ID are caller-owned.
    pub fn snapshotRichDrafts(self: *Root, alloc: Allocator) ![]RestorableDraft {
        const result = try alloc.alloc(RestorableDraft, self.rich_steering.items.len);
        var copied: usize = 0;
        errdefer {
            for (result[0..copied]) |*value| value.original.deinit();
            alloc.free(result);
        }
        for (self.rich_steering.items, result) |queued, *copy| {
            var original = try queued.draft.dupeOriginal(alloc);
            errdefer original.deinit();
            const id = try original.arena.allocator().dupe(u8, queued.presentation_id);
            copy.* = .{ .original = original, .presentation_id = id };
            copied += 1;
        }
        return result;
    }

    /// Infallible queue mutation after the durable merge. Presentation removal
    /// is the caller's responsibility after releasing every authority lock.
    pub fn discardRestoredRichLocked(self: *Root, ids: []const []const u8) void {
        var index: usize = 0;
        while (index < self.rich_steering.items.len) {
            const matched = for (ids) |id| {
                if (std.mem.eql(u8, self.rich_steering.items[index].presentation_id, id)) break true;
            } else false;
            if (!matched) {
                index += 1;
                continue;
            }
            var removed = self.rich_steering.orderedRemove(index);
            removed.deinit(self.runtime.alloc);
        }
    }

    /// Any rich input hands off the whole queued prefix, as the original worker
    /// did. Earlier plain inputs become independent prompts on the same owner;
    /// later plain inputs remain eligible for in-band delivery after the rich one.
    pub fn promoteSteering(self: *Root, active: *@import("engine/runtime.zig").ActivePrompt) !bool {
        self.runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.runtime.coordinator.mutex.unlock(io_mod.getIo());
        self.steering_boundary_mutex.lockUncancelable(io_mod.getIo());
        defer self.steering_boundary_mutex.unlock(io_mod.getIo());
        const follow_up = self.handoff_follow_up;
        if (!self.hasRichSteering(follow_up)) return false;
        std.debug.assert(active.alloc.ptr == self.runtime.alloc.ptr and active.alloc.vtable == self.runtime.alloc.vtable);
        const queue = if (follow_up) &self.follow_up else &self.state.steering;
        const plain = queue.peekHead();
        const from_plain = plain != null and plain.?.admission_sequence < self.earliestRichSequence(follow_up).?;
        const rich_index = for (self.rich_steering.items, 0..) |queued, index| {
            if (queued.follow_up == follow_up) break index;
        } else unreachable;
        const queued = &self.rich_steering.items[rich_index];
        const selection: @import("skill_selection.zig").Selection = if (from_plain)
            if (plain.?.original) |original| original.skill_selection orelse return error.InvalidSkillSelection else .{ .names = plain.?.turn.skills }
        else
            queued.draft.skill_selection orelse return error.InvalidSkillSelection;
        var plain_input: ?@import("engine/prompt.zig").ParsedPromptInput = if (from_plain)
            .{ .text = try active.alloc.dupe(u8, plain.?.turn.text) }
        else
            null;
        errdefer if (plain_input) |*value| value.deinit(active.alloc);
        const input = if (from_plain) plain_input.? else queued.input;
        const presentation_id = if (from_plain) plain.?.turn.presentation_id else queued.presentation_id;
        var next_arena = std.heap.ArenaAllocator.init(self.runtime.alloc);
        errdefer next_arena.deinit();
        const next_selection = try selection.dupe(next_arena.allocator());
        var checkpoint = try (session_codec.RecoveryCheckpoint{
            .turn_id = self.owner.id,
            .user = .{ .text = input.text, .images = input.images, .skills = next_selection.names, .presentation_id = presentation_id, .root_turn_id = self.owner.id, .continuation = true },
            .assistant_source = @constCast(""),
            .cause = .system_resumed,
            .action = .retrying_request,
            .authority = .{ .provider = self.state.provider, .model = self.state.model, .credential_source = self.state.credential_source, .credential_identity = if (self.state.credential_source) |source| @import("../auth/credential_authority.zig").derive(source) else null },
            .requested_fast_mode = self.state.fast_mode,
            .fast_mode = self.state.fast_mode,
            .max_provider_attempts = @import("../agent/runtime/model_response_recovery.zig").default_max_provider_attempts,
            .consumed_provider_attempts = 0,
            .skill_bindings = next_selection.bindings,
            .skill_ambiguities = next_selection.ambiguities,
            .skill_selection_captured = true,
        }).dupe(self.runtime.alloc);
        errdefer checkpoint.deinit(self.runtime.alloc);
        // No failure or callback after either dequeue. Each source keeps its
        // image files and original draft until this ownership transfer.
        var submitted: ?@import("drafts.zig").Snapshot = null;
        if (from_plain) {
            var taken = queue.takeHead().?;
            submitted = taken.original;
            taken.original = null;
            taken.deinit(self.runtime.alloc);
            plain_input = null;
        } else {
            const taken = self.rich_steering.orderedRemove(rich_index);
            submitted = taken.draft;
            self.runtime.alloc.free(taken.presentation_id);
            std.debug.assert(active.prepared_context == null);
            active.prepared_context = taken.context;
        }
        if (active.submitted_draft) |*draft| draft.deinit();
        active.submitted_draft = submitted;
        std.debug.assert(active.prepared_input == null);
        active.prepared_input = input;
        if (self.skill_selection_arena) |*arena| arena.deinit();
        self.skill_selection_arena = next_arena;
        self.skill_selection = next_selection;
        if (self.correction) |correction| types.freePromptCorrection(self.runtime.alloc, correction);
        self.correction = null;
        self.sink_mutex.lockUncancelable(io_mod.getIo());
        if (self.checkpoint) |*prior| prior.deinit(self.runtime.alloc);
        self.checkpoint = checkpoint;
        self.sink_mutex.unlock(io_mod.getIo());
        self.continuation = true;
        self.prompt_start_sequence = self.next_steering_sequence;
        self.prompt_terminal = false;
        self.owner.history_committed = false;
        return true;
    }

    fn discardRichSteering(self: *Root) void {
        self.steering_boundary_mutex.lockUncancelable(io_mod.getIo());
        var discarded = self.rich_steering;
        self.rich_steering = .empty;
        self.steering_boundary_mutex.unlock(io_mod.getIo());
        for (discarded.items) |*queued| {
            if (self.state.steering.discarded_fn) |callback| callback(self.state.steering.discarded_context.?, queued.presentation_id);
            queued.deinit(self.runtime.alloc);
        }
        discarded.deinit(self.runtime.alloc);
    }

    fn deinit(self: *Root) void {
        const alloc = self.runtime.alloc;
        self.discardRichSteering();
        self.workspace_capture.deinit(alloc);
        if (self.destroy_fn) |destroy| destroy(self.context.?);
        if (self.checkpoint) |*checkpoint| checkpoint.deinit(alloc);
        if (self.correction) |value| types.freePromptCorrection(alloc, value);
        if (self.skill_selection_arena) |*arena| arena.deinit();
        types.freePersistedSteering(alloc, self.reminders);
        self.committed_files.deinit(alloc);
        self.base.deinit(alloc);
        self.state.steering.deinit(alloc);
        self.follow_up.deinit(alloc);
        self.state.session_rt.deinit(alloc);
        self.state.permission_rules.deinit(alloc);
        types.freePermissionGrantSlice(alloc, self.state.session_grants);
        alloc.free(self.state.session_id);
        alloc.free(self.state.model);
        alloc.free(self.state.mode);
        alloc.free(self.state.workspace_root);
        alloc.free(self.state.api_key);
        if (self.state.account_id) |account| alloc.free(account);
        alloc.destroy(self);
    }
};

pub const FollowUp = struct {
    blocks: []const u8,
    presentation_id: ?[]const u8 = null,

    pub fn dupe(self: FollowUp, alloc: Allocator) !FollowUp {
        const blocks = try alloc.dupe(u8, self.blocks);
        errdefer alloc.free(blocks);
        return .{ .blocks = blocks, .presentation_id = if (self.presentation_id) |id| try alloc.dupe(u8, id) else null };
    }

    pub fn deinit(self: *FollowUp, alloc: Allocator) void {
        alloc.free(self.blocks);
        if (self.presentation_id) |id| alloc.free(id);
        self.* = undefined;
    }
};

pub const PreparedSteer = struct {
    runtime: ?*Runtime,
    root: *Root,
    queued: @import("engine/libreirin_steering.zig").Prepared,

    pub fn commit(self: *PreparedSteer, original: ?*@import("drafts.zig").Snapshot) u64 {
        const runtime = self.runtime.?;
        const turn_id = self.root.owner.id;
        self.queued.commit(.{ .admission_sequence = self.root.next_steering_sequence, .original = original });
        self.root.next_steering_sequence += 1;
        self.root.steering_boundary_mutex.unlock(io_mod.getIo());
        self.runtime = null;
        runtime.coordinator.mutex.unlock(io_mod.getIo());
        return turn_id;
    }

    pub fn deinit(self: *PreparedSteer) void {
        const runtime = self.runtime orelse return;
        self.queued.deinit();
        self.root.steering_boundary_mutex.unlock(io_mod.getIo());
        self.runtime = null;
        runtime.coordinator.mutex.unlock(io_mod.getIo());
    }
};

pub const PreparedFollowUp = struct {
    runtime: ?*Runtime,
    value: FollowUp,

    pub fn commit(self: *PreparedFollowUp) void {
        const runtime = self.runtime.?;
        runtime.follow_ups.appendAssumeCapacity(self.value);
        runtime.changed();
        self.runtime = null;
        runtime.coordinator.mutex.unlock(io_mod.getIo());
    }

    pub fn deinit(self: *PreparedFollowUp) void {
        const runtime = self.runtime orelse return;
        self.value.deinit(runtime.alloc);
        self.runtime = null;
        runtime.coordinator.mutex.unlock(io_mod.getIo());
    }
};

/// A held worker and a fully prepared admission. The caller may persist its
/// consumed draft while this token fences root admission, not concurrent reads.
/// Root and callback ownership transfer only in commit, which cannot allocate.
pub const PreparedStart = struct {
    runtime: ?*Runtime,
    root: *Root,
    destroy_fn: DestroyFn,
    coordinator_locked: bool = false,
    reserved_reminders: bool = false,

    pub fn commit(self: *PreparedStart) void {
        const runtime = self.runtime.?;
        const root = self.root;
        std.debug.assert(!self.coordinator_locked);
        runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
        if (!root.resumed) runtime.coordinator.owners.appendAssumeCapacity(root.owner);
        root.owner.state = .foreground_running;
        runtime.coordinator.has_owned_roots.store(true, .release);
        runtime.coordinator.foreground.store(root.owner.id, .release);
        root.owner.context = root;
        root.owner.agent = &root.state.session_rt.agent;
        root.owner.thread_finished.store(false, .release);
        root.admitted = true;
        root.admission_durable_work = self.reserved_reminders and runtime.binding.?.writable != null;
        root.destroy_fn = self.destroy_fn;
        root.started_at_ms = io_mod.milliTimestamp();
        root.owner.detail_started_at_ms = root.started_at_ms;
        runtime.roots.appendAssumeCapacity(root);
        runtime.binding.?.session.agent.clearPendingHostRemindersCopiedTo(&root.state.session_rt.agent);
        const stopping = runtime.coordinator.stopping;
        if (stopping) {
            root.state.cancel_flag.store(true, .release);
            root.owner.worker.requestShutdown();
        }
        runtime.coordinator.mutex.unlock(io_mod.getIo());
        self.coordinator_locked = false;
        runtime.changed();
        runtime.admission_mutex.unlock(io_mod.getIo());
        self.runtime = null;
        root.start_event.set(io_mod.getIo());
    }

    pub fn deinit(self: *PreparedStart) void {
        const runtime = self.runtime orelse return;
        if (self.coordinator_locked) runtime.coordinator.mutex.unlock(io_mod.getIo());
        self.coordinator_locked = false;
        const root = self.root;
        if (comptime !@import("builtin").single_threaded) if (root.owner.takeThread()) |thread| {
            root.start_event.set(io_mod.getIo());
            thread.join();
        };
        root.start_event = .unset;
        root.context = null;
        root.run_fn = null;
        if (self.reserved_reminders) {
            runtime.abortAdmission(root) catch |err| {
                runtime.requestShutdown();
                telemetry.log(.err, "host", root.telemetry_context, "staged root admission rollback needs recovery err={s}", .{@errorName(err)});
            };
        }
        if (runtime.store.?.needsRecovery()) runtime.requestShutdown();
        runtime.admission_mutex.unlock(io_mod.getIo());
        self.runtime = null;
    }
};

pub const Runtime = struct {
    alloc: Allocator = undefined,
    binding: ?Binding = null,
    store: ?background_store.Store = null,
    coordinator: coordinator_mod.Coordinator = .{},
    admission_mutex: std.Io.Mutex = .init,
    roots: std.ArrayList(*Root) = .empty,
    follow_ups: std.ArrayList(FollowUp) = .empty,
    followup_discarded_context: ?*anyopaque = null,
    followup_discarded_fn: ?*const fn (*anyopaque, []const u8) void = null,
    generation: std.atomic.Value(u64) = .init(0),
    polling: bool = false,

    pub fn init(alloc: Allocator, binding: Binding) !Runtime {
        return .{ .alloc = alloc, .binding = binding, .store = try background_store.Store.init(alloc, binding.writable, binding.session_id) };
    }

    pub fn revision(self: *const Runtime) u64 {
        return self.generation.load(.acquire);
    }

    fn changed(self: *Runtime) void {
        _ = self.generation.fetchAdd(1, .release);
    }

    /// Admission pins the old root while billing/profile callbacks drain. These
    /// callbacks may persist through the canonical writer, so neither its mutex
    /// nor the coordinator can remain held while joining their work.
    fn settleRecoveryUsage(self: *Runtime, binding: Binding) !void {
        const previous: ?*Root = previous: {
            self.coordinator.mutex.lockUncancelable(io_mod.getIo());
            defer self.coordinator.mutex.unlock(io_mod.getIo());
            try self.requireFinalizationHealthyLocked();
            if (self.coordinator.stopping) return error.RootTurnsStopping;
            if (self.admissionDeferredLocked()) return error.RootAdmissionDeferred;
            binding.write_mutex.lockUncancelable(io_mod.getIo());
            defer binding.write_mutex.unlock(io_mod.getIo());
            const writable = binding.writable orelse return error.SessionPersistenceUnavailable;
            const checkpoint = writable.state.recovery_checkpoint orelse return error.InvalidRecoveryCheckpoint;
            for (self.coordinator.owners.items) |owner| {
                if (owner.id != checkpoint.turn_id) continue;
                if (owner.state.live() or owner.was_backgrounded) return error.RecoveryBusy;
                if (owner.hasThread() and !owner.thread_finished.load(.acquire)) return error.RecoveryBusy;
                break :previous @ptrCast(@alignCast(owner.context.?));
            }
            break :previous null;
        };
        if (previous) |root| {
            root.state.session_rt.usage.finishReconciliationBeforeShutdown();
            root.state.session_rt.usage.finishProfilePublicationsBeforeShutdown();
        }
    }

    /// Prepares an independent execution State. No writer, lock or mutable
    /// SessionRuntime is copied out of the canonical session.
    pub fn prepare(self: *Runtime, request: Request) !*Root {
        const binding = self.binding orelse return error.SessionPersistenceUnavailable;
        if (binding.authority_mutex) |mutex| mutex.lockUncancelable(io_mod.getIo());
        defer if (binding.authority_mutex) |mutex| mutex.unlock(io_mod.getIo());
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var scope = if (binding.environment) |environment| io_mod.bindEnvironment(environment) else null;
        defer if (scope) |*value| value.deinit();
        if (request.continue_recovery) try self.settleRecoveryUsage(binding);
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        try self.requireFinalizationHealthyLocked();
        if (self.coordinator.stopping) return error.RootTurnsStopping;
        if (self.admissionDeferredLocked()) return error.RootAdmissionDeferred;
        binding.write_mutex.lockUncancelable(io_mod.getIo());
        defer binding.write_mutex.unlock(io_mod.getIo());
        const recovery = if (request.continue_recovery) recovery: {
            const writable = binding.writable orelse return error.SessionPersistenceUnavailable;
            const checkpoint = writable.state.recovery_checkpoint orelse return error.InvalidRecoveryCheckpoint;
            if (checkpoint.cause == .compaction_prepared) return error.InvalidRecoveryCheckpoint;
            // A stale checkpoint must fail here, not after a provider request.
            try writable.conversation_writer.validateOpenTurnCheckpoint(self.alloc, checkpoint);
            break :recovery checkpoint;
        } else null;
        if (recovery == null and self.foregroundLocked() == null) {
            if (binding.writable) |writable| if (writable.state.recovery_checkpoint) |checkpoint| {
                const prior_id = checkpoint.turn_id;
                var turn = try binding.session.prepareHistoryEntry(self.alloc, checkpoint.interruptedTurn());
                turn.interrupted.user.root_turn_id = prior_id;
                var owns_turn = true;
                defer if (owns_turn) types.freeHistoryTurn(self.alloc, turn);
                try writable.prepareHistoryTurnForCommit(self.alloc, &turn);
                const aggregate = binding.session.usage.tokenTotals();
                _ = try writable.appendEvent(self.alloc, .{ .history_turn_committed = .{
                    .conversation_language = binding.session.languageSnapshot(),
                    .total_input_tokens = aggregate.input_tokens,
                    .total_output_tokens = aggregate.output_tokens,
                    .turn = turn,
                } }, io_mod.milliTimestamp());
                binding.session.commitPreparedHistoryEntry(self.alloc, turn);
                owns_turn = false;
                try self.store.?.confirmDelivery(prior_id, turn);
            };
        }
        var base = if (self.foregroundLocked()) |previous|
            try previous.base.dupe(self.alloc)
        else if (recovery) |checkpoint|
            try self.store.?.captureRecoveryAdmission(binding.session.agent.history.items, checkpoint.turn_id)
        else
            try self.store.?.captureAdmission(binding.session.agent.history.items);
        errdefer base.deinit(self.alloc);
        var resumed: ?*coordinator_mod.Owner = null;
        if (recovery) |checkpoint| for (self.coordinator.owners.items) |owner| {
            if (owner.id != checkpoint.turn_id) continue;
            if (owner.state.live() or owner.was_backgrounded) return error.RecoveryBusy;
            if (comptime !@import("builtin").single_threaded) {
                if (owner.hasThread() and !owner.thread_finished.load(.acquire)) return error.RecoveryBusy;
                if (owner.takeThread()) |thread| thread.join();
            }
            try owner.worker.prepareRootResume();
            resumed = owner;
            break;
        };
        const wake: ?@import("../progress/progress_graph.zig").Wake = if (binding.wake_observer) |observer| .{ .ctx = observer.ctx, .wake_fn = observer.notify_fn } else null;
        const owner = resumed orelse try coordinator_mod.Owner.create(self.alloc, if (recovery) |checkpoint| checkpoint.turn_id else try self.store.?.nextTurnId(), if (recovery) |checkpoint| checkpoint.user.text else request.request, wake);
        errdefer if (resumed == null) owner.destroy(self.alloc);
        owner.host_continuation = if (recovery) |checkpoint| checkpoint.user.host_continuation else request.host_continuation;
        owner.worker.ui_notifications = false;
        owner.worker.wake_observer = binding.wake_observer;
        const history = if (recovery != null) binding.session.agent.history.items else base.history;
        var state = try cloneState(self.alloc, request.base_state, history);
        var owns_state = true;
        errdefer if (owns_state) deinitPreparedState(self.alloc, &state);
        const root = try self.alloc.create(Root);
        errdefer self.alloc.destroy(root);
        var context = telemetry.rootContext(owner.id);
        context.session_id = state.session_id;
        root.* = .{ .runtime = self, .owner = owner, .state = state, .telemetry_context = context, .base = base, .inherited = .{ .count = history.len }, .resumed = resumed != null };
        root.file_snapshots = request.file_snapshots;
        owns_state = false;
        errdefer deinitPreparedState(self.alloc, &root.state);
        if (resumed != null) {
            const previous: *Root = @ptrCast(@alignCast(owner.context.?));
            var usage = try previous.state.session_rt.usage.snapshot(self.alloc);
            defer usage.deinit(self.alloc);
            const elapsed = std.math.cast(i64, usage.wall_duration_ms) orelse std.math.maxInt(i64);
            try root.state.session_rt.usage.restore(self.alloc, usage, @max(@as(i64, 1), io_mod.milliTimestamp() -| elapsed));
            root.state.session_rt.agent.request_token_calibration = previous.state.session_rt.agent.request_token_calibration;
            root.inherited = previous.inherited;
            root.previous = previous;
        }
        root.state.steering.telemetry_ctx = context;
        root.follow_up.telemetry_ctx = context;
        if (binding.session.profile_usage.isAvailable()) root.state.session_rt.usage.configurePublicationSink(binding.session.profile_usage.publisherSink(self.alloc));
        if (resumed == null) {
            owner.context = root;
            owner.agent = &root.state.session_rt.agent;
        }
        if (recovery) |checkpoint| root.checkpoint = try checkpoint.dupe(self.alloc);
        errdefer if (root.checkpoint) |*checkpoint| checkpoint.deinit(self.alloc);
        if (recovery != null) root.committed_files.paths = .fromOwnedSlice(try self.store.?.admissionChangedFiles(owner.id, self.alloc));
        errdefer root.committed_files.deinit(self.alloc);
        root.reminders = if (recovery == null) try self.store.?.pendingReminders(self.alloc) else &.{};
        errdefer types.freePersistedSteering(self.alloc, root.reminders);
        for (root.reminders) |reminder| {
            const host = reminder.host_reminder.?;
            _ = try root.state.session_rt.agent.recordHostReminder(host.kind, types.hostReminderBody(reminder.text), host.id);
        }
        if (recovery == null) {
            var context_note: std.Io.Writer.Allocating = .init(self.alloc);
            defer context_note.deinit();
            for (self.coordinator.owners.items) |other| {
                if (other.id == owner.id or !other.state.live()) continue;
                if (context_note.written().len == 0) try context_note.writer.writeAll("The following root turns continue in the background in this same workspace. Their partial assistant output, tool output and steering are not part of this turn's conversation history. Do not wait for them unless your request requires their result.\n");
                try context_note.writer.print("Turn {d}: ", .{other.id});
                try std.json.Stringify.value(other.request, .{}, &context_note.writer);
                try context_note.writer.writeByte('\n');
            }
            if (context_note.written().len != 0) {
                const id = try std.fmt.allocPrint(self.alloc, "background-context:{d}", .{owner.id});
                defer self.alloc.free(id);
                _ = try root.state.session_rt.agent.recordHostReminder(.runtime_access, context_note.written(), id);
            }
        }
        if (recovery == null) root.checkpoint = try (session_codec.RecoveryCheckpoint{
            .turn_id = owner.id,
            .user = .{
                .root_turn_id = owner.id,
                .text = @constCast(request.request),
                .images = @constCast(request.images),
                .runtime_context = if (request.runtime_context) |value| @constCast(value) else null,
                .host_continuation = request.host_continuation,
                .skills = request.skills,
                .presentation_id = request.presentation_id,
            },
            .assistant_source = @constCast(""),
            .execution = .{ .steering = root.reminders },
            .cause = .system_resumed,
            .action = .retrying_request,
            .authority = .{
                .provider = state.provider,
                .model = state.model,
                .credential_source = state.credential_source,
                .credential_identity = if (state.credential_source) |source| @import("../auth/credential_authority.zig").derive(source) else null,
            },
            .requested_fast_mode = state.fast_mode,
            .fast_mode = state.fast_mode,
            .max_provider_attempts = @import("../agent/runtime/model_response_recovery.zig").default_max_provider_attempts,
            .consumed_provider_attempts = 0,
            .skill_bindings = request.skill_bindings,
            .skill_ambiguities = request.skill_ambiguities,
            .skill_selection_captured = true,
        }).dupe(self.alloc);
        root.skill_selection_arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer root.skill_selection_arena.?.deinit();
        const selection: @import("skill_selection.zig").Selection = if (recovery != null and recovery.?.skill_selection_captured)
            .{ .names = recovery.?.user.skills, .bindings = recovery.?.skill_bindings, .ambiguities = recovery.?.skill_ambiguities }
        else
            .{ .names = request.skills, .bindings = request.skill_bindings, .ambiguities = request.skill_ambiguities };
        root.skill_selection = try selection.dupe(root.skill_selection_arena.?.allocator());
        return root;
    }

    /// Before successful start the caller owns the prepared Root.
    pub fn discard(self: *Runtime, root: *Root) void {
        std.debug.assert(!root.admitted and !root.owner.hasThread());
        if (!root.resumed) root.owner.destroy(self.alloc);
        root.deinit();
    }

    /// On success the service owns root and context. All fallible work runs
    /// while the worker is held; the provider cannot run before commit.
    pub fn start(self: *Runtime, root: *Root, context: *anyopaque, run_fn: RunFn, destroy_fn: DestroyFn) !void {
        var prepared = try self.prepareStart(root, context, run_fn, destroy_fn);
        defer prepared.deinit();
        prepared.commit();
    }

    pub fn prepareStart(self: *Runtime, root: *Root, context: *anyopaque, run_fn: RunFn, destroy_fn: DestroyFn) !PreparedStart {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        var prepared: PreparedStart = .{ .runtime = self, .root = root, .destroy_fn = destroy_fn };
        errdefer prepared.deinit();
        try self.requireFinalizationHealthy();
        if (self.admissionDeferred()) return error.RootAdmissionDeferred;
        if (root.checkpoint) |*checkpoint| if (root.correction) |correction| {
            if (checkpoint.user.correction == null) checkpoint.user.correction = try types.dupePromptCorrection(self.alloc, correction);
        };
        try self.roots.ensureUnusedCapacity(self.alloc, 1);
        var detached: ?u64 = null;
        {
            self.coordinator.mutex.lockUncancelable(io_mod.getIo());
            defer self.coordinator.mutex.unlock(io_mod.getIo());
            if (self.coordinator.stopping) return error.RootTurnsStopping;
            if (root.resumed) {
                if (root.owner.state.live() or self.coordinator.foregroundId() != null) return error.RecoveryBusy;
            } else {
                for (self.coordinator.owners.items) |owner| if (owner.id == root.owner.id) return error.DuplicateRootTurnId;
                try self.coordinator.owners.ensureUnusedCapacity(self.alloc, 1);
                if (self.foregroundLocked()) |previous| if (previous.owner.state.live()) {
                    try detachOwner(self, previous.owner);
                    previous.owner.state = .background_running;
                    previous.owner.was_backgrounded = true;
                    self.coordinator.foreground.store(0, .release);
                    detached = previous.owner.id;
                };
            }
        }
        if (detached) |id| self.foregroundReleased(id);
        root.context = context;
        root.run_fn = run_fn;
        root.state.steering.open(self.alloc);
        root.follow_up.open(self.alloc);
        var scope = if (self.binding.?.environment) |environment| io_mod.bindEnvironment(environment) else null;
        defer if (scope) |*value| value.deinit();
        if (comptime !@import("builtin").single_threaded) {
            if (!self.binding.?.cooperative) root.owner.installThread(try io_mod.spawnThread(.{}, runRoot, .{root}));
        }
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        prepared.coordinator_locked = true;
        // No allocation may follow durable admission preparation: draft
        // publication will be the final fallible operation of the caller.
        try self.binding.?.session.agent.copyPendingHostRemindersTo(&root.state.session_rt.agent);
        prepared.reserved_reminders = root.reminders.len != 0;
        try self.commitAdmissionLocked(root);
        self.coordinator.mutex.unlock(io_mod.getIo());
        prepared.coordinator_locked = false;
        return prepared;
    }

    fn abortAdmission(self: *Runtime, root: *Root) !void {
        try root.clearRecoveryCheckpoint();
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        const binding = self.binding.?;
        binding.write_mutex.lockUncancelable(io_mod.getIo());
        defer binding.write_mutex.unlock(io_mod.getIo());
        try self.store.?.releaseUndelivered(root.owner.id, null);
    }

    fn commitAdmissionLocked(self: *Runtime, root: *Root) !void {
        root.sink_mutex.lockUncancelable(io_mod.getIo());
        defer root.sink_mutex.unlock(io_mod.getIo());
        const binding = self.binding.?;
        binding.write_mutex.lockUncancelable(io_mod.getIo());
        defer binding.write_mutex.unlock(io_mod.getIo());
        try self.store.?.registerAdmission(root.owner.id, &root.base);
        if (root.reminders.len != 0) {
            try self.store.?.attachPending(root.owner.id, root.checkpoint.?);
            types.freePersistedSteering(self.alloc, root.reminders);
            root.reminders = &.{};
        }
    }

    /// Setting and host notes follow the selected live root. When idle they
    /// remain canonical until successful admission transfers their ownership.
    pub fn recordForegroundOrNextReminder(self: *Runtime, kind: types.HostReminderKind, text: []const u8, id: []const u8) !bool {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        const agent = if (self.foregroundLocked()) |root| &root.state.session_rt.agent else &self.binding.?.session.agent;
        return agent.recordHostReminder(kind, text, id);
    }

    pub fn requireFinalizationHealthy(self: *Runtime) !void {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        try self.requireFinalizationHealthyLocked();
    }

    fn requireFinalizationHealthyLocked(self: *Runtime) !void {
        for (self.coordinator.owners.items) |owner| {
            if (owner.worker.interactiveAdmissionSnapshot() == .finalization_failed) return error.TurnFinalizationDeliveryFailed;
        }
    }

    /// Runs at most one admitted root. JSPI may suspend this stack; a provider
    /// pulse can admit/steer/cancel roots but cannot enter the executor again.
    pub fn poll(self: *Runtime) void {
        const binding = self.binding orelse return;
        if ((!binding.cooperative and !@import("builtin").single_threaded) or self.polling) return;
        self.polling = true;
        defer self.polling = false;
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        const next: ?*Root = for (self.roots.items) |root| {
            if (root.current() and root.admitted and !root.execution_started) break root;
        } else null;
        self.admission_mutex.unlock(io_mod.getIo());
        if (next) |root| runRoot(root);
    }

    fn runRoot(root: *Root) void {
        root.start_event.waitUncancelable(io_mod.getIo());
        if (!root.admitted) return;
        root.execution_started = true;
        var scope = if (root.runtime.binding.?.environment) |environment| io_mod.bindEnvironment(environment) else null;
        defer if (scope) |*value| value.deinit();
        defer root.owner.thread_finished.store(true, .release);
        const runtime = root.runtime;
        // Admission commit only publishes owned state and releases this worker.
        // Warning publication and usage sink retirement may allocate or do IO.
        if (root.previous) |previous| {
            previous.state.session_rt.usage.configureCheckpointSink(null);
            previous.state.session_rt.usage.configurePublicationSink(null);
        }
        if (root.admission_durable_work) {
            root.admission_durable_work = false;
            if (runtime.binding.?.durable_work_fn) |callback| callback(runtime.binding.?.durable_work_context.?);
        }
        if (root.state.cancel_flag.load(.acquire) and runtime.coordinator.foregroundId() == root.owner.id) runtime.foregroundReleased(root.owner.id);
        const result = executeRoot(root) catch |err| blk: {
            root.publishFailure(err) catch |publish_err| telemetry.log(.err, "background", root.telemetry_context, "root failure publication failed err={s}", .{@errorName(publish_err)});
            // Finalization failure cancels execution for shutdown, not as a user outcome.
            const cancelled = root.state.cancel_flag.load(.acquire) and root.owner.worker.interactiveAdmissionSnapshot() != .finalization_failed;
            break :blk Result{ .outcome = if (cancelled) .cancelled else .failed, .reply = @errorName(err) };
        };
        var settled = true;
        runtime.complete(root, result) catch |err| {
            root.failure = err;
            settled = false;
            runtime.requestShutdown();
            root.owner.worker.latchFinalizationFailure(.{ .turn_id = root.owner.id, .outcome = .failed });
            telemetry.log(.err, "background", root.telemetry_context, "root completion failed err={s}", .{@errorName(err)});
        };
        root.state.steering.close(runtime.alloc, "turn_finished");
        root.follow_up.close(runtime.alloc, "turn_finished");
        root.discardRichSteering();
        if (settled) if (runtime.binding.?.completion_fn) |callback| callback(runtime.binding.?.completion_context.?, root.owner.id, root.owner.was_backgrounded, root.owner.state);
    }

    fn executeRoot(root: *Root) !Result {
        const processing = root.owner.worker.beginDirectProcessing(root.owner.id);
        defer if (processing) root.owner.worker.finishProcessing();
        return root.run_fn.?(root.context.?, root);
    }

    pub fn foreground(self: *Runtime) ?*Root {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        return self.foregroundLocked();
    }

    /// Cancellation owns the foreground through its terminal transition, even
    /// after it has published abort history or stopped processing work.
    pub fn admissionDeferred(self: *Runtime) bool {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        return self.admissionDeferredLocked();
    }

    fn admissionDeferredLocked(self: *Runtime) bool {
        const root = self.foregroundLocked() orelse return false;
        return root.owner.state.live() and (root.state.cancel_flag.load(.acquire) or root.owner.worker.cancellationStopsTurn());
    }

    fn foregroundReleased(self: *Runtime, id: u64) void {
        const binding = self.binding.?;
        if (binding.foreground_released_fn) |callback| callback(binding.foreground_released_context.?, id);
    }

    fn foregroundLocked(self: *Runtime) ?*Root {
        const id = self.coordinator.foregroundId() orelse return null;
        for (self.coordinator.owners.items) |owner| if (owner.id == id) return @ptrCast(@alignCast(owner.context.?));
        return null;
    }

    pub fn detach(self: *Runtime) !?u64 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var released: ?u64 = null;
        defer if (released) |id| self.foregroundReleased(id);
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        if (self.coordinator.stopping) return error.RootTurnsStopping;
        const root = self.foregroundLocked() orelse return null;
        if (!root.owner.state.live()) return null;
        try detachOwner(self, root.owner);
        root.owner.state = .background_running;
        root.owner.was_backgrounded = true;
        self.coordinator.foreground.store(0, .release);
        released = root.owner.id;
        self.changed();
        return root.owner.id;
    }

    fn detachOwner(raw: *anyopaque, owner: *coordinator_mod.Owner) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        const root: *Root = @ptrCast(@alignCast(owner.context.?));
        root.sink_mutex.lockUncancelable(io_mod.getIo());
        defer root.sink_mutex.unlock(io_mod.getIo());
        const binding = self.binding.?;
        binding.write_mutex.lockUncancelable(io_mod.getIo());
        defer binding.write_mutex.unlock(io_mod.getIo());
        if (root.stream != null) return;
        const restored = try session_mod.dupeHistoryTurnSlice(self.alloc, root.base.history);
        errdefer types.freeHistoryTurnSlice(self.alloc, restored);
        root.stream = self.store.?.detach(owner.id, owner.request, &root.base, root.checkpoint, root.committed_files.paths.items, .{ .turns = root.state.session_rt.agent.history.items, .inherited = root.inherited }) catch |err| {
            if (self.store.?.needsRecovery()) {
                self.coordinator.stopping = true;
                root.state.cancel_flag.store(true, .release);
                owner.worker.requestShutdown();
                root.failure = error.BackgroundHandoffNeedsRecovery;
            }
            return err;
        };
        binding.session.commitCompactedHistory(self.alloc, restored);
    }

    pub fn prepareRichSteering(self: *Runtime, blocks: []const u8, presentation_id: []const u8, draft: @import("drafts.zig").Draft, follow_up: bool) !PreparedRichSteering {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        errdefer self.coordinator.mutex.unlock(io_mod.getIo());
        const root = self.foregroundLocked() orelse return error.TurnNotRunning;
        if (!root.owner.state.live() or root.state.cancel_flag.load(.acquire)) return error.TurnNotRunning;
        root.steering_boundary_mutex.lockUncancelable(io_mod.getIo());
        errdefer root.steering_boundary_mutex.unlock(io_mod.getIo());
        if (!root.state.steering.isAccepting()) return error.SteeringNotActive;
        _ = try std.math.add(u64, root.next_steering_sequence, 1);
        try root.rich_steering.ensureUnusedCapacity(self.alloc, 1);
        const catalog = try root.state.session_rt.snapshotImageCatalog(self.alloc, &.{});
        defer types.freeImageAttachmentSlice(self.alloc, catalog);
        var next_image_id = (try @import("../images/image_attachments.zig").calculate_next_image_id(catalog)).next_id;
        root.sink_mutex.lockUncancelable(io_mod.getIo());
        const checkpoint_next = checkpoint: {
            defer root.sink_mutex.unlock(io_mod.getIo());
            if (root.checkpoint) |checkpoint| break :checkpoint (try @import("../images/image_attachments.zig").calculate_next_image_id(checkpoint.user.images)).next_id;
            break :checkpoint @as(usize, 1);
        };
        next_image_id = @max(next_image_id, checkpoint_next);
        for (root.rich_steering.items) |queued| next_image_id = @max(next_image_id, (try @import("../images/image_attachments.zig").calculate_next_image_id(queued.input.images)).next_id);
        var out = std.Io.Writer.Allocating.init(self.alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"sessionId\":");
        try @import("../shared/jsonrpc.zig").writeJsonStr(root.state.session_id, &out.writer);
        try out.writer.writeAll(",\"prompt\":");
        try out.writer.writeAll(blocks);
        try out.writer.writeByte('}');
        const storage = self.binding.?.canonical_session orelse &root.state;
        var input = try @import("engine/prompt.zig").capturePromptInput(self.alloc, storage, out.written(), next_image_id);
        errdefer input.deinit(self.alloc);
        try @import("engine/prompt.zig").applyDraftImageText(self.alloc, &input, draft);
        if (input.continue_recovery or input.text.len == 0) return error.InvalidPrompt;
        const owned_id = try self.alloc.dupe(u8, presentation_id);
        return .{ .root = root, .input = input, .presentation_id = owned_id, .follow_up = follow_up };
    }

    pub fn steer(self: *Runtime, turn: types.UserTurn) !u64 {
        var prepared = try self.prepareSteer(turn, false);
        defer prepared.deinit();
        return prepared.commit(null);
    }

    pub fn prepareSteer(self: *Runtime, turn: types.UserTurn, follow_up: bool) !PreparedSteer {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        errdefer self.coordinator.mutex.unlock(io_mod.getIo());
        const root = self.foregroundLocked() orelse return error.TurnNotRunning;
        if (!root.owner.state.live() or root.state.cancel_flag.load(.acquire)) return error.TurnNotRunning;
        root.steering_boundary_mutex.lockUncancelable(io_mod.getIo());
        errdefer root.steering_boundary_mutex.unlock(io_mod.getIo());
        if (root.next_steering_sequence == std.math.maxInt(u64)) return error.SteeringSequenceExhausted;
        var presented = turn;
        presented.root_turn_id = root.owner.id;
        const queue = if (follow_up) &root.follow_up else &root.state.steering;
        return .{ .runtime = self, .root = root, .queued = try queue.prepare(self.alloc, presented) };
    }

    pub fn hasPendingReports(self: *Runtime) !bool {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        if (self.coordinator.stopping) return false;
        return if (self.store) |*store| store.hasPendingResults() else false;
    }

    /// Raw ACP prompt blocks are owned by the session, not the connection.
    pub fn enqueueFollowUp(self: *Runtime, request: FollowUp) !void {
        var prepared = try self.prepareFollowUp(request);
        defer prepared.deinit();
        prepared.commit();
    }

    pub fn prepareFollowUp(self: *Runtime, request: FollowUp) !PreparedFollowUp {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        errdefer self.coordinator.mutex.unlock(io_mod.getIo());
        if (self.coordinator.stopping) return error.RootTurnsStopping;
        var copy = try request.dupe(self.alloc);
        errdefer copy.deinit(self.alloc);
        try self.follow_ups.ensureUnusedCapacity(self.alloc, 1);
        return .{ .runtime = self, .value = copy };
    }

    /// Caller holds coordinator.mutex through the durable restore transaction.
    pub fn snapshotFollowUpsLocked(self: *Runtime, alloc: Allocator) ![]FollowUp {
        if (self.follow_ups.items.len == 0) return &.{};
        const values = try alloc.alloc(FollowUp, self.follow_ups.items.len);
        errdefer alloc.free(values);
        var copied: usize = 0;
        errdefer for (values[0..copied]) |*value| value.deinit(alloc);
        for (self.follow_ups.items, values) |value, *copy| {
            copy.* = try value.dupe(alloc);
            copied += 1;
        }
        return values;
    }

    /// Queue mutation only. The restoring owner notifies presentation after unlock.
    pub fn discardRestoredFollowUpsLocked(self: *Runtime, ids: []const []const u8) void {
        for (ids) |id| {
            var removed: ?FollowUp = for (self.follow_ups.items, 0..) |value, index| {
                const actual = value.presentation_id orelse continue;
                if (!std.mem.eql(u8, actual, id)) continue;
                break self.follow_ups.orderedRemove(index);
            } else null;
            if (removed != null) self.changed();
            if (removed) |*value| {
                value.deinit(self.alloc);
            }
        }
    }

    /// Caller owns the queue record. A live foreground keeps it queued.
    pub fn takeFollowUp(self: *Runtime, alloc: Allocator) !?FollowUp {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        if (self.coordinator.stopping or self.coordinator.foregroundId() != null or self.follow_ups.items.len == 0) return null;
        if (alloc.ptr == self.alloc.ptr and alloc.vtable == self.alloc.vtable) {
            const blocks = self.follow_ups.orderedRemove(0);
            self.changed();
            return blocks;
        }
        const copy = try self.follow_ups.items[0].dupe(alloc);
        var removed = self.follow_ups.orderedRemove(0);
        removed.deinit(self.alloc);
        self.changed();
        return copy;
    }

    /// Returns an unsubmitted queue head without reordering later prompts.
    /// Ownership transfers only on success; buffers use this runtime's allocator.
    pub fn returnFollowUp(self: *Runtime, request: FollowUp) !void {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        try self.follow_ups.insert(self.alloc, 0, request);
        self.changed();
    }

    pub fn cancelBackground(self: *Runtime, id: u64) bool {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        for (self.roots.items) |root| {
            if (!root.current() or root.owner.id != id or root.owner.state != .background_running) continue;
            root.recordStopReasonLocked(.cancel);
            root.state.cancel_flag.store(true, .release);
            root.owner.worker.requestShutdown();
            self.changed();
            return true;
        }
        return false;
    }

    pub fn cancelForeground(self: *Runtime) bool {
        return self.cancelRoot(self.coordinator.foregroundId() orelse return false);
    }

    /// Main's single Esc while the foreground turn waits for connectivity:
    /// park it with its recovery checkpoint instead of cancelling it.
    pub fn pauseForegroundRecovery(self: *Runtime) bool {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        const root = self.foregroundLocked() orelse return false;
        if (!root.current() or !root.owner.state.live() or root.state.cancel_flag.load(.acquire)) return false;
        if (!root.owner.worker.isConnectivityWaitActive()) return false;
        root.owner.worker.requestRecoveryPause();
        return true;
    }

    /// Escape settles only the root that still owns the foreground decision.
    pub fn cancelForegroundInteraction(self: *Runtime, root_id: u64) bool {
        var released = false;
        defer if (released) self.foregroundReleased(root_id);
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        if (self.coordinator.foregroundId() != root_id) return false;
        for (self.roots.items) |root| {
            if (!root.current() or root.owner.id != root_id or !root.owner.state.live()) continue;
            root.recordStopReasonLocked(.cancel);
            root.state.cancel_flag.store(true, .release);
            root.owner.worker.requestInteractiveCancel();
            released = true;
            self.changed();
            return true;
        }
        return false;
    }

    pub fn cancelRoot(self: *Runtime, root_id: u64) bool {
        var released: ?u64 = null;
        defer if (released) |id| self.foregroundReleased(id);
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        for (self.roots.items) |root| {
            if (!root.current() or root.owner.id != root_id or !root.owner.state.live()) continue;
            root.recordStopReasonLocked(.cancel);
            root.state.cancel_flag.store(true, .release);
            if (self.coordinator.foregroundId() == root_id) {
                root.owner.worker.requestInteractiveCancel();
                released = root_id;
            } else root.owner.worker.requestShutdown();
            self.changed();
            return true;
        }
        return false;
    }

    pub fn cancelChild(self: *Runtime, child_id: []const u8) !void {
        const host = self.binding.?.subagent_host orelse return error.TurnNotRunning;
        var registry = try host.managed.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        const child = registry.findById(child_id) orelse return error.TurnNotRunning;
        const active = child.active orelse return error.TurnNotRunning;
        try host.cancelChild(active.root_turn_id, child.id, active.id);
    }

    pub fn complete(self: *Runtime, root: *Root, result: Result) !void {
        if (result.outcome.live()) return error.InvalidBackgroundTurnState;
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        try self.coordinator.stageReply(self.alloc, root.owner, result.reply);
        const paths = try self.alloc.alloc([]u8, result.changed_files.len);
        var owns_paths = true;
        errdefer if (owns_paths) self.alloc.free(paths);
        var filled: usize = 0;
        errdefer if (owns_paths) for (paths[0..filled]) |path| self.alloc.free(path);
        for (paths, result.changed_files) |*destination, source| {
            destination.* = try self.alloc.dupe(u8, source);
            filled += 1;
        }
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        for (root.owner.changed_files) |path| self.alloc.free(path);
        self.alloc.free(root.owner.changed_files);
        root.owner.changed_files = paths;
        owns_paths = false;
        self.coordinator.mutex.unlock(io_mod.getIo());
        // Owner now retains paths even when durable completion fails.
        try self.coordinator.complete(root.owner, result.outcome, self, persistResult);
        self.changed();
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        const binding = self.binding.?;
        binding.write_mutex.lockUncancelable(io_mod.getIo());
        defer binding.write_mutex.unlock(io_mod.getIo());
        const retained = if (root.stream == null) root.checkpoint else null;
        try self.store.?.releaseUndelivered(root.owner.id, retained);
    }

    fn persistResult(raw: *anyopaque, owner: *coordinator_mod.Owner, state: coordinator_mod.State) !void {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        try self.store.?.finish(owner.id, switch (state) {
            .completed => .completed,
            .cancelled => .cancelled,
            .interrupted => .interrupted,
            .failed => .failed,
            else => unreachable,
        }, owner.final_reply, owner.changed_files);
    }

    pub fn liveness(self: *Runtime) Liveness {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        var result = Liveness{ .queued = self.follow_ups.items.len };
        for (self.roots.items) |root| {
            if (!root.current()) continue;
            root.follow_up.mutex.lockUncancelable(io_mod.getIo());
            result.queued += root.follow_up.messages.items.len;
            root.follow_up.mutex.unlock(io_mod.getIo());
            for (root.rich_steering.items) |queued| if (queued.follow_up) {
                result.queued += 1;
            };
            switch (root.owner.state) {
                .admitted, .foreground_running => result.foreground += 1,
                .background_running => result.background += 1,
                else => {},
            }
        }
        return result;
    }

    pub fn snapshot(self: *Runtime, alloc: Allocator) !Snapshot {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        // Cooperative and storage-degraded hosts have no durable root list.
        const store = if (self.store) |*value| value else return .{ .arena = arena, .rows = &.{} };
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        var stored = try store.list(alloc);
        defer stored.deinit();
        const rows = try arena.allocator().alloc(Row, stored.turns.len);
        for (stored.turns, rows) |turn, *row| {
            // The durable background record does not store the start time.
            var started_at_ms: ?i64 = null;
            var pending_interactions: usize = 0;
            var cancel_requested = false;
            for (self.roots.items) |root| if (root.current() and root.owner.id == turn.turn_id) {
                started_at_ms = root.started_at_ms;
                pending_interactions = root.pending_interactions.load(.acquire);
                cancel_requested = root.state.cancel_flag.load(.acquire);
                break;
            };
            row.* = .{ .turn_id = turn.turn_id, .title = try arena.allocator().dupe(u8, turn.request), .state = @tagName(turn.state), .started_at_ms = started_at_ms, .pending_interactions = pending_interactions, .cancel_requested = cancel_requested, .reported = if (turn.attachment) |attachment| attachment.delivered else false };
        }
        return .{ .arena = arena, .rows = rows };
    }

    pub fn hasSnapshotRow(self: *Runtime, id: u64) bool {
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        const store = if (self.store) |*value| value else return false;
        return store.contains(id);
    }

    pub fn snapshotDetail(self: *Runtime, alloc: Allocator, id: u64) !?coordinator_mod.BackgroundTurnDetail {
        if (try self.coordinator.snapshotDetail(alloc, id)) |value| {
            var detail = value;
            errdefer detail.deinit(alloc);
            self.coordinator.mutex.lockUncancelable(io_mod.getIo());
            defer self.coordinator.mutex.unlock(io_mod.getIo());
            detail.capability = try self.store.?.openDetailCapability(alloc);
            // On settlement the event tail drops committed conversation data.
            // Rebuild it from the root's own log, retaining any live-only notices.
            if (detail.needs_rebuild and !detail.turn.state.live()) {
                detail.history = try self.store.?.loadHistory(id, alloc);
            }
            for (self.roots.items) |root| {
                if (!root.current() or root.owner.id != id) continue;
                const paths = try root.committed_files.workspaceRelativeSnapshot(alloc, root.state.workspace_root);
                for (detail.turn.changed_files) |path| alloc.free(path);
                alloc.free(detail.turn.changed_files);
                detail.turn.changed_files = paths;
                break;
            }
            return detail;
        }
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        var stored = self.store.?.loadDetail(id, alloc) catch |err| switch (err) {
            error.BackgroundTurnNotFound => return null,
            else => return err,
        };
        defer stored.deinit();
        const record = stored.snapshot.turns[0];
        var row = coordinator_mod.BackgroundTurnSnapshot{
            .id = id,
            .request = try alloc.dupe(u8, record.request),
            .state = switch (record.state) {
                .prepared, .running => .background_running,
                .completed => .completed,
                .failed => .failed,
                .cancelled => .cancelled,
                .interrupted => .interrupted,
            },
            .final_reply = &.{},
            .changed_files = &.{},
            .host_continuation = record.host_continuation,
        };
        errdefer row.deinit(alloc);
        row.final_reply = try alloc.dupe(u8, record.final_reply);
        row.changed_files = try alloc.alloc([]u8, record.changed_files.len);
        var filled: usize = 0;
        errdefer {
            for (row.changed_files[0..filled]) |path| alloc.free(path);
            alloc.free(row.changed_files);
            row.changed_files = &.{};
        }
        for (row.changed_files, record.changed_files) |*dest, source| {
            dest.* = try alloc.dupe(u8, source);
            filled += 1;
        }
        var capability = try self.store.?.openDetailCapability(alloc);
        errdefer if (capability) |*value| value.deinit();
        const history = stored.history;
        stored.history = &.{};
        return .{ .turn = row, .history = history, .capability = capability };
    }

    pub fn requestShutdown(self: *Runtime) void {
        if (self.binding == null) return;
        var released: ?u64 = null;
        defer if (released) |id| self.foregroundReleased(id);
        self.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer self.coordinator.mutex.unlock(io_mod.getIo());
        released = self.coordinator.foregroundId();
        self.coordinator.stopping = true;
        for (self.roots.items) |root| {
            root.recordStopReasonLocked(.cancel);
            root.state.cancel_flag.store(true, .release);
            root.owner.worker.requestShutdown();
        }
    }

    pub fn join(self: *Runtime) void {
        if (self.binding) |binding| if (binding.cooperative or @import("builtin").single_threaded) {
            std.debug.assert(!self.polling);
            // Shutdown still settles admitted callbacks and publishes terminal
            // responses; cancellation prevents their provider work from starting.
            while (true) {
                const queued = for (self.roots.items) |root| {
                    if (root.current() and root.admitted and !root.execution_started) break true;
                } else false;
                if (!queued) break;
                self.poll();
            }
        };
        self.coordinator.join();
    }

    pub fn shutdown(self: *Runtime) void {
        self.requestShutdown();
        self.join();
    }

    /// The owner must drain its subagent host before this destroys contexts.
    pub fn deinit(self: *Runtime) void {
        if (self.binding == null) return;
        self.shutdown();
        var discarded = self.follow_ups;
        self.follow_ups = .empty;
        for (discarded.items) |*request| {
            if (request.presentation_id) |id| if (self.followup_discarded_fn) |callback| callback(self.followup_discarded_context.?, id);
            request.deinit(self.alloc);
        }
        discarded.deinit(self.alloc);
        for (self.roots.items) |root| root.deinit();
        self.roots.deinit(self.alloc);
        self.coordinator.deinit(self.alloc);
        self.store.?.deinit();
        self.* = .{};
    }
};

fn containsReminders(checkpoint: session_codec.RecoveryCheckpoint, reminders: []const types.PersistedSteering) bool {
    if (reminders.len == 0) return false;
    for (reminders) |expected| {
        const present = for (checkpoint.execution.steering) |actual| {
            if (actual.host_reminder) |host| {
                if (host.kind == .background_turn_result and std.mem.eql(u8, host.id, expected.host_reminder.?.id)) break true;
            }
        } else false;
        if (!present) return false;
    }
    return true;
}

fn cloneState(alloc: Allocator, source: *session_host.State, history: []const types.HistoryTurn) !session_host.State {
    const id = try alloc.dupe(u8, source.session_id);
    errdefer alloc.free(id);
    const model = try alloc.dupe(u8, source.model);
    errdefer alloc.free(model);
    const mode = try alloc.dupe(u8, source.mode);
    errdefer alloc.free(mode);
    const workspace = try alloc.dupe(u8, source.workspace_root);
    errdefer alloc.free(workspace);
    const key = try alloc.dupe(u8, source.api_key);
    errdefer alloc.free(key);
    const account = if (source.account_id) |value| try alloc.dupe(u8, value) else null;
    errdefer if (account) |value| alloc.free(value);
    var rules = try types.dupePermissionRuleSet(alloc, source.permission_rules);
    errdefer rules.deinit(alloc);
    const grants = try types.dupePermissionGrantSlice(alloc, source.session_grants);
    errdefer types.freePermissionGrantSlice(alloc, grants);
    var session: session_mod.SessionRuntime = .{};
    errdefer session.deinit(alloc);
    var saved_permissions = try source.session_rt.snapshotPermissionState(alloc);
    defer saved_permissions.deinit(alloc);
    try session.restoreWithPermissionState(alloc, source.session_rt.languageSnapshot(), history, saved_permissions);
    session.usage.resetFresh(alloc);
    session.unversioned_history_len = @min(source.session_rt.unversioned_history_len, history.len);
    session.has_stale_shell_handles = source.session_rt.has_stale_shell_handles;
    session.agent.request_token_calibration = source.session_rt.agent.request_token_calibration;
    try source.session_rt.agent.copyPendingHostRemindersTo(&session.agent);
    return .{
        .session_id = id,
        .model = model,
        .provider = source.provider,
        .mode = mode,
        .workspace_root = workspace,
        .api_key = key,
        .credential_source = source.credential_source,
        .account_id = account,
        .agent_step_limit = source.agent_step_limit,
        .max_tool_result_bytes = source.max_tool_result_bytes,
        .fast_mode = source.fast_mode,
        .effort = source.effort,
        .permission_mode = source.permission_mode,
        .permission_rules = rules,
        .session_grants = grants,
        .session_rt = session,
        .mcp = source.mcp,
        .mcp_source = source.mcp_source,
        .interaction_broker = source.interaction_broker,
        .computer_runtime = source.computer_runtime,
        .cancel_flag = .init(false),
        .pending_prompt_id = null,
    };
}

fn deinitPreparedState(alloc: Allocator, state: *session_host.State) void {
    state.session_rt.deinit(alloc);
    state.permission_rules.deinit(alloc);
    types.freePermissionGrantSlice(alloc, state.session_grants);
    alloc.free(state.session_id);
    alloc.free(state.model);
    alloc.free(state.mode);
    alloc.free(state.workspace_root);
    alloc.free(state.api_key);
    if (state.account_id) |account| alloc.free(account);
}

const TestRun = struct {
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    destroyed: bool = false,
    inherited_environment: bool = false,
    attributed: bool = false,
    outcome: coordinator_mod.State = .completed,

    fn run(raw: *anyopaque, root: *Root) !Result {
        const self: *TestRun = @ptrCast(@alignCast(raw));
        const expected_home = @import("../config/test_config.zig").get().background_test;
        const actual_home = io_mod.getenv("HOME");
        self.inherited_environment = expected_home != null and actual_home != null and
            std.mem.eql(u8, actual_home.?, expected_home.?);
        self.attributed = std.mem.eql(u8, root.telemetry_context.session_id.?, root.state.session_id) and root.telemetry_context.turn_id == root.owner.id;
        self.entered.set(io_mod.getIo());
        self.release.waitUncancelable(io_mod.getIo());
        return .{ .outcome = self.outcome, .reply = "settled root", .changed_files = &.{"changed.zig"} };
    }

    fn destroy(raw: *anyopaque) void {
        const self: *TestRun = @ptrCast(@alignCast(raw));
        self.destroyed = true;
    }
};

fn testState() session_host.State {
    return .{
        .session_id = @constCast("host-background-test"),
        .model = @constCast("test/model"),
        .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"),
        .mode = "code",
        .workspace_root = "/tmp/host-background-test",
        .api_key = "test-key",
        .agent_step_limit = 3,
        .max_tool_result_bytes = 4096,
        .fast_mode = false,
        .effort = types.ReasoningEffort.literal("high"),
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{},
        .cancel_flag = .init(false),
        .pending_prompt_id = null,
    };
}

test "host background service detaches real roots and keeps cancellation steering and queues targeted" {
    const alloc = std.testing.allocator;
    var canonical = testState();
    defer canonical.session_rt.deinit(alloc);
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    const test_config = @import("../config/test_config.zig");
    const hooks: test_config.TestConfig = .{ .background_test = "/captured-background-home" };
    test_config.setForTest(&hooks);
    defer test_config.restoreForTest();
    try environment.put("HOME", hooks.background_test.?);
    var runtime = try Runtime.init(alloc, .{
        .session_id = canonical.session_id,
        .session = &canonical.session_rt,
        .writable = null,
        .write_mutex = &canonical.session_write_mutex,
        .environment = &environment,
    });
    defer runtime.deinit();
    var first_run: TestRun = .{};
    var second_run: TestRun = .{};
    // Release before service teardown even if an assertion fails.
    defer second_run.release.set(io_mod.getIo());
    defer first_run.release.set(io_mod.getIo());
    const first = try runtime.prepare(.{ .request = "first request", .base_state = &canonical });
    try runtime.start(first, &first_run, TestRun.run, TestRun.destroy);
    first_run.entered.waitUncancelable(io_mod.getIo());
    try std.testing.expect(first_run.inherited_environment);
    try std.testing.expect(first_run.attributed);
    try std.testing.expectEqual(first.owner.id, try runtime.steer(.{ .text = @constCast("change direction"), .presentation_id = "draft-origin-1" }));
    const steering = try first.state.steering.takeAll(alloc, alloc, false);
    defer {
        for (steering) |turn| types.freeUserTurn(alloc, turn);
        alloc.free(steering);
    }
    try std.testing.expectEqualStrings("change direction", steering[0].text);
    try std.testing.expectEqualStrings("draft-origin-1", steering[0].presentation_id.?);
    try runtime.enqueueFollowUp(.{ .blocks = "[{\"type\":\"text\",\"text\":\"next\"}]", .presentation_id = "draft-origin-2" });
    try std.testing.expect(try runtime.takeFollowUp(alloc) == null);
    try first.recordEvent(.{ .semantic_notice = .{ .topic = "system", .tone = .information, .body = .{ .literal = "background detail" } } });
    try std.testing.expectEqual(@as(?u64, first.owner.id), try runtime.detach());
    try std.testing.expect(runtime.foreground() == null);
    var detail = (try runtime.snapshotDetail(alloc, first.owner.id)).?;
    defer detail.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), detail.events.len);
    try std.testing.expectEqualStrings("background detail", detail.events[0].event.semantic_notice.body.literal);
    const second = try runtime.prepare(.{ .request = "second request", .base_state = &canonical });
    try runtime.start(second, &second_run, TestRun.run, TestRun.destroy);
    second_run.entered.waitUncancelable(io_mod.getIo());
    const live = runtime.liveness();
    try std.testing.expectEqual(@as(usize, 1), live.foreground);
    try std.testing.expectEqual(@as(usize, 1), live.background);
    try std.testing.expectEqual(@as(usize, 1), live.queued);
    try std.testing.expect(runtime.cancelBackground(first.owner.id));
    try std.testing.expect(first.state.cancel_flag.load(.acquire));
    try std.testing.expect(!second.state.cancel_flag.load(.acquire));
    try std.testing.expect(!runtime.cancelBackground(second.owner.id));
    first_run.release.set(io_mod.getIo());
    second_run.release.set(io_mod.getIo());
    runtime.join();
    try std.testing.expectEqual(coordinator_mod.State.cancelled, first.owner.state);
    try std.testing.expectEqual(coordinator_mod.State.completed, second.owner.state);
    var follow_up = (try runtime.takeFollowUp(alloc)).?;
    defer follow_up.deinit(alloc);
    try std.testing.expectEqualStrings("[{\"type\":\"text\",\"text\":\"next\"}]", follow_up.blocks);
    try std.testing.expectEqualStrings("draft-origin-2", follow_up.presentation_id.?);
    var snapshot = try runtime.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(usize, 1), snapshot.rows.len);
    try std.testing.expectEqualStrings("cancelled", snapshot.rows[0].state);
    try std.testing.expect(!runtime.liveness().active());
    try std.testing.expect(!first_run.destroyed);
    runtime.deinit();
    try std.testing.expect(first_run.destroyed and second_run.destroyed);
}

test "host background durable handoff retains writer authority grants and frozen admission" {
    try @import("test_tier").requireSlow();
    const log = @import("../session/session_log.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "home", io_mod.private_dir_permissions);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
    defer alloc.free(home);
    var store_root = try log.Root.initFromHome(alloc, home, .writable);
    defer store_root.deinit(alloc);
    var writable = try store_root.startConversationSession(alloc, .{
        .id = @constCast("host-background-test"),
        .origin_workspace_root = @constCast("/tmp/host-background-test"),
        .workspace_root = @constCast("/tmp/host-background-test"),
        .created_at_ms = 10,
        .updated_at_ms = 10,
        .conversation_language = session_mod.ConversationLanguage.literal("en"),
        .preferences = .{ .model = @constCast("test/model"), .effort = types.ReasoningEffort.literal("high"), .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    }, .{});
    defer writable.deinit(alloc);
    var canonical = testState();
    defer canonical.session_rt.deinit(alloc);
    try canonical.retainGrant(alloc, "run_command", "git status");
    defer types.freePermissionGrantSlice(alloc, canonical.session_grants);
    var runtime = try Runtime.init(alloc, .{
        .session_id = canonical.session_id,
        .session = &canonical.session_rt,
        .writable = &writable,
        .write_mutex = &canonical.session_write_mutex,
    });
    defer runtime.deinit();
    var run: TestRun = .{};
    defer run.release.set(io_mod.getIo());
    const root = try runtime.prepare(.{ .request = "detached request", .base_state = &canonical });
    try runtime.start(root, &run, TestRun.run, TestRun.destroy);
    run.entered.waitUncancelable(io_mod.getIo());
    const writer_handle = writable.log.writer_lock.?.file.handle;
    try root.rememberChangedFile("/tmp/host-background-test/before-handoff.zig");
    try root.setRecoveryCheckpoint(.{
        .turn_id = root.owner.id,
        .user = .{ .text = @constCast("detached request") },
        .assistant_source = @constCast("partial answer"),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    });
    try std.testing.expectEqual(@as(?u64, root.owner.id), try runtime.detach());
    try root.rememberChangedFile("/tmp/host-background-test/after-handoff.zig");
    var running_detail = (try runtime.snapshotDetail(alloc, root.owner.id)).?;
    defer running_detail.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), running_detail.turn.changed_files.len);
    try std.testing.expectEqualStrings("after-handoff.zig", running_detail.turn.changed_files[0]);
    try std.testing.expectEqualStrings("before-handoff.zig", running_detail.turn.changed_files[1]);
    try std.testing.expectEqual(writer_handle, writable.log.writer_lock.?.file.handle);
    try std.testing.expect(writable.state.recovery_checkpoint == null);
    try std.testing.expectEqualStrings("git status", root.state.session_grants[0].target_path);
    try std.testing.expect(root.state.session_grants.ptr != canonical.session_grants.ptr);
    try std.testing.expectError(error.SessionBusy, store_root.resumeForWrite(alloc, canonical.session_id, .{}));
    const turn = try session_mod.makeAssistantTurn(alloc, "detached request", "detached answer");
    defer types.freeHistoryTurn(alloc, turn);
    try root.appendHistoryTurn(turn);
    try std.testing.expectEqual(@as(usize, 0), canonical.session_rt.agent.history.items.len);
    try std.testing.expectEqual(@as(usize, 1), root.state.session_rt.agent.history.items.len);
    run.release.set(io_mod.getIo());
    runtime.join();
    var snapshot = try runtime.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqualStrings("completed", snapshot.rows[0].state);
    var detail = (try runtime.snapshotDetail(alloc, root.owner.id)).?;
    defer detail.deinit(alloc);
    try std.testing.expect(detail.capability != null);
    try writable.requireWritable();
    var paused_run = TestRun{ .outcome = .interrupted };
    defer paused_run.release.set(io_mod.getIo());
    const paused = try runtime.prepare(.{ .request = "paused request", .base_state = &canonical });
    try runtime.start(paused, &paused_run, TestRun.run, TestRun.destroy);
    paused_run.entered.waitUncancelable(io_mod.getIo());
    try paused.setRecoveryCheckpoint(.{
        .turn_id = paused.owner.id,
        .user = .{ .text = @constCast("paused request") },
        .assistant_source = @constCast("paused answer"),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = @import("../config/model_provider.zig").ProviderId.boundForTest("local"), .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    });
    paused_run.release.set(io_mod.getIo());
    runtime.join();
    const resumed = try runtime.prepare(.{ .request = "", .base_state = &canonical, .continue_recovery = true });
    try std.testing.expectEqual(paused.owner.id, resumed.owner.id);
    try std.testing.expect(resumed.owner == paused.owner);
    try std.testing.expectEqualStrings("paused answer", resumed.checkpoint.?.assistant_source);
    var resumed_run: TestRun = .{};
    defer resumed_run.release.set(io_mod.getIo());
    try runtime.start(resumed, &resumed_run, TestRun.run, TestRun.destroy);
    resumed_run.entered.waitUncancelable(io_mod.getIo());
    try std.testing.expectEqual(@as(usize, 1), runtime.liveness().foreground);
    try resumed.clearRecoveryCheckpoint();
    resumed_run.release.set(io_mod.getIo());
    runtime.join();
    try std.testing.expectEqual(coordinator_mod.State.completed, resumed.owner.state);
    try std.testing.expect(!runtime.liveness().active());
}

test "host background restored completed rows omit an unknown start time" {
    const alloc = std.testing.allocator;
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const log = @import("../session/session_log.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var store_root = try log.Root.initFromHome(alloc, home, .writable);
    defer store_root.deinit(alloc);
    var canonical = testState();
    defer canonical.session_rt.deinit(alloc);
    const id = saved: {
        var writable = try store_root.startConversationSession(alloc, .{
            .id = canonical.session_id,
            .origin_workspace_root = @constCast(home),
            .workspace_root = @constCast(home),
            .created_at_ms = 10,
            .updated_at_ms = 10,
            .conversation_language = session_mod.ConversationLanguage.literal("en"),
            .preferences = .{ .model = @constCast("test/model"), .effort = types.ReasoningEffort.literal("high"), .fast_mode = false },
            .history = &.{},
            .total_input_tokens = 0,
            .total_output_tokens = 0,
        }, .{});
        defer writable.deinit(alloc);
        var store = try background_store.Store.init(alloc, &writable, canonical.session_id);
        defer store.deinit();
        var base = try store.captureAdmission(&.{});
        defer base.deinit(alloc);
        const id = try store.nextTurnId();
        _ = try store.detach(id, "saved background request", &base, null, &.{}, .{});
        try store.finish(id, .completed, "saved reply", &.{});
        break :saved id;
    };
    var writable = try store_root.resumeForWrite(alloc, canonical.session_id, .{});
    defer writable.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{
        .session_id = canonical.session_id,
        .session = &canonical.session_rt,
        .writable = &writable,
        .write_mutex = &canonical.session_write_mutex,
    });
    defer runtime.deinit();
    var snapshot = try runtime.snapshot(alloc);
    defer snapshot.deinit();
    try std.testing.expectEqual(@as(usize, 1), snapshot.rows.len);
    try std.testing.expectEqual(id, snapshot.rows[0].turn_id);
    try std.testing.expectEqualStrings("completed", snapshot.rows[0].state);
    try std.testing.expectEqual(@as(?i64, null), snapshot.rows[0].started_at_ms);
}

test "followup callbacks reenter outside authority locks and restore removes exact ids" {
    const alloc = std.testing.allocator;
    var canonical = testState();
    defer canonical.session_rt.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{
        .session_id = canonical.session_id,
        .session = &canonical.session_rt,
        .writable = null,
        .write_mutex = &canonical.session_write_mutex,
    });
    defer runtime.deinit();
    const Capture = struct {
        runtime: *Runtime,
        count: usize = 0,
        saw_empty: bool = false,
        fn discarded(raw: *anyopaque, id: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const state = self.runtime.liveness();
            self.saw_empty = state.queued == 0;
            std.testing.expectEqualStrings("draft-origin-2", id) catch unreachable;
            self.count += 1;
        }
    };
    var capture: Capture = .{ .runtime = &runtime };
    runtime.followup_discarded_context = &capture;
    runtime.followup_discarded_fn = Capture.discarded;
    var aborted = try runtime.prepareFollowUp(.{ .blocks = "same", .presentation_id = "draft-origin-0" });
    aborted.deinit();
    try std.testing.expectEqual(@as(usize, 0), runtime.liveness().queued);
    var admitted = try runtime.prepareFollowUp(.{ .blocks = "same", .presentation_id = "draft-origin-1" });
    admitted.commit();
    admitted.deinit();
    try runtime.enqueueFollowUp(.{ .blocks = "same", .presentation_id = "draft-origin-2" });
    const snapshot = snapshot: {
        runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer runtime.coordinator.mutex.unlock(io_mod.getIo());
        break :snapshot try runtime.snapshotFollowUpsLocked(alloc);
    };
    defer {
        for (snapshot) |*value| value.deinit(alloc);
        alloc.free(snapshot);
    }
    try std.testing.expectEqual(@as(usize, 2), snapshot.len);
    try std.testing.expectEqualStrings("draft-origin-1", snapshot[0].presentation_id.?);
    try std.testing.expectEqualStrings("draft-origin-2", snapshot[1].presentation_id.?);
    runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
    runtime.discardRestoredFollowUpsLocked(&.{"draft-origin-1"});
    runtime.coordinator.mutex.unlock(io_mod.getIo());
    try std.testing.expectEqual(@as(usize, 0), capture.count);
    try std.testing.expectEqual(@as(usize, 1), runtime.liveness().queued);
    runtime.deinit();
    try std.testing.expectEqual(@as(usize, 1), capture.count);
    try std.testing.expect(capture.saw_empty);
}

test "host background followup failure returns the owned head without reordering" {
    const alloc = std.testing.allocator;
    var canonical = testState();
    defer canonical.session_rt.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{
        .session_id = canonical.session_id,
        .session = &canonical.session_rt,
        .writable = null,
        .write_mutex = &canonical.session_write_mutex,
    });
    defer runtime.deinit();
    const before = runtime.revision();
    try runtime.enqueueFollowUp(.{ .blocks = "first", .presentation_id = "draft-origin-1" });
    try runtime.enqueueFollowUp(.{ .blocks = "second", .presentation_id = "draft-origin-2" });
    const head = (try runtime.takeFollowUp(alloc)).?;
    try runtime.returnFollowUp(head);
    var first = (try runtime.takeFollowUp(alloc)).?;
    defer first.deinit(alloc);
    try std.testing.expect(first.blocks.ptr == head.blocks.ptr);
    try std.testing.expect(first.presentation_id.?.ptr == head.presentation_id.?.ptr);
    try std.testing.expectEqualStrings("first", first.blocks);
    try std.testing.expectEqualStrings("draft-origin-1", first.presentation_id.?);
    var second = (try runtime.takeFollowUp(alloc)).?;
    defer second.deinit(alloc);
    try std.testing.expectEqualStrings("second", second.blocks);
    try std.testing.expectEqualStrings("draft-origin-2", second.presentation_id.?);
    try std.testing.expect(runtime.revision() > before);
    try std.testing.expect(!runtime.liveness().active());
}

test "cooperative roots remain queued until poll and retain steering cancellation and ownership" {
    const alloc = std.testing.allocator;
    const Run = struct {
        calls: usize = 0,
        destroyed: bool = false,
        saw_steering: bool = false,
        saw_cancel: bool = false,
        fn run(raw: *anyopaque, root: *Root) !Result {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            // A provider/UI pulse cannot recursively enter the same executor.
            root.runtime.poll();
            const messages = try root.state.steering.takeAll(root.runtime.alloc, root.runtime.alloc, false);
            defer {
                for (messages) |turn| types.freeUserTurn(root.runtime.alloc, turn);
                root.runtime.alloc.free(messages);
            }
            self.saw_steering = messages.len == 1 and std.mem.eql(u8, messages[0].text, "adjust direction");
            self.saw_cancel = root.state.cancel_flag.load(.acquire);
            return .{ .outcome = if (self.saw_cancel) .cancelled else .completed, .reply = "cooperative result" };
        }
        fn destroy(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.destroyed = true;
        }
    };
    var canonical = testState();
    defer canonical.session_rt.deinit(alloc);
    var runtime = try Runtime.init(alloc, .{ .session_id = canonical.session_id, .session = &canonical.session_rt, .writable = null, .write_mutex = &canonical.session_write_mutex, .cooperative = true });
    defer runtime.deinit();
    var run: Run = .{};
    const root = try runtime.prepare(.{ .request = "cooperative prompt", .base_state = &canonical });
    try runtime.start(root, &run, Run.run, Run.destroy);
    try std.testing.expectEqual(@as(usize, 0), run.calls);
    try std.testing.expect(!root.owner.hasThread());
    _ = try runtime.steer(.{ .text = @constCast("adjust direction") });
    runtime.poll();
    try std.testing.expectEqual(@as(usize, 1), run.calls);
    try std.testing.expect(run.saw_steering);
    try std.testing.expect(root.owner.thread_finished.load(.acquire));
    try std.testing.expectEqual(coordinator_mod.State.completed, root.owner.state);
    runtime.poll();
    try std.testing.expectEqual(@as(usize, 1), run.calls);
    try std.testing.expect(!run.destroyed);
    var cancelled: Run = .{};
    const queued = try runtime.prepare(.{ .request = "cancel before execution", .base_state = &canonical });
    try runtime.start(queued, &cancelled, Run.run, Run.destroy);
    runtime.shutdown();
    try std.testing.expect(cancelled.saw_cancel);
    try std.testing.expectEqual(@as(usize, 1), cancelled.calls);
    try std.testing.expectEqual(coordinator_mod.State.cancelled, queued.owner.state);
    runtime.deinit();
    try std.testing.expect(run.destroyed and cancelled.destroyed);
}

test "root checkpoint finalization failure remains failed while user cancellation remains cancelled" {
    const alloc = std.testing.allocator;
    const Run = struct {
        persistence_failure: bool,
        destroyed: bool = false,

        fn run(raw: *anyopaque, root: *Root) !Result {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.persistence_failure) {
                const original_alloc = root.runtime.alloc;
                var failing = std.testing.FailingAllocator.init(original_alloc, .{ .fail_index = 0 });
                root.runtime.alloc = failing.allocator();
                defer root.runtime.alloc = original_alloc;
                try root.setRecoveryCheckpoint(root.checkpoint.?);
                return error.TestExpectedCheckpointFailure;
            }
            _ = root.runtime.cancelForeground();
            return error.Aborted;
        }

        fn destroy(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.destroyed = true;
        }
    };
    for ([_]bool{ true, false }) |persistence_failure| {
        var canonical = testState();
        defer canonical.session_rt.deinit(alloc);
        var runtime = try Runtime.init(alloc, .{ .session_id = canonical.session_id, .session = &canonical.session_rt, .writable = null, .write_mutex = &canonical.session_write_mutex, .cooperative = true });
        defer runtime.deinit();
        var run: Run = .{ .persistence_failure = persistence_failure };
        const root = try runtime.prepare(.{ .request = "root outcome regression", .base_state = &canonical });
        try runtime.start(root, &run, Run.run, Run.destroy);
        runtime.poll();
        try std.testing.expect(root.state.cancel_flag.load(.acquire));
        try std.testing.expectEqual(@as(?anyerror, if (persistence_failure) error.OutOfMemory else error.Aborted), root.failure);
        try std.testing.expectEqual(if (persistence_failure) coordinator_mod.State.failed else coordinator_mod.State.cancelled, root.owner.state);
        try std.testing.expectEqual(persistence_failure, root.owner.worker.interactiveAdmissionSnapshot() == .finalization_failed);
        runtime.deinit();
        try std.testing.expect(run.destroyed);
    }
}
