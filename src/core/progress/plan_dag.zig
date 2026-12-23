//! Dependency graph over checklist steps (pure).
//!
//! Steps are indices; `deps[i]` lists the steps that must finish before step
//! `i` starts. `repair` turns untrusted planner edges into an acyclic graph;
//! `readiness` and `layers` derive display and progress facts from it. Ready
//! and blocked are never stored: they follow from the step states.

const std = @import("std");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const Status = enum { pending, active, done, failed };

pub const Readiness = enum {
    /// Settled or in progress; the step's own state says which.
    active,
    done,
    failed,
    /// Pending and every dependency is done.
    ready,
    /// Pending behind a dependency that is still pending or active.
    waiting,
    /// Pending behind a failed dependency, directly or transitively.
    blocked,
};

/// Repairs dependency lists in place: drops out-of-range and self edges and
/// duplicates, then breaks cycles deterministically. Edges to earlier steps
/// in plan order can never form a cycle and always stay. Edges to later
/// steps are then considered in step order, each list in order, and the one
/// that would close a cycle (the back edge against plan order) is dropped.
/// Lists shrink in place, keeping their order.
pub fn repair(alloc: Allocator, deps: [][]u32) !void {
    const n = deps.len;
    for (deps, 0..) |*list, index| {
        var kept: usize = 0;
        for (list.*) |dep| {
            if (dep >= n or dep == index) continue;
            if (std.mem.findScalar(u32, list.*[0..kept], dep) != null) continue;
            list.*[kept] = dep;
            kept += 1;
        }
        list.* = list.*[0..kept];
    }
    // Edges accepted so far; forward edges start unaccepted until decided.
    const accepted = try alloc.alloc([]bool, n);
    defer alloc.free(accepted);
    var flags_arena = std.heap.ArenaAllocator.init(alloc);
    defer flags_arena.deinit();
    for (deps, accepted, 0..) |list, *flags, index| {
        flags.* = try flags_arena.allocator().alloc(bool, list.len);
        for (list, flags.*) |dep, *flag| flag.* = dep < index;
    }
    const seen = try alloc.alloc(bool, n);
    defer alloc.free(seen);
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(alloc);
    for (deps, accepted, 0..) |list, flags, index| {
        for (list, flags) |dep, *flag| {
            if (dep < index) continue;
            // Step `index` after `dep` closes a cycle iff `dep` already
            // depends on `index` through accepted edges.
            @memset(seen, false);
            stack.clearRetainingCapacity();
            try stack.append(alloc, dep);
            seen[dep] = true;
            var cycle = false;
            while (stack.pop()) |step| {
                if (step == index) {
                    cycle = true;
                    break;
                }
                for (deps[step], accepted[step]) |next, ok| {
                    if (!ok or seen[next]) continue;
                    seen[next] = true;
                    try stack.append(alloc, next);
                }
            }
            flag.* = !cycle;
        }
    }
    for (deps, accepted) |*list, flags| {
        var kept: usize = 0;
        for (list.*, flags) |dep, ok| {
            if (!ok) continue;
            list.*[kept] = dep;
            kept += 1;
        }
        list.* = list.*[0..kept];
    }
}

/// Derived readiness per step. `deps` must be acyclic (see `repair`).
/// Caller owns the result.
pub fn readiness(alloc: Allocator, status: []const Status, deps: []const []const u32) ![]Readiness {
    std.debug.assert(status.len == deps.len);
    const out = try alloc.alloc(Readiness, status.len);
    errdefer alloc.free(out);
    const known = try alloc.alloc(bool, status.len);
    defer alloc.free(known);
    @memset(known, false);
    for (0..status.len) |index| _ = try resolve(alloc, status, deps, out, known, @intCast(index));
    return out;
}

fn resolve(alloc: Allocator, status: []const Status, deps: []const []const u32, out: []Readiness, known: []bool, start: u32) !Readiness {
    if (known[start]) return out[start];
    // Iterative post-order so long chains cannot overflow the stack.
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(alloc);
    try stack.append(alloc, start);
    while (stack.items.len > 0) {
        const step = stack.items[stack.items.len - 1];
        if (known[step]) {
            _ = stack.pop();
            continue;
        }
        var pending_dep = false;
        for (deps[step]) |dep| {
            if (!known[dep]) {
                try stack.append(alloc, dep);
                pending_dep = true;
            }
        }
        if (pending_dep) continue;
        out[step] = classify(status, deps, out, step);
        known[step] = true;
        _ = stack.pop();
    }
    return out[start];
}

