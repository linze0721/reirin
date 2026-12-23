//! Plain character grid for graph rendering. Boxes and routes become light
//! box-drawing glyphs, text is clipped by display width, and no ANSI bytes are
//! ever produced; callers map `Cell.style` to their own palette.
//!
//! Strokes only join when they genuinely connect: routes sharing a first or
//! last point (a port), and a box border where a route ends. Unrelated
//! crossings render as a vertical bridge `│`, never as a tee or cross.
const std = @import("std");
const types = @import("types.zig");
const display_width = @import("../../core/shared/display_width.zig");

/// One terminal column. A double-width glyph occupies its lead cell plus a
/// following cell with `continuation = true` and `codepoint = 0`; renderers
/// emit the lead and skip continuation cells. `codepoint` is the first
/// codepoint of the grapheme; use `Canvas.cellText` for the full grapheme
/// bytes (emoji sequences, combining marks).
pub const Cell = struct {
    codepoint: u21 = ' ',
    style: u8 = 0,
    continuation: bool = false,
    /// Complete grapheme bytes borrowed from the slice passed to
    /// `Canvas.text`, set only when the grapheme holds more than one
    /// codepoint. Plain and CJK codepoints never borrow.
    cluster: ?[]const u8 = null,
};

const bit_up: u4 = 1;
const bit_down: u4 = 2;
const bit_left: u4 = 4;
const bit_right: u4 = 8;
const bits_vertical = bit_up | bit_down;
const bits_horizontal = bit_left | bit_right;

/// Indexed by an up/down/left/right mask.
const solid_glyphs = [16]u21{ ' ', '│', '│', '│', '─', '┘', '┐', '┤', '─', '└', '┌', '├', '─', '┴', '┬', '┼' };
const dashed_horizontal: u21 = '┄';
const dashed_vertical: u21 = '┆';
const arrow_right: u21 = '▶';
const arrow_left: u21 = '◀';
const arrow_up: u21 = '▲';
const arrow_down: u21 = '▼';

/// Box border directions and style per cell. Pinned cells hold text or
/// arrowheads that later strokes must not overwrite.
const Ink = struct {
    solid: u4 = 0,
    dashed: u4 = 0,
    style: u8 = 0,
    pinned: bool = false,
};

/// Directions one prepared route contributes to one cell. `endpoint` marks
/// the cell holding the route's first or last point.
const Entry = struct {
    cell: u32,
    route: u32,
    bits: u4,
    endpoint: bool,
};

const RouteState = struct {
    drawn: bool = false,
    dashed: bool = false,
    style: u8 = 0,
};

const no_parent = std.math.maxInt(usize);

