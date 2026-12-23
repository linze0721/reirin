const std = @import("std");
const test_tier = @import("test_tier");
const i18n = @import("../i18n/i18n.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const approval_registry = @import("approval_registry.zig");
const authority = @import("authority.zig");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const execution = @import("execution.zig");
const live_metrics = @import("live_metrics.zig");
const io_mod = @import("../shared/io.zig");
const otel = @import("../telemetry/telemetry.zig");
const permission_request = @import("../permissions/permission_request.zig");
const session_store = @import("../session/session_store.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const types = @import("../shared/types.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");

const ui_wake = @import("../shared/ui_wake.zig");
const Allocator = std.mem.Allocator;

const max_concurrent_children: usize = 32;
const StartResult = enum { started, queued, already_running };
const StartError = error{ OutOfMemory, OwnerClosed, ChildUnavailable, ThreadSpawnFailed, StateUnavailable };
const WaitError = error{ OutOfMemory, ChildUnavailable, StateUnavailable };
pub const CancelError = error{ ChildUnavailable, StateUnavailable };

pub const Observation = struct {
    phase: child_state.Phase,
    outcome: ?child_state.Outcome = null,
    failure: ?types.ModelFailureDiagnostic = null,
    user_cancelled: bool = false,
    metrics: live_metrics.Snapshot = .{},
};

const Slot = struct {
    owner: *Owner,
    child_id: []u8,
    root_turn_id: u64 = 0,
    telemetry_ctx: otel.Context = .{},
    metrics: live_metrics.LiveMetrics = .{},
    cancel: std.atomic.Value(bool) = .init(false),
    shutdown: std.atomic.Value(bool) = .init(false),
    worker: ?*worker_runtime.WorkerRuntime = null,
    work_id: []u8 = &.{},
    route_refs: usize = 0,
    waiters: usize = 0,
    route_changed: std.Io.Condition = .init,
    thread: ?std.Thread = null,
    queued: bool = false,
    sequence: u64 = 0,
    completion: union(enum) { running, published: Observation, unpublished } = .running,
    done: std.Io.Event = .unset,

    fn matches(self: *const Slot, root_turn_id: u64, child_id: []const u8, work_id: []const u8) bool {
        return self.root_turn_id == root_turn_id and std.mem.eql(u8, self.child_id, child_id) and std.mem.eql(u8, self.work_id, work_id);
    }
};

const FeedbackResult = union(enum) {
    receipt: types.SteeringDelivery,
    waiting,
    unavailable,
    cancelled,
    conflict,
    capacity,
};

const Feedback = struct {
    child_id: []u8,
    root_turn_id: u64,
    operation_id: []u8,
    fingerprint: [32]u8,
    receipt: worker_runtime.SteeringReceipt = .{},
    pending_prompt: ?worker_runtime.QueuedPrompt = null,

    fn create(alloc: Allocator, root_turn_id: u64, child_id: []const u8, operation_id: []const u8, fingerprint: [32]u8) !*Feedback {
        const item = try alloc.create(Feedback);
        errdefer alloc.destroy(item);
        const child = try mem_utils.dupe(alloc, child_id);
        errdefer mem_utils.free(alloc, child);
        const operation = try mem_utils.dupe(alloc, operation_id);
        item.* = .{ .root_turn_id = root_turn_id, .child_id = child, .operation_id = operation, .fingerprint = fingerprint, .receipt = .{ .operation_id = operation } };
        return item;
    }

    fn deinit(self: *Feedback, alloc: Allocator) void {
        if (self.pending_prompt) |prompt| worker_runtime.freeQueuedPrompt(alloc, prompt);
        mem_utils.free(alloc, self.child_id);
        mem_utils.free(alloc, self.operation_id);
        alloc.destroy(self);
    }
};

pub const StatusObserver = struct {
    ctx: *anyopaque,
    /// May run under Owner.mutex. Schedule publication only; never read Owner.
    notify_fn: *const fn (*anyopaque) void,
};

pub const Owner = struct {
    alloc: Allocator,
    /// Presentation locale is shared with concurrently running child turns.
    locale: std.atomic.Value(u8) = .init(@intFromEnum(i18n.Locale.en)),
    sessions: *session_store.Store,
    state_store: child_state.Store,
    services: execution.Services,
    authority_resolver: *authority.Resolver,
    approvals: *approval_registry.Registry,
    mutex: std.Io.Mutex = .init,
    waiters_changed: std.Io.Condition = .init,
    slots: std.ArrayList(*Slot) = .empty,
    feedback: std.ArrayList(*Feedback) = .empty,
    closed: bool = false,
    next_sequence: u64 = 0,
    status_dirty: std.atomic.Value(bool) = .init(false),
    status_observer: ?StatusObserver = null,
    ui_notifications: bool = true,
    /// Publication status is independent from host terminal outcome. Atomic so
    /// registry-held callers never invert the owner -> registry lock order.
    memorial_publication_error: std.atomic.Value(u16) = .init(0),

    pub fn memorialPublicationError(self: *const Owner) ?anyerror {
        const code = self.memorial_publication_error.load(.acquire);
        return if (code == 0) null else @errorFromInt(code);
    }

    pub fn notifyStatusChanged(self: *Owner) void {
        self.changed();
    }

    fn notifyStatusChangedFromContext(raw: *anyopaque) void {
        const self: *Owner = @ptrCast(@alignCast(raw));
        self.changed();
    }

    fn changed(self: *Owner) void {
        self.status_dirty.store(true, .release);
        if (self.status_observer) |observer| {
            observer.notify_fn(observer.ctx);
        } else if (self.ui_notifications) {
            ui_wake.notify();
        }
    }

    pub fn takeStatusChanged(self: *Owner) bool {
        return self.status_dirty.swap(false, .acq_rel);
    }

    pub fn stopScheduling(self: *Owner) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.closed = true;
        self.mutex.unlock(io_mod.getIo());
    }

    pub fn reconcileMemorials(self: *Owner, alloc: Allocator, registry: child_state.Registry) !void {
        self.state_store.reconcileMemorials(alloc, registry) catch |err| {
            self.memorial_publication_error.store(@intFromError(err), .release);
            return err;
        };
        // Only a complete reconciliation proves no pending terminal remains.
        self.memorial_publication_error.store(0, .release);
    }

    fn feedbackReplayLocked(self: *Owner, root_turn_id: u64, operation_id: []const u8, fingerprint: [32]u8) ?FeedbackResult {
        for (self.feedback.items) |item| {
            if (item.root_turn_id != root_turn_id or !std.mem.eql(u8, item.operation_id, operation_id)) continue;
            return if (std.mem.eql(u8, &item.fingerprint, &fingerprint))
                .{ .receipt = item.receipt.state.load(.seq_cst) }
            else
                .conflict;
        }
        return null;
    }

    pub fn feedbackReplay(self: *Owner, root_turn_id: u64, operation_id: []const u8, fingerprint: [32]u8) ?FeedbackResult {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.feedbackReplayLocked(root_turn_id, operation_id, fingerprint);
    }

    pub fn steer(
        self: *Owner,
        root_turn_id: u64,
        child_id: []const u8,
        work_id: []const u8,
        operation_id: []const u8,
        fingerprint: [32]u8,
        text: []const u8,
    ) Allocator.Error!FeedbackResult {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.closed) return .unavailable;
        if (self.feedbackReplayLocked(root_turn_id, operation_id, fingerprint)) |replay| return replay;
        var target: ?*Slot = null;
        for (self.slots.items) |slot| {
            if (std.mem.eql(u8, slot.child_id, child_id)) {
                target = slot;
                break;
            }
        }
        const slot = target orelse {
            const observation = self.observe(root_turn_id, child_id, work_id) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => .unavailable,
            };
            return if (observation.phase == .running or observation.phase == .awaiting_approval) .unavailable else .waiting;
        };
        if (!slot.matches(root_turn_id, child_id, work_id)) return .waiting;
        if (slot.cancel.load(.seq_cst) or slot.shutdown.load(.seq_cst)) return .cancelled;
        if (slot.completion != .running) return if (slot.completion == .published) .waiting else .unavailable;
        const worker = slot.worker;
        if (self.feedback.items.len >= 64) return .capacity;
        try self.feedback.ensureUnusedCapacity(self.alloc, 1);
        const item = try Feedback.create(self.alloc, root_turn_id, child_id, operation_id, fingerprint);
        var accepted = false;
        defer if (!accepted) item.deinit(self.alloc);
        const prompt = worker_runtime.QueuedPrompt{
            .prompt = try mem_utils.dupe(self.alloc, text),
            .images = &.{},
            .model = &.{},
            .api_key = &.{},
            .permission_mode = .ask,
            .history = &.{},
            .grants = &.{},
            .steering_receipt = &item.receipt,
        };
        defer if (!accepted) {
            item.receipt.state.store(.not_applied, .seq_cst);
            worker_runtime.freeQueuedPrompt(self.alloc, prompt);
        };
        accepted = if (worker) |active| try active.admitActiveSteering(self.alloc, prompt) else false;
        if (!accepted) {
            item.pending_prompt = prompt;
            accepted = true;
        }
        self.feedback.appendAssumeCapacity(item);
        otel.event(.info, "subagent", "feedback_queued", .{}, "child_id={s} work_id={s} operation={s}", .{ child_id, work_id, operation_id });
        return .{ .receipt = .queued };
    }

    fn workerReady(raw: *anyopaque) Allocator.Error!void {
        const slot: *Slot = @ptrCast(@alignCast(raw));
        const self = slot.owner;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const worker = slot.worker.?;
        for (self.feedback.items) |item| {
            if (item.root_turn_id != slot.root_turn_id or !std.mem.eql(u8, item.child_id, slot.child_id)) continue;
            if (item.pending_prompt) |prompt| {
                if (try worker.admitActiveSteering(self.alloc, prompt)) item.pending_prompt = null;
            }
        }
    }

    pub fn hasRunningWork(self: *Owner) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (slot.completion == .running) return true;
        }
        return false;
    }

    /// Stable while child call summaries and membership are unchanged. Reading
    /// the generation avoids copying the bounded call ring just to poll it.
    pub fn presentationIdentity(self: *Owner) u64 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var hash = std.hash.Wyhash.init(0);
        var no_calls: [0]live_metrics.LiveCall = .{};
        for (self.slots.items) |slot| {
            hash.update(slot.child_id);
            hash.update(slot.work_id);
            const running = slot.completion == .running;
            hash.update(std.mem.asBytes(&running));
            if (running) {
                const generation = slot.metrics.copyCalls(&no_calls).generation;
                hash.update(std.mem.asBytes(&generation));
            }
        }
        return hash.final();
    }

    pub fn hasActiveRootWork(self: *Owner, root_turn_id: u64) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (slot.root_turn_id == root_turn_id and slot.completion == .running) return true;
        }
        return false;
    }

    /// Caller owns each id and the slice.
    pub fn runningChildIds(self: *Owner, alloc: Allocator) ![][]u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var ids: std.ArrayList([]u8) = .empty;
        errdefer {
            for (ids.items) |id| mem_utils.free(alloc, id);
            ids.deinit(alloc);
        }
        for (self.slots.items) |slot| {
            if (slot.completion != .running) continue;
            try ids.append(alloc, try mem_utils.dupe(alloc, slot.child_id));
        }
        return ids.toOwnedSlice(alloc);
    }

    pub fn hasRunningChild(self: *Owner, child_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (std.mem.eql(u8, slot.child_id, child_id)) return slot.completion == .running;
        }
        return false;
    }

    pub fn hasRunningChildWork(self: *Owner, root_turn_id: u64, child_id: []const u8, work_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (slot.matches(root_turn_id, child_id, work_id)) return slot.completion == .running;
        }
        return false;
    }

    pub fn authorizesCaller(self: *Owner, root_turn_id: u64, child_id: []const u8, work_id: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.closed) return false;
        for (self.slots.items) |slot| {
            if (slot.matches(root_turn_id, child_id, work_id)) return slot.completion == .running and !slot.cancel.load(.seq_cst) and !slot.shutdown.load(.seq_cst);
        }
        return false;
    }

    /// Copies the newest child tool calls into `out`; null unless the child has running work.
    pub fn liveCalls(self: *Owner, root_turn_id: u64, child_id: []const u8, work_id: []const u8, out: []live_metrics.LiveCall) ?live_metrics.CallsView {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!slot.matches(root_turn_id, child_id, work_id)) continue;
            if (slot.completion != .running) return null;
            return slot.metrics.copyCalls(out);
        }
        return null;
    }

    /// Token and tool-progress snapshot of the child's running work; null otherwise.
    pub fn liveMetrics(self: *Owner, root_turn_id: u64, child_id: []const u8, work_id: []const u8) ?live_metrics.Snapshot {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!slot.matches(root_turn_id, child_id, work_id)) continue;
            if (slot.completion != .running) return null;
            return slot.metrics.snapshot();
        }
        return null;
    }

    /// `graph` mirrors the new run's live activity into the parent's progress graph.
    pub fn start(self: *Owner, root_turn_id: u64, child_id: []const u8, work_id: []const u8, graph: ?live_metrics.GraphFeed, telemetry_ctx: otel.Context) StartError!StartResult {
        start_attempt: while (true) {
            const finished = blk: {
                self.mutex.lockUncancelable(io_mod.getIo());
                defer self.mutex.unlock(io_mod.getIo());
                if (self.closed) return error.OwnerClosed;
                for (self.slots.items, 0..) |slot, index| {
                    if (!std.mem.eql(u8, slot.child_id, child_id)) continue;
                    if (slot.completion == .running) return if (slot.matches(root_turn_id, child_id, work_id)) .already_running else error.ChildUnavailable;
                    if (slot.waiters != 0) {
                        self.waiters_changed.waitUncancelable(io_mod.getIo(), &self.mutex);
                        continue :start_attempt;
                    }
                    break :blk self.slots.swapRemove(index);
                }
                var feedback_index: usize = 0;
                while (feedback_index < self.feedback.items.len) {
                    const item = self.feedback.items[feedback_index];
                    if (std.mem.eql(u8, item.child_id, child_id) and item.receipt.state.load(.seq_cst) != .queued) {
                        _ = self.feedback.swapRemove(feedback_index);
                        item.deinit(self.alloc);
                    } else feedback_index += 1;
                }
                const slot = try self.alloc.create(Slot);
                errdefer self.alloc.destroy(slot);
                slot.* = .{
                    .owner = self,
                    .child_id = try mem_utils.dupe(self.alloc, child_id),
                    .root_turn_id = root_turn_id,
                    .telemetry_ctx = telemetry_ctx,
                    .metrics = .{
                        .graph = graph,
                        .status_observer = .{ .ctx = self, .notify_fn = Owner.notifyStatusChangedFromContext },
                    },
                };
                errdefer mem_utils.free(self.alloc, slot.child_id);
                slot.work_id = try mem_utils.dupe(self.alloc, work_id);
                errdefer mem_utils.free(self.alloc, slot.work_id);
                try self.slots.append(self.alloc, slot);
                errdefer _ = self.slots.pop();
                self.next_sequence +|= 1;
                slot.sequence = self.next_sequence;
                if (self.runningCountLocked() > max_concurrent_children) {
                    phaseTransition(self, root_turn_id, child_id, work_id, .queued) catch |err| {
                        debugFailure(child_id, "queue_phase", err);
                        return error.StateUnavailable;
                    };
                    slot.queued = true;
                    otel.event(.info, "subagent", "work_queued", telemetry_ctx, "child_id={s} work_id={s}", .{ child_id, work_id });
                    return .queued;
                }
                slot.thread = io_mod.spawnThread(.{}, slotMain, .{slot}) catch |err| {
                    debugFailure(child_id, "run_spawn", err);
                    return error.ThreadSpawnFailed;
                };
                self.changed();
                return .started;
            };
            destroySlot(self, finished);
        }
    }

    fn runningCountLocked(self: *Owner) usize {
        var count: usize = 0;
        for (self.slots.items) |slot| if (slot.completion == .running and !slot.queued) {
            count += 1;
        };
        return count;
    }

    fn finishQueuedLocked(self: *Owner, slot: *Slot, outcome: child_state.Outcome) void {
        const completed = self.finish(slot.root_turn_id, slot.child_id, slot.work_id, outcome, null);
        slot.queued = false;
        slot.completion = if (completed) |value| .{ .published = value } else .unpublished;
        slot.done.set(io_mod.getIo());
        for (self.feedback.items) |item| {
            if (item.root_turn_id == slot.root_turn_id and std.mem.eql(u8, item.child_id, slot.child_id)) {
                if (item.pending_prompt) |prompt| {
                    item.receipt.state.store(.not_applied, .seq_cst);
                    worker_runtime.freeQueuedPrompt(self.alloc, prompt);
                    item.pending_prompt = null;
                }
            }
        }
        self.changed();
    }

    fn startQueuedLocked(self: *Owner) void {
        while (!self.closed and self.runningCountLocked() < max_concurrent_children) {
            var next: ?*Slot = null;
            for (self.slots.items) |slot| {
                if (!slot.queued) continue;
                if (next == null or slot.sequence < next.?.sequence) next = slot;
            }
            const slot = next orelse return;
            phaseTransition(self, slot.root_turn_id, slot.child_id, slot.work_id, .running) catch |err| {
                debugFailure(slot.child_id, "queue_phase", err);
                self.finishQueuedLocked(slot, .failed);
                continue;
            };
            slot.thread = io_mod.spawnThread(.{}, slotMain, .{slot}) catch |err| {
                debugFailure(slot.child_id, "queue_spawn", err);
                self.finishQueuedLocked(slot, .failed);
                continue;
            };
            slot.queued = false;
            otel.event(.info, "subagent", "work_started", slot.telemetry_ctx, "child_id={s} work_id={s}", .{ slot.child_id, slot.work_id });
            self.changed();
        }
    }

    pub fn wait(
        self: *Owner,
        root_turn_id: u64,
        child_id: []const u8,
        work_id: []const u8,
        duration: std.Io.Clock.Duration,
    ) WaitError!Observation {
        self.mutex.lockUncancelable(io_mod.getIo());
        var slot: ?*Slot = null;
        for (self.slots.items) |candidate| {
            if (std.mem.eql(u8, candidate.child_id, child_id)) {
                if (!candidate.matches(root_turn_id, child_id, work_id)) {
                    self.mutex.unlock(io_mod.getIo());
                    return error.ChildUnavailable;
                }
                slot = candidate;
                break;
            }
        }
        const active = slot orelse {
            self.mutex.unlock(io_mod.getIo());
            return self.observe(root_turn_id, child_id, work_id);
        };
        active.waiters += 1;
        if (@import("builtin").is_test) self.waiters_changed.broadcast(io_mod.getIo());
        self.mutex.unlock(io_mod.getIo());
        active.done.waitTimeout(io_mod.getIo(), .{ .duration = duration }) catch |err| switch (err) {
            error.Timeout, error.Canceled => {},
        };
        self.mutex.lockUncancelable(io_mod.getIo());
        // A finished slot's observation must not follow the registry into a new turn.
        var observation: WaitError!Observation = switch (active.completion) {
            .published => |completed| completed,
            .unpublished => error.StateUnavailable,
            .running => self.observe(root_turn_id, child_id, work_id),
        };
        if (observation) |*observed| observed.metrics = active.metrics.snapshot() else |_| {}
        active.waiters -= 1;
        self.waiters_changed.broadcast(io_mod.getIo());
        const reaped = !self.closed and self.takeCompletedSlotLocked(active);
        self.mutex.unlock(io_mod.getIo());
        if (reaped) destroySlot(self, active);
        return observation;
    }

    pub fn cancel(self: *Owner, root_turn_id: u64, child_id: []const u8, work_id: []const u8) CancelError!void {
        return self.cancelWork(root_turn_id, child_id, work_id, false);
    }

    pub fn cancelByUser(self: *Owner, root_turn_id: u64, child_id: []const u8, work_id: []const u8) CancelError!void {
        return self.cancelWork(root_turn_id, child_id, work_id, true);
    }

    fn cancelWork(self: *Owner, root_turn_id: u64, child_id: []const u8, work_id: []const u8, user_initiated: bool) CancelError!void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (self.slots.items) |slot| {
            if (!slot.matches(root_turn_id, child_id, work_id)) continue;
            if (slot.completion != .running) return error.ChildUnavailable;
            if (user_initiated) {
                var lock = self.state_store.acquireLock(self.alloc) catch |err| {
                    debugFailure(child_id, "cancel_lock", err);
                    return error.StateUnavailable;
                };
                defer lock.release();
                var registry = self.state_store.load(self.alloc) catch |err| {
                    debugFailure(child_id, "cancel_load", err);
                    return error.StateUnavailable;
                };
                defer registry.deinit(self.alloc);
                const child = registry.findById(child_id) orelse return error.ChildUnavailable;
                const active = child.active orelse return error.ChildUnavailable;
                if (active.root_turn_id != root_turn_id or !std.mem.eql(u8, active.id, work_id)) return error.ChildUnavailable;
                child.user_cancelled = true;
                registry.generation +|= 1;
                self.state_store.save(self.alloc, registry) catch |err| {
                    debugFailure(child_id, "cancel_save", err);
                    return error.StateUnavailable;
                };
            }
            slot.cancel.store(true, .seq_cst);
            if (slot.queued) self.finishQueuedLocked(slot, .cancelled);
            if (slot.worker) |worker| worker.requestCancel();
            self.changed();
            return;
        }
        return error.ChildUnavailable;
    }

    /// The parent drains tool callers before releasing its borrowed context.
    pub fn cancelAndJoin(self: *Owner, root_turn_id: u64, child_id: []const u8, work_id: []const u8) void {
        const slot = blk: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            for (self.slots.items) |candidate| {
                if (!candidate.matches(root_turn_id, child_id, work_id)) continue;
                if (candidate.completion == .running) {
                    candidate.cancel.store(true, .seq_cst);
                    if (candidate.queued) self.finishQueuedLocked(candidate, .cancelled);
                    // Stop approval waits without changing explicit cancellation to interruption.
                    if (candidate.worker) |worker| worker.requestShutdown();
                }
                candidate.waiters += 1;
                if (@import("builtin").is_test) self.waiters_changed.broadcast(io_mod.getIo());
                break :blk candidate;
            }
            return;
        };
        otel.event(.info, "subagent", "steering_child_join_started", .{}, "child_id={s}", .{child_id});
        slot.done.waitUncancelable(io_mod.getIo());
        self.mutex.lockUncancelable(io_mod.getIo());
        slot.waiters -= 1;
        self.waiters_changed.broadcast(io_mod.getIo());
        const unpublished = slot.completion == .unpublished;
        const reaped = self.takeCompletedSlotLocked(slot);
        self.mutex.unlock(io_mod.getIo());
        if (reaped) destroySlot(self, slot);
        if (unpublished) debugFailure(child_id, "cancel_join", error.StateUnavailable);
        otel.event(.info, "subagent", "steering_child_join_finished", .{}, "child_id={s}", .{child_id});
    }

    pub fn recoverInterrupted(self: *Owner) !void {
        var observed = try self.state_store.load(self.alloc);
        defer observed.deinit(self.alloc);
        if (observed.children.len == 0) return;

        var lock = try self.state_store.acquireLock(self.alloc);
        defer lock.release();
        var registry = try self.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        const generation = registry.generation;
        registry.interruptActive(self.alloc);
        if (registry.generation != generation) try self.state_store.save(self.alloc, registry);
        self.reconcileMemorials(self.alloc, registry) catch |err| debugFailure(self.state_store.parent_id, "memorial_reconcile", err);
    }

    pub fn deinit(self: *Owner) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        self.closed = true;
        for (self.slots.items) |slot| {
            slot.shutdown.store(true, .seq_cst);
            slot.cancel.store(true, .seq_cst);
            if (slot.queued) self.finishQueuedLocked(slot, .interrupted);
            if (slot.worker) |worker| worker.requestShutdown();
        }
        self.mutex.unlock(io_mod.getIo());

        for (self.slots.items) |slot| {
            destroySlot(self, slot);
        }
        self.slots.deinit(self.alloc);
        for (self.feedback.items) |item| item.deinit(self.alloc);
        self.feedback.deinit(self.alloc);
        self.* = undefined;
    }

    fn takeCompletedSlotLocked(self: *Owner, slot: *Slot) bool {
        for (self.slots.items, 0..) |candidate, candidate_index| {
            if (candidate == slot and candidate.completion != .running and candidate.waiters == 0) {
                _ = self.slots.swapRemove(candidate_index);
                return true;
            }
        }
        return false;
    }

    fn observe(self: *Owner, root_turn_id: u64, child_id: []const u8, work_id: []const u8) WaitError!Observation {
        var lock = self.state_store.acquireLock(self.alloc) catch
            return error.StateUnavailable;
        defer lock.release();
        var registry = self.state_store.load(self.alloc) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.StateUnavailable,
        };
        defer registry.deinit(self.alloc);
        const child = registry.findById(child_id) orelse return error.ChildUnavailable;
        if (child.active) |active| {
            if (active.root_turn_id == root_turn_id and std.mem.eql(u8, active.id, work_id)) return .{ .phase = child.phase };
        }
        if (child.last_root_turn_id != root_turn_id or !std.mem.eql(u8, child.last_work_id orelse return error.ChildUnavailable, work_id)) return error.ChildUnavailable;
        return .{ .phase = if (child.active == null) child.phase else .idle, .outcome = child.last_outcome, .failure = child.last_failure, .user_cancelled = child.user_cancelled };
    }

    fn phaseTransition(
        raw: *anyopaque,
        root_turn_id: u64,
        child_id: []const u8,
        work_id: []const u8,
        phase: child_state.Phase,
    ) !void {
        const self: *Owner = @ptrCast(@alignCast(raw));
        var lock = try self.state_store.acquireLock(self.alloc);
        defer lock.release();
        var registry = try self.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        const child = registry.findById(child_id) orelse return error.ChildUnavailable;
        const active = child.active orelse return error.StaleWork;
        if (active.root_turn_id != root_turn_id or !std.mem.eql(u8, active.id, work_id)) return error.StaleWork;
        child.phase = phase;
        registry.generation +|= 1;
        try self.state_store.save(self.alloc, registry);
        self.changed();
    }

    fn finish(
        self: *Owner,
        root_turn_id: u64,
        child_id: []const u8,
        work_id: []const u8,
        outcome: child_state.Outcome,
        failure: ?types.ModelFailureDiagnostic,
    ) ?Observation {
        var lock = self.state_store.acquireLock(self.alloc) catch |err| {
            debugFailure(child_id, "state_lock", err);
            return null;
        };
        defer lock.release();
        var registry = self.state_store.load(self.alloc) catch |err| {
            debugFailure(child_id, "state_load", err);
            return null;
        };
        defer registry.deinit(self.alloc);
        registry.finish(self.alloc, root_turn_id, child_id, work_id, outcome, failure) catch |err| {
            debugFailure(child_id, "state_finish", err);
            return null;
        };
        self.state_store.save(self.alloc, registry) catch |err| {
            debugFailure(child_id, "state_save", err);
            return null;
        };
        // Cemetery publication cannot rewrite the independently committed host outcome.
        // The registry retains the exact terminal report for restart reconciliation.
        self.reconcileMemorials(self.alloc, registry) catch |err| debugFailure(child_id, "memorial_publish", err);
        const child = registry.findById(child_id).?;
        return .{ .phase = child.phase, .outcome = child.last_outcome, .failure = child.last_failure, .user_cancelled = child.user_cancelled };
    }
};

