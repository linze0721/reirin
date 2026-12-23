const std = @import("std");
const io_mod = @import("../shared/io.zig");
const atomic_value = @import("../mcp/atomic_value.zig");
const worker_runtime = @import("worker_runtime.zig");
const types = @import("../shared/types.zig");
const permission_request = @import("../permissions/permission_request.zig");
const text_utils = @import("../shared/text_utils.zig");
const progress = @import("../progress/progress_graph.zig");
const session_child_store = @import("../session/session_child_store.zig");

pub const TurnId = u64;
pub const RequestKey = struct { turn_id: TurnId, request_id: u64 };
pub const State = enum {
    admitted,
    foreground_running,
    background_running,
    completed,
    failed,
    cancelled,
    interrupted,

    pub fn live(self: State) bool {
        return self == .admitted or self == .foreground_running or self == .background_running;
    }
};

pub const BackgroundTurnSnapshot = struct {
    id: TurnId,
    request: []u8,
    host_continuation: bool = false,
    state: State,
    final_reply: []u8,
    changed_files: [][]u8,

    pub fn deinit(self: *BackgroundTurnSnapshot, alloc: std.mem.Allocator) void {
        alloc.free(self.request);
        alloc.free(self.final_reply);
        for (self.changed_files) |path| alloc.free(path);
        alloc.free(self.changed_files);
        self.* = undefined;
    }
};

pub fn freeBackgroundTurnSnapshots(alloc: std.mem.Allocator, rows: []BackgroundTurnSnapshot) void {
    for (rows) |*row| row.deinit(alloc);
    alloc.free(rows);
}

/// A borrowed worker event is copied once at its real publication time.
/// Only transcript-bearing variants enter a root's detail stream.
pub const DetailEvent = struct {
    at_ms: i64,
    event: worker_runtime.WorkerEvent,
    /// Retained command chunks borrow this buffer; ordinary copied events own
    /// their exact text slice directly through WorkerEvent.
    command_output_buffer: ?std.ArrayList(u8) = null,

    pub fn deinit(self: *DetailEvent, alloc: std.mem.Allocator) void {
        if (self.command_output_buffer) |*buffer| {
            self.event.command_output.text = &.{};
            buffer.deinit(alloc);
        }
        worker_runtime.freeWorkerEvent(alloc, self.event);
        self.* = undefined;
    }
};

pub const BackgroundTurnDetail = struct {
    turn: BackgroundTurnSnapshot,
    /// Durable, root-owned turns, excluding inherited admission context.
    history: []types.HistoryTurn = &.{},
    /// Live roots retain semantic events, never terminal presentation bytes.
    events: []DetailEvent = &.{},
    /// The event tail no longer contains history that has been committed.
    needs_rebuild: bool = false,
    generation: u64 = 0,
    started_at_ms: ?i64 = null,
    model: ?[]u8 = null,
    /// Owned read-only authority for this conversation's saved tool results.
    capability: ?session_child_store.SessionChildCapability = null,

    pub fn deinit(self: *BackgroundTurnDetail, alloc: std.mem.Allocator) void {
        self.turn.deinit(alloc);
        types.freeHistoryTurnSlice(alloc, self.history);
        for (self.events) |*event| event.deinit(alloc);
        alloc.free(self.events);
        if (self.model) |model| alloc.free(model);
        if (self.capability) |*capability| capability.deinit();
        self.* = undefined;
    }
};

