//! Character-mode renderer for all 19 Scene IR node types, shared by the
//! interactive viewer and the compact inline card. Rendering is a pure
//! function of the scene, the viewer's local view state (`Local`), and
//! `Options`; it never emits Kitty APC or Sixel DCS. A raster-eligible node
//! (canvas, image, heatmap, dense chart) only reserves blank rows and reports
//! the rectangle in `Lines.raster`; the viewer places the raster outside the
//! shadow grid. Graph boxes and routes reuse the shared graph layout and
//! canvas. Every state is told by glyph and word, so NO_COLOR keeps meaning.
const std = @import("std");
const draw = @import("draw.zig");
const graph = @import("../graph/root.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const visual_math = @import("../../core/visual/math.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Error = draw.Error;
const Lines = draw.Lines;
const Line = draw.Line;
const Palette = draw.Palette;
const str = draw.str;
const num = draw.num;
const boolean = draw.boolean;
const items = draw.items;

pub const NodeType = enum {
    stack,
    split,
    grid,
    tabs,
    collapse,
    callout,
    text,
    math,
    progress,
    metric_row,
    kv,
    table,
    log_view,
    tree,
    code,
    diff,
    graph,
    chart,
    canvas,
    image,
    controls,
};

pub fn nodeType(node: Value) ?NodeType {
    return std.meta.stringToEnum(NodeType, str(node, "type") orelse return null);
}

/// Nesting beyond this renders a note instead of recursing.
const max_depth = 32;
/// Graph canvases larger than this fall back to the edge list.
const max_graph_cells: usize = 1 << 18;

// --- local view state ---

/// A pending edit of a control, keyed by control id.
pub const LocalValue = union(enum) {
    flag: bool,
    number: f64,
    text: []u8,
};

/// Per-node view flags keyed by node key (or node key + "/" + item id for
/// tree items).
pub const ViewFlags = struct {
    tab: ?usize = null,
    open: ?bool = null,
    cursor: usize = 0,
    sort_col: ?usize = null,
    sort_desc: bool = false,
    detail: bool = false,
};

/// View state the viewer keeps locally: never sent anywhere except through
/// explicit action intents.
pub const Local = struct {
    values: std.StringArrayHashMapUnmanaged(LocalValue) = .empty,
    view: std.StringHashMapUnmanaged(ViewFlags) = .empty,
    /// Query rows by source alias; keys and values are borrowed from the
    /// owner of the parsed results.
    sources: std.StringHashMapUnmanaged(Value) = .empty,

    pub fn deinit(self: *Local, alloc: Allocator) void {
        var it = self.values.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            if (entry.value_ptr.* == .text) alloc.free(entry.value_ptr.text);
        }
        self.values.deinit(alloc);
        var vit = self.view.keyIterator();
        while (vit.next()) |k| alloc.free(k.*);
        self.view.deinit(alloc);
        self.sources.deinit(alloc);
        self.* = .{};
    }

    pub fn flags(self: *const Local, key: []const u8) ViewFlags {
        return self.view.get(key) orelse .{};
    }

    pub fn flagsPtr(self: *Local, alloc: Allocator, key: []const u8) Error!*ViewFlags {
        const gop = try self.view.getOrPut(alloc, key);
        if (!gop.found_existing) {
            gop.key_ptr.* = alloc.dupe(u8, key) catch |err| {
                self.view.removeByPtr(gop.key_ptr);
                return err;
            };
            gop.value_ptr.* = .{};
        }
        return gop.value_ptr;
    }

    pub fn value(self: *const Local, id: []const u8) ?LocalValue {
        return self.values.get(id);
    }

    pub fn setValue(self: *Local, alloc: Allocator, id: []const u8, v: LocalValue) Error!void {
        const owned: LocalValue = switch (v) {
            .text => |t| .{ .text = try alloc.dupe(u8, t) },
            else => v,
        };
        errdefer if (owned == .text) alloc.free(owned.text);
        const gop = try self.values.getOrPut(alloc, id);
        if (gop.found_existing) {
            if (gop.value_ptr.* == .text) alloc.free(gop.value_ptr.text);
        } else {
            gop.key_ptr.* = alloc.dupe(u8, id) catch |err| {
                _ = self.values.pop();
                return err;
            };
        }
        gop.value_ptr.* = owned;
    }
};

// --- control values ---

pub fn controlFlag(local: *const Local, item: Value) bool {
    if (local.value(str(item, "id") orelse "")) |v| if (v == .flag) return v.flag;
    return boolean(item, "value") orelse false;
}

pub fn controlNumber(local: *const Local, item: Value) f64 {
    if (local.value(str(item, "id") orelse "")) |v| if (v == .number) return v.number;
    return num(item, "value") orelse num(item, "min") orelse 0;
}

pub fn controlText(local: *const Local, item: Value) []const u8 {
    if (local.value(str(item, "id") orelse "")) |v| if (v == .text) return v.text;
    return str(item, "value") orelse "";
}

/// The step of a stepper with local edits applied.
pub fn stepperStep(local: *const Local, item: Value) i64 {
    if (local.value(str(item, "id") orelse "")) |v| if (v == .number) return @intFromFloat(v.number);
    return @intFromFloat(num(item, "step") orelse 0);
}

pub fn optionIndex(item: Value, current: []const u8) usize {
    for (items(item, "options"), 0..) |opt, i| {
        if (std.mem.eql(u8, str(opt, "value") orelse "", current)) return i;
    }
    return 0;
}

// --- keys and structure ---

pub fn childPath(a: Allocator, path: []const u8, segment: []const u8) Error![]const u8 {
    return std.mem.concat(a, u8, &.{ path, ".", segment });
}

/// Stable identity of a node: its `id`, else its structural path.
pub fn nodeKey(node: Value, path: []const u8) []const u8 {
    return str(node, "id") orelse path;
}

pub fn itemKey(a: Allocator, node_key: []const u8, item_id: []const u8) Error![]const u8 {
    return std.mem.concat(a, u8, &.{ node_key, "/", item_id });
}

pub fn activeTab(node: Value, key: []const u8, local: *const Local) usize {
    const tabs = items(node, "tabs");
    if (tabs.len == 0) return 0;
    if (local.flags(key).tab) |t| return @min(t, tabs.len - 1);
    if (str(node, "active")) |active| {
        for (tabs, 0..) |tab, i| if (std.mem.eql(u8, str(tab, "id") orelse "", active)) return i;
    }
    return 0;
}

pub fn collapseOpen(node: Value, key: []const u8, local: *const Local) bool {
    return local.flags(key).open orelse (boolean(node, "open") orelse false);
}

// --- focusables ---

pub const FocusKind = enum { tabs, collapse, table, log_view, tree, graph_node, canvas_hit, control };

pub const Focusable = struct {
    kind: FocusKind,
    /// Unique among focusables; compared against `Options.focus`.
    key: []const u8,
    /// The scene node owning this focusable.
    node: Value,
    /// Key of the owning node.
    node_key: []const u8,
    /// Graph node, canvas shape, or control item; `.null` for whole nodes.
    item: Value = .null,
};

/// Lists focusable elements in render order, skipping hidden tab panels
/// and closed collapses.
pub fn collectFocusables(a: Allocator, root: Value, local: *const Local) Error![]Focusable {
    var out: std.ArrayList(Focusable) = .empty;
    try collectInto(a, &out, root, "$", local, 0);
    return out.items;
}

fn collectInto(a: Allocator, out: *std.ArrayList(Focusable), node: Value, path: []const u8, local: *const Local, depth: usize) Error!void {
    if (depth > max_depth) return;
    const kind = nodeType(node) orelse return;
    const key = nodeKey(node, path);
    switch (kind) {
        .stack, .grid => for (items(node, "children"), 0..) |child, i| {
            try collectInto(a, out, child, try childPath(a, path, try std.fmt.allocPrint(a, "{d}", .{i})), local, depth + 1);
        },
        .split => {
            if (draw.field(node, "primary")) |p| try collectInto(a, out, p, try childPath(a, path, "p"), local, depth + 1);
            if (draw.field(node, "secondary")) |s| try collectInto(a, out, s, try childPath(a, path, "s"), local, depth + 1);
        },
        .tabs => {
            const tabs = items(node, "tabs");
            if (tabs.len == 0) return;
            try out.append(a, .{ .kind = .tabs, .key = key, .node = node, .node_key = key });
            const active = activeTab(node, key, local);
            if (draw.field(tabs[active], "content")) |content| {
                try collectInto(a, out, content, try childPath(a, path, try std.fmt.allocPrint(a, "t{d}", .{active})), local, depth + 1);
            }
        },
        .collapse => {
            try out.append(a, .{ .kind = .collapse, .key = key, .node = node, .node_key = key });
            if (collapseOpen(node, key, local)) {
                if (draw.field(node, "content")) |content| try collectInto(a, out, content, try childPath(a, path, "c"), local, depth + 1);
            }
        },
        .table => if (rowsOf(node, local).len > 0) try out.append(a, .{ .kind = .table, .key = key, .node = node, .node_key = key }),
        .log_view => if (entriesOf(node, local).len > 0) try out.append(a, .{ .kind = .log_view, .key = key, .node = node, .node_key = key }),
        .tree => if (items(node, "nodes").len > 0) try out.append(a, .{ .kind = .tree, .key = key, .node = node, .node_key = key }),
        .graph => for (items(node, "nodes")) |gn| {
            const id = str(gn, "id") orelse continue;
            try out.append(a, .{ .kind = .graph_node, .key = try itemKey(a, key, id), .node = node, .node_key = key, .item = gn });
        },
        .canvas => {
            const hits = try canvasHits(a, node);
            for (hits) |shape| {
                try out.append(a, .{ .kind = .canvas_hit, .key = try itemKey(a, key, str(shape, "hit_id").?), .node = node, .node_key = key, .item = shape });
            }
        },
        .controls => for (items(node, "items")) |item| {
            const id = str(item, "id") orelse continue;
            if (boolean(item, "disabled") orelse false) continue;
            try out.append(a, .{ .kind = .control, .key = try itemKey(a, key, id), .node = node, .node_key = key, .item = item });
        },
        else => {},
    }
}

/// Shapes carrying a `hit_id`, first occurrence of each id only.
pub fn canvasHits(a: Allocator, node: Value) Error![]const Value {
    var out: std.ArrayList(Value) = .empty;
    outer: for (items(node, "shapes")) |shape| {
        const id = str(shape, "hit_id") orelse continue;
        for (out.items) |seen| if (std.mem.eql(u8, str(seen, "hit_id").?, id)) continue :outer;
        try out.append(a, shape);
    }
    return out.items;
}

// --- table, log, and tree data ---

fn arrayOf(v: ?Value) []const Value {
    const val = v orelse return &.{};
    return switch (val) {
        .array => |arr| arr.items,
        .object => items(val, "rows"),
        else => &.{},
    };
}

/// Inline rows, else rows the viewer fetched for `source`.
pub fn rowsOf(node: Value, local: *const Local) []const Value {
    if (draw.field(node, "rows")) |rows| return arrayOf(rows);
    return arrayOf(local.sources.get(str(node, "source") orelse return &.{}));
}

pub fn entriesOf(node: Value, local: *const Local) []const Value {
    if (draw.field(node, "entries")) |entries| return arrayOf(entries);
    return arrayOf(local.sources.get(str(node, "source") orelse return &.{}));
}

fn cellText(a: Allocator, row: Value, key: []const u8) Error![]const u8 {
    return draw.valueText(a, draw.field(row, key) orelse return "");
}

fn rowMatches(a: Allocator, row: Value, columns: []const Value, filter: []const u8) Error!bool {
    if (filter.len == 0) return true;
    for (columns) |col| {
        if (draw.containsIgnoreCase(try cellText(a, row, str(col, "key") orelse continue), filter)) return true;
    }
    return false;
}

const SortCtx = struct { a: Allocator, rows: []const Value, key: []const u8, desc: bool };

fn sortLess(ctx: SortCtx, lhs: usize, rhs: usize) bool {
    const l = draw.field(ctx.rows[lhs], ctx.key) orelse Value.null;
    const r = draw.field(ctx.rows[rhs], ctx.key) orelse Value.null;
    const order = blk: {
        if (draw.toF64(l)) |lf| if (draw.toF64(r)) |rf| break :blk std.math.order(lf, rf);
        const ls = draw.valueText(ctx.a, l) catch "";
        const rs = draw.valueText(ctx.a, r) catch "";
        break :blk std.ascii.orderIgnoreCase(ls, rs);
    };
    // Ties keep source order in both directions.
    if (order == .eq) return lhs < rhs;
    return if (ctx.desc) order == .gt else order == .lt;
}

/// Rows after the local filter and sort, in display order.
pub fn tableRows(a: Allocator, node: Value, key: []const u8, local: *const Local, filter: []const u8) Error![]Value {
    const rows = rowsOf(node, local);
    const columns = items(node, "columns");
    const apply_filter = boolean(node, "filterable") orelse true;
    var idx: std.ArrayList(usize) = .empty;
    for (rows, 0..) |row, i| {
        if (!apply_filter or try rowMatches(a, row, columns, filter)) try idx.append(a, i);
    }
    const f = local.flags(key);
    if (f.sort_col) |col| if (col < columns.len and (boolean(node, "sortable") orelse true)) {
        const ctx: SortCtx = .{ .a = a, .rows = rows, .key = str(columns[col], "key") orelse "", .desc = f.sort_desc };
        std.mem.sort(usize, idx.items, ctx, sortLess);
    };
    const out = try a.alloc(Value, idx.items.len);
    for (out, idx.items) |*slot, i| slot.* = rows[i];
    return out;
}

