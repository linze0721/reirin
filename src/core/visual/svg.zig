//! Pure-Zig vector SVG renderer for `graph` and `canvas` Visual Scene IR nodes.
//! Emits strictly Stencil Tern allowlisted SVG elements (`svg`, `g`, `defs`,
//! `linearGradient`, `stop`, `path`, `circle`, `line`, `rect`, `text`) with
//! pure presentation attributes (no `<marker>`, `<tspan>`, `<polygon>`,
//! `<style>`, inline `style=""`, `<title>`, or `<foreignObject>`).
const std = @import("std");
const display_width = @import("../shared/display_width.zig");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const max_graph_nodes: usize = 64;
pub const max_svg_bytes: usize = 240 * 1024;

pub const Theme = enum { light, dark };

pub const RenderOptions = struct {
    theme: Theme = .dark,
    /// Skip the graph's own `title` header when the enclosing visual block
    /// already displays it.
    omit_title: bool = false,
};

pub const SvgResult = struct {
    bytes: []u8,
    width: u32,
    height: u32,

    pub fn deinit(self: SvgResult, alloc: Allocator) void {
        alloc.free(self.bytes);
    }
};

pub const RenderError = Allocator.Error || std.Io.Writer.Error || error{ UnsupportedNode, SvgTooLarge };

const Palette = struct {
    bg: []const u8,
    bg_border: []const u8,
    card_top: []const u8,
    card_bot: []const u8,
    card_border: []const u8,
    group_bg: []const u8,
    group_border: []const u8,
    group_text: []const u8,
    text_primary: []const u8,
    text_muted: []const u8,
    edge: []const u8,
    edge_back: []const u8,
    pill_bg: []const u8,
    pill_border: []const u8,
    pill_text: []const u8,
    accent: []const u8,
    accent_bg_top: []const u8,
    accent_bg_bot: []const u8,
    good: []const u8,
    warn: []const u8,
    bad: []const u8,
    info: []const u8,
    series: [6][]const u8,

    fn of(theme: Theme) Palette {
        return switch (theme) {
            .dark => .{
                .bg = "#111317",
                .bg_border = "#232730",
                .card_top = "#1b1f27",
                .card_bot = "#161920",
                .card_border = "#2d3340",
                .group_bg = "#151820",
                .group_border = "#262c38",
                .group_text = "#7d889c",
                .text_primary = "#eef1f6",
                .text_muted = "#8b95a7",
                .edge = "#586275",
                .edge_back = "#6d7890",
                .pill_bg = "#13161c",
                .pill_border = "#282e3b",
                .pill_text = "#c5cddb",
                .accent = "#60a5fa",
                .accent_bg_top = "#1b263b",
                .accent_bg_bot = "#162033",
                .good = "#34d399",
                .warn = "#fbbf24",
                .bad = "#f87171",
                .info = "#38bdf8",
                .series = .{ "#60a5fa", "#34d399", "#fbbf24", "#c084fc", "#fb7185", "#2dd4bf" },
            },
            .light => .{
                .bg = "#fafafa",
                .bg_border = "#e4e4e7",
                .card_top = "#ffffff",
                .card_bot = "#f8fafc",
                .card_border = "#d4d4d8",
                .group_bg = "#f4f4f5",
                .group_border = "#e4e4e7",
                .group_text = "#71717a",
                .text_primary = "#111827",
                .text_muted = "#64748b",
                .edge = "#94a3b8",
                .edge_back = "#64748b",
                .pill_bg = "#ffffff",
                .pill_border = "#e2e8f0",
                .pill_text = "#475569",
                .accent = "#2563eb",
                .accent_bg_top = "#eff6ff",
                .accent_bg_bot = "#e0ecff",
                .good = "#059669",
                .warn = "#d97706",
                .bad = "#dc2626",
                .info = "#0284c7",
                .series = .{ "#2563eb", "#059669", "#d97706", "#7c3aed", "#e11d48", "#0d9488" },
            },
        };
    }

    fn role(p: *const Palette, name: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, name, "accent")) return p.accent;
        if (std.mem.eql(u8, name, "good") or std.mem.eql(u8, name, "success")) return p.good;
        if (std.mem.eql(u8, name, "warn") or std.mem.eql(u8, name, "warning")) return p.warn;
        if (std.mem.eql(u8, name, "bad") or std.mem.eql(u8, name, "error") or std.mem.eql(u8, name, "danger")) return p.bad;
        if (std.mem.eql(u8, name, "info")) return p.info;
        if (std.mem.eql(u8, name, "muted")) return p.text_muted;
        if (std.mem.eql(u8, name, "primary")) return p.text_primary;
        if (std.mem.eql(u8, name, "series0")) return p.series[0];
        if (std.mem.eql(u8, name, "series1")) return p.series[1];
        if (std.mem.eql(u8, name, "series2")) return p.series[2];
        if (std.mem.eql(u8, name, "series3")) return p.series[3];
        if (std.mem.eql(u8, name, "series4")) return p.series[4];
        if (std.mem.eql(u8, name, "series5")) return p.series[5];
        return null;
    }
};

const sans_font = "ui-sans-serif, -apple-system, BlinkMacSystemFont, 'SF Pro Text', 'PingFang SC', 'Noto Sans CJK SC', 'Microsoft YaHei', sans-serif";
const mono_font = "ui-monospace, 'SF Mono', Menlo, Consolas, 'PingFang SC', monospace";

/// Renders a `graph` or `canvas` Scene IR node into a Tern-compatible vector SVG.
pub fn renderNode(alloc: Allocator, node: Value, opts: RenderOptions) RenderError!SvgResult {
    if (node != .object) return error.UnsupportedNode;
    const obj = node.object;
    const type_name = getStr(obj, "type") orelse return error.UnsupportedNode;
    const kind = std.meta.stringToEnum(schema.NodeType, type_name) orelse return error.UnsupportedNode;
    return switch (kind) {
        .graph => renderGraph(alloc, obj, opts),
        .canvas => renderCanvas(alloc, obj, opts.theme),
        else => error.UnsupportedNode,
    };
}

const NodeInfo = struct {
    id: []const u8,
    title: []const u8,
    sub1: ?[]const u8 = null,
    sub2: ?[]const u8 = null,
    group: ?[]const u8 = null,
    role: ?[]const u8 = null,
    selected: bool = false,
    w: f32 = 160,
    h: f32 = 44,
    x: f32 = 0, // top-left
    y: f32 = 0,
    layer: u32 = 0,
    order: u32 = 0,
};

const EdgeInfo = struct {
    from: u32,
    to: u32,
    label: ?[]const u8 = null,
    role: ?[]const u8 = null,
    dashed: bool = false,
    directed: bool = true,
    is_back: bool = false,
};

const PillBox = struct {
    cx: f32,
    cy: f32,
    w: f32,
    h: f32,
};

