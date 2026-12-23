const std = @import("std");
const test_tier = @import("test_tier");
const t = @import("types.zig");
const layout = @import("layout.zig").layout;
const display_width = @import("../../core/shared/display_width.zig");
const Canvas = @import("canvas.zig").Canvas;

const directions = [_]t.Direction{ .left_to_right, .top_to_bottom };

// Inclusive rectangles cover every box and route cell, including borders.
const Rect = struct {
    left: usize,
    top: usize,
    right: usize,
    bottom: usize,

    fn box(node: t.Placed) Rect {
        return .{ .left = node.x, .top = node.y, .right = @as(usize, node.x) + node.width - 1, .bottom = @as(usize, node.y) + node.height - 1 };
    }

    fn intersection(a: Rect, b: Rect) ?Rect {
        const overlap = Rect{ .left = @max(a.left, b.left), .top = @max(a.top, b.top), .right = @min(a.right, b.right), .bottom = @min(a.bottom, b.bottom) };
        return if (overlap.left <= overlap.right and overlap.top <= overlap.bottom) overlap else null;
    }

    fn segment(a: t.Point, b: t.Point) Rect {
        return .{ .left = @min(a.x, b.x), .top = @min(a.y, b.y), .right = @max(a.x, b.x), .bottom = @max(a.y, b.y) };
    }

    fn adjacentOutside(self: Rect, point: t.Point) bool {
        const x: usize = point.x;
        const y: usize = point.y;
        return (y >= self.top and y <= self.bottom and (x + 1 == self.left or x == self.right + 1)) or
            (x >= self.left and x <= self.right and (y + 1 == self.top or y == self.bottom + 1));
    }
};

fn placedById(result: t.Layout, id: t.NodeId) !t.Placed {
    for (result.nodes) |node| if (node.id == id) return node;
    return error.TestExpectedPlacedNode;
}

fn labelRect(route: t.Route, edge: t.Edge) ?Rect {
    const at = route.label_at orelse return null;
    const cells = display_width.visibleWidth(edge.label);
    // Canvas.label blanks one terminal cell on each side of the text.
    return .{ .left = @as(usize, at.x) - 1, .top = at.y, .right = @as(usize, at.x) + cells, .bottom = at.y };
}

