//! Scene fixtures for the visual renderer tests: one scene that uses all
//! 19 Scene IR node types and every control kind.
const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");

pub const all_nodes_scene =
    \\{"type":"stack","id":"root","title":"Architecture review","children":[
    \\ {"type":"text","id":"intro","text":"Registry loading paths and the cost of each stage."},
    \\ {"type":"callout","id":"warn","tone":"warn","title":"Hot path","text":"registry.zig dominates startup time."},
    \\ {"type":"metric_row","id":"metrics","items":[{"label":"Files","value":"128"},{"label":"p95","value":"41 ms","delta":"-3 ms","tone":"good"},{"label":"Errors","value":"2","tone":"bad"}]},
    \\ {"type":"kv","id":"facts","title":"Facts","items":[{"key":"owner","value":"core"},{"key":"status","value":"degraded","tone":"warn"}]},
    \\ {"type":"split","id":"data","primary":
    \\   {"type":"table","id":"files","title":"Files","sortable":true,"filterable":true,"selectable":true,
    \\    "columns":[{"key":"name","label":"Name"},{"key":"ms","label":"ms","align":"right"}],
    \\    "rows":[{"name":"registry.zig","ms":41},{"name":"loader.zig","ms":12},{"name":"cache.zig","ms":7}],
    \\    "select_action":{"kind":"dispatch","event":"pick_file","payload":{"from":"table"}}},
    \\  "secondary":
    \\   {"type":"log_view","id":"log","title":"Log","entries":[
    \\    {"ts":"10:00","level":"info","source":"loader","message":"loaded registry"},
    \\    {"ts":"10:01","level":"warn","source":"cache","message":"cache miss for registry","fields":{"key":"r1"}},
    \\    {"ts":"10:02","level":"error","source":"loader","message":"timeout"}]}},
    \\ {"type":"grid","id":"grid","columns":2,"children":[
    \\   {"type":"tree","id":"tree","title":"Modules","nodes":[{"id":"core","label":"core","expanded":true,"children":[{"id":"reg","label":"registry","badge":"hot"},{"id":"load","label":"loader"}]},{"id":"ui","label":"ui"}]},
    \\   {"type":"code","id":"code","language":"zig","path":"src/registry.zig","start_line":10,"content":"pub fn load() void {\n    scan();\n}","annotations":[{"line":11,"tone":"warn","text":"scan walks every file"}]}]},
    \\ {"type":"tabs","id":"tabs","active":"t_graph","tabs":[
    \\   {"id":"t_diff","label":"Diff","content":{"type":"diff","id":"diff","path":"src/registry.zig","patch":"@@ -1,2 +1,2 @@\n-old line\n+new line\n context"}},
    \\   {"id":"t_graph","label":"Graph","content":{"type":"graph","id":"graph","title":"Load order","nodes":[{"id":"a","label":"main"},{"id":"b","label":"registry","sublabel":"41 ms"},{"id":"c","label":"cache"}],"edges":[{"from":"a","to":"b","label":"calls"},{"from":"b","to":"c","dashed":true}],
    \\     "select_action":{"kind":"submit","action_id":"inspect_node","label":"Inspect node"}}}]},
    \\ {"type":"collapse","id":"more","title":"Latency","open":true,"content":
    \\   {"type":"chart","id":"latency","kind":"line","title":"Latency","x_label":"run","y_label":"ms","series":[{"name":"p50","points":[{"x":1,"y":10},{"x":2,"y":14},{"x":3,"y":9},{"x":4,"y":20}]},{"name":"p95","tone":"series_1","points":[{"x":1,"y":30},{"x":2,"y":41},{"x":3,"y":35},{"x":4,"y":44}]}]}},
    \\ {"type":"chart","id":"bars","kind":"bar","series":[{"name":"ms","points":[{"x":"scan","y":41},{"x":"parse","y":12},{"x":"link","y":7}]}]},
    \\ {"type":"chart","id":"heat","kind":"heatmap","series":[{"name":"mon","points":[{"x":"am","y":0,"value":3},{"x":"pm","y":0,"value":9}]},{"name":"tue","points":[{"x":"am","y":0,"value":1},{"x":"pm","y":0,"value":5}]}]},
    \\ {"type":"chart","id":"spans","kind":"timeline","series":[{"name":"phases","points":[{"x":"scan","y":0,"y2":41},{"x":"link","y":41,"y2":53}]}]},
    \\ {"type":"canvas","id":"floor","title":"Floor plan","width":200,"height":100,"shapes":[
    \\   {"kind":"rect","x":10,"y":10,"w":80,"h":40,"stroke":"primary","hit_id":"room_a","label":"Room A"},
    \\   {"kind":"circle","x":150,"y":50,"r":20,"fill":"accent","hit_id":"pillar","label":"Pillar"},
    \\   {"kind":"arrow","x":90,"y":30,"x2":130,"y2":50},
    \\   {"kind":"polygon","points":[[10,90],[40,70],[70,90]]},
    \\   {"kind":"text","x":20,"y":20,"text":"A"}],
    \\  "click_action":{"kind":"dispatch","event":"hit"}},
    \\ {"type":"image","id":"shot","blob_id":"blob-1","alt":"Profiler flame graph","width":800,"height":400},
    \\ {"type":"math","id":"formula","latex":"f(x) = ax^2 + bx + c","display":true,"tone":"accent"},
    \\ {"type":"progress","id":"build_prog","label":"Compile","value":75,"max":100,"tone":"good"},
    \\ {"type":"controls","id":"form","title":"Settings","items":[
    \\   {"kind":"toggle","id":"cache","label":"Use cache","value":false,"action":{"kind":"dispatch","event":"set_cache"}},
    \\   {"kind":"slider","id":"depth","label":"Depth","min":0,"max":10,"step":1,"value":3},
    \\   {"kind":"select","id":"scope","label":"Scope","value":"all","options":[{"value":"all","label":"All files"},{"value":"hot","label":"Hot files"}]},
    \\   {"kind":"checkbox","id":"verbose","label":"Verbose","value":true},
    \\   {"kind":"radio","id":"order","label":"Order","value":"asc","options":[{"value":"asc","label":"Ascending"},{"value":"desc","label":"Descending"}]},
    \\   {"kind":"text_input","id":"token","label":"Token","value":"hunter2","secret":true},
    \\   {"kind":"text_input","id":"note","label":"Note","placeholder":"optional"},
    \\   {"kind":"stepper","id":"step","label":"Step","step":2,"total":5,"action":{"kind":"dispatch","event":"step"}},
    \\   {"kind":"button","id":"cancel","label":"Cancel","variant":"ghost","action":{"kind":"dispatch","event":"cancel"}},
    \\   {"kind":"button","id":"apply","label":"Apply","variant":"primary","action":{"kind":"submit","action_id":"apply_settings","label":"Apply settings to registry","include_state":true}}]}
    \\]}