fn destroySlot(owner: *Owner, slot: *Slot) void {
    if (slot.thread) |thread| thread.join();
    owner.mutex.lockUncancelable(io_mod.getIo());
    while (slot.waiters != 0) owner.waiters_changed.waitUncancelable(io_mod.getIo(), &owner.mutex);
    owner.mutex.unlock(io_mod.getIo());
    std.debug.assert(slot.route_refs == 0);
    owner.alloc.free(slot.child_id);
    owner.alloc.free(slot.work_id);
    owner.alloc.destroy(slot);
}

test "child feedback deduplicates operations and bounds queued receipts" {
    const alloc = std.testing.allocator;
    var worker = worker_runtime.WorkerRuntime{};
    var owner = Owner{ .alloc = alloc, .sessions = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .worker = &worker, .work_id = try alloc.dupe(u8, "work") };
    try owner.slots.append(alloc, slot);
    defer {
        slot.worker = null;
        worker.deinit(alloc);
        owner.deinit();
    }
    try std.testing.expect(worker.beginDirectProcessing(7));
    const fingerprint = [_]u8{1} ** 32;
    try std.testing.expect((try owner.steer(0, "child", "previous-work", "first", fingerprint, "same text")) == .waiting);
    try std.testing.expectEqual(@as(usize, 0), worker.queuedPromptCount());
    try std.testing.expect(owner.feedbackReplay(0, "first", fingerprint) == null);
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer(0, "child", "work", "first", fingerprint, "same text")).receipt);
    try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer(0, "child", "work", "first", fingerprint, "same text")).receipt);
    try std.testing.expect((try owner.steer(0, "child", "work", "first", [_]u8{2} ** 32, "different")) == .conflict);
    try std.testing.expectEqual(@as(usize, 1), worker.queuedPromptCount());
    for (1..64) |index| {
        const id = try std.fmt.allocPrint(alloc, "feedback-{d}", .{index});
        defer alloc.free(id);
        try std.testing.expectEqual(types.SteeringDelivery.queued, (try owner.steer(0, "child", "work", id, fingerprint, "same text")).receipt);
    }
    try std.testing.expect((try owner.steer(0, "child", "work", "overflow", fingerprint, "same text")) == .capacity);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const result = try worker.takeSteeringBoundaryInto(alloc, arena.allocator(), 7, .model);
    try std.testing.expectEqual(@as(usize, 64), result.continue_turn.len);
    try std.testing.expectEqual(types.SteeringDelivery.applied, owner.feedbackReplay(0, "first", fingerprint).?.receipt);
}

