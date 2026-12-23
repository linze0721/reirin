//! Thread-safe `/crew` fact collector. The root worker thread reports turn,
//! tool, and committed-file events; the UI thread reports accepted approvals
//! and adopted planner snapshots and reads `snapshot`. Facts apply at once
//! to the in-memory project ledger and to a pending delta that `flush`
//! persists on the worker thread. `.{}` is an inert collector: every method
//! is a no-op and `snapshot` yields the empty picture.
//! Host initialization loads durable progress before admission. `prepareBeginTurn`
//! owns new carried keys without changing live facts; its allocation-free commit
//! adopts that ownership only after the root admission boundary succeeds.
const std = @import("std");
const test_tier = @import("test_tier");
const io_mod = @import("../shared/io.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const ui_wake = @import("../shared/ui_wake.zig");
const types = @import("../shared/types.zig");
const progress_graph = @import("../progress/progress_graph.zig");
const rules = @import("rules.zig");
const model = @import("model.zig");
const ledger_mod = @import("ledger.zig");
const store = @import("store.zig");
const roster = @import("roster.zig");

const Allocator = std.mem.Allocator;
const Ledger = ledger_mod.Ledger;

pub const Options = struct {
    /// Null disables persistence; facts still accumulate in memory.
    home_dir: ?[]const u8,
    workspace_root: []const u8,
    /// Maximum wait for a competing progress writer; zero attempts once.
    lock_timeout_ms: u64 = 500,
};

pub const TurnBegin = struct {
    session_id: ?[]const u8 = null,
    turn_id: u64,
    /// A recovery continuation of a paused turn reuses its mission.
    recovery: bool = false,
    /// Checklist step keys already done when the turn began.
    carried_done_keys: []const []const u8 = &.{},
};

pub const Snapshot = struct {
    mission: model.Mission = .{},
    standing: model.Standing = .{},
    main_tool: model.ToolFamily = .none,
    main_activity: model.Text(96) = .{},
    turn_active: bool = false,
    last_outcome: ?types.TurnPresentationOutcome = null,
    generation: u64 = 0,
};

const max_live_calls = 16;
const max_failed_tests = 16;
const max_args_bytes = 64 * 1024;
const cwd_capacity = 256;

const Call = struct {
    id: model.Text(80) = .{},
    family: model.ToolFamily = .none,
    activity: model.Text(96) = .{},
    /// Shell run of a known test runner.
    is_test: bool = false,
    command: model.Text(rules.max_command_bytes) = .{},
    cwd: model.Text(cwd_capacity) = .{},
};

const FailedTest = struct {
    command: model.Text(rules.max_command_bytes) = .{},
    cwd: model.Text(cwd_capacity) = .{},
};

const Live = struct {
    /// A root turn began and has not been superseded.
    started: bool = false,
    finished: bool = false,
    session_id: model.Text(64) = .{},
    turn_id: u64 = 0,
    mission_id: [16]u8 = @splat(0),
    mission: model.Mission = .{},
    calls: [max_live_calls]Call = undefined,
    call_count: u8 = 0,
    failed_tests: [max_failed_tests]FailedTest = undefined,
    failed_test_count: u8 = 0,
    /// Fact keys of the files awarded this mission.
    file_keys: [rules.max_file_awards_per_turn]ledger_mod.FactKey = undefined,
    file_count: u8 = 0,
    plan_generation: u64 = 0,
    checklist_steps: u32 = 0,
    checklist_done: u32 = 0,

    fn active(self: *const Live) bool {
        return self.started and !self.finished;
    }

    /// Only the live mission's own root turn reports into it; a superseded
    /// (for example backgrounded) root turn's late facts are dropped.
    fn owns(self: *const Live, turn_id: u64) bool {
        return self.active() and self.turn_id == turn_id;
    }
};

const State = struct {
    alloc: Allocator,
    home_dir: ?[]u8,
    workspace_root: []u8,
    lock_timeout_ms: u64,
    mutex: std.Io.Mutex = .init,
    /// Serializes store IO (load and flush) and guards `stash`/`merged`.
    io_mutex: std.Io.Mutex = .init,
    generation: std.atomic.Value(u64) = .init(0),

    loaded: bool = false,
    ledger: Ledger = .{},
    pending: Ledger = .{},
    stash: Ledger = .{},
    merged: Ledger = .{},
    recovered_from: model.Text(128) = .{},
    celebrated_ms: ?i64 = null,
    /// Mission for approvals granted while no root turn runs.
    session_mission: [16]u8,
    live: Live = .{},
    carried_arena: std.heap.ArenaAllocator,
    carried_done_keys: []const []const u8 = &.{},
    main_tool: model.ToolFamily = .none,
    main_activity: model.Text(96) = .{},
    last_outcome: ?types.TurnPresentationOutcome = null,

    fn lock(self: *State) void {
        self.mutex.lockUncancelable(io_mod.getIo());
    }

    fn unlock(self: *State) void {
        self.mutex.unlock(io_mod.getIo());
    }

    /// Call after unlocking.
    fn changed(self: *State) void {
        _ = self.generation.fetchAdd(1, .release);
        ui_wake.notify();
    }

    fn markCelebrated(self: *State) void {
        self.celebrated_ms = io_mod.awakeMillis();
    }

    /// Applies one fact to the project ledger and the pending delta.
    fn applyFact(self: *State, mission: [16]u8, kind: rules.FactKind, subject: []const u8, label: []const u8) bool {
        const key = ledger_mod.factKey(mission, kind, subject);
        const level_before = rules.levelFor(self.ledger.xp);
        if (!self.ledger.apply(kind, key, label, io_mod.milliTimestamp())) return false;
        _ = self.pending.apply(kind, key, label, io_mod.milliTimestamp());
        if (rules.levelFor(self.ledger.xp) != level_before) self.markCelebrated();
        if (std.mem.eql(u8, &mission, &self.live.mission_id) and self.live.started) {
            const m = &self.live.mission;
            m.xp +|= rules.xp_table.get(kind);
            switch (kind) {
                .test_fixed => m.tests_fixed +|= 1,
                .stage_cleared => m.stages_cleared +|= 1,
                .file_committed => m.files_committed +|= 1,
                .approval_granted => m.approvals +|= 1,
                .turn_completed => {},
            }
        }
        return true;
    }

    fn noteToolOutcome(self: *State, clean: bool) void {
        self.ledger.noteToolOutcome(clean);
        self.pending.noteToolOutcome(clean);
    }

    fn evaluate(self: *State, turn: ?rules.TurnRecord) void {
        if (self.ledger.evaluate(turn, io_mod.milliTimestamp()) == 0) return;
        for (&self.pending.unlocked, self.ledger.unlocked) |*mine, project| {
            if (mine.* == null) mine.* = project;
        }
        self.markCelebrated();
    }

    fn findCall(self: *State, call_id: []const u8) ?usize {
        const needle = model.Text(80).init(call_id);
        for (self.live.calls[0..self.live.call_count], 0..) |*call, index| {
            if (std.mem.eql(u8, call.id.slice(), needle.slice())) return index;
        }
        return null;
    }

    fn removeCall(self: *State, index: usize) void {
        const live = &self.live;
        std.mem.copyForwards(Call, live.calls[index .. live.call_count - 1], live.calls[index + 1 .. live.call_count]);
        live.call_count -= 1;
        if (live.call_count == 0) {
            self.main_tool = .none;
            self.main_activity = .{};
        } else {
            const latest = &live.calls[live.call_count - 1];
            self.main_tool = latest.family;
            self.main_activity = latest.activity;
        }
    }

    fn failedTestIndex(self: *const State, command: []const u8, cwd: []const u8) ?usize {
        for (self.live.failed_tests[0..self.live.failed_test_count], 0..) |*entry, index| {
            if (std.mem.eql(u8, entry.command.slice(), command) and std.mem.eql(u8, entry.cwd.slice(), cwd)) return index;
        }
        return null;
    }

    fn rememberFailedTest(self: *State, command: []const u8, cwd: []const u8) void {
        if (self.failedTestIndex(command, cwd) != null) return;
        const live = &self.live;
        if (live.failed_test_count == max_failed_tests) {
            std.mem.copyForwards(FailedTest, live.failed_tests[0 .. max_failed_tests - 1], live.failed_tests[1..max_failed_tests]);
            live.failed_test_count -= 1;
        }
        live.failed_tests[live.failed_test_count] = .{ .command = .init(command), .cwd = .init(cwd) };
        live.failed_test_count += 1;
    }

    fn isCarriedDone(self: *const State, key: []const u8) bool {
        for (self.carried_done_keys) |carried| if (std.mem.eql(u8, carried, key)) return true;
        return false;
    }

    /// Reads the project file once, outside the state mutex. Failures are
    /// logged and the project continues from the in-memory ledger.
    fn ensureLoaded(self: *State) void {
        self.io_mutex.lockUncancelable(io_mod.getIo());
        defer self.io_mutex.unlock(io_mod.getIo());
        self.lock();
        const home = self.home_dir orelse {
            self.loaded = true;
            self.unlock();
            return;
        };
        if (self.loaded) {
            self.unlock();
            return;
        }
        self.unlock();

        var result = store.load(self.alloc, home, self.workspace_root) catch |err| {
            telemetry.event(.err, "crew", "load_failed", .{}, "err={s}", .{@errorName(err)});
            self.lock();
            self.loaded = true;
            self.unlock();
            return;
        };
        defer result.deinit(self.alloc);
        self.lock();
        // Facts observed before the load live in `pending`; fold them over disk.
        self.ledger = result.ledger;
        self.ledger.merge(&self.pending);
        self.ledger.streak_reset = false;
        self.ledger.forgotten_count = 0;
        self.loaded = true;
        if (result.recovered_from) |path| {
            self.recovered_from.set(path);
            telemetry.event(.info, "crew", "recovered", .{}, "path_bytes={d}", .{path.len});
        }
        self.unlock();
        self.changed();
    }

    fn flush(self: *State) void {
        const home = self.home_dir orelse return;
        self.io_mutex.lockUncancelable(io_mod.getIo());
        defer self.io_mutex.unlock(io_mod.getIo());
        self.lock();
        if (!self.pending.hasChanges()) {
            self.unlock();
            return;
        }
        self.stash = self.pending;
        self.pending = .{};
        self.unlock();

        var saved = store.save(self.alloc, home, self.workspace_root, &self.stash, &self.merged, self.lock_timeout_ms) catch |err| {
            telemetry.event(.err, "crew", "save_failed", .{}, "err={s}", .{@errorName(err)});
            self.restoreStash();
            return;
        };
        defer saved.deinit(self.alloc);
        if (!saved.written) {
            self.restoreStash();
            return;
        }
        self.lock();
        self.ledger = self.merged;
        self.ledger.merge(&self.pending);
        self.ledger.streak_reset = false;
        self.ledger.forgotten_count = 0;
        self.loaded = true;
        if (saved.recovered_from) |path| {
            self.recovered_from.set(path);
            telemetry.event(.info, "crew", "recovered", .{}, "path_bytes={d}", .{path.len});
        }
        self.unlock();
        self.changed();
    }

    /// Puts unsaved facts back in front of any that arrived meanwhile.
    fn restoreStash(self: *State) void {
        self.lock();
        defer self.unlock();
        self.stash.merge(&self.pending);
        self.pending = self.stash;
    }
};

/// Owns a staged turn until commit or abort. The collector must outlive it.
/// Commit transfers the carried-key arena and cannot allocate or fail.
pub const PreparedTurn = struct {
    state: ?*State = null,
    arena: ?std.heap.ArenaAllocator = null,
    session_id: []const u8 = "",
    turn_id: u64 = 0,
    recovery: bool = false,
    mission_id: [16]u8 = @splat(0),
    carried_done_keys: []const []const u8 = &.{},

    pub fn deinit(self: *PreparedTurn) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    pub fn commit(self: *PreparedTurn) void {
        const state = self.state orelse return;
        self.state = null;
        state.lock();
        const reused = if (self.recovery) state.ledger.findPaused(self.session_id, self.turn_id) else null;
        const previous_arena = state.carried_arena;
        state.carried_arena = self.arena.?;
        self.arena = previous_arena;
        state.carried_done_keys = self.carried_done_keys;
        state.live = .{
            .started = true,
            .session_id = .init(self.session_id),
            .turn_id = self.turn_id,
            .mission_id = reused orelse self.mission_id,
            .mission = .{ .active = true, .started_ms = io_mod.milliTimestamp() },
        };
        state.main_tool = .none;
        state.main_activity = .{};
        state.last_outcome = null;
        state.unlock();
        state.changed();
        self.deinit();
    }
};

pub const Collector = struct {
    state: ?*State = null,

    /// Dupes the option strings; performs no IO.
    pub fn init(alloc: Allocator, options: Options) !Collector {
        const state = try alloc.create(State);
        errdefer alloc.destroy(state);
        const root = try alloc.dupe(u8, options.workspace_root);
        errdefer mem_utils.free(alloc, root);
        const home = if (options.home_dir) |dir| try alloc.dupe(u8, dir) else null;
        state.* = .{
            .alloc = alloc,
            .home_dir = home,
            .workspace_root = root,
            .lock_timeout_ms = options.lock_timeout_ms,
            .session_mission = undefined,
            .carried_arena = .init(alloc),
        };
        io_mod.getIo().random(&state.session_mission);
        return .{ .state = state };
    }

    pub fn deinit(self: *Collector) void {
        const state = self.state orelse return;
        const alloc = state.alloc;
        state.carried_arena.deinit();
        if (state.home_dir) |dir| mem_utils.free(alloc, dir);
        mem_utils.free(alloc, state.workspace_root);
        alloc.destroy(state);
        self.state = null;
    }

    /// Prepare only owns new memory: callers load durable progress before an
    /// admission transaction, never during it. Aborting preserves live facts.
    pub fn prepareBeginTurn(self: *Collector, begin: TurnBegin) !PreparedTurn {
        const state = self.state orelse return .{};
        var prepared: PreparedTurn = .{
            .state = state,
            .arena = std.heap.ArenaAllocator.init(state.alloc),
            .turn_id = begin.turn_id,
            .recovery = begin.recovery,
        };
        errdefer prepared.deinit();
        const alloc = prepared.arena.?.allocator();
        prepared.session_id = try alloc.dupe(u8, begin.session_id orelse "");
        prepared.carried_done_keys = try copyKeys(alloc, begin.carried_done_keys);
        io_mod.getIo().random(&prepared.mission_id);
        return prepared;
    }

    pub fn beginTurn(self: *Collector, begin: TurnBegin) !void {
        self.ensureLoaded();
        var prepared = try self.prepareBeginTurn(begin);
        defer prepared.deinit();
        prepared.commit();
    }

    pub fn toolStarted(self: *Collector, turn_id: u64, call_id: []const u8, tool_name: []const u8, activity_kind: types.ToolActivityKind, arguments_json: ?[]const u8) void {
        const state = self.state orelse return;
        var call: Call = .{ .id = .init(call_id), .family = roster.familyFor(activity_kind, tool_name) };
        describeCall(state.alloc, &call, tool_name, activity_kind, arguments_json);
        state.lock();
        if (!state.live.owns(turn_id)) {
            state.unlock();
            return;
        }
        const live = &state.live;
        if (state.findCall(call_id)) |index| state.removeCall(index);
        if (live.call_count == max_live_calls) state.removeCall(0);
        live.calls[live.call_count] = call;
        live.call_count += 1;
        state.main_tool = call.family;
        state.main_activity = call.activity;
        state.unlock();
        state.changed();
    }

    pub fn toolFinished(self: *Collector, turn_id: u64, call_id: []const u8, outcome: types.ToolOutcomeKind, command_exit_code: ?i64) void {
        const state = self.state orelse return;
        state.lock();
        if (!state.live.owns(turn_id)) {
            state.unlock();
            return;
        }
        const index = state.findCall(call_id);
        const call: ?Call = if (index) |i| state.live.calls[i] else null;
        if (index) |i| state.removeCall(i);
        if (outcome == .deferred) {
            state.unlock();
            state.changed();
            return;
        }
        const mission = &state.live.mission;
        mission.tool_calls +|= 1;
        const nonzero_exit = if (command_exit_code) |code| code != 0 else false;
        const failed = outcome != .completed or nonzero_exit;
        if (failed) mission.failed_tools +|= 1;
        state.noteToolOutcome(outcome == .completed and !nonzero_exit);

        if (call) |*finished| if (finished.is_test) if (command_exit_code) |code| {
            const command = finished.command.slice();
            const cwd = finished.cwd.slice();
            if (code != 0) {
                state.rememberFailedTest(command, cwd);
            } else if (outcome == .completed and state.failedTestIndex(command, cwd) != null) {
                var subject_buf: [rules.max_command_bytes + 1 + cwd_capacity]u8 = undefined;
                const subject = std.fmt.bufPrint(&subject_buf, "{s}\x00{s}", .{ command, cwd }) catch unreachable;
                _ = state.applyFact(state.live.mission_id, .test_fixed, subject, command);
            }
        };
        state.evaluate(null);
        state.unlock();
        state.changed();
    }

    /// `raw_path` is workspace-relative.
    pub fn fileCommitted(self: *Collector, turn_id: u64, raw_path: []const u8) void {
        const state = self.state orelse return;
        var path = raw_path;
        while (std.mem.startsWith(u8, path, "./")) path = path[2..];
        if (path.len == 0) return;
        state.lock();
        const live = &state.live;
        if (!live.owns(turn_id)) {
            state.unlock();
            return;
        }
        const key = ledger_mod.factKey(live.mission_id, .file_committed, path);
        for (live.file_keys[0..live.file_count]) |seen| {
            if (std.mem.eql(u8, &seen, &key)) {
                state.unlock();
                return;
            }
        }
        if (live.file_count == rules.max_file_awards_per_turn) {
            state.unlock();
            return;
        }
        live.file_keys[live.file_count] = key;
        live.file_count += 1;
        const awarded = state.applyFact(live.mission_id, .file_committed, path, path);
        if (awarded) state.evaluate(null);
        state.unlock();
        if (awarded) state.changed();
    }

    /// Once per mission; later calls are no-ops.
    pub fn finishTurn(self: *Collector, turn_id: u64, outcome: types.TurnPresentationOutcome) void {
        const state = self.state orelse return;
        state.lock();
        const live = &state.live;
        if (!live.owns(turn_id)) {
            state.unlock();
            return;
        }
        live.finished = true;
        live.mission.active = false;
        live.call_count = 0;
        state.main_tool = .none;
        state.main_activity = .{};
        state.last_outcome = outcome;
        const session_id = live.session_id.slice();
        switch (outcome) {
            .completed => {
                _ = state.applyFact(live.mission_id, .turn_completed, "", "");
                state.evaluate(.{
                    .tool_calls = live.mission.tool_calls,
                    .failed_tools = live.mission.failed_tools,
                    .checklist_steps = live.checklist_steps,
                    .checklist_done = live.checklist_done,
                });
            },
            .paused => {
                state.ledger.rememberPaused(session_id, live.turn_id, live.mission_id);
                state.pending.rememberPaused(session_id, live.turn_id, live.mission_id);
            },
            .failed, .interrupted => {},
        }
        if (outcome != .paused and state.ledger.findPaused(session_id, live.turn_id) != null) {
            state.ledger.forgetPaused(session_id, live.turn_id);
            state.pending.forgetPaused(session_id, live.turn_id);
        }
        state.unlock();
        state.changed();
    }

    /// A root moved to the background no longer owns the foreground mission.
    /// Detachment is not a terminal outcome and must not award completion XP.
    pub fn detachTurn(self: *Collector, turn_id: u64) void {
        const state = self.state orelse return;
        state.lock();
        if (!state.live.owns(turn_id)) {
            state.unlock();
            return;
        }
        state.live.finished = true;
        state.live.mission.active = false;
        state.live.call_count = 0;
        state.main_tool = .none;
        state.main_activity = .{};
        state.last_outcome = null;
        state.unlock();
        state.changed();
    }

    /// Persists the pending delta (IO). Worker thread or shutdown only.
    /// Errors are logged and the delta is kept for the next flush.
    pub fn flush(self: *Collector) void {
        const state = self.state orelse return;
        state.flush();
    }

    pub fn approvalGranted(self: *Collector, request_id: u64, label: []const u8) void {
        const state = self.state orelse return;
        var subject_buf: [20]u8 = undefined;
        const subject = std.fmt.bufPrint(&subject_buf, "{d}", .{request_id}) catch unreachable;
        state.lock();
        const mission = if (state.live.active()) state.live.mission_id else state.session_mission;
        const awarded = state.applyFact(mission, .approval_granted, subject, label);
        if (awarded) state.evaluate(null);
        state.unlock();
        if (awarded) state.changed();
    }

    pub fn observePlan(self: *Collector, plan: *const progress_graph.Snapshot) void {
        const state = self.state orelse return;
        state.lock();
        const live = &state.live;
        if (!live.started or plan.turn_id != live.turn_id or plan.generation == live.plan_generation) {
            state.unlock();
            return;
        }
        live.plan_generation = plan.generation;
        const mission = &live.mission;
        mission.goal = .{};
        mission.stage_count = 0;
        var steps: u32 = 0;
        var done: u32 = 0;
        const nodes = plan.items();
        for (nodes) |*node| {
            if (node.kind != .intent) continue;
            steps += 1;
            if (node.state == .done) done += 1;
            if (mission.stage_count < model.max_stages) {
                mission.stages[mission.stage_count] = .{ .key = .init(node.key()), .label = .init(node.label()), .state = stageState(node) };
                mission.stage_count += 1;
            }
            if (node.state == .done and !state.isCarriedDone(node.key())) {
                _ = state.applyFact(live.mission_id, .stage_cleared, node.key(), node.label());
            }
        }
        if (steps != 0 and nodes[0].kind == .turn) mission.goal.set(nodes[0].label());
        live.checklist_steps = steps;
        live.checklist_done = done;
        state.evaluate(null);
        state.unlock();
        state.changed();
    }

    /// No IO; copies under the mutex.
    pub fn snapshot(self: *Collector, out: *Snapshot) void {
        const state = self.state orelse {
            out.* = .{};
            return;
        };
        state.lock();
        defer state.unlock();
        out.mission = state.live.mission;
        out.standing = .{ .recovered_from = state.recovered_from, .celebrated_ms = state.celebrated_ms };
        state.ledger.standing(&out.standing);
        out.main_tool = state.main_tool;
        out.main_activity = state.main_activity;
        out.turn_active = state.live.active();
        out.last_outcome = state.last_outcome;
        out.generation = state.generation.load(.acquire);
    }

    pub fn generation(self: *const Collector) u64 {
        const state = self.state orelse return 0;
        return state.generation.load(.acquire);
    }

    /// Loads the project file if not yet loaded (IO); for opening the view
    /// and `/crew --json`.
    pub fn ensureLoaded(self: *Collector) void {
        const state = self.state orelse return;
        state.ensureLoaded();
    }
};

fn copyKeys(arena: Allocator, keys: []const []const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, keys.len);
    for (out, keys) |*dest, key| dest.* = try arena.dupe(u8, key);
    return out;
}