fn levelAllowed(node: Value, level: []const u8) bool {
    const levels = items(node, "levels");
    if (levels.len == 0) return true;
    for (levels) |l| {
        if (l == .string and std.ascii.eqlIgnoreCase(l.string, level)) return true;
    }
    return false;
}

/// Entries passing the level allow-list and the local search.
pub fn logEntries(a: Allocator, node: Value, local: *const Local, filter: []const u8) Error![]Value {
    var out: std.ArrayList(Value) = .empty;
    for (entriesOf(node, local)) |entry| {
        if (!levelAllowed(node, str(entry, "level") orelse "")) continue;
        if (filter.len > 0) {
            const hit = draw.containsIgnoreCase(str(entry, "message") orelse "", filter) or
                draw.containsIgnoreCase(str(entry, "source") orelse "", filter) or
                draw.containsIgnoreCase(str(entry, "level") orelse "", filter);
            if (!hit) continue;
        }
        try out.append(a, entry);
    }
    return out.items;
}

pub const TreeRow = struct {
    node: Value,
    key: []const u8,
    depth: usize,
    /// Bit d is set when the ancestor at depth d is its parent's last child.
    last_mask: u64,
    is_last: bool,
    has_children: bool,
    expanded: bool,
};

/// Visible tree rows: roots plus children of expanded nodes.
pub fn treeRows(a: Allocator, node: Value, key: []const u8, local: *const Local) Error![]TreeRow {
    var out: std.ArrayList(TreeRow) = .empty;
    try treeWalk(a, &out, items(node, "nodes"), key, local, 0, 0);
    return out.items;
}

fn treeWalk(a: Allocator, out: *std.ArrayList(TreeRow), nodes: []const Value, key: []const u8, local: *const Local, depth: usize, mask: u64) Error!void {
    if (depth > max_depth) return;
    for (nodes, 0..) |tn, i| {
        const id = str(tn, "id") orelse str(tn, "label") orelse "";
        const k = try itemKey(a, key, id);
        const children = items(tn, "children");
        const expanded = local.flags(k).open orelse (boolean(tn, "expanded") orelse (depth == 0));
        const is_last = i + 1 == nodes.len;
        try out.append(a, .{ .node = tn, .key = k, .depth = depth, .last_mask = mask, .is_last = is_last, .has_children = children.len > 0, .expanded = expanded });
        if (children.len > 0 and expanded) {
            const bit: u64 = if (is_last and depth < 63) @as(u64, 1) << @intCast(depth) else 0;
            try treeWalk(a, out, children, key, local, depth + 1, mask | bit);
        }
    }
}

// --- rendering ---

pub const Options = struct {
    /// Key of the focused focusable.
    focus: ?[]const u8 = null,
    filter: []const u8 = "",
    /// Inline card previews: bounded rows, no reserved raster.
    compact: bool = false,
    /// Raster-eligible nodes reserve a viewport instead of drawing glyphs.
    raster_enabled: bool = false,
    /// A title the surrounding chrome already shows; the root node does
    /// not repeat it.
    suppress_title: []const u8 = "",
    /// Node id whose raster is cached; its viewport renders blank.
    raster_ready_id: ?[]const u8 = null,
};

const Ctx = struct {
    a: Allocator,
    pal: Palette,
    local: *const Local,
    opts: Options,
    raster_claimed: bool = false,
    /// The root's own title when the chrome already shows it.
    hidden_title: ?[]const u8 = null,

    fn line(c: *const Ctx, width: usize) Line {
        return Line.init(c.a, width);
    }

    fn focused(c: *const Ctx, key: []const u8) bool {
        const f = c.opts.focus orelse return false;
        return std.mem.eql(u8, f, key);
    }

    /// True when the focused key is `key` or one of its items.
    fn focusWithin(c: *const Ctx, key: []const u8) bool {
        const f = c.opts.focus orelse return false;
        return std.mem.eql(u8, f, key) or (std.mem.startsWith(u8, f, key) and f.len > key.len and f[key.len] == '/');
    }
};

/// Renders `node` into rows no wider than `width` cells.
pub fn render(a: Allocator, node: Value, width: usize, pal: Palette, local: *const Local, opts: Options) Error!Lines {
    var c: Ctx = .{ .a = a, .pal = pal, .local = local, .opts = opts };
    if (opts.suppress_title.len > 0) if (str(node, "title")) |t| if (std.mem.eql(u8, t, opts.suppress_title)) {
        c.hidden_title = t;
    };
    return renderNode(&c, node, "$", width, 0);
}

fn renderNode(c: *Ctx, node: Value, path: []const u8, width: usize, depth: usize) Error!Lines {
    var out: Lines = .{};
    if (width == 0) return out;
    if (depth > max_depth) {
        try note(c, &out, width, "nesting too deep to show");
        return out;
    }
    const kind = nodeType(node) orelse return out;
    const key = nodeKey(node, path);
    return switch (kind) {
        .stack => renderStack(c, node, path, width, depth),
        .split => renderSplit(c, node, path, width, depth),
        .grid => renderGrid(c, node, path, width, depth),
        .tabs => renderTabs(c, node, path, key, width, depth),
        .collapse => renderCollapse(c, node, path, key, width, depth),
        .callout => renderCallout(c, node, width),
        .text => renderText(c, node, width),
        .math => renderMath(c, node, width),
        .progress => renderProgress(c, node, width),
        .metric_row => renderMetrics(c, node, width),
        .kv => renderKv(c, node, width),
        .table => renderTable(c, node, key, width),
        .log_view => renderLog(c, node, key, width),
        .tree => renderTree(c, node, key, width),
        .code => renderCode(c, node, width),
        .diff => renderDiff(c, node, width),
        .graph => renderGraph(c, node, key, width),
        .chart => renderChart(c, node, width),
        .canvas => renderCanvas(c, node, key, width),
        .image => renderImage(c, node, width),
        .controls => renderControls(c, node, key, width),
    };
}

fn note(c: *const Ctx, out: *Lines, width: usize, text: []const u8) Error!void {
    var line = c.line(width);
    try line.putEllipsis(c.pal.tertiary, text);
    try out.pushLine(c.a, &line);
}

fn pushWrapped(c: *const Ctx, out: *Lines, text: []const u8, width: usize, indent: usize, style: []const u8) Error!void {
    if (width <= indent) return;
    for (try draw.wrap(c.a, text, width - indent)) |row| {
        var line = c.line(width);
        try line.pad(indent);
        try line.put(style, row);
        try out.pushLine(c.a, &line);
    }
}

fn proseWidth(width: usize) usize {
    return @min(width, draw.readable_measure_cells);
}

/// A bold section heading; outside the compact card a blank row follows
/// so whitespace, not rules, separates heading from content.
fn titleRow(c: *const Ctx, out: *Lines, node: Value, width: usize) Error!void {
    const t = str(node, "title") orelse return;
    if (c.hidden_title) |hidden| if (t.ptr == hidden.ptr) return;
    var line = c.line(width);
    try line.putEllipsis(c.pal.title, t);
    try out.pushLine(c.a, &line);
    if (!c.opts.compact) try out.blank(c.a);
}

/// Blank rows between sibling sections: two in the viewer, one in the card.
fn sectionGap(c: *const Ctx) usize {
    return if (c.opts.compact) 1 else 2;
}

/// Cells between side-by-side sections: whitespace stands in for frames.
const column_gap: usize = 4;

fn indexSegment(c: *const Ctx, i: usize) Error![]const u8 {
    return std.fmt.allocPrint(c.a, "{d}", .{i});
}

// --- layout nodes ---

fn renderStack(c: *Ctx, node: Value, path: []const u8, width: usize, depth: usize) Error!Lines {
    var out: Lines = .{};
    try titleRow(c, &out, node, width);
    const children = items(node, "children");
    const horizontal = std.mem.eql(u8, str(node, "direction") orelse "vertical", "horizontal");
    const gap: usize = @intFromFloat(std.math.clamp(num(node, "gap") orelse @as(f64, @floatFromInt(sectionGap(c))), 0, 2));
    const col_gap = column_gap;
    if (horizontal and children.len > 1 and !c.opts.compact) {
        const each = (width -| col_gap * (children.len - 1)) / children.len;
        if (each >= 16) {
            const parts = try c.a.alloc(Lines, children.len);
            const widths = try c.a.alloc(usize, children.len);
            for (children, parts, widths, 0..) |child, *part, *w, i| {
                w.* = each;
                part.* = try renderNode(c, child, try childPath(c.a, path, try indexSegment(c, i)), each, depth + 1);
            }
            try out.append(c.a, try draw.mergeColumns(c.a, parts, widths, col_gap));
            return out;
        }
    }
    for (children, 0..) |child, i| {
        if (i > 0) for (0..gap) |_| try out.blank(c.a);
        try out.append(c.a, try renderNode(c, child, try childPath(c.a, path, try indexSegment(c, i)), width, depth + 1));
    }
    return out;
}

fn renderSplit(c: *Ctx, node: Value, path: []const u8, width: usize, depth: usize) Error!Lines {
    var out: Lines = .{};
    const primary = draw.field(node, "primary") orelse Value.null;
    const secondary = draw.field(node, "secondary") orelse Value.null;
    const vertical = std.mem.eql(u8, str(node, "direction") orelse "horizontal", "vertical");
    const ratio = std.math.clamp(num(node, "ratio") orelse 0.5, 0.1, 0.9);
    const gap = column_gap;
    const first_w: usize = @intFromFloat(@as(f64, @floatFromInt(width -| gap)) * ratio);
    const second_w = (width -| gap) -| first_w;
    if (vertical or c.opts.compact or first_w < 16 or second_w < 16) {
        try out.append(c.a, try renderNode(c, primary, try childPath(c.a, path, "p"), width, depth + 1));
        for (0..sectionGap(c)) |_| try out.blank(c.a);
        try out.append(c.a, try renderNode(c, secondary, try childPath(c.a, path, "s"), width, depth + 1));
        return out;
    }
    const parts = [_]Lines{
        try renderNode(c, primary, try childPath(c.a, path, "p"), first_w, depth + 1),
        try renderNode(c, secondary, try childPath(c.a, path, "s"), second_w, depth + 1),
    };
    return draw.mergeColumns(c.a, &parts, &.{ first_w, second_w }, gap);
}

fn renderGrid(c: *Ctx, node: Value, path: []const u8, width: usize, depth: usize) Error!Lines {
    var out: Lines = .{};
    const children = items(node, "children");
    const gap = column_gap;
    var columns: usize = @intFromFloat(std.math.clamp(num(node, "columns") orelse 2, 1, 6));
    while (columns > 1 and (width -| gap * (columns - 1)) / columns < 18) columns -= 1;
    if (c.opts.compact) columns = 1;
    const each = (width -| gap * (columns - 1)) / columns;
    var start: usize = 0;
    while (start < children.len) : (start += columns) {
        if (start > 0) for (0..sectionGap(c)) |_| try out.blank(c.a);
        const end = @min(start + columns, children.len);
        const parts = try c.a.alloc(Lines, end - start);
        const widths = try c.a.alloc(usize, end - start);
        for (children[start..end], parts, widths, start..) |child, *part, *w, i| {
            w.* = each;
            part.* = try renderNode(c, child, try childPath(c.a, path, try indexSegment(c, i)), each, depth + 1);
        }
        try out.append(c.a, try draw.mergeColumns(c.a, parts, widths, gap));
    }
    return out;
}

fn renderTabs(c: *Ctx, node: Value, path: []const u8, key: []const u8, width: usize, depth: usize) Error!Lines {
    var out: Lines = .{};
    const tabs = items(node, "tabs");
    if (tabs.len == 0) return out;
    const active = activeTab(node, key, c.local);
    const focused = c.focused(key);
    var line = c.line(width);
    try line.put(c.pal.accent, if (focused) "› " else "  ");
    for (tabs, 0..) |tab, i| {
        if (i > 0) try line.pad(2);
        const label = str(tab, "label") orelse str(tab, "id") orelse "";
        if (i == active) {
            try line.put(if (focused) c.pal.accent else c.pal.title, try std.fmt.allocPrint(c.a, "[{s}]", .{label}));
        } else {
            try line.put(c.pal.secondary, try std.fmt.allocPrint(c.a, " {s} ", .{label}));
        }
    }
    if (focused) out.markFocus();
    try out.pushLine(c.a, &line);
    try out.blank(c.a);
    if (draw.field(tabs[active], "content")) |content| {
        try out.append(c.a, try renderNode(c, content, try childPath(c.a, path, try std.fmt.allocPrint(c.a, "t{d}", .{active})), width, depth + 1));
    }
    return out;
}

fn renderCollapse(c: *Ctx, node: Value, path: []const u8, key: []const u8, width: usize, depth: usize) Error!Lines {
    var out: Lines = .{};
    const open = collapseOpen(node, key, c.local);
    const focused = c.focused(key);
    var line = c.line(width);
    try line.put(c.pal.accent, if (focused) "› " else "  ");
    try line.put(if (focused) c.pal.accent else c.pal.secondary, if (open) "▾ " else "▸ ");
    try line.putEllipsis(if (focused) c.pal.accent else c.pal.title, str(node, "title") orelse "");
    if (focused) out.markFocus();
    try out.pushLine(c.a, &line);
    if (!open) return out;
    const content = draw.field(node, "content") orelse return out;
    const inner = try renderNode(c, content, try childPath(c.a, path, "c"), width -| 4, depth + 1);
    const indented = try indentLines(c, inner, 4);
    try out.append(c.a, indented);
    return out;
}

fn indentLines(c: *const Ctx, lines: Lines, n: usize) Error!Lines {
    var out = lines;
    out.items = .empty;
    const pad = try c.a.alloc(u8, n);
    @memset(pad, ' ');
    for (lines.items.items) |row| try out.push(c.a, if (row.len == 0) row else try std.mem.concat(c.a, u8, &.{ pad, row }));
    if (out.raster) |*r| r.col += n;
    return out;
}

