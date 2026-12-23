//! Compiles Reirin Visual Scene IR trees (`src/core/visual/schema.zig`) into
//! native Stencil Tern Surface Protocol (TSP) v1 node JSON and decodes
//! two-way Tern pointer/control events back into Reirin visual dispatches and
//! agent submissions.
const std = @import("std");
const raster = @import("../../core/visual/raster.zig");
const svg = @import("../../core/visual/svg.zig");
const schema = @import("../../core/visual/schema.zig");
const visual_math = @import("../../core/visual/math.zig");
const protocol = @import("protocol.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const CompileOptions = struct {
    surface_prefix: []const u8 = "v",
    visual_id: []const u8,
    title: []const u8 = "",
    summary: []const u8 = "",
    mode: []const u8 = "passive",
    streaming: bool = false,
    closed: bool = false,
    dark: bool = true,
    fullscreen: bool = false,
    raster_width: u32 = 720,
    raster_height: u32 = 340,
    has_chart: bool = true,
    has_stats: bool = true,
    has_table: bool = true,
    has_tree: bool = true,
    has_split: bool = true,
    has_tabs: bool = true,
    has_switch: bool = true,
    has_slider: bool = true,
    has_select: bool = true,
    has_progress: bool = false,
};

pub const VisualEvent = union(enum) {
    open_fullscreen: struct { visual_id: []const u8 },
    dispatch: struct {
        visual_id: []const u8,
        event_kind: []const u8,
        control_id: []const u8,
        value_json: ?[]const u8 = null,
    },
    submit: struct {
        visual_id: []const u8,
        action_id: []const u8,
        label: []const u8,
        payload_json: ?[]const u8 = null,
    },
};

/// Compiles a complete visual block (or scene root) into one TSP `col` node
/// rooted at `root_node_id`, following Tern's `guides/design.md` minimalist
/// rules: head row + muted summary + direct native controls/tables/charts +
/// crisp native SVG vectors for graphs/canvases (PNG fallback).
///
/// `blob_registrar` must provide:
/// `pub fn registerPng(self: anytype, png_bytes: []const u8) anyerror![64]u8`
/// and optionally:
/// `pub fn registerSvg(self: anytype, svg_bytes: []const u8) anyerror![64]u8`
pub fn compileVisualNode(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    root_node_id: []const u8,
    scene: ?Value,
    opts: CompileOptions,
    blob_registrar: anytype,
) !void {
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    var jw: std.json.Stringify = .{ .writer = &w.writer };

    var id_seq: u32 = 0;

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(root_node_id);
    try jw.objectField("k");
    try jw.write("col");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("gap");
    try jw.write(if (opts.fullscreen) "lg" else "md");
    try jw.objectField("role");
    try jw.write(if (opts.fullscreen) "reirin.visual.screen" else "reirin.visual");
    try jw.endObject();

    try jw.objectField("c");
    try jw.beginArray();

    // Minimalist page head row: title on left, quiet action on right, muted summary below.
    try writeHeadRow(alloc, &jw, opts);

    if (scene) |root_scene| {
        try compileSceneNode(alloc, &jw, root_scene, opts, blob_registrar, &id_seq, 0);
    }

    try jw.endArray();
    try jw.endObject();
    try out.appendSlice(alloc, w.written());
}

fn writeHeadRow(alloc: Allocator, jw: *std.json.Stringify, opts: CompileOptions) !void {
    // Fullscreen screens rely on Tern's native `closable` screen bar for title + close.
    const show_title = !opts.fullscreen and opts.title.len > 0;
    const show_live = !opts.fullscreen and opts.streaming and !opts.closed;
    // Passive visuals already zoom natively (click / Ctrl+T); only interactive inline visuals get a button.
    const show_full = !opts.fullscreen and !std.mem.eql(u8, opts.mode, "passive");

    if (show_title or show_live or show_full) {
        const head_id = try std.fmt.allocPrint(alloc, "{s}.{s}.head", .{ opts.surface_prefix, opts.visual_id });
        defer alloc.free(head_id);

        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(head_id);
        try jw.objectField("k");
        try jw.write("row");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("justify");
        try jw.write(if (show_title) "between" else "end");
        try jw.objectField("align");
        try jw.write("center");
        try jw.objectField("gap");
        try jw.write("md");
        try jw.endObject();

        try jw.objectField("c");
        try jw.beginArray();

        if (show_title) {
            const title_id = try std.fmt.allocPrint(alloc, "{s}.{s}.title", .{ opts.surface_prefix, opts.visual_id });
            defer alloc.free(title_id);
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(title_id);
            try jw.objectField("k");
            try jw.write("text");
            try jw.objectField("p");
            try jw.beginObject();
            try jw.objectField("spans");
            try jw.beginArray();
            try jw.beginObject();
            try jw.objectField("t");
            try jw.write(opts.title);
            try jw.objectField("s");
            try jw.write("title");
            try jw.endObject();
            try jw.endArray();
            try jw.endObject();
            try jw.endObject();
        }

        if (show_live) {
            const live_id = try std.fmt.allocPrint(alloc, "{s}.{s}.live", .{ opts.surface_prefix, opts.visual_id });
            defer alloc.free(live_id);
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(live_id);
            try jw.objectField("k");
            try jw.write("text");
            try jw.objectField("p");
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write("Streaming");
            try jw.objectField("tone");
            try jw.write("accent");
            try jw.endObject();
            try jw.endObject();
        }

        if (show_full) {
            const btn_id = try std.fmt.allocPrint(alloc, "{s}.{s}.full", .{ opts.surface_prefix, opts.visual_id });
            defer alloc.free(btn_id);
            const btn_act = try std.fmt.allocPrint(alloc, "visual:fullscreen:{s}", .{opts.visual_id});
            defer alloc.free(btn_act);

            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(btn_id);
            try jw.objectField("k");
            try jw.write("button");
            try jw.objectField("p");
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write("Full screen");
            try jw.objectField("variant");
            try jw.write("quiet");
            try jw.objectField("size");
            try jw.write("sm");
            try jw.objectField("actions");
            try jw.beginObject();
            try jw.objectField("click");
            try jw.write(btn_act);
            try jw.endObject();
            try jw.endObject();
            try jw.endObject();
        }

        try jw.endArray();
        try jw.endObject();
    }

    if (opts.summary.len > 0 and !std.mem.eql(u8, opts.summary, opts.title)) {
        const sum_id = try std.fmt.allocPrint(alloc, "{s}.{s}.sum", .{ opts.surface_prefix, opts.visual_id });
        defer alloc.free(sum_id);
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(sum_id);
        try jw.objectField("k");
        try jw.write("text");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("text");
        try jw.write(opts.summary);
        try jw.objectField("tone");
        try jw.write("muted");
        try jw.endObject();
        try jw.endObject();
    }
}

fn compileSceneNode(
    alloc: Allocator,
    jw: *std.json.Stringify,
    node: Value,
    opts: CompileOptions,
    blob_registrar: anytype,
    id_seq: *u32,
    depth: u8,
) anyerror!void {
    if (depth > schema.max_depth or node != .object) return;
    const obj = node.object;
    const type_str = getStr(obj, "type") orelse return;
    const kind = std.meta.stringToEnum(schema.NodeType, type_str) orelse return;
    const raw_id = getStr(obj, "id");
    const node_id = try makeNodeId(alloc, opts, raw_id, id_seq);
    defer alloc.free(node_id);

    switch (kind) {
        .stack => try writeStack(alloc, jw, node_id, obj, opts, blob_registrar, id_seq, depth),
        .grid => try writeGrid(alloc, jw, node_id, obj, opts, blob_registrar, id_seq, depth),
        .split => try writeSplit(alloc, jw, node_id, obj, opts, blob_registrar, id_seq, depth),
        .tabs => try writeTabs(alloc, jw, node_id, raw_id orelse "tabs", obj, opts, blob_registrar, id_seq, depth),
        .collapse => try writeCollapse(alloc, jw, node_id, raw_id orelse "collapse", obj, opts, blob_registrar, id_seq, depth),
        .callout => try writeCallout(alloc, jw, node_id, obj),
        .text => try writeTextNode(jw, node_id, obj),
        .math => try writeMathNode(alloc, jw, node_id, obj),
        .progress => try writeProgressNode(alloc, jw, node_id, obj, opts),
        .metric_row => try writeMetricRow(alloc, jw, node_id, obj, opts),
        .kv => try writeKvNode(jw, node_id, obj),
        .table => try writeTableNode(alloc, jw, node_id, raw_id orelse "table", obj, opts),
        .log_view => try writeLogView(alloc, jw, node_id, obj),
        .tree => try writeTreeNode(jw, node_id, obj, opts),
        .code => try writeCodeNode(jw, node_id, obj),
        .diff => try writeDiffNode(jw, node_id, obj),
        .chart => try writeChartNode(alloc, jw, node_id, node, obj, opts, blob_registrar, id_seq),
        .graph => try writeGraphNode(alloc, jw, node_id, raw_id orelse "graph", node, obj, opts, blob_registrar),
        .canvas => try writeVectorImageNode(alloc, jw, node_id, node, obj, opts, blob_registrar),
        .image => try writeImageNode(jw, node_id, obj),
        .controls => try writeControlsNode(alloc, jw, node_id, raw_id orelse "controls", obj, opts, id_seq),
    }
}