fn stageState(node: *const progress_graph.Node) model.StageState {
    return switch (node.state) {
        .done => .cleared,
        .failed => .blocked,
        .active => .in_progress,
        .queued => if (node.readiness == .blocked) .blocked else .pending,
    };
}

/// Fills activity text and, for shell runs, the test-command identity.
fn describeCall(alloc: Allocator, call: *Call, tool_name: []const u8, activity_kind: types.ToolActivityKind, arguments_json: ?[]const u8) void {
    call.activity.set(tool_name);
    const json = arguments_json orelse return;
    if (json.len == 0 or json.len > max_args_bytes) return;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(arena_state);
    const arena = arena_state.allocator();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch |err| {
        telemetry.log(.warn, "crew", .{}, "activity arguments parse failed bytes={d} err={s}", .{ json.len, @errorName(err) });
        return;
    };
    if (parsed != .object) return;
    var args = parsed.object;
    if (args.get("request")) |request| {
        if (request == .object) args = request.object;
    }

    var target: []const u8 = "";
    for ([_][]const u8{ "command", "path", "file_path", "pattern", "url", "query" }) |field| {
        const value = args.get(field) orelse continue;
        if (value != .string) continue;
        target = value.string;
        break;
    }
    var activity_buf: [96]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&activity_buf);
    writer.print("{s} {s}", .{ tool_name, target }) catch {};
    if (target.len != 0) call.activity.set(writer.buffered());

    if (!std.mem.eql(u8, tool_name, "shell") or activity_kind != .command) return;
    if (args.get("action")) |action| {
        if (action != .string or !std.mem.eql(u8, action.string, "run")) return;
    }
    const command_value = args.get("command") orelse return;
    if (command_value != .string) return;
    var command_buf: [rules.max_command_bytes]u8 = undefined;
    const command = rules.normalizeCommand(&command_buf, command_value.string) orelse return;
    if (!rules.isTestCommand(command)) return;
    const cwd: []const u8 = if (args.get("cwd")) |value| (if (value == .string) value.string else "") else "";
    if (cwd.len > cwd_capacity) return;
    call.is_test = true;
    call.command.set(command);
    call.cwd.set(cwd);
}