// --- prose nodes ---

fn renderCallout(c: *Ctx, node: Value, width: usize) Error!Lines {
    var out: Lines = .{};
    const tone = str(node, "tone");
    const w = proseWidth(width);
    const text = str(node, "text") orelse "";
    if (str(node, "title")) |title| {
        var line = c.line(w);
        try line.put(c.pal.tone(tone), draw.toneGlyph(tone));
        try line.pad(1);
        try line.putEllipsis(c.pal.title, title);
        try out.pushLine(c.a, &line);
        try pushWrapped(c, &out, text, w, 2, c.pal.secondary);
        return out;
    }
    // Untitled: the glyph leads the text itself, no header row.
    if (w <= 2) return out;
    for (try draw.wrap(c.a, text, w - 2), 0..) |row, i| {
        var line = c.line(w);
        if (i == 0) {
            try line.put(c.pal.tone(tone), draw.toneGlyph(tone));
            try line.pad(1);
        } else try line.pad(2);
        try line.put(c.pal.secondary, row);
        try out.pushLine(c.a, &line);
    }
    return out;
}

fn renderText(c: *Ctx, node: Value, width: usize) Error!Lines {
    var out: Lines = .{};
    const text = str(node, "text") orelse "";
    const style = if (str(node, "tone") != null) c.pal.tone(str(node, "tone")) else c.pal.primary;
    if (boolean(node, "mono") orelse false) {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |row| {
            var line = c.line(width);
            try line.put(c.pal.accent, try expandTabs(c.a, row));
            try out.pushLine(c.a, &line);
        }
        return out;
    }
    try pushWrapped(c, &out, text, proseWidth(width), 0, style);
    return out;
}

fn renderMetrics(c: *Ctx, node: Value, width: usize) Error!Lines {
    var out: Lines = .{};
    const metrics = items(node, "items");
    const gap: usize = if (c.opts.compact) 4 else 6;
    var labels = c.line(width);
    var values = c.line(width);
    var used: usize = 0;
    for (metrics) |m| {
        const label = str(m, "label") orelse "";
        const val = try draw.valueText(c.a, draw.field(m, "value") orelse .null);
        const delta = str(m, "delta");
        const tone = str(m, "tone");
        const glyph = if (tone != null and !std.mem.eql(u8, draw.toneGlyph(tone), "•")) draw.toneGlyph(tone) else "";
        const value_text = if (delta) |d|
            try std.fmt.allocPrint(c.a, "{s}  {s}{s}", .{ val, glyph, d })
        else if (glyph.len > 0) try std.fmt.allocPrint(c.a, "{s}  {s}", .{ val, glyph }) else val;
        const w = @max(display_width.visibleWidth(label), display_width.visibleWidth(value_text));
        if (used > 0 and used + gap + w > width) {
            try out.pushLine(c.a, &labels);
            try out.pushLine(c.a, &values);
            try out.blank(c.a);
            labels = c.line(width);
            values = c.line(width);
            used = 0;
        }
        if (used > 0) {
            used += gap;
            try labels.padTo(used);
            try values.padTo(used);
        }
        try labels.putEllipsis(c.pal.tertiary, label);
        try values.put(c.pal.title, val);
        if (value_text.len > val.len) try values.put(c.pal.tone(tone), value_text[val.len..]);
        used += w;
    }
    if (used > 0) {
        try out.pushLine(c.a, &labels);
        try out.pushLine(c.a, &values);
    }
    return out;
}

fn renderKv(c: *Ctx, node: Value, width: usize) Error!Lines {
    var out: Lines = .{};
    try titleRow(c, &out, node, width);
    const pairs = items(node, "items");
    var key_w: usize = 0;
    for (pairs) |p| key_w = @max(key_w, display_width.visibleWidth(str(p, "key") orelse ""));
    key_w = @min(key_w, @max(width / 3, 4));
    const shown = if (c.opts.compact) @min(pairs.len, 5) else pairs.len;
    for (pairs[0..shown]) |p| {
        const val = try draw.valueText(c.a, draw.field(p, "value") orelse .null);
        const val_w = width -| (key_w + 2);
        const rows = try draw.wrap(c.a, val, @max(val_w, 1));
        var line = c.line(width);
        try line.put(c.pal.tertiary, try draw.aligned(c.a, try draw.sanitize(c.a, str(p, "key") orelse ""), key_w, .left));
        try line.pad(2);
        const tone = str(p, "tone");
        if (tone != null and !std.mem.eql(u8, draw.toneGlyph(tone), "•")) {
            try line.put(c.pal.tone(tone), draw.toneGlyph(tone));
            try line.pad(1);
        }
        try line.put(c.pal.tone(tone), if (rows.len > 0) rows[0] else "");
        try out.pushLine(c.a, &line);
        if (rows.len > 1) for (rows[1..]) |row| {
            var cont = c.line(width);
            try cont.pad(key_w + 2);
            try cont.put(c.pal.tone(tone), row);
            try out.pushLine(c.a, &cont);
        };
    }
    if (shown < pairs.len) try note(c, &out, width, try std.fmt.allocPrint(c.a, "+{d} more", .{pairs.len - shown}));
    return out;
}

// --- data nodes ---

fn renderTable(c: *Ctx, node: Value, key: []const u8, width: usize) Error!Lines {
    var out: Lines = .{};
    try titleRow(c, &out, node, width);
    const columns = items(node, "columns");
    if (columns.len == 0) return out;
    const total = rowsOf(node, c.local).len;
    const rows = try tableRows(c.a, node, key, c.local, c.opts.filter);
    const focused = c.focused(key);
    const flags = c.local.flags(key);
    const cursor = if (rows.len > 0) @min(flags.cursor, rows.len - 1) else 0;
    const limit: usize = if (c.opts.compact) 4 else rows.len;
    const shown = @min(rows.len, limit);

    const cells = try c.a.alloc([]const []const u8, shown);
    for (cells, rows[0..shown]) |*row_cells, row| {
        const texts = try c.a.alloc([]const u8, columns.len);
        for (texts, columns) |*t, col| t.* = try draw.sanitize(c.a, try cellText(c.a, row, str(col, "key") orelse ""));
        row_cells.* = texts;
    }
    const labels = try c.a.alloc([]const u8, columns.len);
    for (labels, columns, 0..) |*l, col, i| {
        const base = try draw.sanitize(c.a, str(col, "label") orelse str(col, "key") orelse "");
        l.* = if (flags.sort_col == i) try std.mem.concat(c.a, u8, &.{ base, if (flags.sort_desc) " ▼" else " ▲" }) else base;
    }
    const widths = try c.a.alloc(usize, columns.len);
    for (widths, 0..) |*w, i| {
        w.* = display_width.visibleWidth(labels[i]);
        for (cells) |row_cells| w.* = @max(w.*, display_width.visibleWidth(row_cells[i]));
        w.* = @max(@min(w.*, 48), 1);
    }
    const caret_w: usize = 2;
    const gap: usize = 2;
    var visible = columns.len;
    while (true) {
        var sum: usize = caret_w;
        for (widths[0..visible], 0..) |w, i| sum += w + (if (i > 0) gap else 0);
        if (sum <= width) break;
        var widest: usize = 0;
        for (widths[0..visible], 0..) |w, i| if (w > widths[widest]) {
            widest = i;
        };
        if (widths[widest] > 6) {
            widths[widest] -= 1;
        } else if (visible > 1) {
            visible -= 1;
        } else break;
    }

    var header = c.line(width);
    try header.pad(caret_w);
    for (labels[0..visible], widths[0..visible], columns[0..visible], 0..) |l, w, col, i| {
        if (i > 0) try header.pad(gap);
        try header.put(c.pal.label, try draw.aligned(c.a, l, w, draw.parseAlign(str(col, "align"))));
    }
    try out.pushLine(c.a, &header);

    for (cells, 0..) |row_cells, r| {
        const selected = focused and r == cursor;
        const style = if (selected) c.pal.accent else c.pal.secondary;
        var line = c.line(width);
        try line.put(c.pal.accent, if (selected) "› " else "  ");
        for (row_cells[0..visible], widths[0..visible], columns[0..visible], 0..) |t, w, col, i| {
            if (i > 0) try line.pad(gap);
            try line.put(style, try draw.aligned(c.a, t, w, draw.parseAlign(str(col, "align"))));
        }
        if (selected) out.markFocus();
        try out.pushLine(c.a, &line);
    }
    if (rows.len == 0) {
        if (total == 0 and str(node, "source") != null) {
            if (!c.opts.compact) try note(c, &out, width, "  press / to search");
        } else {
            try note(c, &out, width, if (c.opts.filter.len > 0) "  no rows match the filter" else "  no rows");
        }
    }
    var meta: std.ArrayList(u8) = .empty;
    if (shown < rows.len) try meta.print(c.a, "+{d} more rows", .{rows.len - shown});
    if (rows.len != total) try meta.print(c.a, "{s}{d} of {d} rows match \"{s}\"", .{ if (meta.items.len > 0) "  " else "", rows.len, total, c.opts.filter });
    if (visible < columns.len) try meta.print(c.a, "{s}{d} columns hidden", .{ if (meta.items.len > 0) "  " else "", columns.len - visible });
    if (meta.items.len > 0) {
        var line = c.line(width);
        try line.pad(caret_w);
        try line.putEllipsis(c.pal.tertiary, meta.items);
        try out.pushLine(c.a, &line);
    }
    return out;
}

pub fn levelBadge(level: []const u8) []const u8 {
    const pairs = [_]struct { []const u8, []const u8 }{
        .{ "error", "[ERR]" }, .{ "err", "[ERR]" },     .{ "fatal", "[FTL]" },
        .{ "warn", "[WRN]" },  .{ "warning", "[WRN]" }, .{ "info", "[INF]" },
        .{ "debug", "[DBG]" }, .{ "trace", "[TRC]" },
    };
    for (pairs) |p| if (std.ascii.eqlIgnoreCase(level, p[0])) return p[1];
    return if (level.len == 0) "[   ]" else "[LOG]";
}

/// Appends `text`, underlining case-insensitive matches of `needle`.
fn putHighlighted(c: *const Ctx, line: *Line, style: []const u8, text: []const u8, needle: []const u8) Error!void {
    const clean = try draw.sanitize(c.a, text);
    if (needle.len == 0) return line.putEllipsis(style, clean);
    var rest = clean;
    while (rest.len > 0 and line.room() > 0) {
        const at = std.ascii.findIgnoreCase(rest, needle) orelse {
            try line.putEllipsis(style, rest);
            return;
        };
        try line.put(style, rest[0..at]);
        const open = try std.mem.concat(c.a, u8, &.{ style, c.pal.mark });
        const close = try std.mem.concat(c.a, u8, &.{ c.pal.mark_close, if (style.len > 0) shared_theme.closingFor(style) else "" });
        try line.putStyled(open, close, rest[at .. at + needle.len]);
        rest = rest[at + needle.len ..];
    }
}

fn renderLog(c: *Ctx, node: Value, key: []const u8, width: usize) Error!Lines {
    var out: Lines = .{};
    try titleRow(c, &out, node, width);
    const entries = try logEntries(c.a, node, c.local, c.opts.filter);
    const total = entriesOf(node, c.local).len;
    const focused = c.focused(key);
    const flags = c.local.flags(key);
    const cursor = if (entries.len > 0) @min(flags.cursor, entries.len - 1) else 0;
    const shown = if (c.opts.compact) @min(entries.len, 4) else entries.len;
    for (entries[0..shown], 0..) |entry, i| {
        const selected = focused and i == cursor;
        const style = if (selected) c.pal.accent else c.pal.secondary;
        var line = c.line(width);
        try line.put(c.pal.accent, if (selected) "› " else "  ");
        try line.put(if (selected) c.pal.accent else c.pal.label, levelBadge(str(entry, "level") orelse ""));
        if (str(entry, "ts")) |ts| {
            try line.pad(2);
            try line.put(c.pal.tertiary, ts);
        }
        if (str(entry, "source")) |src| {
            try line.pad(2);
            try line.put(c.pal.tertiary, src);
        }
        try line.pad(2);
        try putHighlighted(c, &line, style, str(entry, "message") orelse "", c.opts.filter);
        if (selected) out.markFocus();
        try out.pushLine(c.a, &line);
        if (selected and flags.detail and !c.opts.compact) {
            try pushWrapped(c, &out, str(entry, "message") orelse "", width, 4, c.pal.primary);
            if (draw.field(entry, "fields")) |fields| if (fields == .object) {
                var it = fields.object.iterator();
                while (it.next()) |kv| {
                    var row = c.line(width);
                    try row.pad(4);
                    try row.put(c.pal.tertiary, kv.key_ptr.*);
                    try row.put(c.pal.tertiary, ": ");
                    try row.putEllipsis(c.pal.secondary, try draw.valueText(c.a, kv.value_ptr.*));
                    try out.pushLine(c.a, &row);
                }
            };
        }
    }
    if (entries.len == 0) {
        if (total == 0 and str(node, "source") != null) {
            if (!c.opts.compact) try note(c, &out, width, "  press / to search");
        } else try note(c, &out, width, if (c.opts.filter.len > 0) "  no entries match the search" else "  no entries");
    }
    if (shown < entries.len) try note(c, &out, width, try std.fmt.allocPrint(c.a, "  +{d} more entries", .{entries.len - shown}));
    if (entries.len != total and entries.len > 0) try note(c, &out, width, try std.fmt.allocPrint(c.a, "  {d} of {d} entries shown", .{ entries.len, total }));
    return out;
}

