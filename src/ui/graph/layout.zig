const std = @import("std");
const t = @import("types.zig");
const labels = @import("labels.zig");
const display_width = @import("../../core/shared/display_width.zig");

const Vertex = struct { rank: usize, width: u16, height: u16, original: ?usize, order: usize = 0, x: u16 = 0, y: u16 = 0 };
const Link = struct { from: usize, to: usize };
const Chain = struct { vertices: []usize, channels: []usize, reversed: bool };
const DummyKey = struct { target: usize, rank: usize };
const ChannelKey = struct { rank: usize, anchor: usize, reversed: bool };

/// Deterministic layered layout. Scratch storage is released before returning;
/// the caller owns the returned Layout and releases it with Layout.deinit.
pub fn layout(alloc: std.mem.Allocator, input: t.Input) !t.Layout {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();
    const n = input.nodes.len;
    if (n > 200 or input.edges.len > std.math.maxInt(u32)) return error.GraphTooLarge;
    const placed = try alloc.alloc(t.Placed, n);
    errdefer alloc.free(placed);
    const routes = try alloc.alloc(t.Route, input.edges.len);
    for (routes, 0..) |*route, i| {
        route.* = .{ .edge_index = @intCast(i), .points = &.{}, .label_at = null };
    }
    errdefer {
        for (routes) |route| alloc.free(route.points);
        alloc.free(routes);
    }
    const parents = try scratch.alloc(usize, n);
    for (input.nodes, 0..) |node, i| {
        if (node.width < 2 or node.height < 2) return error.InvalidNodeSize;
        for (input.nodes[0..i]) |earlier| if (earlier.id == node.id) return error.DuplicateNode;
        parents[i] = i;
    }
    const sources = try scratch.alloc(usize, input.edges.len);
    const targets = try scratch.alloc(usize, input.edges.len);
    const loops = try scratch.alloc(usize, n);
    const next_loop = try scratch.alloc(usize, n);
    @memset(loops, 0);
    @memset(next_loop, 0);
    for (input.edges, 0..) |edge, i| {
        sources[i] = findNode(input.nodes, edge.from) orelse return error.UnknownNode;
        targets[i] = findNode(input.nodes, edge.to) orelse return error.UnknownNode;
        if (sources[i] == targets[i]) loops[sources[i]] += 1;
        const a = root(parents, sources[i]);
        const b = root(parents, targets[i]);
        parents[@max(a, b)] = @min(a, b);
    }
    var canvas_width: usize = 0;
    var canvas_height: usize = 0;
    for (input.nodes, 0..) |_, component| {
        if (root(parents, component) != component) continue;
        var vertices: std.ArrayList(Vertex) = .empty;
        const local = try scratch.alloc(usize, n);
        // DFS finishing order breaks cycles without changing original edge direction.
        const seen = try scratch.alloc(bool, n);
        @memset(seen, false);
        var finish: std.ArrayList(usize) = .empty;
        for (0..n) |i| if (root(parents, i) == component) try visit(scratch, i, sources, targets, seen, &finish);
        const order = try scratch.alloc(usize, n);
        for (finish.items, 0..) |node, i| order[node] = finish.items.len - 1 - i;
        const ranks = try scratch.alloc(usize, n);
        @memset(ranks, 0);
        var cursor = finish.items.len;
        while (cursor > 0) {
            cursor -= 1;
            const node = finish.items[cursor];
            ranks[node] = @max(ranks[node], input.nodes[node].rank_hint orelse 0);
            for (sources, targets) |a, b| {
                if (a == b or root(parents, a) != component) continue;
                const from = if (order[a] < order[b]) a else b;
                const to = if (from == a) b else a;
                if (from == node) ranks[to] = @max(ranks[to], ranks[from] + 1);
            }
        }
        // Empty ranks implied by hints carry no geometry and are compressed.
        const used = try scratch.alloc(usize, finish.items.len);
        for (finish.items, 0..) |node, i| used[i] = ranks[node];
        std.mem.sort(usize, used, {}, std.sort.asc(usize));
        var rank_count: usize = 0;
        var previous: ?usize = null;
        for (used) |rank| {
            if (previous != null and previous.? == rank) continue;
            for (finish.items) |node| if (ranks[node] == rank) {
                ranks[node] = rank_count;
            };
            previous = rank;
            rank_count += 1;
        }
        for (input.nodes, 0..) |node, i| {
            if (root(parents, i) != component) continue;
            local[i] = vertices.items.len;
            try vertices.append(scratch, .{ .rank = ranks[i], .width = if (input.direction == .left_to_right) node.width else node.height, .height = if (input.direction == .left_to_right) node.height else node.width, .original = i });
        }
        const chains = try scratch.alloc(?Chain, input.edges.len);
        @memset(chains, null);
        var links: std.ArrayList(Link) = .empty;
        const tracks = try scratch.alloc(usize, rank_count);
        @memset(tracks, 0);
        var dummy_vertices = std.AutoHashMap(DummyKey, usize).init(scratch);
        var channels = std.AutoHashMap(ChannelKey, usize).init(scratch);
        for (sources, targets, 0..) |a, b, edge_index| {
            if (root(parents, a) != component or a == b) continue;
            const reverse = ranks[a] > ranks[b];
            const from = if (reverse) b else a;
            const to = if (reverse) a else b;
            const path = try scratch.alloc(usize, ranks[to] - ranks[from] + 1);
            path[0] = local[from];
            path[path.len - 1] = local[to];
            // Routes with the same actual target merge into one dummy path,
            // rather than splitting into parallel tracks again at every rank.
            for (path[1 .. path.len - 1], 1..) |*slot, step| {
                const rank = ranks[from] + step;
                const entry = try dummy_vertices.getOrPut(.{ .target = b, .rank = rank });
                if (!entry.found_existing) {
                    entry.value_ptr.* = vertices.items.len;
                    try vertices.append(scratch, .{ .rank = rank, .width = 1, .height = 1, .original = null });
                }
                slot.* = entry.value_ptr.*;
            }
            const path_channels = try scratch.alloc(usize, path.len - 1);
            for (path[0 .. path.len - 1], path[1..], path_channels) |v, w, *channel| {
                try links.append(scratch, .{ .from = v, .to = w });
                if (input.compact) {
                    channel.* = 0;
                    continue;
                }
                const rank = vertices.items[v].rank;
                const entry = try channels.getOrPut(.{ .rank = rank, .anchor = if (reverse) v else w, .reversed = reverse });
                if (!entry.found_existing) {
                    entry.value_ptr.* = tracks[rank];
                    tracks[rank] += 1;
                }
                channel.* = entry.value_ptr.*;
            }
            chains[edge_index] = .{ .vertices = path, .channels = path_channels, .reversed = reverse };
        }
        const buckets = try scratch.alloc(std.ArrayList(usize), rank_count);
        @memset(buckets, .empty);
        for (vertices.items, 0..) |vertex, i| try buckets[vertex.rank].append(scratch, i);
        for (buckets) |bucket| for (bucket.items, 0..) |v, i| {
            vertices.items[v].order = i;
        };
        const scores = try scratch.alloc(f64, vertices.items.len);
        const counts = try scratch.alloc(usize, vertices.items.len);
        // Alternating barycenter sweeps include dummy vertices for long edges.
        for (0..8) |sweep| {
            @memset(scores, 0);
            @memset(counts, 0);
            for (links.items) |link| {
                const a = if (sweep % 2 == 0) link.from else link.to;
                const b = if (sweep % 2 == 0) link.to else link.from;
                scores[b] += @floatFromInt(vertices.items[a].order);
                counts[b] += 1;
            }
            for (vertices.items, 0..) |vertex, i| scores[i] = if (counts[i] == 0) @floatFromInt(vertex.order) else scores[i] / @as(f64, @floatFromInt(counts[i]));
            for (buckets) |bucket| {
                std.mem.sort(usize, bucket.items, scores, lessScore);
                for (bucket.items, 0..) |v, i| vertices.items[v].order = i;
            }
        }
        const rank_widths = try scratch.alloc(usize, rank_count);
        const rank_x = try scratch.alloc(usize, rank_count);
        const loop_space = try scratch.alloc(usize, rank_count);
        @memset(loop_space, 0);
        for (vertices.items) |vertex| if (vertex.original) |original| {
            loop_space[vertex.rank] = @max(loop_space[vertex.rank], 2 * loops[original]);
        };
        const compact_gaps: []usize = if (input.compact) try scratch.alloc(usize, rank_count) else &.{};
        const rank_heights: []usize = if (input.compact) try scratch.alloc(usize, rank_count) else &.{};
        if (input.compact) {
            @memset(compact_gaps, if (input.direction == .left_to_right) 4 else 2);
            if (input.direction == .left_to_right) {
                for (chains, input.edges) |maybe_chain, edge| {
                    const chain = maybe_chain orelse continue;
                    const gap = 4 + display_width.visibleWidth(edge.label);
                    for (chain.vertices[0 .. chain.vertices.len - 1]) |v| {
                        const rank = vertices.items[v].rank;
                        compact_gaps[rank] = @max(compact_gaps[rank], gap);
                    }
                }
            }
        }
        var x: usize = 2;
        var height: usize = 0;
        for (buckets, 0..) |bucket, rank| {
            var widest: usize = 1;
            for (bucket.items) |v| widest = @max(widest, vertices.items[v].width);
            const gap = if (input.compact) compact_gaps[rank] else @max(@as(usize, input.rank_gap), 2 * tracks[rank] + loop_space[rank] + 4);
            _ = try coordinate(x + widest + gap);
            rank_widths[rank] = widest;
            rank_x[rank] = x;
            var y: usize = 2;
            for (bucket.items) |v| {
                const vertex = &vertices.items[v];
                if (vertex.original) |original| y += 2 * loops[original];
                vertex.x = try coordinate(x + if (input.compact) widest / 2 - vertex.width / 2 else 0);
                vertex.y = try coordinate(y);
                y += @as(usize, vertex.height) + @max(input.node_gap, 3);
                _ = try coordinate(y);
            }
            if (input.compact) rank_heights[rank] = y - 2 - @max(input.node_gap, 3);
            height = @max(height, y);
            x += widest + gap;
        }
        if (input.compact) {
            var max_span: usize = 0;
            for (rank_heights) |span| max_span = @max(max_span, span);
            for (vertices.items) |*vertex| {
                vertex.y = try coordinate(@as(usize, vertex.y) + max_span / 2 - rank_heights[vertex.rank] / 2);
            }
        }
        for (vertices.items) |vertex| if (vertex.original) |original| {
            placed[original] = try transformBox(vertex, canvas_width, input.direction);
            placed[original].id = input.nodes[original].id;
        };
        for (input.edges, 0..) |_, edge_index| {
            const a = sources[edge_index];
            if (root(parents, a) != component) continue;
            var points: std.ArrayList(t.Point) = .empty;
            if (chains[edge_index]) |chain| {
                const first = vertices.items[chain.vertices[0]];
                try points.append(scratch, .{ .x = first.x + first.width, .y = portY(first, input.compact and chain.reversed) });
                for (chain.vertices[0 .. chain.vertices.len - 1], chain.vertices[1..], chain.channels, 0..) |from, to, lane, step| {
                    const v = vertices.items[from];
                    const w = vertices.items[to];
                    // Compact gaps reuse only compatible lanes; the default
                    // layout retains its separated, shared-target channels.
                    const channel = if (input.compact)
                        try compactChannel(edge_index, step, chains, vertices.items, input.edges, rank_x, rank_widths, compact_gaps)
                    else
                        try coordinate(rank_x[v.rank] + rank_widths[v.rank] + loop_space[v.rank] + 2 + 2 * lane);
                    if (input.compact) chain.channels[step] = channel;
                    try appendPoint(scratch, &points, .{ .x = channel, .y = portY(v, input.compact and chain.reversed) });
                    try appendPoint(scratch, &points, .{ .x = channel, .y = portY(w, input.compact and chain.reversed) });
                    try appendPoint(scratch, &points, .{ .x = if (w.original != null) w.x - 1 else w.x, .y = portY(w, input.compact and chain.reversed) });
                }
                if (chain.reversed) std.mem.reverse(t.Point, points.items);
            } else {
                const v = vertices.items[local[a]];
                const lane = next_loop[a];
                next_loop[a] += 1;
                const loop_x = try coordinate(@as(usize, v.x) + v.width + 1 + 2 * lane);
                const loop_y = try coordinate(@as(usize, v.y) - 2 * lane - 2);
                try points.appendSlice(scratch, &.{
                    .{ .x = v.x + v.width, .y = v.y + v.height / 2 },
                    .{ .x = loop_x, .y = v.y + v.height / 2 },
                    .{ .x = loop_x, .y = loop_y },
                    .{ .x = v.x + v.width / 2, .y = loop_y },
                    .{ .x = v.x + v.width / 2, .y = v.y - 1 },
                });
            }
            if (input.compact) for (points.items) |point| {
                x = @max(x, @as(usize, point.x) + 2);
                height = @max(height, @as(usize, point.y) + 2);
            };
            for (points.items) |*point| point.* = try transformPoint(point.*, canvas_width, input.direction);
            const owned = try alloc.dupe(t.Point, points.items);
            alloc.free(routes[edge_index].points);
            routes[edge_index].points = owned;
        }
        const component_width = if (input.direction == .left_to_right) x else height;
        const component_height = if (input.direction == .left_to_right) height else x;
        canvas_width += component_width + @max(input.node_gap, 3);
        canvas_height = @max(canvas_height, component_height);
    }
    if (input.compact and !compactRoutesFit(placed, routes)) return error.CompactLayoutUnavailable;
    try labels.place(scratch, placed, routes, input.edges);
    return .{ .width = try coordinate(canvas_width), .height = try coordinate(canvas_height), .nodes = placed, .routes = routes };
}

