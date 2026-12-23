//! Pure projection of the `/crew` employee roster from plain copied inputs.
//! The App gathers `Inputs` on the UI thread; nothing here reads shared state.
const std = @import("std");
const model = @import("model.zig");
const types = @import("../shared/types.zig");
const progress_graph = @import("../progress/progress_graph.zig");

pub const SideInput = struct {
    configured: bool = false,
    state: model.State = .off,
};

pub const SubagentInput = struct {
    /// Persistent agent name; "" for a one-off run.
    agent: []const u8 = "",
    ordinal: u16 = 0,
    label: []const u8 = "",
    node_state: progress_graph.NodeState = .queued,
    color_slot: u8 = 0,
    tool_name: []const u8 = "",
    tool_target: []const u8 = "",
    awaiting: bool = false,
    /// Delegated task text; raw.
    task: []const u8 = "",
    /// Latest child progress or output line; raw.
    latest: []const u8 = "",
    /// Wall-clock start and end of the work (0 = unknown or running).
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
    steps: u32 = 0,
    failed_steps: u32 = 0,
    tokens: u64 = 0,

    pub fn before(a: SubagentInput, b: SubagentInput) bool {
        const a_priority: u2 = if (a.awaiting or a.node_state == .active) 0 else if (a.node_state == .queued) 1 else 2;
        const b_priority: u2 = if (b.awaiting or b.node_state == .active) 0 else if (b.node_state == .queued) 1 else 2;
        if (a_priority != b_priority) return a_priority < b_priority;
        return a.ordinal < b.ordinal;
    }
};

pub const MainInput = struct {
    stream_active: bool = false,
    phase: types.TurnPhase = .thinking,
    tool: model.ToolFamily = .none,
    activity: []const u8 = "",
    awaiting: bool = false,
    turn_active: bool = false,
    last_outcome: ?types.TurnPresentationOutcome = null,
    worker_error: bool = false,
    /// Mission goal; raw.
    task: []const u8 = "",
    /// Latest main-agent progress line; raw.
    latest: []const u8 = "",
    /// Wall-clock start of the running turn; 0 when idle or unknown.
    started_ms: i64 = 0,
    steps: u32 = 0,
    failed_steps: u32 = 0,
    tokens: u64 = 0,
};

pub const Inputs = struct {
    main: MainInput = .{},
    planner: SideInput = .{},
    subagents: []const SubagentInput = &.{},
    /// Unique delegations omitted by the app's bounded input gathering.
    hidden_subagents: u16 = 0,
    idle_named: []const []const u8 = &.{},
    /// Awake-clock ms; stamps room changes.
    now_ms: i64 = 0,
};

const read_tools = [_][]const u8{ "read_file", "grep_files", "glob_files", "web_fetch", "web_search", "read_tool_result", "skill", "find_tool", "look" };
const edit_tools = [_][]const u8{ "write_file", "edit_file", "install_skill" };

pub fn familyFor(activity_kind: types.ToolActivityKind, tool_name: []const u8) model.ToolFamily {
    if (familyForName(tool_name)) |family| return family;
    return switch (activity_kind) {
        .read, .list, .open, .visual => .read,
        .write, .edit => .edit,
        .command, .desktop => .command,
        .subagent => .delegate,
        .ask => .ask,
    };
}

fn familyForName(tool_name: []const u8) ?model.ToolFamily {
    for (read_tools) |name| if (std.mem.eql(u8, name, tool_name)) return .read;
    for (edit_tools) |name| if (std.mem.eql(u8, name, tool_name)) return .edit;
    if (std.mem.eql(u8, tool_name, "shell")) return .command;
    if (std.mem.eql(u8, tool_name, "subagent")) return .delegate;
    if (std.mem.eql(u8, tool_name, "ask_user_question")) return .ask;
    return null;
}

