const std = @import("std");
const t = @import("types.zig");
const display_width = @import("../../core/shared/display_width.zig");

// Half-open cell intervals keep padding and intersection checks identical.
const Interval = struct {
    start: usize,
    end: usize,

    fn less_than(_: void, a: Interval, b: Interval) bool {
        return a.start < b.start or (a.start == b.start and a.end < b.end);
    }
};

const Bounds = struct {
    left: u16 = std.math.maxInt(u16),
    top: u16 = std.math.maxInt(u16),
    right: u16 = 0,
    bottom: u16 = 0,

    fn intersects(self: Bounds, span: Interval, row: usize) bool {
        return row >= self.top and row <= self.bottom and self.left < span.end and self.right >= span.start;
    }
};

/// Places labels after every node and orthogonal route has its final position.
/// edge_index must refer to edges. Coordinates identify the first text cell;
/// the caller must also blank the cell immediately before and after the text.
/// Temporary storage is released on return, including allocation failure.
/// Unplaceable labels remain null. Selection is deterministic: first horizontal
/// run in route order, then its leftmost clean gap, regardless of travel direction.
pub fn place(alloc: std.mem.Allocator, nodes: []const t.Placed, routes: []t.Route, edges: []const t.Edge) !void {
    var blockers: std.ArrayList(Interval) = .empty;
    defer blockers.deinit(alloc);
    var bounds: ?[]Bounds = null;
    defer if (bounds) |items| alloc.free(items);

    for (routes, 0..) |*route, route_index| {
        const text_width = display_width.visibleWidth(edges[route.edge_index].label);
        if (text_width == 0) continue;
        const needed = text_width + 2;
        const points = route.points;
        var first: usize = 0;
        while (first + 1 < points.len) {
            const row = points[first].y;
            if (points[first + 1].y != row) {
                first += 1;
                continue;
            }
            // Collinear waypoints are not bends and must not split usable space.
            var last = first + 1;
            var left: usize = @min(points[first].x, points[last].x);
            var right: usize = @max(points[first].x, points[last].x);
            while (last + 1 < points.len and points[last + 1].y == row) {
                last += 1;
                left = @min(left, points[last].x);
                right = @max(right, points[last].x);
            }
            if (right - left > needed) {
                // Neither padding cell may erase the run's bend or endpoint.
                const span = Interval{ .start = left + 1, .end = right };
                blockers.clearRetainingCapacity();
                if (bounds == null) {
                    const items = try alloc.alloc(Bounds, routes.len);
                    for (routes, items) |other, *item| {
                        item.* = .{};
                        for (other.points) |point| {
                            item.left = @min(item.left, point.x);
                            item.top = @min(item.top, point.y);
                            item.right = @max(item.right, point.x);
                            item.bottom = @max(item.bottom, point.y);
                        }
                    }
                    bounds = items;
                }
                if (try collect_blockers(alloc, &blockers, span, row, nodes, routes, bounds.?, route_index, first, last)) {
                    first = last;
                    continue;
                }
                if (find_gap(span, blockers.items, needed)) |padding_start| {
                    route.label_at = .{ .x = @intCast(padding_start + 1), .y = row };
                    break;
                }
            }
            first = last;
        }
    }
}

// A fully covered span cannot hold a label; stop before allocating or sorting.
fn block(alloc: std.mem.Allocator, blockers: *std.ArrayList(Interval), span: Interval, start: usize, end: usize) !bool {
    if (start <= span.start and end >= span.end) return true;
    const overlap = Interval{ .start = @max(span.start, start), .end = @min(span.end, end) };
    if (overlap.start < overlap.end) try blockers.append(alloc, overlap);
    return false;
}

fn collect_blockers(
    alloc: std.mem.Allocator,
    blockers: *std.ArrayList(Interval),
    span: Interval,
    row: usize,
    nodes: []const t.Placed,
    routes: []const t.Route,
    bounds: []const Bounds,
    route_index: usize,
    first: usize,
    last: usize,
) !bool {
    for (nodes) |node| {
        // Expand the entire box by one cell, including diagonal adjacency.
        // Text AND its padding must leave this clearance around the border.
        if (row + 1 < node.y or row >= @as(usize, node.y) + node.height + 1) continue;
        if (try block(alloc, blockers, span, node.x -| 1, @as(usize, node.x) + node.width + 1)) return true;
    }
    for (routes, 0..) |other, other_index| {
        if (!bounds[other_index].intersects(span, row)) continue;
        if (other_index == route_index) {
            // Also protect endpoints inside a collinear run that doubles back.
            const endpoints = [_]t.Point{ other.points[0], other.points[other.points.len - 1] };
            for (endpoints) |point| {
                if (point.y == row and try block(alloc, blockers, span, point.x, @as(usize, point.x) + 1)) return true;
            }
        }
        for (other.points[0 .. other.points.len - 1], other.points[1..], 0..) |a, b, segment_index| {
            if (other_index == route_index and segment_index >= first and segment_index < last) continue;
            if (a.y == b.y) {
                if (a.y == row and try block(alloc, blockers, span, @min(a.x, b.x), @as(usize, @max(a.x, b.x)) + 1)) return true;
            } else if (a.x == b.x and row >= @min(a.y, b.y) and row <= @max(a.y, b.y)) {
                if (try block(alloc, blockers, span, a.x, @as(usize, a.x) + 1)) return true;
            }
        }
    }
    // Every other label, including its padding, lies on its own route. Blocking
    // all other routes therefore also reserves all labels without depending on
    // placement order or rescanning their text. Shared trunks are blocked too.
    return false;
}