;

pub const all_node_types = [_][]const u8{
    "stack", "split",    "grid",       "tabs",  "collapse", "callout",  "text",
    "math",  "progress", "metric_row", "kv",    "table",    "log_view", "tree",
    "code",  "diff",     "graph",      "chart", "canvas",   "image",    "controls",
};

/// The first node of `type_name` in document order.
pub fn nodeOfType(root: std.json.Value, type_name: []const u8) ?std.json.Value {
    switch (root) {
        .object => |o| {
            if (o.get("type")) |t| if (t == .string and std.mem.eql(u8, t.string, type_name)) return root;
            for (o.values()) |v| if (nodeOfType(v, type_name)) |found| return found;
        },
        .array => |arr| for (arr.items) |v| if (nodeOfType(v, type_name)) |found| return found,
        else => {},
    }
    return null;
}

/// A wire visual block around `scene_json`.
pub fn block(a: std.mem.Allocator, scene_json: []const u8, mode: []const u8) !std.json.Value {
    const text = try std.fmt.allocPrint(a,
        \\{{"block_id":"b1","kind":"visual","created_at_ms":1,"visual_id":"arch-map","title":"Registry load map",
        \\"summary":"How registry.zig loads modules, where time goes, and which settings change it.","placement":"inline",
        \\"mode":"{s}","state_rev":7,"has_script":false,"closed":false,"scene":{s}}}
    , .{ mode, scene_json });
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

/// Terminal text with escape sequences removed; cursor positioning and
/// newlines become row breaks.
pub fn plainRows(a: std.mem.Allocator, bytes: []const u8) ![]const []const u8 {
    var rows: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var started = false;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            const end = display_width.ansiSequenceEnd(bytes, i);
            if (bytes[end - 1] == 'H') {
                if (started) try rows.append(a, current.items);
                current = .empty;
                started = true;
            }
            i = end;
            continue;
        }
        if (bytes[i] == '\n') {
            try rows.append(a, current.items);
            current = .empty;
            i += 1;
            continue;
        }
        started = true;
        try current.append(a, bytes[i]);
        i += 1;
    }
    if (current.items.len > 0) try rows.append(a, current.items);
    return rows.items;
}

pub fn joined(a: std.mem.Allocator, rows: []const []const u8) ![]const u8 {
    return std.mem.join(a, "\n", rows);
}

/// True when `bytes` holds an SGR sequence (anything ending in `m`).
pub fn hasSgr(bytes: []const u8) bool {
    var i: usize = 0;
    while (std.mem.findPos(u8, bytes, i, "\x1b[")) |at| {
        const end = display_width.ansiSequenceEnd(bytes, at);
        if (bytes[end - 1] == 'm') return true;
        i = end;
    }
    return false;
}
