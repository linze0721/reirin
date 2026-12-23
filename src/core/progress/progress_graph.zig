//! Live progress graph for the current turn.
//!
//! A background thread owns the mutable task graph. Producers on any thread
//! `submit` borrowed events; `submit` converts them into fixed-size queue items
//! (no retained borrowed bytes) and drops them when the bounded queue is full.
//! Plans are latest-wins: a newer pending plan replaces an unapplied older one,
//! and each pending plan is one owned copy of every step and dependency.
//! The service thread applies queued items, rebuilds a pre-order snapshot,
//! swaps it into the published slot under the mutex, and calls `wake` so the
//! UI thread can adopt it with `latest`.
//!
//! Once a plan arrives the root label becomes the plan goal and intent nodes
//! sit at depth 1 in plan order. Delegations stay under the intent that started
//! them; neither root nor child tool activity enters this decisions-only tree.
//! Each delegation node is one call; `Node.agent` ties repeated `message`
//! calls to the one persistent child they address, so projections can count
//! children rather than calls.
//! Plan steps form a dependency graph: each intent node carries its
//! dependencies, topological layer, and derived readiness. The graph holds
//! any number of plan steps; delegations have their own bound, so neither
//! kind evicts the other.

const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_args = @import("../tooling/tool_args.zig");
const types = @import("../shared/types.zig");
const plan_dag = @import("plan_dag.zig");

const Allocator = std.mem.Allocator;

pub const NodeState = enum { queued, active, done, failed };
pub const NodeKind = enum { turn, intent, subagent };
pub const PlanStatus = enum { disabled, planning, ready, failed };
const SubagentPhase = @FieldType(types.SubagentProgress, "phase");

/// Snapshot row bound, including the turn root. Rows past it are counted in
/// `Snapshot.hidden`; counts stay exact. Far above what one planner reply
/// (bounded at 8 KiB) plus the delegation bound can produce.
pub const max_nodes = 512;
/// Delegations admitted per turn; plan steps never count against it.
const max_delegations = 51;
/// Distinct subagent colors; slots cycle 1..color_slots, 0 is neutral.
const color_slots = 6;
pub const Readiness = plan_dag.Readiness;

const label_capacity = 64;
const detail_capacity = 96;
const id_capacity = 80;
const queue_capacity = 256;
const max_args_bytes = 64 * 1024;

pub const Node = struct {
    kind: NodeKind,
    state: NodeState,
    /// Index into `Snapshot.items()`; null only for the turn root.
    parent: ?u16 = null,
    /// 0 root, 1 intent or unplanned delegation, 2 planned delegation.
    depth: u8,
    /// Stable per subagent (0 = neutral).
    color_slot: u8 = 0,
    label_buf: [label_capacity]u8 = @splat(0),
    label_len: u8 = 0,
    /// Terminal-safe delegation task; phase changes never replace it.
    detail_buf: [detail_capacity]u8 = @splat(0),
    detail_len: u8 = 0,
    /// Stable identity: plan step key for intents, call id for delegations,
    /// empty for the root.
    key_buf: [id_capacity]u8 = @splat(0),
    key_len: u8 = 0,
    /// Delegations only: the persistent child a `message` call addresses, so
    /// repeated calls to one child share it. Empty for a one-off `run`, which
    /// is its own child. Identity only; never displayed.
    agent_buf: [id_capacity]u8 = @splat(0),
    agent_len: u8 = 0,
    /// Delegations only: 1-based arrival order of the call within the turn.
    /// Plans reorder snapshot rows, so this, not row position, says which of a
    /// child's calls is newest.
    ordinal: u16 = 0,
    started_ms: i64,
    ended_ms: ?i64 = null,
    /// Intents only: topological layer (0 without dependencies).
    layer: u16 = 0,
    /// Intents only: derived from the step and its dependencies' states.
    readiness: ?Readiness = null,
    /// Intents only: range of `Snapshot.deps`.
    deps_start: u32 = 0,
    deps_len: u16 = 0,
    points: ?u8 = null,

    pub fn label(self: *const Node) []const u8 {
        return self.label_buf[0..self.label_len];
    }

    pub fn detail(self: *const Node) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }

    pub fn key(self: *const Node) []const u8 {
        return self.key_buf[0..self.key_len];
    }

    pub fn agent(self: *const Node) []const u8 {
        return self.agent_buf[0..self.agent_len];
    }
};

/// Heap-backed; owned by whoever holds it. `.empty` needs no deinit.
pub const Snapshot = struct {
    /// 0 = empty, no live work has been published yet.
    generation: u64 = 0,
    /// Turn the nodes belong to; 0 when unknown or empty.
    turn_id: u64 = 0,
    turn_started_ms: i64 = 0,
    plan_status: PlanStatus = .disabled,
    /// Intent counts only; zero before a valid plan exists.
    done: u16 = 0,
    failed: u16 = 0,
    known: u16 = 0,
    /// Pre-order (tree order); `nodes.items[0]` is the turn root when non-empty.
    nodes: std.ArrayList(Node) = .empty,
    /// Intent dependency targets as indices into `items()`.
    deps: std.ArrayList(u16) = .empty,
    /// Rows not shown: delegations never admitted because the delegation
    /// bound was reached, plus rows past `max_nodes`.
    hidden: u16 = 0,

    pub const empty: Snapshot = .{};

    pub fn items(self: *const Snapshot) []const Node {
        return self.nodes.items;
    }

    /// Intents that must finish before the intent at `index` starts.
    pub fn dependencies(self: *const Snapshot, index: usize) []const u16 {
        const node = &self.nodes.items[index];
        return self.deps.items[node.deps_start..][0..node.deps_len];
    }

    pub fn append(self: *Snapshot, alloc: Allocator, node: Node) !void {
        try self.nodes.append(alloc, node);
    }

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        self.nodes.deinit(alloc);
        self.deps.deinit(alloc);
        self.* = .{};
    }

    /// Replaces `self` with a copy of `source`, reusing capacity.
    pub fn copyFrom(self: *Snapshot, alloc: Allocator, source: *const Snapshot) !void {
        try self.nodes.ensureTotalCapacity(alloc, source.nodes.items.len);
        try self.deps.ensureTotalCapacity(alloc, source.deps.items.len);
        var nodes = self.nodes;
        var deps = self.deps;
        nodes.clearRetainingCapacity();
        deps.clearRetainingCapacity();
        nodes.appendSliceAssumeCapacity(source.nodes.items);
        deps.appendSliceAssumeCapacity(source.deps.items);
        self.* = source.*;
        self.nodes = nodes;
        self.deps = deps;
    }

    /// Clears every field, keeping list capacity.
    fn clear(self: *Snapshot) void {
        var nodes = self.nodes;
        var deps = self.deps;
        nodes.clearRetainingCapacity();
        deps.clearRetainingCapacity();
        self.* = .{ .nodes = nodes, .deps = deps };
    }
};

pub const Wake = struct {
    ctx: *anyopaque,
    /// Called on the service thread after each publish; must be cheap and thread-safe.
    wake_fn: *const fn (*anyopaque) void,
};

/// All slices are borrowed only for the duration of `submit`.
pub const Event = union(enum) {
    turn_started: struct { turn_id: u64, at_ms: i64 },
    turn_finished: struct { turn_id: u64, at_ms: i64 },
    planner_state: struct { turn_id: u64, state: PlanStatus, at_ms: i64 },
    /// Only root delegation lifecycles belong here, never child tool events.
    delegation: struct { event: types.ToolLifecycleEvent, at_ms: i64 },
    subagent_phase: struct {
        parent_call_id: []const u8,
        name: []const u8 = "",
        phase: SubagentPhase,
        at_ms: i64,
    },
    /// Planner-described intent for the live turn; stale revisions are ignored.
    plan: struct {
        turn_id: u64,
        revision: u64,
        goal: []const u8,
        steps: []const PlanStep,
        at_ms: i64,
    },
};

/// `key` is stable across revisions of the same turn's plan. `after` names
/// the keys of steps that must finish first; unknown keys, self edges, and
/// cycle-closing edges are dropped.
pub const PlanStep = struct {
    key: []const u8,
    intent: []const u8,
    state: NodeState,
    after: []const []const u8 = &.{},
    points: ?u8 = null,
};