fn renderTree(c: *Ctx, node: Value, key: []const u8, width: usize) Error!Lines {
    var out: Lines = .{};
    try titleRow(c, &out, node, width);
    const rows = try treeRows(c.a, node, key, c.local);
    const focused = c.focused(key);
    const cursor = if (rows.len > 0) @min(c.local.flags(key).cursor, rows.len - 1) else 0;
    const shown = if (c.opts.compact) @min(rows.len, 5) else rows.len;
    for (rows[0..shown], 0..) |row, i| {
        const selected = focused and i == cursor;
        var line = c.line(width);
        try line.put(c.pal.accent, if (selected) "› " else "  ");
        var prefix: std.ArrayList(u8) = .empty;
        if (row.depth > 0) {
            for (1..row.depth) |d| try prefix.appendSlice(c.a, if (d < 64 and row.last_mask & (@as(u64, 1) << @intCast(d)) != 0) "   " else "│  ");
            try prefix.appendSlice(c.a, if (row.is_last) "└─ " else "├─ ");
        }
        try line.put(c.pal.border, prefix.items);
        try line.put(c.pal.secondary, if (!row.has_children) "  " else if (row.expanded) "▾ " else "▸ ");
        const tone = str(row.node, "tone");
        if (tone != null and !std.mem.eql(u8, draw.toneGlyph(tone), "•")) {
            try line.put(c.pal.tone(tone), draw.toneGlyph(tone));
            try line.pad(1);
        }
        const label_style = if (selected) c.pal.accent else c.pal.tone(tone);
        try line.putEllipsis(label_style, str(row.node, "label") orelse str(row.node, "id") orelse "");
        if (str(row.node, "badge")) |badge| {
            try line.pad(2);
            try line.put(c.pal.tertiary, try std.fmt.allocPrint(c.a, "[{s}]", .{badge}));
        }
        if (selected) out.markFocus();
        try out.pushLine(c.a, &line);
    }
    if (shown < rows.len) try note(c, &out, width, try std.fmt.allocPrint(c.a, "  +{d} more", .{rows.len - shown}));
    return out;
}