pub fn roomFor(kind: model.Kind, state: model.State, tool: model.ToolFamily) model.Room {
    // The switched-off planner waits in the Bullpen.
    if (state == .off) return .bullpen;
    switch (kind) {
        .planner => return .planning_board,
        .main, .subagent_named, .subagent_run => {},
    }
    return switch (state) {
        .awaiting => .approval_desk,
        .tool => switch (tool) {
            .read => .library,
            .edit => .workshop,
            .command => .terminal_lab,
            .ask => .approval_desk,
            .delegate, .none => .bullpen,
        },
        .idle, .thinking, .failed, .done, .off => .bullpen,
    };
}

fn mainState(main: MainInput) model.State {
    if (main.awaiting) return .awaiting;
    if (main.worker_error or (main.last_outcome == .failed and !main.turn_active)) return .failed;
    if (main.turn_active and main.tool != .none and main.phase == .running) return .tool;
    if (main.stream_active or main.turn_active) return .thinking;
    if (main.last_outcome == .completed) return .done;
    return .idle;
}

fn subagentState(input: SubagentInput) model.State {
    if (input.awaiting) return .awaiting;
    return switch (input.node_state) {
        .active => if (input.tool_name.len != 0) .tool else .thinking,
        .done => .done,
        .failed => .failed,
        .queued => .idle,
    };
}

/// Order: main, planner, live delegations,
/// terminal delegations, then idle named agents. Delegations use ordinal order
/// within each class and only the latest work for each named agent is projected.
/// Carries movement by stable key; `previous` and `out` may alias.
pub fn project(previous: *const model.Roster, inputs: Inputs, out: *model.Roster) void {
    var next: model.Roster = .{};

    const main_state = mainState(inputs.main);
    const main_tool: model.ToolFamily = if (main_state == .tool) inputs.main.tool else .none;
    const main_working = main_state == .thinking or main_state == .tool or main_state == .awaiting;
    next.append(.{
        .kind = .main,
        .key = .init("main"),
        .name = .init("main"),
        .state = main_state,
        .room = roomFor(.main, main_state, main_tool),
        .tool = main_tool,
        .activity = .init(if (main_state == .tool) inputs.main.activity else ""),
        .task = .init(inputs.main.task),
        .latest = .init(if (main_working) inputs.main.latest else ""),
        .started_ms = if (main_working) inputs.main.started_ms else 0,
        .steps = if (main_working) inputs.main.steps else 0,
        .failed_steps = if (main_working) inputs.main.failed_steps else 0,
        .tokens = if (main_working) inputs.main.tokens else 0,
    });

    const planner_state: model.State = if (inputs.planner.configured) inputs.planner.state else .off;
    next.append(.{
        .kind = .planner,
        .key = .init("planner"),
        .name = .init("planner"),
        .state = planner_state,
        .room = roomFor(.planner, planner_state, .none),
    });

    var order_buf: [model.max_employees - 2]usize = undefined;
    var count: usize = 0;
    next.hidden = inputs.hidden_subagents;
    for (inputs.subagents, 0..) |input, index| {
        if (!latestNamed(inputs.subagents, index)) continue;
        var position: usize = 0;
        while (position < count and !SubagentInput.before(input, inputs.subagents[order_buf[position]])) : (position += 1) {}
        if (position == order_buf.len) {
            next.hidden +|= 1;
            continue;
        }
        if (count == order_buf.len) next.hidden +|= 1 else count += 1;
        std.mem.copyBackwards(usize, order_buf[position + 1 .. count], order_buf[position .. count - 1]);
        order_buf[position] = index;
    }
    for (order_buf[0..count]) |index| {
        var employee = subagentEmployee(inputs.subagents[index]);
        employee.from_room = employee.room;
        next.append(employee);
    }

    for (inputs.idle_named, 0..) |name, position| {
        var key_buf: [72]u8 = undefined;
        const key = keyFor(&key_buf, name, 0);
        if (next.indexOfKey(key) != null) continue;
        if (hasNamed(inputs.subagents, name)) continue;
        var repeated = false;
        for (inputs.idle_named[0..position]) |earlier| if (std.mem.eql(u8, earlier, name)) {
            repeated = true;
            break;
        };
        if (repeated) continue;
        next.append(.{
            .kind = .subagent_named,
            .key = .init(key),
            .name = .init(name),
            .state = .idle,
            .room = .bullpen,
        });
    }

    for (next.items[0..next.len]) |*employee| {
        const index = previous.indexOfKey(employee.key.slice()) orelse {
            employee.from_room = employee.room;
            employee.moved_ms = 0;
            continue;
        };
        const before = previous.items[index];
        if (before.room != employee.room) {
            employee.from_room = before.room;
            employee.moved_ms = inputs.now_ms;
        } else {
            employee.from_room = before.from_room;
            employee.moved_ms = before.moved_ms;
        }
    }
    out.* = next;
}