fn expectInvariants(input: t.Input, result: t.Layout) !void {
    try std.testing.expectEqual(input.nodes.len, result.nodes.len);
    try std.testing.expectEqual(input.edges.len, result.routes.len);
    for (input.nodes) |original| {
        var occurrences: usize = 0;
        for (result.nodes) |node| {
            if (node.id != original.id) continue;
            occurrences += 1;
            try std.testing.expectEqual(original.width, node.width);
            try std.testing.expectEqual(original.height, node.height);
        }
        try std.testing.expectEqual(@as(usize, 1), occurrences);
    }
    for (result.nodes, 0..) |node, i| {
        const box = Rect.box(node);
        try std.testing.expect(box.right < result.width and box.bottom < result.height);
        for (result.nodes[0..i]) |other| try std.testing.expect(box.intersection(Rect.box(other)) == null);
    }

    const seen = try std.testing.allocator.alloc(bool, input.edges.len);
    defer std.testing.allocator.free(seen);
    @memset(seen, false);
    for (result.routes) |route| {
        try std.testing.expect(route.edge_index < input.edges.len);
        try std.testing.expect(!seen[route.edge_index]);
        seen[route.edge_index] = true;
        const edge = input.edges[route.edge_index];
        try std.testing.expect(route.points.len >= 2);
        const start = route.points[0];
        const end = route.points[route.points.len - 1];
        try std.testing.expect(Rect.box(try placedById(result, edge.from)).adjacentOutside(start));
        try std.testing.expect(Rect.box(try placedById(result, edge.to)).adjacentOutside(end));
        for (route.points) |point| try std.testing.expect(point.x < result.width and point.y < result.height);
        for (route.points[0 .. route.points.len - 1], route.points[1..]) |a, b| {
            try std.testing.expect((a.x == b.x) != (a.y == b.y));
            const segment = Rect.segment(a, b);
            for (result.nodes) |node| try std.testing.expect(segment.intersection(Rect.box(node)) == null);
        }
        if (route.label_at) |at| {
            try std.testing.expect(display_width.visibleWidth(edge.label) > 0);
            try std.testing.expect(at.x > 0);
            const label = labelRect(route, edge).?;
            try std.testing.expect(label.right < result.width and label.bottom < result.height);
            for (result.nodes) |node| try std.testing.expect(label.intersection(Rect.box(node)) == null);
            var inside_horizontal = false;
            var first: usize = 0;
            while (first + 1 < route.points.len) {
                const row = route.points[first].y;
                if (route.points[first + 1].y != row) {
                    first += 1;
                    continue;
                }
                // Intermediate collinear waypoints do not split the clean
                // horizontal run available to the label and its padding.
                var last = first + 1;
                var left = @min(route.points[first].x, route.points[last].x);
                var right = @max(route.points[first].x, route.points[last].x);
                while (last + 1 < route.points.len and route.points[last + 1].y == row) {
                    last += 1;
                    left = @min(left, route.points[last].x);
                    right = @max(right, route.points[last].x);
                }
                if (at.y == row and label.left > left and label.right < right) inside_horizontal = true;
                first = last;
            }
            try std.testing.expect(inside_horizontal);
            for (result.routes) |other| {
                if (other.edge_index == route.edge_index) continue;
                for (other.points[0 .. other.points.len - 1], other.points[1..]) |a, b| {
                    try std.testing.expect(label.intersection(Rect.segment(a, b)) == null);
                }
            }
        }
    }
    for (seen) |routed| try std.testing.expect(routed);
    for (result.routes, 0..) |route, i| {
        const label = labelRect(route, input.edges[route.edge_index]) orelse continue;
        for (result.routes[0..i]) |other| {
            const other_label = labelRect(other, input.edges[other.edge_index]) orelse continue;
            try std.testing.expect(label.intersection(other_label) == null);
        }
    }
}

fn checkedLayout(input: t.Input) !t.Layout {
    const result = try layout(std.testing.allocator, input);
    errdefer result.deinit(std.testing.allocator);
    try expectInvariants(input, result);
    const repeated = try layout(std.testing.allocator, input);
    defer repeated.deinit(std.testing.allocator);
    // Deep equality compares values and slice contents, not allocation addresses
    // or undefined structure padding.
    try std.testing.expectEqualDeep(result, repeated);
    return result;
}

fn major(node: t.Placed, direction: t.Direction) usize {
    return if (direction == .left_to_right) node.x else node.y;
}

fn expectBefore(result: t.Layout, before: t.NodeId, after: t.NodeId, direction: t.Direction) !void {
    const a = try placedById(result, before);
    const b = try placedById(result, after);
    const extent = if (direction == .left_to_right) a.width else a.height;
    try std.testing.expect(major(a, direction) + extent <= major(b, direction));
}

const fixture_nodes = [_]t.Node{
    .{ .id = 90, .width = 9, .height = 3 },
    .{ .id = 7, .width = 2, .height = 8 },
    .{ .id = 301, .width = 17, .height = 2 },
    .{ .id = 42, .width = 5, .height = 5 },
    .{ .id = 600, .width = 4, .height = 4 },
};