fn checkFeedbackAllocation(alloc: Allocator) !void {
    var owner = Owner{ .alloc = alloc, .sessions = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer owner.deinit();
    var worker = worker_runtime.WorkerRuntime{};
    defer {
        for (owner.slots.items) |slot| slot.worker = null;
        worker.deinit(alloc);
    }
    {
        const slot = try alloc.create(Slot);
        errdefer alloc.destroy(slot);
        slot.* = .{ .owner = &owner, .child_id = try mem_utils.dupe(alloc, "child"), .worker = &worker };
        errdefer mem_utils.free(alloc, slot.child_id);
        slot.work_id = try mem_utils.dupe(alloc, "work");
        errdefer mem_utils.free(alloc, slot.work_id);
        try owner.slots.append(alloc, slot);
    }
    try std.testing.expect(worker.beginDirectProcessing(1));
    const result = try owner.steer(0, "child", "work", "message", [_]u8{1} ** 32, "feedback");
    try std.testing.expectEqual(types.SteeringDelivery.queued, result.receipt);
}

test "child feedback allocation failure preserves ownership" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkFeedbackAllocation, .{});
}

fn slotMain(slot: *Slot) void {
    const owner = slot.owner;
    const outcome = runOne(slot);
    // Startup must not inspect the old slot between saved and in-memory completion.
    // Take owner before registry, matching cancellation and approval lock ordering.
    owner.mutex.lockUncancelable(io_mod.getIo());
    const completed = owner.finish(slot.root_turn_id, slot.child_id, slot.work_id, outcome.outcome, outcome.failure);
    slot.completion = if (completed) |value| .{ .published = value } else .unpublished;
    for (owner.feedback.items) |item| {
        if (item.root_turn_id == slot.root_turn_id and std.mem.eql(u8, item.child_id, slot.child_id)) {
            if (item.pending_prompt) |prompt| {
                item.receipt.state.store(.not_applied, .seq_cst);
                worker_runtime.freeQueuedPrompt(owner.alloc, prompt);
                item.pending_prompt = null;
            }
        }
    }
    slot.done.set(io_mod.getIo());
    owner.startQueuedLocked();
    owner.mutex.unlock(io_mod.getIo());
    owner.changed();
}