fn writeStack(
    alloc: Allocator,
    jw: *std.json.Stringify,
    node_id: []const u8,
    obj: ObjectMap,
    opts: CompileOptions,
    blob_registrar: anytype,
    id_seq: *u32,
    depth: u8,
) anyerror!void {
    const dir = getStr(obj, "direction") orelse "vertical";
    const is_horiz = std.mem.eql(u8, dir, "horizontal");
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write(if (is_horiz) "row" else "col");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("gap");
    try jw.write("md");
    try jw.endObject();
    try jw.objectField("c");
    try jw.beginArray();
    for (getArr(obj, "children")) |child| {
        try compileSceneNode(alloc, jw, child, opts, blob_registrar, id_seq, depth + 1);
    }
    try jw.endArray();
    try jw.endObject();
}

fn writeGrid(
    alloc: Allocator,
    jw: *std.json.Stringify,
    node_id: []const u8,
    obj: ObjectMap,
    opts: CompileOptions,
    blob_registrar: anytype,
    id_seq: *u32,
    depth: u8,
) anyerror!void {
    const children = getArr(obj, "children");
    const cols: usize = @intCast(std.math.clamp(getInt(obj, "columns") orelse 2, 1, 4));
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("col");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("gap");
    try jw.write("md");
    try jw.endObject();
    try jw.objectField("c");
    try jw.beginArray();
    var i: usize = 0;
    var row_idx: usize = 0;
    while (i < children.len) : ({
        i += cols;
        row_idx += 1;
    }) {
        const end = @min(i + cols, children.len);
        const row_id = try std.fmt.allocPrint(alloc, "{s}.r{d}", .{ node_id, row_idx });
        defer alloc.free(row_id);
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(row_id);
        try jw.objectField("k");
        try jw.write("row");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("gap");
        try jw.write("md");
        try jw.endObject();
        try jw.objectField("c");
        try jw.beginArray();
        for (children[i..end]) |child| {
            try compileSceneNode(alloc, jw, child, opts, blob_registrar, id_seq, depth + 1);
        }
        try jw.endArray();
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
}

fn writeSplit(
    alloc: Allocator,
    jw: *std.json.Stringify,
    node_id: []const u8,
    obj: ObjectMap,
    opts: CompileOptions,
    blob_registrar: anytype,
    id_seq: *u32,
    depth: u8,
) anyerror!void {
    const dir = getStr(obj, "direction") orelse "horizontal";
    const is_vert = std.mem.eql(u8, dir, "vertical");
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    if (opts.has_split) {
        try jw.write("split");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("direction");
        try jw.write(if (is_vert) "vertical" else "horizontal");
        if (getNum(obj, "ratio")) |ratio| {
            const clamped = std.math.clamp(ratio, 0.15, 0.85);
            try jw.objectField("sizes");
            try jw.beginArray();
            try jw.write(clamped);
            try jw.write(1.0 - clamped);
            try jw.endArray();
        }
        try jw.endObject();
    } else {
        try jw.write(if (is_vert) "col" else "row");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("gap");
        try jw.write("lg");
        try jw.endObject();
    }
    try jw.objectField("c");
    try jw.beginArray();
    if (obj.get("primary") orelse obj.get("left") orelse obj.get("first")) |first| {
        try compileSceneNode(alloc, jw, first, opts, blob_registrar, id_seq, depth + 1);
    }
    if (obj.get("secondary") orelse obj.get("right") orelse obj.get("second")) |second| {
        try compileSceneNode(alloc, jw, second, opts, blob_registrar, id_seq, depth + 1);
    }
    for (getArr(obj, "children")) |child| {
        try compileSceneNode(alloc, jw, child, opts, blob_registrar, id_seq, depth + 1);
    }
    try jw.endArray();
    try jw.endObject();
}

fn writeTabs(
    alloc: Allocator,
    jw: *std.json.Stringify,
    node_id: []const u8,
    raw_id: []const u8,
    obj: ObjectMap,
    opts: CompileOptions,
    blob_registrar: anytype,
    id_seq: *u32,
    depth: u8,
) anyerror!void {
    const tabs_arr = getArr(obj, "tabs");
    const active_id = getStr(obj, "active") orelse
        if (tabs_arr.len > 0 and tabs_arr[0] == .object) getStr(tabs_arr[0].object, "id") orelse "" else "";

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("col");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("gap");
    try jw.write("sm");
    try jw.endObject();
    try jw.objectField("c");
    try jw.beginArray();

    const strip_id = try std.fmt.allocPrint(alloc, "{s}.{s}.tabs.{s}", .{ opts.surface_prefix, opts.visual_id, raw_id });
    defer alloc.free(strip_id);

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(strip_id);
    try jw.objectField("k");
    try jw.write(if (opts.has_tabs) "tabs" else "row");
    try jw.objectField("p");
    try jw.beginObject();
    if (opts.has_tabs) {
        try jw.objectField("active");
        try jw.write(active_id);
        try jw.objectField("tabs");
        try jw.beginArray();
        for (tabs_arr, 0..) |t, i| {
            if (t != .object) continue;
            var fallback_buf: [16]u8 = undefined;
            const tid = getStr(t.object, "id") orelse std.fmt.bufPrint(&fallback_buf, "t{d}", .{i}) catch "t0";
            const label = getStr(t.object, "label") orelse getStr(t.object, "id") orelse "";
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(tid);
            try jw.objectField("label");
            try jw.write(label);
            try jw.endObject();
        }
        try jw.endArray();
    } else {
        try jw.objectField("gap");
        try jw.write("sm");
    }
    try jw.endObject();
    try jw.endObject();

    // Render only the active tab's body directly underneath.
    var matched = false;
    for (tabs_arr) |t| {
        if (t != .object) continue;
        const tid = getStr(t.object, "id") orelse continue;
        if (std.mem.eql(u8, tid, active_id)) {
            if (t.object.get("child") orelse t.object.get("content")) |child| {
                try compileSceneNode(alloc, jw, child, opts, blob_registrar, id_seq, depth + 1);
                matched = true;
            }
            break;
        }
    }
    if (!matched and tabs_arr.len > 0 and tabs_arr[0] == .object) {
        if (tabs_arr[0].object.get("child") orelse tabs_arr[0].object.get("content")) |child| {
            try compileSceneNode(alloc, jw, child, opts, blob_registrar, id_seq, depth + 1);
        }
    }

    try jw.endArray();
    try jw.endObject();
}

fn writeCollapse(
    alloc: Allocator,
    jw: *std.json.Stringify,
    node_id: []const u8,
    raw_id: []const u8,
    obj: ObjectMap,
    opts: CompileOptions,
    blob_registrar: anytype,
    id_seq: *u32,
    depth: u8,
) anyerror!void {
    _ = node_id;
    const col_id = try std.fmt.allocPrint(alloc, "{s}.{s}.col.{s}", .{ opts.surface_prefix, opts.visual_id, raw_id });
    defer alloc.free(col_id);
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(col_id);
    try jw.objectField("k");
    try jw.write("section");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("head");
    try jw.write(getStr(obj, "title") orelse getStr(obj, "label") orelse "Details");
    try jw.objectField("collapsible");
    try jw.write(true);
    try jw.objectField("collapsed");
    try jw.write(!(getBool(obj, "open") orelse false));
    try jw.endObject();
    try jw.objectField("c");
    try jw.beginArray();
    if (obj.get("content") orelse obj.get("child")) |child| {
        try compileSceneNode(alloc, jw, child, opts, blob_registrar, id_seq, depth + 1);
    }
    for (getArr(obj, "children")) |child| {
        try compileSceneNode(alloc, jw, child, opts, blob_registrar, id_seq, depth + 1);
    }
    try jw.endArray();
    try jw.endObject();
}

fn writeCallout(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const tone = mapTone(getStr(obj, "tone") orelse getStr(obj, "role") orelse "info");
    const text = getStr(obj, "text") orelse getStr(obj, "body") orelse "";
    const title = getStr(obj, "title");
    const is_alert = std.mem.eql(u8, tone, "warning") or std.mem.eql(u8, tone, "error");

    if (!is_alert) {
        // Info / neutral callouts stay quiet: borderless muted markdown.
        const body = if (title) |t| (if (t.len > 0) try std.fmt.allocPrint(alloc, "**{s}**\n\n{s}", .{ t, text }) else null) else null;
        defer if (body) |b| alloc.free(b);
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(node_id);
        try jw.objectField("k");
        try jw.write("md");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("text");
        try jw.write(body orelse text);
        try jw.objectField("tone");
        try jw.write("muted");
        try jw.endObject();
        try jw.endObject();
        return;
    }

    const body_id = try std.fmt.allocPrint(alloc, "{s}.md", .{node_id});
    defer alloc.free(body_id);
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("card");
    try jw.objectField("p");
    try jw.beginObject();
    if (title) |t| {
        try jw.objectField("head");
        try jw.write(t);
    }
    try jw.objectField("tone");
    try jw.write(tone);
    try jw.endObject();
    try jw.objectField("c");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(body_id);
    try jw.objectField("k");
    try jw.write("md");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("text");
    try jw.write(text);
    try jw.endObject();
    try jw.endObject();
    try jw.endArray();
    try jw.endObject();
}

fn writeTextNode(jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const text = getStr(obj, "text") orelse getStr(obj, "content") orelse "";
    const is_mono = getBool(obj, "mono") orelse false;
    const is_md = !is_mono and std.mem.eql(u8, getStr(obj, "format") orelse "markdown", "markdown");
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write(if (is_mono) "code" else if (is_md) "md" else "text");
    try jw.objectField("p");
    try jw.beginObject();
    if (is_mono) {
        try jw.objectField("lang");
        try jw.write("text");
    }
    try jw.objectField("text");
    try jw.write(text);
    if (getStr(obj, "tone") orelse getStr(obj, "role")) |r| {
        try jw.objectField("tone");
        try jw.write(mapTone(r));
    }
    try jw.endObject();
    try jw.endObject();
}

fn writeMathNode(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const latex = getStr(obj, "latex") orelse "";
    const unicode = try visual_math.renderUnicode(alloc, latex);
    defer alloc.free(unicode);
    const label = getStr(obj, "label");
    const body = if (label) |lbl| (if (lbl.len > 0) try std.fmt.allocPrint(alloc, "{s}:  {s}", .{ lbl, unicode }) else null) else null;
    defer if (body) |b| alloc.free(b);

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("text");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("text");
    try jw.write(body orelse unicode);
    try jw.objectField("tone");
    try jw.write(mapTone(getStr(obj, "tone") orelse "accent"));
    try jw.endObject();
    try jw.endObject();
}

fn writeProgressNode(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap, opts: CompileOptions) !void {
    const val = getNum(obj, "value") orelse 0;
    const max_v = @max(getNum(obj, "max") orelse 100, 1e-9);
    const frac = std.math.clamp(val / max_v, 0.0, 1.0);
    const pct: usize = @intFromFloat(@round(frac * 100.0));
    const label = getStr(obj, "label") orelse "";
    const detail_owned = if (getStr(obj, "detail") == null) try std.fmt.allocPrint(alloc, "{d}%", .{pct}) else null;
    defer if (detail_owned) |d| alloc.free(d);
    const detail = getStr(obj, "detail") orelse detail_owned.?;

    if (opts.has_progress) {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(node_id);
        try jw.objectField("k");
        try jw.write("progress");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("value");
        try jw.write(frac);
        if (label.len > 0) {
            try jw.objectField("label");
            try jw.write(label);
        }
        try jw.objectField("detail");
        try jw.write(detail);
        if (getStr(obj, "tone")) |t| {
            try jw.objectField("tone");
            try jw.write(mapTone(t));
        }
        try jw.endObject();
        try jw.endObject();
        return;
    }

    // Crisp Unicode bar fallback when Tern does not advertise native `progress`.
    const total_cells: usize = 20;
    const filled: usize = @intFromFloat(@round(frac * @as(f64, @floatFromInt(total_cells))));
    var bar: std.ArrayList(u8) = .empty;
    defer bar.deinit(alloc);
    if (label.len > 0) {
        try bar.appendSlice(alloc, label);
        try bar.appendSlice(alloc, "  ");
    }
    for (0..filled) |_| try bar.appendSlice(alloc, "█");
    for (filled..total_cells) |_| try bar.appendSlice(alloc, "░");
    try bar.appendSlice(alloc, "  ");
    try bar.appendSlice(alloc, detail);

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("text");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("text");
    try jw.write(bar.items);
    if (getStr(obj, "tone")) |t| {
        try jw.objectField("tone");
        try jw.write(mapTone(t));
    }
    try jw.endObject();
    try jw.endObject();
}

fn writeMetricRow(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap, opts: CompileOptions) !void {
    const items = getArr(obj, "items");
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write(if (opts.has_stats) "stats" else "kv");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("items");
    try jw.beginArray();
    for (items) |item| {
        if (item != .object) continue;
        const label = getStr(item.object, "label") orelse "";
        const val = try valueAsDisplayString(alloc, item.object.get("value"));
        defer alloc.free(val);
        const delta = getStr(item.object, "delta");
        const sub = getStr(item.object, "sublabel") orelse delta;
        const role = getStr(item.object, "role") orelse getStr(item.object, "tone");
        try jw.beginObject();
        if (opts.has_stats) {
            try jw.objectField("label");
            try jw.write(label);
            try jw.objectField("value");
            try jw.write(val);
            if (sub) |s| {
                try jw.objectField("sub");
                try jw.write(s);
            }
            if (role) |r| {
                try jw.objectField("tone");
                try jw.write(mapTone(r));
            }
        } else {
            try jw.objectField("k");
            try jw.write(label);
            try jw.objectField("v");
            try jw.write(val);
        }
        try jw.endObject();
    }
    try jw.endArray();
    if (!opts.has_stats) {
        try jw.objectField("layout");
        try jw.write("inline");
    }
    try jw.endObject();
    try jw.endObject();
}

fn writeKvNode(jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("kv");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("items");
    try jw.beginArray();
    for (getArr(obj, "items")) |item| {
        if (item != .object) continue;
        try jw.beginObject();
        try jw.objectField("k");
        try jw.write(getStr(item.object, "key") orelse getStr(item.object, "label") orelse "");
        try jw.objectField("v");
        try jw.write(getStr(item.object, "value") orelse "");
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    try jw.endObject();
}

fn writeTableNode(
    alloc: Allocator,
    jw: *std.json.Stringify,
    node_id: []const u8,
    raw_id: []const u8,
    obj: ObjectMap,
    opts: CompileOptions,
) !void {
    const tbl_id = try std.fmt.allocPrint(alloc, "{s}.{s}.tbl.{s}", .{ opts.surface_prefix, opts.visual_id, raw_id });
    defer alloc.free(tbl_id);
    const cols = getArr(obj, "columns");
    const rows = getArr(obj, "rows");

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(if (opts.has_table) tbl_id else node_id);
    try jw.objectField("k");
    try jw.write(if (opts.has_table) "table" else "text");
    try jw.objectField("p");
    try jw.beginObject();
    if (opts.has_table) {
        try jw.objectField("selectable");
        try jw.write(true);
        if (getStr(obj, "selected")) |sel| {
            try jw.objectField("selected");
            try jw.write(sel);
        }
        if (obj.get("sort")) |sort_val| if (sort_val == .object) {
            try jw.objectField("sort");
            try jw.beginObject();
            try jw.objectField("col");
            try jw.write(getStr(sort_val.object, "key") orelse getStr(sort_val.object, "col") orelse "");
            try jw.objectField("dir");
            try jw.write(getStr(sort_val.object, "dir") orelse "asc");
            try jw.endObject();
        };

        try jw.objectField("cols");
        try jw.beginArray();
        for (cols, 0..) |c, ci| {
            if (c != .object) continue;
            var fb: [16]u8 = undefined;
            const cid = getStr(c.object, "key") orelse getStr(c.object, "id") orelse std.fmt.bufPrint(&fb, "c{d}", .{ci}) catch "c0";
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(cid);
            try jw.objectField("label");
            try jw.write(getStr(c.object, "label") orelse getStr(c.object, "key") orelse getStr(c.object, "id") orelse "");
            if (getStr(c.object, "align")) |al| {
                if (std.mem.eql(u8, al, "right")) {
                    try jw.objectField("align");
                    try jw.write("end");
                }
            }
            if (getBool(c.object, "sortable") orelse true) {
                try jw.objectField("sortable");
                try jw.write(true);
            }
            if (ci == 0) {
                try jw.objectField("grow");
                try jw.write(1);
            }
            try jw.endObject();
        }
        try jw.endArray();

        try jw.objectField("rows");
        try jw.beginArray();
        for (rows, 0..) |r, ri| {
            var rbuf: [24]u8 = undefined;
            const rid = if (r == .object) getStr(r.object, "id") orelse std.fmt.bufPrint(&rbuf, "r{d}", .{ri}) catch "r0" else std.fmt.bufPrint(&rbuf, "r{d}", .{ri}) catch "r0";
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(rid);
            try jw.objectField("cells");
            try jw.beginObject();
            for (cols, 0..) |c, ci| {
                if (c != .object) continue;
                var fb: [16]u8 = undefined;
                const cid = getStr(c.object, "key") orelse getStr(c.object, "id") orelse std.fmt.bufPrint(&fb, "c{d}", .{ci}) catch "c0";
                const cell_val: ?Value = switch (r) {
                    .object => |ro| ro.get(cid),
                    .array => |ra| if (ci < ra.items.len) ra.items[ci] else null,
                    else => null,
                };
                const cell_str = try valueAsDisplayString(alloc, cell_val);
                defer alloc.free(cell_str);
                try jw.objectField(cid);
                try jw.write(cell_str);
            }
            try jw.endObject();
            try jw.endObject();
        }
        try jw.endArray();
        try jw.objectField("empty");
        try jw.write("No rows");
    } else {
        try jw.objectField("text");
        try jw.write("Table");
    }
    try jw.endObject();
    try jw.endObject();
}

fn writeLogView(alloc: Allocator, jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    const code_id = try std.fmt.allocPrint(alloc, "{s}.log", .{node_id});
    defer alloc.free(code_id);

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);
    for (getArr(obj, "entries"), 0..) |entry, idx| {
        if (idx > 0) try text.append(alloc, '\n');
        switch (entry) {
            .string => |s| try text.appendSlice(alloc, s),
            .object => |eo| {
                if (getStr(eo, "ts")) |ts| {
                    try text.appendSlice(alloc, ts);
                    try text.append(alloc, ' ');
                }
                if (getStr(eo, "level")) |lvl| {
                    try text.append(alloc, '[');
                    try text.appendSlice(alloc, lvl);
                    try text.appendSlice(alloc, "] ");
                }
                try text.appendSlice(alloc, getStr(eo, "message") orelse getStr(eo, "text") orelse "");
            },
            else => {},
        }
    }

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("scroll");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("stick");
    try jw.write("end");
    try jw.objectField("max");
    try jw.beginObject();
    try jw.objectField("h");
    try jw.write("16lines");
    try jw.endObject();
    try jw.endObject();
    try jw.objectField("c");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(code_id);
    try jw.objectField("k");
    try jw.write("code");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("lang");
    try jw.write("text");
    try jw.objectField("text");
    try jw.write(text.items);
    try jw.endObject();
    try jw.endObject();
    try jw.endArray();
    try jw.endObject();
}

fn writeTreeNode(jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap, opts: CompileOptions) !void {
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write(if (opts.has_tree) "tree" else "text");
    try jw.objectField("p");
    try jw.beginObject();
    if (opts.has_tree) {
        try jw.objectField("nodes");
        try jw.beginArray();
        for (getArr(obj, "nodes")) |n| {
            try writeTreeItem(jw, n, 0);
        }
        try jw.endArray();
    } else {
        try jw.objectField("text");
        try jw.write("Tree");
    }
    try jw.endObject();
    try jw.endObject();
}

fn writeTreeItem(jw: *std.json.Stringify, item: Value, depth: u8) anyerror!void {
    if (depth > 16 or item != .object) return;
    try jw.beginObject();
    if (getStr(item.object, "id")) |id| {
        try jw.objectField("id");
        try jw.write(id);
    }
    try jw.objectField("label");
    try jw.write(getStr(item.object, "label") orelse "");
    if (getStr(item.object, "detail") orelse getStr(item.object, "meta")) |d| {
        try jw.objectField("detail");
        try jw.write(d);
    }
    if (getStr(item.object, "role")) |r| {
        try jw.objectField("tone");
        try jw.write(mapTone(r));
    }
    const kids = getArr(item.object, "children");
    if (kids.len > 0) {
        try jw.objectField("children");
        try jw.beginArray();
        for (kids) |kid| try writeTreeItem(jw, kid, depth + 1);
        try jw.endArray();
    }
    try jw.endObject();
}

fn writeCodeNode(jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("code");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("lang");
    try jw.write(getStr(obj, "language") orelse getStr(obj, "lang") orelse "text");
    try jw.objectField("text");
    try jw.write(getStr(obj, "content") orelse getStr(obj, "code") orelse getStr(obj, "text") orelse "");
    try jw.endObject();
    try jw.endObject();
}

fn writeDiffNode(jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("diff");
    try jw.objectField("p");
    try jw.beginObject();
    if (getStr(obj, "path")) |p| {
        try jw.objectField("path");
        try jw.write(p);
    }
    try jw.objectField("text");
    try jw.write(getStr(obj, "patch") orelse getStr(obj, "diff") orelse getStr(obj, "text") orelse "");
    try jw.endObject();
    try jw.endObject();
}

fn writeChartNode(
    alloc: Allocator,
    jw: *std.json.Stringify,
    node_id: []const u8,
    node: Value,
    obj: ObjectMap,
    opts: CompileOptions,
    blob_registrar: anytype,
    id_seq: *u32,
) !void {
    const kind = getStr(obj, "kind") orelse "bar";
    // Scatter and timeline (or terminals without native chart) use our 2x SSAA soft rasterizer.
    if (!opts.has_chart or std.mem.eql(u8, kind, "scatter") or std.mem.eql(u8, kind, "timeline")) {
        try writeRasterImageNode(alloc, jw, node_id, node, obj, opts, blob_registrar);
        return;
    }

    const tern_kind: []const u8 = if (std.mem.eql(u8, kind, "bar"))
        "bars"
    else if (std.mem.eql(u8, kind, "line"))
        "line"
    else if (std.mem.eql(u8, kind, "area"))
        "area"
    else if (std.mem.eql(u8, kind, "heatmap"))
        "heatmap"
    else
        "bars";

    const series_arr = getArr(obj, "series");
    const title = getStr(obj, "title");

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("chart");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("kind");
    try jw.write(tern_kind);
    try jw.objectField("size");
    try jw.write(if (opts.fullscreen) "lg" else "md");
    if (title) |t| {
        // The visual head row / summary already shows matching copy.
        if (!std.mem.eql(u8, t, opts.title) and !std.mem.eql(u8, t, opts.summary)) {
            try jw.objectField("summary");
            try jw.write(t);
        }
    }
    if (getStr(obj, "unit")) |u| {
        try jw.objectField("unit");
        try jw.write(u);
    }

    if (std.mem.eql(u8, tern_kind, "bars")) {
        try jw.objectField("series");
        try jw.beginArray();
        if (series_arr.len > 0 and series_arr[0] == .object) {
            for (getArr(series_arr[0].object, "points")) |pt| {
                if (pt != .object) continue;
                try jw.beginObject();
                try jw.objectField("value");
                try jw.write(getNum(pt.object, "y") orelse getNum(pt.object, "value") orelse 0);
                if (pt.object.get("x")) |xv| {
                    const xs = try valueAsDisplayString(alloc, xv);
                    defer alloc.free(xs);
                    try jw.objectField("label");
                    try jw.write(xs);
                } else if (getStr(pt.object, "label")) |lbl| {
                    try jw.objectField("label");
                    try jw.write(lbl);
                }
                if (getStr(pt.object, "role")) |r| {
                    try jw.objectField("tone");
                    try jw.write(mapTone(r));
                }
                try jw.endObject();
            }
        }
        try jw.endArray();
    } else if (std.mem.eql(u8, tern_kind, "line") or std.mem.eql(u8, tern_kind, "area")) {
        // Emit labels from the first series.
        if (series_arr.len > 0 and series_arr[0] == .object) {
            const pts = getArr(series_arr[0].object, "points");
            if (pts.len > 0) {
                try jw.objectField("labels");
                try jw.beginArray();
                for (pts) |pt| {
                    if (pt == .object) {
                        const xs = try valueAsDisplayString(alloc, pt.object.get("x") orelse pt.object.get("label"));
                        defer alloc.free(xs);
                        try jw.write(xs);
                    } else {
                        try jw.write("");
                    }
                }
                try jw.endArray();
            }
        }
        try jw.objectField("series");
        try jw.beginArray();
        if (series_arr.len == 1 and series_arr[0] == .object) {
            for (getArr(series_arr[0].object, "points")) |pt| {
                if (pt == .object) {
                    try jw.write(getNum(pt.object, "y") orelse getNum(pt.object, "value") orelse 0);
                }
            }
        } else {
            for (series_arr) |s| {
                if (s != .object) continue;
                try jw.beginObject();
                if (getStr(s.object, "name") orelse getStr(s.object, "label")) |nm| {
                    try jw.objectField("label");
                    try jw.write(nm);
                }
                if (getStr(s.object, "role")) |r| {
                    try jw.objectField("token");
                    try jw.write(mapTone(r));
                }
                try jw.objectField("values");
                try jw.beginArray();
                for (getArr(s.object, "points")) |pt| {
                    if (pt == .object) {
                        try jw.write(getNum(pt.object, "y") orelse getNum(pt.object, "value") orelse 0);
                    }
                }
                try jw.endArray();
                try jw.endObject();
            }
        }
        try jw.endArray();
    } else if (std.mem.eql(u8, tern_kind, "heatmap")) {
        // Normalize heatmap points into rows of 0..1 intensity.
        try jw.objectField("cells");
        try jw.beginArray();
        var max_v: f64 = 1.0;
        for (series_arr) |s| {
            if (s != .object) continue;
            for (getArr(s.object, "points")) |pt| {
                if (pt == .object) {
                    const v = getNum(pt.object, "v") orelse getNum(pt.object, "y") orelse 0;
                    if (v > max_v) max_v = v;
                }
            }
        }
        for (series_arr) |s| {
            if (s != .object) continue;
            try jw.beginArray();
            for (getArr(s.object, "points")) |pt| {
                const v = if (pt == .object) (getNum(pt.object, "v") orelse getNum(pt.object, "y") orelse 0) else 0;
                try jw.write(std.math.clamp(v / max_v, 0.0, 1.0));
            }
            try jw.endArray();
        }
        try jw.endArray();
    }
    try jw.endObject();
    try jw.endObject();
    _ = id_seq;
}

fn writeGraphNode(
    alloc: Allocator,
    jw: *std.json.Stringify,
    node_id: []const u8,
    raw_id: []const u8,
    node: Value,
    obj: ObjectMap,
    opts: CompileOptions,
    blob_registrar: anytype,
) !void {
    const img_id = try std.fmt.allocPrint(alloc, "{s}.img", .{node_id});
    defer alloc.free(img_id);
    const pills_id = try std.fmt.allocPrint(alloc, "{s}.nodes", .{node_id});
    defer alloc.free(pills_id);

    const nodes = getArr(obj, "nodes");
    const selected_id = getStr(obj, "selected") orelse "";

    // Node selector buttons only when the graph explicitly declares a select action.
    const has_select_action = if (obj.get("select_action")) |sa| sa == .object and sa.object.count() > 0 else false;
    const show_pills = has_select_action and nodes.len > 0 and nodes.len <= 12;

    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("col");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("gap");
    try jw.write("sm");
    try jw.endObject();
    try jw.objectField("c");
    try jw.beginArray();

    // Empty graphs render nothing rather than a blank picture.
    if (nodes.len > 0) try writeVectorImageNode(alloc, jw, img_id, node, obj, opts, blob_registrar);

    // Interactive node selector pills only when the visual accepts user interaction.
    if (show_pills) {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(pills_id);
        try jw.objectField("k");
        try jw.write("row");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("gap");
        try jw.write("xs");
        try jw.endObject();
        try jw.objectField("c");
        try jw.beginArray();
        for (nodes) |n| {
            if (n != .object) continue;
            const nid = getStr(n.object, "id") orelse continue;
            const raw_label = getStr(n.object, "label") orelse nid;
            const first_line = if (std.mem.indexOfScalar(u8, raw_label, '\n')) |nl| raw_label[0..nl] else raw_label;
            const label = std.mem.trim(u8, first_line, " \t\r");
            const pill_id = try std.fmt.allocPrint(alloc, "{s}.{s}.gn.{s}.{s}", .{ opts.surface_prefix, opts.visual_id, raw_id, nid });
            defer alloc.free(pill_id);
            const act = try std.fmt.allocPrint(alloc, "vg:{s}:{s}:{s}", .{ opts.visual_id, raw_id, nid });
            defer alloc.free(act);

            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(pill_id);
            try jw.objectField("k");
            try jw.write("button");
            try jw.objectField("p");
            try jw.beginObject();
            try jw.objectField("text");
            try jw.write(if (label.len > 0) label else nid);
            try jw.objectField("variant");
            try jw.write("quiet");
            try jw.objectField("size");
            try jw.write("sm");
            if (std.mem.eql(u8, nid, selected_id) or (getBool(n.object, "selected") orelse false)) {
                try jw.objectField("on");
                try jw.write(true);
            }
            try jw.objectField("actions");
            try jw.beginObject();
            try jw.objectField("click");
            try jw.write(act);
            try jw.endObject();
            try jw.endObject();
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();
    }

    try jw.endArray();
    try jw.endObject();
}

/// Renders `graph` / `canvas` as native Tern vector SVG (`image/svg+xml`) so
/// Chinese/English typography, Bezier curves, and click-to-zoom stay crisp at
/// any DPI; falls back to PNG rasterization if SVG rendering is unavailable.
fn writeVectorImageNode(
    alloc: Allocator,
    jw: *std.json.Stringify,
    node_id: []const u8,
    node: Value,
    obj: ObjectMap,
    opts: CompileOptions,
    blob_registrar: anytype,
) !void {
    const RegType = switch (@typeInfo(@TypeOf(blob_registrar))) {
        .pointer => |p| p.child,
        else => @TypeOf(blob_registrar),
    };
    if (comptime @hasDecl(RegType, "registerSvg")) {
        const graph_title = getStr(obj, "title") orelse "";
        const omit_title = graph_title.len > 0 and
            (std.mem.eql(u8, graph_title, opts.title) or std.mem.eql(u8, graph_title, opts.summary));
        if (svg.renderNode(alloc, node, .{ .theme = if (opts.dark) .dark else .light, .omit_title = omit_title })) |rendered| {
            defer rendered.deinit(alloc);
            const blob_id = try blob_registrar.registerSvg(rendered.bytes);
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(node_id);
            try jw.objectField("k");
            try jw.write("image");
            try jw.objectField("p");
            try jw.beginObject();
            try jw.objectField("blob");
            try jw.write(&blob_id);
            try jw.objectField("w");
            try jw.write(rendered.width);
            try jw.objectField("h");
            try jw.write(rendered.height);
            if (getStr(obj, "title")) |t| {
                try jw.objectField("alt");
                try jw.write(t);
            } else if (opts.title.len > 0) {
                try jw.objectField("alt");
                try jw.write(opts.title);
            }
            try jw.endObject();
            try jw.endObject();
            return;
        } else |_| {}
    }
    try writeRasterImageNode(alloc, jw, node_id, node, obj, opts, blob_registrar);
}

fn writeRasterImageNode(
    alloc: Allocator,
    jw: *std.json.Stringify,
    node_id: []const u8,
    node: Value,
    obj: ObjectMap,
    opts: CompileOptions,
    blob_registrar: anytype,
) !void {
    const width: u32 = if (opts.fullscreen) @max(opts.raster_width, 920) else opts.raster_width;
    const height: u32 = if (opts.fullscreen) @max(opts.raster_height, 440) else opts.raster_height;
    const theme: raster.Theme = if (opts.dark) .dark else .light;

    const png = raster.rasterize(alloc, node, width, height, theme, .png, 1) catch {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(node_id);
        try jw.objectField("k");
        try jw.write("text");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("text");
        try jw.write(getStr(obj, "title") orelse "Visual graphic");
        try jw.endObject();
        try jw.endObject();
        return;
    };
    defer alloc.free(png);

    const blob_id = try blob_registrar.registerPng(png);
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("image");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("blob");
    try jw.write(&blob_id);
    try jw.objectField("w");
    try jw.write(width);
    try jw.objectField("h");
    try jw.write(height);
    if (getStr(obj, "title")) |t| {
        try jw.objectField("alt");
        try jw.write(t);
    }
    try jw.endObject();
    try jw.endObject();
}

fn writeImageNode(jw: *std.json.Stringify, node_id: []const u8, obj: ObjectMap) !void {
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    if (getStr(obj, "blob_id") orelse getStr(obj, "blob")) |blob| {
        try jw.objectField("k");
        try jw.write("image");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("blob");
        try jw.write(blob);
        // Reserve fixed dimensions/aspect ratio upfront to avoid layout shift while loading.
        const raw_w = getNum(obj, "width");
        const raw_h = getNum(obj, "height");
        const ar = getNum(obj, "aspect_ratio");
        const eff_w: f64 = raw_w orelse if (raw_h != null and ar != null and ar.? > 0) raw_h.? * ar.? else 640.0;
        const eff_h: f64 = raw_h orelse if (ar != null and ar.? > 0) eff_w / ar.? else 360.0;
        if (raw_w != null or raw_h != null or ar != null) {
            try jw.objectField("w");
            try jw.write(@as(u32, @intFromFloat(std.math.clamp(@round(eff_w), 16, 4096))));
            try jw.objectField("h");
            try jw.write(@as(u32, @intFromFloat(std.math.clamp(@round(eff_h), 16, 4096))));
        }
        if (getStr(obj, "caption") orelse getStr(obj, "alt")) |alt| {
            try jw.objectField("alt");
            try jw.write(alt);
        }
        try jw.endObject();
    } else {
        try jw.objectField("k");
        try jw.write("text");
        try jw.objectField("p");
        try jw.beginObject();
        try jw.objectField("text");
        try jw.write(getStr(obj, "caption") orelse getStr(obj, "alt") orelse "Image");
        try jw.endObject();
    }
    try jw.endObject();
}

fn writeControlsNode(
    alloc: Allocator,
    jw: *std.json.Stringify,
    node_id: []const u8,
    raw_id: []const u8,
    obj: ObjectMap,
    opts: CompileOptions,
    id_seq: *u32,
) !void {
    _ = raw_id;
    const controls = if (obj.get("items")) |v| (if (v == .array) v.array.items else &[_]Value{}) else getArr(obj, "controls");
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(node_id);
    try jw.objectField("k");
    try jw.write("row");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("gap");
    try jw.write("md");
    try jw.objectField("align");
    try jw.write("center");
    try jw.endObject();
    try jw.objectField("c");
    try jw.beginArray();

    for (controls, 0..) |ctrl, idx| {
        if (ctrl != .object) continue;
        const cobj = ctrl.object;
        const kind_str = getStr(cobj, "kind") orelse "button";
        const kind = std.meta.stringToEnum(schema.ControlKind, kind_str) orelse .button;
        var fb: [16]u8 = undefined;
        const cid = getStr(cobj, "id") orelse std.fmt.bufPrint(&fb, "c{d}", .{idx}) catch "c0";
        const label = getStr(cobj, "label") orelse getStr(cobj, "id") orelse "";
        const ctl_node_id = try std.fmt.allocPrint(alloc, "{s}.{s}.ctl.{s}", .{ opts.surface_prefix, opts.visual_id, cid });
        defer alloc.free(ctl_node_id);

        switch (kind) {
            .button => {
                const action_obj = if (cobj.get("action")) |a| if (a == .object) a.object else null else null;
                const is_submit = if (action_obj) |ao| std.mem.eql(u8, getStr(ao, "kind") orelse "", "submit") else false;
                const action_id = if (action_obj) |ao|
                    (if (is_submit)
                        getStr(ao, "action_id") orelse getStr(ao, "id") orelse cid
                    else
                        getStr(ao, "event") orelse getStr(ao, "action_id") orelse getStr(ao, "id") orelse cid)
                else
                    cid;
                const act = try std.fmt.allocPrint(alloc, "vc:{s}:{s}:{s}:{s}", .{
                    opts.visual_id,
                    cid,
                    action_id,
                    if (is_submit) "submit" else "dispatch",
                });
                defer alloc.free(act);

                try jw.beginObject();
                try jw.objectField("id");
                try jw.write(ctl_node_id);
                try jw.objectField("k");
                try jw.write("button");
                try jw.objectField("p");
                try jw.beginObject();
                try jw.objectField("text");
                try jw.write(label);
                try jw.objectField("variant");
                try jw.write(if (is_submit) "primary" else "default");
                try jw.objectField("size");
                try jw.write("sm");
                try jw.objectField("actions");
                try jw.beginObject();
                try jw.objectField("click");
                try jw.write(act);
                try jw.endObject();
                try jw.endObject();
                try jw.endObject();
            },
            .toggle, .checkbox => {
                const val = getBool(cobj, "value") orelse false;
                try jw.beginObject();
                try jw.objectField("id");
                try jw.write(ctl_node_id);
                try jw.objectField("k");
                try jw.write(if (opts.has_switch) "switch" else "button");
                try jw.objectField("p");
                try jw.beginObject();
                if (opts.has_switch) {
                    try jw.objectField("label");
                    try jw.write(label);
                    try jw.objectField("value");
                    try jw.write(val);
                    try jw.objectField("variant");
                    try jw.write("compact");
                } else {
                    try jw.objectField("text");
                    try jw.write(label);
                    try jw.objectField("on");
                    try jw.write(val);
                }
                try jw.endObject();
                try jw.endObject();
            },
            .slider => {
                const field_id = try std.fmt.allocPrint(alloc, "{s}.f", .{ctl_node_id});
                defer alloc.free(field_id);
                try jw.beginObject();
                try jw.objectField("id");
                try jw.write(field_id);
                try jw.objectField("k");
                try jw.write("field");
                try jw.objectField("p");
                try jw.beginObject();
                try jw.objectField("label");
                try jw.write(label);
                try jw.endObject();
                try jw.objectField("c");
                try jw.beginArray();
                try jw.beginObject();
                try jw.objectField("id");
                try jw.write(ctl_node_id);
                try jw.objectField("k");
                try jw.write(if (opts.has_slider) "slider" else "text");
                try jw.objectField("p");
                try jw.beginObject();
                if (opts.has_slider) {
                    try jw.objectField("min");
                    try jw.write(getNum(cobj, "min") orelse 0);
                    try jw.objectField("max");
                    try jw.write(getNum(cobj, "max") orelse 100);
                    if (getNum(cobj, "step")) |st| {
                        try jw.objectField("step");
                        try jw.write(st);
                    }
                    try jw.objectField("value");
                    try jw.write(getNum(cobj, "value") orelse 0);
                } else {
                    try jw.objectField("text");
                    try jw.write(label);
                }
                try jw.endObject();
                try jw.endObject();
                try jw.endArray();
                try jw.endObject();
            },
            .select, .radio => {
                const val = getStr(cobj, "value") orelse "";
                try jw.beginObject();
                try jw.objectField("id");
                try jw.write(ctl_node_id);
                try jw.objectField("k");
                try jw.write(if (opts.has_select) "select" else "text");
                try jw.objectField("p");
                try jw.beginObject();
                if (opts.has_select) {
                    try jw.objectField("value");
                    try jw.write(val);
                    try jw.objectField("placeholder");
                    try jw.write(label);
                    try jw.objectField("options");
                    try jw.beginArray();
                    for (getArr(cobj, "options")) |opt| {
                        try jw.beginObject();
                        switch (opt) {
                            .string => |s| {
                                try jw.objectField("value");
                                try jw.write(s);
                                try jw.objectField("label");
                                try jw.write(s);
                            },
                            .object => |oo| {
                                const ov = getStr(oo, "value") orelse getStr(oo, "id") orelse "";
                                try jw.objectField("value");
                                try jw.write(ov);
                                try jw.objectField("label");
                                try jw.write(getStr(oo, "label") orelse ov);
                            },
                            else => {},
                        }
                        try jw.endObject();
                    }
                    try jw.endArray();
                } else {
                    try jw.objectField("text");
                    try jw.write(val);
                }
                try jw.endObject();
                try jw.endObject();
            },
            .text_input => {
                const text = getStr(cobj, "value") orelse "";
                try jw.beginObject();
                try jw.objectField("id");
                try jw.write(ctl_node_id);
                try jw.objectField("k");
                try jw.write("input");
                try jw.objectField("p");
                try jw.beginObject();
                try jw.objectField("text");
                try jw.write(text);
                try jw.objectField("placeholder");
                try jw.write(getStr(cobj, "placeholder") orelse label);
                try jw.endObject();
                try jw.endObject();
            },
            .stepper => {
                const field_id = try std.fmt.allocPrint(alloc, "{s}.f", .{ctl_node_id});
                defer alloc.free(field_id);
                const dec_id = try std.fmt.allocPrint(alloc, "{s}.dec", .{ctl_node_id});
                defer alloc.free(dec_id);
                const val_id = try std.fmt.allocPrint(alloc, "{s}.val", .{ctl_node_id});
                defer alloc.free(val_id);
                const inc_id = try std.fmt.allocPrint(alloc, "{s}.inc", .{ctl_node_id});
                defer alloc.free(inc_id);
                const dec_act = try std.fmt.allocPrint(alloc, "vc:{s}:{s}:step_dec:dispatch", .{ opts.visual_id, cid });
                defer alloc.free(dec_act);
                const inc_act = try std.fmt.allocPrint(alloc, "vc:{s}:{s}:step_inc:dispatch", .{ opts.visual_id, cid });
                defer alloc.free(inc_act);
                const val_str = try valueAsDisplayString(alloc, cobj.get("step") orelse cobj.get("value"));
                defer alloc.free(val_str);
                const can_play = getBool(cobj, "can_play") orelse false;
                const playing = getBool(cobj, "playing") orelse false;

                const has_label = label.len > 0;
                if (has_label) {
                    try jw.beginObject();
                    try jw.objectField("id");
                    try jw.write(field_id);
                    try jw.objectField("k");
                    try jw.write("field");
                    try jw.objectField("p");
                    try jw.beginObject();
                    try jw.objectField("label");
                    try jw.write(label);
                    try jw.endObject();
                    try jw.objectField("c");
                    try jw.beginArray();
                }

                try jw.beginObject();
                try jw.objectField("id");
                try jw.write(ctl_node_id);
                try jw.objectField("k");
                try jw.write("row");
                try jw.objectField("p");
                try jw.beginObject();
                try jw.objectField("gap");
                try jw.write("xs");
                try jw.objectField("align");
                try jw.write("center");
                try jw.endObject();
                try jw.objectField("c");
                try jw.beginArray();

                try writeSmallButton(jw, dec_id, "-", dec_act);
                try jw.beginObject();
                try jw.objectField("id");
                try jw.write(val_id);
                try jw.objectField("k");
                try jw.write("text");
                try jw.objectField("p");
                try jw.beginObject();
                try jw.objectField("text");
                try jw.write(val_str);
                try jw.endObject();
                try jw.endObject();
                try writeSmallButton(jw, inc_id, "+", inc_act);
                if (can_play) {
                    const play_id = try std.fmt.allocPrint(alloc, "{s}.play", .{ctl_node_id});
                    defer alloc.free(play_id);
                    const play_act = try std.fmt.allocPrint(alloc, "vc:{s}:{s}:{s}:dispatch", .{ opts.visual_id, cid, if (playing) "pause" else "play" });
                    defer alloc.free(play_act);
                    try writeSmallButton(jw, play_id, if (playing) "Pause" else "Play", play_act);
                }

                try jw.endArray();
                try jw.endObject();

                if (has_label) {
                    try jw.endArray();
                    try jw.endObject();
                }
            },
        }
    }

    try jw.endArray();
    try jw.endObject();
    _ = id_seq;
}

fn writeSmallButton(jw: *std.json.Stringify, id: []const u8, label: []const u8, act: []const u8) !void {
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(id);
    try jw.objectField("k");
    try jw.write("button");
    try jw.objectField("p");
    try jw.beginObject();
    try jw.objectField("text");
    try jw.write(label);
    try jw.objectField("size");
    try jw.write("sm");
    try jw.objectField("actions");
    try jw.beginObject();
    try jw.objectField("click");
    try jw.write(act);
    try jw.endObject();
    try jw.endObject();
    try jw.endObject();
}

/// Decodes a Tern TSP pointer/control event (`action`, `change`, `select`,
/// `activate`) back into a Reirin visual event when it targets a compiled
/// visual node.
pub fn decodeTspEvent(
    ev_kind: []const u8,
    node_id: []const u8,
    act: ?[]const u8,
    item: ?[]const u8,
    value_json: ?[]const u8,
) ?VisualEvent {
    // 1. Explicit action strings from buttons / graph node pills.
    if (std.mem.eql(u8, ev_kind, "action")) {
        if (act) |a| {
            if (std.mem.startsWith(u8, a, "visual:fullscreen:")) {
                return .{ .open_fullscreen = .{ .visual_id = a["visual:fullscreen:".len..] } };
            }
            if (std.mem.startsWith(u8, a, "vc:")) {
                // vc:<visual_id>:<ctrl_id>:<action_id>:<submit|dispatch>
                // Split mode from the right so colons inside action_id never misparse.
                const body = a["vc:".len..];
                const c1 = std.mem.indexOfScalar(u8, body, ':') orelse return null;
                const vid = body[0..c1];
                const after_vid = body[c1 + 1 ..];
                const c2 = std.mem.indexOfScalar(u8, after_vid, ':');
                const cid = if (c2) |idx| after_vid[0..idx] else after_vid;
                const rest = if (c2) |idx| after_vid[idx + 1 ..] else "";
                var action_id: []const u8 = cid;
                var mode: []const u8 = "dispatch";
                if (rest.len > 0) {
                    if (std.mem.lastIndexOfScalar(u8, rest, ':')) |last_c| {
                        const tail = rest[last_c + 1 ..];
                        if (std.mem.eql(u8, tail, "submit") or std.mem.eql(u8, tail, "dispatch")) {
                            action_id = rest[0..last_c];
                            mode = tail;
                        } else {
                            action_id = rest;
                        }
                    } else {
                        action_id = rest;
                    }
                }
                if (std.mem.eql(u8, mode, "submit")) {
                    return .{ .submit = .{
                        .visual_id = vid,
                        .action_id = action_id,
                        .label = action_id,
                        .payload_json = value_json,
                    } };
                }
                return .{ .dispatch = .{
                    .visual_id = vid,
                    .event_kind = action_id,
                    .control_id = cid,
                    .value_json = value_json,
                } };
            }
            if (std.mem.startsWith(u8, a, "vg:")) {
                // vg:<visual_id>:<graph_id>:<node_id>
                var it = std.mem.splitScalar(u8, a["vg:".len..], ':');
                const vid = it.next() orelse return null;
                const gid = it.next() orelse return null;
                const gnid = it.next() orelse return null;
                return .{ .dispatch = .{
                    .visual_id = vid,
                    .event_kind = "select_node",
                    .control_id = gid,
                    .value_json = gnid,
                } };
            }
        }
    }

    // 2. Native control/table/tabs node ids: `<prefix>.<vid>.<kind>.<cid>`
    var parts = std.mem.splitScalar(u8, node_id, '.');
    const prefix = parts.next() orelse return null;
    if (!std.mem.eql(u8, prefix, "v") and !std.mem.eql(u8, prefix, "sv")) return null;
    const vid = parts.next() orelse return null;
    const tag = parts.next() orelse return null;
    const cid = parts.rest();
    if (cid.len == 0) return null;

    if (std.mem.eql(u8, tag, "ctl") and std.mem.eql(u8, ev_kind, "change")) {
        return .{ .dispatch = .{
            .visual_id = vid,
            .event_kind = "change",
            .control_id = cid,
            .value_json = value_json,
        } };
    }
    if (std.mem.eql(u8, tag, "tabs") and std.mem.eql(u8, ev_kind, "select")) {
        return .{ .dispatch = .{
            .visual_id = vid,
            .event_kind = "tab_select",
            .control_id = cid,
            .value_json = item,
        } };
    }
    if (std.mem.eql(u8, tag, "col") and std.mem.eql(u8, ev_kind, "toggle")) {
        return .{ .dispatch = .{
            .visual_id = vid,
            .event_kind = "collapse_toggle",
            .control_id = cid,
            .value_json = value_json,
        } };
    }
    if (std.mem.eql(u8, tag, "tbl")) {
        if (std.mem.eql(u8, ev_kind, "action") and std.mem.eql(u8, act orelse "", "sort")) {
            return .{ .dispatch = .{
                .visual_id = vid,
                .event_kind = "sort",
                .control_id = cid,
                .value_json = value_json,
            } };
        }
        if (std.mem.eql(u8, ev_kind, "select") or std.mem.eql(u8, ev_kind, "activate")) {
            return .{ .dispatch = .{
                .visual_id = vid,
                .event_kind = ev_kind,
                .control_id = cid,
                .value_json = item,
            } };
        }
    }
    return null;
}

fn makeNodeId(alloc: Allocator, opts: CompileOptions, raw_id: ?[]const u8, id_seq: *u32) ![]u8 {
    id_seq.* += 1;
    if (raw_id) |rid| {
        if (rid.len > 0) return std.fmt.allocPrint(alloc, "{s}.{s}.n.{s}", .{ opts.surface_prefix, opts.visual_id, rid });
    }
    return std.fmt.allocPrint(alloc, "{s}.{s}.n{d}", .{ opts.surface_prefix, opts.visual_id, id_seq.* });
}

fn mapTone(role: []const u8) []const u8 {
    if (std.mem.eql(u8, role, "good") or std.mem.eql(u8, role, "success")) return "success";
    if (std.mem.eql(u8, role, "warn") or std.mem.eql(u8, role, "warning")) return "warning";
    if (std.mem.eql(u8, role, "bad") or std.mem.eql(u8, role, "error")) return "error";
    if (std.mem.eql(u8, role, "accent") or std.mem.eql(u8, role, "primary")) return "accent";
    if (std.mem.eql(u8, role, "info")) return "info";
    if (std.mem.eql(u8, role, "muted") or std.mem.eql(u8, role, "secondary")) return "muted";
    return "neutral";
}

fn getStr(obj: ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn getBool(obj: ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

fn getInt(obj: ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

fn getNum(obj: ObjectMap, key: []const u8) ?f64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .float => |f| f,
        .integer => |n| @floatFromInt(n),
        else => null,
    };
}

fn getArr(obj: ObjectMap, key: []const u8) []const Value {
    const v = obj.get(key) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

fn valueAsDisplayString(alloc: Allocator, maybe_val: ?Value) ![]u8 {
    const v = maybe_val orelse return alloc.dupe(u8, "");
    return switch (v) {
        .string => |s| alloc.dupe(u8, s),
        .integer => |n| std.fmt.allocPrint(alloc, "{d}", .{n}),
        .float => |f| std.fmt.allocPrint(alloc, "{d:.2}", .{f}),
        .bool => |b| alloc.dupe(u8, if (b) "true" else "false"),
        .null => alloc.dupe(u8, ""),
        else => alloc.dupe(u8, ""),
    };
}

test "compileVisualNode translates rich multi-widget Scene IR into native TSP nodes and 2x SSAA PNG blobs" {
    const scene_json =
        \\{
        \\  "type": "stack",
        \\  "id": "root",
        \\  "direction": "vertical",
        \\  "children": [
        \\    {"type": "metric_row", "id": "m1", "items": [{"label": "Throughput", "value": "14.2k/s", "delta": "+18%", "role": "accent"}, {"label": "Error Rate", "value": "0.02%", "role": "good"}]},
        \\    {"type": "graph", "id": "g1", "title": "Runtime Pipeline", "layout": "layered", "nodes": [{"id": "c", "label": "Client"}, {"id": "d", "label": "Daemon", "selected": true}], "edges": [{"from": "c", "to": "d", "label": "dispatch"}]},
        \\    {"type": "chart", "id": "ch1", "kind": "bar", "title": "Latency", "series": [{"name": "ms", "points": [{"x": "query", "y": 0.9}, {"x": "raster", "y": 4.8}]}]},
        \\    {"type": "table", "id": "tb1", "columns": [{"key": "svc", "label": "Service"}, {"key": "p95", "label": "P95", "align": "right"}], "rows": [{"id": "r1", "svc": "daemon", "p95": "1.4 ms"}]},
        \\    {"type": "controls", "id": "ctls", "controls": [
        \\      {"id": "live", "kind": "toggle", "label": "Live trace", "value": true},
        \\      {"id": "win", "kind": "slider", "label": "Window", "min": 1, "max": 60, "value": 15},
        \\      {"id": "apply", "kind": "button", "label": "Apply", "action": {"kind": "submit", "action_id": "apply_cfg"}}
        \\    ]}
        \\  ]
        \\}
    ;

    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, scene_json, .{});
    defer parsed.deinit();

    const StubRegistrar = struct {
        png_count: usize = 0,
        svg_count: usize = 0,
        last_len: usize = 0,
        pub fn registerPng(self: *@This(), png_bytes: []const u8) ![64]u8 {
            self.png_count += 1;
            self.last_len = png_bytes.len;
            return protocol.BlobStore.sha256Hex(png_bytes);
        }
        pub fn registerSvg(self: *@This(), svg_bytes: []const u8) ![64]u8 {
            self.svg_count += 1;
            self.last_len = svg_bytes.len;
            return protocol.BlobStore.sha256Hex(svg_bytes);
        }
    };
    var reg: StubRegistrar = .{};

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try compileVisualNode(std.testing.allocator, &out, "b5", parsed.value, .{
        .visual_id = "vis1",
        .title = "Runtime Observability",
        .summary = "4 metrics, pipeline, chart",
        .mode = "interactive",
        .dark = true,
    }, &reg);

    // Graph was rendered to native Tern SVG vector bytes.
    try std.testing.expectEqual(@as(usize, 1), reg.svg_count);
    try std.testing.expectEqual(@as(usize, 0), reg.png_count);
    try std.testing.expect(reg.last_len > 128);

    // Output is valid JSON containing native stats, image, chart, table, switch, slider, button.
    var check = try std.json.parseFromSlice(Value, std.testing.allocator, out.items, .{});
    defer check.deinit();
    try std.testing.expect(std.mem.find(u8, out.items, "\"k\":\"stats\"") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"k\":\"image\"") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"k\":\"chart\"") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"k\":\"table\"") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"k\":\"switch\"") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"k\":\"slider\"") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"variant\":\"primary\"") != null);
    // Native Tern click-to-zoom must not be overridden with a custom click action.
    try std.testing.expect(std.mem.find(u8, out.items, "\"click\":\"zoom\"") == null);
}