/// Owns a background thread that applies events and publishes snapshots.
/// `.{}` is a valid unconfigured service: submit/latest are no-ops and deinit is safe.
pub const Service = struct {
    alloc: ?Allocator = null,
    wake: ?Wake = null,
    shared: ?*Shared = null,
    last_seen: u64 = 0,

    /// Does not allocate or spawn; the value may be moved until `start`.
    pub fn init(alloc: Allocator, wake: ?Wake) Service {
        return .{ .alloc = alloc, .wake = wake };
    }

    /// Spawns the service thread. Call once the Service is at its final address.
    pub fn start(self: *Service) !void {
        if (self.shared != null) return;
        const shared = try self.createShared();
        errdefer self.destroyShared();
        shared.thread = try io_mod.spawnThread(.{}, Shared.run, .{shared});
    }

    /// Stops and joins the thread (if started) and frees all state.
    pub fn deinit(self: *Service) void {
        const shared = self.shared orelse return;
        if (shared.thread) |thread| {
            shared.mutex.lockUncancelable(io_mod.getIo());
            shared.stop = true;
            shared.mutex.unlock(io_mod.getIo());
            shared.changed.signal(io_mod.getIo());
            thread.join();
            shared.thread = null;
        }
        self.destroyShared();
    }

    /// After every producer and snapshot reader has detached, drain admitted
    /// events, join the worker, and retain its final publication without a copy.
    /// `out` must use this service's allocator, as with `latest`; its previous
    /// storage is released. Repeated calls leave the retained snapshot intact.
    pub fn finish(self: *Service, out: *Snapshot) void {
        const shared = self.shared orelse return;
        shared.mutex.lockUncancelable(io_mod.getIo());
        shared.finishing = true;
        shared.mutex.unlock(io_mod.getIo());
        shared.changed.signal(io_mod.getIo());
        if (shared.thread) |thread| {
            thread.join();
            shared.thread = null;
        }
        std.mem.swap(Snapshot, out, &shared.published);
        self.destroyShared();
    }

    /// Non-blocking from any thread; copies what it needs. Drops the event
    /// when the bounded queue is full or the service is not started.
    pub fn submit(self: *Service, event: Event) void {
        const shared = self.shared orelse return;
        if (event == .plan) return shared.offerPlan(event.plan);
        var item: Item = undefined;
        if (!prepareItem(shared.alloc, event, &item)) return;
        shared.mutex.lockUncancelable(io_mod.getIo());
        if (shared.queue_len == queue_capacity) {
            shared.mutex.unlock(io_mod.getIo());
            return;
        }
        shared.queue[(shared.queue_head + shared.queue_len) % queue_capacity] = item;
        shared.queue_len += 1;
        shared.mutex.unlock(io_mod.getIo());
        shared.changed.signal(io_mod.getIo());
    }

    /// Copies the newest snapshot into `out`, reusing its capacity, only when
    /// its generation changed since the previous call; returns true then.
    /// `out` is allocated with the service allocator; the caller deinits it
    /// with that allocator.
    pub fn latest(self: *Service, out: *Snapshot) bool {
        const shared = self.shared orelse return false;
        shared.mutex.lockUncancelable(io_mod.getIo());
        defer shared.mutex.unlock(io_mod.getIo());
        if (shared.published.generation == self.last_seen) return false;
        // Out of memory keeps the previous snapshot; the next call retries.
        out.copyFrom(shared.alloc, &shared.published) catch return false;
        self.last_seen = shared.published.generation;
        return true;
    }

    /// Read-only host clock evidence for human forecasts, without adopting or
    /// allocating a UI snapshot. Parallel delegates contribute one elapsed max.
    pub fn liveSubagentElapsed(self: *Service, turn_id: u64, now_ms: i64) i64 {
        const shared = self.shared orelse return 0;
        shared.mutex.lockUncancelable(io_mod.getIo());
        defer shared.mutex.unlock(io_mod.getIo());
        if (shared.published.turn_id != turn_id) return 0;
        var elapsed: i64 = 0;
        for (shared.published.items()) |node| {
            if (node.kind == .subagent and node.state == .active) elapsed = @max(elapsed, now_ms - node.started_ms);
        }
        return elapsed;
    }

    fn createShared(self: *Service) !*Shared {
        const alloc = self.alloc orelse return error.ServiceUnconfigured;
        const shared = try alloc.create(Shared);
        // Naming the undefined queue keeps LLVM from materializing a
        // zero-filled rodata template of the whole struct.
        shared.* = .{
            .alloc = alloc,
            .wake = self.wake,
            .queue = undefined,
            .graph = .{ .alloc = alloc },
        };
        self.shared = shared;
        return shared;
    }

    fn destroyShared(self: *Service) void {
        const shared = self.shared.?;
        if (shared.pending_plan) |*plan| plan.deinit();
        shared.published.deinit(shared.alloc);
        shared.graph.deinit();
        shared.alloc.destroy(shared);
        self.shared = null;
    }
};

const Shared = struct {
    alloc: Allocator,
    wake: ?Wake,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    stop: bool = false,
    /// Unlike cancellation, retirement consumes the entire admitted queue.
    finishing: bool = false,
    thread: ?std.Thread = null,
    queue: [queue_capacity]Item = undefined,
    queue_head: usize = 0,
    queue_len: usize = 0,
    /// Latest-wins plan slot; plans are too large for the item queue.
    pending_plan: ?PlanItem = null,
    published: Snapshot = .{},
    /// Owned by the service thread only.
    graph: Graph,

    fn offerPlan(self: *Shared, value: @FieldType(Event, "plan")) void {
        var plan = preparePlan(self.alloc, value) catch return;
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.pending_plan) |*pending| {
            if (pending.turn_id == plan.turn_id and pending.revision >= plan.revision) {
                self.mutex.unlock(io_mod.getIo());
                plan.deinit();
                return;
            }
            pending.deinit();
        }
        self.pending_plan = plan;
        self.mutex.unlock(io_mod.getIo());
        self.changed.signal(io_mod.getIo());
    }

    fn run(self: *Shared) void {
        var batch: [32]Item = undefined;
        // The previously published snapshot, reused as the next build target.
        var scratch: Snapshot = .{};
        defer scratch.deinit(self.alloc);
        while (true) {
            self.mutex.lockUncancelable(io_mod.getIo());
            while (self.queue_len == 0 and self.pending_plan == null and !self.stop and !self.finishing) {
                self.changed.waitUncancelable(io_mod.getIo(), &self.mutex);
            }
            if (self.stop or (self.finishing and self.queue_len == 0 and self.pending_plan == null)) {
                self.mutex.unlock(io_mod.getIo());
                return;
            }
            const count = @min(self.queue_len, batch.len);
            for (batch[0..count]) |*slot| {
                slot.* = self.queue[self.queue_head];
                self.queue_head = (self.queue_head + 1) % queue_capacity;
            }
            self.queue_len -= count;
            // Queued events predate the plan only when the queue is drained.
            var plan: ?PlanItem = null;
            if (self.queue_len == 0) {
                plan = self.pending_plan;
                self.pending_plan = null;
            }
            self.mutex.unlock(io_mod.getIo());
            defer if (plan) |*value| value.deinit();

            // Out of memory drops the event, like a full queue.
            var dirty = false;
            for (batch[0..count]) |*item| dirty = (self.graph.apply(item) catch false) or dirty;
            if (plan) |*value| dirty = (self.graph.applyPlan(value) catch false) or dirty;
            if (!dirty) continue;
            self.graph.build(&scratch) catch continue;

            self.mutex.lockUncancelable(io_mod.getIo());
            scratch.generation = self.published.generation + 1;
            std.mem.swap(Snapshot, &self.published, &scratch);
            self.mutex.unlock(io_mod.getIo());
            if (self.wake) |wake| wake.wake_fn(wake.ctx);
        }
    }
};

// Queue items: fixed-size copies of the borrowed events.

const Id = struct {
    buf: [id_capacity]u8 = undefined,
    len: u8 = 0,

    fn set(self: *Id, raw: []const u8) void {
        const n = @min(raw.len, id_capacity);
        @memcpy(self.buf[0..n], raw[0..n]);
        self.len = @intCast(n);
    }

    fn slice(self: *const Id) []const u8 {
        return self.buf[0..self.len];
    }

    fn eql(self: *const Id, other: *const Id) bool {
        return std.mem.eql(u8, self.slice(), other.slice());
    }
};

const Text = struct {
    label_buf: [label_capacity]u8 = undefined,
    label_len: u8 = 0,
    detail_buf: [detail_capacity]u8 = undefined,
    detail_len: u8 = 0,
    /// Raw persistent child name; empty for one-off runs.
    agent: Id = .{},
};

const DelegationStep = enum { provisional, started, discarded, terminal, feedback };

const DelegationItem = struct {
    turn_id: u64,
    call: Id,
    reconciles: ?Id,
    step: DelegationStep,
    run_subagent: bool,
    outcome: NodeState,
    text: Text,
};

const Item = struct {
    at_ms: i64,
    payload: union(enum) {
        turn_started: u64,
        turn_finished: u64,
        planner_state: struct { turn_id: u64, state: PlanStatus },
        delegation: DelegationItem,
        phase: struct {
            parent: Id,
            name_buf: [label_capacity]u8,
            name_len: u8,
            phase: SubagentPhase,
        },
    },
};

const PlanStepItem = struct {
    key: Id,
    label_buf: [label_capacity]u8,
    label_len: u8,
    state: NodeState,
    /// Indices into `PlanItem.steps`; repaired to an acyclic graph.
    deps: []u32,
    points: ?u8 = null,
};

/// An owned copy of one plan with every step; latest-wins, never queued.
const PlanItem = struct {
    arena: std.heap.ArenaAllocator,
    turn_id: u64,
    revision: u64,
    at_ms: i64,
    goal_buf: [label_capacity]u8,
    goal_len: u8,
    steps: []PlanStepItem,

    fn deinit(self: *PlanItem) void {
        self.arena.deinit();
    }
};

/// Copies a borrowed plan; steps with empty keys or intents are skipped.
/// Dependencies resolve by key among the kept steps; unknown keys, self
/// edges, duplicates, and cycle-closing edges are dropped.
fn preparePlan(alloc: Allocator, value: @FieldType(Event, "plan")) !PlanItem {
    var plan: PlanItem = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .turn_id = value.turn_id,
        .revision = value.revision,
        .at_ms = value.at_ms,
        .goal_buf = undefined,
        .goal_len = 0,
        .steps = &.{},
    };
    errdefer plan.deinit();
    const arena = plan.arena.allocator();
    plan.goal_len = copySafe(alloc, &plan.goal_buf, value.goal);
    const steps = try arena.alloc(PlanStepItem, value.steps.len);
    const kept = try arena.alloc(?u32, value.steps.len);
    var len: u32 = 0;
    for (value.steps, kept) |step, *slot_index| {
        slot_index.* = null;
        if (step.key.len == 0) continue;
        const slot = &steps[len];
        slot.label_len = copySafe(alloc, &slot.label_buf, step.intent);
        if (slot.label_len == 0) continue;
        slot.key = .{};
        slot.key.set(step.key);
        slot.state = step.state;
        slot.deps = &.{};
        slot.points = step.points;
        slot_index.* = len;
        len += 1;
    }
    const lists = try arena.alloc([]u32, len);
    for (value.steps, kept) |step, slot_index| {
        const index = slot_index orelse continue;
        const deps = try arena.alloc(u32, step.after.len);
        var count: usize = 0;
        for (step.after) |raw| {
            var key: Id = .{};
            key.set(raw);
            for (steps[0..len], 0..) |*candidate, target| {
                if (!candidate.key.eql(&key)) continue;
                deps[count] = @intCast(target);
                count += 1;
                break;
            }
        }
        lists[index] = deps[0..count];
    }
    try plan_dag.repair(arena, lists);
    for (steps[0..len], lists) |*step, deps| step.deps = deps;
    plan.steps = steps[0..len];
    return plan;
}

