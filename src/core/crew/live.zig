//! Nonvisual crew assembly shared by host queries and the terminal adapter.
//! Sources are product-owned facts, never transcript text or inferred activity.
const std = @import("std");
const model = @import("model.zig");
const roster = @import("roster.zig");
const collector = @import("collector.zig");
const progress_graph = @import("../progress/progress_graph.zig");
const tool_host = @import("../subagent/tool_host.zig");
const live_metrics = @import("../subagent/live_metrics.zig");
const types = @import("../shared/types.zig");

pub const max_subagents = 64;
pub const max_live_children = 8;
pub const LiveChild = struct {
    call_id: model.Text(80) = .{},
    child_id: model.Text(80) = .{},
    tool: model.Text(48) = .{},
    target: model.Text(96) = .{},
    latest: model.Text(160) = .{},
    tokens: u64 = 0,
    steps: u32 = 0,
    failed_steps: u32 = 0,
};

pub const Sources = struct {
    facts: *const collector.Snapshot,
    main: roster.MainInput = .{},
    planner: roster.SideInput = .{},
    progress: ?*const progress_graph.Snapshot = null,
    host: ?*tool_host.Runtime = null,
    /// Optional adapter-owned identity cache, borrowed for this sample.
    idle_named: ?[]const []const u8 = null,
    awaiting_user: bool = false,
    awaiting_child: []const u8 = "",
    now_awake_ms: i64 = 0,
    now_wall_ms: i64 = 0,
};

/// Keys already cleared in the most recent finished turn cannot earn XP again.
pub fn carriedKeys(history: []const types.HistoryTurn, out: [][]const u8) []const []const u8 {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        const checklist = switch (history[index]) {
            .assistant => |entry| entry.execution.checklist,
            .interrupted => |entry| entry.execution.checklist,
            .compacted_summary => continue,
        } orelse return out[0..0];
        var len: usize = 0;
        for (checklist.steps) |step| {
            if (step.state != .done) continue;
            if (len == out.len) break;
            out[len] = step.key;
            len += 1;
        }
        return out[0..len];
    }
    return out[0..0];
}

/// Refreshes the bounded current-call cache. Errors remain visible to callers.
pub fn refreshLive(alloc: std.mem.Allocator, host: *tool_host.Runtime, progress: *const progress_graph.Snapshot, out: []LiveChild) !usize {
    var len: usize = 0;
    var calls: [live_metrics.max_live_calls]live_metrics.LiveCall = undefined;
    for (progress.items()) |*node| {
        if (node.kind != .subagent or node.state != .active) continue;
        if (len == out.len) break;
        const agent: ?[]const u8 = if (node.agent().len != 0) node.agent() else null;
        var ref = (try host.childForCall(alloc, progress.turn_id, node.key(), agent, null)) orelse continue;
        defer ref.deinit(alloc);
        var entry: LiveChild = .{ .call_id = .init(node.key()), .child_id = .init(ref.id) };
        if (ref.running) {
            if (host.liveChildCalls(progress.turn_id, ref.id, ref.work_id, &calls)) |view| {
                var index = view.count;
                while (index > 0) {
                    index -= 1;
                    const call = &calls[index];
                    if (call.state != .running) continue;
                    entry.tool.set(call.name());
                    entry.target.set(call.summary());
                    break;
                }
            }
            if (host.liveChildMetrics(progress.turn_id, ref.id, ref.work_id)) |metrics| {
                entry.tokens = metrics.input_tokens;
                entry.steps = @intCast(@min(metrics.progress.finished_tools, std.math.maxInt(u32)));
                entry.failed_steps = @intCast(@min(metrics.progress.failed_tools, std.math.maxInt(u32)));
                entry.latest.set(metrics.progress.activity());
            }
        }
        out[len] = entry;
        len += 1;
    }
    return len;
}

/// Caller owns each name and the list; untouched named identities only.
pub fn idleNames(alloc: std.mem.Allocator, host: *tool_host.Runtime) ![][]u8 {
    var registry = try host.managed.state_store.load(alloc);
    defer registry.deinit(alloc);
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| alloc.free(name);
        names.deinit(alloc);
    }
    for (registry.children) |child| {
        if (child.phase != .idle or child.active != null or child.work_generation != 0 or child.last_work_id != null or child.last_outcome != null) continue;
        const name = child.agentName() orelse continue;
        const owned = try alloc.dupe(u8, name);
        errdefer alloc.free(owned);
        try names.append(alloc, owned);
    }
    return names.toOwnedSlice(alloc);
}

