//! Compact transcript card for a `kind: "visual"` block, drawn on one quiet
//! left rail with no frame: a bold title, a brief summary, a short root-scene
//! preview, and a subdued key hint. Output is Unicode plus SGR
//! only (never Kitty APC or Sixel DCS) and at most `max_rows` rows; with the
//! neutral theme or NO_COLOR it carries no color while keeping every glyph
//! and space.
const std = @import("std");
const draw = @import("draw.zig");
const scene = @import("scene.zig");
const display_width = @import("../../core/shared/display_width.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const i18n = @import("../../core/i18n/i18n.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const str = draw.str;
const items = draw.items;

pub const max_rows: usize = 10;
const max_summary_rows: usize = 2;
pub const open_hint = i18n.ui_misc.text(.en, .visual_card_open_hint);

/// Renders the card as `\n`-terminated rows no wider than `cols`. Caller
/// owns the returned bytes.
pub fn renderInlineCard(alloc: Allocator, block: Value, cols: u16, theme: shared_theme.Theme, locale: i18n.Locale) ![]u8 {
    if (cols == 0) return alloc.alloc(u8, 0);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const pal = draw.Palette.init(theme);
    const width = @min(@as(usize, cols), draw.readable_measure_cells + rail_cells);
    const inner = width -| rail_cells;
    const root = draw.field(block, "scene") orelse Value.null;

    var rows: std.ArrayList([]const u8) = .empty;
    const title = str(block, "title") orelse "";
    try header(a, &rows, block, title, pal, width, locale);

    const summary = str(block, "summary") orelse "";
    if (summary.len > 0 and inner > 0) {
        const wrapped = try draw.wrap(a, summary, inner);
        for (wrapped[0..@min(wrapped.len, max_summary_rows)], 0..) |row, i| {
            const last = i + 1 == max_summary_rows and wrapped.len > max_summary_rows;
            try railRow(a, &rows, pal, width, pal.secondary, if (last) try std.mem.concat(a, u8, &.{ row, " …" }) else row);
        }
    }

    // The open hint shows whole or drops whole, row and all.
    const hint = i18n.ui_misc.text(locale, .visual_card_open_hint);
    const show_hint = width >= rail_cells + display_width.visibleWidth(hint);
    const closed = draw.boolean(block, "closed") orelse false;
    if (closed) {
        try railRow(a, &rows, pal, width, pal.tertiary, i18n.ui_misc.text(locale, .visual_card_closed));
    } else if (root == .null) {
        try railRow(
            a,
            &rows,
            pal,
            width,
            pal.tertiary,
            if (str(block, "scene_blob_id") != null)
                i18n.ui_misc.text(locale, .visual_card_large_view)
            else
                i18n.ui_misc.text(locale, .visual_card_empty),
        );
    } else if (inner > 0) {
        // One breathing row before the preview; the hint gets no extra spacer.
        const budget = max_rows -| (rows.items.len + 1 + @intFromBool(show_hint));
        var local: scene.Local = .{};
        const preview = try scene.render(a, previewRoot(root), inner, pal, &local, .{ .compact = true, .suppress_title = title });
        if (budget > 0 and preview.len() > 0) {
            try railRow(a, &rows, pal, width, "", "");
            // Overflow keeps one row for the count of rows left out.
            const shown = if (preview.len() <= budget) preview.len() else budget - 1;
            for (preview.items.items[0..shown]) |row| {
                var line = draw.Line.init(a, width);
                try line.put(pal.border, if (row.len == 0) "│" else rail);
                try line.putLine(row);
                try rows.append(a, line.slice());
            }
            if (shown < preview.len()) try railRow(a, &rows, pal, width, pal.tertiary, try i18n.ui_misc.allocPrint(a, locale, .visual_card_more, .{preview.len() - shown}));
        }
    }
    if (show_hint) try railRow(a, &rows, pal, width, pal.tertiary, hint);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (rows.items) |row| {
        try out.appendSlice(alloc, row);
        try out.append(alloc, '\n');
    }
    return out.toOwnedSlice(alloc);
}

const rail = "│ ";
const rail_cells: usize = 2;

/// The bold title; a blocking visual adds a dim note because it waits on
/// the user, and an active streaming visual adds an accent note while its
/// scene is still growing. The title keeps 24 cells; the note shows whole or drops whole.
fn header(a: Allocator, rows: *std.ArrayList([]const u8), block: Value, title: []const u8, pal: draw.Palette, width: usize, locale: i18n.Locale) !void {
    const blocking = std.mem.eql(u8, str(block, "mode") orelse "", "blocking");
    const closed = draw.boolean(block, "closed") orelse false;
    const streaming = (draw.boolean(block, "streaming") orelse false) and !closed;
    if (title.len == 0 and !blocking and !streaming) return;
    const meta: []const u8 = if (blocking)
        i18n.ui_misc.text(locale, .visual_card_waiting_for_input)
    else if (streaming)
        i18n.ui_misc.text(locale, .visual_card_streaming)
    else
        "";
    const meta_style = if (blocking) pal.tertiary else pal.accent;
    const meta_w = if (meta.len > 0) 2 + display_width.visibleWidth(meta) else 0;
    const keep_meta = meta.len > 0 and rail_cells + @min(display_width.visibleWidth(title), 24) + meta_w <= width;
    var line = draw.Line.init(a, width);
    try line.put(pal.border, rail);
    if (title.len > 0) {
        var title_line = draw.Line.init(a, line.room() -| (if (keep_meta) meta_w else 0));
        try title_line.putEllipsis(pal.title, title);
        try line.putLine(title_line.slice());
    }
    if (keep_meta) {
        if (title.len > 0) try line.pad(2);
        try line.put(meta_style, meta);
    }
    try rows.append(a, line.slice());
}

/// One rail row; empty `text` leaves the bare rail as a breathing row.
fn railRow(a: Allocator, rows: *std.ArrayList([]const u8), pal: draw.Palette, width: usize, style: []const u8, text: []const u8) !void {
    var line = draw.Line.init(a, width);
    if (text.len == 0) {
        try line.put(pal.border, "│");
    } else {
        try line.put(pal.border, rail);
        try line.putEllipsis(style, text);
    }
    try rows.append(a, line.slice());
}

/// Layout wrappers preview their most informative child: the first child
/// of a stack or grid that is not plain text, the primary side of a split,
/// the active tab, or the collapse content.
fn previewRoot(node: Value) Value {
    var current = node;
    var depth: usize = 0;
    while (depth < 8) : (depth += 1) {
        const kind = scene.nodeType(current) orelse return current;
        current = switch (kind) {
            .stack, .grid => blk: {
                const children = items(current, "children");
                if (children.len == 0) return current;
                for (children) |child| {
                    const t = scene.nodeType(child) orelse continue;
                    if (t != .text and t != .callout) break :blk child;
                }
                return current;
            },
            .split => draw.field(current, "primary") orelse return current,
            .tabs => blk: {
                const tabs = items(current, "tabs");
                if (tabs.len == 0) return current;
                var local: scene.Local = .{};
                break :blk draw.field(tabs[scene.activeTab(current, "", &local)], "content") orelse return current;
            },
            .collapse => draw.field(current, "content") orelse return current,
            else => return current,
        };
    }
    return current;
}

const fixtures = @import("fixtures.zig");

fn cardFor(a: Allocator, node_json: []const u8, cols: u16, theme: shared_theme.Theme) ![]u8 {
    return renderInlineCard(a, try fixtures.block(a, node_json, "interactive"), cols, theme, .en);
}

test "inline card renders every node type within bounds at 120 and 60 columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try std.json.parseFromSliceLeaky(Value, a, fixtures.all_nodes_scene, .{});
    for (fixtures.all_node_types) |type_name| {
        const node = fixtures.nodeOfType(all, type_name).?;
        const node_json = try std.json.Stringify.valueAlloc(a, node, .{});
        for ([_]u16{ 120, 60 }) |cols| {
            const out = try cardFor(a, node_json, cols, shared_theme.reirin_dark);
            const rows = try fixtures.plainRows(a, out);
            try std.testing.expect(rows.len >= 3);
            try std.testing.expect(rows.len <= max_rows);
            for (rows) |row| try std.testing.expect(display_width.visibleWidth(row) <= cols);
            // The header names the title only, never the scene node type.
            try std.testing.expect(std.mem.find(u8, rows[0], "Registry load map") != null);
            try std.testing.expect(std.mem.find(u8, rows[0], type_name) == null);
            try std.testing.expect(std.mem.find(u8, out, "\x1b_G") == null);
            try std.testing.expect(std.mem.find(u8, out, "\x1bP") == null);
        }
    }
}