fn classify(status: []const Status, deps: []const []const u32, out: []const Readiness, step: u32) Readiness {
    switch (status[step]) {
        .active => return .active,
        .done => return .done,
        .failed => return .failed,
        .pending => {},
    }
    var waiting = false;
    for (deps[step]) |dep| switch (out[dep]) {
        .failed, .blocked => return .blocked,
        .done => {},
        .active, .ready, .waiting => waiting = true,
    };
    return if (waiting) .waiting else .ready;
}

/// Topological layer per step: 0 without dependencies, otherwise one more
/// than its deepest dependency. `deps` must be acyclic. Caller owns the result.
pub fn layers(alloc: Allocator, deps: []const []const u32) ![]u32 {
    const out = try alloc.alloc(u32, deps.len);
    errdefer alloc.free(out);
    const known = try alloc.alloc(bool, deps.len);
    defer alloc.free(known);
    @memset(known, false);
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(alloc);
    for (0..deps.len) |root| {
        if (known[root]) continue;
        try stack.append(alloc, @intCast(root));
        while (stack.items.len > 0) {
            const step = stack.items[stack.items.len - 1];
            if (known[step]) {
                _ = stack.pop();
                continue;
            }
            var pending_dep = false;
            var layer: u32 = 0;
            for (deps[step]) |dep| {
                if (!known[dep]) {
                    try stack.append(alloc, dep);
                    pending_dep = true;
                } else layer = @max(layer, out[dep] + 1);
            }
            if (pending_dep) continue;
            out[step] = layer;
            known[step] = true;
            _ = stack.pop();
        }
    }
    return out;
}

/// A checklist's dependency graph with derived readiness and topological layers.
pub const ChecklistGraph = struct {
    deps: []const []const u32,
    readiness: []const Readiness,
    layers: []const u32,
    arena: std.heap.ArenaAllocator,

    pub fn init(alloc: Allocator, checklist: types.TurnChecklist) !ChecklistGraph {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const lists = try arena.alloc([]u32, checklist.steps.len);
        const status = try arena.alloc(Status, checklist.steps.len);
        for (checklist.steps, lists, status) |step, *list, *state| {
            state.* = switch (step.state) {
                .pending => .pending,
                .active => .active,
                .done => .done,
                .failed => .failed,
            };
            list.* = try arena.alloc(u32, step.after.len);
            var count: usize = 0;
            for (step.after) |key| {
                const dep = stepIndex(checklist, key) orelse continue;
                list.*[count] = @intCast(dep);
                count += 1;
            }
            list.* = list.*[0..count];
        }
        try repair(arena, lists);
        return .{
            .deps = lists,
            .readiness = try readiness(arena, status, lists),
            .layers = try layers(arena, lists),
            .arena = arena_state,
        };
    }

    pub fn deinit(self: *ChecklistGraph) void {
        self.arena.deinit();
    }

    pub fn hasWorkableStep(self: *const ChecklistGraph) bool {
        for (self.readiness) |value| if (value == .active or value == .ready) return true;
        return false;
    }

    pub fn currentStep(self: *const ChecklistGraph) ?usize {
        for (self.readiness, 0..) |value, index| if (value == .active) return index;
        for (self.readiness, 0..) |value, index| if (value == .ready) return index;
        return null;
    }

    pub fn failedBlocker(self: *const ChecklistGraph) ?usize {
        var step = std.mem.findScalar(Readiness, self.readiness, .blocked) orelse return null;
        while (true) {
            var next: ?usize = null;
            for (self.deps[step]) |dep| switch (self.readiness[dep]) {
                .failed => return dep,
                .blocked => if (next == null) {
                    next = dep;
                },
                else => {},
            };
            step = next.?;
        }
    }
};

fn stepIndex(checklist: types.TurnChecklist, key: []const u8) ?usize {
    for (checklist.steps, 0..) |step, index| {
        if (std.mem.eql(u8, step.key, key)) return index;
    }
    return null;
}

// Tests

const testing = std.testing;

