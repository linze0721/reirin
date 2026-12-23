//! Session-owned planner and foreground lifecycle effects.
//! Cancellation never joins on the command or admission path.
const std = @import("std");
const io_mod = @import("../../shared/io.zig");
const types = @import("../../shared/types.zig");
const observation = @import("../../agent/root_observation.zig");
const planner_mod = @import("../../progress/intent_planner.zig");
const progress = @import("../../progress/progress_graph.zig");
const usage_report = @import("../../session/usage_report.zig");
const background = @import("../background.zig");
const roster = @import("../../crew/roster.zig");
const hooks = @import("../../hooks/hooks.zig");
const herdr_mod = @import("../../../builtins/hooks/herdr.zig");
const Allocator = std.mem.Allocator;

pub const SideInputs = struct {
    planner: roster.SideInput = .{},
};

pub const Service = struct {
    alloc: ?Allocator = null,
    mutex: std.Io.Mutex = .init,
    stopped: bool = false,
    planner_enabled: bool = false,
    planner: planner_mod.Planner = .{},
    bus: observation.Bus = .{},
    foreground: ?*background.Root = null,
    wake_runtime: std.atomic.Value(?*background.Runtime) = .init(null),
    herdr: herdr_mod.Client = .{},

    pub fn configure(self: *Service, alloc: Allocator) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stopped) return;
        if (self.alloc == null) {
            self.alloc = alloc;
            self.planner = planner_mod.Planner.init(alloc);
            self.planner.wake_observer = .{ .ctx = self, .notify_fn = wakeService };
            self.herdr.initFromEnv(alloc);
        }
    }

    pub fn registerLifecycle(self: *Service, runtime: *hooks.Runtime) !void {
        try runtime.registerPostTurnEnd(.{ .name = "reirin.herdr.turn_end", .ctx = self, .run = postTurnEnd });
        try runtime.registerAttentionRequired(.{ .name = "reirin.herdr.attention_required", .ctx = self, .run = attentionRequired });
    }

    pub fn startSession(self: *Service, session_id: []const u8) void {
        self.herdr.reportSession(session_id);
        self.herdr.reportState(.idle, null);
        self.herdr.announce();
    }

    pub fn setPlannerEnabled(self: *Service, enabled: bool) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.planner_enabled = enabled;
        if (!enabled) if (self.foreground) |root| self.planner.backgroundTurn(root.owner.id);
    }

    /// Admission selects the foreground before this call. A root that lost that
    /// race cannot replace the newer root's planner or observation route.
    pub fn begin(self: *Service, root: *background.Root, config: planner_mod.TurnConfig, image_count: u32) !void {
        try self.beginTurn(root, config.user_request, image_count, config);
    }

    /// Starts foreground observation and lifecycle hooks without configuring
    /// the background async progress tracker LLM side agent.
    pub fn beginWithoutPlanner(self: *Service, root: *background.Root, user_request: []const u8, image_count: u32) void {
        self.beginTurn(root, user_request, image_count, null) catch unreachable;
    }

    fn beginTurn(self: *Service, root: *background.Root, user_request: []const u8, image_count: u32, planner_config: ?planner_mod.TurnConfig) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.wake_runtime.store(root.runtime, .release);
        root.owner.progress_graph.submit(.{ .turn_started = .{ .turn_id = root.owner.id, .at_ms = io_mod.milliTimestamp() } });
        if (self.stopped or self.alloc == null or root.runtime.coordinator.foregroundId() != root.owner.id) return;
        if (self.foreground) |previous| {
            if (previous != root) self.planner.backgroundTurn(previous.owner.id);
        }
        self.foreground = root;
        self.bus.setForegroundTurn(root.owner.id);
        if (self.planner_enabled) {
            if (planner_config) |config| {
                var start = config;
                start.graph = &root.owner.progress_graph;
                try self.planner.configureTurn(&self.bus, start);
            } else {
                self.planner.backgroundTurn(root.owner.id);
            }
        } else {
            self.planner.backgroundTurn(root.owner.id);
        }
        self.bus.publish(.{ .turn_id = root.owner.id, .at_ms = io_mod.milliTimestamp(), .telemetry_ctx = root.telemetry_context, .payload = .{ .user_message = .{ .text = user_request, .image_count = image_count } } });
        self.bus.publish(.{ .turn_id = root.owner.id, .at_ms = io_mod.milliTimestamp(), .telemetry_ctx = root.telemetry_context, .payload = .turn_started });
        self.herdr.reportState(.working, null);
    }

    pub fn observe(self: *Service, event: observation.Event) void {
        self.bus.publish(event);
    }

    /// Call outside coordinator locks at foreground handoff or cancellation.
    pub fn detach(self: *Service, turn_id: u64) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const root = self.foreground orelse return;
        if (root.owner.id != turn_id) return;
        self.planner.backgroundTurn(turn_id);
        self.bus.setForegroundTurn(null);
        self.foreground = null;
        self.herdr.reportState(.idle, null);
    }

    pub fn toolLifecycle(self: *Service, root: *background.Root, event: types.ToolLifecycleEvent) void {
        const now = io_mod.milliTimestamp();
        root.owner.progress_graph.submit(.{ .delegation = .{ .event = event, .at_ms = now } });
        switch (event) {
            .authoritative_started => |started| {
                var arena = std.heap.ArenaAllocator.init(root.runtime.alloc);
                defer arena.deinit();
                self.observe(.{ .turn_id = started.id.turn_id, .at_ms = now, .telemetry_ctx = root.telemetry_context, .payload = .{ .tool_started = .{
                    .call_id = started.id.call_id,
                    .name = started.tool_name,
                    .target = observation.extractToolTarget(arena.allocator(), started.tool_name, started.arguments_json, started.activity_kind == .subagent),
                    .step_id = started.model_step_id,
                } } });
            },
            .terminal => |terminal| self.observe(.{ .turn_id = terminal.id.turn_id, .at_ms = now, .telemetry_ctx = root.telemetry_context, .payload = .{ .tool_finished = .{ .call_id = terminal.id.call_id, .outcome = @tagName(terminal.outcome.kind), .summary = terminal.outcome.summary, .exit_code = terminal.command_exit_code } } }),
            .provisional, .progress, .turn_finished => {},
        }
    }

    pub fn finish(self: *Service, root: *background.Root, outcome: []const u8, reply: []const u8) void {
        root.owner.progress_graph.submit(.{ .turn_finished = .{ .turn_id = root.owner.id, .at_ms = io_mod.milliTimestamp() } });
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.bus.publish(.{ .turn_id = root.owner.id, .at_ms = io_mod.milliTimestamp(), .telemetry_ctx = root.telemetry_context, .payload = .{ .turn_finished = .{ .outcome = outcome, .final_reply = reply } } });
        if (!self.stopped and self.foreground == root and root.runtime.coordinator.foregroundId() == root.owner.id) {
            self.planner.backgroundTurn(root.owner.id);
            self.herdr.reportState(.idle, null);
        }
    }

    fn current(self: *Service, turn_id: u64) bool {
        const root = self.foreground orelse return false;
        return !self.stopped and turn_id != 0 and root.owner.id == turn_id and
            root.runtime.coordinator.foregroundId() == turn_id and
            !root.state.cancel_flag.load(.acquire) and !root.owner.worker.cancellationStopsTurn();
    }

    fn notify(self: *Service) void {
        const roots = self.wake_runtime.load(.acquire) orelse return;
        if (roots.binding) |binding| if (binding.wake_observer) |wake| wake.notify_fn(wake.ctx);
    }

    fn wakeService(raw: *anyopaque) void {
        const self: *Service = @ptrCast(@alignCast(raw));
        self.notify();
    }

    pub fn crewInputs(self: *Service, plan_status: progress.PlanStatus) SideInputs {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var result: SideInputs = .{ .planner = .{
            .configured = self.planner_enabled and self.planner.alloc != null,
            .state = if (plan_status == .failed) .failed else if (plan_status == .planning) .thinking else .idle,
        } };
        if (self.stopped) return result;
        if (result.planner.state == .idle and self.planner.usage.activeInvocationCount() != 0) result.planner.state = .thinking;
        return result;
    }

    pub fn readProgress(_: *Service, alloc: Allocator, root: *background.Root) !progress.Snapshot {
        root.runtime.coordinator.mutex.lockUncancelable(io_mod.getIo());
        defer root.runtime.coordinator.mutex.unlock(io_mod.getIo());
        _ = root.owner.progress_graph.latest(&root.owner.progress_snapshot);
        var result: progress.Snapshot = .empty;
        errdefer result.deinit(alloc);
        try result.copyFrom(alloc, &root.owner.progress_snapshot);
        return result;
    }

    pub fn plannerUsage(self: *Service) usage_report.OriginUsage {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stopped) return .{};
        return self.planner.plannerUsage();
    }

    pub fn requestStop(self: *Service) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.stopped = true;
        self.planner.requestStop();
    }

    /// Called before destroying roots, their graphs, provider inputs, or the
    /// environment. Never hold a host/coordinator/service mutex while joining.
    pub fn deinit(self: *Service) void {
        self.requestStop();
        const alloc = self.alloc orelse return;
        self.planner.deinit();
        self.bus.deinit(alloc);
        self.herdr.deinit();
        self.foreground = null;
        self.alloc = null;
    }

    fn postTurnEnd(raw: *anyopaque, input: hooks.PostTurnEndInput) hooks.HandlerError!void {
        const self: *Service = @ptrCast(@alignCast(raw));
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.current(input.invocation.turn_id orelse 0)) self.herdr.reportState(.idle, null);
    }

    fn attentionRequired(raw: *anyopaque, input: hooks.AttentionRequiredInput) hooks.HandlerError!void {
        const self: *Service = @ptrCast(@alignCast(raw));
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.current(input.invocation.turn_id orelse 0)) return;
        self.herdr.reportState(.blocked, switch (input.kind) {
            .permission => "permission",
            .question => "question",
            .route_recovery => "recovery",
        });
    }
};