test "graph layout fixed chain diamond and fan place every edge source before its target" {
    const Case = struct { nodes: []const t.Node, edges: []const t.Edge, parallel: ?[2]t.NodeId = null };
    const cases = [_]Case{
        // A long labeled edge skips ranks.
        .{
            .nodes = fixture_nodes[0..4],
            .edges = &.{
                .{ .from = 90, .to = 7 },   .{ .from = 7, .to = 301 },
                .{ .from = 301, .to = 42 }, .{ .from = 90, .to = 42, .label = "long" },
            },
        },
        .{
            .nodes = fixture_nodes[0..4],
            .edges = &.{
                .{ .from = 90, .to = 7 }, .{ .from = 90, .to = 301 },
                .{ .from = 7, .to = 42 }, .{ .from = 301, .to = 42 },
            },
            .parallel = .{ 7, 301 },
        },
        // Fan out, fan in, and a repeated labeled edge route in parallel.
        .{
            .nodes = &fixture_nodes,
            .edges = &.{
                .{ .from = 90, .to = 7 },                   .{ .from = 90, .to = 301 },  .{ .from = 90, .to = 42 },
                .{ .from = 7, .to = 600 },                  .{ .from = 301, .to = 600 }, .{ .from = 42, .to = 600 },
                .{ .from = 90, .to = 7, .label = "again" },
            },
        },
    };
    for (cases) |case| {
        for (directions) |direction| {
            const result = try checkedLayout(.{ .nodes = case.nodes, .edges = case.edges, .direction = direction });
            defer result.deinit(std.testing.allocator);
            for (case.edges) |edge| try expectBefore(result, edge.from, edge.to, direction);
            if (case.parallel) |pair| try std.testing.expectEqual(
                major(try placedById(result, pair[0]), direction),
                major(try placedById(result, pair[1]), direction),
            );
        }
    }
}

test "graph layout cycles and self loops route cleanly in fixed and compact modes" {
    const compact_nodes = [_]t.Node{
        .{ .id = 1, .width = 5, .height = 3 },
        .{ .id = 2, .width = 5, .height = 3 },
        .{ .id = 3, .width = 5, .height = 3 },
    };
    const Case = struct { nodes: []const t.Node, edges: []const t.Edge, compact: bool };
    const cases = [_]Case{
        .{
            .nodes = fixture_nodes[0..3],
            .edges = &.{
                .{ .from = 90, .to = 7 }, .{ .from = 7, .to = 301 }, .{ .from = 301, .to = 90 },
                .{ .from = 7, .to = 90 },
            },
            .compact = false,
        },
        .{ .nodes = &compact_nodes, .edges = &.{ .{ .from = 1, .to = 2 }, .{ .from = 2, .to = 3 }, .{ .from = 3, .to = 1 } }, .compact = true },
        .{ .nodes = compact_nodes[0..1], .edges = &.{.{ .from = 1, .to = 1 }}, .compact = true },
    };
    for (cases) |case| {
        for (directions) |direction| {
            const result = try checkedLayout(.{ .nodes = case.nodes, .edges = case.edges, .direction = direction, .compact = case.compact });
            result.deinit(std.testing.allocator);
        }
    }
}

fn routeByEdge(result: t.Layout, edge_index: usize) !t.Route {
    for (result.routes) |route| if (route.edge_index == edge_index) return route;
    return error.TestExpectedRoute;
}

fn routingPoint(point: t.Point, direction: t.Direction) t.Point {
    return if (direction == .left_to_right) point else .{ .x = point.y, .y = point.x };
}

test "graph layout three sources share the final outside target port and trunk" {
    const nodes = [_]t.Node{
        .{ .id = 1, .width = 5, .height = 5 }, .{ .id = 2, .width = 5, .height = 5 },
        .{ .id = 3, .width = 5, .height = 5 }, .{ .id = 4, .width = 5, .height = 5 },
    };
    const edges = [_]t.Edge{ .{ .from = 1, .to = 4 }, .{ .from = 2, .to = 4 }, .{ .from = 3, .to = 4 } };
    for (directions) |direction| {
        const result = try checkedLayout(.{ .nodes = &nodes, .edges = &edges, .direction = direction });
        defer result.deinit(std.testing.allocator);
        const first = try routeByEdge(result, 0);
        const port = first.points[first.points.len - 1];
        var channel: ?u16 = null;
        var previous_span: ?Rect = null;
        var shared_length: usize = 0;
        var vertical_segments: usize = 0;
        for (result.routes) |route| {
            try std.testing.expectEqualDeep(port, route.points[route.points.len - 1]);
            for (route.points[0 .. route.points.len - 1], route.points[1..]) |raw_a, raw_b| {
                const a = routingPoint(raw_a, direction);
                const b = routingPoint(raw_b, direction);
                if (a.x != b.x) continue;
                if (channel) |x| try std.testing.expectEqual(x, a.x) else channel = a.x;
                const span = Rect.segment(a, b);
                if (previous_span) |previous| {
                    if (span.intersection(previous)) |overlap| shared_length += overlap.bottom - overlap.top;
                }
                previous_span = span;
                vertical_segments += 1;
            }
        }
        try std.testing.expect(vertical_segments >= 2);
        try std.testing.expect(shared_length > 0);
    }
}

