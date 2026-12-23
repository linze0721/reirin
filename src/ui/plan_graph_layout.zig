//! Pure text layout of a plan dependency graph.
//!
//! Steps arrive in plan order with their dependency lists and layers (from
//! `plan_dag.layers`). Two layouts:
//!
//! - `wide`: one column per layer, left to right. Steps of a layer stack in
//!   their column. Each step's row starts with its glyph and label; edges
//!   from a step to its dependents in the next column are drawn in the gap
//!   between the columns with box-drawing characters. An edge that skips
//!   layers continues along its source row through the skipped columns.
//! - `lanes`: one row per step in layer order with a gutter of vertical
//!   lanes, like `git log --graph`, so forks and merges stay visible in any
//!   width. Used when `wide` does not fit.
//!
//! Output rows are plain text (glyphs are passed in already chosen); callers
//! add styling. Every returned row is caller-owned; free with `freeRows`.

const std = @import("std");
const display_width = @import("../core/shared/display_width.zig");
const sort_utils = @import("../core/shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

pub const Step = struct {
    /// One display cell, e.g. "✓", "○", "⠧", "✗", "⊘".
    glyph: []const u8,
    label: []const u8,
    /// Indices of the steps this step waits on.
    deps: []const u32,
    layer: u32,
};

/// Labels never take more cells than this in the wide layout.
pub const max_label_cells: usize = 28;
/// Cells between two columns in the wide layout, where edges are drawn.
const gap_cells: usize = 5;

/// True when every step depends exactly on the previous one (or nothing for
/// the first): such a plan is a plain chain and keeps its chain rendering.
pub fn isChain(steps: []const Step) bool {
    for (steps, 0..) |step, index| {
        if (index == 0) {
            if (step.deps.len != 0) return false;
        } else if (step.deps.len != 1 or step.deps[0] != index - 1) return false;
    }
    return true;
}

pub fn freeRows(alloc: Allocator, rows: [][]u8) void {
    for (rows) |row| alloc.free(row);
    alloc.free(rows);
}

/// Wide layout when it fits `width`, else lanes.
pub fn layout(alloc: Allocator, steps: []const Step, width: usize) ![][]u8 {
    if (try wide(alloc, steps, width)) |rows| return rows;
    return lanes(alloc, steps, width);
}

// Wide layout.

const Grid = struct {
    alloc: Allocator,
    /// Cells per row; each cell holds one UTF-8 grapheme (or "" for the
    /// trailing half of a double-width character).
    cells: [][][]const u8,
    width: usize,

    fn init(alloc: Allocator, rows: usize, width: usize) !Grid {
        const cells = try alloc.alloc([][]const u8, rows);
        errdefer alloc.free(cells);
        var built: usize = 0;
        errdefer for (cells[0..built]) |row| alloc.free(row);
        for (cells) |*row| {
            row.* = try alloc.alloc([]const u8, width);
            @memset(row.*, " ");
            built += 1;
        }
        return .{ .alloc = alloc, .cells = cells, .width = width };
    }

    fn deinit(self: *Grid) void {
        for (self.cells) |row| self.alloc.free(row);
        self.alloc.free(self.cells);
    }

    /// Writes `text` at (row, col), at most `max` cells. Returns cells used.
    fn text(self: *Grid, row: usize, col: usize, value: []const u8, max: usize) usize {
        var used: usize = 0;
        var index: usize = 0;
        while (index < value.len and col + used < self.width) {
            const unit = display_width.displayUnitAt(value, index);
            const w: usize = unit.cell_width;
            if (used + w > max) break;
            const slice = value[index .. index + unit.byte_len];
            index += unit.byte_len;
            if (w == 0) continue;
            self.cells[row][col + used] = slice;
            if (w == 2 and col + used + 1 < self.width) self.cells[row][col + used + 1] = "";
            used += w;
        }
        return used;
    }

    /// Merges a box-drawing piece into a cell: crossing lines combine.
    fn line(self: *Grid, row: usize, col: usize, piece: Dir) void {
        if (col >= self.width) return;
        const current = dirsOf(self.cells[row][col]);
        self.cells[row][col] = glyphFor(current.merge(piece));
    }

    fn toRows(self: *Grid) ![][]u8 {
        const out = try self.alloc.alloc([]u8, self.cells.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |row| self.alloc.free(row);
            self.alloc.free(out);
        }
        for (self.cells) |row| {
            var len: usize = 0;
            for (row) |cell| len += cell.len;
            var buf = try self.alloc.alloc(u8, len);
            var at: usize = 0;
            for (row) |cell| {
                @memcpy(buf[at..][0..cell.len], cell);
                at += cell.len;
            }
            const trimmed = std.mem.trimEnd(u8, buf, " ");
            out[built] = if (trimmed.len == buf.len) buf else blk: {
                const shrunk = try self.alloc.realloc(buf, trimmed.len);
                break :blk shrunk;
            };
            built += 1;
        }
        return out;
    }
};

/// Line directions present in one cell.
const Dir = packed struct(u4) {
    up: bool = false,
    down: bool = false,
    left: bool = false,
    right: bool = false,

    fn merge(a: Dir, b: Dir) Dir {
        return .{ .up = a.up or b.up, .down = a.down or b.down, .left = a.left or b.left, .right = a.right or b.right };
    }
};

const box_table = [_]struct { dir: Dir, glyph: []const u8 }{
    .{ .dir = .{ .left = true, .right = true }, .glyph = "─" },
    .{ .dir = .{ .up = true, .down = true }, .glyph = "│" },
    .{ .dir = .{ .down = true, .right = true }, .glyph = "╭" },
    .{ .dir = .{ .down = true, .left = true }, .glyph = "╮" },
    .{ .dir = .{ .up = true, .right = true }, .glyph = "╰" },
    .{ .dir = .{ .up = true, .left = true }, .glyph = "╯" },
    .{ .dir = .{ .up = true, .down = true, .right = true }, .glyph = "├" },
    .{ .dir = .{ .up = true, .down = true, .left = true }, .glyph = "┤" },
    .{ .dir = .{ .left = true, .right = true, .down = true }, .glyph = "┬" },
    .{ .dir = .{ .left = true, .right = true, .up = true }, .glyph = "┴" },
    .{ .dir = .{ .up = true, .down = true, .left = true, .right = true }, .glyph = "┼" },
    .{ .dir = .{ .right = true }, .glyph = "─" },
    .{ .dir = .{ .left = true }, .glyph = "─" },
    .{ .dir = .{ .up = true }, .glyph = "│" },
    .{ .dir = .{ .down = true }, .glyph = "│" },
};

fn glyphFor(dir: Dir) []const u8 {
    for (box_table) |entry| if (entry.dir == dir) return entry.glyph;
    return " ";
}

fn dirsOf(cell: []const u8) Dir {
    for (box_table) |entry| if (std.mem.eql(u8, entry.glyph, cell)) {
        // "─" and "│" also stand for their one-sided forms; keep both sides.
        if (std.mem.eql(u8, cell, "─")) return .{ .left = true, .right = true };
        if (std.mem.eql(u8, cell, "│")) return .{ .up = true, .down = true };
        return entry.dir;
    };
    return .{};
}

fn cellsOf(text: []const u8) usize {
    return display_width.visibleWidth(text);
}

/// Wide layout, or null when it does not fit `width`.
pub fn wide(alloc: Allocator, steps: []const Step, width: usize) !?[][]u8 {
    if (steps.len == 0) return try alloc.alloc([]u8, 0);
    var layer_count: usize = 0;
    for (steps) |step| layer_count = @max(layer_count, step.layer + 1);

    // Column widths and per-layer row positions.
    const col_width = try alloc.alloc(usize, layer_count);
    defer alloc.free(col_width);
    const col_rows = try alloc.alloc(usize, layer_count);
    defer alloc.free(col_rows);
    @memset(col_width, 0);
    @memset(col_rows, 0);
    const row_of = try alloc.alloc(usize, steps.len);
    defer alloc.free(row_of);
    for (steps, 0..) |step, index| {
        const cells = 2 + @min(cellsOf(step.label), max_label_cells);
        col_width[step.layer] = @max(col_width[step.layer], cells);
        row_of[index] = col_rows[step.layer];
        col_rows[step.layer] += 1;
    }
    var total: usize = 0;
    for (col_width, 0..) |w, layer| total += w + (if (layer + 1 < layer_count) gap_cells else 0);
    if (total > width) return null;
    var height: usize = 0;
    for (col_rows) |n| height = @max(height, n);
    // One blank row between stacked steps keeps vertical edges readable.
    const pitch: usize = 2;
    const rows_total = height * pitch - 1;

    const col_x = try alloc.alloc(usize, layer_count);
    defer alloc.free(col_x);
    var x: usize = 0;
    for (col_width, 0..) |w, layer| {
        col_x[layer] = x;
        x += w + gap_cells;
    }

    var grid = try Grid.init(alloc, rows_total, total);
    defer grid.deinit();

    for (steps, 0..) |step, index| {
        const row = row_of[index] * pitch;
        const col = col_x[step.layer];
        _ = grid.text(row, col, step.glyph, 1);
        const label_cells = cellsOf(step.label);
        if (label_cells <= max_label_cells) {
            _ = grid.text(row, col + 2, step.label, max_label_cells);
        } else {
            const used = grid.text(row, col + 2, step.label, max_label_cells - 1);
            _ = grid.text(row, col + 2 + used, "…", 1);
        }
    }

    // Edges: from the right end of the dependency's column to the left of
    // the dependent's column. The vertical run sits in the middle of the gap
    // just before the dependent's column.
    for (steps, 0..) |step, index| {
        for (step.deps) |dep| {
            const from = steps[dep];
            const from_row = row_of[dep] * pitch;
            const to_row = row_of[index] * pitch;
            const start = col_x[from.layer] + 2 + @min(cellsOf(from.label), max_label_cells) + 1;
            const turn = col_x[step.layer] - gap_cells / 2 - 1;
            const end = col_x[step.layer] - 2;
            // Horizontal run along the source row up to the turn column.
            var c = start;
            while (c < turn) : (c += 1) grid.line(from_row, c, .{ .left = c > start, .right = true });
            if (from_row == to_row) {
                grid.line(from_row, turn, .{ .left = turn > start, .right = true });
            } else if (to_row > from_row) {
                grid.line(from_row, turn, .{ .left = turn > start, .down = true });
                var r = from_row + 1;
                while (r < to_row) : (r += 1) grid.line(r, turn, .{ .up = true, .down = true });
                grid.line(to_row, turn, .{ .up = true, .right = true });
            } else {
                grid.line(from_row, turn, .{ .left = turn > start, .up = true });
                var r = to_row + 1;
                while (r < from_row) : (r += 1) grid.line(r, turn, .{ .up = true, .down = true });
                grid.line(to_row, turn, .{ .down = true, .right = true });
            }
            c = turn + 1;
            while (c <= end) : (c += 1) grid.line(to_row, c, .{ .left = true, .right = c < end });
        }
    }
    return try grid.toRows();
}

// Lanes layout.

/// Gutter rows for the lanes layout, one per step in display order.
pub const Gutter = struct {
    /// Step indices in display order (layer, then plan order).
    order: []u32,
    /// Gutter text for each displayed row (same order), e.g. `├─●`.
    rows: [][]u8,
    /// Cells of the widest gutter row.
    width: usize,

    pub fn deinit(self: *Gutter, alloc: Allocator) void {
        alloc.free(self.order);
        freeRows(alloc, self.rows);
    }
};

/// One gutter row per step in layer order (plan order within a layer). The
/// gutter keeps one lane per step that still has dependents below. A step
/// takes over the lane of a dependency whose last dependent it is;
/// otherwise it opens a free lane joined to its dependency lanes with
/// `├`/`┤` (lane goes on) or `╰`/`╯` (lane ends here).
pub fn gutter(alloc: Allocator, steps: []const Step) !Gutter {
    const order = try alloc.alloc(u32, steps.len);
    errdefer alloc.free(order);
    for (order, 0..) |*slot, index| slot.* = @intCast(index);
    sort_utils.sort(u32, order, steps, struct {
        fn less(s: []const Step, a: u32, b: u32) bool {
            if (s[a].layer != s[b].layer) return s[a].layer < s[b].layer;
            return a < b;
        }
    }.less);
    return gutterInOrder(alloc, steps, order);
}

/// Like `gutter` in plan order (every dependency precedes its dependents,
/// as `plan_dag.repair` guarantees). Callers that list steps in plan order
/// keep their row order.
pub fn gutterPlanOrder(alloc: Allocator, steps: []const Step) !Gutter {
    const order = try alloc.alloc(u32, steps.len);
    errdefer alloc.free(order);
    for (order, 0..) |*slot, index| slot.* = @intCast(index);
    return gutterInOrder(alloc, steps, order);
}

/// Takes ownership of `order`, which must list each dependency before its
/// dependents.
fn gutterInOrder(alloc: Allocator, steps: []const Step, order: []u32) !Gutter {
    errdefer alloc.free(order);

    // Remaining dependents per step, so a lane closes after its last user.
    const pending = try alloc.alloc(u32, steps.len);
    defer alloc.free(pending);
    @memset(pending, 0);
    for (steps) |step| for (step.deps) |dep| {
        pending[dep] += 1;
    };

    var active: std.ArrayList(?u32) = .empty;
    defer active.deinit(alloc);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |row| alloc.free(row);
        out.deinit(alloc);
    }
    var widest: usize = 0;

    for (order) |index| {
        const step = steps[index];
        var lo: ?usize = null;
        var hi: ?usize = null;
        var consumed: ?usize = null;
        for (active.items, 0..) |lane, li| if (lane) |owner| {
            if (std.mem.findScalar(u32, step.deps, owner) == null) continue;
            lo = if (lo) |m| @min(m, li) else li;
            hi = if (hi) |m| @max(m, li) else li;
            if (pending[owner] == 1 and consumed == null) consumed = li;
        };
        const own: usize = consumed orelse blk: {
            for (active.items, 0..) |lane, li| if (lane == null) break :blk li;
            break :blk active.items.len;
        };
        const left = @min(own, lo orelse own);
        const right = @max(own, hi orelse own);

        var row: std.Io.Writer.Allocating = .init(alloc);
        errdefer row.deinit();
        const w = &row.writer;
        const lane_count = @max(active.items.len, own + 1);
        for (0..lane_count) |li| {
            const lane: ?u32 = if (li < active.items.len) active.items[li] else null;
            const is_dep = lane != null and std.mem.findScalar(u32, step.deps, lane.?) != null;
            if (li == own) {
                try w.writeAll("•");
            } else if (is_dep) {
                const ends = pending[lane.?] == 1;
                try w.writeAll(if (li < own) (if (ends) "╰" else "├") else (if (ends) "╯" else "┤"));
            } else if (lane != null) {
                try w.writeAll(if (li > left and li < right) "┼" else "│");
            } else {
                try w.writeAll(if (li > left and li < right) "─" else " ");
            }
            if (li + 1 < lane_count) try w.writeAll(if (li >= left and li < right) "─" else " ");
        }
        widest = @max(widest, 2 * lane_count - 1);
        try out.append(alloc, try row.toOwnedSlice());

        for (step.deps) |dep| {
            pending[dep] -= 1;
        }
        for (active.items) |*lane| if (lane.*) |owner| {
            if (pending[owner] == 0) lane.* = null;
        };
        if (pending[index] > 0) {
            if (own >= active.items.len) try active.append(alloc, null);
            active.items[own] = index;
        }
        while (active.items.len > 0 and active.items[active.items.len - 1] == null) _ = active.pop();
    }
    return .{ .order = order, .rows = try out.toOwnedSlice(alloc), .width = widest };
}