// Reverse edges use a neighbouring port, preserving both arrowheads when a
// cycle also has a forward edge at the same node.
fn portY(vertex: Vertex, reverse: bool) u16 {
    const center = vertex.height / 2;
    const offset = if (reverse and vertex.original != null)
        (if (center + 1 < vertex.height) center + 1 else center - 1)
    else
        center;
    return vertex.y + offset;
}

fn compactChannel(edge_index: usize, step: usize, chains: []const ?Chain, vertices: []const Vertex, edges: []const t.Edge, rank_x: []const usize, rank_widths: []const usize, gaps: []const usize) !u16 {
    const chain = chains[edge_index].?;
    const v = vertices[chain.vertices[step]];
    const w = vertices[chain.vertices[step + 1]];
    const lo = @min(portY(v, chain.reversed), portY(w, chain.reversed));
    const hi = @max(portY(v, chain.reversed), portY(w, chain.reversed));
    const start = rank_x[v.rank] + rank_widths[v.rank];
    // Leave a final main-axis cell for the arrow, including reversed edges.
    const first = start + @intFromBool(chain.reversed);
    const end = start + gaps[v.rank] - @intFromBool(!chain.reversed);
    candidate: for (first..end) |channel| {
        if (lo != hi) for (chains[0..edge_index], edges[0..edge_index]) |maybe_other, other_edge| {
            const other = maybe_other orelse continue;
            if (chain.reversed == other.reversed and (edges[edge_index].from == other_edge.from or edges[edge_index].to == other_edge.to)) continue;
            for (other.vertices[0 .. other.vertices.len - 1], other.vertices[1..], other.channels) |a, b, other_channel| {
                if (vertices[a].rank != v.rank) continue;
                const a_y = portY(vertices[a], other.reversed);
                const b_y = portY(vertices[b], other.reversed);
                if (a_y == b_y or @max(lo, @min(a_y, b_y)) > @min(hi, @max(a_y, b_y))) continue;
                if (@max(channel, other_channel) - @min(channel, other_channel) < 2) continue :candidate;
            }
        };
        return coordinate(channel);
    }
    return error.CompactLayoutUnavailable;
}