test "inline card header names the title quietly, then the open key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try cardFor(a, fixtures.all_nodes_scene, 120, shared_theme.reirin_dark);
    const rows = try fixtures.plainRows(a, out);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, rows[0], " "), "Registry load map"));
    // No mode badge, node type, revision, or frame rules: one rail carries the card.
    for ([_][]const u8{ "interactive", "stack", "rev ", "╭", "╰", "──", "/visual" }) |noise| {
        try std.testing.expect(std.mem.find(u8, out, noise) == null);
    }
    for (rows) |row| try std.testing.expect(std.mem.startsWith(u8, row, "│"));
    try std.testing.expect(std.mem.find(u8, rows[1], "How registry.zig loads modules") != null);
    try std.testing.expect(std.mem.find(u8, rows[rows.len - 1], open_hint) != null);
    const narrow = try fixtures.plainRows(a, try cardFor(a, fixtures.all_nodes_scene, 60, shared_theme.reirin_dark));
    try std.testing.expect(std.mem.find(u8, narrow[narrow.len - 1], open_hint) != null);
    // Too narrow for the hint: drop the whole group.
    const tiny = try fixtures.joined(a, try fixtures.plainRows(a, try cardFor(a, fixtures.all_nodes_scene, 10, shared_theme.reirin_dark)));
    try std.testing.expect(std.mem.find(u8, tiny, open_hint) == null);

    const blocking = try fixtures.plainRows(a, try renderInlineCard(a, try fixtures.block(a, fixtures.all_nodes_scene, "blocking"), 120, shared_theme.reirin_dark, .en));
    try std.testing.expect(std.mem.find(u8, blocking[0], "waiting for input") != null);
}