/// `scratch` owns temporary reads only; the returned picture is a copied value.
pub fn gather(scratch: std.mem.Allocator, previous: *const model.Roster, sources: Sources) !model.Picture {
    var subagents: [max_subagents]roster.SubagentInput = undefined;
    var current: [max_live_children]LiveChild = undefined;
    const current_len = if (sources.host) |host| if (sources.progress) |progress| try refreshLive(scratch, host, progress, &current) else 0 else 0;
    const children = if (sources.host) |host| try host.liveChildren(scratch) else &.{};
    const live = try scratch.alloc(LiveChild, current_len + children.len);
    @memcpy(live[0..current_len], current[0..current_len]);
    for (children, live[current_len..]) |child, *entry| {
        entry.* = .{ .child_id = .init(child.child_id) };
        if (sources.host) |host| {
            var calls: [live_metrics.max_live_calls]live_metrics.LiveCall = undefined;
            if (host.liveChildCalls(child.root_turn_id, child.child_id, child.work_id, &calls)) |view| {
                var index = view.count;
                while (index > 0) {
                    index -= 1;
                    if (calls[index].state != .running) continue;
                    entry.tool.set(calls[index].name());
                    entry.target.set(calls[index].summary());
                    break;
                }
            }
        }
    }
    const named = sources.idle_named orelse if (sources.host) |host| try idleNames(scratch, host) else &.{};
    return project(previous, sources, &subagents, children, live, named);
}

/// Pure bounded projection. Both adapters use the same historical/live merge.
pub fn project(previous: *const model.Roster, sources: Sources, subagents: *[max_subagents]roster.SubagentInput, children: []const tool_host.Runtime.LiveChild, live: []const LiveChild, named: []const []const u8) model.Picture {
    const facts = sources.facts;
    var inputs: roster.Inputs = .{
        .main = sources.main,
        .planner = sources.planner,
        .idle_named = named,
        .now_ms = sources.now_awake_ms,
    };
    inputs.main.tool = facts.main_tool;
    inputs.main.activity = facts.main_activity.slice();
    inputs.main.turn_active = facts.turn_active;
    inputs.main.last_outcome = facts.last_outcome;
    inputs.main.task = facts.mission.goal.slice();
    inputs.main.latest = facts.main_activity.slice();
    inputs.main.started_ms = if (facts.mission.active) facts.mission.started_ms else 0;
    inputs.main.steps = facts.mission.tool_calls;
    inputs.main.failed_steps = facts.mission.failed_tools;
    var count: usize = 0;
    if (sources.progress) |progress| {
        const nodes = progress.items();
        var order: [max_subagents]*const progress_graph.Node = undefined;
        for (nodes, 0..) |*node, index| {
            if (node.kind != .subagent) continue;
            var live_match = false;
            for (children) |child| {
                if (if (child.agent) |agent| std.mem.eql(u8, agent, node.agent()) else child.root_turn_id == progress.turn_id and node.agent().len == 0 and child.ordinal == node.ordinal) {
                    live_match = true;
                    break;
                }
            }
            if (live_match) continue;
            if (node.agent().len != 0) {
                var superseded = false;
                for (nodes, 0..) |*other, other_index| {
                    if (other.kind == .subagent and std.mem.eql(u8, node.agent(), other.agent()) and (other.ordinal > node.ordinal or (other.ordinal == node.ordinal and other_index > index))) {
                        superseded = true;
                        break;
                    }
                }
                if (superseded) continue;
            }
            const candidate: roster.SubagentInput = .{ .ordinal = node.ordinal, .node_state = node.state };
            var position: usize = 0;
            while (position < count) : (position += 1) {
                const admitted = order[position];
                if (roster.SubagentInput.before(candidate, .{ .ordinal = admitted.ordinal, .node_state = admitted.state })) break;
            }
            if (position == order.len) {
                inputs.hidden_subagents +|= 1;
                continue;
            }
            if (count == order.len) inputs.hidden_subagents +|= 1 else count += 1;
            std.mem.copyBackwards(*const progress_graph.Node, order[position + 1 .. count], order[position .. count - 1]);
            order[position] = node;
        }
        for (order[0..count], subagents[0..count]) |node, *input| {
            input.* = .{
                .agent = node.agent(),
                .ordinal = node.ordinal,
                .label = node.label(),
                .node_state = node.state,
                .color_slot = node.color_slot,
                .task = node.detail(),
                .started_ms = node.started_ms,
                .ended_ms = node.ended_ms orelse 0,
            };
            if (node.state == .active) for (live) |*child| {
                if (!std.mem.eql(u8, child.call_id.slice(), node.key())) continue;
                input.tool_name = child.tool.slice();
                input.tool_target = child.target.slice();
                input.awaiting = sources.awaiting_child.len != 0 and std.mem.eql(u8, child.child_id.slice(), sources.awaiting_child);
                input.latest = child.latest.slice();
                input.steps = child.steps;
                input.failed_steps = child.failed_steps;
                input.tokens = child.tokens;
                break;
            };
        }
    }
    for (children) |*child| {
        var input: roster.SubagentInput = .{
            .agent = child.agent orelse "",
            .ordinal = @intCast(child.ordinal),
            .label = child.status.name(),
            .node_state = if (child.phase == .queued) .queued else .active,
            .task = child.task,
            .started_ms = child.started_ms,
            .awaiting = child.phase == .awaiting_approval,
            .latest = child.status.output(),
            .steps = @intCast(@min(child.status.steps, std.math.maxInt(u32))),
            .failed_steps = @intCast(@min(child.status.failed_steps, std.math.maxInt(u32))),
            .tokens = child.status.tokens orelse 0,
        };
        for (live) |*entry| {
            if (!std.mem.eql(u8, child.child_id, entry.child_id.slice())) continue;
            input.tool_name = entry.tool.slice();
            input.tool_target = entry.target.slice();
            break;
        }
        appendInput(subagents, &count, &inputs.hidden_subagents, input);
    }
    inputs.subagents = subagents[0..count];
    var picture: model.Picture = .{
        .mission = facts.mission,
        .standing = facts.standing,
        .awaiting_user = sources.awaiting_user,
        .now_wall_ms = sources.now_wall_ms,
    };
    roster.project(previous, inputs, &picture.roster);
    const items = picture.roster.slice();
    picture.services = .{ .turn_running = facts.turn_active or sources.main.stream_active, .planner = items[1].state };
    return picture;
}