const testing = std.testing;

fn shellArgs(buf: []u8, command: []const u8, cwd: ?[]const u8) []const u8 {
    if (cwd) |dir| return std.fmt.bufPrint(buf, "{{\"request\":{{\"action\":\"run\",\"command\":\"{s}\",\"cwd\":\"{s}\"}}}}", .{ command, dir }) catch unreachable;
    return std.fmt.bufPrint(buf, "{{\"request\":{{\"action\":\"run\",\"command\":\"{s}\"}}}}", .{command}) catch unreachable;
}

const Harness = struct {
    collector: Collector,
    next_call: u32 = 0,

    fn init() !Harness {
        return .{ .collector = try .init(testing.allocator, .{ .home_dir = null, .workspace_root = "/w/repo" }) };
    }

    fn deinit(self: *Harness) void {
        self.collector.deinit();
    }

    fn begin(self: *Harness, turn_id: u64) !void {
        try self.collector.beginTurn(.{ .session_id = "s1", .turn_id = turn_id });
    }

    /// The live mission's root turn: facts the test reports belong to it.
    fn live(self: *const Harness) u64 {
        return self.collector.state.?.live.turn_id;
    }

    fn shell(self: *Harness, command: []const u8, cwd: ?[]const u8, outcome: types.ToolOutcomeKind, exit: ?i64) void {
        var id_buf: [16]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "c{d}", .{self.next_call}) catch unreachable;
        self.next_call += 1;
        var args_buf: [512]u8 = undefined;
        self.collector.toolStarted(self.live(), id, "shell", .command, shellArgs(&args_buf, command, cwd));
        self.collector.toolFinished(self.live(), id, outcome, exit);
    }

    fn tool(self: *Harness, outcome: types.ToolOutcomeKind) void {
        var id_buf: [16]u8 = undefined;
        const id = std.fmt.bufPrint(&id_buf, "r{d}", .{self.next_call}) catch unreachable;
        self.next_call += 1;
        self.collector.toolStarted(self.live(), id, "read_file", .read, "{\"path\":\"a.zig\"}");
        self.collector.toolFinished(self.live(), id, outcome, null);
    }

    fn snap(self: *Harness) Snapshot {
        var out: Snapshot = .{};
        self.collector.snapshot(&out);
        return out;
    }
};