pub const Canvas = struct {
    alloc: std.mem.Allocator,
    width: u16,
    height: u16,
    cells: []Cell,
    inks: []Ink,
    /// Borrowed from `initRoutes`.
    routes: []const types.Route,
    route_states: []RouteState,
    /// Sorted by cell, then route.
    entries: []Entry,
    /// Union-find scratch for one cell, sized to the most entries any cell has.
    parents: []usize,

    /// Canvas for boxes and text only; `drawRoute` requires `initRoutes`.
    /// Caller owns the canvas and frees it with `deinit`.
    pub fn init(alloc: std.mem.Allocator, width: u16, height: u16) std.mem.Allocator.Error!Canvas {
        return initRoutes(alloc, width, height, &.{});
    }

    /// Prepares every route that may be drawn so each cell knows exactly
    /// which routes pass through it. `routes` is borrowed and must outlive
    /// the canvas. Caller owns the canvas and frees it with `deinit`.
    pub fn initRoutes(
        alloc: std.mem.Allocator,
        width: u16,
        height: u16,
        routes: []const types.Route,
    ) std.mem.Allocator.Error!Canvas {
        const count = @as(usize, width) * height;
        const cells = try alloc.alloc(Cell, count);
        errdefer alloc.free(cells);
        const inks = try alloc.alloc(Ink, count);
        errdefer alloc.free(inks);
        const route_states = try alloc.alloc(RouteState, routes.len);
        errdefer alloc.free(route_states);

        var counter: EntryCounter = .{};
        for (routes) |route| walkRoute(width, height, route.points, &counter);
        const entries = try alloc.alloc(Entry, counter.len);
        errdefer alloc.free(entries);

        var filler: EntryFiller = .{ .entries = entries };
        for (routes, 0..) |route, i| {
            filler.route = @intCast(i);
            filler.first = pointCell(width, height, route.points[0]);
            filler.last = pointCell(width, height, route.points[route.points.len - 1]);
            walkRoute(width, height, route.points, &filler);
        }
        std.mem.sort(Entry, entries, {}, entryLess);

        var max_run: usize = 0;
        var run_start: usize = 0;
        for (entries, 0..) |entry, i| {
            if (entry.cell != entries[run_start].cell) run_start = i;
            max_run = @max(max_run, i - run_start + 1);
        }
        const parents = try alloc.alloc(usize, max_run);

        @memset(cells, .{});
        @memset(inks, .{});
        @memset(route_states, .{});
        return .{
            .alloc = alloc,
            .width = width,
            .height = height,
            .cells = cells,
            .inks = inks,
            .routes = routes,
            .route_states = route_states,
            .entries = entries,
            .parents = parents,
        };
    }

    pub fn deinit(self: *Canvas) void {
        self.alloc.free(self.parents);
        self.alloc.free(self.entries);
        self.alloc.free(self.route_states);
        self.alloc.free(self.inks);
        self.alloc.free(self.cells);
        self.* = undefined;
    }

    /// Out-of-bounds coordinates read as a blank cell.
    pub fn cell(self: *const Canvas, x: u16, y: u16) Cell {
        if (x >= self.width or y >= self.height) return .{};
        return self.cells[@as(usize, y) * self.width + x];
    }

    /// Returns the UTF-8 bytes `c` renders: empty for continuation cells, the
    /// borrowed grapheme for multi-codepoint cells, otherwise `codepoint`
    /// encoded into `buf`.
    pub fn cellText(self: *const Canvas, c: Cell, buf: *[4]u8) []const u8 {
        _ = self;
        if (c.continuation) return "";
        if (c.cluster) |cluster| return cluster;
        const len = std.unicode.utf8Encode(c.codepoint, buf) catch unreachable;
        return buf[0..len];
    }

    /// Draws the border of `placed`; the interior is left untouched. Box
    /// borders merge with each other, and with a route only in the cell
    /// holding that route's first or last point. Dashed boxes keep solid
    /// corners.
    pub fn drawBox(self: *Canvas, placed: types.Placed, style: u8, dashed: bool) void {
        const x0: u32 = placed.x;
        const y0: u32 = placed.y;
        const x1 = x0 + placed.width - 1;
        const y1 = y0 + placed.height - 1;
        var stroke: BoxStroke = .{ .canvas = self, .style = style, .dashed = dashed };
        walkSegment(self.width, self.height, x0, y0, x1, y0, &stroke);
        walkSegment(self.width, self.height, x0, y1, x1, y1, &stroke);
        walkSegment(self.width, self.height, x0, y0, x0, y1, &stroke);
        walkSegment(self.width, self.height, x1, y0, x1, y1, &stroke);
    }

    /// Draws a route prepared by `initRoutes`, identified by `edge_index` and
    /// its `points` slice; any other route is a programmer error. A
    /// non-orthogonal step is drawn horizontal first, then vertical. Routes
    /// sharing a first or last point join into tees and crosses; unrelated
    /// routes crossing a cell show `│` (or `─` when all are horizontal). The
    /// result does not depend on draw order. With `arrow`, the last point
    /// becomes an arrowhead facing the final direction of travel; a route
    /// without two distinct points gets no arrowhead. `label_at` is ignored;
    /// callers place labels with `text`. Never allocates.
    pub fn drawRoute(self: *Canvas, route: types.Route, style: u8, dashed: bool, arrow: bool) void {
        const points = route.points;
        self.route_states[self.routeIndex(route)] = .{ .drawn = true, .dashed = dashed, .style = style };
        var refresher: Refresher = .{ .canvas = self };
        walkRoute(self.width, self.height, points, &refresher);
        if (!arrow) return;

        const end = points[points.len - 1];
        var i = points.len - 1;
        const prev = while (i > 0) {
            i -= 1;
            const candidate = points[i];
            if (candidate.x != end.x or candidate.y != end.y) break candidate;
        } else return;
        const glyph: u21 = if (prev.y != end.y)
            (if (end.y > prev.y) arrow_down else arrow_up)
        else if (end.x > prev.x) arrow_right else arrow_left;
        if (end.x < self.width and end.y < self.height) self.put(end.x, end.y, glyph, style, false);
    }

    /// Writes one row of UTF-8 starting at column `x`, clipped at the right
    /// edge without splitting a double-width grapheme. Invalid bytes become
    /// U+FFFD. Zero-width marks (combining, joiners) attach to the preceding
    /// grapheme written by this call and are dropped otherwise; control bytes
    /// are dropped. Written cells are pinned against later strokes.
    /// Multi-codepoint graphemes borrow `bytes` through `Cell.cluster`, so
    /// `bytes` must outlive every read of those cells (or the canvas).
    pub fn text(self: *Canvas, x: u16, y: u16, bytes: []const u8, style: u8) void {
        if (y >= self.height) return;
        var col: u32 = x;
        // Cell index and byte start of the grapheme that trailing zero-width
        // marks may still join.
        var open: ?struct { idx: usize, start: usize } = null;
        var i: usize = 0;
        while (i < bytes.len) {
            const start = i;
            const unit = display_width.displayUnitAt(bytes, i);
            const grapheme = bytes[i .. i + unit.byte_len];
            i += unit.byte_len;
            const lead = display_width.decodeNextRune(grapheme, 0);
            if (unit.cell_width == 0) {
                if (lead.codepoint < 0xa0) {
                    open = null;
                } else if (open) |o| {
                    self.cells[o.idx].cluster = bytes[o.start..i];
                }
                continue;
            }
            if (col + unit.cell_width > self.width) break;

            const idx = @as(usize, y) * self.width + col;
            self.put(col, y, lead.codepoint, style, unit.cell_width == 2);
            const valid = std.unicode.utf8ValidateSlice(grapheme);
            if (valid and lead.len < grapheme.len) self.cells[idx].cluster = grapheme;
            open = if (valid) .{ .idx = idx, .start = start } else null;
            col += @intCast(unit.cell_width);
        }
    }

    /// Writes `bytes` at `route.label_at` like `text`, and blanks one cell on
    /// each side (x - 1 and x + display width) so the label reads apart from
    /// the stroke it sits on. Blanks and label are pinned against later
    /// strokes; anything outside the canvas is clipped. Does nothing without
    /// `label_at`. Never allocates; `bytes` is borrowed as in `text`.
    pub fn label(self: *Canvas, route: types.Route, bytes: []const u8, style: u8) void {
        const at = route.label_at orelse return;
        if (at.y >= self.height) return;
        const right = @as(usize, at.x) + display_width.visibleWidth(bytes);
        if (at.x > 0 and at.x - 1 < self.width) self.put(at.x - 1, at.y, ' ', style, false);
        if (right < self.width) self.put(@intCast(right), at.y, ' ', style, false);
        self.text(at.x, at.y, bytes, style);
    }

    /// Writes row `y` as UTF-8 without escape sequences, one entry per
    /// column, skipping continuation cells.
    fn writeRow(self: *const Canvas, y: u16, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const start = @as(usize, y) * self.width;
        for (self.cells[start..][0..self.width]) |c| {
            var buf: [4]u8 = undefined;
            try writer.writeAll(self.cellText(c, &buf));
        }
    }

    fn routeIndex(self: *const Canvas, route: types.Route) usize {
        for (self.routes, 0..) |prepared, i| {
            if (prepared.edge_index == route.edge_index and
                prepared.points.ptr == route.points.ptr and
                prepared.points.len == route.points.len) return i;
        }
        @panic("Canvas.drawRoute requires a route passed to Canvas.initRoutes");
    }

    fn refresh(self: *Canvas, idx: usize) void {
        if (self.inks[idx].pinned) return;
        self.cells[idx] = self.resolve(idx);
    }

    /// Groups the drawn routes in a cell by shared ports, adds box strokes to
    /// the group whose route ends here, and picks one glyph: a lone group
    /// renders as is; otherwise the widest junction group wins, and plain
    /// crossings bridge vertically. A junction (three or more directions)
    /// needs two distinct routes or an attached box; a single route crossing
    /// itself bridges like an unrelated crossing.
    fn resolve(self: *Canvas, idx: usize) Cell {
        const box = self.inks[idx];
        const has_box = (box.solid | box.dashed) != 0;
        const lo = lowerBound(self.entries, @intCast(idx));
        var hi = lo;
        while (hi < self.entries.len and self.entries[hi].cell == idx) hi += 1;
        const entries = self.entries[lo..hi];
        const parents = self.parents[0..entries.len];

        var box_anchor: ?usize = null;
        for (entries, parents, 0..) |entry, *parent, j| {
            parent.* = if (self.route_states[entry.route].drawn) j else no_parent;
        }
        for (entries, 0..) |entry, j| {
            if (parents[j] == no_parent) continue;
            if (has_box and entry.endpoint) {
                if (box_anchor) |anchor| unite(parents, anchor, j) else box_anchor = j;
            }
            for (entries[j + 1 ..], j + 1..) |other, k| {
                if (parents[k] != no_parent and self.related(entry.route, other.route)) unite(parents, j, k);
            }
        }

        var groups: usize = 0;
        var first: ?Group = null;
        var junction: ?Group = null;
        var vertical: ?Group = null;
        var horizontal_solid: u4 = 0;
        var horizontal_dashed: u4 = 0;
        const box_root: ?usize = if (box_anchor) |anchor| find(parents, anchor) else null;

        var root: usize = 0;
        while (root <= entries.len) : (root += 1) {
            var group: Group = undefined;
            if (root == entries.len) {
                if (!has_box or box_root != null) break;
                group = .{ .solid = box.solid, .dashed = box.dashed, .min_route = no_parent, .style = box.style, .joined = true };
            } else {
                if (parents[root] == no_parent or find(parents, root) != root) continue;
                group = .{ .solid = 0, .dashed = 0, .min_route = no_parent, .style = 0, .joined = box_root == root };
                // Entries are sorted by route within a cell, so a second
                // distinct route shows up as a change of route index.
                for (entries[root..], root..) |entry, k| {
                    if (parents[k] == no_parent or find(parents, k) != root) continue;
                    const state = self.route_states[entry.route];
                    if (state.dashed) group.dashed |= entry.bits else group.solid |= entry.bits;
                    if (entry.route < group.min_route) {
                        group.min_route = entry.route;
                        group.style = state.style;
                    } else if (entry.route != group.min_route) group.joined = true;
                }
                if (box_root == root) {
                    group.solid |= box.solid;
                    group.dashed |= box.dashed;
                }
            }

            groups += 1;
            const mask = group.solid | group.dashed;
            if (first == null or group.min_route < first.?.min_route) first = group;
            if (group.isJunction()) {
                if (junction) |current| {
                    const current_count = @popCount(current.solid | current.dashed);
                    if (@popCount(mask) > current_count or
                        (@popCount(mask) == current_count and group.min_route < current.min_route)) junction = group;
                } else junction = group;
            }
            if (mask & bits_vertical != 0 and (vertical == null or group.min_route < vertical.?.min_route)) vertical = group;
            horizontal_solid |= group.solid;
            horizontal_dashed |= group.dashed;
        }

        if (groups == 0) return .{};
        if (junction) |group| return .{ .codepoint = strokeGlyph(group.solid, group.dashed), .style = group.style };
        if (groups == 1 and @popCount(first.?.solid | first.?.dashed) < 3) {
            return .{ .codepoint = strokeGlyph(first.?.solid, first.?.dashed), .style = first.?.style };
        }
        if (vertical) |group| {
            const codepoint: u21 = if (group.solid & bits_vertical != 0) '│' else dashed_vertical;
            return .{ .codepoint = codepoint, .style = group.style };
        }
        return .{ .codepoint = strokeGlyph(horizontal_solid, horizontal_dashed), .style = first.?.style };
    }

    /// Routes are related when they share a first point or a last point.
    fn related(self: *const Canvas, a: u32, b: u32) bool {
        if (a == b) return true;
        const pa = self.routes[a].points;
        const pb = self.routes[b].points;
        return pointEql(pa[0], pb[0]) or pointEql(pa[pa.len - 1], pb[pb.len - 1]);
    }

    /// Writes a pinned glyph at an in-bounds cell, blanking any double-width
    /// glyph it partially overwrites. Wide glyphs require `x + 1 < width`.
    fn put(self: *Canvas, x: u32, y: u32, codepoint: u21, style: u8, wide: bool) void {
        const idx = @as(usize, y) * self.width + x;
        const span: u32 = if (wide) 2 else 1;
        if (self.cells[idx].continuation) self.blank(idx - 1);
        if (x + span < self.width and self.cells[idx + span].continuation) self.blank(idx + span);
        self.cells[idx] = .{ .codepoint = codepoint, .style = style };
        self.inks[idx].pinned = true;
        if (wide) {
            self.cells[idx + 1] = .{ .codepoint = 0, .style = style, .continuation = true };
            self.inks[idx + 1].pinned = true;
        }
    }

    fn blank(self: *Canvas, idx: usize) void {
        self.cells[idx] = .{ .style = self.cells[idx].style };
    }
};