const TestRoot = struct {
    canonical: @import("../session_host.zig").State = .{
        .session_id = @constCast("host-side-test"),
        .model = @constCast("test/model"),
        .mode = "code",
        .workspace_root = "/tmp/host-side-test",
        .api_key = "test-key",
        .agent_step_limit = 3,
        .max_tool_result_bytes = 4096,
        .fast_mode = false,
        .effort = .auto,
        .permission_mode = .ask,
        .permission_rules = .{},
        .session_rt = .{},
        .cancel_flag = .init(false),
        .pending_prompt_id = null,
    },
    environment: std.process.Environ.Map = .init(std.testing.allocator),
    roots: background.Runtime = .{},
    root: ?*background.Root = null,
    service: Service = .{},
    wake_observer: ?@import("../../agent/side_agent.zig").WakeObserver = null,
    fn init(self: *TestRoot) !void {
        const alloc = std.testing.allocator;
        self.roots = try background.Runtime.init(alloc, .{
            .session_id = self.canonical.session_id,
            .session = &self.canonical.session_rt,
            .writable = null,
            .write_mutex = &self.canonical.session_write_mutex,
            .environment = &self.environment,
        });
        self.root = try self.roots.prepare(.{ .request = "Fix parser", .base_state = &self.canonical });
        self.roots.coordinator.foreground.store(self.root.?.owner.id, .release);
        try self.configure();
        try self.begin();
    }

    fn configure(self: *TestRoot) !void {
        var scope = io_mod.bindEnvironment(&self.environment);
        defer scope.deinit();
        self.service.setPlannerEnabled(true);
        try self.service.configure(std.testing.allocator);
        if (self.wake_observer) |observer| self.service.planner.wake_observer = observer;
    }

    fn begin(self: *TestRoot) !void {
        try self.beginRoot(self.root.?);
    }

    fn beginRoot(self: *TestRoot, root: *background.Root) !void {
        var scope = io_mod.bindEnvironment(&self.environment);
        defer scope.deinit();
        try self.service.begin(root, .{
            .turn_id = root.owner.id,
            .user_request = "Fix parser",
            .route = .{ .stream_provider = .{ .stream_fn = stream }, .model = "side/model" },
        }, 2);
    }

    fn stream(_: ?*anyopaque, _: Allocator, request: @import("../../agent/stream_provider.zig").ModelRequest) !@import("../../agent/stream_provider.zig").Result {
        try request.admission.admit();
        try std.testing.expectEqual(types.ToolChoice.none, request.tool_choice);
        return .{ .completed = .{ .completion = .{
            .content = "{\"goal\":\"Fix parser\",\"steps\":[{\"key\":\"fix\",\"intent\":\"Repair parser\",\"state\":\"active\"}]}",
            .finish_reason = .stop,
        }, .ownership = .borrowed } };
    }

    fn deinit(self: *TestRoot) void {
        self.service.deinit();
        if (self.root) |root| self.roots.discard(root);
        self.roots.deinit();
        self.canonical.session_rt.deinit(std.testing.allocator);
        self.environment.deinit();
    }
};