fn compactRoutesFit(nodes: []const t.Placed, routes: []const t.Route) bool {
    for (routes, 0..) |route, i| {
        for (route.points[0 .. route.points.len - 1], route.points[1..]) |a, b| {
            const left = @min(a.x, b.x);
            const right = @max(a.x, b.x);
            const top = @min(a.y, b.y);
            const bottom = @max(a.y, b.y);
            for (nodes) |node| {
                if (left < @as(usize, node.x) + node.width and right >= node.x and
                    top < @as(usize, node.y) + node.height and bottom >= node.y) return false;
            }
            for (routes[0..i]) |other| {
                // Match Canvas's port-based junction ownership, not merely
                // proximity or a shared rank. Opposite ports never merge.
                if (std.meta.eql(route.points[0], other.points[0]) or
                    std.meta.eql(route.points[route.points.len - 1], other.points[other.points.len - 1])) continue;
                for (other.points[0 .. other.points.len - 1], other.points[1..]) |c, d| {
                    const x0 = @max(left, @min(c.x, d.x));
                    const x1 = @min(right, @max(c.x, d.x));
                    const y0 = @max(top, @min(c.y, d.y));
                    const y1 = @min(bottom, @max(c.y, d.y));
                    if (x0 > x1 or y0 > y1) continue;
                    if ((a.x == b.x) == (c.x == d.x)) return false;
                    // Only a clean interior crossing can be bridged without
                    // concealing a bend, endpoint, or unrelated shared run.
                    const crossing = t.Point{ .x = x0, .y = y0 };
                    if (std.meta.eql(crossing, a) or std.meta.eql(crossing, b) or
                        std.meta.eql(crossing, c) or std.meta.eql(crossing, d)) return false;
                }
            }
        }
    }
    return true;
}