const PlanStep = struct { key: []const u8, label: []const u8, state: progress_graph.NodeState, readiness: ?progress_graph.Readiness = null };

fn makePlan(snapshot_out: *progress_graph.Snapshot, generation: u64, turn_id: u64, goal: []const u8, steps: []const PlanStep) !void {
    snapshot_out.deinit(testing.allocator);
    snapshot_out.* = .{ .generation = generation, .turn_id = turn_id, .plan_status = .ready };
    var root: progress_graph.Node = .{ .kind = .turn, .state = .active, .depth = 0, .started_ms = 0 };
    @memcpy(root.label_buf[0..goal.len], goal);
    root.label_len = @intCast(goal.len);
    try snapshot_out.append(testing.allocator, root);
    for (steps) |step| {
        var node: progress_graph.Node = .{ .kind = .intent, .state = step.state, .depth = 1, .parent = 0, .started_ms = 0, .readiness = step.readiness };
        @memcpy(node.label_buf[0..step.label.len], step.label);
        node.label_len = @intCast(step.label.len);
        @memcpy(node.key_buf[0..step.key.len], step.key);
        node.key_len = @intCast(step.key.len);
        try snapshot_out.append(testing.allocator, node);
    }
}

test "failed then passed test awards once" {
    var h = try Harness.init();
    defer h.deinit();
    try h.begin(1);
    h.shell("make test", null, .failed, 2);
    try testing.expectEqual(@as(u64, 0), h.snap().standing.xp);
    h.shell("make   test", null, .completed, 0);
    var snap = h.snap();
    try testing.expectEqual(@as(u64, 50), snap.standing.xp);
    try testing.expectEqual(@as(u64, 1), snap.standing.counters.tests_fixed);
    try testing.expectEqualStrings("make test", snap.standing.awards[0].label.slice());
    try testing.expect(snap.standing.unlocked[@intFromEnum(rules.AchievementId.first_green)] != null);
    try testing.expectEqual(@as(u32, 1), snap.mission.tests_fixed);
    try testing.expectEqual(@as(u32, 50), snap.mission.xp);
    h.shell("make test", null, .failed, 1);
    h.shell("make test", null, .completed, 0);
    snap = h.snap();
    try testing.expectEqual(@as(u64, 50), snap.standing.xp);
    try testing.expectEqual(@as(u32, 4), snap.mission.tool_calls);
    try testing.expectEqual(@as(u32, 2), snap.mission.failed_tools);
}