test "host side services configure planner" {
    var fixture: TestRoot = .{};
    defer fixture.deinit();
    try fixture.init();
    try std.testing.expect(fixture.service.crewInputs(.ready).planner.configured);
}

test "host planner publishes child progress to the admitted root graph" {
    const alloc = std.testing.allocator;
    const Signal = struct {
        event: std.Io.Event = .unset,
        fn notify(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.event.set(io_mod.getIo());
        }
    };
    var signal: Signal = .{};
    var fixture: TestRoot = .{ .wake_observer = .{ .ctx = &signal, .notify_fn = Signal.notify } };
    defer fixture.deinit();
    try fixture.init();
    const root = fixture.root.?;
    fixture.service.observe(.{ .turn_id = root.owner.id, .at_ms = 1, .payload = .{ .assistant_text = .{ .text = "Parser repaired" } } });
    fixture.service.toolLifecycle(root, .{ .authoritative_started = .{ .id = .{ .turn_id = root.owner.id, .call_id = "delegate-1" }, .reconciles_provisional_call_id = null, .tool_name = "subagent", .arguments_json = "{\"action\":\"run\",\"task\":\"Check parser\"}", .activity_kind = .subagent } });
    var published: ?types.TurnChecklist = null;
    defer if (published) |value| types.freeTurnChecklist(alloc, value);
    while (published == null) {
        published = try fixture.service.planner.currentChecklist(alloc, root.owner.id);
        if (published == null) {
            try signal.event.wait(io_mod.getIo());
            signal.event.reset();
        }
    }
    try std.testing.expectEqualStrings("Fix parser", published.?.goal);
    try std.testing.expectEqualStrings("Repair parser", published.?.steps[0].label);
    fixture.service.deinit();
    root.owner.progress_graph.finish(&root.owner.progress_snapshot);
    var snapshot = try fixture.service.readProgress(alloc, root);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(progress.PlanStatus.ready, snapshot.plan_status);
    try std.testing.expectEqual(@as(u16, 1), snapshot.known);
    var saw_child = false;
    for (snapshot.items()) |node| {
        if (node.kind == .subagent) saw_child = true;
    }
    try std.testing.expect(saw_child);
}