fn find_gap(span: Interval, blockers: []Interval, needed: usize) ?usize {
    std.mem.sort(Interval, blockers, {}, Interval.less_than);
    var cursor = span.start;
    for (blockers) |obstacle| {
        if (obstacle.start > cursor and obstacle.start - cursor >= needed) return cursor;
        cursor = @max(cursor, obstacle.end);
    }
    return if (span.end - cursor >= needed) cursor else null;
}

fn test_route(edge_index: u32, points: []const t.Point) t.Route {
    return .{ .edge_index = edge_index, .points = points, .label_at = null };
}

fn expect_at(route: t.Route, x: u16, y: u16) !void {
    const point = route.label_at orelse return error.TestExpectedLabel;
    try std.testing.expectEqual(x, point.x);
    try std.testing.expectEqual(y, point.y);
}

test "graph labels keep both padding cells off corners and endpoints" {
    const edges = [_]t.Edge{.{ .from = 0, .to = 1, .label = "abc" }};
    var routes = [_]t.Route{test_route(0, &.{
        .{ .x = 2, .y = 0 }, .{ .x = 2, .y = 4 }, .{ .x = 8, .y = 4 }, .{ .x = 8, .y = 8 },
    })};
    try place(std.testing.allocator, &.{}, &routes, &edges);
    try expect_at(routes[0], 4, 4);

    routes[0] = test_route(0, &.{ .{ .x = 2, .y = 4 }, .{ .x = 7, .y = 4 } });
    try place(std.testing.allocator, &.{}, &routes, &edges);
    try std.testing.expect(routes[0].label_at == null);
}

test "graph labels scan beyond crossings and junctions in later routes" {
    const edges = [_]t.Edge{
        .{ .from = 0, .to = 1, .label = "abcd" }, .{ .from = 2, .to = 3 }, .{ .from = 4, .to = 5 },
    };
    var routes = [_]t.Route{
        test_route(0, &.{ .{ .x = 0, .y = 4 }, .{ .x = 22, .y = 4 } }),
        test_route(1, &.{ .{ .x = 3, .y = 0 }, .{ .x = 3, .y = 8 } }),
        test_route(2, &.{ .{ .x = 9, .y = 0 }, .{ .x = 9, .y = 4 } }),
    };
    try place(std.testing.allocator, &.{}, &routes, &edges);
    try expect_at(routes[0], 11, 4);
}

test "graph labels do not erase junctions with trailing padding or cross their own later segments" {
    const edges = [_]t.Edge{
        .{ .from = 0, .to = 1, .label = "abc" }, .{ .from = 2, .to = 3 },
    };
    var routes = [_]t.Route{
        test_route(0, &.{ .{ .x = 0, .y = 4 }, .{ .x = 10, .y = 4 } }),
        test_route(1, &.{ .{ .x = 5, .y = 0 }, .{ .x = 5, .y = 4 } }),
    };
    // Text at x=2 fits, but its trailing blank would erase the junction at x=5.
    // Neither remaining four-cell gap can hold three text cells plus padding.
    try place(std.testing.allocator, &.{}, &routes, &edges);
    try std.testing.expect(routes[0].label_at == null);

    const own = [_]t.Edge{.{ .from = 0, .to = 1, .label = "12345678" }};
    var looped = [_]t.Route{test_route(0, &.{
        .{ .x = 0, .y = 4 },  .{ .x = 20, .y = 4 }, .{ .x = 20, .y = 8 },
        .{ .x = 10, .y = 8 }, .{ .x = 10, .y = 0 },
    })};
    try place(std.testing.allocator, &.{}, &looped, &own);
    try std.testing.expect(looped[0].label_at == null);
}

test "graph labels reject shared trunks but retain exclusive spans" {
    const edges = [_]t.Edge{
        .{ .from = 0, .to = 1, .label = "trunk" }, .{ .from = 0, .to = 2, .label = "other" },
    };
    const trunk = [_]t.Point{ .{ .x = 0, .y = 4 }, .{ .x = 22, .y = 4 } };
    var routes = [_]t.Route{
        test_route(0, &trunk),
        test_route(1, &.{ .{ .x = 0, .y = 4 }, .{ .x = 8, .y = 4 }, .{ .x = 8, .y = 9 } }),
    };
    try place(std.testing.allocator, &.{}, &routes, &edges);
    try expect_at(routes[0], 10, 4);
    try std.testing.expect(routes[1].label_at == null);

    routes = .{ test_route(0, &trunk), test_route(1, &trunk) };
    try place(std.testing.allocator, &.{}, &routes, &edges);
    for (routes) |route| try std.testing.expect(route.label_at == null);
}

test "graph labels coalesce reverse horizontal runs and measure CJK cells" {
    const edges = [_]t.Edge{.{ .from = 0, .to = 1, .label = "\u{754c}\u{754c}" }};
    var routes = [_]t.Route{test_route(0, &.{
        .{ .x = 7, .y = 3 }, .{ .x = 5, .y = 3 }, .{ .x = 3, .y = 3 }, .{ .x = 0, .y = 3 },
    })};
    try place(std.testing.allocator, &.{}, &routes, &edges);
    try expect_at(routes[0], 2, 3);
}

test "graph labels leave box clearance around text and padding" {
    const edges = [_]t.Edge{.{ .from = 0, .to = 1, .label = "box" }};
    var routes = [_]t.Route{test_route(0, &.{ .{ .x = 0, .y = 4 }, .{ .x = 22, .y = 4 } })};
    const nodes = [_]t.Placed{.{ .id = 2, .x = 3, .y = 5, .width = 4, .height = 2 }};
    try place(std.testing.allocator, &nodes, &routes, &edges);
    try expect_at(routes[0], 9, 4);
}