fn renderGraph(alloc: Allocator, obj: ObjectMap, opts: RenderOptions) RenderError!SvgResult {
    const raw_nodes = getArr(obj, "nodes");
    const count = @min(raw_nodes.len, max_graph_nodes);
    if (count == 0) return error.UnsupportedNode;

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const palette = Palette.of(opts.theme);
    const selected_global = getStr(obj, "selected") orelse "";
    var nodes = try arena.alloc(NodeInfo, count);
    var id_map: std.StringHashMapUnmanaged(u32) = .empty;

    for (raw_nodes[0..count], 0..) |raw, i| {
        const no = if (raw == .object) raw.object else ObjectMap.empty;
        const explicit_id = getStr(no, "id");
        // Synthetic ids only key edges; they never surface as visible labels.
        const nid = explicit_id orelse try std.fmt.allocPrint(arena, "n{d}", .{i});
        const raw_label = getStr(no, "label") orelse explicit_id orelse "";
        const explicit_sub = getStr(no, "sublabel") orelse getStr(no, "subtitle");

        // Split multi-line labels (`Title\nsubtitle\nsub2`) cleanly.
        var title: []const u8 = raw_label;
        var sub1: ?[]const u8 = null;
        var sub2: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, raw_label, '\n')) |nl1| {
            title = std.mem.trim(u8, raw_label[0..nl1], " \r\t");
            const rest1 = raw_label[nl1 + 1 ..];
            if (std.mem.indexOfScalar(u8, rest1, '\n')) |nl2| {
                const s1 = std.mem.trim(u8, rest1[0..nl2], " \r\t");
                const s2 = std.mem.trim(u8, rest1[nl2 + 1 ..], " \r\t");
                if (s1.len > 0) sub1 = s1;
                if (s2.len > 0) sub2 = s2;
            } else {
                const s1 = std.mem.trim(u8, rest1, " \r\t");
                if (s1.len > 0) sub1 = s1;
            }
        }
        if (explicit_sub) |es| {
            const trimmed = std.mem.trim(u8, es, " \r\t");
            if (trimmed.len > 0) {
                if (sub1 == null) sub1 = trimmed else if (sub2 == null) sub2 = trimmed;
            }
        }
        if (title.len == 0) title = explicit_id orelse "";

        const max_text_px: f32 = 266;
        const title_fit = try truncateToPx(arena, title, 13.0, false, max_text_px);
        const sub1_mono = if (sub1) |s| looksLikeCodePath(s) else false;
        const sub2_mono = if (sub2) |s| looksLikeCodePath(s) else false;
        const sub1_fit: ?[]const u8 = if (sub1) |s| try truncateToPx(arena, s, 10.5, sub1_mono, max_text_px) else null;
        const sub2_fit: ?[]const u8 = if (sub2) |s| try truncateToPx(arena, s, 10.5, sub2_mono, max_text_px) else null;

        var content_w = measureTextPx(title_fit, 13.0, false);
        if (sub1_fit) |s| content_w = @max(content_w, measureTextPx(s, 10.5, sub1_mono));
        if (sub2_fit) |s| content_w = @max(content_w, measureTextPx(s, 10.5, sub2_mono));

        const sub_lines: f32 = @as(f32, if (sub1_fit != null) 1 else 0) + @as(f32, if (sub2_fit != null) 1 else 0);
        const box_w = std.math.clamp(@ceil(content_w) + 34.0, 128.0, 304.0);
        const box_h: f32 = if (sub_lines == 0) 40.0 else if (sub_lines == 1) 56.0 else 72.0;

        nodes[i] = .{
            .id = nid,
            .title = title_fit,
            .sub1 = sub1_fit,
            .sub2 = sub2_fit,
            .group = getStr(no, "group"),
            .role = getStr(no, "role") orelse getStr(no, "tone"),
            .selected = (getBool(no, "selected") orelse false) or (selected_global.len > 0 and std.mem.eql(u8, nid, selected_global)),
            .w = box_w,
            .h = box_h,
        };
        try id_map.put(arena, nid, @intCast(i));
    }

    var edges: std.ArrayList(EdgeInfo) = .empty;
    for (getArr(obj, "edges")) |raw| {
        if (raw != .object) continue;
        const eo = raw.object;
        const from_id = getStr(eo, "from") orelse continue;
        const to_id = getStr(eo, "to") orelse continue;
        const from_idx = id_map.get(from_id) orelse continue;
        const to_idx = id_map.get(to_id) orelse continue;
        const raw_elabel = getStr(eo, "label");
        const elabel = if (raw_elabel) |l| blk: {
            const tr = std.mem.trim(u8, l, " \r\n\t");
            break :blk if (tr.len > 0) try truncateToPx(arena, tr, 10.5, false, 130.0) else null;
        } else null;
        try edges.append(arena, .{
            .from = from_idx,
            .to = to_idx,
            .label = elabel,
            .role = getStr(eo, "role") orelse getStr(eo, "tone"),
            .dashed = (getBool(eo, "dashed") orelse false) or std.mem.eql(u8, getStr(eo, "style") orelse "", "dashed"),
            .directed = getBool(eo, "directed") orelse true,
        });
    }

    const layout_kind = std.meta.stringToEnum(schema.GraphLayout, getStr(obj, "layout") orelse "layered") orelse .layered;
    const title_text: ?[]const u8 = if (opts.omit_title) null else getStr(obj, "title");
    const header_h: f32 = if (title_text != null and title_text.?.len > 0) 34.0 else 0.0;
    const pad_x: f32 = 24.0;
    const pad_y: f32 = 22.0;

    var vertical = true;
    var canvas_w: f32 = 640.0;
    var canvas_h: f32 = 320.0;
    var has_back_edges = false;

    switch (layout_kind) {
        .radial => {
            vertical = false;
            const n_f: f32 = @floatFromInt(count);
            var max_w: f32 = 140;
            var max_h: f32 = 52;
            for (nodes) |n| {
                max_w = @max(max_w, n.w);
                max_h = @max(max_h, n.h);
            }
            const radius = @max(120.0, (n_f * (max_w * 0.55 + 24.0)) / std.math.tau);
            const cx = pad_x + radius + max_w / 2.0 + 16.0;
            const cy = pad_y + header_h + radius + max_h / 2.0 + 16.0;
            for (nodes, 0..) |*n, i| {
                const angle = @as(f32, @floatFromInt(i)) / n_f * std.math.tau - std.math.pi / 2.0;
                n.x = cx + radius * @cos(angle) - n.w / 2.0;
                n.y = cy + radius * @sin(angle) - n.h / 2.0;
            }
            canvas_w = (cx + radius + max_w / 2.0 + 16.0) + pad_x;
            canvas_h = (cy + radius + max_h / 2.0 + 16.0) + pad_y;
        },
        .grid => {
            vertical = true;
            const cols: usize = @max(1, @min(count, @as(usize, @intFromFloat(@ceil(@sqrt(@as(f32, @floatFromInt(count)) * 1.4))))));
            const rows = (count + cols - 1) / cols;
            const col_w = try arena.alloc(f32, cols);
            const row_h = try arena.alloc(f32, rows);
            @memset(col_w, 0);
            @memset(row_h, 0);
            for (nodes, 0..) |n, i| {
                col_w[i % cols] = @max(col_w[i % cols], n.w);
                row_h[i / cols] = @max(row_h[i / cols], n.h);
            }
            const gap_x: f32 = 28.0;
            const gap_y: f32 = 28.0;
            const col_x = try arena.alloc(f32, cols);
            var cur_x: f32 = pad_x;
            for (0..cols) |c| {
                col_x[c] = cur_x;
                cur_x += col_w[c] + gap_x;
            }
            const row_y = try arena.alloc(f32, rows);
            var cur_y: f32 = pad_y + header_h;
            for (0..rows) |r| {
                row_y[r] = cur_y;
                cur_y += row_h[r] + gap_y;
            }
            for (nodes, 0..) |*n, i| {
                const c = i % cols;
                const r = i / cols;
                n.x = col_x[c] + (col_w[c] - n.w) / 2.0;
                n.y = row_y[r] + (row_h[r] - n.h) / 2.0;
            }
            canvas_w = cur_x - gap_x + pad_x;
            canvas_h = cur_y - gap_y + pad_y;
        },
        .layered, .state_machine => {
            // 1. Break cycles via DFS so cyclic graphs (e.g. turn loops) keep proper ranks.
            try markBackEdges(arena, nodes.len, edges.items);
            for (edges.items) |e| {
                if (e.is_back or e.from == e.to) has_back_edges = true;
            }

            // 2. Longest-path rank assignment on the forward DAG.
            const indeg = try arena.alloc(u32, nodes.len);
            @memset(indeg, 0);
            for (edges.items) |e| {
                if (e.is_back or e.from == e.to) continue;
                indeg[e.to] += 1;
            }
            var queue: std.ArrayList(u32) = .empty;
            for (indeg, 0..) |d, i| if (d == 0) try queue.append(arena, @intCast(i));
            var head: usize = 0;
            while (head < queue.items.len) : (head += 1) {
                const u = queue.items[head];
                for (edges.items) |e| {
                    if (e.is_back or e.from != u or e.to == u) continue;
                    nodes[e.to].layer = @max(nodes[e.to].layer, nodes[u].layer + 1);
                    if (indeg[e.to] > 0) {
                        indeg[e.to] -= 1;
                        if (indeg[e.to] == 0) try queue.append(arena, e.to);
                    }
                }
            }

            // 3. Pull peripheral sources closer to their targets to eliminate long spanning edges.
            var pass: usize = 0;
            while (pass < 4) : (pass += 1) {
                var changed = false;
                var idx: usize = queue.items.len;
                while (idx > 0) {
                    idx -= 1;
                    const u = queue.items[idx];
                    var has_in = false;
                    var max_in_layer: u32 = 0;
                    for (edges.items) |e| {
                        if (e.is_back or e.from == e.to) continue;
                        if (e.to == u) {
                            has_in = true;
                            max_in_layer = @max(max_in_layer, nodes[e.from].layer);
                        }
                    }
                    var min_out: ?u32 = null;
                    for (edges.items) |e| {
                        if (e.is_back or e.from == e.to) continue;
                        if (e.from == u) {
                            min_out = if (min_out) |m| @min(m, nodes[e.to].layer) else nodes[e.to].layer;
                        }
                    }
                    if (min_out) |mo| {
                        if (mo > 0) {
                            const desired = mo - 1;
                            const floor_layer = if (has_in) max_in_layer + 1 else 0;
                            if (desired > nodes[u].layer and desired >= floor_layer) {
                                nodes[u].layer = desired;
                                changed = true;
                            }
                        }
                    }
                }
                if (!changed) break;
            }

            // Normalize layers to start at 0 with no empty gaps.
            var max_layer: u32 = 0;
            for (nodes) |n| max_layer = @max(max_layer, n.layer);
            const num_layers: usize = @intCast(max_layer + 1);

            const layers = try arena.alloc(std.ArrayList(u32), num_layers);
            for (layers) |*l| l.* = .empty;
            for (nodes, 0..) |n, i| {
                try layers[n.layer].append(arena, @intCast(i));
            }
            for (layers) |l| {
                for (l.items, 0..) |nid, ord| nodes[nid].order = @intCast(ord);
            }

            // 4. Barycenter crossing minimization (4 sweeps).
            const scores = try arena.alloc(f32, nodes.len);
            var sweep: usize = 0;
            while (sweep < 4) : (sweep += 1) {
                if (sweep % 2 == 0) {
                    var li: usize = 1;
                    while (li < num_layers) : (li += 1) {
                        orderLayerByNeighbors(layers[li].items, nodes, edges.items, scores, true);
                    }
                } else {
                    var li: usize = num_layers;
                    while (li > 1) {
                        li -= 1;
                        orderLayerByNeighbors(layers[li - 1].items, nodes, edges.items, scores, false);
                    }
                }
            }

            // 5. Choose orientation: honor explicit `direction`, else auto-pick TB for deep graphs (>= 5 layers or wide LR).
            const dir_str = getStr(obj, "direction") orelse getStr(obj, "rankdir");
            if (dir_str) |d| {
                vertical = !(std.ascii.eqlIgnoreCase(d, "LR") or std.ascii.eqlIgnoreCase(d, "RL") or std.ascii.eqlIgnoreCase(d, "horizontal"));
            } else {
                var lr_est_w: f32 = pad_x * 2;
                for (layers) |l| {
                    var lw: f32 = 0;
                    for (l.items) |nid| lw = @max(lw, nodes[nid].w);
                    lr_est_w += lw + 56.0;
                }
                vertical = num_layers >= 5 or lr_est_w > 860.0;
            }

            const right_margin: f32 = if (has_back_edges) 72.0 else 0.0;

            if (vertical) {
                const gap_x: f32 = 36.0;
                const gap_y: f32 = if (num_layers >= 8) 46.0 else 54.0;
                const row_w = try arena.alloc(f32, num_layers);
                const row_h = try arena.alloc(f32, num_layers);
                var max_row_w: f32 = 0;
                for (layers, 0..) |l, li| {
                    var rw: f32 = 0;
                    var rh: f32 = 0;
                    for (l.items, 0..) |nid, idx| {
                        if (idx > 0) rw += gap_x;
                        rw += nodes[nid].w;
                        rh = @max(rh, nodes[nid].h);
                    }
                    row_w[li] = rw;
                    row_h[li] = rh;
                    max_row_w = @max(max_row_w, rw);
                }
                canvas_w = @max(360.0, pad_x * 2 + max_row_w + right_margin);
                const content_cx = pad_x + max_row_w / 2.0;
                var cur_y: f32 = pad_y + header_h;
                for (layers, 0..) |l, li| {
                    if (l.items.len == 0) continue;
                    var cur_x = content_cx - row_w[li] / 2.0;
                    for (l.items) |nid| {
                        nodes[nid].x = cur_x;
                        nodes[nid].y = cur_y + (row_h[li] - nodes[nid].h) / 2.0;
                        cur_x += nodes[nid].w + gap_x;
                    }
                    cur_y += row_h[li] + gap_y;
                }
                canvas_h = @max(140.0, cur_y - gap_y + pad_y);
            } else {
                const gap_x: f32 = 64.0;
                const gap_y: f32 = 26.0;
                const col_w = try arena.alloc(f32, num_layers);
                const col_h = try arena.alloc(f32, num_layers);
                var max_col_h: f32 = 0;
                for (layers, 0..) |l, li| {
                    var cw: f32 = 0;
                    var ch: f32 = 0;
                    for (l.items, 0..) |nid, idx| {
                        if (idx > 0) ch += gap_y;
                        ch += nodes[nid].h;
                        cw = @max(cw, nodes[nid].w);
                    }
                    col_w[li] = cw;
                    col_h[li] = ch;
                    max_col_h = @max(max_col_h, ch);
                }
                const bottom_margin: f32 = if (has_back_edges) 48.0 else 0.0;
                canvas_h = @max(150.0, pad_y * 2 + header_h + max_col_h + bottom_margin);
                const content_cy = pad_y + header_h + max_col_h / 2.0;
                var cur_x: f32 = pad_x;
                for (layers, 0..) |l, li| {
                    if (l.items.len == 0) continue;
                    var cur_y = content_cy - col_h[li] / 2.0;
                    for (l.items) |nid| {
                        nodes[nid].x = cur_x + (col_w[li] - nodes[nid].w) / 2.0;
                        nodes[nid].y = cur_y;
                        cur_y += nodes[nid].h + gap_y;
                    }
                    cur_x += col_w[li] + gap_x;
                }
                canvas_w = @max(360.0, cur_x - gap_x + pad_x);
            }
        },
    }

    const svg_w: u32 = @intFromFloat(@ceil(canvas_w));
    const svg_h: u32 = @intFromFloat(@ceil(canvas_h));

    // Precompute outgoing/incoming port ranks ordered by partner position to prevent sibling edge crossings.
    const out_total = try arena.alloc(u32, nodes.len);
    const in_total = try arena.alloc(u32, nodes.len);
    const edge_out_slot = try arena.alloc(u32, edges.items.len);
    const edge_in_slot = try arena.alloc(u32, edges.items.len);
    @memset(out_total, 0);
    @memset(in_total, 0);
    @memset(edge_out_slot, 0);
    @memset(edge_in_slot, 0);
    for (edges.items, 0..) |e, ei| {
        if (e.is_back or e.from == e.to) continue;
        out_total[e.from] += 1;
        in_total[e.to] += 1;
        const dst_coord = if (vertical) nodes[e.to].x + nodes[e.to].w / 2.0 else nodes[e.to].y + nodes[e.to].h / 2.0;
        const src_coord = if (vertical) nodes[e.from].x + nodes[e.from].w / 2.0 else nodes[e.from].y + nodes[e.from].h / 2.0;
        var out_rank: u32 = 0;
        var in_rank: u32 = 0;
        for (edges.items, 0..) |other, oi| {
            if (oi == ei or other.is_back or other.from == other.to) continue;
            if (other.from == e.from) {
                const oc = if (vertical) nodes[other.to].x + nodes[other.to].w / 2.0 else nodes[other.to].y + nodes[other.to].h / 2.0;
                if (oc < dst_coord or (oc == dst_coord and oi < ei)) out_rank += 1;
            }
            if (other.to == e.to) {
                const oc = if (vertical) nodes[other.from].x + nodes[other.from].w / 2.0 else nodes[other.from].y + nodes[other.from].h / 2.0;
                if (oc < src_coord or (oc == src_coord and oi < ei)) in_rank += 1;
            }
        }
        edge_out_slot[ei] = out_rank;
        edge_in_slot[ei] = in_rank;
    }
    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    const out = &w.writer;

    try out.print(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {d} {d}\" width=\"{d}\" height=\"{d}\">",
        .{ svg_w, svg_h, svg_w, svg_h },
    );

    // Subtle card gradients (Tern allows `<defs><linearGradient><stop>` and auto-prefixes ids).
    try out.print(
        "<defs>" ++
            "<linearGradient id=\"cbg\" x1=\"0\" y1=\"0\" x2=\"0\" y2=\"1\">" ++
            "<stop offset=\"0%\" stop-color=\"{s}\"/><stop offset=\"100%\" stop-color=\"{s}\"/>" ++
            "</linearGradient>" ++
            "<linearGradient id=\"abg\" x1=\"0\" y1=\"0\" x2=\"0\" y2=\"1\">" ++
            "<stop offset=\"0%\" stop-color=\"{s}\"/><stop offset=\"100%\" stop-color=\"{s}\"/>" ++
            "</linearGradient>" ++
            "</defs>",
        .{ palette.card_top, palette.card_bot, palette.accent_bg_top, palette.accent_bg_bot },
    );

    // Canvas backdrop
    try out.print(
        "<rect x=\"0.5\" y=\"0.5\" width=\"{d}\" height=\"{d}\" rx=\"10\" fill=\"{s}\" stroke=\"{s}\" stroke-width=\"1\"/>",
        .{ svg_w - 1, svg_h - 1, palette.bg, palette.bg_border },
    );

    if (title_text) |tt| {
        if (tt.len > 0) {
            try out.print(
                "<text x=\"{d:.1}\" y=\"{d:.1}\" font-family=\"{s}\" font-size=\"13\" font-weight=\"600\" fill=\"{s}\">",
                .{ pad_x, pad_y + 12.0, sans_font, palette.text_primary },
            );
            try writeXmlEscaped(out, tt);
            try out.writeAll("</text>");
        }
    }

    // Optional group frames (drawn behind edges & nodes).
    try writeGroupFrames(arena, out, nodes, &palette);

    // Draw edges first, collecting edge label pills to draw crisp on top.
    const LabelDraw = struct {
        cx: f32,
        cy: f32,
        w: f32,
        h: f32,
        text: []const u8,
        stroke: []const u8,
    };
    var pills: std.ArrayList(LabelDraw) = .empty;
    var placed_pills: std.ArrayList(PillBox) = .empty;

    var back_slot: u32 = 0;
    try out.writeAll("<g fill=\"none\">");
    for (edges.items, 0..) |e, ei| {
        const a = nodes[e.from];
        const b = nodes[e.to];
        const stroke_color = if (e.role) |r| (palette.role(r) orelse palette.edge) else if (e.is_back) palette.edge_back else palette.edge;
        const dash_attr: []const u8 = if (e.dashed or e.is_back) " stroke-dasharray=\"5 4\"" else "";

        if (e.from == e.to) {
            // Self-loop on right side of node.
            const sx = a.x + a.w;
            const sy = a.y + a.h * 0.35;
            const ex = a.x + a.w;
            const ey = a.y + a.h * 0.65;
            const loop_x = sx + 34.0;
            try out.print(
                "<path d=\"M {d:.1} {d:.1} C {d:.1} {d:.1}, {d:.1} {d:.1}, {d:.1} {d:.1}\" stroke=\"{s}\" stroke-width=\"1.4\"{s} stroke-linecap=\"round\"/>",
                .{ sx, sy, loop_x, sy - 16.0, loop_x, ey + 16.0, ex + 4.0, ey, stroke_color, dash_attr },
            );
            if (e.directed) try writeArrowhead(out, ex + 10.0, ey, ex, ey, stroke_color);
            if (e.label) |lbl| {
                const pw = @ceil(measureTextPx(lbl, 10.0, false)) + 14.0;
                try pills.append(arena, .{ .cx = loop_x + 4.0, .cy = (sy + ey) / 2.0, .w = pw, .h = 19.0, .text = lbl, .stroke = stroke_color });
            }
            continue;
        }

        if (e.is_back) {
            // Route cyclic back-edge cleanly around the outer margin so it never slashes through cards.
            back_slot += 1;
            const offset = 28.0 + @as(f32, @floatFromInt(back_slot - 1)) * 22.0;
            if (vertical) {
                const sx = a.x + a.w;
                const sy = a.y + a.h / 2.0;
                const ex = b.x + b.w;
                const ey = b.y + b.h / 2.0;
                const lane_x = canvas_w - pad_x - 16.0 - @as(f32, @floatFromInt(back_slot - 1)) * 18.0;
                const route_x = @max(lane_x, @max(sx, ex) + offset);
                try out.print(
                    "<path d=\"M {d:.1} {d:.1} C {d:.1} {d:.1}, {d:.1} {d:.1}, {d:.1} {d:.1}\" stroke=\"{s}\" stroke-width=\"1.4\"{s} stroke-linecap=\"round\"/>",
                    .{ sx, sy, route_x, sy, route_x, ey, ex + 6.0, ey, stroke_color, dash_attr },
                );
                if (e.directed) try writeArrowhead(out, ex + 14.0, ey, ex + 1.0, ey, stroke_color);
                if (e.label) |lbl| {
                    const pw = @ceil(measureTextPx(lbl, 10.0, false)) + 14.0;
                    const px = @min(route_x - 8.0, canvas_w - pw / 2.0 - 8.0);
                    try pills.append(arena, .{ .cx = px, .cy = (sy + ey) / 2.0, .w = pw, .h = 19.0, .text = lbl, .stroke = stroke_color });
                }
            } else {
                const sx = a.x + a.w / 2.0;
                const sy = a.y + a.h;
                const ex = b.x + b.w / 2.0;
                const ey = b.y + b.h;
                const route_y = canvas_h - pad_y - 8.0;
                try out.print(
                    "<path d=\"M {d:.1} {d:.1} C {d:.1} {d:.1}, {d:.1} {d:.1}, {d:.1} {d:.1}\" stroke=\"{s}\" stroke-width=\"1.4\"{s} stroke-linecap=\"round\"/>",
                    .{ sx, sy, sx, route_y, ex, route_y, ex, ey + 6.0, stroke_color, dash_attr },
                );
                if (e.directed) try writeArrowhead(out, ex, ey + 14.0, ex, ey + 1.0, stroke_color);
                if (e.label) |lbl| {
                    const pw = @ceil(measureTextPx(lbl, 10.0, false)) + 14.0;
                    try pills.append(arena, .{ .cx = (sx + ex) / 2.0, .cy = route_y - 4.0, .w = pw, .h = 19.0, .text = lbl, .stroke = stroke_color });
                }
            }
            continue;
        }

        const out_i = edge_out_slot[ei];
        const in_i = edge_in_slot[ei];
        var p0: [2]f32 = undefined;
        var p1: [2]f32 = undefined;
        var p2: [2]f32 = undefined;
        var p3: [2]f32 = undefined;
        var tip: [2]f32 = undefined;

        if (layout_kind == .radial or layout_kind == .grid) {
            const acx = a.x + a.w / 2.0;
            const acy = a.y + a.h / 2.0;
            const bcx = b.x + b.w / 2.0;
            const bcy = b.y + b.h / 2.0;
            p0 = rectEdgeAnchor(acx, acy, a.w / 2.0, a.h / 2.0, bcx - acx, bcy - acy);
            tip = rectEdgeAnchor(bcx, bcy, b.w / 2.0, b.h / 2.0, acx - bcx, acy - bcy);
            const dx = tip[0] - p0[0];
            const dy = tip[1] - p0[1];
            const len = @max(1.0, @sqrt(dx * dx + dy * dy));
            const trim = if (e.directed) @min(6.0, len * 0.25) else 0.0;
            p3 = .{ tip[0] - dx / len * trim, tip[1] - dy / len * trim };
            p1 = .{ p0[0] + dx * 0.35, p0[1] + dy * 0.35 };
            p2 = .{ p0[0] + dx * 0.65, p0[1] + dy * 0.65 };
        } else if (vertical) {
            const out_frac = portFraction(out_i, out_total[e.from]);
            const in_frac = portFraction(in_i, in_total[e.to]);
            p0 = .{ a.x + a.w * out_frac, a.y + a.h };
            tip = .{ b.x + b.w * in_frac, b.y };
            const trim: f32 = if (e.directed) 6.0 else 0.0;
            p3 = .{ tip[0], tip[1] - trim };
            const mid_y = (p0[1] + p3[1]) / 2.0;
            // Multi-layer jump: route cleanly through the open horizontal gap between intermediate cards when possible.
            const layer_span = if (b.layer > a.layer) b.layer - a.layer else 1;
            var ctrl_x0 = p0[0];
            var ctrl_x1 = p3[0];
            if (layer_span > 1) {
                const lane_x = findClearVerticalLane(nodes, a.layer, b.layer, (p0[0] + p3[0]) / 2.0, canvas_w);
                ctrl_x0 = lane_x;
                ctrl_x1 = lane_x;
            }
            p1 = .{ ctrl_x0, mid_y };
            p2 = .{ ctrl_x1, mid_y };
        } else {
            const out_frac = portFraction(out_i, out_total[e.from]);
            const in_frac = portFraction(in_i, in_total[e.to]);
            p0 = .{ a.x + a.w, a.y + a.h * out_frac };
            tip = .{ b.x, b.y + b.h * in_frac };
            const trim: f32 = if (e.directed) 6.0 else 0.0;
            p3 = .{ tip[0] - trim, tip[1] };
            const mid_x = (p0[0] + p3[0]) / 2.0;
            const layer_span = if (b.layer > a.layer) b.layer - a.layer else 1;
            const bow: f32 = if (layer_span > 1) (if (p0[1] >= canvas_h / 2.0) 24.0 else -24.0) else 0.0;
            p1 = .{ mid_x, p0[1] + bow };
            p2 = .{ mid_x, p3[1] + bow };
        }

        try out.print(
            "<path d=\"M {d:.1} {d:.1} C {d:.1} {d:.1}, {d:.1} {d:.1}, {d:.1} {d:.1}\" stroke=\"{s}\" stroke-width=\"1.4\"{s} stroke-linecap=\"round\"/>",
            .{ p0[0], p0[1], p1[0], p1[1], p2[0], p2[1], p3[0], p3[1], stroke_color, dash_attr },
        );
        if (e.directed) {
            // Use tangent from p2 -> tip for crisp arrow alignment.
            const tx = if (@abs(tip[0] - p2[0]) + @abs(tip[1] - p2[1]) > 0.5) p2[0] else p0[0];
            const ty = if (@abs(tip[0] - p2[0]) + @abs(tip[1] - p2[1]) > 0.5) p2[1] else p0[1];
            try writeArrowhead(out, tx, ty, tip[0], tip[1], stroke_color);
        }

        if (e.label) |lbl| {
            const pw = @ceil(measureTextPx(lbl, 10.0, false)) + 14.0;
            const ph: f32 = 19.0;
            var pos = cubicPoint(p0, p1, p2, p3, 0.5);
            // Pick a pill position clear of both other pills and every node card.
            const candidates = [_]f32{ 0.5, 0.34, 0.66, 0.24, 0.76, 0.17, 0.83 };
            var found_clear = false;
            for (candidates) |t| {
                const cand = cubicPoint(p0, p1, p2, p3, t);
                if (!pillOverlaps(placed_pills.items, nodes, cand[0], cand[1], pw, ph)) {
                    pos = cand;
                    found_clear = true;
                    break;
                }
            }
            if (!found_clear) {
                // Fallback: stay clear of node cards at least.
                for (candidates) |t| {
                    const cand = cubicPoint(p0, p1, p2, p3, t);
                    if (!pillOverlapsNodes(nodes, cand[0], cand[1], pw, ph)) {
                        pos = cand;
                        break;
                    }
                }
            }
            try placed_pills.append(arena, .{ .cx = pos[0], .cy = pos[1], .w = pw, .h = ph });
            try pills.append(arena, .{ .cx = pos[0], .cy = pos[1], .w = pw, .h = ph, .text = lbl, .stroke = stroke_color });
        }
    }
    try out.writeAll("</g>");

    // Draw node cards on top of edges.
    for (nodes) |n| {
        const accent_col = if (n.role) |r| palette.role(r) else null;
        const border_col = if (n.selected) palette.accent else (accent_col orelse palette.card_border);
        const border_w: []const u8 = if (n.selected) "1.8" else "1.1";
        const fill_ref: []const u8 = if (n.selected) "url(#abg)" else "url(#cbg)";

        try out.print(
            "<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"8\" fill=\"{s}\" stroke=\"{s}\" stroke-width=\"{s}\"/>",
            .{ n.x, n.y, n.w, n.h, fill_ref, border_col, border_w },
        );

        // Optional thin left accent bar for semantically toned nodes (not overwhelming 90/10 neutral rule).
        if (accent_col) |ac| {
            try out.print(
                "<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"3\" height=\"{d:.1}\" rx=\"1.5\" fill=\"{s}\"/>",
                .{ n.x + 4.0, n.y + 8.0, @max(8.0, n.h - 16.0), ac },
            );
        }

        const cx = n.x + n.w / 2.0;
        const has_sub1 = n.sub1 != null;
        const has_sub2 = n.sub2 != null;
        const title_y = if (!has_sub1)
            n.y + n.h / 2.0 + 4.5
        else if (!has_sub2)
            n.y + 23.0
        else
            n.y + 22.0;

        try out.print(
            "<text x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"middle\" font-family=\"{s}\" font-size=\"13\" font-weight=\"600\" fill=\"{s}\">",
            .{ cx, title_y, sans_font, palette.text_primary },
        );
        try writeXmlEscaped(out, n.title);
        try out.writeAll("</text>");

        if (n.sub1) |s1| {
            const ff = if (looksLikeCodePath(s1)) mono_font else sans_font;
            try out.print(
                "<text x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"middle\" font-family=\"{s}\" font-size=\"10.5\" fill=\"{s}\">",
                .{ cx, title_y + 17.0, ff, palette.text_muted },
            );
            try writeXmlEscaped(out, s1);
            try out.writeAll("</text>");
        }
        if (n.sub2) |s2| {
            const ff = if (looksLikeCodePath(s2)) mono_font else sans_font;
            try out.print(
                "<text x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"middle\" font-family=\"{s}\" font-size=\"10.5\" fill=\"{s}\">",
                .{ cx, title_y + 32.0, ff, palette.text_muted },
            );
            try writeXmlEscaped(out, s2);
            try out.writeAll("</text>");
        }
    }

    // Draw edge label pills on top of everything so edges never strike through text.
    for (pills.items) |pill| {
        const px = pill.cx - pill.w / 2.0;
        const py = pill.cy - pill.h / 2.0;
        try out.print(
            "<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"9.5\" fill=\"{s}\" stroke=\"{s}\" stroke-width=\"1\"/>",
            .{ px, py, pill.w, pill.h, palette.pill_bg, palette.pill_border },
        );
        try out.print(
            "<text x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"middle\" font-family=\"{s}\" font-size=\"10\" fill=\"{s}\">",
            .{ pill.cx, pill.cy + 3.5, sans_font, palette.pill_text },
        );
        try writeXmlEscaped(out, pill.text);
        try out.writeAll("</text>");
    }

    try out.writeAll("</svg>");
    if (w.written().len > max_svg_bytes) return error.SvgTooLarge;
    const owned = try w.toOwnedSlice();
    return .{ .bytes = owned, .width = svg_w, .height = svg_h };
}

