//! Renders the parsed Mermaid subset as terminal rows. Flowcharts and state
//! diagrams reuse the shared graph layout and canvas; sequence diagrams draw
//! participant boxes, lifelines, and messages on the same canvas. Every
//! distinction (dotted, thick, undirected, shapes, start/end) is carried by
//! glyphs, so the `.neutral` theme loses nothing but color. Like code panels
//! and tables, strokes take the border role and labels the secondary role;
//! node text keeps the default foreground.
const std = @import("std");
const graph = @import("../graph/root.zig");
const mermaid = @import("mermaid.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");

const Allocator = std.mem.Allocator;

/// `.neutral` emits no escape sequences (NO_COLOR); `.dark` and `.light`
/// resolve the border and secondary roles from the active theme when its
/// variant matches, otherwise from the builtin variant.
pub const Theme = enum { dark, light, neutral };

/// Upper bound on canvas cells so pathological diagrams fall back to source.
const max_cells: usize = 1 << 20;

/// Node text and blank cells: the default foreground, like table cells.
const style_plain: u8 = 0;
/// Boxes, edges, arrowheads, and lifelines: one structural boundary role.
const style_border: u8 = 1;
/// Edge and message labels: supporting text.
const style_edge_label: u8 = 2;
const style_count = 3;

const box_height: u16 = 3;

/// Renders `source` into rows no wider than `cols`, each terminated by `\n`.
/// Returns null when the source is not the supported Mermaid subset, is
/// invalid, or cannot fit `cols` without losing text; the caller then shows
/// the source panel. Caller owns the returned bytes.
pub fn render(alloc: Allocator, source: []const u8, cols: u16, theme: Theme) Allocator.Error!?[]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const diagram = mermaid.parse(a, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    for (diagram.nodes.items) |node| {
        if (nodeGeometry(node).width > cols) return null;
    }
    const grid = switch (diagram.kind) {
        .sequence => try drawSequence(a, &diagram, cols),
        .flowchart, .state => try drawFlowFitting(a, &diagram, cols),
    } orelse return null;
    return try emit(alloc, &grid, palette(theme));
}

const Palette = struct { styles: [style_count][]const u8 = [_][]const u8{""} ** style_count };

/// Resolves the theme's border and secondary roles (the `divider` and
/// `system_notice_text` slots `shared_theme.roleStyle` reads) for the
/// requested variant, the same variant rule code highlighting follows.
fn palette(theme: Theme) Palette {
    if (theme == .neutral) return .{};
    const light = theme == .light;
    const active = shared_theme.current();
    const source = if (active.light == light) active else shared_theme.builtin(light);
    var result: Palette = .{};
    result.styles[style_border] = source.divider_style;
    result.styles[style_edge_label] = source.system_notice_text_style;
    return result;
}

/// Inclusive bounds of the non-blank cells.
const Bounds = struct { left: u16, top: u16, right: u16, bottom: u16 };

const Grid = struct {
    canvas: graph.Canvas,
    bounds: Bounds,
};

fn labelText(node: mermaid.Node) []const u8 {
    return switch (node.shape) {
        .start => "●",
        .end => "◉",
        else => node.label,
    };
}

fn labelWidth(node: mermaid.Node) usize {
    return display_width.visibleWidth(labelText(node));
}

/// Footprint of a flowchart node and where its label starts inside it.
/// Subroutines add an inner bar on each side; cylinders add a rim row.
const NodeGeometry = struct { width: u16, height: u16, label_x: u16, label_y: u16 };

fn nodeGeometry(node: mermaid.Node) NodeGeometry {
    const label: u16 = @intCast(labelWidth(node));
    return switch (node.shape) {
        .subroutine => .{ .width = label + 6, .height = box_height, .label_x = 3, .label_y = 1 },
        .cylinder => .{ .width = label + 4, .height = box_height + 1, .label_x = 2, .label_y = 2 },
        else => .{ .width = label + 4, .height = box_height, .label_x = 2, .label_y = 1 },
    };
}

// --- flowchart and state ---