test "compileVisualNode omits noisy node pills on passive graphs and separates summary from head row" {
    const scene_json =
        \\{"type":"graph","id":"arch","nodes":[
        \\  {"id":"cli","label":"CLI / TUI\nsrc/main.zig"},
        \\  {"id":"daemon","label":"Daemon\nsrc/core/daemon"}
        \\],"edges":[{"from":"cli","to":"daemon","label":"RPC"}]}
    ;
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, scene_json, .{});
    defer parsed.deinit();

    const StubRegistrar = struct {
        svg_count: usize = 0,
        pub fn registerPng(_: *@This(), b: []const u8) ![64]u8 {
            return protocol.BlobStore.sha256Hex(b);
        }
        pub fn registerSvg(self: *@This(), b: []const u8) ![64]u8 {
            self.svg_count += 1;
            return protocol.BlobStore.sha256Hex(b);
        }
    };
    var reg: StubRegistrar = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try compileVisualNode(std.testing.allocator, &out, "b9", parsed.value, .{
        .visual_id = "reirin-arch",
        .title = "reirin-zig 架构总览",
        .summary = "CLI/TUI → Daemon",
        .mode = "passive",
        .dark = true,
    }, &reg);

    try std.testing.expectEqual(@as(usize, 1), reg.svg_count);
    try std.testing.expect(std.mem.find(u8, out.items, "v.reirin-arch.sum") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"tone\":\"muted\"") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "v.reirin-arch.gn.") == null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"click\":\"zoom\"") == null);
    // Passive visuals zoom natively; no Full screen button.
    try std.testing.expect(std.mem.find(u8, out.items, "Full screen") == null);
}

