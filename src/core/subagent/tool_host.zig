const std = @import("std");
const test_tier = @import("test_tier");
const i18n = @import("../i18n/i18n.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const approval_registry = @import("approval_registry.zig");
const authority = @import("authority.zig");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const execution = @import("execution.zig");
const managed_owner = @import("managed_owner.zig");
const live_metrics = @import("live_metrics.zig");
const detail_view = @import("detail_view.zig");
const text_utils = @import("../shared/text_utils.zig");
const progress_graph = @import("../progress/progress_graph.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const model_contract = @import("model_contract.zig");
const otel = @import("../telemetry/telemetry.zig");
const session_child_store = @import("../session/session_child_store.zig");
const io_mod = @import("../shared/io.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const model_provider = @import("../config/model_provider.zig");
const permissions = @import("../permissions/permissions.zig");
const session = @import("../session/session.zig");
const session_codec = @import("../session/session_codec.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const session_store = @import("../session/session_store.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const types = @import("../shared/types.zig");
const control_runtime = @import("control_runtime.zig");
const resource_contract = @import("resource_contract.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");

const Allocator = std.mem.Allocator;
/// Bounds how long a parent wait takes to observe cancellation or steering,
/// and how long the polling loops take to see a child change. The terminal
/// result wait also wakes on child state changes. Status publishing is rate
/// limited separately, so a short pulse only adds cheap wakeups.
const terminal_wait_pulse_ms: u64 = 20;
const user_cancelled_result = "The user cancelled this subagent before it finished. Its task is incomplete; continue with your other results and do not retry it unless the user asks.";

pub const Defaults = struct {
    provider: model_provider.ProviderId,
    model: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool = false,
    conversation_language: session.ConversationLanguage,
};

pub const ChildRunner = struct {
    context: ?*anyopaque = null,
    status_observer: ?managed_owner.StatusObserver = null,
    ui_notifications: bool = true,
    run_fn: *const fn (
        ?*anyopaque,
        *execution.TurnContext,
        domain.QueuedMessage,
        domain.AdmissionSnapshot,
        *std.atomic.Value(bool),
    ) execution.ServiceError!execution.RunOutcome = unavailableChildRun,
};

fn unavailableChildRun(
    _: ?*anyopaque,
    _: *execution.TurnContext,
    _: domain.QueuedMessage,
    _: domain.AdmissionSnapshot,
    _: *std.atomic.Value(bool),
) execution.ServiceError!execution.RunOutcome {
    return error.ProviderFailed;
}

/// Resolves a creation-time model override against the host's model catalog.
/// Returned slices are allocated from the passed allocator and must remain
/// valid for the duration of the `executeManaged` call.
pub const ModelOverrideResolver = struct {
    context: ?*anyopaque = null,
    resolve_fn: *const fn (
        ?*anyopaque,
        Allocator,
        []const u8,
    ) Allocator.Error!model_contract.ModelCatalogMatch,

    pub fn resolve(
        self: ModelOverrideResolver,
        alloc: Allocator,
        raw_model: []const u8,
    ) Allocator.Error!model_contract.ModelCatalogMatch {
        return self.resolve_fn(self.context, alloc, raw_model);
    }
};

/// Borrows the parent host's steering authority for an explicit wait. Observation
/// never consumes input; the ordinary model boundary still owns admission.
pub const ParentWaitSteering = struct {
    context: *anyopaque,
    has_pending_fn: *const fn (*anyopaque) bool,

    pub fn hasPending(self: ParentWaitSteering) bool {
        return self.has_pending_fn(self.context);
    }
};

pub const ExecuteOptions = struct {
    locale: i18n.Locale = .en,
    caller_id: []const u8,
    caller_work_id: ?[]const u8 = null,
    root_turn_id: u64 = 0,
    /// Parent execute_tool span, retained with asynchronous child work.
    telemetry_ctx: otel.Context = .{},
    invocation_id: []const u8,
    parent_permission_mode: types.PermissionMode = .full_access,
    root_user_intent_context: []const u8 = "",
    root_user_messages: []const []const u8 = &.{},
    root_user_evidence_complete: bool = false,
    defaults: Defaults,
    max_result_bytes: usize,
    timestamp_ms: i64,
    identity_epoch: u64 = 0,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    steering_worker: ?*worker_runtime.WorkerRuntime = null,
    parent_wait_steering: ?ParentWaitSteering = null,
    /// Parent live progress graph; child activity attaches under `invocation_id`.
    progress_graph: ?*progress_graph.Service = null,
    model_override_resolver: ?ModelOverrideResolver = null,
};

pub const ManagedExecutionResult = struct {
    success: bool,
    body: []u8,
};

pub const ApprovalResolveOptions = struct {
    request_id: []const u8,
    child_id: []const u8,
    root_turn_id: u64,
    work_id: []const u8,
    decision: types.ToolPermissionDecision,
    feedback: ?[]const u8 = null,
};

pub const Runtime = struct {
    alloc: Allocator,
    sessions: *session_store.Store,
    root_id: []u8,
    host_authority: authority.HostResolver,
    child_runner: ChildRunner,
    approvals: approval_registry.Registry,
    authority_resolver: authority.Resolver,
    managed: managed_owner.Owner,
    admission_mutex: std.Io.Mutex = .init,
    yielded_mutex: std.Io.Mutex = .init,
    yielded: std.ArrayList(YieldedWork) = .empty,
    /// Guards `user_cancels` only. Separate from `yielded_mutex` because
    /// result completion runs while that lock is held.
    user_cancel_mutex: std.Io.Mutex = .init,
    /// Work the user cancelled from the TUI; consumed when that work completes.
    user_cancels: std.ArrayList(UserCancel) = .empty,
    /// Observations borrow a running child's context. Removal fences all reads
    /// before its runner releases that context; no execution authority is given.
    observation_mutex: std.Io.Mutex = .init,
    observations: [child_state.max_children]?ChildObservation = @splat(null),
    child_detail_revision: std.atomic.Value(u64) = .init(0),

    pub const ChildObservation = struct {
        child_id: []const u8,
        context: *anyopaque,
        read_fn: *const fn (*anyopaque, Allocator, i18n.Locale, *std.Io.Writer) anyerror!u64,
        read_blob_fn: ?*const fn (*anyopaque, Allocator, []const u8) anyerror!?[]u8 = null,
    };

    const YieldedWork = struct { root_turn_id: u64 = 0, child_id: []u8, work_id: []u8, max_result_bytes: usize, result: ?ManagedExecutionResult = null, delivered: bool = false };
    pub const YieldedResult = struct { root_turn_id: u64, child_id: []const u8, work_id: []const u8, body: []const u8, max_result_bytes: usize, delivered: bool };
    const UserCancel = struct {
        root_turn_id: u64,
        child_id: []u8,
        work_id: []u8,

        fn deinit(self: UserCancel, alloc: Allocator) void {
            mem_utils.free(alloc, self.child_id);
            mem_utils.free(alloc, self.work_id);
        }
    };

    /// Returns a host only after abandoned child work has been recovered.
    /// Borrows the store and callback contexts until deinit.
    pub fn create(
        alloc: Allocator,
        sessions: *session_store.Store,
        root_id: []const u8,
        host_authority: authority.HostResolver,
        child_runner: ChildRunner,
    ) !*Runtime {
        try domain.validateId(root_id);
        const runtime = try alloc.create(Runtime);
        errdefer alloc.destroy(runtime);
        const owned_root = try mem_utils.dupe(alloc, root_id);
        errdefer mem_utils.free(alloc, owned_root);
        runtime.* = .{
            .alloc = alloc,
            .sessions = sessions,
            .root_id = owned_root,
            .host_authority = host_authority,
            .child_runner = child_runner,
            .approvals = undefined,
            .authority_resolver = undefined,
            .managed = undefined,
        };
        runtime.approvals = .{
            .alloc = alloc,
        };
        runtime.authority_resolver = .{
            .sessions = sessions,
            .root_id = runtime.root_id,
            .host = host_authority,
        };
        runtime.managed = runtime.managedOwnerValue();
        errdefer runtime.approvals.deinit();
        errdefer runtime.managed.deinit();
        errdefer {
            runtime.cancelYielded();
            runtime.yielded.deinit(alloc);
        }
        try runtime.managed.recoverInterrupted();
        return runtime;
    }

    pub fn deinit(self: *Runtime) void {
        self.managed.stopScheduling();
        self.cancelYielded();
        self.yielded.deinit(self.alloc);
        for (self.user_cancels.items) |item| item.deinit(self.alloc);
        self.user_cancels.deinit(self.alloc);
        self.managed.deinit();
        self.approvals.deinit();
        mem_utils.free(self.alloc, self.root_id);
        const alloc = self.alloc;
        self.* = undefined;
        alloc.destroy(self);
    }

    pub fn rebind(
        self: *Runtime,
        sessions: *session_store.Store,
        child_runner_context: ?*anyopaque,
        host_authority: authority.HostResolver,
    ) void {
        self.sessions = sessions;
        self.host_authority = host_authority;
        self.child_runner.context = child_runner_context;
        self.authority_resolver.sessions = sessions;
        self.authority_resolver.root_id = self.root_id;
        self.authority_resolver.host = host_authority;
        self.managed.sessions = sessions;
        self.managed.state_store.sessions = sessions;
        self.managed.services.context = self;
        self.managed.authority_resolver = &self.authority_resolver;
        self.managed.approvals = &self.approvals;
    }

    /// Admission fencing includes work saved before its managed slot is
    /// published. A terminal slot has already drained its borrowed context.
    pub fn hasActiveRootWork(self: *Runtime, root_turn_id: u64) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        return self.managed.hasActiveRootWork(root_turn_id);
    }

    /// Returns the saved usage of every child session of this root. Each
    /// child records its own provider calls, so parents add these to their
    /// own totals without counting a call twice. Caller frees each snapshot
    /// and the slice.
    pub fn childUsageSnapshots(
        self: *Runtime,
        alloc: Allocator,
    ) ![]session.session_usage.Snapshot {
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        var snapshots: std.ArrayList(session.session_usage.Snapshot) = .empty;
        errdefer {
            for (snapshots.items) |*snapshot| snapshot.deinit(alloc);
            snapshots.deinit(alloc);
        }
        for (registry.children) |child| {
            var snapshot = self.sessions.loadUsageCheckpoint(alloc, child.id) catch |err| switch (err) {
                // Admission saves the registry before creating the session.
                error.SessionNotFound => continue,
                else => return err,
            };
            errdefer snapshot.deinit(alloc);
            try snapshots.append(alloc, snapshot);
        }
        return snapshots.toOwnedSlice(alloc);
    }

    pub fn pendingApprovalRequest(
        self: *Runtime,
        alloc: Allocator,
    ) !?approval_registry.PendingRequest {
        return self.approvals.firstPendingRequest(alloc, self.root_id);
    }

    pub fn resolveApproval(
        self: *Runtime,
        options: ApprovalResolveOptions,
    ) approval_registry.Error!approval_registry.ResolveResult {
        return self.approvals.resolve(
            options.root_turn_id,
            options.request_id,
            options.child_id,
            options.work_id,
            options.decision,
            options.feedback,
        );
    }

    pub fn issueOperationIdentity(
        self: *Runtime,
        invocation_id: []const u8,
    ) u64 {
        _ = self;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("model");
        hash.update(&.{0});
        hash.update(invocation_id);
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        return std.mem.readInt(u64, digest[0..8], .little) | 1;
    }

    pub fn executeManaged(
        self: *Runtime,
        alloc: Allocator,
        request: *model_contract.Request,
        options: ExecuteOptions,
    ) !ManagedExecutionResult {
        self.managed.locale.store(@intFromEnum(options.locale), .monotonic);
        if (request.action() == .wait or request.action() == .cancel) {
            if (!std.mem.eql(u8, options.caller_id, self.root_id)) return self.encodeManaged(alloc, .{ .ok = false, .error_code = "caller_unavailable" });
            return switch (request.*) {
                .wait => self.waitForResult(alloc, options),
                .cancel => |input| self.cancelAgent(alloc, input.agent),
                else => unreachable,
            };
        }
        if (request.action() != .run and request.action() != .message) {
            return control_runtime.execute(self, alloc, request.*, options) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return self.encodeManaged(alloc, .{ .ok = false, .error_code = control_runtime.errorCode(err), .result = @errorName(err) });
            };
        }
        const identity_epoch = if (options.identity_epoch != 0)
            options.identity_epoch
        else
            self.issueOperationIdentity(options.invocation_id);
        const operation_id = try operationIdAlloc(
            alloc,
            options.root_turn_id,
            options.invocation_id,
            identity_epoch,
        );
        defer mem_utils.free(alloc, operation_id);

        return switch (request.*) {
            .run, .message => blk: {
                if (!std.mem.eql(u8, options.caller_id, self.root_id)) {
                    break :blk self.encodeManaged(alloc, .{
                        .ok = false,
                        .error_code = "caller_unavailable",
                    });
                }
                const resolved_model: ?[]const u8 = switch (try resolveOverrideModel(alloc, request.override(), options)) {
                    .rejected => |failure| break :blk try self.encodeManaged(alloc, failure),
                    .accepted => |model| model,
                };
                var admission_arena = std.heap.ArenaAllocator.init(self.alloc);
                defer mem_utils.deinit_arena(admission_arena);
                var queued_receipt: ?ManagedExecutionResult = null;
                defer if (queued_receipt) |queued| mem_utils.free(alloc, queued.body);
                while (true) {
                    _ = admission_arena.reset(.retain_capacity);
                    const admission_alloc = admission_arena.allocator();
                    if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
                    if (self.managed.feedbackReplay(options.root_turn_id, operation_id, model_contract.requestFingerprint(request.*))) |replay| {
                        break :blk try self.encodeManaged(alloc, switch (replay) {
                            .receipt => |delivery| model_contract.feedbackResult(delivery),
                            else => .{ .ok = false, .error_code = "operation_conflict" },
                        });
                    }
                    var admitted = try self.admitAndStartManagedWork(
                        admission_alloc,
                        request.*,
                        operation_id,
                        options,
                        resolved_model,
                    );
                    defer admitted.deinit(admission_alloc);
                    switch (admitted) {
                        .feedback => |target| {
                            // Allocate the receipt before handing any text to the worker.
                            if (queued_receipt == null) queued_receipt = try self.encodeManaged(alloc, model_contract.feedbackResult(.queued));
                            const result = steer: {
                                self.admission_mutex.lockUncancelable(io_mod.getIo());
                                defer self.admission_mutex.unlock(io_mod.getIo());
                                if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
                                break :steer try self.managed.steer(target.root_turn_id, target.child_id, target.work_id, operation_id, model_contract.requestFingerprint(request.*), request.message.message);
                            };
                            switch (result) {
                                .receipt => |delivery| {
                                    if (delivery == .queued) {
                                        const queued = queued_receipt.?;
                                        queued_receipt = null;
                                        break :blk queued;
                                    }
                                    break :blk try self.encodeManaged(alloc, model_contract.feedbackResult(delivery));
                                },
                                .waiting => {
                                    try io_mod.sleep(terminal_wait_pulse_ms * std.time.ns_per_ms);
                                    continue;
                                },
                                .unavailable, .cancelled, .conflict, .capacity => break :blk try self.encodeManaged(alloc, .{
                                    .ok = false,
                                    .error_code = switch (result) {
                                        .unavailable => "state_unavailable",
                                        .cancelled => "child_cancelled",
                                        .conflict => "operation_conflict",
                                        .capacity => "feedback_capacity",
                                        else => unreachable,
                                    },
                                }),
                            }
                        },
                        .rejected => |failure| {
                            break :blk self.encodeManaged(alloc, .{
                                .ok = false,
                                .error_code = failure.code,
                                .child_id = failure.child_id,
                                .result = if (std.mem.eql(u8, failure.code, "child_finished")) "This child has permanently finished. Derive a new child identity with snapshot + fork or use; finished children cannot resume." else null,
                            });
                        },
                        .ready => |ready| {
                            otel.event(.info, "subagent", "work_pending", options.telemetry_ctx, "child_id={s} work_id={s}", .{ ready.child_id, operation_id });
                            break :blk self.encodeManaged(alloc, .{ .ok = true, .pending = true, .child_id = ready.child_id, .work_id = operation_id });
                        },
                        .completed => |completed| break :blk self.completeManagedResult(
                            alloc,
                            options.root_turn_id,
                            completed.child_id,
                            operation_id,
                            completed.observation,
                        ),
                    }
                }
            },
            else => unreachable,
        };
    }

    const OverrideModelResolution = union(enum) {
        /// Resolved canonical catalog ID, or null to keep the raw override.
        accepted: ?[]const u8,
        rejected: model_contract.Result,
    };

    /// Resolves a creation-time model override against the active provider's
    /// configured model catalog before any child session exists, so an unknown
    /// or ambiguous name fails fast with actionable guidance instead of dying in
    /// the child after a wasted provider request. Without a resolver (or a
    /// configured catalog) the raw override passes through and the provider
    /// remains the final arbiter.
    fn resolveOverrideModel(
        alloc: Allocator,
        override: model_contract.Override,
        options: ExecuteOptions,
    ) !OverrideModelResolution {
        const raw_model = override.model orelse return .{ .accepted = null };
        const resolver = options.model_override_resolver orelse {
            otel.log(.warn, "subagent", options.telemetry_ctx, "model override resolution skipped raw_bytes={d} reason=no_resolver", .{raw_model.len});
            return .{ .accepted = null };
        };
        switch (try resolver.resolve(alloc, raw_model)) {
            .no_catalog => {
                otel.log(.warn, "subagent", options.telemetry_ctx, "model override resolution skipped raw_bytes={d} reason=no_catalog", .{raw_model.len});
                return .{ .accepted = null };
            },
            .matched => |id| {
                if (!std.mem.eql(u8, id, raw_model)) {
                    otel.log(
                        .info,
                        "subagent",
                        options.telemetry_ctx,
                        "model override resolved raw_bytes={d} resolved={s}",
                        .{ raw_model.len, id },
                    );
                }
                return .{ .accepted = id };
            },
            .ambiguous => |candidates| {
                otel.log(
                    .warn,
                    "subagent",
                    options.telemetry_ctx,
                    "model override rejected raw_bytes={d} code=ambiguous_model candidates={d}",
                    .{ raw_model.len, candidates.len },
                );
                return .{ .rejected = .{
                    .ok = false,
                    .error_code = "ambiguous_model",
                    .result = try modelOverrideFailureMessage(alloc, .ambiguous, raw_model, candidates),
                } };
            },
            inline .unknown, .unmatched => |candidates, kind| {
                otel.log(
                    .warn,
                    "subagent",
                    options.telemetry_ctx,
                    "model override rejected raw_bytes={d} code=unknown_model candidates={d}",
                    .{ raw_model.len, candidates.len },
                );
                return .{ .rejected = .{
                    .ok = false,
                    .error_code = "unknown_model",
                    .result = try modelOverrideFailureMessage(alloc, if (kind == .unknown) .unknown else .unmatched, raw_model, candidates),
                } };
            },
        }
    }

    fn managedOwnerValue(self: *Runtime) managed_owner.Owner {
        return .{
            .alloc = self.alloc,
            .sessions = self.sessions,
            .state_store = self.childStateStore(),
            .services = .{
                .context = self,
                .capture_fn = captureAdmission,
                .run_fn = runChild,
            },
            .authority_resolver = &self.authority_resolver,
            .approvals = &self.approvals,
            .status_observer = self.child_runner.status_observer,
            .ui_notifications = self.child_runner.ui_notifications,
        };
    }

    fn childStateStore(self: *Runtime) child_state.Store {
        return .{
            .sessions = self.sessions,
            .parent_id = self.root_id,
        };
    }

    const ManagedAdmission = union(enum) {
        ready: struct { child_id: []u8 },
        feedback: struct { child_id: []u8, work_id: []u8, root_turn_id: u64 },
        completed: struct {
            child_id: []u8,
            observation: managed_owner.Observation,
        },
        rejected: struct {
            child_id: ?[]u8 = null,
            code: []const u8,
        },

        fn deinit(self: *ManagedAdmission, alloc: Allocator) void {
            switch (self.*) {
                .ready => |ready| mem_utils.free(alloc, ready.child_id),
                .feedback => |value| {
                    mem_utils.free(alloc, value.child_id);
                    mem_utils.free(alloc, value.work_id);
                },
                .completed => |completed| mem_utils.free(alloc, completed.child_id),
                .rejected => |failure| if (failure.child_id) |child_id| {
                    mem_utils.free(alloc, child_id);
                },
            }
            self.* = undefined;
        }
    };

    fn admitAndStartManagedWork(
        self: *Runtime,
        alloc: Allocator,
        request: model_contract.Request,
        operation_id: []const u8,
        options: ExecuteOptions,
        resolved_model: ?[]const u8,
    ) !ManagedAdmission {
        // A running registry entry must not be exposed before its Slot exists.
        // Release the registry lock before taking the managed-owner lock.
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
        var admitted = try self.admitManagedWork(alloc, request, operation_id, options, resolved_model);
        errdefer admitted.deinit(alloc);
        if (admitted == .ready) {
            const child_id = admitted.ready.child_id;
            try self.retainYielded(options.root_turn_id, child_id, operation_id, options.max_result_bytes, child_state.max_children);
            const graph = if (options.progress_graph) |service| live_metrics.GraphFeed.init(service, options.invocation_id) else null;
            _ = self.managed.start(options.root_turn_id, child_id, operation_id, graph, options.telemetry_ctx) catch |err| {
                otel.event(.err, "subagent", "steering_wait_registration_dropped", options.telemetry_ctx, "child_id={s} work_id={s} reason=start_failed error={s}", .{ child_id, operation_id, @errorName(err) });
                self.removeYielded(options.root_turn_id, child_id, operation_id);
                return err;
            };
        }
        return admitted;
    }

    fn admitManagedWork(
        self: *Runtime,
        alloc: Allocator,
        request: model_contract.Request,
        operation_id: []const u8,
        options: ExecuteOptions,
        resolved_model: ?[]const u8,
    ) !ManagedAdmission {
        const fingerprint = model_contract.requestFingerprint(request);
        const defaults = effectiveDefaults(options.defaults, request.override(), resolved_model);
        otel.log(
            .info,
            "subagent",
            options.telemetry_ctx,
            "admission requested operation={s} action={s} agent={s} override={s}",
            .{
                operation_id,
                @tagName(request.action()),
                request.agentName() orelse "none",
                if (request.override().present()) "yes" else "no",
            },
        );
        var lock = try self.managed.state_store.acquireLock(alloc);
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        try self.managed.reconcileMemorials(alloc, registry);
        if (registry.findByOperation(options.root_turn_id, operation_id)) |existing| {
            const observed = child_state.Registry.operationFingerprint(
                existing.*,
                options.root_turn_id,
                operation_id,
            ) orelse return managedAdmissionRejected(
                alloc,
                existing.id,
                "operation_conflict",
            );
            if (!std.mem.eql(u8, &observed, &fingerprint)) {
                otel.log(
                    .warn,
                    "subagent",
                    options.telemetry_ctx,
                    "admission rejected operation={s} child_id={s} code=operation_conflict",
                    .{ operation_id, existing.id },
                );
                return managedAdmissionRejected(
                    alloc,
                    existing.id,
                    "operation_conflict",
                );
            }
            try self.ensureManagedChildSession(
                alloc,
                existing.id,
                operation_id,
                defaults,
            );
            if (existing.last_work_id) |work_id| {
                if (existing.last_root_turn_id == options.root_turn_id and std.mem.eql(u8, work_id, operation_id)) return .{ .completed = .{
                    .child_id = try mem_utils.dupe(alloc, existing.id),
                    .observation = .{
                        .phase = if (existing.active == null) existing.phase else .idle,
                        .outcome = existing.last_outcome,
                        .failure = existing.last_failure,
                        .user_cancelled = existing.user_cancelled,
                    },
                } };
            }
            return managedAdmissionReady(alloc, existing.id);
        }

        var active = try makeManagedWork(
            alloc,
            operation_id,
            fingerprint,
            request,
            options,
        );
        defer active.deinit(alloc);
        switch (request) {
            .run => {
                const child_id = try session_store.generateSessionId(alloc);
                defer mem_utils.free(alloc, child_id);
                try registry.appendOneOff(alloc, child_id, active);
                try self.managed.state_store.save(alloc, registry);
                try self.ensureManagedChildSession(
                    alloc,
                    child_id,
                    active.id,
                    defaults,
                );
                return managedAdmissionReady(
                    alloc,
                    registry.children[registry.children.len - 1].id,
                );
            },
            .message => |message| {
                if (registry.findPersistent(message.agent)) |child| {
                    if (child.last_work_id != null or child.last_outcome != null or child.phase == .finished or child.phase == .interrupted) return managedAdmissionRejected(alloc, child.id, "child_finished");
                    if (request.override().present()) {
                        otel.log(
                            .warn,
                            "subagent",
                            options.telemetry_ctx,
                            "admission rejected operation={s} child_id={s} agent={s} code=override_after_create",
                            .{ operation_id, child.id, message.agent },
                        );
                        return managedAdmissionRejected(
                            alloc,
                            child.id,
                            "override_after_create",
                        );
                    }
                    switch (model_contract.plan(request, .{ .kind = .persistent, .phase = child.phase, .has_started = child.work_generation != 0 or child.last_work_id != null or child.last_outcome != null })) {
                        .steer_persistent => {
                            const active_work = child.active orelse return managedAdmissionRejected(alloc, child.id, "state_unavailable");
                            const id = try mem_utils.dupe(alloc, child.id);
                            errdefer mem_utils.free(alloc, id);
                            return .{ .feedback = .{ .child_id = id, .work_id = try mem_utils.dupe(alloc, active_work.id), .root_turn_id = active_work.root_turn_id } };
                        },
                        .reject => |code| return managedAdmissionRejected(alloc, child.id, @tagName(code)),
                        .start_idle_persistent => {},
                        .create_one_off, .create_persistent => unreachable,
                        .control => unreachable,
                    }
                    const started = try registry.startIdlePersistent(
                        alloc,
                        message.agent,
                        message.instructions,
                        active,
                    );
                    try self.managed.state_store.save(alloc, registry);
                    return managedAdmissionReady(alloc, started.id);
                }
                const child_id = try session_store.generateSessionId(alloc);
                defer mem_utils.free(alloc, child_id);
                try registry.appendPersistent(
                    alloc,
                    child_id,
                    message.agent,
                    message.instructions orelse "",
                    active,
                );
                try self.managed.state_store.save(alloc, registry);
                try self.ensureManagedChildSession(
                    alloc,
                    child_id,
                    active.id,
                    defaults,
                );
                return managedAdmissionReady(
                    alloc,
                    registry.children[registry.children.len - 1].id,
                );
            },
            else => unreachable,
        }
    }

    fn ensureManagedChildSession(
        self: *Runtime,
        alloc: Allocator,
        child_id: []const u8,
        work_id: []const u8,
        defaults: Defaults,
    ) !void {
        var state = try freshChildState(
            alloc,
            child_id,
            self.sessions.workspace_root,
            work_id,
            defaults,
        );
        defer state.deinit(alloc);
        if (self.sessions.startWritableSession(alloc, state)) |writable_value| {
            var writable = writable_value;
            writable.log.park();
            writable.deinit(alloc);
            otel.log(
                .info,
                "subagent",
                .{},
                "child session created child_id={s} work_id={s} provider={s} model={s} effort={s} fast_mode={}",
                .{
                    child_id,
                    work_id,
                    @tagName(state.preferences.provider),
                    state.preferences.model,
                    state.preferences.effort.label(),
                    state.preferences.fast_mode,
                },
            );
        } else |err| switch (err) {
            error.SessionAlreadyExists => {},
            else => return err,
        }
        try self.childStateStore().markChildSession(alloc, child_id);
    }

    /// Availability inspection does not consume delivery. Used by idle report admission.
    pub fn hasReadyResult(self: *Runtime) !bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        self.yielded_mutex.lockUncancelable(io_mod.getIo());
        defer self.yielded_mutex.unlock(io_mod.getIo());
        for (self.yielded.items) |item| {
            if (item.delivered) continue;
            if (item.result != null) return true;
            const state = try self.managed.wait(item.root_turn_id, item.child_id, item.work_id, .{ .clock = .awake, .raw = .fromMilliseconds(0) });
            if (!state.phase.isLive()) return true;
        }
        return false;
    }

    fn waitForResult(self: *Runtime, alloc: Allocator, options: ExecuteOptions) !ManagedExecutionResult {
        const worker = options.steering_worker;
        if (worker) |active| active.reopenSteeringForSubagentWait(options.root_turn_id);
        otel.event(.info, "subagent", "parent_wait_started", options.telemetry_ctx, "", .{});
        while (true) {
            if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
            const pending_steering = if (options.parent_wait_steering) |steering|
                steering.hasPending()
            else if (worker) |active|
                active.hasPendingPlainSteering()
            else
                false;
            if (pending_steering) {
                otel.event(.info, "subagent", "parent_wait_woken", options.telemetry_ctx, "reason=steering", .{});
                return self.waitSnapshot(alloc);
            }
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const completed = try self.prepareYielded(arena.allocator(), null);
            for (completed) |item| {
                if (item.delivered) continue;
                if (try self.takeCapturedResult(alloc, item.root_turn_id, item.child_id, item.work_id)) |result| {
                    otel.event(.info, "subagent", "steering_result_delivered", options.telemetry_ctx, "child_id={s} work_id={s} via=wait", .{ item.child_id, item.work_id });
                    return result;
                }
            }
            if (!self.hasPendingYielded(null)) return self.waitSnapshot(alloc);
            try io_mod.sleep(terminal_wait_pulse_ms * std.time.ns_per_ms);
        }
    }

    fn waitSnapshot(self: *Runtime, alloc: Allocator) !ManagedExecutionResult {
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        var text: std.Io.Writer.Allocating = .init(alloc);
        defer text.deinit();
        try text.writer.writeAll("{\"children\":[");
        var first = true;
        for (registry.children) |child| {
            const active = child.active orelse continue;
            if (!first) try text.writer.writeByte(',');
            first = false;
            try std.json.Stringify.value(.{ .child_id = child.id, .work_id = active.id, .agent = child.agentName(), .phase = @tagName(child.phase) }, .{}, &text.writer);
        }
        try text.writer.writeAll("]}");
        return self.encodeManaged(alloc, .{ .ok = true, .result = text.written() });
    }

    fn cancelAgent(self: *Runtime, alloc: Allocator, agent: []const u8) !ManagedExecutionResult {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        const child = registry.findPersistent(agent) orelse registry.findById(agent) orelse return self.encodeManaged(alloc, .{ .ok = false, .error_code = "child_unavailable" });
        const active = child.active orelse return self.encodeManaged(alloc, .{ .ok = false, .error_code = "child_finished", .child_id = child.id });
        self.managed.cancel(active.root_turn_id, child.id, active.id) catch |err| {
            otel.log(.err, "subagent", .{ .turn_id = active.root_turn_id }, "child cancellation failed child_id={s} err={s}", .{ child.id, @errorName(err) });
            return self.encodeManaged(alloc, .{ .ok = false, .error_code = "child_unavailable", .child_id = child.id });
        };
        return self.encodeManaged(alloc, .{ .ok = true, .pending = true, .child_id = child.id, .work_id = active.id });
    }

    pub const LiveChild = struct {
        child_id: []const u8,
        work_id: []const u8,
        root_turn_id: u64,
        agent: ?[]const u8,
        task: []const u8,
        ordinal: u32,
        started_ms: i64,
        phase: child_state.Phase,
        status: types.SubagentLiveStatus,
    };

    /// One frame's session-wide child execution state. All allocations belong to arena.
    pub fn liveChildren(self: *Runtime, arena: Allocator) ![]LiveChild {
        var registry = try self.managed.state_store.load(arena);
        defer registry.deinit(arena);
        var children: std.ArrayList(LiveChild) = .empty;
        var ordinal: u32 = 0;
        for (registry.children) |child| {
            if (child.agentName() == null) ordinal += 1;
            const active = child.active orelse continue;
            const metrics = self.managed.liveMetrics(active.root_turn_id, child.id, active.id) orelse live_metrics.Snapshot{};
            var status = types.SubagentLiveStatus{
                .phase = if (child.phase == .queued) .queued else if (child.phase == .awaiting_approval) .awaiting_approval else metrics.progress.phase,
                .elapsed_ms = @intCast(@max(io_mod.milliTimestamp() - active.created_at_ms, 0)),
                .steps = metrics.progress.finished_tools,
                .failed_steps = metrics.progress.failed_tools,
                .tokens = if (metrics.work_tokens > 0) metrics.work_tokens else null,
                .activity_buf = metrics.progress.activity_buf,
                .activity_len = metrics.progress.activity_len,
                .cost_usd = metrics.cost_usd,
                .output_buf = metrics.progress.output_buf,
                .output_len = metrics.progress.output_len,
            };
            var name_buf: [32]u8 = undefined;
            const name = tool_presentation.subagentDisplayName(&name_buf, @enumFromInt(self.managed.locale.load(.monotonic)), child.agentName(), if (child.kind == .one_off) ordinal else 0);
            const safe_name = try text_utils.encodeTerminalSafeInline(arena, name, status.name_buf.len);
            const name_len = safe_name.bytes.len;
            @memcpy(status.name_buf[0..name_len], safe_name.bytes[0..name_len]);
            status.name_len = @intCast(name_len);
            try children.append(arena, .{
                .child_id = try mem_utils.dupe(arena, child.id),
                .work_id = try mem_utils.dupe(arena, active.id),
                .root_turn_id = active.root_turn_id,
                .agent = if (child.agentName()) |agent| try mem_utils.dupe(arena, agent) else null,
                .task = try mem_utils.dupe(arena, active.message),
                .ordinal = ordinal,
                .started_ms = active.created_at_ms,
                .phase = child.phase,
                .status = status,
            });
        }
        return children.toOwnedSlice(arena);
    }
    fn hasYieldedChild(self: *Runtime, child_id: []const u8) bool {
        self.yielded_mutex.lockUncancelable(io_mod.getIo());
        defer self.yielded_mutex.unlock(io_mod.getIo());
        for (self.yielded.items) |item| if (!item.delivered and std.mem.eql(u8, item.child_id, child_id)) return true;
        return false;
    }

    fn takeCapturedResult(self: *Runtime, alloc: Allocator, root_turn_id: u64, child_id: []const u8, work_id: []const u8) !?ManagedExecutionResult {
        self.yielded_mutex.lockUncancelable(io_mod.getIo());
        defer self.yielded_mutex.unlock(io_mod.getIo());
        for (self.yielded.items, 0..) |item, index| {
            if (item.root_turn_id != root_turn_id or !std.mem.eql(u8, item.child_id, child_id) or !std.mem.eql(u8, item.work_id, work_id)) continue;
            const stored = item.result orelse return null;
            const result = ManagedExecutionResult{ .success = stored.success, .body = try mem_utils.dupe(alloc, stored.body) };
            _ = self.yielded.orderedRemove(index);
            mem_utils.free(self.alloc, item.child_id);
            mem_utils.free(self.alloc, item.work_id);
            mem_utils.free(self.alloc, stored.body);
            return result;
        }
        return null;
    }

    fn retainYielded(self: *Runtime, root_turn_id: u64, child_id: []const u8, work_id: []const u8, max_result_bytes: usize, capacity: usize) !void {
        self.yielded_mutex.lockUncancelable(io_mod.getIo());
        defer self.yielded_mutex.unlock(io_mod.getIo());
        var owned_count: usize = 0;
        for (self.yielded.items) |item| {
            if (item.root_turn_id != root_turn_id) continue;
            if (std.mem.eql(u8, item.child_id, child_id) and std.mem.eql(u8, item.work_id, work_id)) return;
            owned_count += 1;
        }
        if (owned_count >= capacity) return error.TooManyYieldedChildren;
        const child = try mem_utils.dupe(self.alloc, child_id);
        errdefer mem_utils.free(self.alloc, child);
        const work = try mem_utils.dupe(self.alloc, work_id);
        errdefer mem_utils.free(self.alloc, work);
        try self.yielded.append(self.alloc, .{ .root_turn_id = root_turn_id, .child_id = child, .work_id = work, .max_result_bytes = max_result_bytes });
        otel.event(.info, "subagent", "steering_wait_registered", .{}, "child_id={s} work_id={s} tracked={d}", .{ child_id, work_id, self.yielded.items.len });
    }

    /// Returned values belong to arena. Acknowledged results remain context
    /// until their owning execution ends, never a second tool response.
    pub fn prepareYielded(self: *Runtime, arena: Allocator, root_turn_id: ?u64) ![]YieldedResult {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        self.yielded_mutex.lockUncancelable(io_mod.getIo());
        defer self.yielded_mutex.unlock(io_mod.getIo());
        var results: std.ArrayList(YieldedResult) = .empty;
        for (self.yielded.items) |*item| {
            if (root_turn_id) |id| if (item.root_turn_id != id) continue;
            if (item.result == null) {
                const state = try self.managed.wait(item.root_turn_id, item.child_id, item.work_id, .{ .clock = .awake, .raw = .fromMilliseconds(0) });
                if (state.phase.isLive()) continue;
                item.result = try self.completeManagedResult(self.alloc, item.root_turn_id, item.child_id, item.work_id, state);
                otel.event(.info, "subagent", "steering_result_captured", .{}, "child_id={s} work_id={s} phase={s} result_bytes={d}", .{ item.child_id, item.work_id, @tagName(state.phase), item.result.?.body.len });
            }
            try results.append(arena, .{
                .root_turn_id = item.root_turn_id,
                .child_id = try mem_utils.dupe(arena, item.child_id),
                .work_id = try mem_utils.dupe(arena, item.work_id),
                .body = try mem_utils.dupe(arena, item.result.?.body),
                .max_result_bytes = item.max_result_bytes,
                .delivered = item.delivered,
            });
        }
        return results.toOwnedSlice(arena);
    }

    pub fn acknowledgeYielded(self: *Runtime, root_turn_id: ?u64, child_id: []const u8, work_id: []const u8) void {
        self.yielded_mutex.lockUncancelable(io_mod.getIo());
        defer self.yielded_mutex.unlock(io_mod.getIo());
        for (self.yielded.items) |*item| {
            if (root_turn_id) |id| if (item.root_turn_id != id) continue;
            if (item.result == null or item.delivered or !std.mem.eql(u8, item.child_id, child_id) or !std.mem.eql(u8, item.work_id, work_id)) continue;
            item.delivered = true;
            otel.event(.info, "subagent", "steering_result_delivered", .{}, "child_id={s} work_id={s}", .{ child_id, work_id });
            return;
        }
    }

    fn removeYielded(self: *Runtime, root_turn_id: u64, child_id: []const u8, work_id: []const u8) void {
        self.yielded_mutex.lockUncancelable(io_mod.getIo());
        defer self.yielded_mutex.unlock(io_mod.getIo());
        for (self.yielded.items, 0..) |item, index| {
            if (item.root_turn_id != root_turn_id or !std.mem.eql(u8, item.child_id, child_id) or !std.mem.eql(u8, item.work_id, work_id)) continue;
            _ = self.yielded.orderedRemove(index);
            mem_utils.free(self.alloc, item.child_id);
            mem_utils.free(self.alloc, item.work_id);
            if (item.result) |result| mem_utils.free(self.alloc, result.body);
            return;
        }
    }

    /// Null selects the session-wide navigation/shutdown guard only.
    pub fn hasPendingYielded(self: *Runtime, root_turn_id: ?u64) bool {
        self.yielded_mutex.lockUncancelable(io_mod.getIo());
        defer self.yielded_mutex.unlock(io_mod.getIo());
        for (self.yielded.items) |item| {
            if (root_turn_id) |id| if (item.root_turn_id != id) continue;
            if (!item.delivered) return true;
        }
        return false;
    }

    pub const ActiveChild = struct {
        id: []u8,
        agent: ?[]u8,

        pub fn deinit(self: *ActiveChild, alloc: Allocator) void {
            mem_utils.free(alloc, self.id);
            if (self.agent) |agent| mem_utils.free(alloc, agent);
            self.* = undefined;
        }
    };

    /// Children that may still write the workspace: running work plus
    /// finished work whose result the parent has not received yet. `agent`
    /// is the persistent agent name, null for one-off children or when the
    /// registry cannot be read. Caller owns each item and the slice.
    pub fn activeChildren(self: *Runtime, alloc: Allocator) ![]ActiveChild {
        var result: std.ArrayList(ActiveChild) = .empty;
        errdefer {
            for (result.items) |*item| item.deinit(alloc);
            result.deinit(alloc);
        }
        const running = try self.managed.runningChildIds(alloc);
        defer {
            for (running) |id| mem_utils.free(alloc, id);
            mem_utils.free(alloc, running);
        }
        for (running) |id| try appendActiveChild(alloc, &result, id);
        {
            self.yielded_mutex.lockUncancelable(io_mod.getIo());
            defer self.yielded_mutex.unlock(io_mod.getIo());
            for (self.yielded.items) |item| {
                if (!item.delivered) try appendActiveChild(alloc, &result, item.child_id);
            }
        }
        if (result.items.len == 0) return result.toOwnedSlice(alloc);
        var registry = self.managed.state_store.load(alloc) catch |err| {
            otel.log(.err, "subagent", .{}, "active children names unavailable error={s}", .{@errorName(err)});
            return result.toOwnedSlice(alloc);
        };
        defer registry.deinit(alloc);
        for (result.items) |*item| {
            const child = registry.findById(item.id) orelse continue;
            if (child.agentName()) |agent| item.agent = try mem_utils.dupe(alloc, agent);
        }
        return result.toOwnedSlice(alloc);
    }

    fn appendActiveChild(alloc: Allocator, list: *std.ArrayList(ActiveChild), id: []const u8) !void {
        for (list.items) |item| if (std.mem.eql(u8, item.id, id)) return;
        const owned = try mem_utils.dupe(alloc, id);
        errdefer mem_utils.free(alloc, owned);
        try list.append(alloc, .{ .id = owned, .agent = null });
    }

    fn cancelYielded(self: *Runtime) void {
        while (true) {
            const item = blk: {
                self.admission_mutex.lockUncancelable(io_mod.getIo());
                defer self.admission_mutex.unlock(io_mod.getIo());
                self.yielded_mutex.lockUncancelable(io_mod.getIo());
                defer self.yielded_mutex.unlock(io_mod.getIo());
                if (self.yielded.items.len == 0) return;
                break :blk self.yielded.orderedRemove(0);
            };
            self.dropUserCancel(item.root_turn_id, item.child_id, item.work_id);
            if (!item.delivered) self.managed.cancelAndJoin(item.root_turn_id, item.child_id, item.work_id);
            if (item.result) |result| mem_utils.free(self.alloc, result.body);
            otel.event(.info, "subagent", "steering_continuation_released", .{ .turn_id = item.root_turn_id }, "child_id={s} work_id={s} delivered={} reason=session_shutdown", .{ item.child_id, item.work_id, item.delivered });
            mem_utils.free(self.alloc, item.child_id);
            mem_utils.free(self.alloc, item.work_id);
        }
    }

    fn completeManagedResult(
        self: *Runtime,
        alloc: Allocator,
        root_turn_id: u64,
        child_id: []const u8,
        work_id: []const u8,
        observation: managed_owner.Observation,
    ) !ManagedExecutionResult {
        // Consume the marker so it cannot relabel later work of this child.
        const marked_by_user = self.takeUserCancel(root_turn_id, child_id, work_id);
        const user_cancelled = (observation.user_cancelled or marked_by_user) and observation.outcome == .cancelled;
        const result = try self.managedResultText(alloc, child_id, work_id);
        defer if (result) |text| mem_utils.free(alloc, text);
        if (user_cancelled) {
            const partial = result orelse "";
            const text = try std.fmt.allocPrint(alloc, "{s}{s}{s}", .{
                user_cancelled_result,
                if (partial.len > 0) "\n\nPartial result:\n" else "",
                partial,
            });
            defer mem_utils.free(alloc, text);
            return self.encodeManaged(alloc, .{ .ok = false, .child_id = child_id, .work_id = work_id, .result = text, .error_code = "cancelled_by_user" });
        }
        const failure_text = if (observation.outcome == .failed)
            try formatFailedResult(alloc, if (observation.failure) |*failure| failure.view() else null, result)
        else
            null;
        defer if (failure_text) |text| mem_utils.free(alloc, text);
        var encoded = terminalResult(observation, failure_text orelse result);
        encoded.child_id = child_id;
        encoded.work_id = work_id;
        return self.encodeManaged(alloc, encoded);
    }

    /// User cancellation of one running child. Uses the same per-child
    /// cancellation as parent interrupts; the recorded marker, bound to the
    /// child's active work, changes only how the parent model is told about it.
    pub fn cancelChild(self: *Runtime, root_turn_id: u64, child_id: []const u8, work_id: []const u8) managed_owner.CancelError!void {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        self.recordUserCancel(root_turn_id, child_id, work_id);
        self.managed.cancelByUser(root_turn_id, child_id, work_id) catch |err| {
            self.dropUserCancel(root_turn_id, child_id, work_id);
            return err;
        };
    }

    /// The bounded in-memory marker complements the registry's durable origin
    /// while the cancellation result is waiting for delivery.
    fn recordUserCancel(self: *Runtime, root_turn_id: u64, child_id: []const u8, work_id: []const u8) void {
        self.user_cancel_mutex.lockUncancelable(io_mod.getIo());
        defer self.user_cancel_mutex.unlock(io_mod.getIo());
        for (self.user_cancels.items) |item| {
            if (item.root_turn_id == root_turn_id and std.mem.eql(u8, item.child_id, child_id) and std.mem.eql(u8, item.work_id, work_id)) return;
        }
        if (self.user_cancels.items.len >= child_state.max_children) return;
        const owned_child = mem_utils.dupe(self.alloc, child_id) catch |err| {
            otel.log(.err, "subagent", .{ .turn_id = root_turn_id }, "cancel marker child capture failed err={s}", .{@errorName(err)});
            return;
        };
        const owned_work = mem_utils.dupe(self.alloc, work_id) catch |err| {
            otel.log(.err, "subagent", .{ .turn_id = root_turn_id }, "cancel marker work capture failed err={s}", .{@errorName(err)});
            mem_utils.free(self.alloc, owned_child);
            return;
        };
        const marker: UserCancel = .{ .root_turn_id = root_turn_id, .child_id = owned_child, .work_id = owned_work };
        self.user_cancels.append(self.alloc, marker) catch |err| {
            otel.log(.err, "subagent", .{ .turn_id = root_turn_id }, "cancel marker publication failed err={s}", .{@errorName(err)});
            marker.deinit(self.alloc);
        };
    }

    fn takeUserCancel(self: *Runtime, root_turn_id: u64, child_id: []const u8, work_id: []const u8) bool {
        self.user_cancel_mutex.lockUncancelable(io_mod.getIo());
        defer self.user_cancel_mutex.unlock(io_mod.getIo());
        for (self.user_cancels.items, 0..) |item, index| {
            if (item.root_turn_id != root_turn_id or !std.mem.eql(u8, item.child_id, child_id) or !std.mem.eql(u8, item.work_id, work_id)) continue;
            self.user_cancels.swapRemove(index).deinit(self.alloc);
            return true;
        }
        return false;
    }

    fn dropUserCancel(self: *Runtime, root_turn_id: u64, child_id: []const u8, work_id: []const u8) void {
        _ = self.takeUserCancel(root_turn_id, child_id, work_id);
    }

    pub const ChildRef = struct {
        id: []u8,
        root_turn_id: u64,
        agent: ?[]u8,
        /// The child's current work, regardless of which call opened it.
        work_id: []u8,
        running: bool,
        /// Final outcome of the child's current work, null while it runs.
        outcome: ?child_state.Outcome,
        user_cancelled: bool = false,
        origin: ?resource_contract.Origin = null,
        started_at_ms: ?i64 = null,
        /// Original task of the active work, never a later feedback message. Owned.
        task: ?[]u8 = null,

        pub fn deinit(self: *ChildRef, alloc: Allocator) void {
            mem_utils.free(alloc, self.id);
            if (self.agent) |agent| mem_utils.free(alloc, agent);
            mem_utils.free(alloc, self.work_id);
            if (self.origin) |origin| child_state.deinitOrigin(alloc, origin);
            if (self.task) |task| mem_utils.free(alloc, task);
            self.* = undefined;
        }
    };

    /// Resolves the child admitted by parent tool call `invocation_id`.
    /// `agent` optionally identifies the same finite-life named child.
    /// Null when the registry or child is missing. Caller owns the result.
    pub fn childForCall(self: *Runtime, alloc: Allocator, root_turn_id: u64, invocation_id: []const u8, agent: ?[]const u8, receipt: ?[]const u8) !?ChildRef {
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        // Historical lifecycle IDs are presentation-local. The admission receipt
        // binds this call to its exact parent-owned child/work after cold resume.
        var parsed_receipt: ?std.json.Parsed(std.json.Value) = if (receipt) |output|
            std.json.parseFromSlice(std.json.Value, alloc, output, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            }
        else
            null;
        defer if (parsed_receipt) |*parsed| parsed.deinit();
        var resolved_root = root_turn_id;
        var receipt_child: ?*child_state.Child = null;
        if (parsed_receipt) |parsed| if (parsed.value == .object) {
            const id_value = parsed.value.object.get("child_id");
            const work_value = parsed.value.object.get("work_id");
            if (id_value != null or work_value != null) {
                const id = id_value orelse return null;
                const work = work_value orelse return null;
                if (id != .string or work != .string) return null;
                const registered = registry.findById(id.string) orelse return null;
                if (agent) |name| if (!std.mem.eql(u8, registered.agentName() orelse "", name)) return null;
                resolved_root = matched: {
                    if (registered.active) |active| if (std.mem.eql(u8, active.id, work.string)) break :matched active.root_turn_id;
                    if (registered.last_work_id) |last| if (std.mem.eql(u8, last, work.string)) break :matched registered.last_root_turn_id;
                    return null;
                };
                receipt_child = registered;
            }
        };
        const named = if (agent) |name| registry.findPersistent(name) else null;
        var work_id = try operationIdAlloc(alloc, resolved_root, invocation_id, self.issueOperationIdentity(invocation_id));
        errdefer mem_utils.free(alloc, work_id);
        const child = registry.findByOperation(resolved_root, work_id) orelse (if (receipt_child == null) named else null) orelse {
            mem_utils.free(alloc, work_id);
            return null;
        };
        if (receipt_child) |registered| if (registered != child) {
            mem_utils.free(alloc, work_id);
            return null;
        };
        // A named feedback invocation did not admit a new work item. Every
        // row bound to this child must follow its actual active conversation.
        const current_work = if (child.active) |active| active.id else child.last_work_id orelse work_id;
        const current_root = if (child.active) |active| active.root_turn_id else child.last_root_turn_id;
        if (!std.mem.eql(u8, current_work, work_id)) {
            const current_id = try mem_utils.dupe(alloc, current_work);
            mem_utils.free(alloc, work_id);
            work_id = current_id;
        }
        const running = child.active != null and child.phase.isLive();
        const outcome = if (running) null else child.last_outcome;
        const id = try mem_utils.dupe(alloc, child.id);
        errdefer mem_utils.free(alloc, id);
        const agent_name = if (child.agentName()) |name| try mem_utils.dupe(alloc, name) else null;
        errdefer if (agent_name) |name| mem_utils.free(alloc, name);
        const task = if (child.active) |active| try mem_utils.dupe(alloc, active.message) else null;
        errdefer if (task) |value| mem_utils.free(alloc, value);
        return .{ .root_turn_id = current_root, .id = id, .agent = agent_name, .work_id = work_id, .running = running, .outcome = outcome, .user_cancelled = outcome == .cancelled and child.user_cancelled, .origin = if (child.origin) |origin| try child_state.cloneOrigin(alloc, origin) else null, .started_at_ms = if (child.active) |active| (if (active.created_at_ms > 0) active.created_at_ms else null) else null, .task = task };
    }

    pub fn registerChildObservation(self: *Runtime, observation: ChildObservation) !void {
        self.observation_mutex.lockUncancelable(io_mod.getIo());
        defer self.observation_mutex.unlock(io_mod.getIo());
        var available: ?usize = null;
        for (self.observations, 0..) |entry, index| {
            if (entry) |value| {
                if (std.mem.eql(u8, value.child_id, observation.child_id)) return error.ChildAlreadyObserved;
            } else if (available == null) available = index;
        }
        self.observations[available orelse return error.TooManyChildren] = observation;
    }

    pub fn unregisterChildObservation(self: *Runtime, context: *anyopaque) void {
        self.observation_mutex.lockUncancelable(io_mod.getIo());
        defer self.observation_mutex.unlock(io_mod.getIo());
        for (&self.observations) |*entry| if (entry.*) |value| {
            if (value.context == context) {
                entry.* = null;
                return;
            }
        };
    }

    /// The caller first authorizes the child through this parent's registry.
    /// Streams one stable snapshot and returns its cutoff, or null if absent.
    /// The reader cannot outlive removal; no client fetch holds this mutex.
    pub fn readChildObservation(self: *Runtime, alloc: Allocator, locale: i18n.Locale, child_id: []const u8, writer: *std.Io.Writer) !?u64 {
        self.observation_mutex.lockUncancelable(io_mod.getIo());
        defer self.observation_mutex.unlock(io_mod.getIo());
        for (self.observations) |entry| if (entry) |value| {
            if (std.mem.eql(u8, value.child_id, child_id)) return try value.read_fn(value.context, alloc, locale, writer);
        };
        return null;
    }

    /// Parent registry authorization precedes this call. The optional consumer
    /// reader is fenced with observation removal, never invoked by producers.
    pub fn readChildBlobObservation(self: *Runtime, alloc: Allocator, child_id: []const u8, blob_id: []const u8) !struct { observed: bool, bytes: ?[]u8 = null } {
        self.observation_mutex.lockUncancelable(io_mod.getIo());
        defer self.observation_mutex.unlock(io_mod.getIo());
        for (self.observations) |entry| if (entry) |value| {
            if (!std.mem.eql(u8, value.child_id, child_id)) continue;
            const reader = value.read_blob_fn orelse return .{ .observed = false };
            return .{ .observed = true, .bytes = try reader(value.context, alloc, blob_id) };
        };
        return .{ .observed = false };
    }

    /// Child callbacks only publish atomics. Registry maintenance observes the
    /// dirty flag and emits existing children events, even for unchanged rows.
    pub fn childDetailChanged(self: *Runtime) void {
        _ = self.child_detail_revision.fetchAdd(1, .release);
        self.managed.notifyStatusChanged();
    }

    /// Read-only child session state; null when the session does not exist.
    /// Caller owns and deinits the state.
    pub fn loadChildState(self: *Runtime, alloc: Allocator, child_id: []const u8) !?session_codec.DurableSessionState {
        return self.sessions.loadReadOnly(alloc, child_id) catch |err| switch (err) {
            error.SessionNotFound => null,
            else => err,
        };
    }

    /// Read-only storage of the child's session, where its saved tool
    /// results live. Null when the session does not exist. Caller deinits.
    pub fn openChildCapability(self: *Runtime, alloc: Allocator, child_id: []const u8) !?session_child_store.SessionChildCapability {
        return self.sessions.openListedChildCapabilityReadOnly(alloc, child_id) catch |err| switch (err) {
            error.SessionNotFound => null,
            else => err,
        };
    }

    pub fn liveChildCalls(self: *Runtime, root_turn_id: u64, child_id: []const u8, work_id: []const u8, out: []live_metrics.LiveCall) ?live_metrics.CallsView {
        return self.managed.liveCalls(root_turn_id, child_id, work_id, out);
    }

    pub fn liveChildMetrics(self: *Runtime, root_turn_id: u64, child_id: []const u8, work_id: []const u8) ?live_metrics.Snapshot {
        return self.managed.liveMetrics(root_turn_id, child_id, work_id);
    }

    /// Tool calls of the child work admitted by parent call `invocation_id`:
    /// live records while it runs, the child's saved history once it settled.
    /// Null when the child is unknown. Caller owns the result.
    pub fn childActivity(self: *Runtime, alloc: Allocator, root_turn_id: u64, invocation_id: []const u8, agent: ?[]const u8, receipt: ?[]const u8) !?detail_view.ChildActivity {
        var ref = (try self.childForCall(alloc, root_turn_id, invocation_id, agent, receipt)) orelse return null;
        defer ref.deinit(alloc);
        var rows: std.ArrayList(detail_view.CallRow) = .empty;
        errdefer {
            for (rows.items) |row| mem_utils.free(alloc, row.label);
            rows.deinit(alloc);
        }
        var omitted: usize = 0;
        var live: [live_metrics.max_live_calls]live_metrics.LiveCall = undefined;
        if (ref.running) {
            if (self.liveChildCalls(ref.root_turn_id, ref.id, ref.work_id, &live)) |view| {
                for (live[0..view.count]) |*call| {
                    const label = if (call.summary().len > 0) call.summary() else call.name();
                    try appendCallRow(alloc, &rows, label, switch (call.state) {
                        .running => .running,
                        .completed => .completed,
                        .failed => .failed,
                    });
                }
                return .{ .running = true, .calls = try rows.toOwnedSlice(alloc) };
            }
        }
        const settled = if (ref.running or ref.outcome == null) null else detail_view.childState(false, ref.outcome);
        var state = (try self.loadChildState(alloc, ref.id)) orelse return .{ .running = ref.running, .settled = settled, .user_cancelled = ref.user_cancelled };
        defer state.deinit(alloc);
        for (state.history) |turn| {
            const work_id = session.historyTurnWorkId(turn) orelse continue;
            if (!std.mem.eql(u8, work_id, ref.work_id)) continue;
            const memory = switch (turn) {
                .assistant => |entry| entry.execution,
                .interrupted => |entry| entry.execution,
                .compacted_summary => continue,
            };
            for (memory.tool_steps) |step| {
                for (step.tool_calls) |call| {
                    if (rows.items.len == live_metrics.max_live_calls) {
                        mem_utils.free(alloc, rows.orderedRemove(0).label);
                        omitted += 1;
                    }
                    var label_buf: [160]u8 = undefined;
                    try appendCallRow(alloc, &rows, historyCallLabel(&label_buf, call), callStateFromResults(step.tool_results, call.id));
                }
            }
        }
        // A replaced outcome (newer work of a persistent child) is not this call's.
        const answer = if (settled != null) if (assistantTextForWork(state.history, ref.work_id)) |text| try mem_utils.dupe(alloc, text) else null else null;
        errdefer if (answer) |text| mem_utils.free(alloc, text);
        return .{
            .running = ref.running,
            .calls = try rows.toOwnedSlice(alloc),
            .omitted_calls = omitted,
            .settled = settled,
            .user_cancelled = ref.user_cancelled,
            .answer = answer,
        };
    }

    fn appendCallRow(alloc: Allocator, rows: *std.ArrayList(detail_view.CallRow), raw: []const u8, state: detail_view.CallState) !void {
        const encoded = try text_utils.encodeTerminalSafe(alloc, raw, 160);
        errdefer mem_utils.free(alloc, encoded.bytes);
        try rows.append(alloc, .{ .label = encoded.bytes, .state = state });
    }

    /// `<tool> <target>` where target is the first common locator argument.
    fn historyCallLabel(buf: []u8, call: types.ToolCall) []const u8 {
        var scratch: [16 * 1024]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&scratch);
        const target: ?[]const u8 = blk: {
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, fixed.allocator(), call.arguments_json, .{}) catch break :blk null;
            if (parsed != .object) break :blk null;
            for ([_][]const u8{ "path", "file_path", "command", "pattern", "query", "url", "task", "message" }) |key| {
                const value = parsed.object.get(key) orelse continue;
                if (value == .string and value.string.len > 0) break :blk value.string;
            }
            break :blk null;
        };
        const line = if (target) |value| value[0 .. std.mem.findAny(u8, value, "\r\n") orelse value.len] else "";
        return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ call.name, if (line.len > 0) " " else "", line[0..@min(line.len, buf.len -| call.name.len -| 1)] }) catch call.name;
    }

    fn callStateFromResults(results: []const types.PersistedToolResult, call_id: []const u8) detail_view.CallState {
        for (results) |result| {
            if (!std.mem.eql(u8, result.tool_call_id, call_id)) continue;
            return if (result.status == .success) .completed else .failed;
        }
        return .failed;
    }

    fn managedResultText(
        self: *Runtime,
        alloc: Allocator,
        child_id: []const u8,
        work_id: []const u8,
    ) !?[]u8 {
        var state = self.sessions.loadReadOnly(alloc, child_id) catch |err| {
            otel.log(.err, "subagent", .{}, "child result load failed child_id={s} err={s}", .{ child_id, @errorName(err) });
            return null;
        };
        defer state.deinit(alloc);
        const text = assistantTextForWork(state.history, work_id) orelse return null;
        return @as(?[]u8, try mem_utils.dupe(alloc, text));
    }

    fn encodeManaged(
        self: *Runtime,
        alloc: Allocator,
        result: model_contract.Result,
    ) !ManagedExecutionResult {
        _ = self;
        return .{
            .success = result.ok,
            .body = try model_contract.encodeResultAlloc(alloc, result),
        };
    }
};