fn appendInput(out: *[max_subagents]roster.SubagentInput, count: *usize, hidden: *u16, input: roster.SubagentInput) void {
    if (count.* == out.len) {
        hidden.* +|= 1;
        if (!roster.SubagentInput.before(input, out[count.* - 1])) return;
        count.* -= 1;
    }
    out[count.*] = input;
    count.* += 1;
    std.mem.sort(roster.SubagentInput, out[0..count.*], {}, struct {
        fn lessThan(_: void, a: roster.SubagentInput, b: roster.SubagentInput) bool {
            return roster.SubagentInput.before(a, b);
        }
    }.lessThan);
}

test "shared crew source projects product state without collector generation changes" {
    const facts: collector.Snapshot = .{};
    const previous: model.Roster = .{};
    var scratch: [max_subagents]roster.SubagentInput = undefined;
    const idle = project(&previous, .{ .facts = &facts }, &scratch, &.{}, &.{}, &.{});
    const working = project(&idle.roster, .{ .facts = &facts, .main = .{ .stream_active = true, .tokens = 71 }, .planner = .{ .configured = true, .state = .thinking }, .now_wall_ms = 900 }, &scratch, &.{}, &.{}, &.{});
    try std.testing.expectEqual(model.State.idle, idle.roster.items[0].state);
    try std.testing.expectEqual(model.State.thinking, working.roster.items[0].state);
    try std.testing.expectEqual(@as(u64, 71), working.roster.items[0].tokens);
    try std.testing.expectEqual(model.State.thinking, working.services.planner);
    try std.testing.expectEqual(@as(i64, 900), working.now_wall_ms);
}