const OneOutcome = struct {
    outcome: child_state.Outcome,
    failure: ?types.ModelFailureDiagnostic = null,
};

fn runOne(slot: *Slot) OneOutcome {
    const owner = slot.owner;
    var snapshot = loadRunSnapshot(owner, slot.root_turn_id, slot.child_id, slot.work_id) catch |err| {
        debugFailure(slot.child_id, "run_snapshot", err);
        return failedOutcome("run_snapshot", err);
    };
    defer snapshot.deinit(owner.alloc);

    var loaded = owner.sessions.resumeTargetForWrite(
        owner.alloc,
        .{ .id = slot.child_id },
        owner.sessions.workspace_root,
        .{},
    ) catch |err| return failedOutcome("session_resume", err);
    defer {
        loaded.log.park();
        loaded.deinit(owner.alloc);
    }
    var turn = execution.TurnContext.init(
        owner.alloc,
        &loaded,
    ) catch |err| return failedOutcome("turn_initialization", err);
    defer turn.deinit();
    slot.metrics.mutex.lockUncancelable(io_mod.getIo());
    slot.metrics.cost_baseline = if (loaded.state.usage) |usage| usage.total_cost else 0;
    slot.metrics.mutex.unlock(io_mod.getIo());
    turn.live_metrics = &slot.metrics;
    turn.attachUsageAccounting(owner.sessions) catch |err|
        return failedOutcome("usage_accounting", err);
    turn.live_authority = owner.authority_resolver;
    turn.approval_registry = owner.approvals;
    turn.child_id = slot.child_id;
    turn.root_turn_id = slot.root_turn_id;
    turn.telemetry_ctx = slot.telemetry_ctx;
    turn.agent_name = snapshot.agent;
    turn.worker_ready_context = slot;
    turn.worker_ready_fn = Owner.workerReady;
    turn.approval_origin = snapshot.approval_origin;
    turn.active_work_id = snapshot.active.id;
    turn.phase_context = owner;
    turn.phase_fn = Owner.phaseTransition;
    owner.mutex.lockUncancelable(io_mod.getIo());
    slot.worker = turn.workerRuntime();
    slot.worker.?.ui_notifications = owner.ui_notifications;
    slot.worker.?.wake_observer = if (owner.status_observer) |observer| .{ .ctx = observer.ctx, .notify_fn = observer.notify_fn } else null;
    if (slot.cancel.load(.seq_cst)) slot.worker.?.requestShutdown();
    owner.mutex.unlock(io_mod.getIo());
    turn.approval_worker_route = workerRoute(slot);
    defer detachWorker(slot);

    var message = snapshot.active.queuedMessage(
        owner.alloc,
        owner.state_store.parent_id,
        snapshot.instructions,
    ) catch |err| return failedOutcome("message_preparation", err);
    defer message.deinit(owner.alloc);
    const admission = owner.services.capture(owner.alloc, .{
        .root_turn_id = slot.root_turn_id,
        .child_id = slot.child_id,
        .parent_id = owner.state_store.parent_id,
        .source_id = owner.state_store.parent_id,
        .preferences = .{
            .provider = loaded.state.preferences.provider,
            .model = loaded.state.preferences.model,
            .effort = loaded.state.preferences.effort,
        },
    }) catch |err| return if (err == error.Cancelled) .{
        .outcome = .cancelled,
    } else failedOutcome("admission", err);
    otel.log(
        .info,
        "subagent",
        slot.telemetry_ctx,
        "child turn admitted child_id={s} work_id={s} provider={s} model={s} effort={s}",
        .{
            slot.child_id,
            slot.work_id,
            admission.provider.label(),
            admission.model,
            admission.effort.label(),
        },
    );
    var owned_admission = admission;
    defer owned_admission.deinit(owner.alloc);
    const result = owner.services.run(
        &turn,
        message,
        admission,
        &slot.cancel,
    ) catch |err| {
        const outcome: child_state.Outcome = if (slot.shutdown.load(.seq_cst))
            .interrupted
        else if (slot.cancel.load(.seq_cst) or err == error.Cancelled)
            .cancelled
        else
            .failed;
        return .{
            .outcome = outcome,
            .failure = if (outcome == .failed)
                turn.failureDiagnostic() orelse execution.failureDiagnosticValue("agent_execution", @errorName(err))
            else
                null,
        };
    };
    if (slot.shutdown.load(.seq_cst)) return .{
        .outcome = .interrupted,
    };
    if (slot.cancel.load(.seq_cst)) return .{
        .outcome = .cancelled,
    };
    return .{
        .outcome = switch (result) {
            .completed => .completed,
            .awaiting_approval, .paused => .interrupted,
        },
    };
}

fn workerRoute(slot: *Slot) approval_registry.WorkerRoute {
    return .{
        .context = slot,
        .submit_fn = submitWorkerApproval,
        .cancel_fn = cancelWorkerApproval,
        .pin_fn = pinWorkerRoute,
        .release_fn = releaseWorkerRoute,
    };
}