fn writeGroupFrames(arena: Allocator, out: *std.Io.Writer, nodes: []const NodeInfo, palette: *const Palette) !void {
    const Bounds = struct { name: []const u8, min_x: f32, min_y: f32, max_x: f32, max_y: f32, count: u32 };
    var groups: std.ArrayList(Bounds) = .empty;
    for (nodes) |n| {
        const gname = n.group orelse continue;
        if (gname.len == 0) continue;
        var found = false;
        for (groups.items) |*g| {
            if (std.mem.eql(u8, g.name, gname)) {
                g.min_x = @min(g.min_x, n.x);
                g.min_y = @min(g.min_y, n.y);
                g.max_x = @max(g.max_x, n.x + n.w);
                g.max_y = @max(g.max_y, n.y + n.h);
                g.count += 1;
                found = true;
                break;
            }
        }
        if (!found) {
            try groups.append(arena, .{
                .name = gname,
                .min_x = n.x,
                .min_y = n.y,
                .max_x = n.x + n.w,
                .max_y = n.y + n.h,
                .count = 1,
            });
        }
    }
    for (groups.items) |g| {
        if (g.count < 2) continue;
        const x = g.min_x - 12.0;
        const y = g.min_y - 22.0;
        const bw = (g.max_x - g.min_x) + 24.0;
        const bh = (g.max_y - g.min_y) + 34.0;
        try out.print(
            "<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"10\" fill=\"{s}\" stroke=\"{s}\" stroke-width=\"1\" stroke-dasharray=\"4 3\"/>",
            .{ x, y, bw, bh, palette.group_bg, palette.group_border },
        );
        try out.print(
            "<text x=\"{d:.1}\" y=\"{d:.1}\" font-family=\"{s}\" font-size=\"10\" font-weight=\"600\" fill=\"{s}\">",
            .{ x + 10.0, y + 14.0, sans_font, palette.group_text },
        );
        try writeXmlEscaped(out, g.name);
        try out.writeAll("</text>");
    }
}