const Mirror = enum { none, horizontal, vertical };
const Orientation = struct { direction: graph.Direction, mirror: Mirror };

fn orientation(direction: mermaid.Direction) Orientation {
    return switch (direction) {
        .td, .tb => .{ .direction = .top_to_bottom, .mirror = .none },
        .bt => .{ .direction = .top_to_bottom, .mirror = .vertical },
        .lr => .{ .direction = .left_to_right, .mirror = .none },
        .rl => .{ .direction = .left_to_right, .mirror = .horizontal },
    };
}

/// Horizontal flows that do not fit fall back to the vertical flow with the
/// same sense: LR to TB, RL to BT.
fn fallback(direction: mermaid.Direction) ?Orientation {
    return switch (direction) {
        .lr => orientation(.td),
        .rl => orientation(.bt),
        .td, .tb, .bt => null,
    };
}

fn drawFlowFitting(a: Allocator, diagram: *const mermaid.Diagram, cols: u16) Allocator.Error!?Grid {
    for (diagram.edges.items) |edge| {
        if (display_width.visibleWidth(edge.label) + 4 > cols) return null;
    }
    if (try drawFlow(a, diagram, orientation(diagram.direction), cols)) |grid| return grid;
    const second = fallback(diagram.direction) orelse return null;
    return drawFlow(a, diagram, second, cols);
}