test "compileVisualNode keeps fullscreen and untitled visuals free of duplicate chrome" {
    const Reg = struct {
        pub fn registerPng(_: *@This(), b: []const u8) ![64]u8 {
            return protocol.BlobStore.sha256Hex(b);
        }
    };
    var reg: Reg = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    // Fullscreen: Tern's closable screen bar owns title + close; summary equal to title is dropped.
    try compileVisualNode(std.testing.allocator, &out, "screen.vis", null, .{
        .visual_id = "vis1",
        .title = "Pipeline",
        .summary = "Pipeline",
        .mode = "blocking",
        .fullscreen = true,
    }, &reg);
    try std.testing.expect(std.mem.find(u8, out.items, "Pipeline") == null);
    try std.testing.expect(std.mem.find(u8, out.items, "Close") == null);
    try std.testing.expect(std.mem.find(u8, out.items, "Waiting for input") == null);

    // Untitled passive inline visual: no generic "Visual" title and no head row at all.
    out.clearRetainingCapacity();
    try compileVisualNode(std.testing.allocator, &out, "b1", null, .{ .visual_id = "vis2", .summary = "Two nodes" }, &reg);
    try std.testing.expect(std.mem.find(u8, out.items, "\"Visual\"") == null);
    try std.testing.expect(std.mem.find(u8, out.items, "v.vis2.head") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "Two nodes"));
}