test "graph layout long routes reuse compatible shared target dummy paths" {
    const nodes = [_]t.Node{
        .{ .id = 1, .width = 5, .height = 5 }, .{ .id = 2, .width = 5, .height = 5 },
        .{ .id = 3, .width = 5, .height = 5 }, .{ .id = 4, .width = 5, .height = 5 },
        .{ .id = 5, .width = 5, .height = 5 }, .{ .id = 6, .width = 5, .height = 5 },
    };
    const edges = [_]t.Edge{
        .{ .from = 1, .to = 2 }, .{ .from = 2, .to = 3 }, .{ .from = 3, .to = 4 },
        .{ .from = 4, .to = 5 }, .{ .from = 5, .to = 6 }, .{ .from = 1, .to = 6 },
        .{ .from = 2, .to = 6 }, .{ .from = 1, .to = 6 },
    };
    for (directions) |direction| {
        const result = try checkedLayout(.{ .nodes = &nodes, .edges = &edges, .direction = direction });
        defer result.deinit(std.testing.allocator);
        const long = try routeByEdge(result, 5);
        const shorter = try routeByEdge(result, 6);
        const duplicate = try routeByEdge(result, 7);
        try std.testing.expectEqualDeep(long.points, duplicate.points);
        // Compare the shared geometry from rank three onward, not waypoint
        // counts: collinear dummy hops may collapse into a single segment.
        const shared_from = major(try placedById(result, 3), direction);
        var shared_horizontal: usize = 0;
        for (long.points[0 .. long.points.len - 1], long.points[1..]) |raw_a, raw_b| {
            const a = routingPoint(raw_a, direction);
            const b = routingPoint(raw_b, direction);
            var segment = Rect.segment(a, b);
            if (segment.right < shared_from) continue;
            segment.left = @max(segment.left, shared_from);
            var covered = false;
            for (shorter.points[0 .. shorter.points.len - 1], shorter.points[1..]) |raw_c, raw_d| {
                const other = Rect.segment(routingPoint(raw_c, direction), routingPoint(raw_d, direction));
                if (segment.intersection(other)) |overlap| {
                    if (std.meta.eql(segment, overlap)) covered = true;
                }
            }
            try std.testing.expect(covered);
            shared_horizontal += segment.right - segment.left;
        }
        // Require reuse across multiple ranks rather than just at the port.
        try std.testing.expect(shared_horizontal > major(try placedById(result, 5), direction) - major(try placedById(result, 4), direction));
    }
}