/// Lanes layout: the gutter followed by each step's glyph and label,
/// clipped to `width`.
pub fn lanes(alloc: Allocator, steps: []const Step, width: usize) ![][]u8 {
    var g = try gutter(alloc, steps);
    defer g.deinit(alloc);
    const out = try alloc.alloc([]u8, g.rows.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |row| alloc.free(row);
        alloc.free(out);
    }
    for (g.order, g.rows) |index, prefix| {
        const step = steps[index];
        var row: std.Io.Writer.Allocating = .init(alloc);
        errdefer row.deinit();
        const w = &row.writer;
        try w.writeAll(prefix);
        try w.writeAll(" ");
        try w.writeAll(step.glyph);
        try w.writeAll(" ");
        const used = cellsOf(prefix) + 3;
        const room = if (width > used) width - used else 1;
        if (cellsOf(step.label) <= room) {
            try w.writeAll(step.label);
        } else {
            try w.writeAll(display_width.prefixByWidth(step.label, room -| 1));
            try w.writeAll("…");
        }
        out[built] = try row.toOwnedSlice();
        built += 1;
    }
    return out;
}

// Tests.

const testing = std.testing;

fn render(steps: []const Step, width: usize, comptime mode: enum { wide, lanes }) ![]u8 {
    const rows = switch (mode) {
        .wide => (try wide(testing.allocator, steps, width)) orelse return error.TestDoesNotFit,
        .lanes => try lanes(testing.allocator, steps, width),
    };
    defer freeRows(testing.allocator, rows);
    var out: std.ArrayList(u8) = .empty;
    for (rows) |row| {
        try out.appendSlice(testing.allocator, row);
        try out.append(testing.allocator, '\n');
    }
    return out.toOwnedSlice(testing.allocator);
}