fn operationIdAlloc(
    alloc: Allocator,
    root_turn_id: u64,
    invocation_id: []const u8,
    epoch: u64,
) ![]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(invocation_id, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    if (root_turn_id == 0) return std.fmt.allocPrint(alloc, "reirinop:2:m:{d}:{s}", .{ epoch, &hex });
    return std.fmt.allocPrint(alloc, "reirinop:3:m:{d}:{d}:{s}", .{ root_turn_id, epoch, &hex });
}

fn checkYieldedOwnership(alloc: Allocator) !void {
    var runtime = Runtime{ .alloc = alloc, .sessions = undefined, .root_id = undefined, .host_authority = undefined, .child_runner = undefined, .approvals = undefined, .authority_resolver = undefined, .managed = undefined };
    runtime.managed = .{ .alloc = alloc, .sessions = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer runtime.yielded.deinit(alloc);
    defer while (runtime.yielded.items.len > 0) {
        const item = runtime.yielded.items[0];
        runtime.removeYielded(item.root_turn_id, item.child_id, item.work_id);
    };
    try std.testing.expect(!runtime.hasPendingYielded(0));
    try runtime.retainYielded(0, "child", "work", 4096, 64);
    try runtime.retainYielded(0, "child", "work", 4096, 64);
    try std.testing.expect(runtime.hasPendingYielded(0));
    try std.testing.expectEqual(@as(usize, 1), runtime.yielded.items.len);
    runtime.acknowledgeYielded(0, "other", "work");
    try std.testing.expect(runtime.hasYieldedChild("child"));
    const saved_body = try mem_utils.dupe(alloc, "saved result");
    runtime.yielded.items[0].result = .{ .success = true, .body = saved_body };
    runtime.acknowledgeYielded(0, "child", "work");
    try std.testing.expect(!runtime.hasYieldedChild("child"));
    try std.testing.expect(!runtime.hasPendingYielded(0));
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena);
    const retained = try runtime.prepareYielded(arena.allocator(), 0);
    try std.testing.expect(retained[0].delivered);
    try std.testing.expectEqualStrings("saved result", retained[0].body);
    try runtime.retainYielded(0, "sibling", "next-work", 4096, 64);
    const sibling_body = try mem_utils.dupe(alloc, "sibling result");
    runtime.yielded.items[1].result = .{ .success = true, .body = sibling_body };
    const taken = (try runtime.takeCapturedResult(alloc, 0, "child", "work")).?;
    defer mem_utils.free(alloc, taken.body);
    try std.testing.expectEqualStrings("saved result", taken.body);
    try std.testing.expectEqual(@as(usize, 1), runtime.yielded.items.len);
    try std.testing.expectEqualStrings("sibling", runtime.yielded.items[0].child_id);
    try std.testing.expectEqualStrings("sibling result", runtime.yielded.items[0].result.?.body);
}