fn renderCanvas(alloc: Allocator, obj: ObjectMap, theme: Theme) RenderError!SvgResult {
    const palette = Palette.of(theme);
    const cw = getNum(obj, "width") orelse 640.0;
    const ch = getNum(obj, "height") orelse 320.0;
    if (cw <= 0 or ch <= 0) return error.UnsupportedNode;
    const svg_w: u32 = @intFromFloat(std.math.clamp(@ceil(cw), 64.0, 2048.0));
    const svg_h: u32 = @intFromFloat(std.math.clamp(@ceil(ch), 64.0, 2048.0));

    var w: std.Io.Writer.Allocating = .init(alloc);
    errdefer w.deinit();
    const out = &w.writer;

    try out.print(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {d:.1} {d:.1}\" width=\"{d}\" height=\"{d}\">",
        .{ cw, ch, svg_w, svg_h },
    );
    try out.print(
        "<rect x=\"0.5\" y=\"0.5\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"10\" fill=\"{s}\" stroke=\"{s}\" stroke-width=\"1\"/>",
        .{ cw - 1.0, ch - 1.0, palette.bg, palette.bg_border },
    );

    for (getArr(obj, "shapes")) |raw| {
        if (raw != .object) continue;
        const shape = raw.object;
        const kind = std.meta.stringToEnum(schema.ShapeKind, getStr(shape, "kind") orelse continue) orelse continue;
        const fill = if (getStr(shape, "fill")) |r| (palette.role(r) orelse palette.card_top) else null;
        const explicit_stroke = if (getStr(shape, "stroke")) |r| (palette.role(r) orelse palette.edge) else null;
        const stroke = explicit_stroke orelse if (fill == null) palette.text_primary else null;
        const sw = @max(1.0, getNum(shape, "stroke_width") orelse 1.5);
        const x = getNum(shape, "x") orelse 0.0;
        const y = getNum(shape, "y") orelse 0.0;
        const x2 = getNum(shape, "x2") orelse 0.0;
        const y2 = getNum(shape, "y2") orelse 0.0;
        var label_x = x;
        var label_y = y;

        switch (kind) {
            .rect => {
                const rw = getNum(shape, "w") orelse 0.0;
                const rh = getNum(shape, "h") orelse 0.0;
                const rx = getNum(shape, "rx") orelse 6.0;
                try out.print(
                    "<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"{d:.1}\" fill=\"{s}\" stroke=\"{s}\" stroke-width=\"{d:.1}\"/>",
                    .{ x, y, rw, rh, rx, fill orelse "none", stroke orelse "none", sw },
                );
                label_x = x + rw / 2.0;
                label_y = y + rh / 2.0 + 4.0;
            },
            .circle => {
                const r = getNum(shape, "r") orelse 0.0;
                try out.print(
                    "<circle cx=\"{d:.1}\" cy=\"{d:.1}\" r=\"{d:.1}\" fill=\"{s}\" stroke=\"{s}\" stroke-width=\"{d:.1}\"/>",
                    .{ x, y, r, fill orelse "none", stroke orelse "none", sw },
                );
                label_y = y + 4.0;
            },
            .line => {
                try out.print(
                    "<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"{s}\" stroke-width=\"{d:.1}\" stroke-linecap=\"round\"/>",
                    .{ x, y, x2, y2, stroke orelse palette.text_primary, sw },
                );
                label_x = (x + x2) / 2.0;
                label_y = (y + y2) / 2.0 - 6.0;
            },
            .arrow => {
                const col = stroke orelse fill orelse palette.text_primary;
                try out.print(
                    "<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"{s}\" stroke-width=\"{d:.1}\" stroke-linecap=\"round\"/>",
                    .{ x, y, x2, y2, col, sw },
                );
                try writeArrowhead(out, x, y, x2, y2, col);
                label_x = (x + x2) / 2.0;
                label_y = (y + y2) / 2.0 - 6.0;
            },
            .polyline, .polygon => {
                const pts = getArr(shape, "points");
                if (pts.len >= 2) {
                    try out.writeAll("<path d=\"");
                    var sum_x: f32 = 0;
                    var sum_y: f32 = 0;
                    var valid: usize = 0;
                    for (pts) |pt| {
                        if (pt != .array or pt.array.items.len != 2) continue;
                        const px: f32 = @floatCast(schema.numberOf(pt.array.items[0]) orelse continue);
                        const py: f32 = @floatCast(schema.numberOf(pt.array.items[1]) orelse continue);
                        try out.print("{s}{d:.1} {d:.1} ", .{ if (valid == 0) "M " else "L ", px, py });
                        sum_x += px;
                        sum_y += py;
                        valid += 1;
                    }
                    if (kind == .polygon) try out.writeAll("Z");
                    try out.print(
                        "\" fill=\"{s}\" stroke=\"{s}\" stroke-width=\"{d:.1}\" stroke-linejoin=\"round\" stroke-linecap=\"round\"/>",
                        .{ if (kind == .polygon) (fill orelse "none") else "none", stroke orelse "none", sw },
                    );
                    if (valid > 0) {
                        label_x = sum_x / @as(f32, @floatFromInt(valid));
                        label_y = sum_y / @as(f32, @floatFromInt(valid)) + 4.0;
                    }
                }
            },
            .text => {
                if (getStr(shape, "text") orelse getStr(shape, "label")) |txt| {
                    const col = fill orelse stroke orelse palette.text_primary;
                    try out.print(
                        "<text x=\"{d:.1}\" y=\"{d:.1}\" font-family=\"{s}\" font-size=\"12\" fill=\"{s}\">",
                        .{ x, y, sans_font, col },
                    );
                    try writeXmlEscaped(out, txt);
                    try out.writeAll("</text>");
                }
                continue;
            },
        }
        if (getStr(shape, "label")) |lbl| {
            if (lbl.len > 0) {
                try out.print(
                    "<text x=\"{d:.1}\" y=\"{d:.1}\" text-anchor=\"middle\" font-family=\"{s}\" font-size=\"11\" fill=\"{s}\">",
                    .{ label_x, label_y, sans_font, palette.text_primary },
                );
                try writeXmlEscaped(out, lbl);
                try out.writeAll("</text>");
            }
        }
    }

    try out.writeAll("</svg>");
    if (w.written().len > max_svg_bytes) return error.SvgTooLarge;
    const owned = try w.toOwnedSlice();
    return .{ .bytes = owned, .width = svg_w, .height = svg_h };
}