fn prepareItem(alloc: Allocator, event: Event, item: *Item) bool {
    switch (event) {
        // Plans bypass the item queue; see `Shared.offerPlan`.
        .plan => unreachable,
        .turn_started => |value| item.* = .{ .at_ms = value.at_ms, .payload = .{ .turn_started = value.turn_id } },
        .turn_finished => |value| item.* = .{ .at_ms = value.at_ms, .payload = .{ .turn_finished = value.turn_id } },
        .planner_state => |value| item.* = .{ .at_ms = value.at_ms, .payload = .{ .planner_state = .{ .turn_id = value.turn_id, .state = value.state } } },
        .subagent_phase => |value| {
            var parent: Id = .{};
            parent.set(value.parent_call_id);
            var name_buf: [label_capacity]u8 = undefined;
            const name_len = copySafe(alloc, &name_buf, value.name);
            item.* = .{ .at_ms = value.at_ms, .payload = .{ .phase = .{
                .parent = parent,
                .name_buf = name_buf,
                .name_len = name_len,
                .phase = value.phase,
            } } };
        },
        .delegation => |value| {
            var call: Id = .{};
            var reconciles: ?Id = null;
            var text: Text = .{};
            var run_subagent = false;
            var outcome: NodeState = .active;
            const step: DelegationStep = switch (value.event) {
                .provisional => |provisional| blk: {
                    if (provisional.activity_kind != .subagent) return false;
                    call.set(provisional.id.call_id);
                    break :blk .provisional;
                },
                .authoritative_started => |started| blk: {
                    if (started.activity_kind != .subagent and started.reconciles_provisional_call_id == null) return false;
                    call.set(started.id.call_id);
                    if (started.reconciles_provisional_call_id) |provisional| {
                        var id: Id = .{};
                        id.set(provisional);
                        reconciles = id;
                    }
                    if (started.activity_kind != .subagent) break :blk .discarded;
                    run_subagent = describeSubagent(alloc, started.tool_name, started.arguments_json orelse "", &text) orelse break :blk .discarded;
                    break :blk .started;
                },
                .terminal => |terminal| blk: {
                    call.set(terminal.id.call_id);
                    switch (terminal.subagent_result) {
                        .settled => {},
                        // A spawn that returned while its child keeps working stays
                        // live until that child's own finish phase settles it.
                        .pending => return false,
                        // A receipt is not child work; its row would only shadow
                        // the outcome of the work it was delivered to.
                        .feedback => break :blk .feedback,
                    }
                    outcome = switch (terminal.outcome.kind) {
                        .deferred => return false,
                        .completed => .done,
                        .failed, .denied, .cancelled => .failed,
                    };
                    break :blk .terminal;
                },
                .progress, .turn_finished => return false,
            };
            const turn_id = switch (value.event) {
                inline .provisional, .authoritative_started, .terminal => |inner| inner.id.turn_id,
                else => unreachable,
            };
            item.* = .{ .at_ms = value.at_ms, .payload = .{ .delegation = .{
                .turn_id = turn_id,
                .call = call,
                .reconciles = reconciles,
                .step = step,
                .run_subagent = run_subagent,
                .outcome = outcome,
                .text = text,
            } } };
        },
    }
    return true;
}

/// Masks secrets, flattens whitespace, escapes terminal controls, and bounds
/// the copy at a UTF-8 boundary. Returns the written length.
fn copySafe(alloc: Allocator, dst: []u8, raw: []const u8) u8 {
    if (raw.len == 0) return 0;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    // Bound work on huge inputs; the result is clipped far below this anyway.
    const bounded = raw[0..text_utils.utf8BackwardBoundary(raw, @min(raw.len, 4096))];
    const masked = text_utils.maskSecrets(arena, bounded) catch return 0;
    const encoded = text_utils.encodeTerminalSafeInline(arena, masked, dst.len) catch return 0;
    @memcpy(dst[0..encoded.bytes.len], encoded.bytes);
    return @intCast(encoded.bytes.len);
}

/// Null for non-delegating actions; true for anonymous `run` delegations.
fn describeSubagent(alloc: Allocator, tool_name: []const u8, arguments_json: []const u8, text: *Text) ?bool {
    if (!std.mem.eql(u8, tool_name, "subagent") or arguments_json.len > max_args_bytes) return null;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const args_alloc = arena_state.allocator();
    const outer = tool_args.parseToolArgsObject(args_alloc, arguments_json) catch return null;
    const args = if (outer.get("request")) |request| switch (request) {
        .object => |object| object,
        else => return null,
    } else outer;
    const action = tool_args.optionalStringArg(args, "action") orelse return null;
    const named = std.mem.eql(u8, action, "message");
    if (!named and !std.mem.eql(u8, action, "run")) return null;
    const task = tool_args.optionalStringArg(args, if (named) "message" else "task") orelse return null;
    if (named) {
        const name = tool_args.optionalStringArg(args, "agent") orelse return null;
        text.label_len = copySafe(alloc, &text.label_buf, name);
        text.agent.set(name);
    }
    text.detail_len = copySafe(alloc, &text.detail_buf, task);
    return !named;
}

// Graph: owned by the service thread.

const Entry = struct {
    node: Node,
    /// Call id for delegations, plan step key for intents.
    id: Id = .{},
    /// Position in the latest plan; meaningful for intents only.
    plan_order: u32 = 0,
    /// Set once for anonymous delegations, including reconciled starts.
    run_ordinal: u16 = 0,
};