const diamond = [_]Step{
    .{ .glyph = "✓", .label = "Read code", .deps = &.{}, .layer = 0 },
    .{ .glyph = "⠧", .label = "Add flag", .deps = &.{0}, .layer = 1 },
    .{ .glyph = "○", .label = "Add config", .deps = &.{0}, .layer = 1 },
    .{ .glyph = "○", .label = "Run tests", .deps = &.{ 1, 2 }, .layer = 2 },
};

fn expectRender(steps: []const Step, width: usize, comptime mode: anytype, expected: []const u8) !void {
    const text = try render(steps, width, mode);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(expected, text);
}

test "plan graph wide layout draws a fork and a merge" {
    try expectRender(&diamond, 120, .wide,
        \\✓ Read code ─┬─ ⠧ Add flag ───┬─ ○ Run tests
        \\             │                │
        \\             ╰─ ○ Add config ─╯
        \\
    );
}

test "plan graph lanes layout keeps forks and merges visible" {
    try expectRender(&diamond, 60, .lanes,
        \\• ✓ Read code
        \\├─• ⠧ Add flag
        \\• │ ○ Add config
        \\•─╯ ○ Run tests
        \\
    );
}

test "plan graph wide layout gives way to lanes when too wide" {
    var steps: [12]Step = undefined;
    for (&steps, 0..) |*step, index| step.* = .{ .glyph = "○", .label = "A fairly long step label", .deps = if (index == 0) &.{} else &.{0}, .layer = if (index == 0) 0 else 1 };
    try testing.expect((try wide(testing.allocator, &steps, 40)) == null);
    const rows = try layout(testing.allocator, &steps, 40);
    defer freeRows(testing.allocator, rows);
    try testing.expectEqual(@as(usize, 12), rows.len);
    for (rows) |row| try testing.expect(display_width.visibleWidth(row) <= 40);
}