fn markBackEdges(arena: Allocator, node_count: usize, edges: []EdgeInfo) !void {
    const state = try arena.alloc(u8, node_count); // 0=unvisited, 1=visiting, 2=done
    @memset(state, 0);
    const indeg = try arena.alloc(u32, node_count);
    @memset(indeg, 0);
    for (edges) |e| if (e.from != e.to) {
        indeg[e.to] += 1;
    };

    // Start DFS from natural root nodes (indegree 0) first so main flow directions win.
    for (0..node_count) |i| {
        if (indeg[i] == 0 and state[i] == 0) dfsBackEdges(@intCast(i), state, edges);
    }
    for (0..node_count) |i| {
        if (state[i] == 0) dfsBackEdges(@intCast(i), state, edges);
    }
}

fn dfsBackEdges(u: u32, state: []u8, edges: []EdgeInfo) void {
    state[u] = 1;
    for (edges) |*e| {
        if (e.from != u or e.to == u) continue;
        if (state[e.to] == 1) {
            e.is_back = true;
        } else if (state[e.to] == 0) {
            dfsBackEdges(e.to, state, edges);
        }
    }
    state[u] = 2;
}

fn orderLayerByNeighbors(layer_nodes: []u32, nodes: []NodeInfo, edges: []const EdgeInfo, scores: []f32, use_parents: bool) void {
    if (layer_nodes.len <= 1) return;
    for (layer_nodes) |nid| {
        var sum: f32 = 0;
        var cnt: f32 = 0;
        for (edges) |e| {
            if (e.is_back or e.from == e.to) continue;
            if (use_parents and e.to == nid) {
                sum += @floatFromInt(nodes[e.from].order);
                cnt += 1;
            } else if (!use_parents and e.from == nid) {
                sum += @floatFromInt(nodes[e.to].order);
                cnt += 1;
            }
        }
        scores[nid] = if (cnt > 0) sum / cnt else @as(f32, @floatFromInt(nodes[nid].order));
    }
    // Stable insertion sort by barycenter score.
    for (1..layer_nodes.len) |i| {
        const key = layer_nodes[i];
        const key_score = scores[key];
        var j = i;
        while (j > 0 and scores[layer_nodes[j - 1]] > key_score) : (j -= 1) {
            layer_nodes[j] = layer_nodes[j - 1];
        }
        layer_nodes[j] = key;
    }
    for (layer_nodes, 0..) |nid, ord| {
        nodes[nid].order = @intCast(ord);
    }
}