const Group = struct {
    solid: u4,
    dashed: u4,
    /// Lowest route index in the group; `no_parent` for a box-only group.
    min_route: usize,
    style: u8,
    /// Holds two distinct routes or a box stroke, so its directions come
    /// from genuinely connected strokes.
    joined: bool,

    fn isJunction(self: Group) bool {
        return self.joined and @popCount(self.solid | self.dashed) >= 3;
    }
};

const EntryCounter = struct {
    len: usize = 0,

    fn visit(self: *EntryCounter, idx: usize, bits: u4) void {
        _ = idx;
        _ = bits;
        self.len += 1;
    }
};

const EntryFiller = struct {
    entries: []Entry,
    len: usize = 0,
    route: u32 = 0,
    first: usize = no_parent,
    last: usize = no_parent,

    fn visit(self: *EntryFiller, idx: usize, bits: u4) void {
        self.entries[self.len] = .{
            .cell = @intCast(idx),
            .route = self.route,
            .bits = bits,
            .endpoint = idx == self.first or idx == self.last,
        };
        self.len += 1;
    }
};

const BoxStroke = struct {
    canvas: *Canvas,
    style: u8,
    dashed: bool,

    fn visit(self: *BoxStroke, idx: usize, bits: u4) void {
        const ink = &self.canvas.inks[idx];
        if (self.dashed) ink.dashed |= bits else ink.solid |= bits;
        ink.style = self.style;
        self.canvas.refresh(idx);
    }
};