/// Production defaults always carry a bound provider; child session metadata
/// persists it, so fixtures mirror that.
const test_bound_provider = model_provider.ProviderId.boundForTest("local");

test "subagent yielded identity is owned and allocation failures do not leak" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkYieldedOwnership, .{});
}

test "subagent feedback acknowledges before the child installs its worker" {
    try test_tier.requireSlow();
    const Fixture = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        consumed: usize = 0,

        fn run(raw: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, _: domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.entered.set(io_mod.getIo());
            self.release.waitUncancelable(io_mod.getIo());
            if (!turn.worker.beginDirectProcessing(1)) return error.ProviderFailed;
            try turn.workerReady();
            var arena = std.heap.ArenaAllocator.init(turn.alloc);
            defer arena.deinit();
            const feedback = try turn.worker.takeSteeringBoundaryInto(turn.alloc, arena.allocator(), 1, .model);
            self.consumed = if (feedback == .continue_turn) feedback.continue_turn.len else 0;
            turn.commit(turn.active_work_id.?, .{ .assistant = .{
                .user = .{ .text = message.content },
                .assistant = @constCast("ORIGINAL_RESULT"),
            } }, 0, 0, 2) catch return error.ProviderFailed;
            return .completed;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try startBlockingTestParent(alloc, &sessions, home, "startup-parent");
    defer parent.deinit(alloc);
    var fixture = Fixture{};
    const runtime = try Runtime.create(alloc, &sessions, "startup-parent", .{ .resolve_fn = OverrideResolverFixture.resolve }, .{ .context = &fixture, .run_fn = Fixture.run });
    defer runtime.deinit();
    defer fixture.release.set(io_mod.getIo());
    var first = try resourceTestCall(alloc, runtime, .{ .message = .{ .agent = "reviewer", .message = "original task" } }, resourceTestOptions(runtime, "original"));
    defer first.deinit();
    try resourceTestOk(first.value);
    try std.testing.expect(first.value.object.get("pending").?.bool);
    try fixture.entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    var feedback = try resourceTestCall(alloc, runtime, .{ .message = .{ .agent = "reviewer", .message = "parent feedback" } }, resourceTestOptions(runtime, "feedback"));
    defer feedback.deinit();
    try resourceTestOk(feedback.value);
    fixture.release.set(io_mod.getIo());
    const result = try testWait(runtime, alloc, resourceTestOptions(runtime, "wait"));
    defer alloc.free(result.body);
    try std.testing.expect(result.success);
    try std.testing.expect(std.mem.find(u8, result.body, "ORIGINAL_RESULT") != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.consumed);
    try std.testing.expect(!runtime.hasPendingYielded(77));
}

fn testWait(runtime: *Runtime, alloc: Allocator, options: ExecuteOptions) !ManagedExecutionResult {
    var request = try model_contract.validateRequest(alloc, .{ .wait = .{} });
    defer request.deinit(alloc);
    return runtime.executeManaged(alloc, &request, options);
}

/// Existing terminal assertions explicitly collect accepted asynchronous work.
fn testExecuteAwaitResult(runtime: *Runtime, alloc: Allocator, request: *model_contract.Request, options: ExecuteOptions) !ManagedExecutionResult {
    const acknowledgement = try runtime.executeManaged(alloc, request, options);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, acknowledgement.body, .{}) catch |err| {
        alloc.free(acknowledgement.body);
        return err;
    };
    defer parsed.deinit();
    const pending = parsed.value.object.get("pending");
    if (pending == null or pending.? != .bool or !pending.?.bool) return acknowledgement;
    alloc.free(acknowledgement.body);
    return testWait(runtime, alloc, options);
}