fn portFraction(idx: u32, total: u32) f32 {
    if (total <= 1) return 0.5;
    const t = @as(f32, @floatFromInt(idx)) / @as(f32, @floatFromInt(total - 1));
    return 0.24 + t * 0.52;
}

fn cubicPoint(p0: [2]f32, p1: [2]f32, p2: [2]f32, p3: [2]f32, t: f32) [2]f32 {
    const u = 1.0 - t;
    const w0 = u * u * u;
    const w1 = 3.0 * u * u * t;
    const w2 = 3.0 * u * t * t;
    const w3 = t * t * t;
    return .{
        w0 * p0[0] + w1 * p1[0] + w2 * p2[0] + w3 * p3[0],
        w0 * p0[1] + w1 * p1[1] + w2 * p2[1] + w3 * p3[1],
    };
}

fn pillOverlapsNodes(nodes: []const NodeInfo, cx: f32, cy: f32, w: f32, h: f32) bool {
    const pad: f32 = 5.0;
    for (nodes) |n| {
        const ncx = n.x + n.w / 2.0;
        const ncy = n.y + n.h / 2.0;
        if (@abs(ncx - cx) < (n.w + w) / 2.0 + pad and @abs(ncy - cy) < (n.h + h) / 2.0 + pad) {
            return true;
        }
    }
    return false;
}