fn submitWorkerApproval(
    raw: *anyopaque,
    request_id: u64,
    response: permission_request.OwnedPermissionResponse,
    commit: ?worker_runtime.WorkerRuntime.PermissionCommit,
) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    const worker = slot.worker orelse {
        var owned = response;
        owned.deinit();
        return .no_pending;
    };
    return worker.submitPermissionResponseAfterCommit(
        request_id,
        response,
        commit,
    );
}

fn cancelWorkerApproval(raw: *anyopaque) void {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    if (slot.worker) |worker| worker.cancelApprovalTurn();
}

fn pinWorkerRoute(raw: *anyopaque, root_turn_id: u64, child_id: []const u8, work_id: []const u8) bool {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    if (slot.worker == null or slot.completion != .running or !slot.matches(root_turn_id, child_id, work_id)) return false;
    slot.route_refs += 1;
    return true;
}

fn releaseWorkerRoute(raw: *anyopaque) void {
    const slot: *Slot = @ptrCast(@alignCast(raw));
    const owner = slot.owner;
    owner.mutex.lockUncancelable(io_mod.getIo());
    defer owner.mutex.unlock(io_mod.getIo());
    std.debug.assert(slot.route_refs > 0);
    slot.route_refs -= 1;
    if (slot.route_refs == 0) slot.route_changed.broadcast(io_mod.getIo());
}

fn detachWorker(slot: *Slot) void {
    const owner = slot.owner;
    _ = owner.approvals.invalidateWork(slot.root_turn_id, slot.child_id, slot.work_id) catch |err|
        debugFailure(slot.child_id, "approval_invalidate", err);
    owner.mutex.lockUncancelable(io_mod.getIo());
    while (slot.route_refs > 0) {
        slot.route_changed.waitUncancelable(io_mod.getIo(), &owner.mutex);
    }
    slot.worker = null;
    owner.mutex.unlock(io_mod.getIo());
}

const RunSnapshot = struct {
    active: child_state.ActiveWork,
    instructions: []u8,
    agent: ?[]u8,
    /// `<display name>  <task preview>` shown on the child's approval header.
    approval_origin: []u8,

    fn deinit(self: *RunSnapshot, alloc: Allocator) void {
        self.active.deinit(alloc);
        mem_utils.free(alloc, self.instructions);
        if (self.agent) |agent| mem_utils.free(alloc, agent);
        mem_utils.free(alloc, self.approval_origin);
        self.* = undefined;
    }
};

fn loadRunSnapshot(owner: *Owner, root_turn_id: u64, child_id: []const u8, work_id: []const u8) !RunSnapshot {
    var lock = try owner.state_store.acquireLock(owner.alloc);
    defer lock.release();
    var registry = try owner.state_store.load(owner.alloc);
    defer registry.deinit(owner.alloc);
    const child = registry.findById(child_id) orelse return error.ChildUnavailable;
    const active = child.active orelse return error.ChildUnavailable;
    if (active.root_turn_id != root_turn_id or !std.mem.eql(u8, active.id, work_id)) return error.ChildUnavailable;
    const owned_active = try active.clone(owner.alloc);
    errdefer {
        var value = owned_active;
        value.deinit(owner.alloc);
    }
    const instructions: []u8 = if (child.instructions().len == 0)
        &.{}
    else
        try owner.alloc.dupe(u8, child.instructions());
    errdefer mem_utils.free(owner.alloc, instructions);
    const agent: ?[]u8 = if (child.agentName()) |name| try owner.alloc.dupe(u8, name) else null;
    errdefer if (agent) |name| owner.alloc.free(name);
    var ordinal: u32 = 0;
    for (registry.children) |candidate| {
        if (candidate.kind != .one_off) continue;
        ordinal += 1;
        if (std.mem.eql(u8, candidate.id, child_id)) break;
    }
    var name_buf: [32]u8 = undefined;
    const display = tool_presentation.subagentDisplayName(&name_buf, @enumFromInt(owner.locale.load(.monotonic)), child.agentName(), if (child.kind == .one_off) ordinal else 0);
    const approval_origin = try std.fmt.allocPrint(owner.alloc, "{s}  {s}", .{
        display,
        active.message[0..text_utils.utf8BackwardBoundary(active.message, @min(active.message.len, 80))],
    });
    std.mem.replaceScalar(u8, approval_origin, '\n', ' ');
    return .{
        .active = owned_active,
        .instructions = instructions,
        .agent = agent,
        .approval_origin = approval_origin,
    };
}

fn failedOutcome(stage: []const u8, err: anyerror) OneOutcome {
    otel.log(.err, "subagent", .{}, "child execution failed stage={s} err={s}", .{ stage, @errorName(err) });
    return .{
        .outcome = .failed,
        .failure = execution.failureDiagnosticValue(stage, @errorName(err)),
    };
}

fn debugFailure(child_id: []const u8, stage: []const u8, err: anyerror) void {
    otel.log(
        .err,
        "subagent",
        .{},
        "managed child state update failed child_id={s} stage={s} err={s}",
        .{ child_id, stage, @errorName(err) },
    );
}

test "subagent completion takes the owner lock before the registry lock" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const Harness = struct {
        owner: *Owner = undefined,
        outcome: child_state.Outcome,
        fail_save: bool,
        finishing: bool = false,
        checked: bool = false,
        owner_was_unlocked: bool = false,

        fn capture(_: ?*anyopaque, allocator: Allocator, request: execution.CaptureRequest) execution.ServiceError!domain.AdmissionSnapshot {
            return domain.captureAdmission(allocator, .{
                .parent_id = request.parent_id,
                .source_id = request.source_id,
                .model = request.preferences.model,
                .effort = request.preferences.effort,
            }) catch return error.AdmissionFailed;
        }

        fn run(raw: ?*anyopaque, _: *execution.TurnContext, _: domain.QueuedMessage, _: domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.finishing = true;
            return if (self.outcome == .cancelled) error.Cancelled else .completed;
        }

        fn tryLock(raw: ?*anyopaque, file: std.Io.File) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.finishing) {
                self.checked = true;
                if (self.owner.mutex.tryLock()) {
                    self.owner_was_unlocked = true;
                    self.owner.mutex.unlock(io_mod.getIo());
                }
            }
            return file.tryLock(io_mod.getIo(), .exclusive);
        }

        fn syncFile(raw: ?*anyopaque, file: std.Io.File) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.finishing and self.fail_save) return error.InputOutput;
            try file.sync(io_mod.getIo());
        }
    };
    for ([_]struct { outcome: child_state.Outcome, fail_save: bool }{
        .{ .outcome = .completed, .fail_save = false },
        .{ .outcome = .cancelled, .fail_save = false },
        .{ .outcome = .completed, .fail_save = true },
    }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        var sessions = try session_store.Store.initFromHome(alloc, root, root);
        defer sessions.deinit(alloc);
        for ([_][]const u8{ "completion-parent", "completion-child" }) |id| {
            var writable = try sessions.startWritableSession(alloc, .{
                .id = @constCast(id),
                .origin_workspace_root = @constCast(root),
                .workspace_root = @constCast(root),
                .created_at_ms = 1,
                .updated_at_ms = 1,
                .conversation_language = @import("../session/session.zig").ConversationLanguage.literal("en"),
                .history = &.{},
                .total_input_tokens = 0,
                .total_output_tokens = 0,
                .preferences = .{ .model = @constCast("test"), .effort = .auto, .fast_mode = false },
            });
            writable.deinit(alloc);
        }
        var approvals = approval_registry.Registry{ .alloc = alloc };
        defer approvals.deinit();
        var harness = Harness{ .outcome = case.outcome, .fail_save = case.fail_save };
        var owner = Owner{
            .alloc = alloc,
            .sessions = &sessions,
            .state_store = .{ .sessions = &sessions, .parent_id = "completion-parent" },
            .services = .{ .context = &harness, .capture_fn = Harness.capture, .run_fn = Harness.run },
            .authority_resolver = undefined,
            .approvals = &approvals,
        };
        defer owner.deinit();
        harness.owner = &owner;
        {
            var registry = try child_state.Registry.init(alloc, "completion-parent");
            defer registry.deinit(alloc);
            try registry.appendPersistent(alloc, "completion-child", "reviewer", "", .{
                .id = @constCast("completion-work"),
                .message = @constCast("reply"),
                .created_at_ms = 1,
            });
            try owner.state_store.save(alloc, registry);
        }
        owner.state_store.options = .{
            .replace_ops = .{ .ctx = &harness, .sync_file = Harness.syncFile },
            .lock_ops = .{ .ctx = &harness, .try_lock = Harness.tryLock },
        };
        var slot = Slot{ .owner = &owner, .child_id = @constCast("completion-child"), .work_id = @constCast("completion-work") };
        slotMain(&slot);
        harness.finishing = false;
        try std.testing.expectEqual(true, harness.checked);
        try std.testing.expectEqual(false, harness.owner_was_unlocked);
        try std.testing.expect(slot.done.isSet());
        try std.testing.expect(slot.worker == null);
        const expected: std.meta.Tag(@TypeOf(slot.completion)) = if (case.fail_save) .unpublished else .published;
        try std.testing.expectEqual(expected, std.meta.activeTag(slot.completion));
        try std.testing.expect(owner.mutex.tryLock());
        owner.mutex.unlock(io_mod.getIo());
        var lock = try owner.state_store.acquireLock(alloc);
        defer lock.release();
        var saved = try owner.state_store.load(alloc);
        defer saved.deinit(alloc);
        try std.testing.expectEqual(if (case.fail_save) child_state.Phase.running else .finished, saved.children[0].phase);
        try std.testing.expectEqual(if (case.fail_save) null else case.outcome, saved.children[0].last_outcome);
    }
}