test "plan graph counts double-width labels by cell" {
    const steps = [_]Step{
        .{ .glyph = "✓", .label = "阅读代码", .deps = &.{}, .layer = 0 },
        .{ .glyph = "○", .label = "运行测试", .deps = &.{0}, .layer = 1 },
    };
    try expectRender(&steps, 80, .wide, "✓ 阅读代码 ─── ○ 运行测试\n");
}

test "plan graph gutter matches stable layer ordering across merge runs" {
    var steps: [83]Step = undefined;
    for (&steps, 0..) |*step, i| {
        step.* = .{ .glyph = "o", .label = "step", .deps = &.{}, .layer = @intCast((i * 17) % 5) };
    }
    for ([_]usize{ 0, 1, 2, 19, 20, 21, 40, 41, 83 }) |len| {
        var expected: [steps.len]u32 = undefined;
        for (expected[0..len], 0..) |*slot, i| slot.* = @intCast(i);
        const context: []const Step = steps[0..len];
        std.mem.sort(u32, expected[0..len], context, struct {
            fn less(s: []const Step, a: u32, b: u32) bool {
                if (s[a].layer != s[b].layer) return s[a].layer < s[b].layer;
                return a < b;
            }
        }.less);
        var actual = try gutter(testing.allocator, context);
        defer actual.deinit(testing.allocator);
        try testing.expectEqualSlices(u32, expected[0..len], actual.order);
    }
}