fn findNode(nodes: []const t.Node, id: t.NodeId) ?usize {
    for (nodes, 0..) |node, i| if (node.id == id) return i;
    return null;
}
fn root(parents: []usize, start: usize) usize {
    var i = start;
    while (parents[i] != i) i = parents[i];
    return i;
}
fn visit(alloc: std.mem.Allocator, node: usize, sources: []const usize, targets: []const usize, seen: []bool, finish: *std.ArrayList(usize)) !void {
    if (seen[node]) return;
    seen[node] = true;
    for (sources, targets) |a, b| if (a == node) try visit(alloc, b, sources, targets, seen, finish);
    try finish.append(alloc, node);
}
fn lessScore(scores: []f64, a: usize, b: usize) bool {
    return scores[a] < scores[b] or (scores[a] == scores[b] and a < b);
}
fn coordinate(value: usize) !u16 {
    return std.math.cast(u16, value) orelse error.GraphTooLarge;
}
fn transformPoint(point: t.Point, offset: usize, direction: t.Direction) !t.Point {
    return .{ .x = try coordinate(offset + if (direction == .left_to_right) @as(usize, point.x) else point.y), .y = if (direction == .left_to_right) point.y else point.x };
}
fn transformBox(vertex: Vertex, offset: usize, direction: t.Direction) !t.Placed {
    return .{ .id = 0, .x = try coordinate(offset + if (direction == .left_to_right) @as(usize, vertex.x) else vertex.y), .y = if (direction == .left_to_right) vertex.y else vertex.x, .width = if (direction == .left_to_right) vertex.width else vertex.height, .height = if (direction == .left_to_right) vertex.height else vertex.width };
}
fn appendPoint(alloc: std.mem.Allocator, points: *std.ArrayList(t.Point), point: t.Point) !void {
    if (points.items.len > 0 and std.meta.eql(points.items[points.items.len - 1], point)) return;
    if (points.items.len >= 2) {
        const previous = points.items[points.items.len - 2];
        const last = &points.items[points.items.len - 1];
        const horizontal = previous.y == last.y and last.y == point.y and
            ((previous.x < last.x and last.x < point.x) or (previous.x > last.x and last.x > point.x));
        const vertical = previous.x == last.x and last.x == point.x and
            ((previous.y < last.y and last.y < point.y) or (previous.y > last.y and last.y > point.y));
        if (horizontal or vertical) {
            last.* = point;
            return;
        }
    }
    try points.append(alloc, point);
}