const Refresher = struct {
    canvas: *Canvas,

    fn visit(self: *Refresher, idx: usize, bits: u4) void {
        _ = bits;
        self.canvas.refresh(idx);
    }
};

/// Visits every in-bounds cell of the polyline, horizontal first on
/// non-orthogonal steps.
fn walkRoute(width: u16, height: u16, points: []const types.Point, visitor: anytype) void {
    for (points[0 .. points.len - 1], points[1..]) |a, b| {
        if (a.x != b.x and a.y != b.y) {
            walkSegment(width, height, a.x, a.y, b.x, a.y, visitor);
            walkSegment(width, height, b.x, a.y, b.x, b.y, visitor);
        } else {
            walkSegment(width, height, a.x, a.y, b.x, b.y, visitor);
        }
    }
}

/// Visits each in-bounds cell of an axis-aligned segment with the directions
/// toward its neighbours on the segment. Zero-length segments visit nothing.
fn walkSegment(width: u16, height: u16, ax: u32, ay: u32, bx: u32, by: u32, visitor: anytype) void {
    if (ay == by) {
        const lo = @min(ax, bx);
        const hi = @max(ax, bx);
        if (lo == hi or ay >= height or lo >= width) return;
        var x = lo;
        while (x <= @min(hi, @as(u32, width) - 1)) : (x += 1) {
            var bits: u4 = 0;
            if (x > lo) bits |= bit_left;
            if (x < hi) bits |= bit_right;
            visitor.visit(@as(usize, ay) * width + x, bits);
        }
    } else if (ax == bx) {
        const lo = @min(ay, by);
        const hi = @max(ay, by);
        if (ax >= width or lo >= height) return;
        var y = lo;
        while (y <= @min(hi, @as(u32, height) - 1)) : (y += 1) {
            var bits: u4 = 0;
            if (y > lo) bits |= bit_up;
            if (y < hi) bits |= bit_down;
            visitor.visit(@as(usize, y) * width + ax, bits);
        }
    }
}