test "plan_dag repair drops unknown, self, duplicate, and back edges" {
    const alloc = testing.allocator;
    var a = [_]u32{ 2, 0, 9 }; // 0 after 2 (forward); self and unknown dropped
    var b = [_]u32{ 0, 0 }; // 1 after 0; duplicate dropped
    var c = [_]u32{ 1, 0 }; // 2 after 1 and 0
    var d = [_]u32{4}; // 3 after 4, and 4 after 3: a two-step cycle
    var e = [_]u32{3};
    var deps = [_][]u32{ &a, &b, &c, &d, &e };
    try repair(alloc, &deps);
    // Backward edges always stay; the forward edges 0 -> 2 and 3 -> 4 close
    // cycles against them and are dropped.
    try testing.expectEqualSlices(u32, &.{}, deps[0]);
    try testing.expectEqualSlices(u32, &.{0}, deps[1]);
    try testing.expectEqualSlices(u32, &.{ 1, 0 }, deps[2]);
    try testing.expectEqualSlices(u32, &.{}, deps[3]);
    try testing.expectEqualSlices(u32, &.{3}, deps[4]);

    // A forward edge that closes no cycle stays.
    var f = [_]u32{1};
    var g = [_]u32{};
    var forward = [_][]u32{ &f, &g };
    try repair(alloc, &forward);
    try testing.expectEqualSlices(u32, &.{1}, forward[0]);
}

test "plan_dag readiness and layers follow dependency states" {
    const alloc = testing.allocator;
    // 0 done, 1 failed, 2 after 0 (ready), 3 after 1 (blocked), 4 after 3
    // (blocked transitively), 5 after 2 (waiting), 6 active.
    const status = [_]Status{ .done, .failed, .pending, .pending, .pending, .pending, .active };
    const deps = [_][]const u32{ &.{}, &.{}, &.{0}, &.{1}, &.{3}, &.{2}, &.{} };
    const ready = try readiness(alloc, &status, &deps);
    defer alloc.free(ready);
    try testing.expectEqualSlices(Readiness, &.{ .done, .failed, .ready, .blocked, .blocked, .waiting, .active }, ready);
    const layer = try layers(alloc, &deps);
    defer alloc.free(layer);
    try testing.expectEqualSlices(u32, &.{ 0, 0, 1, 1, 2, 2, 0 }, layer);
}

test "ChecklistGraph resolves keys, repairs cycles, and derives readiness and layers" {
    const steps = [_]types.TurnChecklistStep{
        .{ .key = "read", .label = "Read code", .state = .done, .after = &.{ "missing", "merge" } },
        .{ .key = "flag", .label = "Add flag", .state = .pending, .after = &.{"read"} },
        .{ .key = "config", .label = "Add config", .state = .active, .after = &.{"read"} },
        .{ .key = "merge", .label = "Run tests", .state = .pending, .after = &.{ "flag", "config" } },
    };
    const checklist: types.TurnChecklist = .{ .goal = "Ship change", .steps = &steps };
    var graph = try ChecklistGraph.init(testing.allocator, checklist);
    defer graph.deinit();

    try testing.expectEqualSlices(u32, &.{}, graph.deps[0]);
    try testing.expectEqualSlices(u32, &.{0}, graph.deps[1]);
    try testing.expectEqualSlices(u32, &.{0}, graph.deps[2]);
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, graph.deps[3]);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 1, 2 }, graph.layers);
    try testing.expectEqualSlices(Readiness, &.{ .done, .ready, .active, .waiting }, graph.readiness);
    try testing.expect(graph.hasWorkableStep());
    // Active step takes priority over earlier ready step.
    try testing.expectEqual(@as(?usize, 2), graph.currentStep());
    try testing.expectEqual(@as(?usize, null), graph.failedBlocker());
}

test "ChecklistGraph failedBlocker follows transitive blocked edges to failed step" {
    const steps = [_]types.TurnChecklistStep{
        .{ .key = "build", .label = "Build", .state = .failed },
        .{ .key = "unit", .label = "Unit tests", .state = .pending, .after = &.{"build"} },
        .{ .key = "deploy", .label = "Deploy", .state = .pending, .after = &.{"unit"} },
    };
    const checklist: types.TurnChecklist = .{ .goal = "Release", .steps = &steps };
    var graph = try ChecklistGraph.init(testing.allocator, checklist);
    defer graph.deinit();

    try testing.expectEqualSlices(Readiness, &.{ .failed, .blocked, .blocked }, graph.readiness);
    try testing.expect(!graph.hasWorkableStep());
    try testing.expectEqual(@as(?usize, null), graph.currentStep());
    try testing.expectEqual(@as(?usize, 0), graph.failedBlocker());
}