test "pass without earlier failure, other cwd, non-test, other turn award nothing" {
    var h = try Harness.init();
    defer h.deinit();
    try h.begin(1);
    h.shell("make test", null, .completed, 0);
    h.shell("cargo test", "pkg", .failed, 101);
    h.shell("cargo test", "other", .completed, 0);
    h.shell("cargo test", null, .completed, 0);
    h.shell("make build", null, .failed, 2);
    h.shell("make build", null, .completed, 0);
    h.shell("zig build test", null, .failed, 1);
    h.collector.finishTurn(h.live(), .failed);
    try h.begin(2);
    h.shell("zig build test", null, .completed, 0);
    try testing.expectEqual(@as(u64, 0), h.snap().standing.counters.tests_fixed);
}

test "null exit code never counts as pass or fail" {
    var h = try Harness.init();
    defer h.deinit();
    try h.begin(1);
    h.shell("make test", null, .failed, null);
    h.shell("make test", null, .completed, 0);
    try testing.expectEqual(@as(u64, 0), h.snap().standing.xp);
    h.shell("npm test", null, .failed, 1);
    h.shell("npm test", null, .completed, null);
    try testing.expectEqual(@as(u64, 0), h.snap().standing.xp);
    h.shell("npm test", null, .completed, 0);
    try testing.expectEqual(@as(u64, 50), h.snap().standing.xp);
}