fn pointCell(width: u16, height: u16, point: types.Point) usize {
    if (point.x >= width or point.y >= height) return no_parent;
    return @as(usize, point.y) * width + point.x;
}

fn pointEql(a: types.Point, b: types.Point) bool {
    return a.x == b.x and a.y == b.y;
}

fn entryLess(_: void, a: Entry, b: Entry) bool {
    if (a.cell != b.cell) return a.cell < b.cell;
    return a.route < b.route;
}

fn lowerBound(entries: []const Entry, target: u32) usize {
    var lo: usize = 0;
    var hi = entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (entries[mid].cell < target) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn find(parents: []usize, start: usize) usize {
    var node = start;
    while (parents[node] != node) {
        parents[node] = parents[parents[node]];
        node = parents[node];
    }
    return node;
}

fn unite(parents: []usize, a: usize, b: usize) void {
    const ra = find(parents, a);
    const rb = find(parents, b);
    if (ra < rb) parents[rb] = ra else parents[ra] = rb;
}

/// Straight runs drawn only by dashed strokes stay dashed; any bend, junction,
/// or overlap with a solid stroke uses the solid glyph.
fn strokeGlyph(solid: u4, dashed: u4) u21 {
    const mask = solid | dashed;
    if (solid == 0) {
        if (mask & bits_vertical == 0) return dashed_horizontal;
        if (mask & bits_horizontal == 0) return dashed_vertical;
    }
    return solid_glyphs[mask];
}

fn testBox(x: u16, y: u16, width: u16, height: u16) types.Placed {
    return .{ .id = 0, .x = x, .y = y, .width = width, .height = height };
}

fn testRoute(points: []const types.Point) types.Route {
    return .{ .edge_index = 0, .points = points, .label_at = null };
}

fn drawAll(canvas: *Canvas, routes: []const types.Route, dashed: bool, arrow: bool) void {
    for (routes) |route| canvas.drawRoute(route, 0, dashed, arrow);
}

fn expectRows(canvas: *const Canvas, expected: []const u8) !void {
    const alloc = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var y: u16 = 0;
    while (y < canvas.height) : (y += 1) {
        var row: std.Io.Writer.Allocating = .init(alloc);
        defer row.deinit();
        try canvas.writeRow(y, &row.writer);
        if (y > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, std.mem.trimEnd(u8, row.written(), " "));
    }
    try std.testing.expectEqualStrings(expected, out.items);
}

test "canvas unrelated crossings bridge vertically and never fabricate junctions" {
    const cross = [_]types.Route{
        testRoute(&.{ .{ .x = 0, .y = 1 }, .{ .x = 2, .y = 1 } }),
        testRoute(&.{ .{ .x = 1, .y = 0 }, .{ .x = 1, .y = 2 } }),
    };
    var canvas = try Canvas.initRoutes(std.testing.allocator, 3, 3, &cross);
    defer canvas.deinit();
    drawAll(&canvas, &cross, false, false);
    try expectRows(&canvas,
        \\ │
        \\─│─
        \\ │
    );

    // Opposite L corners meeting in one cell must not read as a tee or cross.
    const corners = [_]types.Route{
        testRoute(&.{ .{ .x = 0, .y = 1 }, .{ .x = 1, .y = 1 }, .{ .x = 1, .y = 2 } }),
        testRoute(&.{ .{ .x = 2, .y = 1 }, .{ .x = 1, .y = 1 }, .{ .x = 1, .y = 0 } }),
    };
    var bridged = try Canvas.initRoutes(std.testing.allocator, 3, 3, &corners);
    defer bridged.deinit();
    bridged.drawRoute(corners[0], 0, false, false);
    try expectRows(&bridged, "\n─┐\n │");
    bridged.drawRoute(corners[1], 0, false, false);
    try expectRows(&bridged,
        \\ │
        \\─│─
        \\ │
    );

    // Routes through a box border join it only at their own endpoints.
    const through = [_]types.Route{
        testRoute(&.{ .{ .x = 2, .y = 0 }, .{ .x = 2, .y = 2 } }),
        testRoute(&.{ .{ .x = 0, .y = 1 }, .{ .x = 4, .y = 1 } }),
    };
    var tees = try Canvas.initRoutes(std.testing.allocator, 5, 3, &through);
    defer tees.deinit();
    tees.drawBox(testBox(0, 0, 5, 3), 0, false);
    drawAll(&tees, &through, false, false);
    try expectRows(&tees,
        \\┌─┬─┐
        \\├─│─┤
        \\└─┴─┘
    );
}

test "canvas routes bridge their own crossings and bend diagonals horizontal first" {
    const routes = [_]types.Route{
        testRoute(&.{ .{ .x = 0, .y = 2 }, .{ .x = 3, .y = 2 }, .{ .x = 3, .y = 0 }, .{ .x = 1, .y = 0 }, .{ .x = 1, .y = 3 } }),
    };
    var canvas = try Canvas.initRoutes(std.testing.allocator, 4, 4, &routes);
    defer canvas.deinit();
    canvas.drawRoute(routes[0], 0, false, false);
    try expectRows(&canvas,
        \\ ┌─┐
        \\ │ │
        \\─│─┘
        \\ │
    );

    // Diagonal steps bend horizontal first and the arrow follows the last leg.
    const diagonal = [_]types.Route{testRoute(&.{ .{ .x = 0, .y = 0 }, .{ .x = 3, .y = 2 } })};
    var stepped = try Canvas.initRoutes(std.testing.allocator, 4, 3, &diagonal);
    defer stepped.deinit();
    stepped.drawRoute(diagonal[0], 0, false, true);
    try expectRows(&stepped,
        \\───┐
        \\   │
        \\   ▼
    );
}

test "canvas shared-port junctions survive unrelated crossings in any draw order" {
    const routes = [_]types.Route{
        // A fork from (0,2): straight, up, and down.
        testRoute(&.{ .{ .x = 0, .y = 2 }, .{ .x = 4, .y = 2 } }),
        testRoute(&.{ .{ .x = 0, .y = 2 }, .{ .x = 2, .y = 2 }, .{ .x = 2, .y = 0 } }),
        testRoute(&.{ .{ .x = 0, .y = 2 }, .{ .x = 2, .y = 2 }, .{ .x = 2, .y = 4 } }),
        // Unrelated, overlapping the fork's vertical arms.
        testRoute(&.{ .{ .x = 2, .y = 0 }, .{ .x = 2, .y = 3 } }),
    };
    const golden =
        \\  │
        \\  │
        \\──┼──
        \\  │
        \\  │
    ;

    var partial = try Canvas.initRoutes(std.testing.allocator, 5, 5, &routes);
    defer partial.deinit();
    partial.drawRoute(routes[3], 0, false, false);
    partial.drawRoute(routes[0], 0, false, false);
    try expectRows(&partial, "  │\n  │\n──│──\n  │\n");
    partial.drawRoute(routes[1], 0, false, false);
    partial.drawRoute(routes[2], 0, false, false);
    try expectRows(&partial, golden);

    var forward = try Canvas.initRoutes(std.testing.allocator, 5, 5, &routes);
    defer forward.deinit();
    drawAll(&forward, &routes, false, false);
    try expectRows(&forward, golden);

    var backward = try Canvas.initRoutes(std.testing.allocator, 5, 5, &routes);
    defer backward.deinit();
    var i: usize = routes.len;
    while (i > 0) {
        i -= 1;
        backward.drawRoute(routes[i], 0, false, false);
    }
    try expectRows(&backward, golden);
}

test "canvas dashed boxes and routes" {
    const routes = [_]types.Route{
        testRoute(&.{ .{ .x = 5, .y = 0 }, .{ .x = 5, .y = 4 } }),
        testRoute(&.{ .{ .x = 3, .y = 1 }, .{ .x = 6, .y = 1 } }),
        // Shares its first point with the solid vertical route.
        testRoute(&.{ .{ .x = 5, .y = 0 }, .{ .x = 5, .y = 3 } }),
    };
    var canvas = try Canvas.initRoutes(std.testing.allocator, 7, 5, &routes);
    defer canvas.deinit();
    canvas.drawBox(testBox(0, 0, 4, 3), 0, true);
    canvas.drawRoute(routes[0], 0, false, false);
    canvas.drawRoute(routes[1], 0, true, false);
    // A dashed stroke joined with a solid one keeps the solid glyph.
    canvas.drawRoute(routes[2], 0, true, false);
    try expectRows(&canvas,
        \\┌┄┄┐ │
        \\┆  ├┄│┄
        \\└┄┄┘ │
        \\     │
        \\     │
    );
}

test "canvas text handles CJK width, clipping, and invalid bytes" {
    var canvas = try Canvas.init(std.testing.allocator, 6, 4);
    defer canvas.deinit();
    canvas.text(0, 0, "图表ab", 1);
    canvas.text(0, 1, "abc图表", 0);
    canvas.text(5, 2, "图", 0);
    canvas.text(0, 2, "a\xffb\t", 0);
    canvas.text(0, 3, "图表", 0);
    canvas.text(1, 3, "x", 0);
    canvas.text(2, 3, "y", 0);
    canvas.text(0, 9, "out", 0);
    try expectRows(&canvas, "图表ab\nabc图\na\u{fffd}b\n xy");
    try std.testing.expectEqual(Cell{ .codepoint = '图', .style = 1 }, canvas.cell(0, 0));
    try std.testing.expectEqual(Cell{ .codepoint = 0, .style = 1, .continuation = true }, canvas.cell(1, 0));
    try std.testing.expectEqual(Cell{}, canvas.cell(5, 1));
    try std.testing.expectEqual(Cell{}, canvas.cell(3, 3));
    try std.testing.expectEqual(Cell{}, canvas.cell(6, 0));
}

test "canvas keeps multi-codepoint graphemes in one cell" {
    var canvas = try Canvas.init(std.testing.allocator, 6, 1);
    defer canvas.deinit();
    const label = "\u{301}\u{2764}\u{fe0f}e\u{301}x\u{1}";
    canvas.text(0, 0, label, 0);
    try expectRows(&canvas, "\u{2764}\u{fe0f}e\u{301}x");

    const heart = canvas.cell(0, 0);
    try std.testing.expectEqual(@as(u21, 0x2764), heart.codepoint);
    try std.testing.expect(canvas.cell(1, 0).continuation);
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualStrings("\u{2764}\u{fe0f}", canvas.cellText(heart, &buf));
    try std.testing.expectEqualStrings("e\u{301}", canvas.cellText(canvas.cell(2, 0), &buf));
    try std.testing.expectEqualStrings("x", canvas.cellText(canvas.cell(3, 0), &buf));
    try std.testing.expectEqualStrings("", canvas.cellText(canvas.cell(1, 0), &buf));

    // Overwriting half of a wide grapheme blanks the other half.
    canvas.text(1, 0, "z", 0);
    try expectRows(&canvas, " ze\u{301}x");
    try std.testing.expectEqual(Cell{}, canvas.cell(0, 0));
}

test "canvas labels blank both sides and keep borders and arrowheads" {
    // Endpoints sit one cell outside each box, as layout places them.
    const routes = [_]types.Route{
        .{ .edge_index = 0, .points = &.{ .{ .x = 5, .y = 1 }, .{ .x = 11, .y = 1 } }, .label_at = .{ .x = 7, .y = 1 } },
        .{ .edge_index = 1, .points = &.{ .{ .x = 0, .y = 4 }, .{ .x = 4, .y = 4 } }, .label_at = .{ .x = 0, .y = 4 } },
        .{ .edge_index = 2, .points = &.{ .{ .x = 10, .y = 4 }, .{ .x = 16, .y = 4 } }, .label_at = null },
    };
    var canvas = try Canvas.initRoutes(std.testing.allocator, 17, 5, &routes);
    defer canvas.deinit();
    canvas.drawBox(testBox(0, 0, 5, 3), 0, false);
    canvas.drawBox(testBox(12, 0, 5, 3), 0, false);
    drawAll(&canvas, &routes, false, true);
    canvas.text(1, 1, "A", 0);
    canvas.text(13, 1, "B", 0);
    canvas.label(routes[0], "hi", 4);
    // Left blank clips at column 0.
    canvas.label(routes[1], "ab", 4);
    // No label_at: nothing written.
    canvas.label(routes[2], "zz", 4);
    try expectRows(&canvas,
        \\┌───┐       ┌───┐
        \\│A  │─ hi ─▶│B  │
        \\└───┘       └───┘
        \\
        \\ab ─▶     ──────▶
    );
    try std.testing.expectEqual(Cell{ .codepoint = ' ', .style = 4 }, canvas.cell(6, 1));
    try std.testing.expectEqual(Cell{ .codepoint = ' ', .style = 4 }, canvas.cell(9, 1));
    try std.testing.expectEqual(Cell{ .codepoint = '│' }, canvas.cell(12, 1));
    try std.testing.expectEqual(Cell{ .codepoint = '▶' }, canvas.cell(11, 1));
}

test "canvas text pins cells against later strokes" {
    const routes = [_]types.Route{testRoute(&.{ .{ .x = 0, .y = 0 }, .{ .x = 2, .y = 0 } })};
    var canvas = try Canvas.initRoutes(std.testing.allocator, 3, 1, &routes);
    defer canvas.deinit();
    canvas.text(1, 0, "x", 7);
    canvas.drawRoute(routes[0], 3, false, false);
    try expectRows(&canvas, "─x─");
    try std.testing.expectEqual(Cell{ .codepoint = 'x', .style = 7 }, canvas.cell(1, 0));
    try std.testing.expectEqual(Cell{ .codepoint = '─', .style = 3 }, canvas.cell(0, 0));
}

test "canvas clips boxes and routes at the edges" {
    const routes = [_]types.Route{testRoute(&.{ .{ .x = 0, .y = 0 }, .{ .x = 900, .y = 0 } })};
    var canvas = try Canvas.initRoutes(std.testing.allocator, 4, 3, &routes);
    defer canvas.deinit();
    canvas.drawBox(testBox(2, 1, 10, 10), 0, false);
    canvas.drawBox(testBox(9, 9, 2, 2), 0, false);
    canvas.drawRoute(routes[0], 0, false, true);
    try expectRows(&canvas,
        \\────
        \\  ┌─
        \\  │
    );
}