/// One allocation owns every worker synchronization primitive for its entire
/// lifetime. A foreground switch changes a pointer, never moves a live worker.
pub const Owner = struct {
    id: TurnId,
    request: []u8,
    host_continuation: bool = false,
    worker: worker_runtime.WorkerRuntime = .{},
    progress_graph: progress.Service = .{},
    progress_snapshot: progress.Snapshot = .empty,
    event_context: ?*anyopaque = null,
    event_observer: ?*const fn (*anyopaque, *Owner, worker_runtime.WorkerEvent) anyerror!void = null,
    thread_finished: std.atomic.Value(bool) = .init(false),
    output_attached: std.atomic.Value(bool) = .init(true),
    state: State = .admitted,
    was_backgrounded: bool = false,
    context: ?*anyopaque = null,
    agent: ?*@import("runtime/agent.zig").Agent = null,
    /// Prior execution facades retained for managed callbacks of a resumed root.
    retired_contexts: std.ArrayList(*anyopaque) = .empty,
    /// Leaf lock: access thread_handle only through these accessors. Never
    /// acquire another lock, call a callback, or join a thread while holding it.
    thread_mutex: std.Io.Mutex = .init,
    thread_handle: ?std.Thread = null,
    final_reply: []u8 = &.{},
    changed_files: [][]u8 = &.{},
    history_committed: bool = false,
    history_publication_seq: u64 = 0,
    ui_history_publication_seq: u64 = 0,
    request_token_calibration: @FieldType(@import("runtime/agent.zig").Agent, "request_token_calibration") = null,
    /// Staged by the worker at finish under worker_mutex; the UI adopts it
    /// into the canonical agent with the turn's history projection.
    conversation_state: ?@import("runtime/agent.zig").Agent.ConversationState = null,
    detail_events: std.ArrayList(DetailEvent) = .empty,
    detail_command_bytes: usize = 0,
    detail_generation: u64 = 0,
    detail_started_at_ms: ?i64 = null,
    /// A durable terminal superseded the transient rendering ledger.
    detail_needs_rebuild: bool = false,
    detail_model: ?[]u8 = null,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,

    pub fn create(alloc: std.mem.Allocator, id: TurnId, request: []const u8, wake: ?progress.Wake) !*Owner {
        if (id == 0) return error.InvalidRootTurnId;
        const owned_request = try alloc.dupe(u8, request);
        errdefer alloc.free(owned_request);
        const owner = try alloc.create(Owner);
        errdefer alloc.destroy(owner);
        owner.* = .{ .id = id, .request = owned_request, .progress_graph = progress.Service.init(alloc, wake) };
        try owner.progress_graph.start();
        return owner;
    }

    /// Managed commands retain this stable owner, never an execution facade.
    pub fn emitEvent(self: *Owner, alloc: std.mem.Allocator, event: worker_runtime.WorkerEvent) !void {
        if (!self.output_attached.load(.acquire)) return;
        if (self.event_observer) |observer| try observer(self.event_context.?, self, event);
        try self.worker.pushEvent(alloc, event);
    }

    pub fn installThread(self: *Owner, thread: std.Thread) void {
        self.thread_mutex.lockUncancelable(io_mod.getIo());
        defer self.thread_mutex.unlock(io_mod.getIo());
        std.debug.assert(self.thread_handle == null);
        self.thread_handle = thread;
    }

    /// Advisory only; joining always requires exclusive takeThread ownership.
    pub fn hasThread(self: *Owner) bool {
        self.thread_mutex.lockUncancelable(io_mod.getIo());
        defer self.thread_mutex.unlock(io_mod.getIo());
        return self.thread_handle != null;
    }

    pub fn takeThread(self: *Owner) ?std.Thread {
        self.thread_mutex.lockUncancelable(io_mod.getIo());
        defer self.thread_mutex.unlock(io_mod.getIo());
        const thread = self.thread_handle;
        self.thread_handle = null;
        return thread;
    }

    pub fn destroy(self: *Owner, alloc: std.mem.Allocator) void {
        std.debug.assert(!self.hasThread());
        self.worker.deinit(std.heap.c_allocator);
        self.progress_graph.deinit();
        self.progress_snapshot.deinit(alloc);
        alloc.free(self.request);
        alloc.free(self.final_reply);
        for (self.changed_files) |path| alloc.free(path);
        alloc.free(self.changed_files);
        if (self.conversation_state) |*state| state.deinit();
        self.clearDetail(alloc);
        if (self.detail_model) |model| alloc.free(model);
        self.retired_contexts.deinit(alloc);
        alloc.destroy(self);
    }

    pub fn clearDetail(self: *Owner, alloc: std.mem.Allocator) void {
        for (self.detail_events.items) |*event| event.deinit(alloc);
        self.detail_events.deinit(alloc);
        self.detail_events = .empty;
        self.detail_command_bytes = 0;
        self.detail_needs_rebuild = false;
    }

    fn snapshot(self: *const Owner, alloc: std.mem.Allocator) !BackgroundTurnSnapshot {
        const request = try alloc.dupe(u8, self.request);
        errdefer alloc.free(request);
        const reply = try alloc.dupe(u8, self.final_reply);
        errdefer alloc.free(reply);
        const paths = try alloc.alloc([]u8, self.changed_files.len);
        errdefer alloc.free(paths);
        var initialized: usize = 0;
        errdefer for (paths[0..initialized]) |path| alloc.free(path);
        for (self.changed_files, paths) |source, *dest| {
            dest.* = try alloc.dupe(u8, source);
            initialized += 1;
        }
        return .{ .id = self.id, .request = request, .host_continuation = self.host_continuation, .state = self.state, .final_reply = reply, .changed_files = paths };
    }
};