fn checkFailedStartBookkeeping() !void {
    const Fixture = struct {
        runs: std.atomic.Value(usize) = .init(0),

        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
        }

        fn run(raw: ?*anyopaque, _: *execution.TurnContext, _: domain.QueuedMessage, _: domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            _ = self.runs.fetchAdd(1, .seq_cst);
            return error.ProviderFailed;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer mem_utils.free(alloc, home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    const state = session_codec.DurableSessionState{
        .id = @constCast("failed-start-parent"),
        .origin_workspace_root = @constCast(home),
        .workspace_root = @constCast(home),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{ .model = @constCast("test"), .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
    var parent = try sessions.startWritableSession(alloc, state);
    defer parent.deinit(alloc);
    var fixture = Fixture{};
    const runtime = try Runtime.create(alloc, &sessions, state.id, .{ .resolve_fn = Fixture.resolve }, .{ .context = &fixture, .run_fn = Fixture.run });
    defer runtime.deinit();
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    runtime.managed.closed = true;
    try runtime.retainYielded(0, "other-child", "other-work", 2048, 64);

    var request = try model_contract.validateRequest(alloc, .{ .message = .{ .agent = "reviewer", .message = "review this" } });
    defer request.deinit(alloc);
    const options = ExecuteOptions{
        .caller_id = state.id,
        .invocation_id = "failed-start",
        .identity_epoch = 1,
        .defaults = .{ .provider = test_bound_provider, .model = "test", .effort = .auto, .conversation_language = state.conversation_language },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .steering_worker = &worker,
    };
    try std.testing.expectError(error.OwnerClosed, runtime.executeManaged(alloc, &request, options));
    try std.testing.expectEqual(@as(usize, 0), runtime.managed.slots.items.len);
    try std.testing.expectEqual(@as(usize, 0), fixture.runs.load(.seq_cst));

    const work_id = try operationIdAlloc(alloc, options.root_turn_id, options.invocation_id, options.identity_epoch);
    defer mem_utils.free(alloc, work_id);
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), registry.children.len);
    const child = registry.findByOperation(options.root_turn_id, work_id).?;
    try std.testing.expectEqual(child_state.Phase.running, child.phase);
    var saved = try sessions.loadReadOnly(alloc, child.id);
    defer saved.deinit(alloc);
    try std.testing.expect(saved.subagent_child);

    try std.testing.expectEqual(@as(usize, 1), runtime.yielded.items.len);
    try std.testing.expect(!runtime.hasYieldedChild(child.id));
    const retained = runtime.yielded.items[0];
    try std.testing.expectEqualStrings("other-child", retained.child_id);
    try std.testing.expectEqualStrings("other-work", retained.work_id);
    try std.testing.expectEqual(@as(usize, 2048), retained.max_result_bytes);
    try std.testing.expect(!retained.delivered);
    var feedback_options = options;
    feedback_options.invocation_id = "feedback-after-failed-start";
    const feedback = try runtime.executeManaged(alloc, &request, feedback_options);
    defer mem_utils.free(alloc, feedback.body);
    const expected = try model_contract.encodeResultAlloc(alloc, .{ .ok = false, .error_code = "state_unavailable" });
    defer mem_utils.free(alloc, expected);
    try std.testing.expectEqualStrings(expected, feedback.body);
    runtime.removeYielded(0, "other-child", "other-work");
    // Keep the regression bounded even when failed starts leave pending work.
    try std.testing.expectEqual(@as(usize, 0), runtime.yielded.items.len);
}

test "subagent failed start removes only its pending tuple for message" {
    try test_tier.requireSlow();
    try checkFailedStartBookkeeping();
}

const OverrideResolverFixture = struct {
    runs: usize = 0,
    observed_model: ?[]u8 = null,
    catalog: []const []const u8 = &.{ "openai/gpt-5.6-terra", "openai/gpt-5.6-terra-fast", "openai/gpt-6-astra" },

    fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
        return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
    }

    fn run(raw: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, _: domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.runs += 1;
        self.observed_model = std.testing.allocator.dupe(u8, turn.loaded.state.preferences.model) catch return error.ProviderFailed;
        if (!turn.worker.beginDirectProcessing(1)) return error.ProviderFailed;
        turn.commit(turn.active_work_id.?, .{ .assistant = .{
            .user = .{ .text = message.content },
            .assistant = @constCast("CHILD_OK"),
        } }, 0, 0, 2) catch return error.ProviderFailed;
        return .completed;
    }

    fn resolveModel(raw: ?*anyopaque, alloc: Allocator, raw_model: []const u8) Allocator.Error!model_contract.ModelCatalogMatch {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        return model_contract.matchCatalogModel(alloc, self.catalog, raw_model);
    }
};

fn overrideResolverFixtureRuntime(
    alloc: Allocator,
    fixture: *OverrideResolverFixture,
    sessions: *session_store.Store,
) !*Runtime {
    return Runtime.create(alloc, sessions, "override-parent", .{ .resolve_fn = OverrideResolverFixture.resolve }, .{ .context = fixture, .run_fn = OverrideResolverFixture.run });
}

test "model override resolves against the catalog before child creation" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try sessions.startWritableSession(alloc, .{
        .id = @constCast("override-parent"),
        .origin_workspace_root = @constCast(home),
        .workspace_root = @constCast(home),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{ .model = @constCast("parent-model"), .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    });
    defer parent.deinit(alloc);
    var fixture = OverrideResolverFixture{};
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &sessions);
    defer runtime.deinit();

    var request = try model_contract.validateRequest(alloc, .{ .run = .{ .task = "probe", .model = "terra-fast" } });
    defer request.deinit(alloc);
    const result = try testExecuteAwaitResult(runtime, arena, &request, .{
        .caller_id = "override-parent",
        .invocation_id = "override-resolve",
        .defaults = .{ .provider = test_bound_provider, .model = "parent-model", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .model_override_resolver = .{ .context = &fixture, .resolve_fn = OverrideResolverFixture.resolveModel },
    });

    try std.testing.expect(result.success);
    try std.testing.expect(std.mem.find(u8, result.body, "CHILD_OK") != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.runs);
    try std.testing.expectEqualStrings("openai/gpt-5.6-terra-fast", fixture.observed_model.?);
}

test "unknown and ambiguous model overrides reject before any child session" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try sessions.startWritableSession(alloc, .{
        .id = @constCast("override-parent"),
        .origin_workspace_root = @constCast(home),
        .workspace_root = @constCast(home),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{ .model = @constCast("parent-model"), .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    });
    defer parent.deinit(alloc);
    var fixture = OverrideResolverFixture{};
    defer if (fixture.observed_model) |model| alloc.free(model);
    const runtime = try overrideResolverFixtureRuntime(alloc, &fixture, &sessions);
    defer runtime.deinit();

    const options = ExecuteOptions{
        .caller_id = "override-parent",
        .invocation_id = "override-reject",
        .defaults = .{ .provider = test_bound_provider, .model = "parent-model", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .model_override_resolver = .{ .context = &fixture, .resolve_fn = OverrideResolverFixture.resolveModel },
    };

    var unknown = try model_contract.validateRequest(alloc, .{ .run = .{ .task = "probe", .model = "skldjf" } });
    defer unknown.deinit(alloc);
    const unknown_result = try runtime.executeManaged(arena, &unknown, options);
    try std.testing.expect(!unknown_result.success);
    try std.testing.expect(std.mem.find(u8, unknown_result.body, "\"error_code\":\"unknown_model\"") != null);
    try std.testing.expect(std.mem.find(u8, unknown_result.body, "skldjf") != null);
    // A name resembling nothing lists the catalog so the caller can choose.
    try std.testing.expect(std.mem.find(u8, unknown_result.body, "openai/gpt-6-astra") != null);

    var ambiguous = try model_contract.validateRequest(alloc, .{ .run = .{ .task = "probe", .model = "terra" } });
    defer ambiguous.deinit(alloc);
    const ambiguous_result = try runtime.executeManaged(arena, &ambiguous, options);
    try std.testing.expect(!ambiguous_result.success);
    try std.testing.expect(std.mem.find(u8, ambiguous_result.body, "\"error_code\":\"ambiguous_model\"") != null);
    try std.testing.expect(std.mem.find(u8, ambiguous_result.body, "openai/gpt-5.6-terra") != null);
    try std.testing.expect(std.mem.find(u8, ambiguous_result.body, "openai/gpt-5.6-terra-fast") != null);

    // Rejections never created or ran a child.
    try std.testing.expectEqual(@as(usize, 0), fixture.runs);
    var lock = try runtime.managed.state_store.acquireLock(alloc);
    defer lock.release();
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), registry.children.len);
}

const UsageRecordingFixture = struct {
    fn run(_: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, _: domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        recordProviderCall(turn) catch return error.ProviderFailed;
        if (!turn.worker.beginDirectProcessing(1)) return error.ProviderFailed;
        turn.commit(turn.active_work_id.?, .{ .assistant = .{
            .user = .{ .text = message.content },
            .assistant = @constCast("CHILD_OK"),
        } }, 0, 0, 2) catch return error.ProviderFailed;
        return .completed;
    }

    /// The same ledger call the gateway makes for one billed completion.
    fn recordProviderCall(turn: *execution.TurnContext) !void {
        const observation = try session.session_usage.InvocationObservation.begin(&turn.sessionRuntime().usage, .general);
        try observation.complete(std.testing.allocator, "child/model", .{
            .generation_id = "child-response-1",
            .billing = .{
                .created_at_ms = 1,
                .model = "child/model",
                .total_cost = 0.25,
                .input_tokens = 100,
                .output_tokens = 20,
                .cache_read_tokens = 0,
                .cache_write_tokens = 0,
                .reasoning_tokens = 0,
                .billable_web_search_calls = 0,
            },
        }, .{ .exact = model_provider.ProviderId.named("local") }, null);
    }
};