fn pillOverlaps(placed: []const PillBox, nodes: []const NodeInfo, cx: f32, cy: f32, w: f32, h: f32) bool {
    for (placed) |p| {
        if (@abs(p.cx - cx) < (p.w + w) / 2.0 + 4.0 and @abs(p.cy - cy) < (p.h + h) / 2.0 + 3.0) {
            return true;
        }
    }
    return pillOverlapsNodes(nodes, cx, cy, w, h);
}

/// Finds the nearest X coordinate between `from_layer` and `to_layer` that clears intermediate node cards.
fn findClearVerticalLane(nodes: []const NodeInfo, from_layer: u32, to_layer: u32, preferred_x: f32, canvas_w: f32) f32 {
    var best_x = preferred_x;
    var best_dist: f32 = std.math.inf(f32);
    const steps: usize = 25;
    for (0..steps) |s| {
        const x = 18.0 + (canvas_w - 36.0) * (@as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(steps - 1)));
        var blocked = false;
        for (nodes) |n| {
            if (n.layer > from_layer and n.layer < to_layer) {
                if (x >= n.x - 10.0 and x <= n.x + n.w + 10.0) {
                    blocked = true;
                    break;
                }
            }
        }
        if (!blocked) {
            const d = @abs(x - preferred_x);
            if (d < best_dist) {
                best_dist = d;
                best_x = x;
            }
        }
    }
    return best_x;
}
fn rectEdgeAnchor(cx: f32, cy: f32, hw: f32, hh: f32, dx: f32, dy: f32) [2]f32 {
    if (dx == 0 and dy == 0) return .{ cx, cy };
    const sx = if (dx != 0) hw / @abs(dx) else std.math.inf(f32);
    const sy = if (dy != 0) hh / @abs(dy) else std.math.inf(f32);
    const s = @min(sx, sy);
    return .{ cx + dx * s, cy + dy * s };
}

fn writeArrowhead(out: *std.Io.Writer, fx: f32, fy: f32, tx: f32, ty: f32, color: []const u8) !void {
    const dx = tx - fx;
    const dy = ty - fy;
    const len = @sqrt(dx * dx + dy * dy);
    if (len < 0.001) return;
    const ux = dx / len;
    const uy = dy / len;
    const head_len: f32 = 7.5;
    const half_w: f32 = 3.8;
    const bx = tx - ux * head_len;
    const by = ty - uy * head_len;
    const lx = bx - uy * half_w;
    const ly = by + ux * half_w;
    const rx = bx + uy * half_w;
    const ry = by - ux * half_w;
    try out.print(
        "<path d=\"M {d:.1} {d:.1} L {d:.1} {d:.1} L {d:.1} {d:.1} Z\" fill=\"{s}\"/>",
        .{ tx, ty, lx, ly, rx, ry, color },
    );
}

fn looksLikeCodePath(s: []const u8) bool {
    return std.mem.indexOf(u8, s, "src/") != null or
        std.mem.indexOf(u8, s, ".zig") != null or
        std.mem.indexOf(u8, s, ".rs") != null or
        std.mem.indexOf(u8, s, "_reirin/") != null;
}

fn measureTextPx(s: []const u8, font_size: f32, mono: bool) f32 {
    var units: f32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            i += 1;
            units += 0.62;
            continue;
        };
        if (i + seq_len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + seq_len]) catch {
            i += 1;
            units += 0.62;
            continue;
        };
        i += seq_len;
        const cw = display_width.visibleWidth(s[i - seq_len .. i]);
        if (cw >= 2) {
            units += 1.06; // CJK em-square width
        } else if (mono) {
            units += 0.64; // Monospace fixed advance
        } else if (cp == ' ' or cp == 'i' or cp == 'l' or cp == 'I' or cp == '.' or cp == ',' or cp == ':' or cp == ';' or cp == '/' or cp == '|') {
            units += 0.34;
        } else if (cp >= 'A' and cp <= 'Z') {
            units += 0.68;
        } else {
            units += 0.58;
        }
    }
    return units * font_size;
}