/// Admission, durable handoff, completion and report admission share this
/// transition mutex. Callback work may wait briefly for publication, but the
/// coordinator never waits for model generation or tools while holding it.
pub const Coordinator = struct {
    mutex: std.Io.Mutex = .init,
    foreground: atomic_value.Value(TurnId) = .init(0),
    /// Distinguishes native owned execution from a serial cooperative adapter.
    has_owned_roots: std.atomic.Value(bool) = .init(false),
    owners: std.ArrayList(*Owner) = .empty,
    stopping: bool = false,
    permission_cursor: usize = 0,
    question_cursor: usize = 0,

    pub fn foregroundId(self: *const Coordinator) ?TurnId {
        const id = self.foreground.load(.acquire);
        return if (id == 0) null else id;
    }

    pub fn find(self: *Coordinator, id: TurnId) ?*Owner {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.findLocked(id);
    }

    fn findLocked(self: *Coordinator, id: TurnId) ?*Owner {
        for (self.owners.items) |owner| if (owner.id == id) return owner;
        return null;
    }

    /// Ownership transfers only on success. `detach` must publish its durable
    /// sink switch before returning; failure leaves the old foreground intact.
    pub fn admit(self: *Coordinator, alloc: std.mem.Allocator, owner: *Owner, ctx: *anyopaque, detach: *const fn (*anyopaque, *Owner) anyerror!void) !?TurnId {
        return self.admitPrepared(alloc, owner, ctx, null, detach);
    }

    pub fn admitPrepared(self: *Coordinator, alloc: std.mem.Allocator, owner: *Owner, ctx: *anyopaque, prepare: ?*const fn (*anyopaque, *Owner) anyerror!void, detach: *const fn (*anyopaque, *Owner) anyerror!void) !?TurnId {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stopping) return error.RootTurnsStopping;
        if (self.findLocked(owner.id) != null) return error.DuplicateRootTurnId;
        try self.owners.ensureUnusedCapacity(alloc, 1);
        if (prepare) |prepare_admission| try prepare_admission(ctx, owner);
        var backgrounded: ?TurnId = null;
        if (self.foregroundId()) |id| {
            const previous = self.findLocked(id).?;
            if (previous.state.live()) {
                try detach(ctx, previous);
                previous.state = .background_running;
                previous.was_backgrounded = true;
                backgrounded = previous.id;
            }
        }
        owner.state = .foreground_running;
        self.owners.appendAssumeCapacity(owner);
        self.has_owned_roots.store(true, .release);
        self.foreground.store(owner.id, .release);
        return backgrounded;
    }

    pub fn resumeForeground(self: *Coordinator, owner: *Owner) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stopping) return error.RootTurnsStopping;
        if (owner.was_backgrounded) return error.BackgroundTurnCannotResume;
        if (owner.state.live() or self.foregroundId() != null) return error.RecoveryBusy;
        owner.state = .foreground_running;
        self.foreground.store(owner.id, .release);
    }

    /// Finished presentation is not completion: end hooks and final persistence
    /// still belong to this owner and must finish before it can become idle.
    pub fn stageReply(self: *Coordinator, alloc: std.mem.Allocator, owner: *Owner, reply: []const u8) !void {
        const copy = try alloc.dupe(u8, reply);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        alloc.free(owner.final_reply);
        owner.final_reply = copy;
        owner.history_committed = true;
    }

    /// Terminal bytes are prepared before the transition. Background result
    /// durability is part of this transition, not a later UI notification.
    pub fn complete(self: *Coordinator, owner: *Owner, state: State, ctx: *anyopaque, persist: *const fn (*anyopaque, *Owner, State) anyerror!void) !void {
        std.debug.assert(!state.live());
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!owner.state.live()) return;
        const terminal_state: State = if (owner.worker.interactiveAdmissionSnapshot() == .finalization_failed)
            .failed
        else if (owner.worker.isCancelRequested() and !owner.worker.worker_recovery_pause_requested.load(.acquire))
            .cancelled
        else
            state;
        if (owner.was_backgrounded) try persist(ctx, owner, terminal_state);
        owner.state = terminal_state;
        if (self.foregroundId() == owner.id) self.foreground.store(0, .release);
    }

    pub fn permissionSnapshot(self: *Coordinator, alloc: std.mem.Allocator, pinned: ?RequestKey) !?worker_runtime.StateSnapshot {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (pinned) |key| if (self.findLocked(key.turn_id)) |owner| {
            var snapshot = try owner.worker.snapshotState(alloc);
            if (snapshot.pending_permission_request) |request| {
                if (request.id == key.request_id) {
                    errdefer snapshot.deinit(alloc);
                    try identifyPermission(alloc, owner, &snapshot);
                    return snapshot;
                }
            }
            snapshot.deinit(alloc);
        };
        for (0..self.owners.items.len) |offset| {
            const index = (self.permission_cursor + offset) % self.owners.items.len;
            const owner = self.owners.items[index];
            var snapshot = try owner.worker.snapshotState(alloc);
            if (snapshot.pending_permission_request != null) {
                errdefer snapshot.deinit(alloc);
                try identifyPermission(alloc, owner, &snapshot);
                self.permission_cursor = (index + 1) % self.owners.items.len;
                return snapshot;
            }
            snapshot.deinit(alloc);
        }
        return null;
    }

    /// Routing identity is always the owner. Display attribution (the bounded
    /// original request) is present only once the owner runs in the background,
    /// so foreground decisions keep their ordinary presentation.
    fn identifyPermission(alloc: std.mem.Allocator, owner: *Owner, snapshot: *worker_runtime.StateSnapshot) !void {
        const request = &snapshot.pending_permission_request.?;
        request.root_turn_id = owner.id;
        if (request.root_request) |old| alloc.free(old);
        request.root_request = null;
        request.root_request = try backgroundRequestLocked(alloc, owner);
    }

    fn backgroundRequestLocked(alloc: std.mem.Allocator, owner: *const Owner) !?[]u8 {
        if (!owner.was_backgrounded) return null;
        return try alloc.dupe(u8, text_utils.utf8PrefixByBytes(owner.request, permission_request.max_root_request_bytes));
    }

    /// Caller owns the bounded original request of a background owner; null
    /// for a foreground or unknown turn.
    pub fn backgroundRequest(self: *Coordinator, alloc: std.mem.Allocator, id: TurnId) !?[]u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const owner = self.findLocked(id) orelse return null;
        return backgroundRequestLocked(alloc, owner);
    }

    /// True once the owner of `id` has been moved to the background.
    pub fn isBackgrounded(self: *Coordinator, id: TurnId) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const owner = self.findLocked(id) orelse return false;
        return owner.was_backgrounded;
    }

    pub fn questionSnapshot(self: *Coordinator, alloc: std.mem.Allocator, pinned: ?RequestKey) !?worker_runtime.PendingQuestionBatchSnapshot {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (pinned) |key| if (self.findLocked(key.turn_id)) |owner| {
            if (try owner.worker.snapshotPendingQuestionBatch(alloc)) |snapshot| {
                var identified = snapshot;
                identified.background_owner = owner.was_backgrounded;
                if (snapshot.request_id == key.request_id) return identified;
                snapshot.deinit(alloc);
            }
        };
        for (0..self.owners.items.len) |offset| {
            const index = (self.question_cursor + offset) % self.owners.items.len;
            const owner = self.owners.items[index];
            if (try owner.worker.snapshotPendingQuestionBatch(alloc)) |snapshot| {
                self.question_cursor = (index + 1) % self.owners.items.len;
                var identified = snapshot;
                identified.background_owner = owner.was_backgrounded;
                return identified;
            }
        }
        return null;
    }

    pub fn cancelBackground(self: *Coordinator, id: TurnId) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const owner = self.findLocked(id) orelse return false;
        if (owner.state != .background_running) return false;
        owner.worker.requestShutdown();
        return true;
    }

    pub fn cancelForeground(self: *Coordinator) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const id = self.foregroundId() orelse return false;
        const owner = self.findLocked(id).?;
        if (!owner.state.live()) return false;
        owner.worker.requestInteractiveCancel();
        return true;
    }

    pub fn backgroundCount(self: *Coordinator) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var count: usize = 0;
        for (self.owners.items) |owner| if (owner.state == .background_running) {
            count += 1;
        };
        return count;
    }

    pub fn snapshotBackgrounds(self: *Coordinator, alloc: std.mem.Allocator) ![]BackgroundTurnSnapshot {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var rows: std.ArrayList(BackgroundTurnSnapshot) = .empty;
        errdefer {
            for (rows.items) |*row| row.deinit(alloc);
            rows.deinit(alloc);
        }
        for (self.owners.items) |owner| {
            if (!owner.was_backgrounded) continue;
            try rows.ensureUnusedCapacity(alloc, 1);
            rows.appendAssumeCapacity(try owner.snapshot(alloc));
        }
        return rows.toOwnedSlice(alloc);
    }

    pub fn snapshotDetail(self: *Coordinator, alloc: std.mem.Allocator, id: TurnId) !?BackgroundTurnDetail {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const owner = self.findLocked(id) orelse return null;
        if (!owner.was_backgrounded) return null;
        var row = try owner.snapshot(alloc);
        errdefer row.deinit(alloc);
        const events = try alloc.alloc(DetailEvent, owner.detail_events.items.len);
        errdefer alloc.free(events);
        var initialized: usize = 0;
        errdefer for (events[0..initialized]) |*event| event.deinit(alloc);
        for (events, owner.detail_events.items) |*dest, source| {
            dest.* = .{ .at_ms = source.at_ms, .event = try worker_runtime.dupeWorkerEvent(alloc, source.event) };
            initialized += 1;
        }
        return .{ .turn = row, .events = events, .needs_rebuild = owner.detail_needs_rebuild, .generation = owner.detail_generation, .started_at_ms = owner.detail_started_at_ms, .model = if (owner.detail_model) |model| try alloc.dupe(u8, model) else null };
    }

    pub fn requestShutdown(self: *Coordinator) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.stopping = true;
        for (self.owners.items) |owner| owner.worker.requestShutdown();
    }

    /// Call after requestShutdown, outside the transition mutex: finalizers
    /// need that mutex to durably settle their result before their thread exits.
    pub fn join(self: *Coordinator) void {
        if (comptime @import("builtin").single_threaded) return;
        for (self.owners.items) |owner| if (owner.takeThread()) |thread| thread.join();
    }

    pub fn deinit(self: *Coordinator, alloc: std.mem.Allocator) void {
        self.requestShutdown();
        self.join();
        for (self.owners.items) |owner| owner.destroy(alloc);
        self.owners.deinit(alloc);
        self.* = .{};
    }
};