test "graph layout distinct overlapping parallel channels leave a blank column" {
    const nodes = [_]t.Node{
        .{ .id = 1, .width = 5, .height = 5 }, .{ .id = 2, .width = 5, .height = 5 },
        .{ .id = 3, .width = 5, .height = 5 }, .{ .id = 4, .width = 5, .height = 5 },
        .{ .id = 5, .width = 5, .height = 5 }, .{ .id = 6, .width = 5, .height = 5 },
    };
    const edges = [_]t.Edge{
        .{ .from = 1, .to = 4 }, .{ .from = 1, .to = 5 }, .{ .from = 1, .to = 6 },
        .{ .from = 2, .to = 4 }, .{ .from = 2, .to = 5 }, .{ .from = 2, .to = 6 },
        .{ .from = 3, .to = 4 }, .{ .from = 3, .to = 5 }, .{ .from = 3, .to = 6 },
    };
    for (directions) |direction| {
        const result = try checkedLayout(.{ .nodes = &nodes, .edges = &edges, .direction = direction });
        defer result.deinit(std.testing.allocator);
        var checked_pairs: usize = 0;
        for (result.routes, 0..) |route, i| {
            for (route.points[0 .. route.points.len - 1], route.points[1..]) |raw_a, raw_b| {
                const a = routingPoint(raw_a, direction);
                const b = routingPoint(raw_b, direction);
                if (a.x != b.x) continue;
                for (result.routes[0..i]) |other| {
                    if (edges[route.edge_index].to == edges[other.edge_index].to) continue;
                    for (other.points[0 .. other.points.len - 1], other.points[1..]) |raw_c, raw_d| {
                        const c = routingPoint(raw_c, direction);
                        const d = routingPoint(raw_d, direction);
                        if (c.x != d.x) continue;
                        if (@max(@min(a.y, b.y), @min(c.y, d.y)) >= @min(@max(a.y, b.y), @max(c.y, d.y))) continue;
                        try std.testing.expect(@max(a.x, c.x) - @min(a.x, c.x) >= 2);
                        checked_pairs += 1;
                    }
                }
            }
        }
        try std.testing.expect(checked_pairs > 0);
    }
}

test "graph layout fixed disconnected components and isolated nodes" {
    const edges = [_]t.Edge{ .{ .from = 90, .to = 7 }, .{ .from = 301, .to = 42 } };
    for (directions) |direction| {
        const result = try checkedLayout(.{ .nodes = &fixture_nodes, .edges = &edges, .direction = direction });
        defer result.deinit(std.testing.allocator);
        const isolated = try placedById(result, 600);
        for (result.nodes[0..4]) |node| try std.testing.expect(@as(usize, node.x) + node.width <= isolated.x);
        const edgeless = try checkedLayout(.{ .nodes = &fixture_nodes, .edges = &.{}, .direction = direction });
        defer edgeless.deinit(std.testing.allocator);
    }
}

test "graph layout parallel self loops occupy distinct lanes" {
    const nodes = [_]t.Node{.{ .id = 1, .width = 9, .height = 4 }};
    const edges = [_]t.Edge{ .{ .from = 1, .to = 1 }, .{ .from = 1, .to = 1 }, .{ .from = 1, .to = 1 } };
    for (directions) |direction| {
        const result = try checkedLayout(.{ .nodes = &nodes, .edges = &edges, .direction = direction });
        defer result.deinit(std.testing.allocator);
        for (result.routes[1..], result.routes[0..2]) |route, previous| {
            try std.testing.expect(!std.meta.eql(route.points[2], previous.points[2]));
        }
    }
}

test "graph layout fixed hints order ranks without requiring empty ranks" {
    var nodes = fixture_nodes[0..3].*;
    nodes[0].rank_hint = 5;
    nodes[1].rank_hint = 1;
    const edges = [_]t.Edge{ .{ .from = 90, .to = 301 }, .{ .from = 7, .to = 301 } };
    for (directions) |direction| {
        const result = try checkedLayout(.{ .nodes = &nodes, .edges = &edges, .direction = direction });
        defer result.deinit(std.testing.allocator);
        try expectBefore(result, 7, 90, direction);
        try expectBefore(result, 90, 301, direction);
    }
}

test "graph layout padded labels fit horizontal interiors and avoid routes boxes and other padding" {
    const edges = [_]t.Edge{
        .{ .from = 90, .to = 7, .label = "\u{754c}" },
        .{ .from = 90, .to = 7, .label = "e\u{301}" },
        .{ .from = 90, .to = 7, .label = "\u{1f600}" },
        .{ .from = 7, .to = 301, .label = "ascii" },
    };
    for (directions) |direction| {
        const result = try checkedLayout(.{ .nodes = fixture_nodes[0..3], .edges = &edges, .direction = direction, .rank_gap = 24, .node_gap = 12 });
        defer result.deinit(std.testing.allocator);
        if (direction == .left_to_right) {
            // Optional labels may be suppressed when crowded, but this wide
            // horizontal channel must exercise actual label geometry.
            var labels: usize = 0;
            for (result.routes) |route| if (route.label_at != null) {
                labels += 1;
            };
            try std.testing.expect(labels > 0);
        }
    }
}