const Graph = struct {
    alloc: Allocator,
    active: bool = false,
    turn_id: u64 = 0,
    finished_turn_id: u64 = 0,
    turn_started_ms: i64 = 0,
    /// Root first; intents and delegations after it in arrival order.
    entries: std.ArrayList(Entry) = .empty,
    hidden: u16 = 0,
    subagents: u16 = 0,
    /// Delegation calls ever admitted this turn; feeds `Node.ordinal`.
    calls: u16 = 0,
    next_color_slot: u8 = 1,
    runs: u16 = 0,
    /// Revision of the applied plan; 0 while no plan exists.
    plan_revision: u64 = 0,
    plan_status: PlanStatus = .disabled,
    /// Dependencies of the applied plan by plan order, as plan orders.
    plan_deps: std.ArrayList([]const u32) = .empty,
    plan_arena: ?std.heap.ArenaAllocator = null,

    fn deinit(self: *Graph) void {
        self.entries.deinit(self.alloc);
        self.plan_deps.deinit(self.alloc);
        if (self.plan_arena) |*arena| arena.deinit();
    }

    fn len(self: *const Graph) usize {
        return self.entries.items.len;
    }

    fn at(self: *Graph, index: usize) *Entry {
        return &self.entries.items[index];
    }

    fn clearPlan(self: *Graph) void {
        self.plan_deps.clearRetainingCapacity();
        if (self.plan_arena) |*arena| _ = arena.reset(.retain_capacity);
    }

    fn reset(self: *Graph, turn_id: u64, at_ms: i64) !void {
        self.entries.clearRetainingCapacity();
        self.clearPlan();
        self.active = true;
        self.turn_id = turn_id;
        self.turn_started_ms = at_ms;
        self.hidden = 0;
        self.subagents = 0;
        self.calls = 0;
        self.next_color_slot = 1;
        self.runs = 0;
        self.plan_revision = 0;
        self.plan_status = .disabled;
        var root: Node = .{ .kind = .turn, .state = .active, .depth = 0, .started_ms = at_ms };
        setLabel(&root, "Delegating");
        try self.entries.append(self.alloc, .{ .node = root });
    }

    /// Applies a plan revision for the live turn. Returns true when changed.
    fn applyPlan(self: *Graph, plan: *const PlanItem) !bool {
        if (!self.active or plan.turn_id == 0 or plan.turn_id != self.turn_id) return false;
        if (plan.revision <= self.plan_revision or plan.steps.len == 0) return false;
        const at_ms = plan.at_ms;
        // Reserve first so the installation below cannot fail half-way.
        try self.entries.ensureUnusedCapacity(self.alloc, plan.steps.len);
        try self.plan_deps.ensureTotalCapacity(self.alloc, plan.steps.len);
        if (self.plan_arena == null) self.plan_arena = std.heap.ArenaAllocator.init(self.alloc);
        self.clearPlan();
        const arena = self.plan_arena.?.allocator();
        for (plan.steps) |*step| self.plan_deps.appendAssumeCapacity(try arena.dupe(u32, step.deps));

        self.plan_revision = plan.revision;
        self.plan_status = .ready;
        setLabel(&self.at(0).node, plan.goal_buf[0..plan.goal_len]);

        // Temporarily root delegates whose intent disappeared, then reattach
        // them after every intent in the new revision has been installed.
        var index: usize = 1;
        while (index < self.len()) {
            const entry = self.at(index);
            if (entry.node.kind != .intent or planHasKey(plan, &entry.id)) {
                index += 1;
                continue;
            }
            for (self.entries.items[1..]) |*child| {
                if (child.node.parent == @as(u16, @intCast(index))) child.node.parent = 0;
            }
            self.removeEntry(index);
        }

        for (plan.steps, 0..) |*step, order| {
            const found = self.findIntent(&step.key) orelse self.insertIntent(step.key, at_ms);
            const entry = self.at(found);
            entry.plan_order = @intCast(order);
            setLabel(&entry.node, step.label_buf[0..step.label_len]);
            entry.node.points = step.points;
            if (entry.node.state != step.state) {
                if (step.state == .active) entry.node.started_ms = at_ms;
                entry.node.ended_ms = if (step.state == .done or step.state == .failed) at_ms else null;
            }
            entry.node.state = step.state;
        }

        // The first plan adopts prior root delegates; later plans adopt delegates
        // orphaned by removed intents. Surviving intent attachments never move.
        if (self.currentIntent()) |intent| {
            for (self.entries.items[1..]) |*entry| {
                if (entry.node.parent == 0 and entry.node.kind == .subagent) entry.node.parent = intent;
            }
        }
        return true;
    }

    fn planHasKey(plan: *const PlanItem, key: *const Id) bool {
        for (plan.steps) |*step| {
            if (step.key.eql(key)) return true;
        }
        return false;
    }

    fn findIntent(self: *const Graph, key: *const Id) ?usize {
        for (self.entries.items[1..], 1..) |*entry, index| {
            if (entry.node.kind == .intent and entry.id.eql(key)) return index;
        }
        return null;
    }

    /// First active intent in plan order, otherwise the first existing intent.
    fn currentIntent(self: *const Graph) ?u16 {
        const items = self.entries.items;
        var active: ?usize = null;
        var first: ?usize = null;
        for (items[1..], 1..) |*entry, index| {
            if (entry.node.kind != .intent) continue;
            if (first == null or entry.plan_order < items[first.?].plan_order) first = index;
            if (entry.node.state == .active and (active == null or entry.plan_order < items[active.?].plan_order)) active = index;
        }
        const found = active orelse first orelse return null;
        return @intCast(found);
    }

    /// Capacity was reserved by `applyPlan`.
    fn insertIntent(self: *Graph, key: Id, at_ms: i64) usize {
        self.entries.appendAssumeCapacity(.{ .id = key, .node = .{
            .kind = .intent,
            .state = .queued,
            .parent = 0,
            .depth = 1,
            .started_ms = at_ms,
        } });
        return self.len() - 1;
    }

    /// Returns true when the published snapshot must change.
    fn apply(self: *Graph, item: *const Item) !bool {
        switch (item.payload) {
            .turn_started => |turn_id| {
                // Explicit starts may reopen a finished id (recovery continuations);
                // only implicit delegation starts are blocked for finished turns.
                if (turn_id != 0 and self.active and (self.turn_id == turn_id or self.turn_id == 0)) {
                    var changed = self.turn_id != turn_id;
                    self.turn_id = turn_id;
                    // A late explicit start only corrects the clock of an implicit one.
                    if (item.at_ms < self.turn_started_ms) {
                        self.turn_started_ms = item.at_ms;
                        self.at(0).node.started_ms = item.at_ms;
                        changed = true;
                    }
                    return changed;
                }
                try self.reset(turn_id, item.at_ms);
                return true;
            },
            .turn_finished => |turn_id| {
                // Id 0 finishes whichever turn is live; unknown live ids accept any finish.
                if (!self.active) return false;
                if (turn_id != 0 and self.turn_id != 0 and self.turn_id != turn_id) return false;
                self.finished_turn_id = if (turn_id != 0) turn_id else self.turn_id;
                self.active = false;
                self.entries.clearRetainingCapacity();
                self.clearPlan();
                return true;
            },
            .planner_state => |value| {
                if (!self.active or value.turn_id != self.turn_id or self.plan_revision != 0) return false;
                if (self.plan_status == value.state) return false;
                self.plan_status = value.state;
                setLabel(&self.at(0).node, if (value.state == .planning) "Planning…" else "Delegating");
                return true;
            },
            .phase => |phase| {
                if (!self.active) return false;
                const index = self.findDelegation(&phase.parent) orelse return false;
                const node = &self.at(index).node;
                if (node.state == .done or node.state == .failed) return false;
                if (phase.name_len > 0 and node.label_len == 0) setLabel(node, phase.name_buf[0..phase.name_len]);
                node.state = switch (phase.phase) {
                    .queued => .queued,
                    .finished => .done,
                    else => .active,
                };
                if (phase.phase == .finished) node.ended_ms = item.at_ms;
                return true;
            },
            .delegation => |*delegation| return self.applyDelegation(delegation, item.at_ms),
        }
    }

    fn applyDelegation(self: *Graph, delegation: *const DelegationItem, at_ms: i64) !bool {
        if (delegation.step == .feedback) {
            if (!self.active or delegation.turn_id != self.turn_id) return false;
            const found = self.findDelegation(&delegation.call) orelse return false;
            self.removeEntry(found);
            self.subagents -= 1;
            return true;
        }
        if (delegation.step == .discarded) {
            if (!self.active or delegation.turn_id != self.turn_id) return false;
            const found = self.findDelegation(&delegation.call) orelse
                (if (delegation.reconciles) |*provisional| self.findDelegation(provisional) else null) orelse return false;
            if (self.at(found).node.state != .queued) return false;
            self.removeEntry(found);
            self.subagents -= 1;
            return true;
        }
        // Unmatched terminals neither create a node nor implicitly start a turn.
        if (delegation.step == .terminal) {
            if (!self.active or delegation.turn_id != self.turn_id) return false;
            const found = self.findDelegation(&delegation.call) orelse return false;
            const node = &self.at(found).node;
            node.state = delegation.outcome;
            node.ended_ms = at_ms;
            return true;
        }
        if (!self.active) {
            if (delegation.turn_id != 0 and delegation.turn_id == self.finished_turn_id) return false;
            try self.reset(delegation.turn_id, at_ms);
        } else {
            if (self.turn_id == 0) self.turn_id = delegation.turn_id;
            if (delegation.turn_id != self.turn_id) return false;
        }

        var index = self.findDelegation(&delegation.call);
        if (index == null) if (delegation.reconciles) |*provisional| {
            index = self.findDelegation(provisional);
            if (index) |found| self.at(found).id = delegation.call;
        };
        if (delegation.step == .provisional and index != null) return false;
        const found = index orelse try self.insertDelegation(self.currentIntent() orelse 0, delegation.call, at_ms) orelse return true;
        if (delegation.step == .provisional) return true;
        const entry = self.at(found);
        const node = &entry.node;
        // Duplicate or late starts cannot reopen a finished delegation.
        if (node.state == .done or node.state == .failed) return true;
        if (node.state == .queued) node.started_ms = at_ms;
        node.state = .active;
        if (delegation.run_subagent) {
            if (entry.run_ordinal == 0) {
                self.runs += 1;
                entry.run_ordinal = self.runs;
            }
            var buf: [label_capacity]u8 = undefined;
            setLabel(node, std.fmt.bufPrint(&buf, "agent {d}", .{entry.run_ordinal}) catch unreachable);
        } else if (delegation.text.label_len > 0) {
            setLabel(node, delegation.text.label_buf[0..delegation.text.label_len]);
        }
        if (delegation.text.agent.len > 0) setAgent(node, delegation.text.agent.slice());
        if (delegation.text.detail_len > 0) setDetail(node, delegation.text.detail_buf[0..delegation.text.detail_len]);
        return true;
    }

    /// Delegation by call id, independent of its current intent attachment.
    fn findDelegation(self: *const Graph, id: *const Id) ?usize {
        for (self.entries.items[1..], 1..) |*entry, index| {
            if (entry.node.kind == .subagent and entry.id.eql(id)) return index;
        }
        return null;
    }

    fn insertDelegation(self: *Graph, parent: u16, id: Id, at_ms: i64) !?usize {
        if (self.subagents == max_delegations) {
            self.hidden +|= 1;
            return null;
        }
        const color = self.next_color_slot;
        try self.entries.append(self.alloc, .{
            .id = id,
            .node = .{
                .kind = .subagent,
                .state = .queued,
                .parent = parent,
                // Recomputed from the tree in `build`.
                .depth = self.at(parent).node.depth + 1,
                .color_slot = color,
                .ordinal = self.calls + 1,
                .started_ms = at_ms,
            },
        });
        self.calls += 1;
        self.subagents += 1;
        self.next_color_slot = if (color == color_slots) 1 else color + 1;
        return self.len() - 1;
    }

    /// Removes a childless entry and re-indexes parent pointers.
    fn removeEntry(self: *Graph, index: usize) void {
        _ = self.entries.orderedRemove(index);
        for (self.entries.items[1..]) |*entry| {
            const parent = entry.node.parent.?;
            if (parent > index) entry.node.parent = parent - 1;
        }
    }

    /// Writes counts and a pre-order node list into `out`, reusing its
    /// capacity; generation is left to the caller. Root delegates appear in
    /// arrival order; intents appear in plan order with their dependencies,
    /// layers, and readiness.
    fn build(self: *const Graph, out: *Snapshot) !void {
        out.clear();
        if (!self.active) return;
        out.turn_id = self.turn_id;
        out.turn_started_ms = self.turn_started_ms;
        out.plan_status = self.plan_status;
        out.hidden = self.hidden;
        const items = self.entries.items;
        var live_delegation = false;
        for (items[1..]) |entry| {
            if (entry.node.kind == .subagent) {
                live_delegation = live_delegation or entry.node.state == .queued or entry.node.state == .active;
                continue;
            }
            out.known +|= 1;
            switch (entry.node.state) {
                .done => out.done +|= 1,
                .failed => out.failed +|= 1,
                .queued, .active => {},
            }
        }
        if (self.plan_revision == 0 and self.plan_status != .planning and !live_delegation) return;
        try out.nodes.ensureTotalCapacity(self.alloc, @min(items.len, max_nodes));
        out.nodes.appendAssumeCapacity(items[0].node);
        for (items[1..], 1..) |entry, index| {
            if (entry.node.parent == 0 and entry.node.kind != .intent) self.emit(out, index, 0, 1);
        }
        if (self.plan_revision == 0) return;

        const steps = self.plan_deps.items.len;
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const arena = scratch.allocator();
        // Entry and snapshot row of each plan step, by plan order.
        const entry_of = try arena.alloc(usize, steps);
        const row_of = try arena.alloc(?u16, steps);
        @memset(row_of, null);
        for (items[1..], 1..) |entry, index| {
            if (entry.node.kind == .intent) entry_of[entry.plan_order] = index;
        }
        for (entry_of, row_of) |index, *row| {
            if (out.nodes.items.len < max_nodes) row.* = @intCast(out.nodes.items.len);
            self.emit(out, index, 0, 1);
        }

        const status = try arena.alloc(plan_dag.Status, steps);
        for (entry_of, status) |index, *value| value.* = switch (items[index].node.state) {
            .queued => .pending,
            .active => .active,
            .done => .done,
            .failed => .failed,
        };
        const ready = try plan_dag.readiness(arena, status, self.plan_deps.items);
        const layer = try plan_dag.layers(arena, self.plan_deps.items);
        var dep_total: usize = 0;
        for (self.plan_deps.items) |deps| dep_total += deps.len;
        try out.deps.ensureTotalCapacity(self.alloc, dep_total);
        for (row_of, self.plan_deps.items, ready, layer) |maybe_row, deps, readiness, depth| {
            const node = &out.nodes.items[maybe_row orelse continue];
            node.readiness = readiness;
            node.layer = @intCast(@min(depth, std.math.maxInt(u16)));
            node.deps_start = @intCast(out.deps.items.len);
            for (deps) |dep| {
                const dep_row = row_of[dep] orelse continue;
                out.deps.appendAssumeCapacity(dep_row);
            }
            node.deps_len = @intCast(out.deps.items.len - node.deps_start);
        }
    }

    /// Rows past `max_nodes` are counted as hidden with their subtree.
    fn emit(self: *const Graph, out: *Snapshot, source: usize, mapped_parent: u16, depth: u8) void {
        if (out.nodes.items.len >= max_nodes) {
            out.hidden +|= 1;
            for (self.entries.items[1..], 1..) |child, index| {
                if (child.node.parent.? == source) self.emit(out, index, mapped_parent, depth + 1);
            }
            return;
        }
        const entry = &self.entries.items[source];
        const mapped: u16 = @intCast(out.nodes.items.len);
        const node = out.nodes.addOneAssumeCapacity();
        node.* = entry.node;
        node.parent = mapped_parent;
        node.depth = depth;
        if (node.kind == .subagent and node.label_len == 0) setLabel(node, "agent");
        const key = entry.id.slice();
        @memcpy(node.key_buf[0..key.len], key);
        node.key_len = entry.id.len;
        // Children may precede their intent (work adopted by a later plan), so scan all.
        for (self.entries.items[1..], 1..) |child, index| {
            if (child.node.parent.? == source) self.emit(out, index, mapped, depth + 1);
        }
    }
};