test "inline card preview does not repeat the card title" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene_json =
        \\{"type":"kv","title":"Registry load map","items":[{"key":"owner","value":"core"}]}
    ;
    const text = try fixtures.joined(a, try fixtures.plainRows(a, try cardFor(a, scene_json, 120, draw.neutral_theme)));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "Registry load map"));
    try std.testing.expect(std.mem.find(u8, text, "owner") != null);
}

test "inline card previews match the root scene type" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try std.json.parseFromSliceLeaky(Value, a, fixtures.all_nodes_scene, .{});
    const cases = [_]struct { type_name: []const u8, needles: []const []const u8 }{
        .{ .type_name = "metric_row", .needles = &.{ "Files", "128", "41 ms" } },
        .{ .type_name = "table", .needles = &.{ "Name", "registry.zig", "cache.zig" } },
        .{ .type_name = "log_view", .needles = &.{ "[INF]", "loaded registry" } },
        .{ .type_name = "graph", .needles = &.{ "3 nodes  2 edges", "main ──▶ registry" } },
        .{ .type_name = "controls", .needles = &.{ "○ Use cache", "Depth 3", "[ Apply ]" } },
        .{ .type_name = "image", .needles = &.{ "[image]", "Profiler flame graph", "800×400 px" } },
    };
    for (cases) |case| {
        const node_json = try std.json.Stringify.valueAlloc(a, fixtures.nodeOfType(all, case.type_name).?, .{});
        const text = try fixtures.joined(a, try fixtures.plainRows(a, try cardFor(a, node_json, 120, shared_theme.reirin_dark)));
        for (case.needles) |needle| {
            if (std.mem.find(u8, text, needle) == null) {
                std.debug.print("missing {s} in {s} card:\n{s}\n", .{ needle, case.type_name, text });
                return error.TestUnexpectedResult;
            }
        }
    }
    // The line chart preview is a Braille plot.
    const chart_json = try std.json.Stringify.valueAlloc(a, fixtures.nodeOfType(all, "chart").?, .{});
    const chart = try cardFor(a, chart_json, 120, shared_theme.reirin_dark);
    var braille = false;
    var it = (try std.unicode.Utf8View.init(chart)).iterator();
    while (it.nextCodepoint()) |cp| if (cp > 0x2800 and cp <= 0x28ff) {
        braille = true;
    };
    try std.testing.expect(braille);
}

test "inline card under the neutral theme keeps content without color" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const colored = try cardFor(a, fixtures.all_nodes_scene, 120, shared_theme.reirin_dark);
    const neutral = try cardFor(a, fixtures.all_nodes_scene, 120, draw.neutral_theme);
    try std.testing.expect(fixtures.hasSgr(colored));
    try std.testing.expect(std.mem.find(u8, neutral, "\x1b") == null);
    try std.testing.expectEqualStrings(try fixtures.joined(a, try fixtures.plainRows(a, colored)), try fixtures.joined(a, try fixtures.plainRows(a, neutral)));

    shared_theme.setColorSupport(.none);
    defer shared_theme.setColorSupport(.full);
    const no_color = try cardFor(a, fixtures.all_nodes_scene, 120, shared_theme.reirin_dark);
    try std.testing.expectEqualStrings(neutral, no_color);
}