test "plan graph lanes keep a chain step on its predecessor's lane" {
    const steps = [_]Step{
        .{ .glyph = "✓", .label = "Inspect", .deps = &.{}, .layer = 0 },
        .{ .glyph = "●", .label = "Change", .deps = &.{0}, .layer = 1 },
        .{ .glyph = "○", .label = "Docs", .deps = &.{1}, .layer = 2 },
        .{ .glyph = "○", .label = "Tests", .deps = &.{1}, .layer = 2 },
        .{ .glyph = "○", .label = "Run", .deps = &.{ 2, 3 }, .layer = 3 },
    };
    // Dots stacked in one column are connected, as in `git log --graph`:
    // Change follows Inspect, Docs forks off Change's lane, Tests follows
    // on it, and Run merges both.
    try expectRender(&steps, 60, .lanes,
        \\• ✓ Inspect
        \\• ● Change
        \\├─• ○ Docs
        \\• │ ○ Tests
        \\•─╯ ○ Run
        \\
    );
    // Two independent steps never share a column.
    const roots = [_]Step{
        .{ .glyph = "○", .label = "A", .deps = &.{}, .layer = 0 },
        .{ .glyph = "○", .label = "B", .deps = &.{}, .layer = 0 },
        .{ .glyph = "○", .label = "C", .deps = &.{ 0, 1 }, .layer = 1 },
    };
    try expectRender(&roots, 60, .lanes,
        \\• ○ A
        \\│ • ○ B
        \\•─╯ ○ C
        \\
    );
}