fn drawFlow(a: Allocator, diagram: *const mermaid.Diagram, o: Orientation, cols: u16) Allocator.Error!?Grid {
    const nodes = diagram.nodes.items;
    const edges = diagram.edges.items;
    const graph_nodes = try a.alloc(graph.Node, nodes.len);
    for (nodes, graph_nodes, 0..) |node, *slot, i| {
        const geometry = nodeGeometry(node);
        slot.* = .{ .id = @intCast(i), .width = geometry.width, .height = geometry.height };
    }
    var max_label: usize = 0;
    const graph_edges = try a.alloc(graph.Edge, edges.len);
    for (edges, graph_edges) |edge, *slot| {
        slot.* = .{ .from = edge.from, .to = edge.to, .label = edge.label };
        max_label = @max(max_label, display_width.visibleWidth(edge.label));
    }
    const result = graph.layout(a, .{
        .nodes = graph_nodes,
        .edges = graph_edges,
        .direction = o.direction,
        .compact = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };

    var span_left: usize = std.math.maxInt(usize);
    var span_right: usize = 0;
    for (result.nodes) |placed| {
        span_left = @min(span_left, placed.x);
        span_right = @max(span_right, @as(usize, placed.x) + placed.width);
    }
    if (span_right - span_left > cols) return null;

    // Spare columns on the right hold labels placed beside vertical strokes.
    const spare: usize = if (max_label > 0) max_label + 3 else 0;
    const width = std.math.cast(u16, @as(usize, result.width) + spare) orelse return null;
    const height = result.height;
    if (@as(usize, width) * height > max_cells) return null;

    // The layout lives in the arena, so mirroring rewrites it in place.
    const placed = @constCast(result.nodes);
    const routes = @constCast(result.routes);
    mirror(o.mirror, result.width, result.height, placed, routes, edges);

    var canvas = try graph.Canvas.initRoutes(a, width, height, routes);
    for (placed) |box| canvas.drawBox(box, style_border, false);
    for (routes) |route| {
        const edge = edges[route.edge_index];
        canvas.drawRoute(route, style_border, edge.style == .dotted, edge.directed);
    }
    connectSourcePorts(&canvas, placed, routes, edges);
    for (routes) |route| {
        if (edges[route.edge_index].style == .thick) thicken(&canvas, route.points);
    }
    for (placed, nodes) |box, node| {
        decorate(&canvas, box, node.shape);
        const geometry = nodeGeometry(node);
        canvas.text(box.x + geometry.label_x, box.y + geometry.label_y, labelText(node), style_plain);
    }
    for (routes) |route| {
        const label = edges[route.edge_index].label;
        if (label.len == 0 or route.label_at == null) continue;
        canvas.label(route, label, style_edge_label);
    }
    for (routes) |route| {
        const label = edges[route.edge_index].label;
        if (label.len == 0 or route.label_at != null) continue;
        if (!placeBeside(&canvas, route.points, label)) return null;
    }
    const bounds = crop(&canvas).?;
    if (bounds.right - bounds.left + 1 > cols) return null;
    return .{ .canvas = canvas, .bounds = bounds };
}

/// The first compact gap cell can also be a bend or split. Include the
/// connection back to its box even though route points remain outside it.
fn connectSourcePorts(canvas: *graph.Canvas, nodes: []const graph.Placed, routes: []const graph.Route, edges: []const mermaid.Edge) void {
    for (routes, 0..) |route, i| {
        const port = route.points[0];
        var seen = false;
        for (routes[0..i]) |previous| {
            if (std.meta.eql(port, previous.points[0])) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        const box = nodes[edges[route.edge_index].from];
        var mask: u4 = if (port.y < box.y) 2 else if (port.y >= box.y + box.height) 1 else if (port.x < box.x) 8 else 4;
        for (routes[i..]) |other| {
            if (!std.meta.eql(port, other.points[0])) continue;
            const next = other.points[1];
            mask |= if (next.y < port.y) @as(u4, 1) else if (next.y > port.y) @as(u4, 2) else if (next.x < port.x) @as(u4, 4) else @as(u4, 8);
        }
        // Straight strokes already carry their solid/dotted distinction.
        if (mask == 3 or mask == 12) continue;
        const glyphs = [_]u21{ ' ', '│', '│', '│', '─', '┘', '┐', '┤', '─', '└', '┌', '├', '─', '┴', '┬', '┼' };
        canvas.cells[@as(usize, port.y) * canvas.width + port.x].codepoint = glyphs[mask];
    }
}

/// Reverses RL and BT geometry before drawing, so text stays readable while
/// strokes and arrowheads point the declared way.
fn mirror(kind: Mirror, width: u16, height: u16, placed: []graph.Placed, routes: []graph.Route, edges: []const mermaid.Edge) void {
    switch (kind) {
        .none => {},
        .horizontal => {
            for (placed) |*box| box.x = width - box.x - box.width;
            for (routes) |*route| {
                for (@constCast(route.points)) |*point| point.x = width - 1 - point.x;
                if (route.label_at) |*at| {
                    const text_width: u16 = @intCast(display_width.visibleWidth(edges[route.edge_index].label));
                    at.x = width - at.x - text_width;
                }
            }
        },
        .vertical => {
            for (placed) |*box| box.y = height - box.y - box.height;
            for (routes) |*route| {
                for (@constCast(route.points)) |*point| point.y = height - 1 - point.y;
                if (route.label_at) |*at| at.y = height - 1 - at.y;
            }
        },
    }
}

/// Shapes keep the layout's rectangular footprint and differ by border:
/// rounded `╭╮╰╯`, diamond `╱╲`, circle rounded with `( )` sides, stadium
/// a pill with inset corners and `( )` ends, subroutine `┬┴` inner bars, and
/// cylinder a rounded box with a `├─┤` rim under its top edge.
fn decorate(canvas: *graph.Canvas, box: graph.Placed, shape: mermaid.Shape) void {
    const right = box.x + box.width - 1;
    const bottom = box.y + box.height - 1;
    const middle = box.y + box.height / 2;
    switch (shape) {
        .box, .plain => {},
        .rounded, .circle, .start, .end => {
            corners(canvas, box.x, right, box.y, bottom, .{ "╭", "╮", "╰", "╯" });
            if (shape == .circle) {
                canvas.text(box.x, middle, "(", style_border);
                canvas.text(right, middle, ")", style_border);
            }
        },
        .diamond => corners(canvas, box.x, right, box.y, bottom, .{ "╱", "╲", "╲", "╱" }),
        .stadium => {
            for ([_]u16{ box.y, bottom }) |y| {
                canvas.text(box.x, y, " ", style_border);
                canvas.text(right, y, " ", style_border);
            }
            corners(canvas, box.x + 1, right - 1, box.y, bottom, .{ "╭", "╮", "╰", "╯" });
            canvas.text(box.x, middle, "(", style_border);
            canvas.text(right, middle, ")", style_border);
        },
        .subroutine => {
            canvas.text(box.x + 1, box.y, "┬", style_border);
            canvas.text(right - 1, box.y, "┬", style_border);
            var y = box.y + 1;
            while (y < bottom) : (y += 1) {
                canvas.text(box.x + 1, y, "│", style_border);
                canvas.text(right - 1, y, "│", style_border);
            }
            canvas.text(box.x + 1, bottom, "┴", style_border);
            canvas.text(right - 1, bottom, "┴", style_border);
        },
        .cylinder => {
            corners(canvas, box.x, right, box.y, bottom, .{ "╭", "╮", "╰", "╯" });
            canvas.text(box.x, box.y + 1, "├", style_border);
            var x = box.x + 1;
            while (x < right) : (x += 1) canvas.text(x, box.y + 1, "─", style_border);
            canvas.text(right, box.y + 1, "┤", style_border);
        },
    }
}

fn corners(canvas: *graph.Canvas, left: u16, right: u16, top: u16, bottom: u16, glyphs: [4][]const u8) void {
    canvas.text(left, top, glyphs[0], style_border);
    canvas.text(right, top, glyphs[1], style_border);
    canvas.text(left, bottom, glyphs[2], style_border);
    canvas.text(right, bottom, glyphs[3], style_border);
}

/// Thick edges use heavy strokes along their own runs and bends. Crossing
/// bridges, shared junctions, and arrowheads keep their glyphs.
fn thicken(canvas: *graph.Canvas, points: []const graph.Point) void {
    for (points[0 .. points.len - 1], points[1..]) |from, to| {
        if (from.y == to.y) {
            var x = @min(from.x, to.x);
            while (x <= @max(from.x, to.x)) : (x += 1) heavy(canvas, x, from.y, '─', '━');
        } else if (from.x == to.x) {
            var y = @min(from.y, to.y);
            while (y <= @max(from.y, to.y)) : (y += 1) heavy(canvas, from.x, y, '│', '┃');
        }
    }
    for (points[1 .. points.len - 1]) |bend| {
        heavy(canvas, bend.x, bend.y, '┌', '┏');
        heavy(canvas, bend.x, bend.y, '┐', '┓');
        heavy(canvas, bend.x, bend.y, '└', '┗');
        heavy(canvas, bend.x, bend.y, '┘', '┛');
    }
}

fn heavy(canvas: *graph.Canvas, x: u16, y: u16, light: u21, bold: u21) void {
    const cell = &canvas.cells[@as(usize, y) * canvas.width + x];
    if (cell.codepoint == light and !cell.continuation) cell.codepoint = bold;
}

/// Places a label one blank cell beside a vertical run, preferring its
/// middle row and the right side. Returns false when no clean spot exists.
fn placeBeside(canvas: *graph.Canvas, points: []const graph.Point, label: []const u8) bool {
    const text_width = display_width.visibleWidth(label);
    for (points[0 .. points.len - 1], points[1..]) |from, to| {
        if (from.x != to.x) continue;
        const lo = @min(from.y, to.y);
        const hi = @max(from.y, to.y);
        if (hi == lo) continue;
        // A compact TB connector has just one line cell and one arrow cell.
        // Prefer the source-side cell even when the flow has been mirrored.
        const mid = if (hi - lo == 1) from.y else lo + (hi - lo) / 2;
        if (placeOnRow(canvas, from.x, mid, label, text_width)) return true;
        var row = lo + 1;
        while (row < hi) : (row += 1) {
            if (row != mid and placeOnRow(canvas, from.x, row, label, text_width)) return true;
        }
    }
    return false;
}

fn placeOnRow(canvas: *graph.Canvas, x: u16, y: u16, label: []const u8, text_width: usize) bool {
    const span = text_width + 2;
    const right_start = @as(usize, x) + 1;
    if (right_start + span <= canvas.width and blankRun(canvas, right_start, y, span)) {
        canvas.text(@intCast(right_start + 1), y, label, style_edge_label);
        return true;
    }
    if (x >= span) {
        const left_start = @as(usize, x) - span;
        if (blankRun(canvas, left_start, y, span)) {
            canvas.text(@intCast(left_start + 1), y, label, style_edge_label);
            return true;
        }
    }
    return false;
}

fn blankRun(canvas: *const graph.Canvas, start: usize, y: u16, len: usize) bool {
    for (start..start + len) |x| {
        if (!isBlank(canvas.cell(@intCast(x), y))) return false;
    }
    return true;
}

fn isBlank(cell: graph.Cell) bool {
    return cell.codepoint == ' ' and !cell.continuation and cell.cluster == null;
}

fn crop(canvas: *const graph.Canvas) ?Bounds {
    var bounds: ?Bounds = null;
    var y: u16 = 0;
    while (y < canvas.height) : (y += 1) {
        var x: u16 = 0;
        while (x < canvas.width) : (x += 1) {
            if (isBlank(canvas.cell(x, y))) continue;
            if (bounds) |*b| {
                b.left = @min(b.left, x);
                b.right = @max(b.right, x);
                b.bottom = y;
            } else bounds = .{ .left = x, .top = y, .right = x, .bottom = y };
        }
    }
    return bounds;
}

// --- sequence ---

fn stroke(style: mermaid.EdgeStyle) []const u8 {
    return switch (style) {
        .solid => "─",
        .dotted => "┄",
        .thick => "━",
    };
}

/// Participants sit in boxes at the top and bottom joined by lifelines. Each
/// message takes a label row (when labeled) and an arrow row; a self message
/// loops to the right of its lifeline with the label beside the loop.
fn drawSequence(a: Allocator, diagram: *const mermaid.Diagram, cols: u16) Allocator.Error!?Grid {
    const nodes = diagram.nodes.items;
    const edges = diagram.edges.items;
    const count = nodes.len;
    const widths = try a.alloc(usize, count);
    for (nodes, widths) |node, *width| width.* = labelWidth(node) + 4;
    // gaps[i] is the distance between the centers of participants i and i+1;
    // two blank columns separate neighbouring boxes.
    const gaps = try a.alloc(usize, count - 1);
    for (gaps, 0..) |*gap, i| gap.* = widths[i] - widths[i] / 2 - 1 + widths[i + 1] / 2 + 3;
    var right_extent: usize = 0;
    var rows: usize = 2 * box_height + 1;
    for (edges) |edge| {
        const label_width = display_width.visibleWidth(edge.label);
        if (edge.from == edge.to) {
            rows += 2;
            const reach = if (label_width > 0) label_width + 6 else 5;
            if (edge.from + 1 < count) {
                gaps[edge.from] = @max(gaps[edge.from], reach);
            } else {
                right_extent = @max(right_extent, reach - 1);
            }
            continue;
        }
        rows += if (label_width > 0) 2 else 1;
        const lo = @min(edge.from, edge.to);
        const hi = @max(edge.from, edge.to);
        const need = label_width + 4;
        var total: usize = 0;
        for (gaps[lo..hi]) |gap| total += gap;
        if (total < need) gaps[hi - 1] += need - total;
    }

    const centers = try a.alloc(usize, count);
    centers[0] = widths[0] / 2;
    for (gaps, 0..) |gap, i| centers[i + 1] = centers[i] + gap;
    const last = count - 1;
    const total_width = @max(centers[last] + widths[last] - widths[last] / 2, centers[last] + right_extent);
    if (total_width > cols) return null;
    const width: u16 = @intCast(total_width);
    const height: u16 = @intCast(rows);
    if (@as(usize, width) * height > max_cells) return null;

    var canvas = try graph.Canvas.init(a, width, height);
    const is_center = try a.alloc(bool, width);
    @memset(is_center, false);
    const bottom_y = height - box_height;
    for (nodes, widths, centers) |node, box_width, center| {
        is_center[center] = true;
        const x: u16 = @intCast(center - box_width / 2);
        const c: u16 = @intCast(center);
        for ([_]u16{ 0, bottom_y }) |y| {
            canvas.drawBox(.{ .id = 0, .x = x, .y = y, .width = @intCast(box_width), .height = box_height }, style_border, false);
            canvas.text(x + 2, y + 1, labelText(node), style_plain);
        }
        canvas.text(c, box_height - 1, "┬", style_border);
        canvas.text(c, bottom_y, "┴", style_border);
        var y: u16 = box_height;
        while (y < bottom_y) : (y += 1) canvas.text(c, y, "│", style_border);
    }

    var row: u16 = box_height;
    for (edges) |edge| {
        const line = stroke(edge.style);
        if (edge.from == edge.to) {
            const c: u16 = @intCast(centers[edge.from]);
            canvas.text(c, row, "├", style_border);
            canvas.text(c + 1, row, line, style_border);
            canvas.text(c + 2, row, line, style_border);
            canvas.text(c + 3, row, "┐", style_border);
            if (edge.label.len > 0) canvas.text(c + 5, row, edge.label, style_edge_label);
            if (!edge.directed) canvas.text(c, row + 1, "├", style_border);
            canvas.text(c + 1, row + 1, if (edge.directed) "◀" else line, style_border);
            canvas.text(c + 2, row + 1, line, style_border);
            canvas.text(c + 3, row + 1, "┘", style_border);
            row += 2;
            continue;
        }
        const lo: u16 = @intCast(centers[@min(edge.from, edge.to)]);
        const hi: u16 = @intCast(centers[@max(edge.from, edge.to)]);
        if (edge.label.len > 0) {
            canvas.text(lo + 2, row, edge.label, style_edge_label);
            row += 1;
        }
        var x = lo + 1;
        while (x < hi) : (x += 1) {
            if (!is_center[x]) canvas.text(x, row, line, style_border);
        }
        const rightward = edge.to > edge.from;
        canvas.text(if (rightward) lo else hi, row, if (rightward) "├" else "┤", style_border);
        if (edge.directed) {
            canvas.text(if (rightward) hi - 1 else lo + 1, row, if (rightward) "▶" else "◀", style_border);
        } else {
            canvas.text(if (rightward) hi else lo, row, if (rightward) "┤" else "├", style_border);
        }
        row += 1;
    }
    const bounds = crop(&canvas).?;
    return .{ .canvas = canvas, .bounds = bounds };
}

// --- output ---

fn emit(alloc: Allocator, grid: *const Grid, colors: Palette) Allocator.Error![]u8 {
    const canvas = &grid.canvas;
    const bounds = grid.bounds;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var y = bounds.top;
    while (y <= bounds.bottom) : (y += 1) {
        var end = bounds.left;
        var x = bounds.left;
        while (x <= bounds.right) : (x += 1) {
            if (!isBlank(canvas.cell(x, y))) end = x + 1;
        }
        var open: []const u8 = "";
        x = bounds.left;
        while (x < end) : (x += 1) {
            const cell = canvas.cell(x, y);
            if (cell.continuation) continue;
            const style = if (isBlank(cell)) "" else colors.styles[cell.style];
            if (!std.mem.eql(u8, style, open)) {
                if (open.len > 0) try out.appendSlice(alloc, shared_theme.closingFor(open));
                try out.appendSlice(alloc, style);
                open = style;
            }
            var buf: [4]u8 = undefined;
            try out.appendSlice(alloc, canvas.cellText(cell, &buf));
        }
        if (open.len > 0) try out.appendSlice(alloc, shared_theme.closingFor(open));
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

// --- tests ---

fn expectRender(source: []const u8, cols: u16, expected: ?[]const u8) !void {
    const rendered = try render(std.testing.allocator, source, cols, .neutral);
    defer if (rendered) |bytes| std.testing.allocator.free(bytes);
    if (expected) |golden| {
        try std.testing.expectEqualStrings(golden, rendered orelse return error.TestExpectedDiagram);
    } else {
        try std.testing.expect(rendered == null);
    }
}

test "mermaid render flowchart LR golden and TB fallback when narrow" {
    const source = "flowchart LR\nA[Start] --> B[Finish]";
    try expectRender(source, 80,
        \\┌───────┐    ┌────────┐
        \\│ Start │───▶│ Finish │
        \\└───────┘    └────────┘
        \\
    );
    try expectRender(source, 20,
        \\ ┌───────┐
        \\ │ Start │
        \\ └───────┘
        \\     │
        \\     ▼
        \\┌────────┐
        \\│ Finish │
        \\└────────┘
        \\
    );
    try expectRender(source, 9, null);
}

test "mermaid render reversed flows keep RL and BT orientation" {
    try expectRender("flowchart RL\nA[Start] --> B[Finish]", 80,
        \\┌────────┐    ┌───────┐
        \\│ Finish │◀───│ Start │
        \\└────────┘    └───────┘
        \\
    );
    try expectRender("flowchart BT\nA[Start] --> B[Finish]", 80,
        \\┌────────┐
        \\│ Finish │
        \\└────────┘
        \\     ▲
        \\     │
        \\ ┌───────┐
        \\ │ Start │
        \\ └───────┘
        \\
    );
}

test "mermaid render distinguishes thick dotted and undirected edges without color" {
    const rendered = (try render(std.testing.allocator, "flowchart LR\nA ==> B\nB --- C\nC -.-> D", 80, .neutral)).?;
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.find(u8, rendered, "━") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "┄") != null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, rendered, "▶"));
    try std.testing.expect(std.mem.find(u8, rendered, "\x1b") == null);
}

test "mermaid render cylinder stadium and subroutine shapes in both directions" {
    try expectRender("flowchart TD\nA[(Session store)] --> B([Cache warmup]) --> C[[Run hooks]]", 40,
        \\╭───────────────╮
        \\├───────────────┤
        \\│ Session store │
        \\╰───────────────╯
        \\        │
        \\        ▼
        \\ ╭────────────╮
        \\( Cache warmup )
        \\ ╰────────────╯
        \\        │
        \\        ▼
        \\ ┌┬───────────┬┐
        \\ ││ Run hooks ││
        \\ └┴───────────┴┘
        \\
    );
    try expectRender("flowchart LR\nA[(DB)] --> B([Pill]) --> C[[Sub]]", 40,
        \\╭────╮
        \\├────┤     ╭────╮     ┌┬─────┬┐
        \\│ DB │───▶( Pill )───▶││ Sub ││
        \\╰────╯     ╰────╯     └┴─────┴┘
        \\
    );
}

test "mermaid render state diagram golden at two widths" {
    const source = "stateDiagram-v2\n[*] --> Idle\nIdle --> [*]";
    const golden =
        \\  ╭───╮
        \\  │ ● │
        \\  ╰───╯
        \\    │
        \\    ▼
        \\╭──────╮
        \\│ Idle │
        \\╰──────╯
        \\    │
        \\    ▼
        \\  ╭───╮
        \\  │ ◉ │
        \\  ╰───╯
        \\
    ;
    try expectRender(source, 80, golden);
    try expectRender(source, 8, golden);
    try expectRender(source, 7, null);
}

test "mermaid render unequal width TB chain stays straight and compact" {
    try expectRender("flowchart TB\nA[Start] --> B[Finish] --> C[End]", 80,
        \\ ┌───────┐
        \\ │ Start │
        \\ └───────┘
        \\     │
        \\     ▼
        \\┌────────┐
        \\│ Finish │
        \\└────────┘
        \\     │
        \\     ▼
        \\  ┌─────┐
        \\  │ End │
        \\  └─────┘
        \\
    );
}

test "mermaid render unequal branches center under their parent" {
    try expectRender("flowchart TB\nA[Root] --> B[X]\nA --> C[Finish]", 80,
        \\     ┌──────┐
        \\     │ Root │
        \\     └──────┘
        \\  ┌──────┴───┐
        \\  ▼          ▼
        \\┌───┐   ┌────────┐
        \\│ X │   │ Finish │
        \\└───┘   └────────┘
        \\
    );
}

test "mermaid render two cell vertical connectors keep labels in both directions" {
    try expectRender("flowchart TB\nA -->|go| B", 80,
        \\┌───┐
        \\│ A │
        \\└───┘
        \\  │ go
        \\  ▼
        \\┌───┐
        \\│ B │
        \\└───┘
        \\
    );
    try expectRender("flowchart BT\nA -->|go| B", 80,
        \\┌───┐
        \\│ B │
        \\└───┘
        \\  ▲
        \\  │ go
        \\┌───┐
        \\│ A │
        \\└───┘
        \\
    );
}

test "mermaid render horizontal rank gaps use per gap label widths" {
    try expectRender("flowchart LR\nA -->|long| B --> C", 80,
        \\┌───┐        ┌───┐    ┌───┐
        \\│ A │─ long ▶│ B │───▶│ C │
        \\└───┘        └───┘    └───┘
        \\
    );
}

test "mermaid render falls back rather than merging unrelated compact routes" {
    try expectRender("flowchart TB\nA --> C\nA --> D\nA --> E\nB --> C\nB --> D\nB --> E", 80, null);
}

test "mermaid render sequence lifelines golden at two widths" {
    const source = "sequenceDiagram\nAlice->>Bob: Hi\nBob-->>Alice: Ok";
    const golden =
        \\┌───────┐  ┌─────┐
        \\│ Alice │  │ Bob │
        \\└───┬───┘  └──┬──┘
        \\    │ Hi      │
        \\    ├────────▶│
        \\    │ Ok      │
        \\    │◀┄┄┄┄┄┄┄┄┤
        \\    │         │
        \\┌───┴───┐  ┌──┴──┐
        \\│ Alice │  │ Bob │
        \\└───────┘  └─────┘
        \\
    ;
    try expectRender(source, 80, golden);
    try expectRender(source, 18, golden);
    try expectRender(source, 17, null);
}

test "mermaid render sequence self messages loop beside the lifeline" {
    try expectRender("sequenceDiagram\nA->>A: wait", 80,
        \\┌───┐
        \\│ A │
        \\└─┬─┘
        \\  ├──┐ wait
        \\  │◀─┘
        \\  │
        \\┌─┴─┐
        \\│ A │
        \\└───┘
        \\
    );
}

test "mermaid render returns null for unsupported invalid and narrow sources" {
    const sources = [_][]const u8{
        "pie\n\"A\" : 1",
        "flowchart TD\nA -->",
        "flowchart TD\nA --> B\nclassDef hot fill:red",
        "",
    };
    for (sources) |source| try expectRender(source, 80, null);
    try expectRender("flowchart TD\nA[A very long label] --> B", 10, null);
    try expectRender("flowchart TD\nA --> B", 0, null);
}

test "mermaid render rows never exceed the requested width" {
    const alloc = std.testing.allocator;
    const source = "flowchart LR\na[Start] --> b[Validate] --> c[Publish] --> d[Finish]";
    for ([_]u16{ 80, 60, 30, 12 }) |cols| {
        const rendered = (try render(alloc, source, cols, .dark)) orelse continue;
        defer alloc.free(rendered);
        var lines = std.mem.splitScalar(u8, rendered, '\n');
        while (lines.next()) |line| try std.testing.expect(display_width.visibleWidthIgnoringAnsi(line) <= cols);
    }
}

fn renderAllocationFailures(alloc: Allocator) !void {
    for ([_][]const u8{
        "flowchart LR\nA[Start] -->|go| B[Finish]",
        "sequenceDiagram\nA->>B: hi\nB->>B: self",
    }) |source| {
        const rendered = try render(alloc, source, 40, .dark);
        if (rendered) |bytes| alloc.free(bytes);
    }
}

test "mermaid render frees all allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, renderAllocationFailures, .{});
}