/// Labels are already bounded by `copySafe` or a fixed-size formatting buffer.
fn setLabel(node: *Node, bytes: []const u8) void {
    @memcpy(node.label_buf[0..bytes.len], bytes);
    node.label_len = @intCast(bytes.len);
}

/// Details arrive in bounded `Text` buffers prepared before queue admission.
fn setDetail(node: *Node, bytes: []const u8) void {
    @memcpy(node.detail_buf[0..bytes.len], bytes);
    node.detail_len = @intCast(bytes.len);
}

fn setAgent(node: *Node, bytes: []const u8) void {
    @memcpy(node.agent_buf[0..bytes.len], bytes);
    node.agent_len = @intCast(bytes.len);
}

// Tests

const testing = std.testing;

fn testApply(graph: *Graph, event: Event) !void {
    var item: Item = undefined;
    if (prepareItem(testing.allocator, event, &item)) _ = try graph.apply(&item);
}

fn testStarted(turn_id: u64, call_id: []const u8, name: []const u8, kind: types.ToolActivityKind, args: []const u8) types.ToolLifecycleEvent {
    return .{ .authoritative_started = .{
        .id = .{ .turn_id = turn_id, .call_id = call_id },
        .reconciles_provisional_call_id = null,
        .tool_name = name,
        .activity_kind = kind,
        .arguments_json = args,
    } };
}

fn testTerminal(turn_id: u64, call_id: []const u8, kind: types.ToolOutcomeKind) types.ToolLifecycleEvent {
    return .{ .terminal = .{ .id = .{ .turn_id = turn_id, .call_id = call_id }, .outcome = .{ .kind = kind, .summary = "" } } };
}

fn delegationEvent(event: types.ToolLifecycleEvent, at_ms: i64) Event {
    return .{ .delegation = .{ .event = event, .at_ms = at_ms } };
}

test "progress_graph accepts only delegation starts and matching terminals" {
    var graph: Graph = .{ .alloc = testing.allocator };
    defer graph.deinit();
    // Ordinary tools and unmatched terminals must not implicitly start a turn.
    try testApply(&graph, delegationEvent(testStarted(1, "read", "read_file", .read, "{\"path\":\"x.zig\"}"), 1));
    try testApply(&graph, delegationEvent(testTerminal(1, "missing", .failed), 2));
    var snap: Snapshot = .{};
    defer snap.deinit(testing.allocator);
    try graph.build(&snap);
    try testing.expectEqual(@as(u64, 0), snap.turn_id);
    try testing.expectEqual(@as(usize, 0), snap.items().len);

    try testApply(&graph, delegationEvent(testStarted(1, "s1", "subagent", .subagent, "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check tokens\"}"), 3));
    try testApply(&graph, delegationEvent(testStarted(1, "s2", "subagent", .subagent, "{\"action\":\"run\",\"task\":\"Verify auth\"}"), 4));
    try testApply(&graph, delegationEvent(.{ .progress = .{ .id = .{ .turn_id = 1, .call_id = "s1" }, .text = "Reading token.zig" } }, 5));
    try testApply(&graph, .{ .subagent_phase = .{ .parent_call_id = "missing", .phase = .running, .at_ms = 6 } });
    try testApply(&graph, .{ .subagent_phase = .{ .parent_call_id = "s1", .name = "different", .phase = .awaiting_approval, .at_ms = 7 } });
    try testApply(&graph, delegationEvent(testTerminal(1, "s2", .deferred), 8));
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 3), snap.items().len);
    try testing.expectEqual(NodeKind.subagent, snap.items()[1].kind);
    try testing.expectEqualStrings("reviewer", snap.items()[1].label());
    try testing.expectEqualStrings("Check tokens", snap.items()[1].detail());
    try testing.expectEqualStrings("Verify auth", snap.items()[2].detail());
    try testing.expectEqual(NodeState.active, snap.items()[2].state);
    try testing.expectEqual(@as(u16, 0), snap.known);

    try testApply(&graph, .{ .subagent_phase = .{ .parent_call_id = "s1", .phase = .finished, .at_ms = 9 } });
    try testApply(&graph, delegationEvent(testTerminal(1, "s1", .failed), 10));
    // Late phase and duplicate start cannot reopen a settled delegate.
    try testApply(&graph, .{ .subagent_phase = .{ .parent_call_id = "s1", .phase = .thinking, .at_ms = 11 } });
    try testApply(&graph, delegationEvent(testStarted(1, "s1", "subagent", .subagent, "{\"action\":\"run\",\"task\":\"Wrong task\"}"), 12));
    try graph.build(&snap);
    try testing.expectEqual(NodeState.failed, snap.items()[1].state);
    try testing.expectEqual(@as(?i64, 10), snap.items()[1].ended_ms);
    try testing.expectEqualStrings("reviewer", snap.items()[1].label());
    try testing.expectEqualStrings("Check tokens", snap.items()[1].detail());
    try testing.expectEqual(NodeState.active, snap.items()[0].state);
    try testApply(&graph, delegationEvent(testTerminal(1, "s2", .completed), 13));
    try graph.build(&snap);
    try testing.expectEqual(PlanStatus.disabled, snap.plan_status);
    try testing.expectEqual(@as(usize, 0), snap.items().len);
    try testing.expectEqual(@as(u16, 0), snap.done);
    try testing.expectEqual(@as(u16, 0), snap.failed);
}

test "progress_graph feedback receipts drop their row and calls keep arrival order" {
    // The receipt settles before and after the child's work fails; either
    // way it never replaces that failure.
    for ([_]bool{ false, true }) |receipt_after_failure| {
        var graph: Graph = .{ .alloc = testing.allocator };
        defer graph.deinit();
        try testApply(&graph, .{ .turn_started = .{ .turn_id = 1, .at_ms = 0 } });
        const args = "{\"action\":\"message\",\"agent\":\"windows\",\"message\":\"Port it\"}";
        try testApply(&graph, delegationEvent(testStarted(1, "work", "subagent", .subagent, args), 1));
        try testApply(&graph, delegationEvent(testStarted(1, "note", "subagent", .subagent, args), 2));
        var receipt = testTerminal(1, "note", .completed);
        receipt.terminal.subagent_result = .feedback;
        if (!receipt_after_failure) try testApply(&graph, delegationEvent(receipt, 3));
        try testApply(&graph, delegationEvent(testTerminal(1, "work", .failed), 4));
        if (receipt_after_failure) try testApply(&graph, delegationEvent(receipt, 5));
        try testApply(&graph, delegationEvent(testStarted(1, "later", "subagent", .subagent, args), 6));
        var snap: Snapshot = .{};
        defer snap.deinit(testing.allocator);
        try graph.build(&snap);
        try expectRows(&snap, &.{
            .{ .kind = .turn, .key = "", .label = "Delegating", .depth = 0, .state = .active },
            .{ .kind = .subagent, .key = "work", .label = "windows", .depth = 1, .state = .failed },
            .{ .kind = .subagent, .key = "later", .label = "windows", .depth = 1, .state = .active },
        });
        // Ordinals follow arrival and survive the removed receipt.
        try testing.expectEqual(@as(u16, 1), snap.items()[1].ordinal);
        try testing.expectEqual(@as(u16, 3), snap.items()[2].ordinal);
    }
}

