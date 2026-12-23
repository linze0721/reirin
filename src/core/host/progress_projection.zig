//! Projects the product graph into the transport-neutral live progress model.
const std = @import("std");
const graph = @import("../progress/progress_graph.zig");
const transcript = @import("transcript.zig");
const localized = @import("../i18n/localized_text.zig");

pub const Revision = struct {
    turn_id: u64 = 0,
    generation: u64 = 0,

    pub fn from(snapshot: *const graph.Snapshot) Revision {
        return .{ .turn_id = snapshot.turn_id, .generation = snapshot.generation };
    }

    pub fn eql(a: Revision, b: Revision) bool {
        return a.turn_id == b.turn_id and a.generation == b.generation;
    }
};

/// Allocated ids and arrays belong to alloc; labels borrow the snapshot.
pub fn project(alloc: std.mem.Allocator, snapshot: *const graph.Snapshot) !transcript.Progress {
    const source = snapshot.items();
    const nodes = try alloc.alloc(transcript.ProgressNode, source.len);
    // The text slices must point into the snapshot, not a loop-local Node copy.
    for (source, nodes) |*node, *target| target.* = .{
        .id = try nodeId(alloc, snapshot.turn_id, node.*),
        .title = try nodeTitle(alloc, node),
        .state = nodeState(node.*),
        .detail = if (node.detail().len == 0) null else if (node.kind == .subagent and node.agent().len == 0) try localized.withTerminal(alloc, .{ .literal = "" }, .{ .literal = node.detail() }) else .{ .literal = node.detail() },
        .kind = @tagName(node.kind),
        .started_ms = node.started_ms,
        .ended_ms = node.ended_ms,
        .layer = node.layer,
        .readiness = if (node.readiness) |readiness| @tagName(readiness) else null,
        .points = node.points,
    };
    for (source, nodes, 0..) |node, *target, index| {
        if (node.parent) |parent| if (parent < nodes.len) {
            target.parent = nodes[parent].id;
        };
        const dependencies = snapshot.dependencies(index);
        const deps = try alloc.alloc([]const u8, dependencies.len);
        for (dependencies, deps) |dependency, *id| id.* = nodes[dependency].id;
        target.deps = deps;
    }
    return .{ .nodes = nodes, .plan_status = @tagName(snapshot.plan_status) };
}

fn nodeTitle(alloc: std.mem.Allocator, node: *const graph.Node) !localized.LocalizedText {
    const terminal: localized.LocalizedText = .{ .literal = node.label() };
    if (node.kind != .subagent or node.agent().len != 0) return terminal;
    const task = node.detail();
    return localized.withTerminal(alloc, if (task.len != 0) .{ .literal = task } else localized.text(.output, "helper"), terminal);
}

fn nodeId(alloc: std.mem.Allocator, turn_id: u64, node: graph.Node) ![]const u8 {
    return std.fmt.allocPrint(alloc, "progress:{d}:{s}:{s}", .{ turn_id, @tagName(node.kind), node.key() });
}

fn nodeState(node: graph.Node) []const u8 {
    if (node.readiness == .blocked) return "blocked";
    return switch (node.state) {
        .queued => "pending",
        .active => "active",
        .done => "done",
        .failed => "failed",
    };
}