test "approval awards once per request" {
    var h = try Harness.init();
    defer h.deinit();
    h.collector.approvalGranted(4, "shell make test");
    h.collector.approvalGranted(4, "shell make test");
    try testing.expectEqual(@as(u64, 5), h.snap().standing.xp);
    try h.begin(1);
    h.collector.approvalGranted(5, "write_file a");
    h.collector.approvalGranted(5, "write_file a");
    const snap = h.snap();
    try testing.expectEqual(@as(u64, 10), snap.standing.xp);
    try testing.expectEqual(@as(u64, 2), snap.standing.counters.approvals_granted);
    try testing.expectEqual(@as(u32, 1), snap.mission.approvals);
}

test "file commits are distinct and capped per turn" {
    var h = try Harness.init();
    defer h.deinit();
    h.collector.fileCommitted(h.live(), "outside-turn.zig");
    try h.begin(1);
    var buf: [32]u8 = undefined;
    for (0..12) |n| h.collector.fileCommitted(h.live(), std.fmt.bufPrint(&buf, "src/f{d}.zig", .{n}) catch unreachable);
    h.collector.fileCommitted(h.live(), "./src/f0.zig");
    var snap = h.snap();
    try testing.expectEqual(@as(u64, 10), snap.standing.counters.files_committed);
    try testing.expectEqual(@as(u64, 20), snap.standing.xp);
    try testing.expectEqual(@as(u32, 10), snap.mission.files_committed);
    h.collector.finishTurn(h.live(), .failed);
    try h.begin(2);
    h.collector.fileCommitted(h.live(), "src/f0.zig");
    h.collector.fileCommitted(h.live(), "src/f0.zig");
    snap = h.snap();
    try testing.expectEqual(@as(u64, 11), snap.standing.counters.files_committed);
}

test "a superseded root turn's late facts never touch the live mission" {
    var h = try Harness.init();
    defer h.deinit();
    // Turn 1 moves to the background when turn 2 starts its mission.
    try h.begin(1);
    try h.begin(2);
    var args_buf: [256]u8 = undefined;
    h.collector.toolStarted(1, "late", "shell", .command, shellArgs(&args_buf, "make test", null));
    h.collector.toolFinished(1, "late", .failed, 2);
    h.collector.fileCommitted(1, "src/late.zig");
    h.collector.finishTurn(1, .completed);
    var snap = h.snap();
    try testing.expect(snap.turn_active);
    try testing.expectEqual(model.ToolFamily.none, snap.main_tool);
    try testing.expectEqual(@as(u32, 0), snap.mission.tool_calls);
    try testing.expectEqual(@as(u64, 0), snap.standing.xp);
    h.collector.finishTurn(2, .completed);
    snap = h.snap();
    try testing.expect(!snap.turn_active);
    try testing.expectEqual(@as(u64, 1), snap.standing.counters.turns_completed);
}

test "stages: carried done skipped, flip done-active-done awards once, mission view" {
    var h = try Harness.init();
    defer h.deinit();
    var plan: progress_graph.Snapshot = .{};
    defer plan.deinit(testing.allocator);
    const carried = [_][]const u8{"old"};
    try h.collector.beginTurn(.{ .session_id = "s1", .turn_id = 3, .carried_done_keys = &carried });

    try makePlan(&plan, 1, 99, "other turn", &.{.{ .key = "a", .label = "A", .state = .done }});
    h.collector.observePlan(&plan);
    try testing.expectEqual(@as(u64, 0), h.snap().standing.xp);

    try makePlan(&plan, 2, 3, "Fix parser crash", &.{
        .{ .key = "old", .label = "Old", .state = .done },
        .{ .key = "a", .label = "Locate", .state = .done },
        .{ .key = "b", .label = "Patch", .state = .active },
        .{ .key = "c", .label = "Tests", .state = .queued, .readiness = .blocked },
        .{ .key = "d", .label = "Docs", .state = .failed },
        .{ .key = "e", .label = "Ship", .state = .queued, .readiness = .ready },
    });
    h.collector.observePlan(&plan);
    var snap = h.snap();
    try testing.expectEqual(@as(u64, 15), snap.standing.xp);
    try testing.expectEqualStrings("Fix parser crash", snap.mission.goal.slice());
    try testing.expectEqual(@as(u8, 6), snap.mission.stage_count);
    const expected = [_]model.StageState{ .cleared, .cleared, .in_progress, .blocked, .blocked, .pending };
    for (expected, snap.mission.stageSlice()) |state, stage| try testing.expectEqual(state, stage.state);
    try testing.expectEqualStrings("Locate", snap.standing.awards[0].label.slice());

    try makePlan(&plan, 3, 3, "Fix parser crash", &.{.{ .key = "a", .label = "Locate", .state = .active }});
    h.collector.observePlan(&plan);
    try makePlan(&plan, 4, 3, "Fix parser crash", &.{.{ .key = "a", .label = "Locate", .state = .done }});
    h.collector.observePlan(&plan);
    h.collector.observePlan(&plan);
    snap = h.snap();
    try testing.expectEqual(@as(u64, 15), snap.standing.xp);
    try testing.expectEqual(@as(u32, 1), snap.mission.stages_cleared);
}

test "paused turn continued by recovery awards turn_completed once and keeps stage keys" {
    var h = try Harness.init();
    defer h.deinit();
    var plan: progress_graph.Snapshot = .{};
    defer plan.deinit(testing.allocator);
    try h.begin(7);
    try makePlan(&plan, 1, 7, "Goal", &.{.{ .key = "a", .label = "A", .state = .done }});
    h.collector.observePlan(&plan);
    h.collector.finishTurn(h.live(), .paused);
    try testing.expectEqual(@as(u64, 15), h.snap().standing.xp);
    try testing.expectEqual(types.TurnPresentationOutcome.paused, h.snap().last_outcome.?);

    try h.collector.beginTurn(.{ .session_id = "s1", .turn_id = 7, .recovery = true });
    try makePlan(&plan, 2, 7, "Goal", &.{.{ .key = "a", .label = "A", .state = .done }});
    h.collector.observePlan(&plan);
    h.collector.finishTurn(h.live(), .completed);
    h.collector.finishTurn(h.live(), .completed);
    var snap = h.snap();
    try testing.expectEqual(@as(u64, 25), snap.standing.xp);
    try testing.expectEqual(@as(u64, 1), snap.standing.counters.turns_completed);
    try testing.expect(!snap.turn_active);

    // The paused entry is gone; a second recovery gets a fresh mission.
    try h.collector.beginTurn(.{ .session_id = "s1", .turn_id = 7, .recovery = true });
    h.collector.finishTurn(h.live(), .completed);
    snap = h.snap();
    try testing.expectEqual(@as(u64, 2), snap.standing.counters.turns_completed);

    // Without recovery a new mission awards again.
    try h.begin(8);
    h.collector.finishTurn(h.live(), .completed);
    try testing.expectEqual(@as(u64, 3), h.snap().standing.counters.turns_completed);
}