test "progress_graph turn reset and finish reject stale delegation activity" {
    var graph: Graph = .{ .alloc = testing.allocator };
    defer graph.deinit();
    try testApply(&graph, delegationEvent(testStarted(1, "a", "subagent", .subagent, "{\"action\":\"run\",\"task\":\"First\"}"), 50));
    try testApply(&graph, .{ .turn_started = .{ .turn_id = 1, .at_ms = 40 } });
    var snap: Snapshot = .{};
    defer snap.deinit(testing.allocator);
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 2), snap.items().len);
    try testing.expectEqual(@as(i64, 40), snap.turn_started_ms);
    try testApply(&graph, .{ .turn_finished = .{ .turn_id = 2, .at_ms = 55 } });
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 2), snap.items().len);
    try testApply(&graph, .{ .turn_finished = .{ .turn_id = 1, .at_ms = 60 } });
    try testApply(&graph, delegationEvent(testTerminal(1, "a", .completed), 61));
    try testApply(&graph, delegationEvent(testStarted(1, "late", "subagent", .subagent, "{\"action\":\"run\",\"task\":\"Late\"}"), 62));
    try testApply(&graph, .{ .planner_state = .{ .turn_id = 1, .state = .planning, .at_ms = 63 } });
    try testing.expect(!testPlan(&graph, 1, 1, "Too late", &.{.{ .key = "a", .intent = "First", .state = .active }}));
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 0), snap.items().len);
    try testing.expectEqual(@as(u64, 0), snap.turn_id);

    try testApply(&graph, .{ .turn_started = .{ .turn_id = 2, .at_ms = 70 } });
    try testApply(&graph, delegationEvent(testStarted(2, "b", "subagent", .subagent, "{\"action\":\"run\",\"task\":\"Second\"}"), 71));
    try testApply(&graph, delegationEvent(testStarted(1, "stale", "subagent", .subagent, "{\"action\":\"run\",\"task\":\"Stale\"}"), 72));
    try testApply(&graph, delegationEvent(testTerminal(1, "b", .failed), 73));
    try testApply(&graph, delegationEvent(.{ .turn_finished = .{ .turn_id = 2, .outcome = .completed } }, 74));
    try graph.build(&snap);
    try testing.expectEqual(@as(u64, 2), snap.turn_id);
    try testing.expectEqual(@as(usize, 2), snap.items().len);
    try testing.expectEqualStrings("b", snap.items()[1].key());
    try testing.expectEqual(NodeState.active, snap.items()[1].state);
    try testing.expectEqual(PlanStatus.disabled, snap.plan_status);
    try testing.expect(testPlan(&graph, 2, 1, "Second goal", &.{.{ .key = "a", .intent = "Second", .state = .active }}));
    try testApply(&graph, .{ .turn_finished = .{ .turn_id = 0, .at_ms = 80 } });
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 0), snap.items().len);
    // Recovery may explicitly reopen the same id with a fresh plan revision.
    try testApply(&graph, .{ .turn_started = .{ .turn_id = 2, .at_ms = 90 } });
    try testing.expect(testPlan(&graph, 2, 1, "Recovered", &.{.{ .key = "r", .intent = "Recover", .state = .active }}));
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 2), snap.items().len);
    try testing.expectEqualStrings("Recovered", snap.items()[0].label());
    try testing.expectEqual(@as(i64, 90), snap.turn_started_ms);
}

fn testPlan(graph: *Graph, turn_id: u64, revision: u64, goal: []const u8, steps: []const PlanStep) bool {
    var plan = preparePlan(testing.allocator, .{ .turn_id = turn_id, .revision = revision, .goal = goal, .steps = steps, .at_ms = 500 }) catch return false;
    defer plan.deinit();
    return graph.applyPlan(&plan) catch false;
}

const TestRow = struct { kind: NodeKind, key: []const u8, label: []const u8, depth: u8, state: NodeState, parent_key: []const u8 = "" };

fn expectRows(snap: *const Snapshot, rows: []const TestRow) !void {
    const nodes = snap.items();
    try testing.expectEqual(rows.len, nodes.len);
    for (rows, nodes, 0..) |want, got, index| {
        try testing.expectEqual(want.kind, got.kind);
        try testing.expectEqualStrings(want.key, got.key());
        try testing.expectEqualStrings(want.label, got.label());
        try testing.expectEqual(want.depth, got.depth);
        try testing.expectEqual(want.state, got.state);
        if (index > 0) {
            const parent = got.parent.?;
            try testing.expect(parent < index);
            try testing.expectEqual(want.depth - 1, nodes[parent].depth);
            try testing.expectEqualStrings(want.parent_key, nodes[parent].key());
        }
    }
}

test "progress_graph plans preserve delegation identity through reorder and removal" {
    var graph: Graph = .{ .alloc = testing.allocator };
    defer graph.deinit();
    try testApply(&graph, .{ .turn_started = .{ .turn_id = 1, .at_ms = 0 } });
    try testApply(&graph, delegationEvent(testStarted(1, "s0", "subagent", .subagent, "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check tokens\"}"), 1));
    try testing.expect(testPlan(&graph, 1, 1, "Fix token refresh", &.{
        .{ .key = "inspect", .intent = "Inspect tokens", .state = .active },
        .{ .key = "patch", .intent = "Patch refresh", .state = .queued },
        .{ .key = "verify", .intent = "Verify auth", .state = .queued },
    }));
    try testApply(&graph, delegationEvent(testStarted(1, "s1", "subagent", .subagent, "{\"action\":\"message\",\"agent\":\"tester\",\"message\":\"Verify auth\"}"), 2));
    var snap: Snapshot = .{};
    defer snap.deinit(testing.allocator);
    try graph.build(&snap);
    const first_color = snap.items()[2].color_slot;
    try expectRows(&snap, &.{
        .{ .kind = .turn, .key = "", .label = "Fix token refresh", .depth = 0, .state = .active },
        .{ .kind = .intent, .key = "inspect", .label = "Inspect tokens", .depth = 1, .state = .active },
        .{ .kind = .subagent, .key = "s0", .label = "reviewer", .depth = 2, .state = .active, .parent_key = "inspect" },
        .{ .kind = .subagent, .key = "s1", .label = "tester", .depth = 2, .state = .active, .parent_key = "inspect" },
        .{ .kind = .intent, .key = "patch", .label = "Patch refresh", .depth = 1, .state = .queued },
        .{ .kind = .intent, .key = "verify", .label = "Verify auth", .depth = 1, .state = .queued },
    });
    try testing.expectEqual(PlanStatus.ready, snap.plan_status);
    try testing.expectEqual(@as(u16, 3), snap.known);

    // Reorder and rename without moving delegates out of their original intent.
    try testing.expect(testPlan(&graph, 1, 2, "Fix token refresh", &.{
        .{ .key = "patch", .intent = "Patch refresh path", .state = .active },
        .{ .key = "inspect", .intent = "Inspect tokens", .state = .done },
        .{ .key = "verify", .intent = "Verify auth", .state = .failed },
    }));
    try testing.expect(!testPlan(&graph, 1, 2, "Stale", &.{.{ .key = "x", .intent = "Stale", .state = .active }}));
    try testing.expect(!testPlan(&graph, 1, 1, "Stale", &.{.{ .key = "x", .intent = "Stale", .state = .active }}));
    try testApply(&graph, delegationEvent(testStarted(1, "s2", "subagent", .subagent, "{\"action\":\"message\",\"agent\":\"implementer\",\"message\":\"Patch refresh\"}"), 3));
    try testApply(&graph, delegationEvent(testTerminal(1, "s0", .completed), 4));
    try graph.build(&snap);
    try expectRows(&snap, &.{
        .{ .kind = .turn, .key = "", .label = "Fix token refresh", .depth = 0, .state = .active },
        .{ .kind = .intent, .key = "patch", .label = "Patch refresh path", .depth = 1, .state = .active },
        .{ .kind = .subagent, .key = "s2", .label = "implementer", .depth = 2, .state = .active, .parent_key = "patch" },
        .{ .kind = .intent, .key = "inspect", .label = "Inspect tokens", .depth = 1, .state = .done },
        .{ .kind = .subagent, .key = "s0", .label = "reviewer", .depth = 2, .state = .done, .parent_key = "inspect" },
        .{ .kind = .subagent, .key = "s1", .label = "tester", .depth = 2, .state = .active, .parent_key = "inspect" },
        .{ .kind = .intent, .key = "verify", .label = "Verify auth", .depth = 1, .state = .failed },
    });
    try testing.expectEqual(@as(u16, 3), snap.known);
    try testing.expectEqual(@as(u16, 1), snap.done);
    try testing.expectEqual(@as(u16, 1), snap.failed);
    try testing.expectEqual(first_color, snap.items()[4].color_slot);
    try testing.expectEqual(@as(i64, 1), snap.items()[4].started_ms);
    try testing.expectEqual(@as(?i64, 500), snap.items()[3].ended_ms);

    // Removing the original intent reattaches its settled and live delegates.
    try testing.expect(testPlan(&graph, 1, 3, "Verify token refresh", &.{
        .{ .key = "patch", .intent = "Patch refresh path", .state = .done },
        .{ .key = "verify", .intent = "Verify auth", .state = .active },
    }));
    try testApply(&graph, .{ .subagent_phase = .{ .parent_call_id = "s1", .phase = .finished, .at_ms = 5 } });
    try graph.build(&snap);
    try expectRows(&snap, &.{
        .{ .kind = .turn, .key = "", .label = "Verify token refresh", .depth = 0, .state = .active },
        .{ .kind = .intent, .key = "patch", .label = "Patch refresh path", .depth = 1, .state = .done },
        .{ .kind = .subagent, .key = "s2", .label = "implementer", .depth = 2, .state = .active, .parent_key = "patch" },
        .{ .kind = .intent, .key = "verify", .label = "Verify auth", .depth = 1, .state = .active },
        .{ .kind = .subagent, .key = "s0", .label = "reviewer", .depth = 2, .state = .done, .parent_key = "verify" },
        .{ .kind = .subagent, .key = "s1", .label = "tester", .depth = 2, .state = .done, .parent_key = "verify" },
    });
    try testing.expectEqualStrings("Check tokens", snap.items()[4].detail());
    try testing.expectEqualStrings("Verify auth", snap.items()[5].detail());
    try testing.expectEqual(first_color, snap.items()[4].color_slot);
    try testing.expectEqual(@as(?i64, 5), snap.items()[5].ended_ms);
    try testing.expectEqual(@as(u16, 2), snap.known);
    try testing.expectEqual(@as(u16, 1), snap.done);
    try testing.expectEqual(@as(u16, 0), snap.failed);

    // A wholly replaced plan without an active step still retains every delegate.
    try testing.expect(testPlan(&graph, 1, 4, "Review", &.{.{ .key = "review", .intent = "Review result", .state = .queued }}));
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 5), snap.items().len);
    for (snap.items()[2..]) |node| {
        try testing.expectEqual(NodeKind.subagent, node.kind);
        try testing.expectEqual(@as(?u16, 1), node.parent);
        try testing.expectEqual(@as(u8, 2), node.depth);
    }
    try testApply(&graph, delegationEvent(testTerminal(1, "s1", .failed), 6));
    try graph.build(&snap);
    try testing.expectEqual(NodeState.failed, snap.items()[3].state);
    try testing.expectEqual(@as(u16, 1), snap.known);
    try testing.expectEqual(@as(u16, 0), snap.failed);
}