fn expandTabs(a: Allocator, text: []const u8) Error![]const u8 {
    if (std.mem.findScalar(u8, text, '\t') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var col: usize = 0;
    for (text) |byte| {
        if (byte == '\t') {
            const n = 4 - col % 4;
            try out.appendNTimes(a, ' ', n);
            col += n;
        } else {
            try out.append(a, byte);
            if (byte & 0xc0 != 0x80) col += 1;
        }
    }
    return out.items;
}

fn trimCr(row: []const u8) []const u8 {
    return if (row.len > 0 and row[row.len - 1] == '\r') row[0 .. row.len - 1] else row;
}

fn renderCode(c: *Ctx, node: Value, width: usize) Error!Lines {
    var out: Lines = .{};
    const content = str(node, "content") orelse "";
    const start: i64 = @intFromFloat(num(node, "start_line") orelse 1);
    if (str(node, "path") != null or str(node, "language") != null) {
        var head = c.line(width);
        if (str(node, "path")) |p| try head.put(c.pal.secondary, p);
        if (str(node, "language")) |lang| {
            if (head.cells > 0) try head.pad(2);
            try head.put(c.pal.tertiary, lang);
        }
        try out.pushLine(c.a, &head);
    }
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |_| count += 1;
    if (content.len > 0 and content[content.len - 1] == '\n') count -= 1;
    const last = start + @as(i64, @intCast(count));
    const num_w = std.fmt.count("{d}", .{last});
    const annotations = items(node, "annotations");
    const limit: usize = if (c.opts.compact) 4 else count;
    it = std.mem.splitScalar(u8, content, '\n');
    var i: usize = 0;
    while (it.next()) |raw| : (i += 1) {
        if (i >= @min(count, limit)) break;
        const n = start + @as(i64, @intCast(i));
        var line = c.line(width);
        try line.put(c.pal.tertiary, try draw.aligned(c.a, try std.fmt.allocPrint(c.a, "{d}", .{n}), num_w, .right));
        try line.put(c.pal.border, " │ ");
        try line.put(c.pal.primary, try expandTabs(c.a, trimCr(raw)));
        try out.pushLine(c.a, &line);
        for (annotations) |ann| {
            const at: i64 = @intFromFloat(num(ann, "line") orelse continue);
            if (at != n) continue;
            const tone = str(ann, "tone");
            var row = c.line(width);
            try row.pad(num_w);
            try row.put(c.pal.border, " │ ");
            try row.put(c.pal.tone(tone), draw.toneGlyph(tone));
            try row.pad(1);
            try row.putEllipsis(c.pal.tone(tone), str(ann, "text") orelse "");
            try out.pushLine(c.a, &row);
        }
    }
    if (limit < count) try note(c, &out, width, try std.fmt.allocPrint(c.a, "+{d} more lines", .{count - limit}));
    return out;
}

pub const DiffStats = struct { added: usize = 0, removed: usize = 0 };

pub fn diffStats(patch: []const u8) DiffStats {
    var stats: DiffStats = .{};
    var it = std.mem.splitScalar(u8, patch, '\n');
    while (it.next()) |row| {
        if (std.mem.startsWith(u8, row, "+++") or std.mem.startsWith(u8, row, "---")) continue;
        if (std.mem.startsWith(u8, row, "+")) stats.added += 1;
        if (std.mem.startsWith(u8, row, "-")) stats.removed += 1;
    }
    return stats;
}

fn parseHunkStart(row: []const u8, marker: u8) ?i64 {
    const at = std.mem.findScalar(u8, row, marker) orelse return null;
    var end = at + 1;
    while (end < row.len and std.ascii.isDigit(row[end])) end += 1;
    return std.fmt.parseInt(i64, row[at + 1 .. end], 10) catch null;
}

fn renderDiff(c: *Ctx, node: Value, width: usize) Error!Lines {
    var out: Lines = .{};
    const patch = str(node, "patch") orelse "";
    const stats = diffStats(patch);
    var head = c.line(width);
    try head.put(c.pal.secondary, str(node, "path") orelse "");
    try head.pad(2);
    try head.put(c.pal.tertiary, try std.fmt.allocPrint(c.a, "+{d} -{d}", .{ stats.added, stats.removed }));
    try out.pushLine(c.a, &head);
    var old_n: i64 = 0;
    var new_n: i64 = 0;
    const num_w: usize = 4;
    var shown: usize = 0;
    var total: usize = 0;
    var it = std.mem.splitScalar(u8, patch, '\n');
    while (it.next()) |raw| {
        const row = trimCr(raw);
        if (std.mem.startsWith(u8, row, "+++") or std.mem.startsWith(u8, row, "---") or std.mem.startsWith(u8, row, "diff ") or std.mem.startsWith(u8, row, "index ")) continue;
        if (row.len == 0 and it.peek() == null) break;
        total += 1;
        if (c.opts.compact and shown >= 4) continue;
        shown += 1;
        var line = c.line(width);
        if (std.mem.startsWith(u8, row, "@@")) {
            old_n = parseHunkStart(row, '-') orelse old_n;
            new_n = parseHunkStart(row, '+') orelse new_n;
            try line.put(c.pal.tertiary, row);
            try out.pushLine(c.a, &line);
            continue;
        }
        const sign: u8 = if (row.len > 0) row[0] else ' ';
        const body = try expandTabs(c.a, if (row.len > 0) row[1..] else row);
        const old_text = if (sign != '+') try std.fmt.allocPrint(c.a, "{d}", .{old_n}) else "";
        const new_text = if (sign != '-') try std.fmt.allocPrint(c.a, "{d}", .{new_n}) else "";
        const marker_style = switch (sign) {
            '+' => c.pal.added,
            '-' => c.pal.removed,
            else => c.pal.tertiary,
        };
        try line.put(marker_style, try draw.aligned(c.a, old_text, num_w, .right));
        try line.pad(1);
        try line.put(marker_style, try draw.aligned(c.a, new_text, num_w, .right));
        try line.put(c.pal.border, " │ ");
        try line.put(marker_style, switch (sign) {
            '+' => "+",
            '-' => "-",
            else => " ",
        });
        try line.put(if (sign == ' ') c.pal.tertiary else c.pal.secondary, body);
        try out.pushLine(c.a, &line);
        if (sign != '+') old_n += 1;
        if (sign != '-') new_n += 1;
    }
    if (shown < total) try note(c, &out, width, try std.fmt.allocPrint(c.a, "+{d} more lines", .{total - shown}));
    return out;
}

// --- graph ---

const g_plain: u8 = 0;
const g_border: u8 = 1;
const g_label: u8 = 2;
const g_focus: u8 = 3;
const g_near: u8 = 4;
const g_muted: u8 = 5;

fn graphStyles(pal: Palette) [6][]const u8 {
    return .{ "", pal.border, pal.secondary, pal.accent, pal.title, pal.tertiary };
}

fn graphNodeIndex(nodes: []const Value, id: []const u8) ?usize {
    for (nodes, 0..) |n, i| if (std.mem.eql(u8, str(n, "id") orelse "", id)) return i;
    return null;
}

/// The id of the focused graph node when focus sits inside graph `key`.
fn focusedItem(c: *const Ctx, key: []const u8) ?[]const u8 {
    const f = c.opts.focus orelse return null;
    if (!c.focusWithin(key) or f.len == key.len) return null;
    return f[key.len + 1 ..];
}

fn renderGraph(c: *Ctx, node: Value, key: []const u8, width: usize) Error!Lines {
    var out: Lines = .{};
    try titleRow(c, &out, node, width);
    const nodes = items(node, "nodes");
    const edges = items(node, "edges");
    const focus_id = focusedItem(c, key);
    const focus_index = if (focus_id) |id| graphNodeIndex(nodes, id) else null;

    if (c.opts.compact) {
        try note(c, &out, width, try std.fmt.allocPrint(c.a, "{d} nodes  {d} edges", .{ nodes.len, edges.len }));
        try graphEdgeList(c, &out, nodes, edges, width, 4);
        return out;
    }
    if (try graphBoxes(c, nodes, edges, width, focus_index)) |boxes| {
        try out.append(c.a, boxes);
    } else {
        try graphNodeList(c, &out, nodes, width, focus_index);
        try graphEdgeList(c, &out, nodes, edges, width, edges.len);
    }
    if (focus_index) |fi| {
        // Following focus to the summary row keeps it in view under the boxes.
        out.focus = out.len() + 1;
        try graphNeighbors(c, &out, nodes, edges, fi, width);
    }
    return out;
}

fn graphNodeLabel(c: *const Ctx, n: Value, focused: bool) Error![]const u8 {
    const marker: []const u8 = if (focused) "› " else if (boolean(n, "active") orelse false) "● " else "  ";
    return std.mem.concat(c.a, u8, &.{ marker, try draw.sanitize(c.a, str(n, "label") orelse str(n, "id") orelse "") });
}

fn graphNodeList(c: *const Ctx, out: *Lines, nodes: []const Value, width: usize, focus_index: ?usize) Error!void {
    for (nodes, 0..) |n, i| {
        const focused = focus_index == i;
        var line = c.line(width);
        try line.put(if (focused) c.pal.accent else c.pal.primary, try graphNodeLabel(c, n, focused));
        if (str(n, "sublabel")) |sub| {
            try line.pad(2);
            try line.putEllipsis(c.pal.tertiary, sub);
        }
        if (focused) out.markFocus();
        try out.pushLine(c.a, &line);
    }
}

fn graphEdgeList(c: *const Ctx, out: *Lines, nodes: []const Value, edges: []const Value, width: usize, limit: usize) Error!void {
    const shown = @min(edges.len, limit);
    for (edges[0..shown]) |e| {
        const from = str(e, "from") orelse "";
        const to = str(e, "to") orelse "";
        const from_label = if (graphNodeIndex(nodes, from)) |i| str(nodes[i], "label") orelse from else from;
        const to_label = if (graphNodeIndex(nodes, to)) |i| str(nodes[i], "label") orelse to else to;
        var line = c.line(width);
        try line.pad(2);
        try line.put(c.pal.secondary, from_label);
        try line.put(c.pal.border, if (boolean(e, "dashed") orelse false) " ┄▶ " else " ──▶ ");
        try line.put(c.pal.secondary, to_label);
        if (str(e, "label")) |l| {
            try line.pad(2);
            try line.putEllipsis(c.pal.tertiary, l);
        }
        try out.pushLine(c.a, &line);
    }
    if (shown < edges.len) try note(c, out, width, try std.fmt.allocPrint(c.a, "  +{d} more edges", .{edges.len - shown}));
}

fn graphNeighbors(c: *const Ctx, out: *Lines, nodes: []const Value, edges: []const Value, fi: usize, width: usize) Error!void {
    const id = str(nodes[fi], "id") orelse "";
    var up: std.ArrayList(u8) = .empty;
    var down: std.ArrayList(u8) = .empty;
    for (edges) |e| {
        const from = str(e, "from") orelse "";
        const to = str(e, "to") orelse "";
        if (std.mem.eql(u8, to, id)) {
            if (up.items.len > 0) try up.appendSlice(c.a, ", ");
            try up.appendSlice(c.a, if (graphNodeIndex(nodes, from)) |i| str(nodes[i], "label") orelse from else from);
        }
        if (std.mem.eql(u8, from, id)) {
            if (down.items.len > 0) try down.appendSlice(c.a, ", ");
            try down.appendSlice(c.a, if (graphNodeIndex(nodes, to)) |i| str(nodes[i], "label") orelse to else to);
        }
    }
    // One quiet row under the boxes; the focused box already carries the
    // caret and accent, so the row only names its neighbors.
    try out.blank(c.a);
    var line = c.line(width);
    try line.pad(2);
    try line.put(c.pal.tertiary, "upstream  ");
    try line.put(c.pal.secondary, if (up.items.len > 0) up.items else "none");
    try line.pad(4);
    try line.put(c.pal.tertiary, "downstream  ");
    try line.putEllipsis(c.pal.secondary, if (down.items.len > 0) down.items else "none");
    try out.pushLine(c.a, &line);
    if (draw.field(nodes[fi], "meta")) |meta| if (meta == .object) {
        var it = meta.object.iterator();
        while (it.next()) |kv| {
            var row = c.line(width);
            try row.pad(4);
            try row.put(c.pal.tertiary, try draw.aligned(c.a, try draw.sanitize(c.a, kv.key_ptr.*), 12, .left));
            try row.putEllipsis(c.pal.secondary, try draw.valueText(c.a, kv.value_ptr.*));
            try out.pushLine(c.a, &row);
        }
    };
}

/// Draws boxes and routes with the shared graph layout, left to right
/// first, then top to bottom. Returns null when neither fits `width`.
fn graphBoxes(c: *const Ctx, nodes: []const Value, edges: []const Value, width: usize, focus_index: ?usize) Error!?Lines {
    if (nodes.len == 0) return null;
    const labels = try c.a.alloc([]const u8, nodes.len);
    const gnodes = try c.a.alloc(graph.Node, nodes.len);
    for (nodes, labels, gnodes, 0..) |n, *label, *g, i| {
        label.* = try graphNodeLabel(c, n, focus_index == i);
        const sub_w = display_width.visibleWidth(try draw.sanitize(c.a, str(n, "sublabel") orelse "")) + 2;
        const w = @max(display_width.visibleWidth(label.*), sub_w) + 4;
        if (w > width or w > std.math.maxInt(u16)) return null;
        g.* = .{ .id = @intCast(i), .width = @intCast(w), .height = if (str(n, "sublabel") != null) 4 else 3 };
    }
    var gedges: std.ArrayList(graph.Edge) = .empty;
    var edge_src: std.ArrayList(Value) = .empty;
    var max_label: usize = 0;
    for (edges) |e| {
        const from = graphNodeIndex(nodes, str(e, "from") orelse "") orelse continue;
        const to = graphNodeIndex(nodes, str(e, "to") orelse "") orelse continue;
        const label = try draw.sanitize(c.a, str(e, "label") orelse "");
        max_label = @max(max_label, display_width.visibleWidth(label));
        try gedges.append(c.a, .{ .from = @intCast(from), .to = @intCast(to), .label = label });
        try edge_src.append(c.a, e);
    }
    for ([_]graph.Direction{ .left_to_right, .top_to_bottom }) |dir| {
        for ([_]bool{ true, false }) |compact| {
            const result = graph.layout(c.a, .{ .nodes = gnodes, .edges = gedges.items, .direction = dir, .compact = compact }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const spare: usize = if (max_label > 0) max_label + 3 else 0;
            const cw = @as(usize, result.width) + spare;
            if (cw > std.math.maxInt(u16) or cw * result.height > max_graph_cells) continue;
            var canvas = try graph.Canvas.initRoutes(c.a, @intCast(cw), result.height, result.routes);
            for (result.nodes, 0..) |box, i| {
                const style: u8 = if (focus_index == i) g_focus else if (focus_index != null and adjacent(edge_src.items, nodes, focus_index.?, i)) g_near else g_border;
                canvas.drawBox(box, style, false);
            }
            for (result.routes) |route| {
                const e = edge_src.items[route.edge_index];
                const ge = gedges.items[route.edge_index];
                const touches = focus_index != null and (ge.from == focus_index.? or ge.to == focus_index.?);
                if (route.points.len == 0) continue;
                canvas.drawRoute(route, if (touches) g_near else g_border, boolean(e, "dashed") orelse false, true);
            }
            for (result.nodes, 0..) |box, i| {
                const style: u8 = if (focus_index == i) g_focus else g_plain;
                canvas.text(box.x + 2, box.y + 1, labels[i], style);
                if (str(nodes[i], "sublabel")) |sub| canvas.text(box.x + 4, box.y + 2, try draw.sanitize(c.a, sub), g_muted);
            }
            for (result.routes) |route| {
                const label = gedges.items[route.edge_index].label;
                if (label.len > 0) canvas.label(route, label, g_label);
            }
            const bounds = cropCanvas(&canvas) orelse continue;
            if (bounds.right - bounds.left + 1 > width) continue;
            return try canvasLines(c, &canvas, bounds, graphStyles(c.pal), focus_index, result.nodes);
        }
    }
    return null;
}

fn adjacent(edges: []const Value, nodes: []const Value, a_i: usize, b_i: usize) bool {
    const a_id = str(nodes[a_i], "id") orelse return false;
    const b_id = str(nodes[b_i], "id") orelse return false;
    for (edges) |e| {
        const from = str(e, "from") orelse "";
        const to = str(e, "to") orelse "";
        if ((std.mem.eql(u8, from, a_id) and std.mem.eql(u8, to, b_id)) or (std.mem.eql(u8, from, b_id) and std.mem.eql(u8, to, a_id))) return true;
    }
    return false;
}

const Bounds = struct { left: u16, top: u16, right: u16, bottom: u16 };

fn cropCanvas(canvas: *const graph.Canvas) ?Bounds {
    var bounds: ?Bounds = null;
    var y: u16 = 0;
    while (y < canvas.height) : (y += 1) {
        var x: u16 = 0;
        while (x < canvas.width) : (x += 1) {
            const cell = canvas.cell(x, y);
            if (cell.codepoint == ' ' and !cell.continuation and cell.cluster == null) continue;
            if (bounds) |*b| {
                b.left = @min(b.left, x);
                b.right = @max(b.right, x);
                b.bottom = y;
            } else bounds = .{ .left = x, .top = y, .right = x, .bottom = y };
        }
    }
    return bounds;
}

fn canvasLines(c: *const Ctx, canvas: *const graph.Canvas, bounds: Bounds, styles: [6][]const u8, focus_index: ?usize, placed: []const graph.Placed) Error!Lines {
    var out: Lines = .{};
    if (focus_index) |fi| {
        for (placed) |box| if (box.id == fi) {
            out.focus = box.y -| bounds.top;
        };
    }
    var y = bounds.top;
    while (y <= bounds.bottom) : (y += 1) {
        var row: std.ArrayList(u8) = .empty;
        var run_style: u8 = 0;
        var x = bounds.left;
        while (x <= bounds.right) : (x += 1) {
            const cell = canvas.cell(x, y);
            var buf: [4]u8 = undefined;
            const bytes = canvas.cellText(cell, &buf);
            if (bytes.len == 0) continue;
            const style: u8 = if (cell.codepoint == ' ') 0 else cell.style;
            if (style != run_style) {
                if (styles[run_style].len > 0) try row.appendSlice(c.a, shared_theme.closingFor(styles[run_style]));
                try row.appendSlice(c.a, styles[style]);
                run_style = style;
            }
            try row.appendSlice(c.a, bytes);
        }
        if (styles[run_style].len > 0) try row.appendSlice(c.a, shared_theme.closingFor(styles[run_style]));
        try out.push(c.a, row.items);
    }
    return out;
}

// --- chart ---

const Series = struct { name: []const u8, tone: ?[]const u8, points: []const Value };

fn seriesOf(a: Allocator, node: Value) Error![]Series {
    const raw = items(node, "series");
    const out = try a.alloc(Series, raw.len);
    for (out, raw) |*s, r| s.* = .{ .name = str(r, "name") orelse "", .tone = str(r, "tone"), .points = items(r, "points") };
    return out;
}

fn pointCount(series: []const Series) usize {
    var n: usize = 0;
    for (series) |s| n += s.points.len;
    return n;
}

fn xText(a: Allocator, p: Value) Error![]const u8 {
    if (str(p, "label")) |l| return l;
    return draw.valueText(a, draw.field(p, "x") orelse .null);
}

pub const ChartKind = enum { bar, line, area, scatter, heatmap, timeline };

pub fn chartKind(node: Value) ChartKind {
    return std.meta.stringToEnum(ChartKind, str(node, "kind") orelse "bar") orelse .bar;
}

/// Heatmaps and charts with more points than a character plot can resolve.
pub fn chartWantsRaster(node: Value, width: usize) bool {
    return switch (chartKind(node)) {
        .heatmap => true,
        .line, .area, .scatter => blk: {
            var n: usize = 0;
            for (items(node, "series")) |s| n += items(s, "points").len;
            break :blk n > width * 2;
        },
        else => false,
    };
}

fn renderChart(c: *Ctx, node: Value, width: usize) Error!Lines {
    var out: Lines = .{};
    try titleRow(c, &out, node, width);
    if (!c.opts.compact and chartWantsRaster(node, width)) {
        if (try reserveRaster(c, &out, node, width, 12)) return out;
    }
    const series = try seriesOf(c.a, node);
    if (pointCount(series) == 0) {
        try note(c, &out, width, "no data");
        return out;
    }
    switch (chartKind(node)) {
        .bar => try chartBars(c, &out, node, series, width),
        .line, .area, .scatter => try chartPlot(c, &out, node, series, width),
        .heatmap => try chartHeatmap(c, &out, series, width),
        .timeline => try chartTimeline(c, &out, series, width),
    }
    return out;
}

fn chartBars(c: *const Ctx, out: *Lines, node: Value, series: []const Series, width: usize) Error!void {
    var max: f64 = 0;
    for (series) |s| for (s.points) |p| {
        max = @max(max, @abs(num(p, "y") orelse 0));
    };
    if (max == 0) max = 1;
    const multi = series.len > 1;
    const single = series[0].points;
    // Few points of one series: eighth-block columns on an open baseline,
    // a right-aligned Y axis, and each value sitting just above its bar.
    const max_text = try draw.fmtNum(c.a, max);
    const axis_w = @max(display_width.visibleWidth(max_text), 1);
    const plot_left = axis_w + 2;
    if (!multi and !c.opts.compact and single.len <= 24 and plot_left + single.len * 4 <= width) {
        const h: usize = 8;
        const col_w: usize = std.math.clamp((width - plot_left) / single.len, 4, 8);
        const eighths = try c.a.alloc(usize, single.len);
        for (eighths, single) |*e, p| {
            const v = @max(num(p, "y") orelse 0, 0) / max * @as(f64, @floatFromInt(h * 8));
            e.* = @intFromFloat(@min(@round(v), @as(f64, @floatFromInt(h * 8))));
        }
        // Row 0 holds only the values of full-height bars.
        for (0..h + 1) |r| {
            var line = c.line(width);
            const axis_text: []const u8 = if (r == 1) max_text else if (r == h) "0" else "";
            try line.put(c.pal.tertiary, try draw.aligned(c.a, axis_text, axis_w, .right));
            try line.pad(2);
            for (single, eighths) |p, e| {
                const top_cells = (e + 7) / 8;
                if (r == h - top_cells) {
                    try line.put(c.pal.secondary, try draw.aligned(c.a, try draw.fmtNum(c.a, num(p, "y") orelse 0), col_w, .center));
                    continue;
                }
                const level = h + 1 - @max(r, 1);
                const in_cell = std.math.clamp(@as(isize, @intCast(e)) - @as(isize, @intCast((level - 1) * 8)), 0, 8);
                if (r == 0 or in_cell == 0) {
                    try line.pad(col_w);
                    continue;
                }
                try line.pad(1);
                try line.put(c.pal.tone(series[0].tone), try draw.repeat(c.a, draw.vertical_levels[@intCast(in_cell)], col_w - 2));
                try line.pad(1);
            }
            try out.pushLine(c.a, &line);
        }
        var labels = c.line(width);
        try labels.pad(plot_left);
        for (single) |p| {
            try labels.put(c.pal.tertiary, try draw.aligned(c.a, try draw.sanitize(c.a, try xText(c.a, p)), col_w, .center));
        }
        try out.pushLine(c.a, &labels);
        if (str(node, "x_label")) |xl| {
            var line = c.line(width);
            try line.pad(plot_left);
            try line.putEllipsis(c.pal.tertiary, xl);
            try out.pushLine(c.a, &line);
        }
        return;
    }
    var label_w: usize = 0;
    for (series) |s| for (s.points) |p| {
        label_w = @max(label_w, display_width.visibleWidth(try xText(c.a, p)));
    };
    label_w = @min(label_w, width / 3);
    const name_w: usize = if (multi) blk: {
        var w: usize = 0;
        for (series) |s| w = @max(w, display_width.visibleWidth(s.name));
        break :blk @min(w, 12) + 2;
    } else 0;
    const bar_w = width -| (label_w + 2 + name_w + 10);
    var rows: usize = 0;
    const limit: usize = if (c.opts.compact) 4 else std.math.maxInt(usize);
    const point_count = series[0].points.len;
    var total: usize = 0;
    for (series) |s| total += s.points.len;
    for (0..point_count) |pi| {
        for (series) |s| {
            if (pi >= s.points.len) continue;
            if (rows >= limit) break;
            rows += 1;
            const p = s.points[pi];
            const y = num(p, "y") orelse 0;
            var line = c.line(width);
            try line.put(c.pal.tertiary, try draw.aligned(c.a, try draw.sanitize(c.a, try xText(c.a, p)), label_w, .right));
            try line.pad(2);
            if (multi) try line.put(c.pal.tertiary, try draw.aligned(c.a, try draw.sanitize(c.a, s.name), name_w - 2, .left));
            if (multi) try line.pad(2);
            try line.put(c.pal.tone(s.tone), try draw.hbar(c.a, @abs(y) / max * @as(f64, @floatFromInt(bar_w))));
            try line.pad(1);
            try line.put(c.pal.secondary, try draw.fmtNum(c.a, y));
            try out.pushLine(c.a, &line);
        }
    }
    if (rows < total) try note(c, out, width, try std.fmt.allocPrint(c.a, "+{d} more bars", .{total - rows}));
}

fn chartPlot(c: *const Ctx, out: *Lines, node: Value, series: []const Series, width: usize) Error!void {
    const kind = chartKind(node);
    var numeric_x = true;
    for (series) |s| for (s.points) |p| {
        if (draw.num(p, "x") == null) numeric_x = false;
    };
    var x_lo = std.math.inf(f64);
    var x_hi = -std.math.inf(f64);
    var y_lo = std.math.inf(f64);
    var y_hi = -std.math.inf(f64);
    for (series) |s| for (s.points, 0..) |p, i| {
        const x = if (numeric_x) num(p, "x").? else @as(f64, @floatFromInt(i));
        const y = num(p, "y") orelse 0;
        x_lo = @min(x_lo, x);
        x_hi = @max(x_hi, x);
        y_lo = @min(y_lo, y);
        y_hi = @max(y_hi, y);
    };
    if (kind == .area) y_lo = @min(y_lo, 0);
    const y_hi_text = try draw.fmtNum(c.a, y_hi);
    const y_lo_text = try draw.fmtNum(c.a, y_lo);
    const axis_w = @max(display_width.visibleWidth(y_hi_text), display_width.visibleWidth(y_lo_text)) + 1;
    const plot_w = width -| (axis_w + 2);
    if (plot_w < 4) return note(c, out, width, "too narrow to plot");
    const rows: usize = if (c.opts.compact) 3 else 10;
    // One grid per series keeps each series in its own tone; cells where
    // several series meet take the later series.
    const grids = try c.a.alloc(draw.DotGrid, series.len);
    for (grids, series) |*grid, s| {
        grid.* = try draw.DotGrid.init(c.a, .braille, plot_w, rows);
        const xs = try c.a.alloc(f64, s.points.len);
        const ys = try c.a.alloc(f64, s.points.len);
        for (s.points, xs, ys, 0..) |p, *x, *y, i| {
            x.* = if (numeric_x) num(p, "x").? else @floatFromInt(i);
            y.* = num(p, "y") orelse 0;
        }
        draw.plot(grid, xs, ys, x_lo, x_hi, y_lo, y_hi, switch (kind) {
            .area => .area,
            .scatter => .scatter,
            else => .line,
        });
    }
    for (0..rows) |r| {
        var line = c.line(width);
        const axis_text: []const u8 = if (r == 0) y_hi_text else if (r == rows - 1) y_lo_text else "";
        try line.put(c.pal.tertiary, try draw.aligned(c.a, axis_text, axis_w - 1, .right));
        try line.put(c.pal.border, " ┤ ");
        for (0..plot_w) |col| {
            var glyph: u21 = ' ';
            var owner: usize = 0;
            for (grids, 0..) |*grid, gi| {
                const g = grid.glyph(col, r);
                if (g != ' ') {
                    glyph = if (glyph == ' ') g else (glyph | g);
                    owner = gi;
                }
            }
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(glyph, &buf) catch unreachable;
            try line.put(if (glyph == ' ') "" else c.pal.tone(series[owner].tone), buf[0..n]);
        }
        try out.pushLine(c.a, &line);
    }
    var axis = c.line(width);
    try axis.pad(axis_w);
    try axis.put(c.pal.border, " └");
    const rule = try c.a.alloc([]const u8, plot_w);
    @memset(rule, "─");
    try axis.put(c.pal.border, try std.mem.concat(c.a, u8, rule));
    try out.pushLine(c.a, &axis);
    var xl = c.line(width);
    try xl.pad(axis_w + 2);
    const first_x = if (numeric_x) try draw.fmtNum(c.a, x_lo) else try xText(c.a, series[0].points[0]);
    const last_points = series[0].points;
    const last_x = if (numeric_x) try draw.fmtNum(c.a, x_hi) else try xText(c.a, last_points[last_points.len - 1]);
    try xl.put(c.pal.tertiary, first_x);
    const right_w = display_width.visibleWidth(last_x);
    if (xl.cells + 2 + right_w <= width) {
        try xl.padTo(width - right_w);
        try xl.put(c.pal.tertiary, last_x);
    }
    try out.pushLine(c.a, &xl);
    if (!c.opts.compact) {
        const x_label = str(node, "x_label") orelse "";
        const y_label = str(node, "y_label") orelse "";
        if (x_label.len > 0 or y_label.len > 0) {
            var axes: std.ArrayList(u8) = .empty;
            if (x_label.len > 0) try axes.print(c.a, "x {s}", .{x_label});
            if (y_label.len > 0) try axes.print(c.a, "{s}y {s}", .{ if (axes.items.len > 0) "  " else "", y_label });
            try note(c, out, width, axes.items);
        }
        try chartLegend(c, out, series, width);
    }
}

fn chartLegend(c: *const Ctx, out: *Lines, series: []const Series, width: usize) Error!void {
    if (series.len < 2) return;
    var line = c.line(width);
    for (series, 0..) |s, i| {
        if (i > 0) try line.pad(4);
        const last = if (s.points.len > 0) try draw.fmtNum(c.a, num(s.points[s.points.len - 1], "y") orelse 0) else "";
        try line.put(c.pal.tone(s.tone), try std.fmt.allocPrint(c.a, "{d} {s}", .{ i + 1, s.name }));
        try line.put(c.pal.tertiary, try std.fmt.allocPrint(c.a, " last {s}", .{last}));
    }
    try out.pushLine(c.a, &line);
}

fn chartHeatmap(c: *const Ctx, out: *Lines, series: []const Series, width: usize) Error!void {
    // Columns are distinct x labels; rows are series (or distinct y values
    // for a single series).
    var cols: std.ArrayList([]const u8) = .empty;
    for (series) |s| for (s.points) |p| {
        const x = try draw.sanitize(c.a, try draw.valueText(c.a, draw.field(p, "x") orelse .null));
        for (cols.items) |seen| {
            if (std.mem.eql(u8, seen, x)) break;
        } else try cols.append(c.a, x);
    };
    var lo = std.math.inf(f64);
    var hi = -std.math.inf(f64);
    for (series) |s| for (s.points) |p| {
        const v = num(p, "value") orelse num(p, "y") orelse 0;
        lo = @min(lo, v);
        hi = @max(hi, v);
    };
    const RowKey = struct { label: []const u8, s: usize, y: ?f64 };
    var rows: std.ArrayList(RowKey) = .empty;
    if (series.len == 1) {
        for (series[0].points) |p| {
            const y = num(p, "y") orelse 0;
            for (rows.items) |r| {
                if (r.y.? == y) break;
            } else try rows.append(c.a, .{ .label = try draw.fmtNum(c.a, y), .s = 0, .y = y });
        }
    } else for (series, 0..) |s, i| try rows.append(c.a, .{ .label = try draw.sanitize(c.a, s.name), .s = i, .y = null });
    var label_w: usize = 0;
    for (rows.items) |r| label_w = @max(label_w, display_width.visibleWidth(r.label));
    label_w = @min(label_w, 16);
    const cell_w: usize = 2;
    const max_cols = (width -| (label_w + 2)) / cell_w;
    const shown_cols = @min(cols.items.len, max_cols);
    const shown_rows = if (c.opts.compact) @min(rows.items.len, 4) else rows.items.len;
    for (rows.items[0..shown_rows]) |r| {
        var line = c.line(width);
        try line.put(c.pal.tertiary, try draw.aligned(c.a, r.label, label_w, .right));
        try line.pad(2);
        for (cols.items[0..shown_cols]) |x| {
            var v: ?f64 = null;
            for (series[r.s].points) |p| {
                const px = try draw.sanitize(c.a, try draw.valueText(c.a, draw.field(p, "x") orelse .null));
                if (!std.mem.eql(u8, px, x)) continue;
                if (r.y) |y| if ((num(p, "y") orelse 0) != y) continue;
                v = num(p, "value") orelse num(p, "y");
            }
            // Any present value shows at least the lightest shade.
            const t = if (v) |val| 0.25 + 0.75 * (if (hi > lo) (val - lo) / (hi - lo) else 1) else 0;
            const glyph = draw.shade(t);
            try line.put(c.pal.tone(series[r.s].tone), try std.mem.concat(c.a, u8, &.{ glyph, glyph }));
        }
        try out.pushLine(c.a, &line);
    }
    var legend = c.line(width);
    try legend.pad(label_w + 2);
    try legend.put(c.pal.tertiary, try std.fmt.allocPrint(c.a, "░ {s}  █ {s}", .{ try draw.fmtNum(c.a, lo), try draw.fmtNum(c.a, hi) }));
    try out.pushLine(c.a, &legend);
    var columns = c.line(width);
    try columns.pad(label_w + 2);
    try columns.putEllipsis(c.pal.tertiary, try std.fmt.allocPrint(c.a, "columns {s}", .{try std.mem.join(c.a, ", ", cols.items[0..shown_cols])}));
    try out.pushLine(c.a, &columns);
    if (shown_cols < cols.items.len) try note(c, out, width, try std.fmt.allocPrint(c.a, "+{d} more columns", .{cols.items.len - shown_cols}));
    if (shown_rows < rows.items.len) try note(c, out, width, try std.fmt.allocPrint(c.a, "+{d} more rows", .{rows.items.len - shown_rows}));
}

fn chartTimeline(c: *const Ctx, out: *Lines, series: []const Series, width: usize) Error!void {
    var lo = std.math.inf(f64);
    var hi = -std.math.inf(f64);
    for (series) |s| for (s.points) |p| {
        const start = num(p, "y") orelse 0;
        const end = num(p, "y2") orelse start;
        lo = @min(lo, @min(start, end));
        hi = @max(hi, @max(start, end));
    };
    var label_w: usize = 0;
    for (series) |s| for (s.points) |p| {
        label_w = @max(label_w, display_width.visibleWidth(try xText(c.a, p)));
    };
    label_w = @min(label_w, width / 3);
    const lo_text = try draw.fmtNum(c.a, lo);
    const hi_text = try draw.fmtNum(c.a, hi);
    const track_w = width -| (label_w + 2);
    if (track_w < 4) return note(c, out, width, "too narrow for a timeline");
    var shown: usize = 0;
    var total: usize = 0;
    for (series) |s| for (s.points) |p| {
        total += 1;
        if (c.opts.compact and shown >= 4) continue;
        shown += 1;
        const start = num(p, "y") orelse 0;
        const end = num(p, "y2") orelse start;
        const a_col: usize = @intCast(draw.scale(@min(start, end), lo, hi, track_w - 1));
        const b_col: usize = @intCast(draw.scale(@max(start, end), lo, hi, track_w - 1));
        var line = c.line(width);
        try line.put(c.pal.tertiary, try draw.aligned(c.a, try draw.sanitize(c.a, try xText(c.a, p)), label_w, .right));
        try line.pad(2);
        try line.pad(a_col);
        const span = try c.a.alloc([]const u8, b_col - a_col + 1);
        @memset(span, "█");
        if (span.len == 1 and end == start) span[0] = "◆";
        try line.put(c.pal.tone(s.tone), try std.mem.concat(c.a, u8, span));
        try out.pushLine(c.a, &line);
    };
    var axis = c.line(width);
    try axis.pad(label_w + 2);
    try axis.put(c.pal.tertiary, lo_text);
    if (axis.cells + 2 + display_width.visibleWidth(hi_text) <= width) {
        try axis.padTo(width - display_width.visibleWidth(hi_text));
        try axis.put(c.pal.tertiary, hi_text);
    }
    try out.pushLine(c.a, &axis);
    if (shown < total) try note(c, out, width, try std.fmt.allocPrint(c.a, "+{d} more spans", .{total - shown}));
}

// --- raster viewport, canvas, image ---

/// Claims the frame's single raster viewport for `node` when raster is on
/// and the node has an id. The rows stay blank once the raster is cached,
/// otherwise they show a quiet loading note.
fn reserveRaster(c: *Ctx, out: *Lines, node: Value, width: usize, rows: usize) Error!bool {
    if (!c.opts.raster_enabled or c.opts.compact or c.raster_claimed) return false;
    const id = str(node, "id") orelse return false;
    c.raster_claimed = true;
    const ready = if (c.opts.raster_ready_id) |r| std.mem.eql(u8, r, id) else false;
    out.raster = .{ .line = out.len(), .col = 0, .rows = rows, .cols = width };
    for (0..rows) |r| {
        if (!ready and r == rows / 2) {
            var line = c.line(width);
            try line.put(c.pal.tertiary, try draw.aligned(c.a, "Loading…", width, .center));
            try out.pushLine(c.a, &line);
        } else try out.blank(c.a);
    }
    return true;
}

pub fn canvasRows(node: Value, width: usize, compact: bool) usize {
    const w = @max(num(node, "width") orelse 1, 1);
    const h = @max(num(node, "height") orelse 1, 1);
    const rows: usize = @intFromFloat(@ceil(@as(f64, @floatFromInt(width)) * h / w / 2));
    return std.math.clamp(rows, 2, @as(usize, if (compact) 4 else 24));
}

fn renderCanvas(c: *Ctx, node: Value, key: []const u8, width: usize) Error!Lines {
    var out: Lines = .{};
    try titleRow(c, &out, node, width);
    const cols = @min(width, if (c.opts.compact) @as(usize, 40) else 96);
    const rows = canvasRows(node, cols, c.opts.compact);
    if (!try reserveRaster(c, &out, node, cols, rows)) {
        try canvasCharacters(c, &out, node, cols, rows);
    }
    const hits = try canvasHits(c.a, node);
    if (hits.len == 0) return out;
    if (c.opts.compact) {
        try note(c, &out, width, try std.fmt.allocPrint(c.a, "{d} items", .{hits.len}));
        return out;
    }
    try out.blank(c.a);
    try note(c, &out, width, "Items");
    const focus_id = focusedItem(c, key);
    for (hits) |shape| {
        const id = str(shape, "hit_id").?;
        const focused = if (focus_id) |f| std.mem.eql(u8, f, id) else false;
        var line = c.line(width);
        try line.put(c.pal.accent, if (focused) "› " else "  ");
        const label = str(shape, "label") orelse str(shape, "text");
        try line.putEllipsis(if (focused) c.pal.accent else c.pal.secondary, label orelse id);
        if (focused) out.markFocus();
        try out.pushLine(c.a, &line);
    }
    return out;
}

/// Quadrant-block approximation of the canvas shapes with text overlaid.
fn canvasCharacters(c: *const Ctx, out: *Lines, node: Value, cols: usize, rows: usize) Error!void {
    var grid = try draw.DotGrid.init(c.a, .quadrant, cols, rows);
    const cw = @max(num(node, "width") orelse 1, 1);
    const ch = @max(num(node, "height") orelse 1, 1);
    const sx = @as(f64, @floatFromInt(grid.dotWidth() -| 1)) / cw;
    const sy = @as(f64, @floatFromInt(grid.dotHeight() -| 1)) / ch;
    const Overlay = struct { row: usize, col: usize, text: []const u8 };
    var overlays: std.ArrayList(Overlay) = .empty;
    for (items(node, "shapes")) |shape| {
        const kind = str(shape, "kind") orelse continue;
        const x = num(shape, "x") orelse 0;
        const y = num(shape, "y") orelse 0;
        const px = dot(x * sx);
        const py = dot(y * sy);
        const filled = str(shape, "fill") != null;
        if (std.mem.eql(u8, kind, "rect")) {
            const x2 = dot((x + (num(shape, "w") orelse 0)) * sx);
            const y2 = dot((y + (num(shape, "h") orelse 0)) * sy);
            if (filled) grid.fillRect(px, py, x2, y2) else {
                grid.line(px, py, x2, py);
                grid.line(px, y2, x2, y2);
                grid.line(px, py, px, y2);
                grid.line(x2, py, x2, y2);
            }
        } else if (std.mem.eql(u8, kind, "circle")) {
            const r = num(shape, "r") orelse 1;
            const steps: usize = 72;
            var prev: ?[2]isize = null;
            for (0..steps + 1) |i| {
                const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps)) * std.math.tau;
                const p = [2]isize{ dot((x + r * @cos(t)) * sx), dot((y + r * @sin(t)) * sy) };
                if (prev) |q| grid.line(q[0], q[1], p[0], p[1]);
                prev = p;
            }
            if (filled) {
                const ry = r * sy;
                var dy: isize = -dot(ry);
                while (dy <= dot(ry)) : (dy += 1) {
                    const fy = @as(f64, @floatFromInt(dy)) / @max(sy, 1e-9);
                    const half = @sqrt(@max(r * r - fy * fy, 0)) * sx;
                    grid.line(dot(x * sx - half), py + dy, dot(x * sx + half), py + dy);
                }
            }
        } else if (std.mem.eql(u8, kind, "line") or std.mem.eql(u8, kind, "arrow")) {
            const x2 = dot((num(shape, "x2") orelse x) * sx);
            const y2 = dot((num(shape, "y2") orelse y) * sy);
            grid.line(px, py, x2, y2);
            if (std.mem.eql(u8, kind, "arrow")) {
                const ang = std.math.atan2(@as(f64, @floatFromInt(y2 - py)), @as(f64, @floatFromInt(x2 - px)));
                for ([_]f64{ 2.6, -2.6 }) |off| {
                    grid.line(x2, y2, x2 + dot(3 * @cos(ang + off)), y2 + dot(3 * @sin(ang + off)));
                }
            }
        } else if (std.mem.eql(u8, kind, "polyline") or std.mem.eql(u8, kind, "polygon")) {
            const pts = items(shape, "points");
            var prev: ?[2]isize = null;
            var first: ?[2]isize = null;
            for (pts) |pt| {
                if (pt != .array or pt.array.items.len < 2) continue;
                const p = [2]isize{ dot((draw.toF64(pt.array.items[0]) orelse 0) * sx), dot((draw.toF64(pt.array.items[1]) orelse 0) * sy) };
                if (prev) |q| grid.line(q[0], q[1], p[0], p[1]);
                if (first == null) first = p;
                prev = p;
            }
            if (std.mem.eql(u8, kind, "polygon")) if (prev) |p| if (first) |f| grid.line(p[0], p[1], f[0], f[1]);
        }
        if (str(shape, "text") orelse (if (std.mem.eql(u8, kind, "text")) null else str(shape, "label"))) |t| {
            const row: usize = @intCast(@divFloor(@max(py, 0), 2));
            const col: usize = @intCast(@divFloor(@max(px, 0), 2));
            try overlays.append(c.a, .{ .row = @min(row, rows - 1), .col = @min(col, cols - 1), .text = try draw.sanitize(c.a, t) });
        }
    }
    for (0..rows) |r| {
        var line = c.line(cols);
        var col: usize = 0;
        while (col < cols) {
            var overlay: ?Overlay = null;
            for (overlays.items) |o| if (o.row == r and o.col == col) {
                overlay = o;
            };
            if (overlay) |o| {
                const before = line.cells;
                try line.put(c.pal.primary, o.text);
                col += @max(line.cells - before, 1);
                continue;
            }
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(grid.glyph(col, r), &buf) catch unreachable;
            try line.put(c.pal.secondary, buf[0..n]);
            col += 1;
        }
        try out.pushLine(c.a, &line);
    }
}