test "decodeTspEvent resolves visual fullscreen, submit, control change, tab, table sort, and graph node click" {
    const fs = decodeTspEvent("action", "v.vis1.full", "visual:fullscreen:vis1", null, null).?;
    try std.testing.expectEqualStrings("vis1", fs.open_fullscreen.visual_id);

    const sub = decodeTspEvent("action", "v.vis1.ctl.apply", "vc:vis1:apply:apply_cfg:submit", null, "{\"ok\":true}").?;
    try std.testing.expectEqualStrings("apply_cfg", sub.submit.action_id);

    const chg = decodeTspEvent("change", "v.vis1.ctl.win", null, null, "30").?;
    try std.testing.expectEqualStrings("win", chg.dispatch.control_id);
    try std.testing.expectEqualStrings("30", chg.dispatch.value_json.?);

    const tab = decodeTspEvent("select", "v.vis1.tabs.main_tabs", null, "perf", null).?;
    try std.testing.expectEqualStrings("tab_select", tab.dispatch.event_kind);
    try std.testing.expectEqualStrings("perf", tab.dispatch.value_json.?);

    const srt = decodeTspEvent("action", "v.vis1.tbl.tb1", "sort", null, "{\"col\":\"p95\",\"dir\":\"desc\"}").?;
    try std.testing.expectEqualStrings("sort", srt.dispatch.event_kind);

    const gn = decodeTspEvent("action", "v.vis1.gn.g1.d", "vg:vis1:g1:d", null, null).?;
    try std.testing.expectEqualStrings("select_node", gn.dispatch.event_kind);
    try std.testing.expectEqualStrings("d", gn.dispatch.value_json.?);

    const col = decodeTspEvent("toggle", "v.vis1.col.details", null, null, "true").?;
    try std.testing.expectEqualStrings("collapse_toggle", col.dispatch.event_kind);
    try std.testing.expectEqualStrings("details", col.dispatch.control_id);
    try std.testing.expectEqualStrings("true", col.dispatch.value_json.?);

    const colon_act = decodeTspEvent("action", "v.vis1.ctl.b1", "vc:vis1:b1:ns:inc:dispatch", null, null).?;
    try std.testing.expectEqualStrings("ns:inc", colon_act.dispatch.event_kind);
    try std.testing.expectEqualStrings("b1", colon_act.dispatch.control_id);
}