test "host progress projection preserves stable identities and readiness" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var snapshot: graph.Snapshot = .{ .turn_id = 17, .generation = 2, .plan_status = .ready };
    defer snapshot.deinit(alloc);
    try snapshot.append(alloc, .{ .kind = .turn, .state = .active, .depth = 0, .started_ms = 1000 });
    try snapshot.append(alloc, .{ .kind = .intent, .state = .queued, .depth = 1, .parent = 0, .key_buf = fixedKey("verify"), .key_len = 6, .readiness = .blocked, .started_ms = 2000, .ended_ms = 3000, .deps_len = 1, .layer = 2, .points = 5 });
    try snapshot.deps.append(alloc, 0);
    const projected = try project(arena.allocator(), &snapshot);
    try std.testing.expectEqualStrings("progress:17:turn:", projected.nodes[0].id);
    try std.testing.expectEqualStrings(projected.nodes[0].id, projected.nodes[1].parent.?);
    try std.testing.expectEqualStrings("progress:17:intent:verify", projected.nodes[1].id);
    try std.testing.expectEqualStrings("blocked", projected.nodes[1].state);
    try std.testing.expectEqualStrings("intent", projected.nodes[1].kind.?);
    try std.testing.expectEqual(@as(?i64, 2000), projected.nodes[1].started_ms);
    try std.testing.expectEqual(@as(usize, 0), projected.nodes[0].deps.?.len);
    try std.testing.expectEqual(@as(usize, 1), projected.nodes[1].deps.?.len);
    try std.testing.expectEqualStrings(projected.nodes[0].id, projected.nodes[1].deps.?[0]);
    try std.testing.expectEqualStrings("ready", projected.plan_status.?);
    try std.testing.expectEqualStrings("blocked", projected.nodes[1].readiness.?);
    try std.testing.expectEqual(@as(?u16, 2), projected.nodes[1].layer);
    try std.testing.expectEqual(@as(?u8, 5), projected.nodes[1].points);
    try std.testing.expectEqual(@as(?i64, 3000), projected.nodes[1].ended_ms);
    const idle: graph.Snapshot = .{};
    try std.testing.expect(Revision.from(&idle).eql(.{}));
}

test "host progress projection retains distinct UTF-8 titles and details" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var snapshot: graph.Snapshot = .{ .turn_id = 1 };
    const root = "Delegating";
    const name = "レビュー";
    const task = "检查 README.md";
    var turn: graph.Node = .{ .kind = .turn, .state = .active, .depth = 0, .started_ms = 0, .label_len = root.len };
    @memcpy(turn.label_buf[0..root.len], root);
    try snapshot.append(alloc, turn);
    var child: graph.Node = .{ .kind = .subagent, .state = .active, .depth = 1, .parent = 0, .started_ms = 0, .label_len = name.len, .detail_len = task.len, .agent_len = name.len };
    @memcpy(child.label_buf[0..name.len], name);
    @memcpy(child.agent_buf[0..name.len], name);
    @memcpy(child.detail_buf[0..task.len], task);
    try snapshot.append(alloc, child);

    const projected = try project(alloc, &snapshot);
    try std.testing.expectEqualStrings(root, projected.nodes[0].title.literal);
    try std.testing.expectEqualStrings(name, projected.nodes[1].title.literal);
    try std.testing.expectEqualStrings(task, projected.nodes[1].detail.?.literal);
}

test "host progress projection uses the helper name or task rather than its ordinal" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var snapshot: graph.Snapshot = .{ .turn_id = 1 };
    const task = "Check README.md";
    var node: graph.Node = .{ .kind = .subagent, .state = .active, .depth = 1, .started_ms = 0, .label_len = 7, .detail_len = task.len };
    @memcpy(node.label_buf[0..7], "agent 1");
    @memcpy(node.detail_buf[0..task.len], task);
    try snapshot.append(alloc, node);
    node.detail_len = 0;
    try snapshot.append(alloc, node);
    const projected = try project(alloc, &snapshot);
    try std.testing.expectEqualStrings(task, try projected.nodes[0].title.render(alloc, .en));
    try std.testing.expectEqualStrings("", try projected.nodes[0].detail.?.render(alloc, .en));
    for ([_]@import("../i18n/i18n.zig").Locale{ .en, .zh, .ja }, [_][]const u8{ "Helper", "助手", "ヘルパー" }) |locale, label| {
        try std.testing.expectEqualStrings(label, try projected.nodes[1].title.render(alloc, locale));
    }
}

fn fixedKey(comptime key: []const u8) [80]u8 {
    var result: [80]u8 = @splat(0);
    @memcpy(result[0..key.len], key);
    return result;
}