fn dot(v: f64) isize {
    if (!std.math.isFinite(v)) return 0;
    return @intFromFloat(std.math.clamp(@round(v), -1e6, 1e6));
}

fn renderImage(c: *Ctx, node: Value, width: usize) Error!Lines {
    var out: Lines = .{};
    const w = num(node, "width");
    const h = num(node, "height");
    const aspect = num(node, "aspect_ratio");
    if (!c.opts.compact) {
        const cols = @min(width, 80);
        const ratio_h_over_w: ?f64 = if (w != null and h != null and w.? > 0)
            h.? / w.?
        else if (aspect != null and aspect.? > 0)
            1.0 / aspect.?
        else
            null;
        const rows: usize = if (ratio_h_over_w) |r|
            std.math.clamp(@as(usize, @intFromFloat(@ceil(@as(f64, @floatFromInt(cols)) * r / 2))), 2, 24)
        else
            12;
        if (try reserveRaster(c, &out, node, cols, rows)) {
            if (str(node, "caption") orelse str(node, "alt")) |cap| try pushWrapped(c, &out, cap, proseWidth(width), 0, c.pal.tertiary);
            return out;
        }
    }
    var line = c.line(width);
    try line.put(c.pal.label, "[image]");
    if (str(node, "alt") orelse str(node, "caption")) |alt| {
        try line.pad(2);
        try line.putEllipsis(c.pal.secondary, alt);
    }
    try out.pushLine(c.a, &line);
    if (w != null and h != null) {
        var meta = c.line(width);
        try meta.pad(2);
        try meta.putEllipsis(c.pal.tertiary, try std.fmt.allocPrint(c.a, "{s}×{s} px", .{ try draw.fmtNum(c.a, w.?), try draw.fmtNum(c.a, h.?) }));
        try out.pushLine(c.a, &meta);
    } else if (aspect) |ar| {
        var meta = c.line(width);
        try meta.pad(2);
        try meta.putEllipsis(c.pal.tertiary, try std.fmt.allocPrint(c.a, "aspect {s}:1", .{try draw.fmtNum(c.a, ar)}));
        try out.pushLine(c.a, &meta);
    }
    return out;
}