test "compileVisualNode compiles math, progress, schema controls items, collapse content, and fixed-size image" {
    const scene_json =
        \\{
        \\  "type": "stack",
        \\  "children": [
        \\    {"type": "math", "id": "eq", "latex": "f(x) = a x^2 + b x + c", "tone": "accent"},
        \\    {"type": "progress", "id": "pg", "label": "Pipeline", "value": 75, "max": 100, "tone": "good"},
        \\    {"type": "image", "id": "im", "blob_id": "b-1", "alt": "Chart", "aspect_ratio": 2.0, "width": 400},
        \\    {"type": "collapse", "id": "acc", "title": "Details", "open": true, "content": {"type": "text", "text": "Nested body"}},
        \\    {"type": "controls", "id": "ct", "items": [
        \\      {"kind": "slider", "id": "a", "label": "a", "min": -5, "max": 5, "value": 1},
        \\      {"kind": "button", "id": "btn_inc", "label": "+1", "action": {"kind": "dispatch", "event": "inc"}}
        \\    ]}
        \\  ]
        \\}
    ;
    var parsed = try std.json.parseFromSlice(Value, std.testing.allocator, scene_json, .{});
    defer parsed.deinit();
    const Reg = struct {
        pub fn registerPng(_: *@This(), b: []const u8) ![64]u8 {
            return protocol.BlobStore.sha256Hex(b);
        }
    };
    var reg: Reg = .{};
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try compileVisualNode(std.testing.allocator, &out, "b1", parsed.value, .{
        .visual_id = "demo",
        .title = "Demo",
        .mode = "interactive",
        .streaming = true,
    }, &reg);

    var check = try std.json.parseFromSlice(Value, std.testing.allocator, out.items, .{});
    defer check.deinit();
    try std.testing.expect(std.mem.find(u8, out.items, "f(x) = a x² + b x + c") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "75%") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"w\":400,\"h\":200") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "v.demo.col.acc") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "Nested body") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "v.demo.ctl.a") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "vc:demo:btn_inc:inc:dispatch") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "v.demo.live") != null);
    try std.testing.expect(std.mem.find(u8, out.items, "\"Streaming\"") != null);
}