const TestPublication = struct {
    detach_count: usize = 0,
    completed_count: usize = 0,
    fail_detach: bool = false,
    fn detach(raw: *anyopaque, _: *Owner) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.fail_detach) return error.DetachFailed;
        self.detach_count += 1;
    }
    fn persist(raw: *anyopaque, _: *Owner, _: State) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.completed_count += 1;
    }
};

test "root admission backgrounds independent owners and cancellation stays targeted" {
    const alloc = std.testing.allocator;
    var coordinator: Coordinator = .{};
    defer coordinator.deinit(alloc);
    var publication: TestPublication = .{};
    const a = try Owner.create(alloc, 1, "A", null);
    const b = try Owner.create(alloc, 2, "B", null);
    const c = try Owner.create(alloc, 3, "C", null);
    try std.testing.expectEqual(@as(?u64, null), try coordinator.admit(alloc, a, &publication, TestPublication.detach));
    try std.testing.expectEqual(@as(?u64, 1), try coordinator.admit(alloc, b, &publication, TestPublication.detach));
    try std.testing.expectEqual(@as(?u64, 2), try coordinator.admit(alloc, c, &publication, TestPublication.detach));
    try std.testing.expect(coordinator.cancelBackground(1));
    try std.testing.expect(a.worker.isCancelRequested());
    try std.testing.expect(!b.worker.isCancelRequested());
    try std.testing.expect(!c.worker.isCancelRequested());
    try std.testing.expect(!coordinator.cancelBackground(3));
    try std.testing.expect(coordinator.cancelForeground());
    try std.testing.expect(c.worker.isCancelRequested());
    try std.testing.expect(!b.worker.isCancelRequested());
}