fn truncateToPx(arena: Allocator, s: []const u8, font_size: f32, mono: bool, max_px: f32) ![]const u8 {
    if (measureTextPx(s, font_size, mono) <= max_px) return s;
    const ellipsis = "…";
    const budget = @max(font_size * 2.0, max_px - font_size * 0.9);
    var acc: f32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(s[i]) catch break;
        if (i + seq_len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + seq_len]) catch break;
        const cw = display_width.visibleWidth(s[i .. i + seq_len]);
        const step: f32 = font_size * (if (cw >= 2) @as(f32, 1.06) else if (mono) @as(f32, 0.64) else if (cp >= 'A' and cp <= 'Z') @as(f32, 0.68) else @as(f32, 0.58));
        if (acc + step > budget) break;
        acc += step;
        i += seq_len;
    }
    return std.fmt.allocPrint(arena, "{s}{s}", .{ std.mem.trimEnd(u8, s[0..i], " ·-/"), ellipsis });
}
fn writeXmlEscaped(out: *std.Io.Writer, s: []const u8) !void {
    for (s) |ch| {
        switch (ch) {
            '&' => try out.writeAll("&amp;"),
            '<' => try out.writeAll("&lt;"),
            '>' => try out.writeAll("&gt;"),
            '"' => try out.writeAll("&quot;"),
            '\'' => try out.writeAll("&#39;"),
            else => try out.writeByte(ch),
        }
    }
}

fn getStr(obj: ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getBool(obj: ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn getNum(obj: ObjectMap, key: []const u8) ?f32 {
    const v = obj.get(key) orelse return null;
    const n = schema.numberOf(v) orelse return null;
    return @floatCast(std.math.clamp(n, -1e6, 1e6));
}

fn getArr(obj: ObjectMap, key: []const u8) []const Value {
    const v = obj.get(key) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

test "visual svg graph adheres to Tern allowlist and handles Chinese multi-line architecture graph" {
    const alloc = std.testing.allocator;
    const scene_json =
        \\{"type":"graph",
        \\"nodes":[
        \\  {"id":"cli","label":"reirin CLI / TUI\nsrc/main.zig · src/core/cli"},
        \\  {"id":"app","label":"Interactive App\nsrc/core/app/daemon_app.zig"},
        \\  {"id":"conn","label":"Connection / JSON-RPC\nsrc/client/connection.zig"},
        \\  {"id":"daemon","label":"Daemon + Session Host\nsrc/core/daemon · src/core/host"},
        \\  {"id":"agent","label":"Agent Runtime\nsrc/core/agent/runtime"},
        \\  {"id":"providers","label":"Provider Adapters\nsrc/providers"},
        \\  {"id":"tools","label":"Tooling + Permissions\nsrc/core/tooling"},
        \\  {"id":"session","label":"Session Store\nsrc/core/session"},
        \\  {"id":"desktop","label":"Rust Desktop\ndesktop/"}
        \\],
        \\"edges":[
        \\  {"from":"cli","to":"app","label":"启动"},
        \\  {"from":"app","to":"conn","label":"请求/事件"},
        \\  {"from":"conn","to":"daemon","label":"私有套接字"},
        \\  {"from":"desktop","to":"daemon","label":"同一线协议"},
        \\  {"from":"daemon","to":"agent","label":"提交回合"},
        \\  {"from":"agent","to":"providers","label":"模型流"},
        \\  {"from":"agent","to":"tools","label":"工具调用"},
        \\  {"from":"tools","to":"session","label":"结果/历史"}
        \\]}
    ;
    var parsed = try std.json.parseFromSlice(Value, alloc, scene_json, .{});
    defer parsed.deinit();

    const res = try renderNode(alloc, parsed.value, .{ .theme = .dark });
    defer res.deinit(alloc);

    try std.testing.expect(std.mem.startsWith(u8, res.bytes, "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 "));
    try std.testing.expect(std.mem.endsWith(u8, res.bytes, "</svg>"));
    try std.testing.expect(res.width >= 360 and res.height >= 400);
    // Split multi-line labels into separate <text> elements, never raw newlines or <tspan>.
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "reirin CLI / TUI") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "src/main.zig · src/core/cli") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "私有套接字") != null);
    // Strict Tern allowlist checks: no dropped elements or ignored inline style attributes.
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "<marker") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "<tspan") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "<polygon") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "<title") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "style=\"") == null);
}

test "visual svg graph breaks cycles without collapsing downstream nodes to layer 0" {
    const alloc = std.testing.allocator;
    const scene_json =
        \\{"type":"graph",
        \\"nodes":[
        \\  {"id":"input","label":"输入/草稿\ninput runtime"},
        \\  {"id":"turn","label":"Turn / Step\nSession Host"},
        \\  {"id":"model","label":"Provider 流"},
        \\  {"id":"exec","label":"工具执行"},
        \\  {"id":"history","label":"历史 + 检查点"}
        \\],
        \\"edges":[
        \\  {"from":"input","to":"turn","label":"提交"},
        \\  {"from":"turn","to":"model","label":"流式"},
        \\  {"from":"model","to":"exec","label":"工具调用"},
        \\  {"from":"exec","to":"history","label":"追加"},
        \\  {"from":"history","to":"turn","label":"下一 Step"}
        \\]}
    ;
    var parsed = try std.json.parseFromSlice(Value, alloc, scene_json, .{});
    defer parsed.deinit();

    const res = try renderNode(alloc, parsed.value, .{ .theme = .light });
    defer res.deinit(alloc);

    // 5 vertical layers + dashed back-edge for the cycle.
    try std.testing.expect(res.height >= 400);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "stroke-dasharray=\"5 4\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "下一 Step") != null);
}

test "visual svg canvas renders Tern-safe vector shapes" {
    const alloc = std.testing.allocator;
    const scene_json =
        \\{"type":"canvas","width":400,"height":200,"shapes":[
        \\  {"kind":"rect","x":20,"y":30,"w":120,"h":60,"fill":"accent","label":"Client"},
        \\  {"kind":"arrow","x":140,"y":60,"x2":240,"y2":60,"stroke":"muted"},
        \\  {"kind":"circle","x":290,"y":60,"r":30,"stroke":"good","label":"Host"}
        \\]}
    ;
    var parsed = try std.json.parseFromSlice(Value, alloc, scene_json, .{});
    defer parsed.deinit();

    const res = try renderNode(alloc, parsed.value, .{ .theme = .dark });
    defer res.deinit(alloc);

    try std.testing.expectEqual(@as(u32, 400), res.width);
    try std.testing.expectEqual(@as(u32, 200), res.height);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "<circle") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "Client") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.bytes, "<marker") == null);
}

test "visual svg graph rejects empty graphs and can omit duplicate title and synthetic labels" {
    const alloc = std.testing.allocator;
    var empty = try std.json.parseFromSlice(Value, alloc, "{\"type\":\"graph\",\"nodes\":[]}", .{});
    defer empty.deinit();
    try std.testing.expectError(error.UnsupportedNode, renderNode(alloc, empty.value, .{}));

    var parsed = try std.json.parseFromSlice(Value, alloc,
        \\{"type":"graph","title":"Pipeline","nodes":[{"label":"Client"},{}]}
    , .{});
    defer parsed.deinit();
    const titled = try renderNode(alloc, parsed.value, .{});
    defer titled.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, titled.bytes, "Pipeline") != null);

    const bare = try renderNode(alloc, parsed.value, .{ .omit_title = true });
    defer bare.deinit(alloc);
    try std.testing.expect(std.mem.indexOf(u8, bare.bytes, "Pipeline") == null);
    try std.testing.expect(std.mem.indexOf(u8, bare.bytes, ">n1<") == null);
}