test "child provider usage is saved in the child session and counted once by the parent" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try sessions.startWritableSession(alloc, .{
        .id = @constCast("usage-parent"),
        .origin_workspace_root = @constCast(home),
        .workspace_root = @constCast(home),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{ .model = @constCast("parent-model"), .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    });
    defer parent.deinit(alloc);
    const runtime = try Runtime.create(alloc, &sessions, "usage-parent", .{ .resolve_fn = OverrideResolverFixture.resolve }, .{ .run_fn = UsageRecordingFixture.run });
    defer runtime.deinit();

    var request = try model_contract.validateRequest(alloc, .{ .run = .{ .task = "probe" } });
    defer request.deinit(alloc);
    const result = try testExecuteAwaitResult(runtime, arena_state.allocator(), &request, .{
        .caller_id = "usage-parent",
        .invocation_id = "usage-run",
        .defaults = .{ .provider = test_bound_provider, .model = "parent-model", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
    });
    try std.testing.expect(result.success);

    const children = try runtime.childUsageSnapshots(alloc);
    defer {
        for (children) |*child| child.deinit(alloc);
        alloc.free(children);
    }
    try std.testing.expectEqual(@as(usize, 1), children.len);
    try std.testing.expectEqual(@as(?u64, 1), children[0].request_count);
    try std.testing.expectEqual(@as(u64, 100), children[0].input_tokens);
    try std.testing.expectEqual(@as(f64, 0.25), children[0].total_cost);

    var parent_usage = session.session_usage.Usage.initFresh();
    defer parent_usage.deinit(alloc);
    const parent_call = try session.session_usage.InvocationObservation.begin(&parent_usage, .general);
    try parent_call.complete(alloc, "child/model", .{
        .generation_id = "parent-response-1",
        .billing = .{
            .created_at_ms = 1,
            .model = "child/model",
            .total_cost = 0.5,
            .input_tokens = 7,
            .output_tokens = 3,
            .cache_read_tokens = 0,
            .cache_write_tokens = 0,
            .reasoning_tokens = 0,
            .billable_web_search_calls = 0,
        },
    }, .{ .exact = model_provider.ProviderId.named("local") }, null);
    var report = try parent_usage.reportSnapshotIncluding(alloc, children);
    defer report.deinit(alloc);
    const totals = report.totals.?;
    try std.testing.expectEqual(@as(?u64, 2), totals.request_count);
    try std.testing.expectEqual(@as(u64, 130), totals.total_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 0.75), totals.total_cost, 1e-12);
    try std.testing.expectEqual(session.session_usage.usage_report.Completeness.complete, report.completeness);
    try std.testing.expectEqual(@as(usize, 1), report.models.len);
    try std.testing.expectEqual(@as(?u64, 2), report.models[0].totals.request_count);
}

/// Child runs wait for an explicit release, then commit full or cancelled text.
const BlockingChildFixture = struct {
    const names = [_][]const u8{ "alpha", "beta" };
    const answers = [_][]const u8{ "ALPHA_DONE", "BETA_DONE" };
    const partials = [_][]const u8{ "ALPHA_PARTIAL", "BETA_PARTIAL" };
    releases: [names.len]std.Io.Event = @splat(.unset),
    entered: [names.len]std.Io.Event = @splat(.unset),

    fn run(raw: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, _: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        const index = for (names, 0..) |name, index| {
            if (std.mem.find(u8, message.content, name) != null) break index;
        } else return error.ProviderFailed;
        if (!turn.worker.beginDirectProcessing(1)) return error.ProviderFailed;
        self.entered[index].set(io_mod.getIo());
        self.releases[index].waitUncancelable(io_mod.getIo());
        const cancelled = cancel.load(.seq_cst);
        turn.commit(turn.active_work_id.?, .{ .assistant = .{
            .user = .{ .text = message.content },
            .assistant = @constCast(if (cancelled) partials[index] else answers[index]),
        } }, 0, 0, 2) catch return error.ProviderFailed;
        return if (cancelled) error.Cancelled else .completed;
    }

    fn releaseAll(self: *@This()) void {
        for (&self.releases) |*event| event.set(io_mod.getIo());
    }
};

test "subagent pending acknowledgement and wait consume only the next child result" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try startBlockingTestParent(alloc, &sessions, home, "next-result-parent");
    defer parent.deinit(alloc);
    var fixture = BlockingChildFixture{};
    const runtime = try Runtime.create(alloc, &sessions, "next-result-parent", .{ .resolve_fn = OverrideResolverFixture.resolve }, .{ .context = &fixture, .run_fn = BlockingChildFixture.run });
    defer runtime.deinit();
    defer fixture.releaseAll();
    var alpha = try resourceTestCall(alloc, runtime, .{ .message = .{ .agent = "alpha", .message = "alpha task" } }, resourceTestOptions(runtime, "start-alpha"));
    defer alpha.deinit();
    var beta = try resourceTestCall(alloc, runtime, .{ .run = .{ .task = "beta task" } }, resourceTestOptions(runtime, "start-beta"));
    defer beta.deinit();
    for ([_]std.json.Value{ alpha.value, beta.value }) |ack| {
        try resourceTestOk(ack);
        try std.testing.expect(ack.object.get("pending").?.bool);
        try std.testing.expect(ack.object.get("child_id").?.string.len > 0);
        try std.testing.expect(ack.object.get("work_id").?.string.len > 0);
        try std.testing.expect(ack.object.get("result").? == .null);
        try std.testing.expect(ack.object.get("error_code").? == .null);
    }
    for (&fixture.entered) |*entered| try entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    // Cancel the newer child while its older sibling is still held.
    var cancelled = try resourceTestCall(alloc, runtime, .{ .cancel = .{ .agent = beta.value.object.get("child_id").?.string } }, resourceTestOptions(runtime, "cancel-beta"));
    defer cancelled.deinit();
    try resourceTestOk(cancelled.value);
    fixture.releases[1].set(io_mod.getIo());
    var next = try resourceTestCall(alloc, runtime, .{ .wait = .{} }, resourceTestOptions(runtime, "wait-beta"));
    defer next.deinit();
    try resourceTestError(next.value, "child_cancelled");
    try std.testing.expectEqualStrings(beta.value.object.get("child_id").?.string, next.value.object.get("child_id").?.string);
    try std.testing.expectEqualStrings(beta.value.object.get("work_id").?.string, next.value.object.get("work_id").?.string);
    try std.testing.expect(runtime.managed.hasRunningChild(alpha.value.object.get("child_id").?.string));
    try std.testing.expectEqual(@as(usize, 1), runtime.yielded.items.len);
    fixture.releases[0].set(io_mod.getIo());
    var last = try resourceTestCall(alloc, runtime, .{ .wait = .{} }, resourceTestOptions(runtime, "wait-alpha"));
    defer last.deinit();
    try resourceTestOk(last.value);
    try std.testing.expectEqualStrings(alpha.value.object.get("child_id").?.string, last.value.object.get("child_id").?.string);
    try std.testing.expectEqualStrings(alpha.value.object.get("work_id").?.string, last.value.object.get("work_id").?.string);
    try std.testing.expectEqualStrings("ALPHA_DONE", last.value.object.get("result").?.string);
    try std.testing.expectEqual(@as(usize, 0), runtime.yielded.items.len);
    var empty = try resourceTestCall(alloc, runtime, .{ .wait = .{} }, resourceTestOptions(runtime, "wait-consumed"));
    defer empty.deinit();
    try resourceTestOk(empty.value);
    try std.testing.expectEqualStrings("{\"children\":[]}", empty.value.object.get("result").?.string);
}

test "subagent wait with nothing running returns immediately and control actions are root only" {
    try test_tier.requireSlow();
    const Wait = struct {
        runtime: *Runtime,
        cancel: std.atomic.Value(bool) = .init(false),
        done: std.Io.Event = .unset,
        result: ?ManagedExecutionResult = null,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            defer self.done.set(io_mod.getIo());
            var options = resourceTestOptions(self.runtime, "empty-wait");
            options.cancel_flag = &self.cancel;
            self.result = testWait(self.runtime, self.runtime.alloc, options) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try startBlockingTestParent(alloc, &sessions, home, "empty-wait-parent");
    defer parent.deinit(alloc);
    var fixture = BlockingChildFixture{};
    const runtime = try Runtime.create(alloc, &sessions, "empty-wait-parent", .{ .resolve_fn = OverrideResolverFixture.resolve }, .{ .context = &fixture, .run_fn = BlockingChildFixture.run });
    defer runtime.deinit();
    var call = Wait{ .runtime = runtime };
    const thread = try std.Thread.spawn(.{}, Wait.run, .{&call});
    defer {
        call.cancel.store(true, .seq_cst);
        thread.join();
        if (call.result) |result| alloc.free(result.body);
    }
    try call.done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try std.testing.expect(call.failure == null);
    try std.testing.expect(call.result.?.success);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, call.result.?.body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("{\"children\":[]}", parsed.value.object.get("result").?.string);
    var options = resourceTestOptions(runtime, "foreign-control");
    options.caller_id = "foreign-child";
    var foreign_wait = try resourceTestCall(alloc, runtime, .{ .wait = .{} }, options);
    defer foreign_wait.deinit();
    try resourceTestError(foreign_wait.value, "caller_unavailable");
    var foreign_cancel = try resourceTestCall(alloc, runtime, .{ .cancel = .{ .agent = "missing" } }, options);
    defer foreign_cancel.deinit();
    try resourceTestError(foreign_cancel.value, "caller_unavailable");
}

const BlockingRunCall = struct {
    runtime: *Runtime,
    root_turn_id: u64 = 0,
    task: []const u8,
    invocation_id: []const u8,
    cancel_flag: std.atomic.Value(bool) = .init(false),

    fn execute(self: *@This()) !ManagedExecutionResult {
        var request = try model_contract.validateRequest(self.runtime.alloc, .{ .run = .{ .task = self.task } });
        defer request.deinit(self.runtime.alloc);
        return self.runtime.executeManaged(self.runtime.alloc, &request, .{
            .caller_id = self.runtime.root_id,
            .root_turn_id = self.root_turn_id,
            .invocation_id = self.invocation_id,
            .defaults = .{ .provider = test_bound_provider, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
            .max_result_bytes = 4096,
            .timestamp_ms = 1,
            .cancel_flag = &self.cancel_flag,
        });
    }
};

fn startBlockingTestParent(alloc: Allocator, sessions: *session_store.Store, home: []const u8, id: []const u8) !session_store.LoadedWritableSession {
    return sessions.startWritableSession(alloc, .{
        .id = @constCast(id),
        .origin_workspace_root = @constCast(home),
        .workspace_root = @constCast(home),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{ .model = @constCast("test"), .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    });
}

/// Admission installs the running slot before acknowledging the call.
fn runningChildForCall(runtime: *Runtime, alloc: Allocator, root_turn_id: u64, invocation_id: []const u8) !Runtime.ChildRef {
    var ref = (try runtime.childForCall(alloc, root_turn_id, invocation_id, null, null)) orelse return error.ChildUnavailable;
    errdefer ref.deinit(alloc);
    try std.testing.expect(ref.running);
    try std.testing.expect(runtime.managed.hasRunningChild(ref.id));
    return ref;
}

test "single child cancellation leaves another root's child running" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try startBlockingTestParent(alloc, &sessions, home, "cancel-parent");
    defer parent.deinit(alloc);
    var fixture = BlockingChildFixture{};
    const runtime = try Runtime.create(alloc, &sessions, "cancel-parent", .{ .resolve_fn = OverrideResolverFixture.resolve }, .{ .context = &fixture, .run_fn = BlockingChildFixture.run });
    defer runtime.deinit();
    var first = BlockingRunCall{ .runtime = runtime, .root_turn_id = 11, .task = "alpha task", .invocation_id = "call-alpha" };
    var second = BlockingRunCall{ .runtime = runtime, .root_turn_id = 22, .task = "beta task", .invocation_id = "call-beta" };
    defer fixture.releaseAll();
    const first_ack = try first.execute();
    defer alloc.free(first_ack.body);
    const second_ack = try second.execute();
    defer alloc.free(second_ack.body);
    try std.testing.expect(first_ack.success and second_ack.success);
    try std.testing.expect(std.mem.find(u8, first_ack.body, "\"pending\":true") != null);
    try std.testing.expect(std.mem.find(u8, second_ack.body, "\"pending\":true") != null);
    var first_ref = try runningChildForCall(runtime, alloc, first.root_turn_id, "call-alpha");
    defer first_ref.deinit(alloc);
    var second_ref = try runningChildForCall(runtime, alloc, second.root_turn_id, "call-beta");
    defer second_ref.deinit(alloc);
    try std.testing.expect(!std.mem.eql(u8, first_ref.id, second_ref.id));
    try std.testing.expect(first_ref.agent == null);
    try std.testing.expect(first_ref.outcome == null);
    try std.testing.expectEqual(first.root_turn_id, first_ref.root_turn_id);
    try std.testing.expectEqual(second.root_turn_id, second_ref.root_turn_id);
    for (&fixture.entered) |*entered| try entered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });

    try std.testing.expectError(error.ChildUnavailable, runtime.cancelChild(second.root_turn_id, first_ref.id, first_ref.work_id));
    try runtime.cancelChild(first.root_turn_id, first_ref.id, first_ref.work_id);
    fixture.releases[0].set(io_mod.getIo());
    const first_result = try testWait(runtime, alloc, resourceTestOptions(runtime, "wait-alpha"));
    defer alloc.free(first_result.body);
    try std.testing.expect(runtime.managed.hasRunningChild(second_ref.id));
    try std.testing.expect(!runtime.hasActiveRootWork(first.root_turn_id));
    try std.testing.expect(runtime.hasActiveRootWork(second.root_turn_id));
    fixture.releases[1].set(io_mod.getIo());
    const second_result = try testWait(runtime, alloc, resourceTestOptions(runtime, "wait-beta"));
    defer alloc.free(second_result.body);
    try std.testing.expect(!first_result.success);
    try std.testing.expect(std.mem.find(u8, first_result.body, "\"error_code\":\"cancelled_by_user\"") != null);
    try std.testing.expect(std.mem.find(u8, first_result.body, "The user cancelled this subagent before it finished.") != null);
    try std.testing.expect(std.mem.find(u8, first_result.body, "Partial result:\\nALPHA_PARTIAL") != null);
    try std.testing.expect(!first.cancel_flag.load(.seq_cst));

    try std.testing.expect(second_result.success);
    try std.testing.expect(std.mem.find(u8, second_result.body, "BETA_DONE") != null);
    try std.testing.expect(std.mem.find(u8, second_result.body, "cancelled_by_user") == null);
    try std.testing.expect(!second.cancel_flag.load(.seq_cst));

    var finished = (try runtime.childForCall(alloc, first.root_turn_id, "call-alpha", null, null)).?;
    defer finished.deinit(alloc);
    try std.testing.expectEqualStrings(first_ref.id, finished.id);
    try std.testing.expectEqualStrings(first_ref.work_id, finished.work_id);
    try std.testing.expect(!finished.running);
    try std.testing.expectEqual(@as(?child_state.Outcome, .cancelled), finished.outcome);
    try std.testing.expect(finished.user_cancelled);
    try std.testing.expectError(error.ChildUnavailable, runtime.cancelChild(first.root_turn_id, first_ref.id, first_ref.work_id));
    try std.testing.expectError(error.ChildUnavailable, runtime.cancelChild(second.root_turn_id, second_ref.id, second_ref.work_id));
    try std.testing.expectEqual(@as(usize, 0), runtime.user_cancels.items.len);
}

test "child state loads for running, finished, and missing children" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try startBlockingTestParent(alloc, &sessions, home, "state-parent");
    defer parent.deinit(alloc);
    var fixture = BlockingChildFixture{};
    const runtime = try Runtime.create(alloc, &sessions, "state-parent", .{ .resolve_fn = OverrideResolverFixture.resolve }, .{ .context = &fixture, .run_fn = BlockingChildFixture.run });
    defer runtime.deinit();
    try std.testing.expect(try runtime.childForCall(alloc, 0, "call-alpha", null, null) == null);
    const task = "alpha task\n" ++ "full task content " ** 20 ++ "\nlast task line";
    var call = BlockingRunCall{ .runtime = runtime, .task = task, .invocation_id = "call-alpha", .root_turn_id = 41 };
    defer fixture.releaseAll();
    const ack = try call.execute();
    defer alloc.free(ack.body);
    try std.testing.expect(ack.success);
    try std.testing.expect(std.mem.find(u8, ack.body, "\"pending\":true") != null);
    var ref = try runningChildForCall(runtime, alloc, 41, "call-alpha");
    defer ref.deinit(alloc);
    try std.testing.expectEqualStrings(task, ref.task.?);
    {
        var running = (try runtime.loadChildState(alloc, ref.id)).?;
        defer running.deinit(alloc);
        try std.testing.expectEqualStrings(ref.id, running.id);
        try std.testing.expect(assistantTextForWork(running.history, ref.work_id) == null);
    }
    var calls: [4]live_metrics.LiveCall = undefined;
    const view = runtime.liveChildCalls(41, ref.id, ref.work_id, &calls).?;
    try std.testing.expectEqual(@as(usize, 0), view.count);
    {
        var activity = (try runtime.childActivity(alloc, 0, "call-alpha", null, ack.body)).?;
        defer activity.deinit(alloc);
        try std.testing.expect(activity.running);
        try std.testing.expectEqual(@as(usize, 0), activity.calls.len);
        try std.testing.expect(activity.settled == null);
        try std.testing.expect(activity.answer == null);
    }

    fixture.releases[0].set(io_mod.getIo());
    const result = try testWait(runtime, alloc, resourceTestOptions(runtime, "wait-alpha"));
    defer alloc.free(result.body);
    try std.testing.expect(result.success);
    var finished_ref = (try runtime.childForCall(alloc, 0, "call-alpha", null, ack.body)).?;
    defer finished_ref.deinit(alloc);
    try std.testing.expect(!finished_ref.running);
    try std.testing.expect(finished_ref.task == null);
    try std.testing.expectEqual(@as(?child_state.Outcome, .completed), finished_ref.outcome);
    try std.testing.expectEqual(@as(u64, 41), finished_ref.root_turn_id);
    try std.testing.expectEqualStrings(ref.work_id, finished_ref.work_id);
    try std.testing.expect(try runtime.childForCall(alloc, 0, "unrelated-call", null, ack.body) == null);
    const wrong_work = try std.fmt.allocPrint(alloc, "{{\"child_id\":\"{s}\",\"work_id\":\"missing\"}}", .{ref.id});
    defer alloc.free(wrong_work);
    try std.testing.expect(try runtime.childForCall(alloc, 0, "call-alpha", null, wrong_work) == null);
    try std.testing.expect(runtime.liveChildCalls(0, ref.id, ref.work_id, &calls) == null);
    {
        var finished = (try runtime.loadChildState(alloc, ref.id)).?;
        defer finished.deinit(alloc);
        try std.testing.expectEqualStrings("ALPHA_DONE", assistantTextForWork(finished.history, finished_ref.work_id).?);
    }
    try std.testing.expect(try runtime.loadChildState(alloc, "01J00000000000000000000099") == null);
    try std.testing.expect(runtime.liveChildCalls(0, "01J00000000000000000000099", "missing-work", &calls) == null);
    {
        var activity = (try runtime.childActivity(alloc, 0, "call-alpha", null, ack.body)).?;
        defer activity.deinit(alloc);
        try std.testing.expect(!activity.running);
        try std.testing.expectEqual(@as(usize, 0), activity.calls.len);
        try std.testing.expectEqual(@as(@TypeOf(activity.settled), .done), activity.settled);
        try std.testing.expectEqualStrings("ALPHA_DONE", activity.answer.?);
    }
    try std.testing.expect(try runtime.childActivity(alloc, 0, "call-missing", null, null) == null);
}