test "inline card masks secrets and neutralizes escape bytes in scene text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const controls =
        \\{"type":"controls","items":[{"kind":"text_input","id":"pw","label":"Password","value":"hunter2","secret":true}]}
    ;
    const out = try cardFor(a, controls, 80, draw.neutral_theme);
    try std.testing.expect(std.mem.find(u8, out, "hunter2") == null);
    try std.testing.expect(std.mem.find(u8, out, "•••••••") != null);

    const hostile =
        \\{"type":"text","text":"before \u001b_Gf=100;AAAA\u001b\\ \u001bPq#0\u001b\\ after"}
    ;
    const sanitized = try cardFor(a, hostile, 80, draw.neutral_theme);
    try std.testing.expect(std.mem.find(u8, sanitized, "\x1b") == null);
    try std.testing.expect(std.mem.find(u8, sanitized, "after") != null);
}

test "inline card localizes chrome copy for non-English locales" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const blocking = try fixtures.joined(a, try fixtures.plainRows(a, try renderInlineCard(
        a,
        try fixtures.block(a, fixtures.all_nodes_scene, "blocking"),
        120,
        draw.neutral_theme,
        .zh,
    )));
    try std.testing.expect(std.mem.find(u8, blocking, "等待输入") != null);
    try std.testing.expect(std.mem.find(u8, blocking, "Ctrl+T 查看") != null);
    try std.testing.expect(std.mem.find(u8, blocking, "waiting for input") == null);
    try std.testing.expect(std.mem.find(u8, blocking, "Ctrl+T view") == null);

    const closed_block = try std.json.parseFromSliceLeaky(Value, a, "{\"title\":\"Report\",\"closed\":true,\"streaming\":true}", .{});
    const closed = try fixtures.joined(a, try fixtures.plainRows(a, try renderInlineCard(a, closed_block, 80, draw.neutral_theme, .zh)));
    try std.testing.expect(std.mem.find(u8, closed, "已关闭") != null);
    try std.testing.expect(std.mem.find(u8, closed, "closed") == null);
    try std.testing.expect(std.mem.find(u8, closed, "流式生成中") == null);

    const streaming_block = try std.json.parseFromSliceLeaky(Value, a, "{\"title\":\"Live Demo\",\"streaming\":true,\"scene\":{\"type\":\"text\",\"text\":\"step 1\"}}", .{});
    const streaming_zh = try fixtures.joined(a, try fixtures.plainRows(a, try renderInlineCard(a, streaming_block, 80, draw.neutral_theme, .zh)));
    try std.testing.expect(std.mem.find(u8, streaming_zh, "流式生成中") != null);
    const streaming_en = try fixtures.joined(a, try fixtures.plainRows(a, try renderInlineCard(a, streaming_block, 80, draw.neutral_theme, .en)));
    try std.testing.expect(std.mem.find(u8, streaming_en, "streaming") != null);

    const large_block = try std.json.parseFromSliceLeaky(Value, a, "{\"title\":\"Report\",\"scene_blob_id\":\"blob_1\"}", .{});
    const large = try fixtures.joined(a, try fixtures.plainRows(a, try renderInlineCard(a, large_block, 80, draw.neutral_theme, .zh)));
    try std.testing.expect(std.mem.find(u8, large, "大型视图") != null);

    const empty_block = try std.json.parseFromSliceLeaky(Value, a, "{\"title\":\"Report\"}", .{});
    const empty = try fixtures.joined(a, try fixtures.plainRows(a, try renderInlineCard(a, empty_block, 80, draw.neutral_theme, .zh)));
    try std.testing.expect(std.mem.find(u8, empty, "空") != null);

    // Overflow preview row count localizes to zh.
    const tall_scene =
        \\{"type":"text","text":"line 1\nline 2\nline 3\nline 4\nline 5\nline 6\nline 7\nline 8\nline 9\nline 10\nline 11\nline 12"}
    ;
    const tall = try fixtures.joined(a, try fixtures.plainRows(a, try renderInlineCard(
        a,
        try fixtures.block(a, tall_scene, "interactive"),
        80,
        draw.neutral_theme,
        .zh,
    )));
    try std.testing.expect(std.mem.find(u8, tall, "另有 ") != null);
}