test "shared crew producer counts five actual children across eight management calls then two runs and no list child" {
    try @import("test_tier").requireSlow();
    const io_mod = @import("../shared/io.zig");
    const child_state = @import("../subagent/child_state.zig");
    const authority = @import("../subagent/authority.zig");
    const sessions_mod = @import("../session/session_store.zig");
    const session = @import("../session/session.zig");
    const Resolver = struct {
        fn resolve(_: ?*anyopaque, alloc: std.mem.Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
            return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var sessions = try sessions_mod.Store.initFromHome(alloc, home, home);
    defer sessions.deinit(alloc);
    var parent = try sessions.startWritableSession(alloc, .{
        .id = @constCast("crew-distinct-parent"),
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
    defer parent.deinit(alloc);
    const host = try tool_host.Runtime.create(alloc, &sessions, "crew-distinct-parent", .{ .resolve_fn = Resolver.resolve }, .{});
    defer host.deinit();
    var registry = try child_state.Registry.init(alloc, host.root_id);
    defer registry.deinit(alloc);
    inline for (.{ "recording", "clipboard", "windows", "linux", "review" }) |name| {
        try registry.appendPersistent(alloc, "crew-child-" ++ name, name, "", .{ .id = @constCast("crew-work-" ++ name), .root_turn_id = 1, .message = @constCast("Work"), .created_at_ms = 1 });
    }
    try host.managed.state_store.save(alloc, registry);
    var facts = try collector.Collector.init(alloc, .{ .home_dir = null, .workspace_root = home });
    defer facts.deinit();
    try facts.beginTurn(.{ .turn_id = 1 });
    var progress: progress_graph.Snapshot = .{ .turn_id = 1 };
    defer progress.deinit(alloc);
    const calls = [_][2][]const u8{
        .{ "c642", "recording" }, .{ "c643", "clipboard" }, .{ "c644", "windows" }, .{ "c664", "windows" },
        .{ "c684", "linux" },     .{ "c691", "windows" },   .{ "c711", "review" },  .{ "c725", "clipboard" },
    };
    var arguments: [160]u8 = undefined;
    for (calls, 0..) |call, index| {
        facts.toolStarted(1, call[0], "subagent", .subagent, try std.fmt.bufPrint(&arguments, "{{\"request\":{{\"action\":\"message\",\"agent\":\"{s}\",\"message\":\"Work\"}}}}", .{call[1]}));
        var node: progress_graph.Node = .{ .kind = .subagent, .state = .active, .depth = 1, .ordinal = @intCast(index + 1), .started_ms = 1 };
        @memcpy(node.key_buf[0..call[0].len], call[0]);
        node.key_len = @intCast(call[0].len);
        @memcpy(node.agent_buf[0..call[1].len], call[1]);
        node.agent_len = @intCast(call[1].len);
        try progress.append(alloc, node);
    }
    var snapshot: collector.Snapshot = .{};
    facts.snapshot(&snapshot);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const five = try gather(arena.allocator(), &.{}, .{ .facts = &snapshot, .host = host, .progress = &progress });
    // Main and planner are the two fixed employees.
    try std.testing.expectEqual(@as(u8, 7), five.roster.len);
    inline for (.{ "recording", "clipboard", "windows", "linux", "review" }) |name| try std.testing.expect(five.roster.indexOfKey("agent:" ++ name) != null);
    // These are actual new registry identities. Neither repeated messages nor
    // list calls are permitted to fabricate another child in the producer.
    try registry.appendOneOff(alloc, "crew-run-one", .{ .id = @constCast("crew-run-work-one"), .root_turn_id = 1, .message = @constCast("Survey"), .created_at_ms = 1 });
    try registry.appendOneOff(alloc, "crew-run-two", .{ .id = @constCast("crew-run-work-two"), .root_turn_id = 1, .message = @constCast("Survey"), .created_at_ms = 1 });
    try host.managed.state_store.save(alloc, registry);
    for ([_][2][]const u8{
        .{ "r1", "{\"action\":\"run\",\"task\":\"Survey\"}" },
        .{ "r2", "{\"action\":\"run\",\"task\":\"Survey\"}" },
        .{ "l1", "{\"action\":\"list\"}" },
    }) |call| facts.toolStarted(1, call[0], "subagent", .subagent, call[1]);
    facts.snapshot(&snapshot);
    const seven = try gather(arena.allocator(), &five.roster, .{ .facts = &snapshot, .host = host, .progress = &progress });
    try std.testing.expectEqual(@as(u8, 9), seven.roster.len);
    try std.testing.expect(seven.roster.indexOfKey("run:1") != null);
    try std.testing.expect(seven.roster.indexOfKey("run:2") != null);
    try std.testing.expectEqual(@as(u16, 0), seven.roster.hidden);
}