test "host observations preserve source authoritative lifecycle and owned final reply ordering" {
    const Capture = struct {
        events: std.ArrayList(observation.Event) = .empty,
        fn deliver(raw: *anyopaque, event: *const observation.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const copy = event.clone(std.testing.allocator) catch @panic("test allocation failed");
            self.events.append(std.testing.allocator, copy) catch @panic("test allocation failed");
        }
    };
    var fixture: TestRoot = .{};
    defer fixture.deinit();
    try fixture.init();
    const root = fixture.root.?;
    var capture: Capture = .{};
    defer {
        for (capture.events.items) |*event| event.deinit(std.testing.allocator);
        capture.events.deinit(std.testing.allocator);
    }
    const subscription = try fixture.service.bus.subscribe(std.testing.allocator, .{
        .kinds = std.EnumSet(observation.EventKind).initFull(),
        .ctx = &capture,
        .deliver = Capture.deliver,
    });
    defer fixture.service.bus.unsubscribe(subscription);
    fixture.service.observe(.{ .turn_id = root.owner.id, .at_ms = 1, .payload = .{ .assistant_text = .{ .text = "working now" } } });
    fixture.service.toolLifecycle(root, .{ .provisional = .{ .id = .{ .turn_id = root.owner.id, .call_id = "pending" }, .tool_name = "read_file", .activity_kind = .read } });
    fixture.service.toolLifecycle(root, .{ .authoritative_started = .{
        .id = .{ .turn_id = root.owner.id, .call_id = "read-1" },
        .presentation_group_id = .{ .turn_id = root.owner.id, .anchor_step_id = 3 },
        .model_step_id = 4,
        .reconciles_provisional_call_id = "pending",
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"src/main.zig\"}",
    } });
    try std.testing.expectEqual(@as(usize, 2), capture.events.items.len);
    try std.testing.expectEqualStrings("working now", capture.events.items[0].payload.assistant_text.text);
    try std.testing.expectEqualStrings("src/main.zig", capture.events.items[1].payload.tool_started.target);
    try std.testing.expectEqual(@as(?u64, 4), capture.events.items[1].payload.tool_started.step_id);
    fixture.service.toolLifecycle(root, .{ .terminal = .{ .id = .{ .turn_id = root.owner.id, .call_id = "read-1" }, .outcome = .{ .kind = .completed, .summary = "read complete" } } });
    try std.testing.expectEqualStrings("read complete", capture.events.items[2].payload.tool_finished.summary);
    const reply = try std.testing.allocator.dupe(u8, "final history reply");
    fixture.service.finish(root, "completed", reply);
    std.testing.allocator.free(reply);
    try std.testing.expectEqual(@as(usize, 4), capture.events.items.len);
    try std.testing.expectEqualStrings("final history reply", capture.events.items[3].payload.turn_finished.final_reply);
    try std.testing.expectEqualStrings("completed", capture.events.items[3].payload.turn_finished.outcome);
    for (capture.events.items) |event| try std.testing.expectEqual(root.owner.id, event.turn_id);
    for (capture.events.items[1..], capture.events.items[0..3]) |event, previous| try std.testing.expectEqual(previous.seq + 1, event.seq);
}