fn latestNamed(items: []const SubagentInput, index: usize) bool {
    const input = items[index];
    if (input.agent.len == 0) return true;
    for (items, 0..) |other, other_index| {
        if (std.mem.eql(u8, input.agent, other.agent) and
            (other.ordinal > input.ordinal or (other.ordinal == input.ordinal and other_index > index))) return false;
    }
    return true;
}

fn hasNamed(items: []const SubagentInput, agent: []const u8) bool {
    for (items) |input| if (std.mem.eql(u8, input.agent, agent)) return true;
    return false;
}

fn keyFor(buf: *[72]u8, agent: []const u8, ordinal: u16) []const u8 {
    if (agent.len != 0) {
        const name = agent[0..@min(agent.len, buf.len - "agent:".len)];
        return std.fmt.bufPrint(buf, "agent:{s}", .{name}) catch unreachable;
    }
    return std.fmt.bufPrint(buf, "run:{d}", .{ordinal}) catch unreachable;
}

fn subagentEmployee(input: SubagentInput) model.Employee {
    const state = subagentState(input);
    const tool: model.ToolFamily = if (state == .tool) familyFor(.command, input.tool_name) else .none;
    const kind: model.Kind = if (input.agent.len != 0) .subagent_named else .subagent_run;
    var key_buf: [72]u8 = undefined;
    var name_buf: [32]u8 = undefined;
    const name = if (input.agent.len != 0) input.agent else std.fmt.bufPrint(&name_buf, "run #{d}", .{input.ordinal}) catch unreachable;
    var activity: model.Text(96) = .{};
    if (state == .tool) {
        var buf: [96]u8 = undefined;
        const target = input.tool_target[0..@min(input.tool_target.len, 64)];
        const name_part = input.tool_name[0..@min(input.tool_name.len, 30)];
        activity.set(if (target.len == 0) name_part else std.fmt.bufPrint(&buf, "{s} {s}", .{ name_part, target }) catch unreachable);
    } else {
        activity.set(input.label);
    }
    return .{
        .kind = kind,
        .key = .init(keyFor(&key_buf, input.agent, input.ordinal)),
        .name = .init(name),
        .state = state,
        .room = roomFor(kind, state, tool),
        .tool = tool,
        .activity = activity,
        .color_slot = input.color_slot,
        .task = .init(input.task),
        .latest = .init(input.latest),
        .started_ms = input.started_ms,
        .ended_ms = input.ended_ms,
        .steps = input.steps,
        .failed_steps = input.failed_steps,
        .tokens = input.tokens,
    };
}

const testing = std.testing;

fn projectFresh(inputs: Inputs) model.Roster {
    const empty: model.Roster = .{};
    var out: model.Roster = .{};
    project(&empty, inputs, &out);
    return out;
}

test "crew projects the main agent and planner in stable order" {
    const roster = projectFresh(.{
        .main = .{ .turn_active = true },
        .planner = .{ .configured = true, .state = .thinking },
    });
    try testing.expectEqual(@as(u8, 2), roster.len);
    const kinds = [_]model.Kind{ .main, .planner };
    const states = [_]model.State{ .thinking, .thinking };
    const rooms = [_]model.Room{ .bullpen, .planning_board };
    for (roster.slice(), kinds, states, rooms) |member, kind, state, room| {
        try testing.expectEqual(kind, member.kind);
        try testing.expectEqualStrings(@tagName(kind), member.key.slice());
        try testing.expectEqual(state, member.state);
        try testing.expectEqual(room, member.room);
    }
}