test "managed owner cancellation during admission never enters runner" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const Harness = struct {
        slot: *Slot = undefined,
        run_calls: usize = 0,

        fn capture(raw: ?*anyopaque, allocator: Allocator, request: execution.CaptureRequest) execution.ServiceError!domain.AdmissionSnapshot {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.slot.cancel.store(true, .seq_cst);
            return domain.captureAdmission(allocator, .{
                .parent_id = request.parent_id,
                .source_id = request.source_id,
                .model = request.preferences.model,
                .effort = request.preferences.effort,
            }) catch return error.AdmissionFailed;
        }

        fn run(raw: ?*anyopaque, _: *execution.TurnContext, _: domain.QueuedMessage, _: domain.AdmissionSnapshot, _: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.run_calls += 1;
            return .completed;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var sessions = try session_store.Store.initFromHome(alloc, root, root);
    defer sessions.deinit(alloc);
    for ([_][]const u8{ "parent", "child" }) |id| {
        var writable = try sessions.startWritableSession(alloc, .{
            .id = @constCast(id),
            .origin_workspace_root = @constCast(root),
            .workspace_root = @constCast(root),
            .created_at_ms = 1,
            .updated_at_ms = 1,
            .conversation_language = @import("../session/session.zig").ConversationLanguage.literal("en"),
            .history = &.{},
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .preferences = .{ .model = @constCast("test"), .effort = .auto, .fast_mode = false },
        });
        writable.deinit(alloc);
    }
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var harness = Harness{};
    var owner = Owner{
        .alloc = alloc,
        .sessions = &sessions,
        .state_store = .{ .sessions = &sessions, .parent_id = "parent" },
        .services = .{ .context = &harness, .capture_fn = Harness.capture, .run_fn = Harness.run },
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    defer owner.deinit();
    {
        var registry = try child_state.Registry.init(alloc, "parent");
        defer registry.deinit(alloc);
        try registry.appendOneOff(alloc, "child", .{
            .id = @constCast("work"),
            .message = @constCast("child request"),
            .created_at_ms = 1,
        });
        try owner.state_store.save(alloc, registry);
    }
    var slot = Slot{ .owner = &owner, .child_id = @constCast("child"), .work_id = @constCast("work") };
    harness.slot = &slot;
    slotMain(&slot);
    try std.testing.expect(slot.done.isSet());
    try std.testing.expect(slot.worker == null);
    try std.testing.expect(slot.completion == .published);
    try std.testing.expectEqual(child_state.Outcome.cancelled, slot.completion.published.outcome.?);
    try std.testing.expect(slot.completion.published.failure == null);
    try std.testing.expectEqual(@as(usize, 0), harness.run_calls);
}

test "managed owner cancellation join rejects pending late and unattached permissions" {
    try test_tier.requireSlow();
    for (std.enums.values(CancellationTiming)) |timing| try testCancellationJoin(timing);
}

const CancellationTiming = enum { pending, before_permission, before_attachment };

const CancellationJoinTest = struct {
    owner: *Owner,
    slot: *Slot,
    start: std.Io.Event = .unset,
    entered: std.Io.Event = .unset,
    permission: std.Io.Event = .unset,
    registered: std.Io.Event = .unset,
    returned: std.Io.Event = .unset,
    invalidated: std.Io.Event = .unset,
    finish: std.Io.Event = .unset,
    turn: ?*execution.TurnContext = null,
    request_id: u64 = 0,
    decision: ?types.ToolPermissionDecision = null,
    effects: usize = 0,
    commits: usize = 0,

    fn childMain(self: *@This()) void {
        self.start.waitUncancelable(io_mod.getIo());
        slotMain(self.slot);
    }

    fn joinMain(self: *@This()) void {
        self.owner.cancelAndJoin(0, "child", "work");
    }

    fn capture(_: ?*anyopaque, alloc: Allocator, request: execution.CaptureRequest) execution.ServiceError!domain.AdmissionSnapshot {
        return domain.captureAdmission(alloc, .{
            .parent_id = request.parent_id,
            .source_id = request.source_id,
            .model = request.preferences.model,
            .effort = request.preferences.effort,
        }) catch return error.AdmissionFailed;
    }

    fn run(raw: ?*anyopaque, turn: *execution.TurnContext, _: domain.QueuedMessage, _: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        self.turn = turn;
        defer {
            self.returned.set(io_mod.getIo());
            self.finish.waitUncancelable(io_mod.getIo());
        }
        const worker = turn.workerRuntime();
        worker.worker_mutex.lockUncancelable(io_mod.getIo());
        worker.worker_processing = true;
        worker.worker_mutex.unlock(io_mod.getIo());
        self.entered.set(io_mod.getIo());
        self.permission.waitUncancelable(io_mod.getIo());
        var response = worker.requestPermissionBlockingObserved(
            turn.alloc,
            .{ .label = "review child action" },
            null,
            .{ .context = self, .observe_fn = observe },
        ) catch return error.ProviderFailed;
        defer response.deinit();
        self.decision = response.decision;
        if (cancel.load(.seq_cst) or worker.isCancelRequested()) return error.Cancelled;
        self.effects += 1;
        return .completed;
    }

    fn observe(raw: *anyopaque, _: *worker_runtime.WorkerRuntime, request: permission_request.PermissionRequest) error{ OutOfMemory, PermissionRegistrationFailed, PermissionCapacityExceeded }!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const turn = self.turn.?;
        Owner.phaseTransition(self.owner, 0, "child", "work", .awaiting_approval) catch
            return error.PermissionRegistrationFailed;
        var route = turn.approval_worker_route.?;
        route.cancel_fn = cancelApproval;
        self.owner.approvals.registerTool("approval", "child", "agent 1  task", "parent", "work", request, route) catch
            return error.PermissionRegistrationFailed;
        self.request_id = request.id;
        self.registered.set(io_mod.getIo());
    }

    fn cancelApproval(raw: *anyopaque) void {
        cancelWorkerApproval(raw);
        const slot: *Slot = @ptrCast(@alignCast(raw));
        const self: *@This() = @ptrCast(@alignCast(slot.owner.services.context.?));
        self.invalidated.set(io_mod.getIo());
    }

    fn commit(raw: *anyopaque) worker_runtime.WorkerRuntime.PermissionCommitError!void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.commits += 1;
    }

    fn rescue(self: *@This()) void {
        self.owner.mutex.lockUncancelable(io_mod.getIo());
        defer self.owner.mutex.unlock(io_mod.getIo());
        self.slot.cancel.store(true, .seq_cst);
        if (self.slot.worker) |worker| worker.requestShutdown();
    }

    fn wait(event: *std.Io.Event) !void {
        try event.waitTimeout(io_mod.getIo(), .{ .duration = .{
            .clock = .awake,
            .raw = .fromMilliseconds(1000),
        } });
    }
};