test "progress_graph reconciles provisional delegation without changing its intent" {
    var graph: Graph = .{ .alloc = testing.allocator };
    defer graph.deinit();
    try testApply(&graph, .{ .turn_started = .{ .turn_id = 1, .at_ms = 0 } });
    try testing.expect(testPlan(&graph, 1, 1, "Goal", &.{
        .{ .key = "a", .intent = "Inspect", .state = .active },
        .{ .key = "b", .intent = "Patch", .state = .queued },
    }));
    try testApply(&graph, delegationEvent(.{ .provisional = .{ .id = .{ .turn_id = 1, .call_id = "p" }, .tool_name = "subagent", .activity_kind = .subagent } }, 1));
    var snap: Snapshot = .{};
    defer snap.deinit(testing.allocator);
    try graph.build(&snap);
    const color = snap.items()[2].color_slot;
    try testing.expectEqual(NodeState.queued, snap.items()[2].state);
    try testing.expectEqualStrings("p", snap.items()[2].key());
    try testing.expect(testPlan(&graph, 1, 2, "Goal", &.{
        .{ .key = "b", .intent = "Patch", .state = .active },
        .{ .key = "a", .intent = "Inspect", .state = .done },
    }));
    var started = testStarted(1, "final", "subagent", .subagent, "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check auth\"}}");
    started.authoritative_started.reconciles_provisional_call_id = "p";
    try testApply(&graph, delegationEvent(started, 2));
    try testApply(&graph, delegationEvent(started, 3));
    try testApply(&graph, delegationEvent(.{ .provisional = .{ .id = .{ .turn_id = 1, .call_id = "final" }, .tool_name = "subagent", .activity_kind = .subagent } }, 4));
    try graph.build(&snap);
    try expectRows(&snap, &.{
        .{ .kind = .turn, .key = "", .label = "Goal", .depth = 0, .state = .active },
        .{ .kind = .intent, .key = "b", .label = "Patch", .depth = 1, .state = .active },
        .{ .kind = .intent, .key = "a", .label = "Inspect", .depth = 1, .state = .done },
        .{ .kind = .subagent, .key = "final", .label = "reviewer", .depth = 2, .state = .active, .parent_key = "a" },
    });
    try testing.expectEqual(color, snap.items()[3].color_slot);
    try testing.expectEqual(@as(i64, 2), snap.items()[3].started_ms);
    try testing.expectEqualStrings("Check auth", snap.items()[3].detail());
    try testApply(&graph, delegationEvent(testTerminal(1, "final", .cancelled), 5));
    try graph.build(&snap);
    try testing.expectEqual(NodeState.failed, snap.items()[3].state);
    try testing.expectEqual(@as(?i64, 5), snap.items()[3].ended_ms);
    try testing.expectEqual(@as(u16, 2), snap.known);
    try testing.expectEqual(@as(u16, 1), snap.done);
    try testing.expectEqual(@as(u16, 0), snap.failed);
}

test "progress_graph plan steps and delegations never evict each other" {
    var graph: Graph = .{ .alloc = testing.allocator };
    defer graph.deinit();
    try testApply(&graph, .{ .turn_started = .{ .turn_id = 1, .at_ms = 0 } });
    var id_buf: [16]u8 = undefined;
    for (0..max_delegations + 2) |index| {
        const id = try std.fmt.bufPrint(&id_buf, "s{d}", .{index});
        try testApply(&graph, delegationEvent(testStarted(1, id, "subagent", .subagent, "{\"action\":\"run\",\"task\":\"Check auth\"}"), 1));
    }
    try testApply(&graph, delegationEvent(testTerminal(1, "s0", .completed), 2));
    const plan_len = 40;
    var steps: [plan_len]PlanStep = undefined;
    var keys: [plan_len][8]u8 = undefined;
    for (&steps, &keys, 0..) |*step, *key, index| {
        step.* = .{ .key = try std.fmt.bufPrint(key, "k{d}", .{index}), .intent = "Inspect", .state = if (index == plan_len - 1) .active else .queued };
    }
    try testing.expect(testPlan(&graph, 1, 1, "Goal", &steps));
    try testApply(&graph, delegationEvent(testStarted(1, "overflow", "subagent", .subagent, "{\"action\":\"run\",\"task\":\"Overflow\"}"), 3));
    var snap: Snapshot = .{};
    defer snap.deinit(testing.allocator);
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 1 + plan_len + max_delegations), snap.items().len);
    try testing.expectEqual(@as(u16, plan_len), snap.known);
    try testing.expectEqual(@as(u16, 0), snap.done);
    try testing.expectEqual(@as(u16, 3), snap.hidden);
    for (snap.items()[plan_len + 1 ..], 0..) |node, index| {
        const id = try std.fmt.bufPrint(&id_buf, "s{d}", .{index});
        try testing.expectEqualStrings(id, node.key());
        try testing.expectEqual(NodeKind.subagent, node.kind);
        try testing.expectEqual(@as(?u16, plan_len), node.parent);
        try testing.expectEqual(@as(u8, 2), node.depth);
        try testing.expectEqual(@as(u8, @intCast(index % color_slots + 1)), node.color_slot);
    }
    try testing.expectEqual(NodeState.done, snap.items()[plan_len + 1].state);
    // Replace every intent without dropping any delegation.
    for (&steps, &keys, 0..) |*step, *key, index| {
        step.key = try std.fmt.bufPrint(key, "r{d}", .{index});
        step.state = if (index == 0) .active else .queued;
    }
    try testing.expect(testPlan(&graph, 1, 2, "Revised", &steps));
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 1 + plan_len + max_delegations), snap.items().len);
    try testing.expectEqual(@as(u16, plan_len), snap.known);
    try testing.expectEqual(@as(u16, 3), snap.hidden);
    for (snap.items()[2 .. max_delegations + 2], 0..) |node, index| {
        const id = try std.fmt.bufPrint(&id_buf, "s{d}", .{index});
        try testing.expectEqualStrings(id, node.key());
        try testing.expectEqual(@as(?u16, 1), node.parent);
        try testing.expectEqual(@as(u8, @intCast(index % color_slots + 1)), node.color_slot);
    }
}

test "progress_graph plan and delegation text is bounded, masked, terminal safe, and plans have no step cap" {
    var graph: Graph = .{ .alloc = testing.allocator };
    defer graph.deinit();
    try testApply(&graph, .{ .turn_started = .{ .turn_id = 1, .at_ms = 0 } });
    var steps: [30]PlanStep = undefined;
    var keys: [30][8]u8 = undefined;
    for (&steps, &keys, 0..) |*step, *key, index| {
        step.* = .{ .key = try std.fmt.bufPrint(key, "k{d}", .{index}), .intent = "Step \x1b[31m" ++ "x" ** 100, .state = .queued };
    }
    steps[1].key = "";
    try testing.expect(testPlan(&graph, 1, 1, "Goal api_key=sk-abcdefghijklmnopqrstuvwxyz0123456789", &steps));
    var snap: Snapshot = .{};
    defer snap.deinit(testing.allocator);
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 30), snap.items().len);
    try testing.expectEqualStrings("k0", snap.items()[1].key());
    try testing.expectEqualStrings("k2", snap.items()[2].key());
    for (snap.items()) |node| {
        try testing.expect(text_utils.isTerminalSafe(node.label()));
        try testing.expect(node.label_len <= label_capacity);
    }
    try testing.expect(std.mem.indexOf(u8, snap.items()[0].label(), "sk-abcdefghijklmnop") == null);

    try testApply(&graph, delegationEvent(testStarted(1, "s", "subagent", .subagent, "{\"request\":{\"action\":\"message\",\"agent\":\"reviewer\\u001b[31m\",\"message\":\"Check api_key=sk-abcdefghijklmnopqrstuvwxyz0123456789\\n " ++ "界" ** 60 ++ "\"}}"), 1));
    try graph.build(&snap);
    const node = for (snap.items()) |candidate| {
        if (std.mem.eql(u8, candidate.key(), "s")) break candidate;
    } else return error.TestUnexpectedResult;
    try testing.expect(node.kind == .subagent);
    try testing.expect(text_utils.isTerminalSafe(node.label()));
    try testing.expect(text_utils.isTerminalSafe(node.detail()));
    try testing.expect(std.unicode.utf8ValidateSlice(node.label()));
    try testing.expect(std.unicode.utf8ValidateSlice(node.detail()));
    try testing.expect(std.mem.startsWith(u8, node.detail(), "Check "));
    try testing.expect(node.detail_len <= detail_capacity);
    try testing.expect(std.mem.indexOf(u8, node.detail(), "sk-abcdefghijklmnop") == null);
}