test "streak, steady hands, flawless, full clear and promotion unlock once" {
    var h = try Harness.init();
    defer h.deinit();
    const id = struct {
        fn of(a: rules.AchievementId) usize {
            return @intFromEnum(a);
        }
    }.of;
    try h.begin(1);
    for (0..9) |_| h.tool(.completed);
    try testing.expect(h.snap().standing.unlocked[id(.steady_hands)] == null);
    h.tool(.denied);
    try testing.expectEqual(@as(u32, 0), h.snap().standing.streak);
    for (0..10) |_| h.tool(.completed);
    var snap = h.snap();
    const steady = snap.standing.unlocked[id(.steady_hands)] orelse return error.TestExpectedUnlock;
    try testing.expect(snap.standing.celebrated_ms != null);
    h.collector.finishTurn(h.live(), .completed);
    // One failure in this turn: not flawless.
    try testing.expect(h.snap().standing.unlocked[id(.flawless)] == null);

    var plan: progress_graph.Snapshot = .{};
    defer plan.deinit(testing.allocator);
    try h.begin(2);
    for (0..3) |_| h.tool(.completed);
    try makePlan(&plan, 1, 2, "G", &.{
        .{ .key = "a", .label = "A", .state = .done },
        .{ .key = "b", .label = "B", .state = .done },
        .{ .key = "c", .label = "C", .state = .done },
    });
    h.collector.observePlan(&plan);
    h.collector.finishTurn(h.live(), .completed);
    snap = h.snap();
    const flawless = snap.standing.unlocked[id(.flawless)] orelse return error.TestExpectedUnlock;
    const full_clear = snap.standing.unlocked[id(.full_clear)] orelse return error.TestExpectedUnlock;
    try testing.expectEqual(steady, snap.standing.unlocked[id(.steady_hands)].?);

    try h.begin(3);
    var buf: [32]u8 = undefined;
    for (0..14) |n| {
        const command = std.fmt.bufPrint(&buf, "make test T{d}", .{n}) catch unreachable;
        h.shell(command, null, .failed, 1);
        h.shell(command, null, .completed, 0);
    }
    snap = h.snap();
    try testing.expect(snap.standing.xp >= 700);
    const promotion = snap.standing.unlocked[id(.promotion)] orelse return error.TestExpectedUnlock;
    try testing.expect(snap.standing.unlocked[id(.bug_squasher)] != null);
    for (0..3) |_| h.tool(.completed);
    h.collector.finishTurn(h.live(), .completed);
    snap = h.snap();
    try testing.expectEqual(flawless, snap.standing.unlocked[id(.flawless)].?);
    try testing.expectEqual(full_clear, snap.standing.unlocked[id(.full_clear)].?);
    try testing.expectEqual(promotion, snap.standing.unlocked[id(.promotion)].?);
}

test "flush persists across collectors and resumes a paused mission after restart" {
    try test_tier.requireSlow();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home);

    var plan: progress_graph.Snapshot = .{};
    defer plan.deinit(testing.allocator);
    {
        var first: Collector = try .init(testing.allocator, .{ .home_dir = home, .workspace_root = "/w/repo/" });
        defer first.deinit();
        try first.beginTurn(.{ .session_id = "s1", .turn_id = 4 });
        try makePlan(&plan, 1, 4, "G", &.{.{ .key = "a", .label = "A", .state = .done }});
        first.observePlan(&plan);
        first.finishTurn(4, .paused);
        first.flush();
        first.approvalGranted(1, "shell");
        first.flush();
    }
    var second: Collector = try .init(testing.allocator, .{ .home_dir = home, .workspace_root = "/w/repo" });
    defer second.deinit();
    second.ensureLoaded();
    var out: Snapshot = .{};
    second.snapshot(&out);
    try testing.expectEqual(@as(u64, 20), out.standing.xp);
    try second.beginTurn(.{ .session_id = "s1", .turn_id = 4, .recovery = true });
    second.observePlan(&plan);
    second.finishTurn(4, .completed);
    second.flush();
    second.snapshot(&out);
    try testing.expectEqual(@as(u64, 30), out.standing.xp);
    try testing.expectEqual(@as(u64, 1), out.standing.counters.stages_cleared);

    var loaded = try store.load(testing.allocator, home, "/w/repo");
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 30), loaded.ledger.xp);
    try testing.expect(loaded.ledger.findPaused("s1", 4) == null);
}

test "flush keeps pending facts while the lock is busy" {
    if (comptime @import("builtin").os.tag == .windows or @import("builtin").os.tag == .wasi) return test_tier.skip(.platform_unsupported, "advisory lock contention requires POSIX locks");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(testing.allocator, tmp.dir, ".");
    defer testing.allocator.free(home);
    var collector: Collector = try .init(testing.allocator, .{ .home_dir = home, .workspace_root = "/w/repo", .lock_timeout_ms = 0 });
    defer collector.deinit();
    collector.approvalGranted(1, "a");
    collector.flush();

    var profile = try tmp.dir.openDir(io_mod.getIo(), ".reirin", .{ .iterate = true });
    defer profile.close(io_mod.getIo());
    var crew = try io_mod.openOrCreateVerifiedPrivateDirFromDir(profile, "crew");
    defer crew.close();
    var lock_name = store.fileName("/w/repo");
    @memcpy(lock_name[64..], ".lock");
    {
        var held = try io_mod.acquireTimedAdvisoryLock(&crew, &lock_name, 0);
        defer held.release();
        collector.approvalGranted(2, "b");
        collector.flush();
    }
    var loaded = try store.load(testing.allocator, home, "/w/repo");
    try testing.expectEqual(@as(u64, 5), loaded.ledger.xp);
    loaded.deinit(testing.allocator);
    collector.flush();
    loaded = try store.load(testing.allocator, home, "/w/repo");
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 10), loaded.ledger.xp);
    var out: Snapshot = .{};
    collector.snapshot(&out);
    try testing.expectEqual(@as(u64, 10), out.standing.xp);
}