fn testCancellationJoin(timing: CancellationTiming) !void {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer mem_utils.free(alloc, root);
    var sessions = try session_store.Store.initFromHome(alloc, root, root);
    defer sessions.deinit(alloc);
    for ([_][]const u8{ "parent", "child" }) |id| {
        var writable = try sessions.startWritableSession(alloc, .{
            .id = @constCast(id),
            .origin_workspace_root = @constCast(root),
            .workspace_root = @constCast(root),
            .created_at_ms = 1,
            .updated_at_ms = 1,
            .conversation_language = @import("../session/session.zig").ConversationLanguage.literal("en"),
            .history = &.{},
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .preferences = .{ .model = @constCast("test"), .effort = .auto, .fast_mode = false },
        });
        writable.deinit(alloc);
    }
    const state_store = child_state.Store{ .sessions = &sessions, .parent_id = "parent" };
    {
        var registry = try child_state.Registry.init(alloc, "parent");
        defer registry.deinit(alloc);
        try registry.appendOneOff(alloc, "child", .{
            .id = @constCast("work"),
            .message = @constCast("child request"),
            .created_at_ms = 1,
        });
        try state_store.save(alloc, registry);
    }
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .sessions = &sessions,
        .state_store = state_store,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try mem_utils.dupe(alloc, "child"), .work_id = try mem_utils.dupe(alloc, "work") };
    try owner.slots.append(alloc, slot);
    var fixture = CancellationJoinTest{ .owner = &owner, .slot = slot };
    owner.services = .{ .context = &fixture, .capture_fn = CancellationJoinTest.capture, .run_fn = CancellationJoinTest.run };
    slot.thread = try io_mod.spawnThread(.{}, CancellationJoinTest.childMain, .{&fixture});
    // Release every gate and stop the real worker even when an assertion fails.
    errdefer {
        fixture.start.set(io_mod.getIo());
        fixture.permission.set(io_mod.getIo());
        fixture.finish.set(io_mod.getIo());
    }
    if (timing != .before_attachment) {
        fixture.start.set(io_mod.getIo());
        try CancellationJoinTest.wait(&fixture.entered);
    }
    if (timing == .pending) {
        fixture.permission.set(io_mod.getIo());
        try CancellationJoinTest.wait(&fixture.registered);
    }
    var rescued = false;
    {
        const joiner = try io_mod.spawnThread(.{}, CancellationJoinTest.joinMain, .{&fixture});
        var route_pinned = false;
        const route = workerRoute(slot);
        defer joiner.join();
        defer {
            if (timing != .before_attachment) fixture.rescue();
            fixture.start.set(io_mod.getIo());
            fixture.permission.set(io_mod.getIo());
            fixture.finish.set(io_mod.getIo());
            if (route_pinned) route.release_fn(route.context);
        }
        // The owner lock makes cancellation observation occur after its worker request.
        owner.mutex.lockUncancelable(io_mod.getIo());
        while (!slot.cancel.load(.seq_cst)) owner.waiters_changed.waitUncancelable(io_mod.getIo(), &owner.mutex);
        owner.mutex.unlock(io_mod.getIo());
        fixture.start.set(io_mod.getIo());
        if (timing != .before_attachment) {
            try CancellationJoinTest.wait(&fixture.entered);
            route_pinned = route.pin_fn(route.context, 0, "child", "work");
            try std.testing.expect(route_pinned);
            fixture.permission.set(io_mod.getIo());
            // Rescue blocked permission waits so regressions fail instead of hanging.
            rescued = if (CancellationJoinTest.wait(&fixture.returned)) |_| false else |_| blk: {
                fixture.rescue();
                try CancellationJoinTest.wait(&fixture.returned);
                break :blk true;
            };
            try std.testing.expectEqual(@as(?types.ToolPermissionDecision, .deny), fixture.decision);
            for ([_]types.ToolPermissionDecision{ .once, .deny }) |decision| {
                try std.testing.expectEqual(worker_runtime.PermissionSubmissionResult.no_pending, try route.submit_fn(
                    route.context,
                    fixture.request_id,
                    permission_request.OwnedPermissionResponse.init(alloc, decision, null),
                    .{ .context = &fixture, .commit_fn = CancellationJoinTest.commit },
                ));
            }
            try std.testing.expectEqual(@as(usize, 0), fixture.commits);
            try std.testing.expect(!slot.shutdown.load(.seq_cst));
            fixture.finish.set(io_mod.getIo());
            // Detach invalidates the approval, but cannot release the worker while pinned.
            try CancellationJoinTest.wait(&fixture.invalidated);
            try std.testing.expectEqual(@as(u64, 2), approvals.pendingRevision());
            owner.mutex.lockUncancelable(io_mod.getIo());
            const retained = slot.worker != null and slot.route_refs == 1 and slot.completion == .running;
            owner.mutex.unlock(io_mod.getIo());
            try std.testing.expect(retained);
        }
    }
    if (timing == .before_attachment) {
        try std.testing.expect(!fixture.entered.isSet());
        try std.testing.expect(fixture.turn == null);
        try std.testing.expect(fixture.decision == null);
    }
    try std.testing.expectEqual(@as(usize, 0), fixture.effects);
    try std.testing.expectEqual(@as(usize, 0), owner.slots.items.len);
    const observation = try owner.observe(0, "child", "work");
    try std.testing.expectEqual(child_state.Outcome.cancelled, observation.outcome.?);
    try std.testing.expect(observation.failure == null);
    var pending = try approvals.firstPendingRequest(alloc, "parent");
    defer if (pending) |*request| request.deinit(alloc);
    try std.testing.expect(pending == null);
    try std.testing.expectEqual(false, rescued);
}

test "subagent failure to publish completion returns state unavailable instead of waiting" {
    const alloc = std.testing.allocator;
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .sessions = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{
        .owner = &owner,
        .child_id = try alloc.dupe(u8, "child"),
        .work_id = try alloc.dupe(u8, "work"),
        .completion = .unpublished,
    };
    try owner.slots.append(alloc, slot);
    const Waiter = struct {
        owner: *Owner,
        result: ?WaitError = null,
        fn run(self: *@This()) void {
            _ = self.owner.wait(0, "child", "work", .{ .clock = .awake, .raw = .fromSeconds(30) }) catch |err| {
                self.result = err;
                return;
            };
        }
    };
    var waiter = Waiter{ .owner = &owner };
    const thread = try io_mod.spawnThread(.{}, Waiter.run, .{&waiter});
    var joined = false;
    defer if (!joined) {
        slot.done.set(io_mod.getIo());
        thread.join();
    };
    owner.mutex.lockUncancelable(io_mod.getIo());
    while (slot.waiters != 1) owner.waiters_changed.waitUncancelable(io_mod.getIo(), &owner.mutex);
    const reaped = owner.takeCompletedSlotLocked(slot);
    owner.mutex.unlock(io_mod.getIo());
    try std.testing.expect(!reaped);
    slot.done.set(io_mod.getIo());
    thread.join();
    joined = true;
    try std.testing.expectEqual(@as(?WaitError, error.StateUnavailable), waiter.result);
    try std.testing.expectEqual(@as(usize, 0), owner.slots.items.len);
}

test "subagent wait preserves terminal observation while another child starts" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var sessions = try session_store.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try sessions.startWritableSession(alloc, .{
        .id = @constCast("wait-parent"),
        .origin_workspace_root = @constCast(home),
        .workspace_root = @constCast(home),
        .created_at_ms = 1,
        .updated_at_ms = 1,
        .conversation_language = @import("../session/session.zig").ConversationLanguage.literal("en"),
        .preferences = .{ .model = @constCast("test"), .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    });
    defer parent.deinit(alloc);
    const store = child_state.Store{ .sessions = &sessions, .parent_id = "wait-parent" };
    var registry = try child_state.Registry.init(alloc, "wait-parent");
    defer registry.deinit(alloc);
    try registry.appendPersistent(alloc, "child", "reviewer", "", .{ .id = @constCast("old-work"), .message = @constCast("old task"), .created_at_ms = 1 });
    try registry.finish(alloc, 0, "child", "old-work", .completed, null);
    try registry.appendPersistent(alloc, "descendant", "descendant", "", .{ .id = @constCast("new-work"), .message = @constCast("new task"), .created_at_ms = 2 });
    try store.save(alloc, registry);
    var owner = Owner{ .alloc = alloc, .sessions = &sessions, .state_store = store, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .child_id = try alloc.dupe(u8, "child"), .work_id = try alloc.dupe(u8, "old-work"), .completion = .{ .published = .{ .phase = .finished, .outcome = .completed } } };
    try owner.slots.append(alloc, slot);
    slot.done.set(io_mod.getIo());
    const observed = try owner.wait(0, "child", "old-work", .{ .clock = .awake, .raw = .fromMilliseconds(1) });
    try std.testing.expectEqual(child_state.Phase.finished, observed.phase);
    try std.testing.expectEqual(@as(?child_state.Outcome, .completed), observed.outcome);
    const current = try owner.observe(0, "descendant", "new-work");
    try std.testing.expectEqual(child_state.Phase.running, current.phase);
}

test "worker detach invalidates approval routes before worker deinit" {
    const alloc = std.testing.allocator;
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{
        .alloc = alloc,
        .sessions = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &approvals,
    };
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    worker.worker_processing = true;
    worker.pending_permission_waiting = true;
    worker.pending_permission_request_shared =
        try permission_request.OwnedPermissionRequest.dupe(
            alloc,
            .{ .id = 9, .label = "review" },
        );
    var slot = Slot{
        .owner = &owner,
        .child_id = try alloc.dupe(u8, "child"),
        .work_id = @constCast("work"),
        .worker = &worker,
    };
    defer alloc.free(slot.child_id);
    const route = workerRoute(&slot);
    try approvals.registerTool(
        "approval",
        "child",
        "reviewer  Check keys",
        "root",
        "work",
        .{ .id = 9, .label = "review" },
        route,
    );

    detachWorker(&slot);
    try std.testing.expect(slot.worker == null);
    var pending = try approvals.firstPendingRequest(alloc, "root");
    defer if (pending) |*request| request.deinit(alloc);
    try std.testing.expect(pending == null);
    try std.testing.expectEqual(
        worker_runtime.PermissionSubmissionResult.no_pending,
        try route.submit_fn(
            route.context,
            9,
            permission_request.OwnedPermissionResponse.init(alloc, .deny, null),
            null,
        ),
    );
}

test "managed owner rejects stale root and work cancellation before worker attachment" {
    const alloc = std.testing.allocator;
    var owner = Owner{ .alloc = alloc, .sessions = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = undefined };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .root_turn_id = 22, .child_id = try alloc.dupe(u8, "reviewer"), .work_id = try alloc.dupe(u8, "work-b") };
    try owner.slots.append(alloc, slot);
    try std.testing.expectError(error.ChildUnavailable, owner.wait(11, "reviewer", "work-b", .{ .clock = .awake, .raw = .fromMilliseconds(0) }));
    try std.testing.expectError(error.ChildUnavailable, owner.wait(22, "reviewer", "work-a", .{ .clock = .awake, .raw = .fromMilliseconds(0) }));
    try std.testing.expect(owner.hasRunningChildWork(22, "reviewer", "work-b"));
    try std.testing.expect(!owner.hasRunningChildWork(11, "reviewer", "work-b"));
    var calls: [1]live_metrics.LiveCall = undefined;
    try std.testing.expect(owner.liveCalls(11, "reviewer", "work-b", &calls) == null);
    try std.testing.expectError(error.ChildUnavailable, owner.cancel(11, "reviewer", "work-a"));
    try std.testing.expectError(error.ChildUnavailable, owner.cancel(11, "reviewer", "work-b"));
    try std.testing.expectError(error.ChildUnavailable, owner.cancel(22, "reviewer", "work-a"));
    owner.cancelAndJoin(11, "reviewer", "work-a");
    owner.cancelAndJoin(11, "reviewer", "work-b");
    owner.cancelAndJoin(22, "reviewer", "work-a");
    try std.testing.expect(!slot.cancel.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), owner.slots.items.len);
    try owner.cancel(22, "reviewer", "work-b");
    try std.testing.expect(slot.cancel.load(.seq_cst));
}