test "root completion and handoff linearize with durable publication" {
    const alloc = std.testing.allocator;
    var coordinator: Coordinator = .{};
    defer coordinator.deinit(alloc);
    var publication: TestPublication = .{};
    const a = try Owner.create(alloc, 1, "A", null);
    _ = try coordinator.admit(alloc, a, &publication, TestPublication.detach);
    try coordinator.complete(a, .completed, &publication, TestPublication.persist);
    const b = try Owner.create(alloc, 2, "B", null);
    _ = try coordinator.admit(alloc, b, &publication, TestPublication.detach);
    try std.testing.expectEqual(@as(usize, 0), publication.detach_count);
    const c = try Owner.create(alloc, 3, "C", null);
    publication.fail_detach = true;
    try std.testing.expectError(error.DetachFailed, coordinator.admit(alloc, c, &publication, TestPublication.detach));
    try std.testing.expectEqual(@as(?u64, 2), coordinator.foregroundId());
    try std.testing.expectEqual(State.foreground_running, b.state);
    publication.fail_detach = false;
    _ = try coordinator.admit(alloc, c, &publication, TestPublication.detach);
    try coordinator.complete(b, .failed, &publication, TestPublication.persist);
    try coordinator.complete(b, .failed, &publication, TestPublication.persist);
    try std.testing.expectEqual(@as(usize, 1), publication.completed_count);
    try std.testing.expectEqual(@as(?u64, 3), coordinator.foregroundId());
}