test "progress_graph intents carry repaired dependencies, layers, and readiness" {
    var graph: Graph = .{ .alloc = testing.allocator };
    defer graph.deinit();
    try testApply(&graph, .{ .turn_started = .{ .turn_id = 1, .at_ms = 0 } });
    // b and c depend on a; d on b and c; a's edge to d closes a cycle and
    // is dropped, as are the unknown and self edges.
    try testing.expect(testPlan(&graph, 1, 1, "Goal", &.{
        .{ .key = "a", .intent = "Inspect", .state = .done, .after = &.{ "d", "zz", "a" } },
        .{ .key = "b", .intent = "Patch", .state = .failed, .after = &.{"a"} },
        .{ .key = "c", .intent = "Docs", .state = .queued, .after = &.{ "a", "a" } },
        .{ .key = "d", .intent = "Verify", .state = .queued, .after = &.{ "b", "c" } },
    }));
    var snap: Snapshot = .{};
    defer snap.deinit(testing.allocator);
    try graph.build(&snap);
    const nodes = snap.items();
    try testing.expectEqual(@as(usize, 5), nodes.len);
    try testing.expectEqual(@as(usize, 0), snap.dependencies(1).len);
    try testing.expectEqualSlices(u16, &.{1}, snap.dependencies(2));
    try testing.expectEqualSlices(u16, &.{1}, snap.dependencies(3));
    try testing.expectEqualSlices(u16, &.{ 2, 3 }, snap.dependencies(4));
    try testing.expectEqual(@as(u16, 0), nodes[1].layer);
    try testing.expectEqual(@as(u16, 1), nodes[2].layer);
    try testing.expectEqual(@as(u16, 2), nodes[4].layer);
    try testing.expectEqual(@as(?Readiness, .done), nodes[1].readiness);
    try testing.expectEqual(@as(?Readiness, .failed), nodes[2].readiness);
    try testing.expectEqual(@as(?Readiness, .ready), nodes[3].readiness);
    try testing.expectEqual(@as(?Readiness, .blocked), nodes[4].readiness);
}

const TestWake = struct {
    wakes: std.atomic.Value(u32) = .init(0),

    fn wake(raw: *anyopaque) void {
        const self: *TestWake = @ptrCast(@alignCast(raw));
        _ = self.wakes.fetchAdd(1, .release);
        testing.io.futexWake(u32, &self.wakes.raw, std.math.maxInt(u32));
    }

    fn waitFor(self: *TestWake, service: *Service, snapshot: *Snapshot, wanted: enum { planned, failed, empty }) !void {
        for (0..100) |_| {
            const seen = self.wakes.load(.acquire);
            _ = service.latest(snapshot);
            const reached = switch (wanted) {
                .planned => snapshot.plan_status == .ready and snapshot.items().len == 3,
                .failed => snapshot.items().len == 3 and snapshot.items()[2].state == .failed,
                .empty => snapshot.generation != 0 and snapshot.items().len == 0,
            };
            if (reached) return;
            try testing.io.futexWaitTimeout(u32, &self.wakes.raw, seen, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        }
        return error.Timeout;
    }
};

test "progress_graph service publishes newest plans and delegation lifecycle" {
    var counter: TestWake = .{};
    var service = Service.init(testing.allocator, .{ .ctx = &counter, .wake_fn = TestWake.wake });
    var snap: Snapshot = .empty;
    defer snap.deinit(testing.allocator);
    defer service.deinit();
    try service.start();
    service.submit(.{ .turn_started = .{ .turn_id = 3, .at_ms = 5 } });
    service.submit(.{ .planner_state = .{ .turn_id = 3, .state = .planning, .at_ms = 6 } });
    service.submit(delegationEvent(testStarted(3, "s", "subagent", .subagent, "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"Check auth\"}"), 7));
    const steps = [_]PlanStep{.{ .key = "a", .intent = "Inspect auth", .state = .active }};
    service.submit(.{ .plan = .{ .turn_id = 3, .revision = 2, .goal = "Fix auth", .steps = &steps, .at_ms = 8 } });
    service.submit(.{ .plan = .{ .turn_id = 3, .revision = 1, .goal = "Stale", .steps = &steps, .at_ms = 9 } });
    try counter.waitFor(&service, &snap, .planned);
    try testing.expect(counter.wakes.load(.seq_cst) >= 1);
    try expectRows(&snap, &.{
        .{ .kind = .turn, .key = "", .label = "Fix auth", .depth = 0, .state = .active },
        .{ .kind = .intent, .key = "a", .label = "Inspect auth", .depth = 1, .state = .active },
        .{ .kind = .subagent, .key = "s", .label = "reviewer", .depth = 2, .state = .active, .parent_key = "a" },
    });
    try testing.expectEqualStrings("Check auth", snap.items()[2].detail());
    try testing.expectEqual(@as(u16, 1), snap.known);

    service.submit(.{ .subagent_phase = .{ .parent_call_id = "s", .phase = .finished, .at_ms = 10 } });
    service.submit(delegationEvent(testTerminal(3, "s", .failed), 11));
    try counter.waitFor(&service, &snap, .failed);
    try testing.expectEqualStrings("Check auth", snap.items()[2].detail());
    try testing.expectEqual(@as(?i64, 11), snap.items()[2].ended_ms);
    try testing.expectEqual(@as(u16, 0), snap.failed);
    service.submit(.{ .turn_finished = .{ .turn_id = 3, .at_ms = 12 } });
    try counter.waitFor(&service, &snap, .empty);
    try testing.expectEqual(PlanStatus.disabled, snap.plan_status);
    try testing.expect(snap.generation > 1);
}

test "progress_graph finish drains queued events and pending plans then retires the worker" {
    const Gate = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,

        fn wake(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.entered.set(testing.io);
            self.release.waitUncancelable(testing.io);
        }
    };
    const Finish = struct {
        fn run(service: *Service, out: *Snapshot) void {
            service.finish(out);
        }
    };
    var gate: Gate = .{};
    var service = Service.init(testing.allocator, .{ .ctx = &gate, .wake_fn = Gate.wake });
    defer {
        gate.release.set(testing.io);
        service.deinit();
    }
    var snapshot: Snapshot = .empty;
    defer snapshot.deinit(testing.allocator);
    try service.start();
    service.submit(.{ .turn_started = .{ .turn_id = 91, .at_ms = 1 } });
    try gate.entered.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    // The first publication is held at the injected wake boundary. Finishing
    // must drain more than one queue batch and the latest-wins plan slot.
    for (0..40) |index| service.submit(.{ .planner_state = .{ .turn_id = 91, .state = .planning, .at_ms = @intCast(index + 2) } });
    const steps = [_]PlanStep{.{ .key = "finish", .intent = "Retain final graph", .state = .done }};
    service.submit(.{ .plan = .{ .turn_id = 91, .revision = 1, .goal = "Retired root", .steps = &steps, .at_ms = 43 } });
    service.submit(.{ .plan = .{ .turn_id = 91, .revision = 2, .goal = "Final root", .steps = &steps, .at_ms = 44 } });
    const shared = service.shared.?;
    const finisher = try io_mod.spawnThread(.{}, Finish.run, .{ &service, &snapshot });
    var joined = false;
    defer if (!joined) {
        gate.release.set(testing.io);
        finisher.join();
    };
    shared.mutex.lockUncancelable(testing.io);
    while (!shared.finishing) shared.changed.waitUncancelable(testing.io, &shared.mutex);
    shared.mutex.unlock(testing.io);
    gate.release.set(testing.io);
    finisher.join();
    joined = true;
    try testing.expect(service.shared == null);
    try testing.expectEqual(@as(u64, 91), snapshot.turn_id);
    try testing.expectEqual(@as(u16, 1), snapshot.known);
    try testing.expectEqual(@as(u16, 1), snapshot.done);
    try testing.expectEqualStrings("Final root", snapshot.items()[0].label());
    try testing.expectEqualStrings("Retain final graph", snapshot.items()[1].label());
    const generation = snapshot.generation;
    service.submit(.{ .turn_started = .{ .turn_id = 92, .at_ms = 45 } });
    try testing.expect(!service.latest(&snapshot));
    service.finish(&snapshot);
    try testing.expectEqual(generation, snapshot.generation);
}

test "progress_graph nondelegating subagent actions remove provisional rows" {
    var graph: Graph = .{ .alloc = testing.allocator };
    defer graph.deinit();
    for ([_][]const u8{
        "{\"action\":\"list\"}",
        "{\"action\":\"inspect\",\"agent\":\"reviewer\"}",
        "{\"action\":\"await\",\"agent\":\"reviewer\"}",
        "{\"action\":\"run\"}",
    }) |args| try testApply(&graph, delegationEvent(testStarted(1, "info", "subagent", .subagent, args), 1));
    var snap: Snapshot = .{};
    defer snap.deinit(testing.allocator);
    try graph.build(&snap);
    try testing.expectEqual(@as(u64, 0), snap.turn_id);
    try testing.expectEqual(@as(usize, 0), snap.items().len);

    try testApply(&graph, .{ .turn_started = .{ .turn_id = 1, .at_ms = 2 } });
    try testApply(&graph, .{ .planner_state = .{ .turn_id = 1, .state = .planning, .at_ms = 3 } });
    try testApply(&graph, delegationEvent(.{ .provisional = .{ .id = .{ .turn_id = 1, .call_id = "p" }, .tool_name = "subagent", .activity_kind = .subagent } }, 4));
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 2), snap.items().len);
    try testing.expectEqual(NodeState.queued, snap.items()[1].state);
    var info = testStarted(1, "info", "subagent", .subagent, "{\"action\":\"list\"}");
    info.authoritative_started.reconciles_provisional_call_id = "p";
    try testApply(&graph, delegationEvent(info, 5));
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 1), snap.items().len);
    try testing.expectEqualStrings("Planning…", snap.items()[0].label());

    try testApply(&graph, delegationEvent(.{ .provisional = .{ .id = .{ .turn_id = 1, .call_id = "await" }, .tool_name = "subagent", .activity_kind = .subagent } }, 6));
    try testApply(&graph, delegationEvent(testStarted(1, "await", "subagent", .subagent, "{\"action\":\"await\",\"agent\":\"reviewer\"}"), 7));
    try testApply(&graph, delegationEvent(testTerminal(1, "await", .completed), 8));
    try graph.build(&snap);
    try testing.expectEqual(@as(usize, 1), snap.items().len);
}