fn renderMath(c: *Ctx, node: Value, width: usize) Error!Lines {
    var out: Lines = .{};
    const latex = str(node, "latex") orelse return out;
    const unicode = try visual_math.renderUnicode(c.a, latex);
    const display = boolean(node, "display") orelse true;
    const style = if (str(node, "tone")) |t| c.pal.tone(t) else c.pal.accent;
    if (str(node, "label")) |lbl| {
        if (lbl.len > 0) try pushWrapped(c, &out, lbl, proseWidth(width), 0, c.pal.tertiary);
    }
    const indent: usize = if (display and !c.opts.compact and width >= 12) 2 else 0;
    try pushWrapped(c, &out, unicode, proseWidth(width), indent, style);
    return out;
}

fn renderProgress(c: *Ctx, node: Value, width: usize) Error!Lines {
    var out: Lines = .{};
    const raw_val = num(node, "value") orelse 0;
    const max_val = @max(num(node, "max") orelse 100, 1e-9);
    const frac = std.math.clamp(raw_val / max_val, 0.0, 1.0);
    const pct: usize = @intFromFloat(@round(frac * 100.0));
    const label = str(node, "label") orelse "";
    const detail = str(node, "detail") orelse try std.fmt.allocPrint(c.a, "{d}%", .{pct});
    const style = if (str(node, "tone")) |t| c.pal.tone(t) else c.pal.accent;

    if (label.len > 0) {
        var hdr = c.line(width);
        try hdr.putEllipsis(c.pal.primary, label);
        if (detail.len > 0 and hdr.room() >= display_width.visibleWidth(detail) + 2) {
            try hdr.pad(2);
            try hdr.put(c.pal.tertiary, detail);
        }
        try out.pushLine(c.a, &hdr);
    }

    const bar_width = @min(width -| (if (label.len == 0) display_width.visibleWidth(detail) + 2 else 0), if (c.opts.compact) @as(usize, 24) else 40);
    if (bar_width >= 4) {
        const filled: usize = @intFromFloat(@round(frac * @as(f64, @floatFromInt(bar_width))));
        var bar = c.line(width);
        for (0..filled) |_| try bar.put(style, "█");
        for (filled..bar_width) |_| try bar.put(c.pal.border, "░");
        if (label.len == 0 and detail.len > 0 and bar.room() >= display_width.visibleWidth(detail) + 1) {
            try bar.pad(1);
            try bar.put(c.pal.tertiary, detail);
        }
        try out.pushLine(c.a, &bar);
    }
    return out;
}

/// The first raster-eligible node with an id, in render order over the
/// visible tree. Returns its id.
pub fn rasterCandidate(a: Allocator, root: Value, local: *const Local, width: usize) Error!?[]const u8 {
    return candidateIn(a, root, "$", local, width, 0);
}

fn candidateIn(a: Allocator, node: Value, path: []const u8, local: *const Local, width: usize, depth: usize) Error!?[]const u8 {
    if (depth > max_depth) return null;
    const kind = nodeType(node) orelse return null;
    const key = nodeKey(node, path);
    switch (kind) {
        .canvas, .image => return str(node, "id"),
        .chart => return if (chartWantsRaster(node, width)) str(node, "id") else null,
        .stack, .grid => for (items(node, "children"), 0..) |child, i| {
            if (try candidateIn(a, child, try childPath(a, path, try std.fmt.allocPrint(a, "{d}", .{i})), local, width, depth + 1)) |id| return id;
        },
        .split => {
            if (draw.field(node, "primary")) |p| if (try candidateIn(a, p, try childPath(a, path, "p"), local, width, depth + 1)) |id| return id;
            if (draw.field(node, "secondary")) |s| if (try candidateIn(a, s, try childPath(a, path, "s"), local, width, depth + 1)) |id| return id;
        },
        .tabs => {
            const tabs = items(node, "tabs");
            if (tabs.len == 0) return null;
            const active = activeTab(node, key, local);
            if (draw.field(tabs[active], "content")) |content| return candidateIn(a, content, try childPath(a, path, try std.fmt.allocPrint(a, "t{d}", .{active})), local, width, depth + 1);
        },
        .collapse => if (collapseOpen(node, key, local)) {
            if (draw.field(node, "content")) |content| return candidateIn(a, content, try childPath(a, path, "c"), local, width, depth + 1);
        },
        else => {},
    }
    return null;
}

// --- controls ---

fn renderControls(c: *Ctx, node: Value, key: []const u8, width: usize) Error!Lines {
    var out: Lines = .{};
    try titleRow(c, &out, node, width);
    const focus_id = focusedItem(c, key);
    if (c.opts.compact) {
        // Summaries flow across rows; a summary never splits.
        var line = c.line(width);
        for (items(node, "items")) |item| {
            const summary = try controlSummary(c, item);
            const need = display_width.visibleWidth(summary);
            if (line.cells > 0 and line.cells + 2 + need > width) {
                try out.pushLine(c.a, &line);
                line = c.line(width);
            }
            if (line.cells > 0) try line.pad(2);
            try line.putEllipsis(c.pal.secondary, summary);
        }
        if (line.cells > 0) try out.pushLine(c.a, &line);
        return out;
    }
    // Value controls share one label column; consecutive buttons share a
    // row after a blank row, like a dialog's action bar.
    const all = items(node, "items");
    var label_w: usize = 0;
    for (all) |item| {
        const kind = str(item, "kind") orelse "";
        if (std.mem.eql(u8, kind, "button") or std.mem.eql(u8, kind, "checkbox") or std.mem.eql(u8, kind, "stepper")) continue;
        label_w = @max(label_w, display_width.visibleWidth(try draw.sanitize(c.a, str(item, "label") orelse str(item, "id") orelse "")));
    }
    label_w = @min(label_w, @max(width / 3, 4));
    var i: usize = 0;
    while (i < all.len) {
        if (isButton(all[i])) {
            var end = i;
            while (end < all.len and isButton(all[end])) end += 1;
            if (i > 0) try out.blank(c.a);
            try renderButtons(c, &out, all[i..end], focus_id, width);
            i = end;
            continue;
        }
        const focused = controlFocused(focus_id, all[i]);
        if (focused) out.markFocus();
        try renderControl(c, &out, all[i], focused, label_w, width);
        i += 1;
    }
    return out;
}