test "host observation targets preserve nested delegation labels and array paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("scout: inspect", observation.extractToolTarget(arena.allocator(), "spawn_agent", "{\"request\":{\"agent\":\"scout\",\"task\":\"inspect\"}}", true));
    try std.testing.expectEqualStrings("first.zig", observation.extractToolTarget(arena.allocator(), "read_file", "{\"paths\":[\"first.zig\",\"second.zig\"]}", false));
    try std.testing.expectEqualStrings("", observation.extractToolTarget(arena.allocator(), "read_file", "invalid", false));
}

test "host side services skips planner when disabled and preserves delegation progress" {
    const alloc = std.testing.allocator;
    const RejectStream = struct {
        fn call(_: ?*anyopaque, _: Allocator, _: @import("../../agent/stream_provider.zig").ModelRequest) !@import("../../agent/stream_provider.zig").Result {
            return error.UnexpectedPlannerCall;
        }
    };
    var fixture: TestRoot = .{};
    defer fixture.deinit();
    fixture.roots = try background.Runtime.init(alloc, .{
        .session_id = fixture.canonical.session_id,
        .session = &fixture.canonical.session_rt,
        .writable = null,
        .write_mutex = &fixture.canonical.session_write_mutex,
        .environment = &fixture.environment,
    });
    fixture.root = try fixture.roots.prepare(.{ .request = "Fix parser", .base_state = &fixture.canonical });
    fixture.roots.coordinator.foreground.store(fixture.root.?.owner.id, .release);
    {
        var scope = io_mod.bindEnvironment(&fixture.environment);
        defer scope.deinit();
        try fixture.service.configure(alloc);
    }

    const root = fixture.root.?;
    try fixture.service.begin(root, .{
        .turn_id = root.owner.id,
        .user_request = "Fix parser",
        .route = .{ .stream_provider = .{ .stream_fn = RejectStream.call }, .model = "side/model" },
    }, 0);
    try std.testing.expect(!fixture.service.crewInputs(.disabled).planner.configured);
    try std.testing.expect(fixture.service.planner.shared == null);

    fixture.service.observe(.{ .turn_id = root.owner.id, .at_ms = 1, .payload = .{ .assistant_text = .{ .text = "Checking parser" } } });
    fixture.service.toolLifecycle(root, .{ .authoritative_started = .{ .id = .{ .turn_id = root.owner.id, .call_id = "delegate-1" }, .reconciles_provisional_call_id = null, .tool_name = "subagent", .arguments_json = "{\"action\":\"run\",\"task\":\"Check parser\"}", .activity_kind = .subagent } });
    try std.testing.expect((try fixture.service.planner.currentChecklist(alloc, root.owner.id)) == null);

    fixture.service.deinit();
    root.owner.progress_graph.finish(&root.owner.progress_snapshot);
    var snapshot = try fixture.service.readProgress(alloc, root);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(progress.PlanStatus.disabled, snapshot.plan_status);
    var saw_child = false;
    for (snapshot.items()) |node| {
        if (node.kind == .subagent) saw_child = true;
    }
    try std.testing.expect(saw_child);
}