fn formatFailedResult(alloc: Allocator, failure: ?[]const u8, partial: ?[]const u8) ![]u8 {
    const reason = failure orelse "failure reason unavailable";
    const text = partial orelse "";
    return std.fmt.allocPrint(alloc, "Subagent failed: {s}. Earlier tool calls may have completed; their effects are not rolled back.{s}{s}", .{
        reason,
        if (text.len > 0) "\n\nPartial result:\n" else "",
        text,
    });
}

fn terminalResult(
    observation: managed_owner.Observation,
    result: ?[]const u8,
) model_contract.Result {
    return switch (observation.outcome orelse return .{
        .ok = false,
        .result = result,
        .error_code = "child_result_unavailable",
    }) {
        .completed => if (result != null) .{
            .ok = true,
            .result = result,
        } else .{
            .ok = false,
            .error_code = "child_result_unavailable",
        },
        .failed => .{
            .ok = false,
            .result = result,
            .error_code = "child_failed",
        },
        .cancelled => .{
            .ok = false,
            .result = result,
            .error_code = "child_cancelled",
        },
        .interrupted => .{
            .ok = false,
            .result = result,
            .error_code = "child_interrupted",
        },
    };
}

fn managedAdmissionReady(
    alloc: Allocator,
    child_id: []const u8,
) !Runtime.ManagedAdmission {
    return .{ .ready = .{ .child_id = try mem_utils.dupe(alloc, child_id) } };
}

fn managedAdmissionRejected(
    alloc: Allocator,
    child_id: ?[]const u8,
    code: []const u8,
) !Runtime.ManagedAdmission {
    return .{ .rejected = .{
        .child_id = if (child_id) |value| try mem_utils.dupe(alloc, value) else null,
        .code = code,
    } };
}

fn makeManagedWork(
    alloc: Allocator,
    operation_id: []const u8,
    request_fingerprint: [32]u8,
    request: model_contract.Request,
    options: ExecuteOptions,
) !child_state.ActiveWork {
    const message = switch (request) {
        .run => |value| value.task,
        .message => |value| value.message,
        else => unreachable,
    };
    const id = try mem_utils.dupe(alloc, operation_id);
    errdefer mem_utils.free(alloc, id);
    const owned_message = try mem_utils.dupe(alloc, message);
    errdefer mem_utils.free(alloc, owned_message);
    const root_context = if (options.root_user_intent_context.len == 0)
        &.{}
    else
        try mem_utils.dupe(alloc, options.root_user_intent_context);
    errdefer if (root_context.len > 0) mem_utils.free(alloc, root_context);
    return .{
        .id = id,
        .root_turn_id = options.root_turn_id,
        .request_fingerprint = request_fingerprint,
        .message = owned_message,
        .root_user_intent_context = @constCast(root_context),
        .root_user_messages = try domain.cloneStrings(alloc, options.root_user_messages),
        .root_user_evidence_complete = options.root_user_evidence_complete,
        .permission_mode = options.parent_permission_mode,
        .created_at_ms = options.timestamp_ms,
    };
}

fn assistantTextForWork(
    history: []const types.HistoryTurn,
    work_id: []const u8,
) ?[]const u8 {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        const candidate = history[index];
        const candidate_work_id = session.historyTurnWorkId(candidate) orelse continue;
        if (!std.mem.eql(u8, candidate_work_id, work_id)) continue;
        return switch (candidate) {
            .assistant => |value| value.assistant,
            .interrupted => |value| value.assistant orelse "",
            .compacted_summary => null,
        };
    }
    return null;
}

/// Builds the parent-facing guidance for a rejected model override.
fn modelOverrideFailureMessage(
    alloc: Allocator,
    comptime kind: enum { ambiguous, unknown, unmatched },
    raw_model: []const u8,
    candidates: []const []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    const writer = &out.writer;
    switch (kind) {
        .ambiguous => {
            try writer.print("model override '{s}' matches multiple catalog models: ", .{raw_model});
            try writeModelList(writer, candidates);
            try writer.writeAll(". Retry with an exact catalog model ID.");
        },
        .unknown => {
            try writer.print("unknown model override '{s}'. Closest catalog matches: ", .{raw_model});
            try writeModelList(writer, candidates);
            try writer.writeAll(". Use an exact catalog model ID, or omit model to inherit the parent's model.");
        },
        .unmatched => {
            try writer.print("unknown model override '{s}'; no catalog model resembles it. Available catalog models: ", .{raw_model});
            try writeModelList(writer, candidates);
            try writer.writeAll(". Use one of these IDs, or omit model to inherit the parent's model.");
        },
    }
    return out.toOwnedSlice();
}

fn writeModelList(writer: *std.Io.Writer, ids: []const []const u8) !void {
    for (ids, 0..) |id, index| {
        if (index > 0) try writer.writeAll(", ");
        try writer.writeAll(id);
    }
}

/// Resolves the defaults used to seed a new child session. When the override
/// passed catalog resolution, `resolved_model` is the canonical catalog ID and
/// wins over the raw override text. The returned value borrows the override or
/// resolved model; the request, the resolved model, and the original defaults
/// must outlive the result.
fn effectiveDefaults(
    defaults: Defaults,
    override: model_contract.Override,
    resolved_model: ?[]const u8,
) Defaults {
    var resolved = defaults;
    if (override.model) |model| resolved.model = resolved_model orelse model;
    if (override.effort) |effort| resolved.effort = effort;
    return resolved;
}

fn freshChildState(
    alloc: Allocator,
    child_id: []const u8,
    workspace_root: []const u8,
    work_id: []const u8,
    defaults: Defaults,
) !session_codec.DurableSessionState {
    const now = io_mod.milliTimestamp();
    const id = try mem_utils.dupe(alloc, child_id);
    errdefer mem_utils.free(alloc, id);
    const origin = try mem_utils.dupe(alloc, workspace_root);
    errdefer mem_utils.free(alloc, origin);
    const workspace = try mem_utils.dupe(alloc, workspace_root);
    errdefer mem_utils.free(alloc, workspace);
    const model = try mem_utils.dupe(alloc, defaults.model);
    errdefer mem_utils.free(alloc, model);
    const last_subagent_work_id = try mem_utils.dupe(alloc, work_id);
    errdefer mem_utils.free(alloc, last_subagent_work_id);
    return .{
        .id = id,
        .origin_workspace_root = origin,
        .workspace_root = workspace,
        .created_at_ms = now,
        .updated_at_ms = now,
        .conversation_language = defaults.conversation_language,
        .preferences = .{
            .provider = defaults.provider,
            .model = model,
            .effort = defaults.effort,
            .fast_mode = defaults.fast_mode,
        },
        .history = try alloc.alloc(types.HistoryTurn, 0),
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .last_subagent_work_id = last_subagent_work_id,
        .subagent_child = true,
    };
}

fn captureAdmission(
    raw: ?*anyopaque,
    alloc: Allocator,
    request: execution.CaptureRequest,
) execution.ServiceError!domain.AdmissionSnapshot {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    var snapshot = self.authority_resolver.resolve(alloc, request.child_id) catch
        return error.AdmissionFailed;
    defer snapshot.deinit(alloc);
    return domain.captureAdmission(alloc, .{
        .parent_id = request.parent_id,
        .root_turn_id = request.root_turn_id,
        .source_id = request.source_id,
        .model = request.preferences.model,
        .provider = request.preferences.provider,
        .effort = request.preferences.effort,
        .permission_mode = snapshot.permission_mode,
        .tool_names = snapshot.tools,
        .rules = snapshot.rules,
        .grants = snapshot.grants,
        .permission_state = snapshot.permission_state,
        .integration_names = snapshot.integrations,
        .authority_generation = if (snapshot.mcp_view) |view|
            mcp_access.authorityGeneration(view)
        else
            0,
        .mcp_view = snapshot.mcp_view,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.AdmissionFailed,
    };
}

fn runChild(
    raw: ?*anyopaque,
    turn: *execution.TurnContext,
    message: domain.QueuedMessage,
    admission: domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) execution.ServiceError!execution.RunOutcome {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    return self.child_runner.run_fn(
        self.child_runner.context,
        turn,
        message,
        admission,
        cancel,
    );
}

pub const ModePolicy = union(enum) {
    full,
    active: struct {
        registry: mode_registry.Registry,
        id: []const u8,
    },

    fn allows(
        self: ModePolicy,
        tool_set: tool_set_contract.ToolSet,
        tool_name: []const u8,
    ) bool {
        return switch (self) {
            .full => true,
            .active => |active| active.registry.toolAllowed(
                tool_set,
                active.id,
                tool_name,
            ),
        };
    }
};

pub const CapabilityPolicy = struct {
    tool_set: tool_set_contract.ToolSet,
    mode: ModePolicy,
};

pub fn captureHostAuthorityWithMcpView(
    alloc: Allocator,
    policy: CapabilityPolicy,
    integration_names: []const []const u8,
    rules: types.PermissionRuleSet,
    grants: []const types.PermissionGrant,
    permission_state: session_permission_state.State,
    mcp_view: ?*const mcp_access.View,
) !authority.HostAuthority {
    var tool_names: std.ArrayList([]const u8) = .empty;
    defer tool_names.deinit(alloc);
    for (policy.tool_set.registry.tools) |registered_tool| {
        if (!policy.mode.allows(policy.tool_set, registered_tool.name)) continue;
        if (permissions.rulesDenyAllTargetsForTool(rules, registered_tool.name)) continue;
        try tool_names.append(alloc, registered_tool.name);
    }
    return authority.HostAuthority.captureWithPermissionStateAndMcpView(
        alloc,
        tool_names.items,
        integration_names,
        rules,
        grants,
        permission_state,
        mcp_view,
    );
}

test "yielded results and acknowledgements stay with their root and exact work" {
    const alloc = std.testing.allocator;
    var runtime = Runtime{ .alloc = alloc, .sessions = undefined, .root_id = undefined, .host_authority = undefined, .child_runner = undefined, .approvals = undefined, .authority_resolver = undefined, .managed = undefined };
    runtime.managed = .{ .alloc = alloc, .sessions = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer runtime.managed.deinit();
    defer runtime.yielded.deinit(alloc);
    defer runtime.cancelYielded();
    try runtime.retainYielded(11, "reviewer", "work-a", 4096, 64);
    runtime.acknowledgeYielded(11, "reviewer", "work-a");
    try std.testing.expect(runtime.hasPendingYielded(11));
    runtime.yielded.items[0].result = .{ .success = true, .body = try alloc.dupe(u8, "A_DONE") };
    try runtime.retainYielded(22, "reviewer", "work-b", 4096, 64);
    runtime.yielded.items[1].result = .{ .success = true, .body = try alloc.dupe(u8, "B_DONE") };
    try runtime.retainYielded(22, "other-child", "work-c", 4096, 64);
    runtime.yielded.items[2].result = .{ .success = true, .body = try alloc.dupe(u8, "C_DONE") };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const first = try runtime.prepareYielded(arena.allocator(), 11);
    try std.testing.expectEqual(@as(usize, 1), first.len);
    try std.testing.expectEqual(@as(u64, 11), first[0].root_turn_id);
    try std.testing.expectEqualStrings("A_DONE", first[0].body);
    const second = try runtime.prepareYielded(arena.allocator(), 22);
    try std.testing.expectEqual(@as(usize, 2), second.len);
    try std.testing.expectEqual(@as(u64, 22), second[0].root_turn_id);
    try std.testing.expectEqualStrings("B_DONE", second[0].body);
    try std.testing.expectEqualStrings("C_DONE", second[1].body);
    runtime.acknowledgeYielded(11, "reviewer", "work-b");
    runtime.acknowledgeYielded(22, "reviewer", "work-a");
    runtime.acknowledgeYielded(11, "other-child", "work-a");
    try std.testing.expect(runtime.hasPendingYielded(11));
    try std.testing.expect(runtime.hasPendingYielded(22));
    runtime.acknowledgeYielded(11, "reviewer", "work-a");
    try std.testing.expect(!runtime.hasPendingYielded(11));
    try std.testing.expect(runtime.hasPendingYielded(22));
    runtime.removeYielded(11, "reviewer", "work-a");
    try std.testing.expectEqual(@as(usize, 2), runtime.yielded.items.len);
    try std.testing.expect(runtime.hasPendingYielded(22));
}

test "terminal named child cannot advance roots and independent child results remain isolated" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try startBlockingTestParent(alloc, &sessions, home, "overlap-parent");
    defer parent.deinit(alloc);
    var fixture = BlockingChildFixture{};
    const Host = struct {
        fn resolve(_: ?*anyopaque, allocator: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(allocator, &.{}, &.{}, .{}, &.{});
        }
        fn execute(runtime: *Runtime, root_turn_id: u64, worker: *worker_runtime.WorkerRuntime, agent: []const u8, text: []const u8) !ManagedExecutionResult {
            var request = try model_contract.validateRequest(runtime.alloc, .{ .message = .{ .agent = agent, .message = text } });
            defer request.deinit(runtime.alloc);
            return runtime.executeManaged(runtime.alloc, &request, .{
                .caller_id = runtime.root_id,
                .root_turn_id = root_turn_id,
                .invocation_id = "reused-provider-call",
                .defaults = .{ .provider = test_bound_provider, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
                .max_result_bytes = 4096,
                .timestamp_ms = 1,
                .steering_worker = worker,
            });
        }
        fn steer(worker: *worker_runtime.WorkerRuntime, allocator: Allocator, root_turn_id: u64) !void {
            try std.testing.expect(worker.beginDirectProcessing(root_turn_id));
            const prompt = worker_runtime.QueuedPrompt{
                .prompt = try allocator.dupe(u8, "continue root"),
                .images = &.{},
                .model = &.{},
                .api_key = &.{},
                .permission_mode = .ask,
                .history = &.{},
                .grants = &.{},
            };
            errdefer worker_runtime.freeQueuedPrompt(allocator, prompt);
            try std.testing.expect(try worker.admitActiveSteering(allocator, prompt));
        }
    };
    const runtime = try Runtime.create(alloc, &sessions, "overlap-parent", .{ .resolve_fn = Host.resolve }, .{ .context = &fixture, .run_fn = BlockingChildFixture.run });
    defer runtime.deinit();
    defer fixture.releaseAll();
    var first_worker = worker_runtime.WorkerRuntime{};
    defer first_worker.deinit(alloc);
    var second_worker = worker_runtime.WorkerRuntime{};
    defer second_worker.deinit(alloc);
    try Host.steer(&first_worker, alloc, 11);
    try Host.steer(&second_worker, alloc, 22);
    const first = try Host.execute(runtime, 11, &first_worker, "reviewer", "alpha task");
    defer alloc.free(first.body);
    try std.testing.expect(first.success);
    try std.testing.expect(std.mem.find(u8, first.body, "\"pending\":true") != null);
    var first_ref = (try runtime.childForCall(alloc, 11, "reused-provider-call", "reviewer", null)).?;
    defer first_ref.deinit(alloc);
    const feedback = try Host.execute(runtime, 22, &second_worker, "reviewer", "beta task");
    defer alloc.free(feedback.body);
    try std.testing.expect(feedback.success);
    const queued = try model_contract.encodeResultAlloc(alloc, model_contract.feedbackResult(.queued));
    defer alloc.free(queued);
    try std.testing.expectEqualStrings(queued, feedback.body);
    // A later feedback row is an entry into the same live child, not a
    // separate (already-settled) work item named after the feedback invocation.
    var feedback_ref = (try runtime.childForCall(alloc, 22, "reused-provider-call", "reviewer", feedback.body)).?;
    defer feedback_ref.deinit(alloc);
    try std.testing.expect(feedback_ref.running);
    try std.testing.expectEqual(first_ref.root_turn_id, feedback_ref.root_turn_id);
    try std.testing.expectEqualStrings(first_ref.id, feedback_ref.id);
    try std.testing.expectEqualStrings(first_ref.work_id, feedback_ref.work_id);
    try std.testing.expectEqualStrings("alpha task", feedback_ref.task.?);
    var feedback_calls: [1]live_metrics.LiveCall = undefined;
    try std.testing.expect(runtime.liveChildCalls(feedback_ref.root_turn_id, feedback_ref.id, feedback_ref.work_id, &feedback_calls) != null);
    var feedback_activity = (try runtime.childActivity(alloc, 22, "reused-provider-call", "reviewer", feedback.body)).?;
    defer feedback_activity.deinit(alloc);
    try std.testing.expect(feedback_activity.running);
    // Later turns may steer this session's live child without rebinding its work.
    var original = (try runtime.childForCall(alloc, 11, "reused-provider-call", "reviewer", null)).?;
    defer original.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 11), original.root_turn_id);
    try std.testing.expectEqualStrings(first_ref.id, original.id);
    try std.testing.expectEqualStrings(first_ref.work_id, original.work_id);
    fixture.releases[0].set(io_mod.getIo());
    const first_result = try testWait(runtime, alloc, resourceTestOptions(runtime, "wait-first"));
    defer alloc.free(first_result.body);
    try std.testing.expect(first_result.success);
    try std.testing.expect(std.mem.find(u8, first_result.body, "ALPHA_DONE") != null);
    const rejected = try Host.execute(runtime, 22, &second_worker, "reviewer", "must not revive");
    defer alloc.free(rejected.body);
    try std.testing.expect(!rejected.success);
    try std.testing.expect(std.mem.find(u8, rejected.body, "child_finished") != null);
    const second = try Host.execute(runtime, 22, &second_worker, "reviewer-descendant", "beta task");
    defer alloc.free(second.body);
    try std.testing.expect(second.success);
    try std.testing.expect(std.mem.find(u8, second.body, "\"pending\":true") != null);
    var second_ref = (try runtime.childForCall(alloc, 22, "reused-provider-call", "reviewer-descendant", null)).?;
    defer second_ref.deinit(alloc);
    try std.testing.expect(!std.mem.eql(u8, first_ref.id, second_ref.id));
    try std.testing.expect(!std.mem.eql(u8, first_ref.work_id, second_ref.work_id));
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const old_results = try runtime.prepareYielded(arena.allocator(), 11);
    try std.testing.expectEqual(@as(usize, 0), old_results.len);
    runtime.acknowledgeYielded(11, second_ref.id, second_ref.work_id);
    try std.testing.expect(runtime.hasPendingYielded(22));
    try std.testing.expectError(error.ChildUnavailable, runtime.cancelChild(11, first_ref.id, first_ref.work_id));
    try std.testing.expect(runtime.managed.hasRunningChild(second_ref.id));
    try std.testing.expect(runtime.hasPendingYielded(22));
    fixture.releases[1].set(io_mod.getIo());
    const second_result = try testWait(runtime, alloc, resourceTestOptions(runtime, "wait-second"));
    defer alloc.free(second_result.body);
    try std.testing.expect(second_result.success);
    try std.testing.expect(std.mem.find(u8, second_result.body, "BETA_DONE") != null);
    try std.testing.expect(std.mem.find(u8, second_result.body, "ALPHA_DONE") == null);
    try std.testing.expectEqual(@as(usize, 0), (try runtime.prepareYielded(arena.allocator(), 22)).len);
    try std.testing.expect(!runtime.hasPendingYielded(22));
}