test "managed hosted status notifies its observer without waking the terminal" {
    if (comptime @import("builtin").os.tag == .wasi) return test_tier.skip(.platform_unsupported, "WASI has no terminal wake descriptor");
    const Probe = struct {
        notifications: usize = 0,

        fn notify(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.notifications += 1;
        }

        fn terminalPending() !bool {
            const fd = ui_wake.global.pollFd().?;
            if (comptime @import("builtin").os.tag == .windows) {
                const zero_timeout: std.os.windows.LARGE_INTEGER = 0;
                return std.os.windows.ntdll.NtWaitForSingleObject(fd, .FALSE, &zero_timeout) == .WAIT_0;
            } else {
                var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
                _ = try std.posix.poll(&fds, 0);
                return fds[0].revents & std.posix.POLL.IN != 0;
            }
        }
    };
    const owns_wake = ui_wake.global.pollFd() == null;
    try ui_wake.global.init();
    defer if (owns_wake) ui_wake.global.deinit();
    ui_wake.global.drain();
    const alloc = std.testing.allocator;
    var probe: Probe = .{};
    var owner = Owner{
        .alloc = alloc,
        .sessions = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = undefined,
        .status_observer = .{ .ctx = &probe, .notify_fn = Probe.notify },
        .ui_notifications = false,
    };
    defer owner.deinit();
    const slot = try alloc.create(Slot);
    slot.* = .{ .owner = &owner, .root_turn_id = 22, .child_id = try alloc.dupe(u8, "reviewer"), .work_id = try alloc.dupe(u8, "work") };
    try owner.slots.append(alloc, slot);
    try owner.cancel(22, "reviewer", "work");
    try std.testing.expectEqual(@as(usize, 1), probe.notifications);
    try std.testing.expect(owner.takeStatusChanged());
    try std.testing.expect(!owner.takeStatusChanged());
    try std.testing.expect(!try Probe.terminalPending());
    owner.status_observer = null;
    owner.ui_notifications = true;
    try owner.cancel(22, "reviewer", "work");
    try std.testing.expectEqual(@as(usize, 1), probe.notifications);
    try std.testing.expect(try Probe.terminalPending());
    ui_wake.global.drain();
}

test "child approvals project and validate root child and work before routing" {
    const alloc = std.testing.allocator;
    var approvals = approval_registry.Registry{ .alloc = alloc };
    defer approvals.deinit();
    var owner = Owner{ .alloc = alloc, .sessions = undefined, .state_store = undefined, .services = undefined, .authority_resolver = undefined, .approvals = &approvals };
    defer owner.deinit();
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    worker.worker_processing = true;
    worker.pending_permission_waiting = true;
    const request = permission_request.PermissionRequest{ .id = 9, .root_turn_id = 22, .label = "review" };
    worker.pending_permission_request_shared = try permission_request.OwnedPermissionRequest.dupe(alloc, request);
    var slot = Slot{ .owner = &owner, .root_turn_id = 22, .child_id = @constCast("child"), .work_id = @constCast("work-b"), .worker = &worker };
    defer detachWorker(&slot);
    var stale_request = request;
    stale_request.root_turn_id = 11;
    try approvals.registerTool("stale-root", "child", "reviewer", "parent", "work-b", stale_request, workerRoute(&slot));
    try std.testing.expectEqual(approval_registry.ResolveResult.rejected, try approvals.resolve(11, "stale-root", "child", "work-b", .once, null));
    try approvals.registerTool("stale-work", "child", "reviewer", "parent", "work-a", request, workerRoute(&slot));
    try std.testing.expectEqual(approval_registry.ResolveResult.rejected, try approvals.resolve(22, "stale-work", "child", "work-a", .once, null));
    try std.testing.expect(worker.pending_permission_response == null);
    try std.testing.expect(!slot.cancel.load(.seq_cst));
    try approvals.registerTool("approval", "child", "reviewer", "parent", "work-b", request, workerRoute(&slot));
    var pending = (try approvals.firstPendingRequest(alloc, "parent")).?;
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 22), pending.request.view().root_turn_id);
    const tuple = pending.request.view().child_work.?;
    try std.testing.expectEqualStrings("approval", tuple.request_id);
    try std.testing.expectEqualStrings("child", tuple.child_id);
    try std.testing.expectEqualStrings("work-b", tuple.work_id);
    try std.testing.expectError(error.StaleRequest, approvals.resolve(11, "approval", "child", "work-b", .once, null));
    try std.testing.expectError(error.StaleRequest, approvals.resolve(22, "approval", "child", "work-a", .once, null));
    try std.testing.expectError(error.WrongChild, approvals.resolve(22, "approval", "other", "work-b", .once, null));
    try std.testing.expectEqual(@as(usize, 1), approvals.bindings.items.len);
    try std.testing.expectEqual(approval_registry.ResolveResult.accepted, try approvals.resolve(22, "approval", "child", "work-b", .deny, null));
    try std.testing.expectEqual(@as(usize, 0), approvals.bindings.items.len);
    try std.testing.expect(!slot.cancel.load(.seq_cst));
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, worker.pending_permission_response.?.decision);
    try std.testing.expect(!worker.worker_cancel_requested.load(.seq_cst));
}

test "captured child denial ignores colliding foreground requests and stale work" {
    const tool_host = @import("tool_host.zig");
    const alloc = std.testing.allocator;
    var host = tool_host.Runtime{
        .alloc = alloc,
        .sessions = undefined,
        .root_id = @constCast("parent"),
        .host_authority = undefined,
        .child_runner = undefined,
        .approvals = .{ .alloc = alloc },
        .authority_resolver = undefined,
        .managed = undefined,
    };
    defer host.approvals.deinit();
    host.managed = .{
        .alloc = alloc,
        .sessions = undefined,
        .state_store = undefined,
        .services = undefined,
        .authority_resolver = undefined,
        .approvals = &host.approvals,
    };
    defer host.managed.deinit();
    var foreground: worker_runtime.WorkerRuntime = .{};
    defer foreground.deinit(alloc);
    try std.testing.expect(foreground.beginDirectProcessing(99));
    foreground.pending_permission_waiting = true;
    foreground.pending_permission_request_shared = try permission_request.OwnedPermissionRequest.dupe(alloc, .{
        .id = 9,
        .root_turn_id = 99,
        .label = "unrelated foreground request",
    });
    var child_worker = worker_runtime.WorkerRuntime{};
    defer child_worker.deinit(alloc);
    try std.testing.expect(child_worker.beginDirectProcessing(7));
    child_worker.pending_permission_waiting = true;
    const request = permission_request.PermissionRequest{ .id = 9, .root_turn_id = 22, .label = "child request" };
    child_worker.pending_permission_request_shared = try permission_request.OwnedPermissionRequest.dupe(alloc, request);
    var slot = Slot{
        .owner = &host.managed,
        .root_turn_id = 22,
        .child_id = @constCast("child"),
        .work_id = @constCast("work-b"),
        .worker = &child_worker,
    };
    defer detachWorker(&slot);
    try host.approvals.registerTool("approval", "child", "reviewer", "parent", "work-b", request, workerRoute(&slot));
    var pending = (try host.pendingApprovalRequest(alloc)).?;
    defer pending.deinit(alloc);
    var stale = pending.request.view();
    stale.child_work.?.work_id = "work-a";
    try std.testing.expectError(error.StaleRequest, host.resolveApproval(.{
        .root_turn_id = stale.root_turn_id,
        .request_id = stale.child_work.?.request_id,
        .child_id = stale.child_work.?.child_id,
        .work_id = stale.child_work.?.work_id,
        .decision = .deny,
    }));
    try std.testing.expect(child_worker.pending_permission_response == null);
    try std.testing.expect(foreground.pending_permission_response == null);
    try std.testing.expectEqual(@as(usize, 1), host.approvals.bindings.items.len);

    const captured = pending.request.view();
    const options: tool_host.ApprovalResolveOptions = .{
        .root_turn_id = captured.root_turn_id,
        .request_id = captured.child_work.?.request_id,
        .child_id = captured.child_work.?.child_id,
        .work_id = captured.child_work.?.work_id,
        .decision = .deny,
    };
    try std.testing.expectEqual(approval_registry.ResolveResult.accepted, try host.resolveApproval(options));
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, child_worker.pending_permission_response.?.decision);
    try std.testing.expect(!slot.cancel.load(.seq_cst));
    try std.testing.expect(!child_worker.worker_cancel_requested.load(.seq_cst));
    try std.testing.expect(!foreground.worker_cancel_requested.load(.seq_cst));
    try std.testing.expect(foreground.pending_permission_response == null);
    try std.testing.expect(foreground.pending_permission_waiting);
    try std.testing.expectEqual(@as(u64, 99), foreground.pending_permission_request_shared.?.root_turn_id);
    try std.testing.expectEqual(@as(u64, 9), foreground.pending_permission_request_shared.?.id);
    try std.testing.expectError(error.RequestNotFound, host.resolveApproval(options));
    try std.testing.expect(foreground.pending_permission_response == null);
}