fn isButton(item: Value) bool {
    return std.mem.eql(u8, str(item, "kind") orelse "", "button");
}

fn controlFocused(focus_id: ?[]const u8, item: Value) bool {
    const f = focus_id orelse return false;
    return std.mem.eql(u8, f, str(item, "id") orelse "");
}

/// A focused button reads `[ ▸ Label ]` in the accent; a destructive one
/// carries `!` inside its brackets; the rest stay quiet.
fn buttonText(c: *const Ctx, item: Value, focused: bool) Error![]const u8 {
    const label = try draw.sanitize(c.a, str(item, "label") orelse str(item, "id") orelse "");
    const destructive = std.mem.eql(u8, str(item, "variant") orelse "", "destructive");
    return std.fmt.allocPrint(c.a, "[ {s}{s}{s} ]", .{ if (focused) "▸ " else "", if (destructive) "! " else "", label });
}

/// Lays buttons out left to right, 2 cells apart; a button never splits,
/// so one that does not fit starts the next row.
fn renderButtons(c: *const Ctx, out: *Lines, buttons: []const Value, focus_id: ?[]const u8, width: usize) Error!void {
    const caret_w: usize = 2;
    const gap: usize = 2;
    var start: usize = 0;
    while (start < buttons.len) {
        var end = start;
        var used: usize = caret_w;
        var row_focus = false;
        while (end < buttons.len) : (end += 1) {
            const focused = controlFocused(focus_id, buttons[end]);
            const need = display_width.visibleWidth(try buttonText(c, buttons[end], focused)) + (if (end > start) gap else 0);
            if (end > start and used + need > width) break;
            used += need;
            row_focus = row_focus or focused;
        }
        var line = c.line(width);
        try line.put(c.pal.accent, if (row_focus) "› " else "  ");
        for (buttons[start..end], 0..) |item, k| {
            if (k > 0) try line.pad(gap);
            const focused = controlFocused(focus_id, item);
            const primary = std.mem.eql(u8, str(item, "variant") orelse "", "primary");
            const disabled = boolean(item, "disabled") orelse false;
            const style = if (focused) c.pal.accent else if (disabled) c.pal.tertiary else if (primary) c.pal.title else c.pal.secondary;
            try line.putEllipsis(style, try buttonText(c, item, focused));
        }
        if (row_focus) out.markFocus();
        try out.pushLine(c.a, &line);
        start = end;
    }
}

/// The one-row summary the inline card shows for a control.
fn controlSummary(c: *const Ctx, item: Value) Error![]const u8 {
    const kind = str(item, "kind") orelse "";
    const label = try draw.sanitize(c.a, str(item, "label") orelse str(item, "id") orelse "");
    if (std.mem.eql(u8, kind, "button")) return std.fmt.allocPrint(c.a, "[ {s} ]", .{label});
    if (std.mem.eql(u8, kind, "toggle")) return std.fmt.allocPrint(c.a, "{s} {s}", .{ if (controlFlag(c.local, item)) "●" else "○", label });
    if (std.mem.eql(u8, kind, "checkbox")) return std.fmt.allocPrint(c.a, "{s} {s}", .{ checkGlyph(controlFlag(c.local, item)), label });
    if (std.mem.eql(u8, kind, "slider")) return std.fmt.allocPrint(c.a, "{s} {s}", .{ label, try draw.fmtNum(c.a, controlNumber(c.local, item)) });
    if (std.mem.eql(u8, kind, "select") or std.mem.eql(u8, kind, "radio")) return std.fmt.allocPrint(c.a, "{s} {s}", .{ label, try optionLabel(c, item) });
    if (std.mem.eql(u8, kind, "text_input")) return std.fmt.allocPrint(c.a, "{s} [{s}]", .{ label, try maskedText(c, item) });
    if (std.mem.eql(u8, kind, "stepper")) return stepperText(c, item);
    return label;
}

fn optionLabel(c: *const Ctx, item: Value) Error![]const u8 {
    const current = controlText(c.local, item);
    for (items(item, "options")) |opt| {
        if (std.mem.eql(u8, str(opt, "value") orelse "", current)) return draw.sanitize(c.a, str(opt, "label") orelse current);
    }
    return draw.sanitize(c.a, current);
}

/// Secret inputs show one `•` per character; the value never renders.
pub fn maskedText(c: *const Ctx, item: Value) Error![]const u8 {
    const text = controlText(c.local, item);
    if (!(boolean(item, "secret") orelse false)) return draw.sanitize(c.a, text);
    const n = std.unicode.utf8CountCodepoints(text) catch text.len;
    const parts = try c.a.alloc([]const u8, n);
    @memset(parts, "•");
    return std.mem.concat(c.a, u8, parts);
}

fn stepperText(c: *const Ctx, item: Value) Error![]const u8 {
    const step = stepperStep(c.local, item);
    const label = str(item, "label") orelse "Step";
    if (num(item, "total")) |total| return std.fmt.allocPrint(c.a, "[◀ {s} {d}/{d} ▶]", .{ try draw.sanitize(c.a, label), step, @as(i64, @intFromFloat(total)) });
    return std.fmt.allocPrint(c.a, "[◀ {s} {d} ▶]", .{ try draw.sanitize(c.a, label), step });
}

fn checkGlyph(on: bool) []const u8 {
    return if (on) "[✓]" else "[ ]";
}

/// One value control: caret, label column `label_w` wide, then the value.
/// Checkboxes and steppers carry their own label in the value column.
fn renderControl(c: *const Ctx, out: *Lines, item: Value, focused: bool, label_w: usize, width: usize) Error!void {
    const kind = str(item, "kind") orelse "";
    const label = try draw.sanitize(c.a, str(item, "label") orelse str(item, "id") orelse "");
    const disabled = boolean(item, "disabled") orelse false;
    const style = if (focused) c.pal.accent else if (disabled) c.pal.tertiary else c.pal.secondary;
    var line = c.line(width);
    try line.put(c.pal.accent, if (focused) "› " else "  ");
    const own_label = std.mem.eql(u8, kind, "checkbox") or std.mem.eql(u8, kind, "stepper");
    if (own_label) {
        try line.pad(label_w);
    } else try line.put(if (focused) c.pal.accent else c.pal.tertiary, try draw.aligned(c.a, label, label_w, .left));
    try line.pad(4);
    if (std.mem.eql(u8, kind, "toggle")) {
        const on = controlFlag(c.local, item);
        try line.put(style, if (on) "● on" else "○ off");
    } else if (std.mem.eql(u8, kind, "checkbox")) {
        try line.put(style, checkGlyph(controlFlag(c.local, item)));
        try line.pad(1);
        try line.put(style, label);
    } else if (std.mem.eql(u8, kind, "slider")) {
        const lo = num(item, "min") orelse 0;
        const hi = num(item, "max") orelse 100;
        const v = controlNumber(c.local, item);
        const track: usize = std.math.clamp(width / 4, 8, 32);
        const at: usize = @intCast(draw.scale(v, lo, hi, track - 1));
        try line.put(if (focused) c.pal.accent else c.pal.secondary, try draw.repeat(c.a, "━", at));
        try line.put(if (focused) c.pal.accent else c.pal.primary, "●");
        try line.put(c.pal.border, try draw.repeat(c.a, "─", track - 1 - at));
        try line.pad(2);
        try line.put(c.pal.primary, try draw.fmtNum(c.a, v));
    } else if (std.mem.eql(u8, kind, "select")) {
        const options = items(item, "options");
        const idx = optionIndex(item, controlText(c.local, item));
        try line.put(style, try std.fmt.allocPrint(c.a, "‹ {s} ›", .{try optionLabel(c, item)}));
        try line.pad(2);
        try line.put(c.pal.tertiary, try std.fmt.allocPrint(c.a, "{d}/{d}", .{ if (options.len > 0) idx + 1 else 0, options.len }));
    } else if (std.mem.eql(u8, kind, "radio")) {
        const current = controlText(c.local, item);
        const options = items(item, "options");
        const value_col = line.cells;
        var total_w: usize = value_col;
        for (options) |opt| total_w += display_width.visibleWidth(str(opt, "label") orelse "") + 6;
        const inline_opts = total_w <= width;
        for (options, 0..) |opt, k| {
            const chosen = std.mem.eql(u8, str(opt, "value") orelse "", current);
            const text = try std.fmt.allocPrint(c.a, "{s} {s}", .{ if (chosen) "(●)" else "( )", try draw.sanitize(c.a, str(opt, "label") orelse str(opt, "value") orelse "") });
            if (k > 0) {
                if (inline_opts) try line.pad(2) else {
                    try out.pushLine(c.a, &line);
                    line = c.line(width);
                    try line.pad(value_col);
                }
            }
            try line.put(if (chosen) style else c.pal.tertiary, text);
        }
    } else if (std.mem.eql(u8, kind, "text_input")) {
        const shown = try maskedText(c, item);
        try line.put(c.pal.border, "[");
        if (shown.len == 0) {
            try line.put(c.pal.tertiary, str(item, "placeholder") orelse "");
        } else try line.put(c.pal.primary, shown);
        try line.put(c.pal.border, "]");
    } else if (std.mem.eql(u8, kind, "stepper")) {
        try line.put(style, try stepperText(c, item));
        if (boolean(item, "can_play") orelse false) {
            try line.pad(2);
            try line.put(c.pal.tertiary, if (boolean(item, "playing") orelse false) "playing" else "paused");
        }
    } else return;
    try out.pushLine(c.a, &line);
}

const fixtures = @import("fixtures.zig");

test "character renderer draws every node type at 120 and 60 columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try std.json.parseFromSliceLeaky(Value, a, fixtures.all_nodes_scene, .{});
    var local: Local = .{};
    const expectations = [_]struct { type_name: []const u8, needle: []const u8 }{
        .{ .type_name = "stack", .needle = "Architecture review" },
        .{ .type_name = "split", .needle = "registry.zig" },
        .{ .type_name = "grid", .needle = "Modules" },
        .{ .type_name = "tabs", .needle = "[Graph]" },
        .{ .type_name = "collapse", .needle = "▾ Latency" },
        .{ .type_name = "callout", .needle = "! Hot path" },
        .{ .type_name = "text", .needle = "Registry loading paths" },
        .{ .type_name = "metric_row", .needle = "✓-3 ms" },
        .{ .type_name = "kv", .needle = "! degraded" },
        .{ .type_name = "table", .needle = "loader.zig" },
        .{ .type_name = "log_view", .needle = "[WRN]" },
        .{ .type_name = "tree", .needle = "└─" },
        .{ .type_name = "code", .needle = "11 │" },
        .{ .type_name = "diff", .needle = "+new line" },
        .{ .type_name = "graph", .needle = "registry" },
        .{ .type_name = "chart", .needle = "┤" },
        .{ .type_name = "canvas", .needle = "Room A" },
        .{ .type_name = "image", .needle = "Profiler flame graph" },
        .{ .type_name = "controls", .needle = "[ Apply ]" },
    };
    for (expectations) |e| {
        const node = fixtures.nodeOfType(all, e.type_name).?;
        for ([_]usize{ 118, 58 }) |width| {
            const lines = try render(a, node, width, Palette.init(draw.neutral_theme), &local, .{});
            try std.testing.expect(lines.len() > 0);
            for (lines.items.items) |row| {
                if (display_width.visibleWidth(row) > width) {
                    std.debug.print("{s} at {d}: row too wide ({d}): {s}\n", .{ e.type_name, width, display_width.visibleWidth(row), row });
                    return error.TestUnexpectedResult;
                }
                try std.testing.expect(std.mem.find(u8, row, "\x1b") == null);
            }
            const text = try std.mem.join(a, "\n", lines.items.items);
            if (std.mem.find(u8, text, e.needle) == null) {
                std.debug.print("{s} at {d} lacks {s}:\n{s}\n", .{ e.type_name, width, e.needle, text });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "graph renders boxes and highlights the focused node's neighbors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try std.json.parseFromSliceLeaky(Value, a, fixtures.all_nodes_scene, .{});
    const node = fixtures.nodeOfType(all, "graph").?;
    var local: Local = .{};
    const lines = try render(a, node, 118, Palette.init(draw.neutral_theme), &local, .{ .focus = "graph/b" });
    const text = try std.mem.join(a, "\n", lines.items.items);
    try std.testing.expect(std.mem.find(u8, text, "┌") != null);
    try std.testing.expect(std.mem.find(u8, text, "› registry") != null);
    try std.testing.expect(std.mem.find(u8, text, "upstream  main    downstream  cache") != null);
    try std.testing.expect(lines.focus != null);
}

test "raster-eligible nodes reserve a viewport instead of glyphs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try std.json.parseFromSliceLeaky(Value, a, fixtures.all_nodes_scene, .{});
    var local: Local = .{};
    const canvas = fixtures.nodeOfType(all, "canvas").?;
    const lines = try render(a, canvas, 100, Palette.init(draw.neutral_theme), &local, .{ .raster_enabled = true });
    const rect = lines.raster.?;
    try std.testing.expect(rect.rows >= 2);
    const text = try std.mem.join(a, "\n", lines.items.items);
    try std.testing.expect(std.mem.find(u8, text, "Loading…") != null);
    // Targets stay focusable below the viewport.
    try std.testing.expect(std.mem.find(u8, text, "Room A") != null);
    const id = (try rasterCandidate(a, all, &local, 100)).?;
    try std.testing.expectEqualStrings("heat", id);
}