const ConcurrencyCapFixture = struct {
    const child_count = 34;
    const task_prefix = "cap-held-";
    const Accepted = struct {
        acknowledgement: std.json.Parsed(std.json.Value),
        index: usize,
        root_turn_id: u64,
        named: bool,
        phase: ?child_state.Phase = .running,
    };

    entered: [child_count]std.Io.Event = @splat(.unset),
    releases: [child_count]std.Io.Event = @splat(.unset),

    fn run(raw: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, _: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (!std.mem.startsWith(u8, message.content, task_prefix)) return error.ProviderFailed;
        const index = std.fmt.parseInt(usize, message.content[task_prefix.len..], 10) catch return error.ProviderFailed;
        if (index >= child_count or !turn.worker.beginDirectProcessing(1)) return error.ProviderFailed;
        self.entered[index].set(io_mod.getIo());
        self.releases[index].waitUncancelable(io_mod.getIo());
        if (cancel.load(.seq_cst)) return error.Cancelled;
        turn.commit(turn.active_work_id.?, .{ .assistant = .{
            .user = .{ .text = message.content },
            .assistant = message.content,
        } }, 0, 0, 2) catch return error.ProviderFailed;
        return .completed;
    }

    fn releaseAll(self: *@This()) void {
        for (&self.releases) |*event| event.set(io_mod.getIo());
    }

    fn waitEntered(self: *@This(), index: usize) !void {
        try self.entered[index].waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    }

    fn start(alloc: Allocator, runtime: *Runtime, index: usize, root_turn_id: u64, named: bool) !Accepted {
        var task_buf: [32]u8 = undefined;
        const task = try std.fmt.bufPrint(&task_buf, task_prefix ++ "{d}", .{index});
        var agent_buf: [32]u8 = undefined;
        const agent = try std.fmt.bufPrint(&agent_buf, "cap-worker-{d}", .{index});
        var invocation_buf: [32]u8 = undefined;
        const invocation = try std.fmt.bufPrint(&invocation_buf, "cap-start-{d}", .{index});
        var options = resourceTestOptions(runtime, invocation);
        options.root_turn_id = root_turn_id;
        const input: model_contract.RequestInput = if (named)
            .{ .message = .{ .agent = agent, .message = task } }
        else
            .{ .run = .{ .task = task } };
        var acknowledgement = try resourceTestCall(alloc, runtime, input, options);
        errdefer acknowledgement.deinit();
        try resourceTestOk(acknowledgement.value);
        try std.testing.expect(acknowledgement.value.object.get("pending").?.bool);
        try std.testing.expect(acknowledgement.value.object.get("child_id").?.string.len > 0);
        try std.testing.expect(acknowledgement.value.object.get("work_id").?.string.len > 0);
        return .{ .acknowledgement = acknowledgement, .index = index, .root_turn_id = root_turn_id, .named = named };
    }

    fn expectLive(alloc: Allocator, runtime: *Runtime, accepted: []const Accepted) !void {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const live = try runtime.liveChildren(arena.allocator());
        var active_count: usize = 0;
        var running_count: usize = 0;
        for (accepted) |expected| {
            const child_id = expected.acknowledgement.value.object.get("child_id").?.string;
            const actual: ?Runtime.LiveChild = for (live) |child| {
                if (std.mem.eql(u8, child.child_id, child_id)) break child;
            } else null;
            if (expected.phase) |phase| {
                active_count += 1;
                try std.testing.expect(actual != null);
                const child = actual.?;
                try std.testing.expectEqual(phase, child.phase);
                try std.testing.expectEqual(expected.root_turn_id, child.root_turn_id);
                try std.testing.expectEqualStrings(expected.acknowledgement.value.object.get("work_id").?.string, child.work_id);
                var task_buf: [32]u8 = undefined;
                try std.testing.expectEqualStrings(try std.fmt.bufPrint(&task_buf, task_prefix ++ "{d}", .{expected.index}), child.task);
                if (expected.named) {
                    var agent_buf: [32]u8 = undefined;
                    try std.testing.expect(child.agent != null);
                    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&agent_buf, "cap-worker-{d}", .{expected.index}), child.agent.?);
                } else {
                    try std.testing.expect(child.agent == null);
                }
                if (phase == .queued) try std.testing.expect(child.status.phase == .queued);
                if (phase == .running) running_count += 1;
            } else {
                try std.testing.expect(actual == null);
            }
        }
        try std.testing.expectEqual(active_count, live.len);
        try std.testing.expectEqual(@as(usize, 32), running_count);
    }

    fn expectNextResult(alloc: Allocator, runtime: *Runtime, expected: Accepted, wait_root_turn_id: u64) !void {
        const observed = try runtime.managed.wait(
            expected.root_turn_id,
            expected.acknowledgement.value.object.get("child_id").?.string,
            expected.acknowledgement.value.object.get("work_id").?.string,
            .{ .clock = .awake, .raw = .fromSeconds(5) },
        );
        try std.testing.expectEqual(@as(?child_state.Outcome, .completed), observed.outcome);
        var options = resourceTestOptions(runtime, "cap-wait");
        options.root_turn_id = wait_root_turn_id;
        var result = try resourceTestCall(alloc, runtime, .{ .wait = .{} }, options);
        defer result.deinit();
        try resourceTestOk(result.value);
        try std.testing.expectEqualStrings(expected.acknowledgement.value.object.get("child_id").?.string, result.value.object.get("child_id").?.string);
        try std.testing.expectEqualStrings(expected.acknowledgement.value.object.get("work_id").?.string, result.value.object.get("work_id").?.string);
        var task_buf: [32]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&task_buf, task_prefix ++ "{d}", .{expected.index}), result.value.object.get("result").?.string);
    }
};

test "subagent concurrency cap and FIFO queue span root turns in one session" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try startBlockingTestParent(alloc, &sessions, home, "session-cap-parent");
    defer parent.deinit(alloc);
    var fixture = ConcurrencyCapFixture{};
    const runtime = try Runtime.create(alloc, &sessions, "session-cap-parent", .{ .resolve_fn = OverrideResolverFixture.resolve }, .{ .context = &fixture, .run_fn = ConcurrencyCapFixture.run });
    defer runtime.deinit();
    defer fixture.releaseAll();
    var accepted: [ConcurrencyCapFixture.child_count]ConcurrencyCapFixture.Accepted = undefined;
    var accepted_count: usize = 0;
    defer for (accepted[0..accepted_count]) |*child| child.acknowledgement.deinit();
    for (0..accepted.len) |index| {
        const root_turn_id: u64 = if (index < 16) 11 else if (index < 32) 22 else if (index == 32) 33 else 44;
        const named = (index >= 16 and index < 32) or index == 33;
        accepted[index] = try ConcurrencyCapFixture.start(alloc, runtime, index, root_turn_id, named);
        accepted_count += 1;
        if (index < 32) {
            try fixture.waitEntered(index);
        } else {
            accepted[index].phase = .queued;
        }
    }
    try std.testing.expect(!fixture.entered[32].isSet());
    try std.testing.expect(!fixture.entered[33].isSet());
    try ConcurrencyCapFixture.expectLive(alloc, runtime, &accepted);

    fixture.releases[16].set(io_mod.getIo());
    try fixture.waitEntered(32);
    try std.testing.expect(!fixture.entered[33].isSet());
    accepted[16].phase = null;
    accepted[32].phase = .running;
    try ConcurrencyCapFixture.expectLive(alloc, runtime, &accepted);
    try ConcurrencyCapFixture.expectNextResult(alloc, runtime, accepted[16], 11);

    fixture.releases[0].set(io_mod.getIo());
    try fixture.waitEntered(33);
    accepted[0].phase = null;
    accepted[33].phase = .running;
    try ConcurrencyCapFixture.expectLive(alloc, runtime, &accepted);
    try ConcurrencyCapFixture.expectNextResult(alloc, runtime, accepted[0], 33);
}

const ResourceControlFixture = struct {
    runtime: ?*Runtime = null,
    runs: usize = 0,
    permission: types.PermissionMode = .full_access,
    grant_target: []const u8 = "current-parent",
    probe: ?*const fn (*@This(), *execution.TurnContext, domain.AdmissionSnapshot, *std.atomic.Value(bool)) anyerror!void = null,
    probe_error: ?anyerror = null,
    snapshot_id: ?[]const u8 = null,

    fn resolve(raw: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        return authority.HostAuthority.capture(alloc, &.{ "read_file", "subagent" }, &.{}, .{}, &.{.{ .tool_name = @constCast("read_file"), .target_path = @constCast(self.grant_target) }}) catch return error.OutOfMemory;
    }

    fn run(raw: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, admission: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.runs += 1;
        if (admission.permission_mode != self.permission or admission.grants.len != 1 or !std.mem.eql(u8, admission.grants[0].target_path, self.grant_target)) return error.AdmissionFailed;
        if (self.probe) |probe| probe(self, turn, admission, cancel) catch |err| {
            self.probe_error = err;
            return error.ProviderFailed;
        };
        turn.commit(message.id, .{ .assistant = .{ .user = .{ .text = @constCast(message.content) }, .assistant = @constCast(message.content) } }, 0, 0, 2) catch return error.ProviderFailed;
        return .completed;
    }
};

fn resourceTestParent(alloc: Allocator, sessions: *session_store.Store, id: []const u8) !session_store.LoadedWritableSession {
    return sessions.startWritableSession(alloc, .{
        .id = @constCast(id),
        .origin_workspace_root = sessions.workspace_root,
        .workspace_root = sessions.workspace_root,
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{ .model = @constCast("test"), .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    });
}

fn resourceTestOptions(runtime: *Runtime, invocation: []const u8) ExecuteOptions {
    return .{ .caller_id = runtime.root_id, .root_turn_id = 77, .invocation_id = invocation, .defaults = .{ .provider = test_bound_provider, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") }, .max_result_bytes = 4096, .timestamp_ms = 10 };
}

fn resourceTestCall(alloc: Allocator, runtime: *Runtime, input: model_contract.RequestInput, options: ExecuteOptions) !std.json.Parsed(std.json.Value) {
    var request = try model_contract.validateRequest(alloc, input);
    defer request.deinit(alloc);
    const result = try runtime.executeManaged(alloc, &request, options);
    defer mem_utils.free(alloc, result.body);
    return std.json.parseFromSlice(std.json.Value, alloc, result.body, .{ .allocate = .alloc_always });
}

fn resourceTestOk(result: std.json.Value) !void {
    try std.testing.expect(result.object.get("ok").?.bool);
}

fn resourceTestError(result: std.json.Value, code: []const u8) !void {
    try std.testing.expect(!result.object.get("ok").?.bool);
    try std.testing.expectEqualStrings(code, result.object.get("error_code").?.string);
}

test "subagent resources create owned idle children across parents without authority or comment leakage" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent_a = try resourceTestParent(alloc, &sessions, "resource-parent-a");
    defer parent_a.deinit(alloc);
    var parent_b = try resourceTestParent(alloc, &sessions, "resource-parent-b");
    defer parent_b.deinit(alloc);
    var fixture_a = ResourceControlFixture{ .grant_target = "parent-a-only" };
    var fixture_b = ResourceControlFixture{ .grant_target = "parent-b-only", .permission = .ask };
    const a = try Runtime.create(alloc, &sessions, "resource-parent-a", .{ .context = &fixture_a, .resolve_fn = ResourceControlFixture.resolve }, .{ .context = &fixture_a, .run_fn = ResourceControlFixture.run });
    defer a.deinit();
    fixture_a.runtime = a;
    const b = try Runtime.create(alloc, &sessions, "resource-parent-b", .{ .context = &fixture_b, .resolve_fn = ResourceControlFixture.resolve }, .{ .context = &fixture_b, .run_fn = ResourceControlFixture.run });
    defer b.deinit();
    fixture_b.runtime = b;

    var first = try resourceTestCall(alloc, a, .{ .message = .{ .agent = "reviewer", .message = "SAVED_CHILD_CONTEXT", .instructions = "Keep the saved review definition." } }, resourceTestOptions(a, "first"));
    defer first.deinit();
    try resourceTestOk(first.value);
    const first_completion = try testWait(a, alloc, resourceTestOptions(a, "wait-first"));
    defer alloc.free(first_completion.body);
    try std.testing.expect(first_completion.success);
    var saved = try resourceTestCall(alloc, a, .{ .snapshot = .{ .agent = "reviewer", .label = "baseline" } }, resourceTestOptions(a, "capture"));
    defer saved.deinit();
    try resourceTestOk(saved.value);
    const snapshot_id = saved.value.object.get("snapshot_id").?.string;
    const source_id = saved.value.object.get("child_id").?.string;
    var forked = try resourceTestCall(alloc, a, .{ .fork = .{ .snapshot = snapshot_id, .agent = "forked" } }, resourceTestOptions(a, "fork"));
    defer forked.deinit();
    try resourceTestOk(forked.value);
    var registry = try a.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    const fork_child = registry.findPersistent("forked").?;
    try std.testing.expect(fork_child.phase == .idle and fork_child.active == null and fork_child.last_work_id == null);
    try std.testing.expect(!std.mem.eql(u8, fork_child.id, source_id));
    try std.testing.expectEqualStrings(snapshot_id, fork_child.origin.?.snapshot_id);
    try std.testing.expect(try a.managed.state_store.ownsChildSession(alloc, fork_child.id));
    try std.testing.expect(try child_state.isManagedChildSession(sessions, alloc, fork_child.id));
    var comment = try resourceTestCall(alloc, a, .{ .comment = .{ .agent = "forked", .message = "PARENT_LOCAL_METADATA_ONLY" } }, resourceTestOptions(a, "comment"));
    defer comment.deinit();
    try resourceTestOk(comment.value);
    var published = try resourceTestCall(alloc, a, .{ .publish = .{ .snapshot = snapshot_id, .asset = "review-library", .version = "v1" } }, resourceTestOptions(a, "publish"));
    defer published.deinit();
    try resourceTestOk(published.value);
    try std.testing.expect(std.mem.indexOf(u8, published.value.object.get("result").?.string, home) != null);
    var duplicate = try resourceTestCall(alloc, a, .{ .publish = .{ .snapshot = snapshot_id, .asset = "review-library", .version = "v1" } }, resourceTestOptions(a, "publish-again"));
    defer duplicate.deinit();
    try resourceTestError(duplicate.value, "version_exists");
    var note = try resourceTestCall(alloc, a, .{ .asset_comment = .{ .asset = "review-library", .version = "v1", .message = "RESOURCE_METADATA_NEVER_PROMPT" } }, resourceTestOptions(a, "asset-comment"));
    defer note.deinit();
    try resourceTestOk(note.value);
    var imported = try resourceTestCall(alloc, b, .{ .use = .{ .asset = "review-library", .version = "v1", .agent = "reviewer" } }, resourceTestOptions(b, "use"));
    defer imported.deinit();
    try resourceTestOk(imported.value);
    try std.testing.expect(!std.mem.eql(u8, source_id, imported.value.object.get("child_id").?.string));
    var name_conflict = try resourceTestCall(alloc, b, .{ .use = .{ .asset = "review-library", .version = "v1", .agent = "reviewer" } }, resourceTestOptions(b, "use-again"));
    defer name_conflict.deinit();
    try resourceTestError(name_conflict.value, "name_conflict");
    var inbox = try resourceTestCall(alloc, b, .{ .comments = .{} }, resourceTestOptions(b, "inbox"));
    defer inbox.deinit();
    try resourceTestOk(inbox.value);
    try std.testing.expectEqual(@as(usize, 0), inbox.value.object.get("data").?.object.get("items").?.array.items.len);
    var imported_state = (try b.loadChildState(alloc, imported.value.object.get("child_id").?.string)).?;
    defer imported_state.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), imported_state.history.len);
    try std.testing.expectEqualStrings("SAVED_CHILD_CONTEXT", imported_state.history[0].assistant.assistant);
    try std.testing.expect(!a.hasPendingYielded(null) and !b.hasPendingYielded(null));
    try std.testing.expectEqual(@as(usize, 1), fixture_a.runs);
    try std.testing.expectEqual(@as(usize, 0), fixture_b.runs);
    var snapshots_page = try resourceTestCall(alloc, a, .{ .snapshots = .{ .agent = source_id, .limit = 1 } }, resourceTestOptions(a, "snapshots-page"));
    defer snapshots_page.deinit();
    try resourceTestOk(snapshots_page.value);
    try std.testing.expectEqual(@as(usize, 1), snapshots_page.value.object.get("data").?.object.get("items").?.array.items.len);
    var assets_page = try resourceTestCall(alloc, b, .{ .assets = .{ .asset = "review-library", .limit = 1 } }, resourceTestOptions(b, "assets-page"));
    defer assets_page.deinit();
    try resourceTestOk(assets_page.value);
    try std.testing.expectEqual(@as(usize, 1), assets_page.value.object.get("data").?.object.get("items").?.array.items.len);
    var asset_inbox = try resourceTestCall(alloc, b, .{ .asset_comments = .{ .asset = "review-library", .version = "v1" } }, resourceTestOptions(b, "asset-inbox"));
    defer asset_inbox.deinit();
    try resourceTestOk(asset_inbox.value);
    try std.testing.expectEqual(@as(usize, 1), asset_inbox.value.object.get("data").?.object.get("items").?.array.items.len);
    var foreign_comment = try resourceTestCall(alloc, a, .{ .comment = .{ .agent = imported.value.object.get("child_id").?.string, .message = "MUST_NOT_CROSS_PARENT" } }, resourceTestOptions(a, "foreign-comment"));
    defer foreign_comment.deinit();
    try resourceTestError(foreign_comment.value, "child_unavailable");
    var resumed_options = resourceTestOptions(b, "start-import");
    resumed_options.parent_permission_mode = .ask;
    var resumed = try resourceTestCall(alloc, b, .{ .message = .{ .agent = "reviewer", .message = "CURRENT_PARENT_EXECUTION" } }, resumed_options);
    defer resumed.deinit();
    try resourceTestOk(resumed.value);
    const resumed_completion = try testWait(b, alloc, resumed_options);
    defer alloc.free(resumed_completion.body);
    try std.testing.expect(resumed_completion.success);
    try std.testing.expectEqual(@as(usize, 1), fixture_b.runs);
    var one_off = try resourceTestCall(alloc, a, .{ .run = .{ .task = "COMPLETED_ONE_OFF" } }, resourceTestOptions(a, "one-off"));
    defer one_off.deinit();
    try resourceTestOk(one_off.value);
    const one_off_completion = try testWait(a, alloc, resourceTestOptions(a, "wait-one-off"));
    defer alloc.free(one_off_completion.body);
    try std.testing.expect(one_off_completion.success);
    var after_one_off = try a.managed.state_store.load(alloc);
    defer after_one_off.deinit(alloc);
    const one_off_child = after_one_off.children[after_one_off.children.len - 1];
    try std.testing.expect(one_off_child.kind == .one_off and one_off_child.phase == .finished);
    var one_off_snapshot = try resourceTestCall(alloc, a, .{ .snapshot = .{ .agent = one_off_child.id } }, resourceTestOptions(a, "one-off-snapshot"));
    defer one_off_snapshot.deinit();
    try resourceTestOk(one_off_snapshot.value);
    try std.testing.expectEqualStrings(one_off_child.id, one_off_snapshot.value.object.get("child_id").?.string);
    try std.testing.expectEqual(@as(usize, 2), fixture_a.runs);
}