test "live roster actors survive terminal overflow in either input order" {
    var subagents: [90]SubagentInput = undefined;
    for (&subagents, 0..) |*item, index| item.* = .{ .ordinal = @intCast(index + 1), .node_state = .done };
    subagents[0] = .{ .ordinal = 1, .node_state = .active, .label = "LIVE_BEFORE" };
    subagents[89] = .{ .ordinal = 90, .node_state = .active, .awaiting = true, .label = "LIVE_AFTER" };
    for (0..2) |_| {
        const roster = projectFresh(.{ .subagents = &subagents, .idle_named = &.{"idle-reviewer"} });
        const before = roster.items[roster.indexOfKey("run:1").?];
        const after = roster.items[roster.indexOfKey("run:90").?];
        try testing.expectEqual(model.State.thinking, before.state);
        try testing.expectEqualStrings("run #90", after.name.slice());
        try testing.expectEqual(model.State.awaiting, after.state);
        try testing.expectEqual(@as(u16, 69), roster.hidden);
        const view = @import("../../ui/crew_view.zig");
        var cache: view.FrameCache = .{};
        defer cache.deinit(testing.allocator);
        const frame = try view.paint(testing.allocator, &.{ .roster = roster }, .{ .page = .party }, .{ .cols = 120, .rows = 36, .plain = true }, &cache);
        defer frame.deinit(testing.allocator);
        try testing.expect(std.mem.find(u8, frame.bytes, "LIVE_BEFORE") != null);
        try testing.expect(std.mem.find(u8, frame.bytes, "LIVE_AFTER") != null);
        std.mem.reverse(SubagentInput, &subagents);
    }
}

test "latest named work determines admission and hidden counts once" {
    var subagents: [150]SubagentInput = undefined;
    for (&subagents, 0..) |*item, index| item.* = .{ .agent = "reviewer", .ordinal = @intCast(index + 1), .node_state = .done };
    subagents[149].node_state = .active;
    subagents[149].label = "LATEST_NAMED_WORK";
    var roster = projectFresh(.{ .subagents = &subagents, .idle_named = &.{ "reviewer", "linter", "linter" } });
    try testing.expectEqual(@as(u8, 4), roster.len);
    try testing.expectEqual(@as(u16, 0), roster.hidden);
    const reviewer = roster.items[roster.indexOfKey("agent:reviewer").?];
    try testing.expectEqual(model.State.thinking, reviewer.state);
    try testing.expectEqualStrings("LATEST_NAMED_WORK", reviewer.activity.slice());
    subagents[0].node_state = .active;
    subagents[149].node_state = .failed;
    project(&roster, .{ .subagents = &subagents }, &roster);
    try testing.expectEqual(@as(u8, 3), roster.len);
    try testing.expectEqual(model.State.failed, roster.items[roster.indexOfKey("agent:reviewer").?].state);
    project(&roster, .{ .idle_named = &.{"reviewer"} }, &roster);
    try testing.expectEqual(@as(u8, 3), roster.len);
    try testing.expectEqual(model.State.idle, roster.items[roster.indexOfKey("agent:reviewer").?].state);
}

test "active roster work precedes queued work before bounded admission" {
    var subagents: [150]SubagentInput = undefined;
    for (&subagents, 0..) |*item, index| item.* = .{ .ordinal = @intCast(index + 1), .node_state = .queued };
    subagents[149].node_state = .active;
    const roster = projectFresh(.{ .subagents = &subagents });
    try testing.expectEqualStrings("run:150", roster.items[2].key.slice());
    try testing.expectEqual(model.State.thinking, roster.items[2].state);
    try testing.expectEqualStrings("run:1", roster.items[3].key.slice());
    try testing.expectEqual(@as(u16, 128), roster.hidden);
}