test "root turn interaction queue pins displayed identity and rotates owners" {
    const alloc = std.testing.allocator;
    var coordinator: Coordinator = .{};
    defer coordinator.deinit(alloc);
    var publication: TestPublication = .{};
    const a = try Owner.create(alloc, 1, "request A", null);
    const b = try Owner.create(alloc, 2, "request B", null);
    _ = try coordinator.admit(alloc, a, &publication, TestPublication.detach);
    _ = try coordinator.admit(alloc, b, &publication, TestPublication.detach);
    for ([_]*Owner{ a, b }) |owner| {
        owner.worker.worker_processing = true;
        owner.worker.active_turn_id = owner.id;
        owner.worker.pending_permission_waiting = true;
        owner.worker.pending_permission_request_shared = try permission_request.OwnedPermissionRequest.dupe(std.heap.c_allocator, .{ .id = 1, .root_turn_id = owner.id, .label = "same request id" });
    }
    const first = (try coordinator.permissionSnapshot(alloc, null)).?;
    defer first.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 1), first.pending_permission_request.?.root_turn_id);
    try std.testing.expectEqualStrings("request A", first.pending_permission_request.?.root_request.?);
    const pinned = (try coordinator.permissionSnapshot(alloc, .{ .turn_id = 1, .request_id = 1 })).?;
    defer pinned.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 1), pinned.pending_permission_request.?.root_turn_id);
    try std.testing.expectEqual(worker_runtime.PermissionSubmissionResult.accepted, a.worker.cancelApprovalRequest(1));
    const next = (try coordinator.permissionSnapshot(alloc, .{ .turn_id = 1, .request_id = 1 })).?;
    defer next.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 2), next.pending_permission_request.?.root_turn_id);
    // The foreground owner keeps ordinary, unattributed presentation.
    try std.testing.expect(next.pending_permission_request.?.root_request == null);
    try std.testing.expect(!b.worker.isCancelRequested());
    a.worker.worker_processing = false;
    b.worker.worker_processing = false;
}

test "root turn reply presentation does not complete an owner or admit an idle report" {
    const alloc = std.testing.allocator;
    var coordinator: Coordinator = .{};
    defer coordinator.deinit(alloc);
    var publication: TestPublication = .{};
    const a = try Owner.create(alloc, 1, "A", null);
    _ = try coordinator.admit(alloc, a, &publication, TestPublication.detach);
    try coordinator.stageReply(alloc, a, "reply is visible but end hooks still run");
    try std.testing.expectEqual(@as(?u64, 1), coordinator.foregroundId());
    try std.testing.expectEqual(State.foreground_running, a.state);
    const b = try Owner.create(alloc, 2, "B", null);
    try std.testing.expectEqual(@as(?u64, 1), try coordinator.admit(alloc, b, &publication, TestPublication.detach));
    try std.testing.expectEqual(State.background_running, a.state);
    try coordinator.complete(a, .completed, &publication, TestPublication.persist);
    try std.testing.expectEqual(@as(usize, 1), publication.completed_count);
    try std.testing.expectEqual(@as(?u64, 2), coordinator.foregroundId());
}