test "graph layout compact unequal chains share exact integer centers" {
    const nodes = [_]t.Node{
        .{ .id = 1, .width = 9, .height = 3 },
        .{ .id = 2, .width = 10, .height = 4 },
        .{ .id = 3, .width = 5, .height = 3 },
    };
    const edges = [_]t.Edge{ .{ .from = 1, .to = 2 }, .{ .from = 2, .to = 3 } };
    for (directions) |direction| {
        const result = try checkedLayout(.{ .nodes = &nodes, .edges = &edges, .direction = direction, .compact = true });
        defer result.deinit(std.testing.allocator);
        const first = result.nodes[0];
        const center = if (direction == .left_to_right) first.y + first.height / 2 else first.x + first.width / 2;
        for (result.nodes) |node| {
            try std.testing.expectEqual(center, if (direction == .left_to_right) node.y + node.height / 2 else node.x + node.width / 2);
        }
        for (result.nodes[0..2], result.nodes[1..]) |a, b| {
            const extent = if (direction == .left_to_right) a.width else a.height;
            try std.testing.expectEqual(@as(usize, if (direction == .left_to_right) 4 else 2), major(b, direction) - major(a, direction) - extent);
        }
        for (result.routes) |route| try std.testing.expectEqual(@as(usize, 2), route.points.len);
    }
}

test "graph layout compact branch centers nodes within ranks and rank groups" {
    const nodes = [_]t.Node{
        .{ .id = 1, .width = 7, .height = 3 },
        .{ .id = 2, .width = 5, .height = 3 },
        .{ .id = 3, .width = 10, .height = 4 },
    };
    const edges = [_]t.Edge{ .{ .from = 1, .to = 2 }, .{ .from = 1, .to = 3 } };
    for (directions) |direction| {
        const result = try checkedLayout(.{ .nodes = &nodes, .edges = &edges, .direction = direction, .compact = true });
        defer result.deinit(std.testing.allocator);
        const root_node = result.nodes[0];
        const a = result.nodes[1];
        const b = result.nodes[2];
        const extent_a = if (direction == .left_to_right) a.width else a.height;
        const extent_b = if (direction == .left_to_right) b.width else b.height;
        try std.testing.expectEqual(major(a, direction) + extent_a / 2, major(b, direction) + extent_b / 2);
        const start = if (direction == .left_to_right) @min(a.y, b.y) else @min(a.x, b.x);
        const end = if (direction == .left_to_right) @max(a.y + a.height, b.y + b.height) else @max(a.x + a.width, b.x + b.width);
        const center = if (direction == .left_to_right) root_node.y + root_node.height / 2 else root_node.x + root_node.width / 2;
        try std.testing.expectEqual(center, start + (end - start) / 2);
    }
}

test "graph layout compact horizontal gaps reserve only their own labels" {
    const nodes = [_]t.Node{
        .{ .id = 1, .width = 5, .height = 3 },
        .{ .id = 2, .width = 5, .height = 3 },
        .{ .id = 3, .width = 5, .height = 3 },
    };
    const edges = [_]t.Edge{ .{ .from = 1, .to = 2, .label = "long" }, .{ .from = 2, .to = 3, .label = "界" } };
    const result = try checkedLayout(.{ .nodes = &nodes, .edges = &edges, .compact = true });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 8), result.nodes[1].x - result.nodes[0].x - result.nodes[0].width);
    try std.testing.expectEqual(@as(u16, 6), result.nodes[2].x - result.nodes[1].x - result.nodes[1].width);
    for (result.routes) |route| try std.testing.expect(route.label_at != null);
}