test "detached roots stop owning foreground facts without claiming an outcome" {
    var collector = try Collector.init(std.testing.allocator, .{ .home_dir = null, .workspace_root = "/workspace" });
    defer collector.deinit();
    try collector.beginTurn(.{ .turn_id = 41 });
    collector.toolStarted(41, "read", "read_file", .read, null);
    collector.detachTurn(41);
    collector.toolFinished(41, "read", .completed, null);
    collector.fileCommitted(41, "late.zig");
    collector.finishTurn(41, .completed);
    var snapshot: Snapshot = .{};
    collector.snapshot(&snapshot);
    try std.testing.expect(!snapshot.turn_active);
    try std.testing.expect(!snapshot.mission.active);
    try std.testing.expectEqual(model.ToolFamily.none, snapshot.main_tool);
    try std.testing.expect(snapshot.last_outcome == null);
    try std.testing.expectEqual(@as(u64, 0), snapshot.standing.xp);
    try std.testing.expectEqual(@as(u32, 0), snapshot.mission.tool_calls);
}

test "prepared crew turn abort and allocation failure preserve the live mission and carried keys" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var collector = try Collector.init(failing.allocator(), .{ .home_dir = null, .workspace_root = "/workspace" });
    defer collector.deinit();
    try collector.beginTurn(.{ .session_id = "original-session", .turn_id = 1, .carried_done_keys = &.{"keep"} });
    collector.toolStarted(1, "read", "read_file", .read, null);
    var before: Snapshot = .{};
    collector.snapshot(&before);
    const outstanding = failing.allocated_bytes - failing.freed_bytes;
    var aborted = try collector.prepareBeginTurn(.{ .session_id = "replacement-session", .turn_id = 2, .carried_done_keys = &.{"replace"} });
    var during: Snapshot = .{};
    collector.snapshot(&during);
    try testing.expectEqual(before.generation, during.generation);
    try testing.expectEqual(before.mission.started_ms, during.mission.started_ms);
    try testing.expectEqual(before.main_tool, during.main_tool);
    try testing.expectEqualStrings(before.main_activity.slice(), during.main_activity.slice());
    aborted.deinit();
    aborted.deinit();
    try testing.expectEqual(outstanding, failing.allocated_bytes - failing.freed_bytes);
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectError(error.OutOfMemory, collector.prepareBeginTurn(.{ .turn_id = 3, .carried_done_keys = &.{"must-not-replace"} }));
    var after: Snapshot = .{};
    collector.snapshot(&after);
    try testing.expectEqual(before.generation, after.generation);
    try testing.expectEqual(before.mission.started_ms, after.mission.started_ms);
    try testing.expectEqual(before.main_tool, after.main_tool);
    try testing.expectEqualStrings(before.main_activity.slice(), after.main_activity.slice());
    try testing.expectEqual(outstanding, failing.allocated_bytes - failing.freed_bytes);
    var plan: progress_graph.Snapshot = .{};
    defer plan.deinit(testing.allocator);
    try makePlan(&plan, 1, 1, "Original mission", &.{.{ .key = "keep", .label = "Already done", .state = .done }});
    collector.observePlan(&plan);
    collector.snapshot(&after);
    try testing.expect(after.turn_active);
    try testing.expectEqual(@as(u64, 0), after.standing.xp);
}

test "prepared crew turn commit owns inputs allocates nothing and can be deinitialized twice" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var collector = try Collector.init(failing.allocator(), .{ .home_dir = null, .workspace_root = "/workspace" });
    defer collector.deinit();
    try collector.beginTurn(.{ .turn_id = 1, .carried_done_keys = &.{"old"} });
    collector.toolStarted(1, "read", "read_file", .read, null);
    var carried = "carried-stage".*;
    var prepared = try collector.prepareBeginTurn(.{ .session_id = "prepared-session", .turn_id = 2, .carried_done_keys = &.{&carried} });
    defer prepared.deinit();
    carried[0] = 'x';
    const generation = collector.generation();
    const allocations = failing.alloc_index;
    const resizes = failing.resize_index;
    failing.fail_index = allocations;
    failing.resize_fail_index = resizes;
    prepared.commit();
    prepared.commit();
    prepared.deinit();
    try testing.expectEqual(allocations, failing.alloc_index);
    try testing.expectEqual(resizes, failing.resize_index);
    try testing.expect(!failing.has_induced_failure);
    try testing.expectEqual(generation + 1, collector.generation());
    var snapshot: Snapshot = .{};
    collector.snapshot(&snapshot);
    try testing.expect(snapshot.turn_active);
    try testing.expectEqual(model.ToolFamily.none, snapshot.main_tool);
    try testing.expectEqualStrings("", snapshot.main_activity.slice());
    collector.finishTurn(1, .completed);
    try testing.expectEqual(generation + 1, collector.generation());
    var plan: progress_graph.Snapshot = .{};
    defer plan.deinit(testing.allocator);
    try makePlan(&plan, 1, 2, "Prepared mission", &.{.{ .key = "carried-stage", .label = "Already done", .state = .done }});
    collector.observePlan(&plan);
    collector.snapshot(&snapshot);
    try testing.expectEqual(@as(u64, 0), snapshot.standing.xp);
}

test "prepared crew turn frees every partially copied carried key" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: Allocator) !void {
            var collector = try Collector.init(alloc, .{ .home_dir = null, .workspace_root = "/workspace" });
            defer collector.deinit();
            collector.ensureLoaded();
            const keys = [_][]const u8{ "small", &(@as([8192]u8, @splat('a'))), &(@as([8192]u8, @splat('b'))) };
            const before = collector.generation();
            var prepared = try collector.prepareBeginTurn(.{ .session_id = "prepared-session", .turn_id = 9, .carried_done_keys = &keys });
            defer prepared.deinit();
            try testing.expectEqual(before, collector.generation());
            prepared.commit();
        }
    }.run, .{});
}