test "subagent comments require current live uncancelled owner and child only reads its inbox" {
    try test_tier.requireSlow();
    const Probe = struct {
        fn run(fixture: *ResourceControlFixture, turn: *execution.TurnContext, admission: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) !void {
            const runtime = fixture.runtime.?;
            const alloc = turn.alloc;
            var options = resourceTestOptions(runtime, "child-comment");
            options.caller_id = turn.child_id.?;
            options.caller_work_id = turn.active_work_id;
            options.root_turn_id = admission.root_turn_id;
            var comment = try resourceTestCall(alloc, runtime, .{ .comment = .{ .agent = "sibling", .message = "TRUSTED_SENDER_UNTRUSTED_MESSAGE" } }, options);
            defer comment.deinit();
            try resourceTestOk(comment.value);
            var foreign_cursor = try resourceTestCall(alloc, runtime, .{ .comments = .{ .after = comment.value.object.get("comment_id").?.string } }, options);
            defer foreign_cursor.deinit();
            try resourceTestError(foreign_cursor.value, "invalid_cursor");
            var busy_capture = try resourceTestCall(alloc, runtime, .{ .snapshot = .{ .agent = "worker" } }, resourceTestOptions(runtime, "busy-capture"));
            defer busy_capture.deinit();
            try resourceTestError(busy_capture.value, "child_busy");
            var own = try resourceTestCall(alloc, runtime, .{ .comments = .{} }, options);
            defer own.deinit();
            try resourceTestOk(own.value);
            try std.testing.expectEqual(@as(usize, 0), own.value.object.get("data").?.object.get("items").?.array.items.len);
            var other = try resourceTestCall(alloc, runtime, .{ .comments = .{ .agent = "sibling" } }, options);
            defer other.deinit();
            try resourceTestError(other.value, "caller_unavailable");
            var nested = try resourceTestCall(alloc, runtime, .{ .run = .{ .task = "MUST_NOT_SPAWN" } }, options);
            defer nested.deinit();
            try resourceTestError(nested.value, "caller_unavailable");
            var nested_message = try resourceTestCall(alloc, runtime, .{ .message = .{ .agent = "new-child", .message = "MUST_NOT_MESSAGE" } }, options);
            defer nested_message.deinit();
            try resourceTestError(nested_message.value, "caller_unavailable");
            var nested_publish = try resourceTestCall(alloc, runtime, .{ .publish = .{ .snapshot = fixture.snapshot_id.?, .asset = "forged", .version = "v1" } }, options);
            defer nested_publish.deinit();
            try resourceTestError(nested_publish.value, "caller_unavailable");
            var mismatch = try resourceTestCall(alloc, runtime, .{ .comment = .{ .agent = "sibling", .message = "MUST_NOT_APPEND", .snapshot = fixture.snapshot_id } }, options);
            defer mismatch.deinit();
            try resourceTestError(mismatch.value, "snapshot_mismatch");
            var stale_options = options;
            stale_options.caller_work_id = "former-work";
            var stale = try resourceTestCall(alloc, runtime, .{ .comments = .{} }, stale_options);
            defer stale.deinit();
            try resourceTestError(stale.value, "caller_unavailable");
            stale_options = options;
            stale_options.root_turn_id += 1;
            var wrong_root = try resourceTestCall(alloc, runtime, .{ .comments = .{} }, stale_options);
            defer wrong_root.deinit();
            try resourceTestError(wrong_root.value, "caller_unavailable");
            cancel.store(true, .seq_cst);
            defer cancel.store(false, .seq_cst);
            var cancelled = try resourceTestCall(alloc, runtime, .{ .comments = .{} }, options);
            defer cancelled.deinit();
            try resourceTestError(cancelled.value, "caller_unavailable");
            cancel.store(false, .seq_cst);
            for (runtime.managed.slots.items) |slot| {
                if (!std.mem.eql(u8, slot.child_id, turn.child_id.?)) continue;
                slot.shutdown.store(true, .seq_cst);
                defer slot.shutdown.store(false, .seq_cst);
                var shutdown = try resourceTestCall(alloc, runtime, .{ .comments = .{} }, options);
                defer shutdown.deinit();
                try resourceTestError(shutdown.value, "caller_unavailable");
            }
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try resourceTestParent(alloc, &sessions, "comment-caller-parent");
    defer parent.deinit(alloc);
    var fixture = ResourceControlFixture{};
    const runtime = try Runtime.create(alloc, &sessions, "comment-caller-parent", .{ .context = &fixture, .resolve_fn = ResourceControlFixture.resolve }, .{ .context = &fixture, .run_fn = ResourceControlFixture.run });
    defer runtime.deinit();
    fixture.runtime = runtime;
    var first = try resourceTestCall(alloc, runtime, .{ .message = .{ .agent = "seed", .message = "BASELINE" } }, resourceTestOptions(runtime, "baseline"));
    defer first.deinit();
    try resourceTestOk(first.value);
    const first_completion = try testWait(runtime, alloc, resourceTestOptions(runtime, "wait-baseline"));
    defer alloc.free(first_completion.body);
    try std.testing.expect(first_completion.success);
    var snapshot = try resourceTestCall(alloc, runtime, .{ .snapshot = .{ .agent = "seed" } }, resourceTestOptions(runtime, "snapshot"));
    defer snapshot.deinit();
    try resourceTestOk(snapshot.value);
    fixture.snapshot_id = snapshot.value.object.get("snapshot_id").?.string;
    var worker = try resourceTestCall(alloc, runtime, .{ .fork = .{ .snapshot = fixture.snapshot_id.?, .agent = "worker" } }, resourceTestOptions(runtime, "worker"));
    defer worker.deinit();
    try resourceTestOk(worker.value);
    var sibling = try resourceTestCall(alloc, runtime, .{ .fork = .{ .snapshot = fixture.snapshot_id.?, .agent = "sibling" } }, resourceTestOptions(runtime, "sibling"));
    defer sibling.deinit();
    try resourceTestOk(sibling.value);
    fixture.probe = Probe.run;
    var probe = try resourceTestCall(alloc, runtime, .{ .message = .{ .agent = "worker", .message = "PROBE" } }, resourceTestOptions(runtime, "probe"));
    defer probe.deinit();
    try resourceTestOk(probe.value);
    const probe_completion = try testWait(runtime, alloc, resourceTestOptions(runtime, "wait-probe"));
    defer alloc.free(probe_completion.body);
    if (fixture.probe_error) |err| return err;
    try std.testing.expect(probe_completion.success);
    var inbox = try resourceTestCall(alloc, runtime, .{ .comments = .{ .agent = "sibling" } }, resourceTestOptions(runtime, "inbox"));
    defer inbox.deinit();
    try resourceTestOk(inbox.value);
    const items = inbox.value.object.get("data").?.object.get("items").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expectEqualStrings(worker.value.object.get("child_id").?.string, items[0].object.get("sender").?.string);
    try std.testing.expectEqual(@as(usize, 2), fixture.runs);
}

test "child memorial authorizes only exact live work and preserves authored text independently of outcome" {
    try test_tier.requireSlow();
    const cemetery = @import("../crew/memorial_store.zig");
    const Probe = struct {
        fn run(fixture: *ResourceControlFixture, turn: *execution.TurnContext, admission: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) !void {
            const runtime = fixture.runtime.?;
            const alloc = turn.alloc;
            const input: model_contract.RequestInput = .{ .memorial = .{ .cause = "自述原因", .bio = "亲手修好持久化", .last_words = "后会有期" } };
            var options = resourceTestOptions(runtime, "memorial");
            var root = try resourceTestCall(alloc, runtime, input, options);
            defer root.deinit();
            try resourceTestError(root.value, "caller_unavailable");
            options.caller_id = turn.child_id.?;
            options.caller_work_id = turn.active_work_id;
            options.root_turn_id = admission.root_turn_id;
            var forged = options;
            forged.caller_work_id = "forged-work";
            var wrong_work = try resourceTestCall(alloc, runtime, input, forged);
            defer wrong_work.deinit();
            try resourceTestError(wrong_work.value, "caller_unavailable");
            forged = options;
            forged.root_turn_id += 1;
            var wrong_root = try resourceTestCall(alloc, runtime, input, forged);
            defer wrong_root.deinit();
            try resourceTestError(wrong_root.value, "caller_unavailable");
            forged = options;
            forged.caller_id = "not-the-child";
            var wrong_child = try resourceTestCall(alloc, runtime, input, forged);
            defer wrong_child.deinit();
            try resourceTestError(wrong_child.value, "caller_unavailable");
            cancel.store(true, .seq_cst);
            var cancelled = try resourceTestCall(alloc, runtime, input, options);
            cancel.store(false, .seq_cst);
            defer cancelled.deinit();
            try resourceTestError(cancelled.value, "caller_unavailable");
            var first = try resourceTestCall(alloc, runtime, .{ .memorial = .{ .cause = "先前自述", .bio = "尚未结束", .last_words = "稍候" } }, options);
            defer first.deinit();
            try resourceTestOk(first.value);
            var accepted = try resourceTestCall(alloc, runtime, input, options);
            defer accepted.deinit();
            try resourceTestOk(accepted.value);
            var registry = try runtime.managed.state_store.load(alloc);
            defer registry.deinit(alloc);
            const child = registry.findById(turn.child_id.?).?;
            try std.testing.expect(child.active != null and child.last_outcome == null);
            try std.testing.expectEqualStrings("亲手修好持久化", child.active.?.memorial_report.?.bio.slice());
            // Project collection cannot declare another live parent or worker dead.
            try child_state.reconcileProjectMemorials(alloc, runtime.sessions);
            var before = try cemetery.page(alloc, runtime.sessions.home_dir, runtime.sessions.workspace_root, 0, 64);
            defer before.deinit(alloc);
            try std.testing.expectEqual(@as(usize, 0), before.total);
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try resourceTestParent(alloc, &sessions, "memorial-parent");
    defer parent.deinit(alloc);
    var fixture = ResourceControlFixture{ .probe = Probe.run };
    const runtime = try Runtime.create(alloc, &sessions, "memorial-parent", .{ .context = &fixture, .resolve_fn = ResourceControlFixture.resolve }, .{ .context = &fixture, .run_fn = ResourceControlFixture.run });
    defer runtime.deinit();
    fixture.runtime = runtime;
    var completed = try resourceTestCall(alloc, runtime, .{ .message = .{ .agent = "author", .message = "not an obituary" } }, resourceTestOptions(runtime, "work"));
    defer completed.deinit();
    try resourceTestOk(completed.value);
    const completion = try testWait(runtime, alloc, resourceTestOptions(runtime, "wait-work"));
    defer alloc.free(completion.body);
    if (fixture.probe_error) |err| return err;
    try std.testing.expect(completion.success);
    var page = try cemetery.page(alloc, home, home, 0, 64);
    defer page.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), page.total);
    try std.testing.expectEqual(@import("../crew/memorial.zig").Outcome.completed, page.entries[0].outcome);
    try std.testing.expectEqualStrings("自述原因", page.entries[0].report.?.cause.slice());
    try std.testing.expectEqualStrings("亲手修好持久化", page.entries[0].report.?.bio.slice());
    try std.testing.expectEqualStrings("后会有期", page.entries[0].report.?.last_words.slice());
    const revision = page.revision;
    var stale_options = resourceTestOptions(runtime, "late-memorial");
    stale_options.caller_id = page.entries[0].child_id.slice();
    stale_options.caller_work_id = page.entries[0].work_id.slice();
    var late = try resourceTestCall(alloc, runtime, .{ .memorial = .{ .cause = "伪造", .bio = "不能改写终局", .last_words = "拒绝" } }, stale_options);
    defer late.deinit();
    try resourceTestError(late.value, "caller_unavailable");
    try std.testing.expectEqual(revision, try cemetery.revision(alloc, home, home));
    var snapshot = try resourceTestCall(alloc, runtime, .{ .snapshot = .{ .agent = "author" } }, resourceTestOptions(runtime, "snapshot"));
    defer snapshot.deinit();
    try resourceTestOk(snapshot.value);
    var forked = try resourceTestCall(alloc, runtime, .{ .fork = .{ .snapshot = snapshot.value.object.get("snapshot_id").?.string, .agent = "descendant" } }, resourceTestOptions(runtime, "fork"));
    defer forked.deinit();
    try resourceTestOk(forked.value);
    var registry = try runtime.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    const descendant = registry.findPersistent("descendant").?;
    try std.testing.expect(descendant.active == null and descendant.last_memorial_report == null and descendant.last_outcome == null);
    try std.testing.expectEqual(@as(u64, 0), descendant.work_generation);
    try std.testing.expectEqual(revision, try cemetery.revision(alloc, home, home));
    try (sessions.canonical_root.sessions.?).dir.deleteTree(io_mod.getIo(), page.entries[0].child_id.slice());
    fixture.probe = null;
    var detached = try resourceTestCall(alloc, runtime, .{ .fork = .{ .snapshot = snapshot.value.object.get("snapshot_id").?.string, .agent = "detached" } }, resourceTestOptions(runtime, "fork-after-source-delete"));
    defer detached.deinit();
    try resourceTestOk(detached.value);
    var detached_done = try resourceTestCall(alloc, runtime, .{ .message = .{ .agent = "detached", .message = "independent work" } }, resourceTestOptions(runtime, "detached-work"));
    defer detached_done.deinit();
    try resourceTestOk(detached_done.value);
    const detached_completion = try testWait(runtime, alloc, resourceTestOptions(runtime, "wait-detached-work"));
    defer alloc.free(detached_completion.body);
    try std.testing.expect(detached_completion.success);
    try child_state.reconcileProjectMemorials(alloc, &sessions);
    var after_delete = try cemetery.page(alloc, home, home, 0, 64);
    defer after_delete.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), after_delete.total);
    try std.testing.expect(page.entries[0].eql(&after_delete.entries[0]));
    try std.testing.expect(after_delete.entries[1].report == null);
    try std.testing.expect(runtime.managed.memorialPublicationError() == null);
}

test "cold owner recovery publishes interrupted work with only its own optional report once" {
    try test_tier.requireSlow();
    const cemetery = @import("../crew/memorial_store.zig");
    const memorial = @import("../crew/memorial.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try resourceTestParent(alloc, &sessions, "cold-memorial-parent");
    defer parent.deinit(alloc);
    var fixture = ResourceControlFixture{};
    var runtime = try Runtime.create(alloc, &sessions, "cold-memorial-parent", .{ .context = &fixture, .resolve_fn = ResourceControlFixture.resolve }, .{ .context = &fixture, .run_fn = ResourceControlFixture.run });
    var live = true;
    defer if (live) runtime.deinit();
    var registry = try child_state.Registry.init(alloc, runtime.root_id);
    defer registry.deinit(alloc);
    for ([_][]const u8{ "reported-child", "silent-child" }, 0..) |id, index| {
        try registry.appendPersistent(alloc, id, if (index == 0) "reported" else "silent", "", .{
            .id = @constCast(if (index == 0) "reported-work" else "silent-work"),
            .root_turn_id = 77,
            .message = @constCast("must not become biography"),
            .created_at_ms = 1,
            .memorial_report = if (index == 0) try memorial.Report.init("尚未完成", "我只留下这些", "暂别") else null,
        });
        try runtime.managed.state_store.save(alloc, registry);
        try runtime.ensureManagedChildSession(alloc, id, registry.children[index].active.?.id, resourceTestOptions(runtime, "fixture").defaults);
    }
    live = false;
    runtime.deinit();
    runtime = try Runtime.create(alloc, &sessions, "cold-memorial-parent", .{ .context = &fixture, .resolve_fn = ResourceControlFixture.resolve }, .{ .context = &fixture, .run_fn = ResourceControlFixture.run });
    live = true;
    var page = try cemetery.page(alloc, home, home, 0, 64);
    defer page.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), page.total);
    for (page.entries) |entry| {
        try std.testing.expectEqual(memorial.Outcome.interrupted, entry.outcome);
        try std.testing.expect(entry.ended_at_ms == null);
        if (std.mem.eql(u8, entry.child_id.slice(), "reported-child")) {
            try std.testing.expectEqualStrings("我只留下这些", entry.report.?.bio.slice());
        } else try std.testing.expect(entry.report == null);
    }
    const revision = page.revision;
    try runtime.managed.recoverInterrupted();
    try std.testing.expectEqual(revision, try cemetery.revision(alloc, home, home));
    try std.testing.expectEqual(@as(usize, 0), fixture.runs);
}

test "startup reconciles terminal publication gap using child workspace not moved parent metadata" {
    try test_tier.requireSlow();
    const cemetery = @import("../crew/memorial_store.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const other_workspace = try std.fs.path.join(alloc, &.{ home, "other-workspace" });
    defer alloc.free(other_workspace);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try resourceTestParent(alloc, &sessions, "publication-gap-parent");
    defer parent.deinit(alloc);
    var fixture = ResourceControlFixture{};
    const runtime = try Runtime.create(alloc, &sessions, "publication-gap-parent", .{ .context = &fixture, .resolve_fn = ResourceControlFixture.resolve }, .{ .context = &fixture, .run_fn = ResourceControlFixture.run });
    defer runtime.deinit();
    var registry = try child_state.Registry.init(alloc, runtime.root_id);
    defer registry.deinit(alloc);
    try registry.appendPersistent(alloc, "gap-child", "worker", "", .{ .id = @constCast("gap-work"), .root_turn_id = 77, .message = @constCast("task, not bio"), .created_at_ms = 1 });
    try runtime.managed.state_store.save(alloc, registry);
    try runtime.ensureManagedChildSession(alloc, "gap-child", "gap-work", resourceTestOptions(runtime, "fixture").defaults);
    try registry.finish(alloc, 77, "gap-child", "gap-work", .completed, null);
    try runtime.managed.state_store.save(alloc, registry); // Deliberate crash window: no cemetery publication.
    var profile = try tmp.dir.openDir(io_mod.getIo(), ".reirin", .{});
    defer profile.close(io_mod.getIo());
    const blocked = try profile.createFile(io_mod.getIo(), "crew", .{ .exclusive = true });
    blocked.close(io_mod.getIo());
    if (runtime.managed.reconcileMemorials(alloc, registry)) |_| {
        return error.ExpectedCemeteryPublicationFailure;
    } else |err| {
        try std.testing.expectEqual(err, runtime.managed.memorialPublicationError().?);
    }
    var durable = try runtime.managed.state_store.load(alloc);
    defer durable.deinit(alloc);
    try std.testing.expectEqual(child_state.Outcome.completed, durable.children[0].last_outcome.?);
    try profile.deleteFile(io_mod.getIo(), "crew");
    // Rebinding the source parent never moves the child's actual work to another project.
    _ = try parent.appendEvent(alloc, .{ .workspace_rebound = .{ .previous_workspace_root = parent.state.workspace_root, .workspace_root = @constCast(other_workspace) } }, 3);
    var other = try session_store.Store.initFromHome(alloc, home, other_workspace);
    defer other.deinit(alloc);
    try child_state.reconcileProjectMemorials(alloc, &other);
    try std.testing.expectEqual(@as(u64, 0), try cemetery.revision(alloc, home, other_workspace));
    try child_state.reconcileProjectMemorials(alloc, &sessions);
    var page = try cemetery.page(alloc, home, home, 0, 64);
    defer page.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), page.total);
    try std.testing.expect(page.entries[0].report == null and page.entries[0].ended_at_ms != null);
    const revision = page.revision;
    try child_state.reconcileProjectMemorials(alloc, &sessions);
    try std.testing.expectEqual(revision, try cemetery.revision(alloc, home, home));
    try runtime.managed.reconcileMemorials(alloc, registry);
    try std.testing.expect(runtime.managed.memorialPublicationError() == null);
}