test "graph layout compact rejects unrelated merged lanes" {
    const nodes = [_]t.Node{
        .{ .id = 1, .width = 5, .height = 3 },
        .{ .id = 2, .width = 5, .height = 3 },
        .{ .id = 3, .width = 5, .height = 3 },
        .{ .id = 4, .width = 5, .height = 3 },
        .{ .id = 5, .width = 5, .height = 3 },
    };
    try std.testing.expectError(error.CompactLayoutUnavailable, layout(std.testing.allocator, .{
        .nodes = &nodes,
        .edges = &.{
            .{ .from = 1, .to = 3 }, .{ .from = 1, .to = 4 }, .{ .from = 1, .to = 5 },
            .{ .from = 2, .to = 3 }, .{ .from = 2, .to = 4 }, .{ .from = 2, .to = 5 },
        },
        .direction = .top_to_bottom,
        .compact = true,
    }));
}

fn randomGraph(nodes: []t.Node, edges: []t.Edge, seed: u64, disconnected: bool) t.Input {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const labels = [_][]const u8{ "", "a", "edge", "\u{754c}", "e\u{301}", "\u{1f600}", "a longer label" };
    for (nodes, 0..) |*node, i| {
        node.* = .{
            .id = @intCast(i * 7 + 11),
            .width = random.intRangeAtMost(u16, 2, 24),
            .height = random.intRangeAtMost(u16, 2, 11),
            .rank_hint = if (random.intRangeLessThan(u8, 0, 5) == 0) random.intRangeAtMost(u16, 0, 12) else null,
        };
    }
    // One isolated node and two independent partitions guarantee disconnected
    // coverage rather than hoping random edge selection happens to produce it.
    const active = if (disconnected and nodes.len > 3) nodes.len - 1 else nodes.len;
    const split = if (disconnected and active > 1) active / 2 else active;
    for (edges, 0..) |*edge, i| {
        var from = random.intRangeLessThan(usize, 0, active);
        var to = if (from < split) random.intRangeLessThan(usize, 0, split) else random.intRangeLessThan(usize, split, active);
        if (i == 0) to = from;
        if (split >= 3 and i >= 1 and i <= 3) {
            from = i - 1;
            to = i % 3;
        }
        edge.* = .{
            .from = nodes[from].id,
            .to = nodes[to].id,
            .label = labels[random.intRangeLessThan(usize, 0, labels.len)],
        };
    }
    return .{
        .nodes = nodes,
        .edges = edges,
        .direction = if (seed % 2 == 0) .left_to_right else .top_to_bottom,
        .node_gap = random.intRangeAtMost(u16, 0, 8),
        .rank_gap = random.intRangeAtMost(u16, 0, 16),
    };
}

/// One case of the seeded matrix, identified by its node count.
fn expectRandomGraphCase(nodes: *[200]t.Node, edges: *[400]t.Edge, node_count: usize) !void {
    const seed = 0x6a09e667f3bcc900 + @as(u64, @intCast(node_count));
    var prng = std.Random.DefaultPrng.init(seed);
    const edge_count = if (node_count == 200) 400 else if (node_count % 17 == 0) 0 else prng.random().intRangeAtMost(usize, 1, 400);
    const input = randomGraph(nodes[0..node_count], edges[0..edge_count], seed, node_count % 5 == 0);
    errdefer std.debug.print("graph layout random case: seed={x}, nodes={d}, edges={d}, direction={s}\n", .{ seed, node_count, edge_count, @tagName(input.direction) });
    const result = try checkedLayout(input);
    result.deinit(std.testing.allocator);
}

// Small members of the full matrix: edgeless (17), a lone self loop (35),
// forced cycles with self loops in both directions (9, 14, 19, 29, 39), and
// isolated-node disconnected partitions (10, 35).
const fast_random_graph_node_counts = [_]usize{ 9, 10, 14, 17, 19, 29, 35, 39 };

test "graph layout small seeded random graphs satisfy geometric invariants and determinism" {
    var nodes: [200]t.Node = undefined;
    var edges: [400]t.Edge = undefined;
    for (fast_random_graph_node_counts) |node_count| try expectRandomGraphCase(&nodes, &edges, node_count);
}

test "graph layout 200 seeded random graphs satisfy geometric invariants and determinism" {
    try test_tier.requireSlow();
    var nodes: [200]t.Node = undefined;
    var edges: [400]t.Edge = undefined;
    // The fast test above already covers its node counts.
    for (1..201) |node_count| {
        if (std.mem.findScalar(usize, &fast_random_graph_node_counts, node_count) != null) continue;
        try expectRandomGraphCase(&nodes, &edges, node_count);
    }
}

fn routeTouches(route: t.Route, point: t.Point) bool {
    for (route.points[0 .. route.points.len - 1], route.points[1..]) |a, b| {
        if (a.x == b.x and point.x == a.x and point.y >= @min(a.y, b.y) and point.y <= @max(a.y, b.y)) return true;
        if (a.y == b.y and point.y == a.y and point.x >= @min(a.x, b.x) and point.x <= @max(a.x, b.x)) return true;
    }
    return false;
}

fn expectSeededRouteSet(seed: usize) !void {
    var paths: [24][3]t.Point = undefined;
    var routes: [24]t.Route = undefined;
    var prng = std.Random.DefaultPrng.init(0x510e527fade682d1 + seed);
    const random = prng.random();
    for (&paths, &routes, 0..) |*path, *route, i| {
        var from = t.Point{ .x = random.intRangeLessThan(u16, 0, 32), .y = random.intRangeLessThan(u16, 0, 16) };
        var to = t.Point{ .x = random.intRangeLessThan(u16, 0, 32), .y = random.intRangeLessThan(u16, 0, 16) };
        if (i > 0 and i % 3 == 1) from = paths[i - 1][0];
        if (i > 0 and i % 3 == 2) to = paths[i - 1][2];
        path.* = .{ from, .{ .x = to.x, .y = from.y }, to };
        route.* = .{ .edge_index = @intCast(i), .points = path, .label_at = null };
    }
    // This shared source must remain a genuine four-way junction even
    // when unrelated later routes pass through the same cell.
    paths[0] = .{ .{ .x = 0, .y = 8 }, .{ .x = 16, .y = 8 }, .{ .x = 16, .y = 0 } };
    paths[1] = .{ .{ .x = 0, .y = 8 }, .{ .x = 16, .y = 8 }, .{ .x = 16, .y = 15 } };
    paths[2] = .{ .{ .x = 0, .y = 8 }, .{ .x = 16, .y = 8 }, .{ .x = 31, .y = 8 } };
    var canvas = try Canvas.initRoutes(std.testing.allocator, 32, 16, &routes);
    defer canvas.deinit();
    // Five is coprime to 24: visit every route in a seed-dependent order.
    for (0..routes.len) |step| canvas.drawRoute(routes[(step * 5 + seed) % routes.len], 0, false, false);
    try std.testing.expectEqual(@as(u21, '┼'), canvas.cell(16, 8).codepoint);
    for (0..16) |y| for (0..32) |x| {
        if (canvas.cell(@intCast(x), @intCast(y)).codepoint != '┼') continue;
        const point = t.Point{ .x = @intCast(x), .y = @intCast(y) };
        var shared = false;
        for (routes, 0..) |route, i| {
            if (!routeTouches(route, point)) continue;
            for (routes[0..i]) |other| {
                if (!routeTouches(other, point)) continue;
                if (std.meta.eql(route.points[0], other.points[0]) or std.meta.eql(route.points[route.points.len - 1], other.points[other.points.len - 1])) shared = true;
            }
        }
        try std.testing.expect(shared);
    };
}

// Small canvases exercise every painted cell without allocating the huge
// scrollable raster of the 200-node layout geometry tests above.
test "graph canvas eight seeded route sets never join unrelated crossings" {
    // The first seeds of the full matrix, each with a distinct draw order.
    for (0..8) |seed| try expectSeededRouteSet(seed);
}

test "graph canvas 200 seeded route sets never join unrelated crossings" {
    try test_tier.requireSlow();
    // Seeds 0..8 run in the fast test above.
    for (8..200) |seed| try expectSeededRouteSet(seed);
}
