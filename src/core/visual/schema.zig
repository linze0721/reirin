//! Scene IR schema: semantic enums, structural validation with self-healing
//! diagnostics, node lookup by `id`, and `node_id` patch operations.
//!
//! Scenes are plain `std.json.Value` trees. Validation never mutates the
//! tree; it reports the first problem as a JSONPath-like location plus a
//! message precise enough for a model to repair the scene in one step.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

/// Deepest allowed SceneNode nesting (the root is depth 1).
pub const max_depth = 24;
/// Scene nodes plus tree nodes per scene.
pub const max_nodes = 2000;
/// Rows, entries, shapes, points, graph nodes, and edges per scene.
pub const max_elements = 50_000;
/// Nesting cap for free-form values (payloads, rows, meta, state).
pub const max_value_depth = 64;
/// Patch operations accepted in one call.
pub const max_patch_ops = 256;

pub const SemanticRole = enum {
    primary,
    secondary,
    muted,
    accent,
    good,
    warn,
    bad,
    series_0,
    series_1,
    series_2,
    series_3,
    series_4,
    series_5,
    series_6,
    series_7,

    pub fn parse(text: []const u8) ?SemanticRole {
        return std.meta.stringToEnum(SemanticRole, text);
    }

    /// Cycles through the eight chart series roles.
    pub fn series(index: usize) SemanticRole {
        return @enumFromInt(@intFromEnum(SemanticRole.series_0) + index % 8);
    }
};

pub const Placement = enum {
    inline_card,
    inspector,
    fullscreen,

    pub fn wireName(p: Placement) []const u8 {
        return switch (p) {
            .inline_card => "inline",
            .inspector => "inspector",
            .fullscreen => "fullscreen",
        };
    }

    pub fn parse(text: []const u8) ?Placement {
        if (std.mem.eql(u8, text, "inline")) return .inline_card;
        if (std.mem.eql(u8, text, "inspector")) return .inspector;
        if (std.mem.eql(u8, text, "fullscreen")) return .fullscreen;
        return null;
    }
};

pub const Mode = enum {
    passive,
    interactive,
    blocking,

    pub fn wireName(m: Mode) []const u8 {
        return @tagName(m);
    }

    pub fn parse(text: []const u8) ?Mode {
        return std.meta.stringToEnum(Mode, text);
    }
};

pub const ActionKind = enum {
    dispatch,
    submit,

    pub fn parse(text: []const u8) ?ActionKind {
        return std.meta.stringToEnum(ActionKind, text);
    }
};

pub const FilterOp = enum {
    eq,
    neq,
    contains,
    gt,
    gte,
    lt,
    lte,
    in,

    pub fn parse(text: []const u8) ?FilterOp {
        return std.meta.stringToEnum(FilterOp, text);
    }
};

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

pub const ControlKind = enum { button, toggle, slider, select, checkbox, radio, text_input, stepper };
pub const ChartKind = enum { bar, line, area, scatter, heatmap, timeline };
pub const ShapeKind = enum { rect, circle, line, polyline, polygon, arrow, text };
pub const GraphLayout = enum { layered, radial, grid, state_machine };

const role_list = "primary|secondary|muted|accent|good|warn|bad|series_0..series_7";
const node_type_list = "stack|split|grid|tabs|collapse|callout|text|math|progress|metric_row|kv|table|log_view|tree|code|diff|graph|chart|canvas|image|controls";

/// Where validation failed and why. Both strings are owned.
pub const Diagnostic = struct {
    path: []u8,
    message: []u8,

    pub fn deinit(d: Diagnostic, alloc: Allocator) void {
        alloc.free(d.path);
        alloc.free(d.message);
    }

    pub fn init(alloc: Allocator, path: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!Diagnostic {
        const owned_path = try alloc.dupe(u8, path);
        errdefer alloc.free(owned_path);
        return .{ .path = owned_path, .message = try std.fmt.allocPrint(alloc, fmt, args) };
    }
};

const Fail = error{ Invalid, OutOfMemory };

/// Canonicalizes unambiguous LLM-guessed field aliases in place (for example
/// `chart.series[].data` -> `points`, `circle.cx/cy` -> `x/y`,
/// `rect.width/height` -> `w/h`, `line.x1/y1` -> `x/y`, `text.content` ->
/// `text`, `collapse.child` -> `content`, `split.left/right` ->
/// `primary/secondary`, `math.formula/expression/expr` -> `latex`,
/// `controls.controls`/`metric_row.metrics`/`kv.entries` -> `items`, and string
/// `table.columns` entries -> `{key, label}`). Only allocates from `arena`.
pub fn normalizeScene(arena: Allocator, value: *Value) Allocator.Error!void {
    try normalizeNode(arena, value, 0);
}

fn renameAlias(arena: Allocator, obj: *ObjectMap, alias: []const u8, canonical: []const u8) Allocator.Error!void {
    if (obj.contains(canonical)) return;
    if (obj.fetchSwapRemove(alias)) |kv| {
        try obj.put(arena, canonical, kv.value);
    }
}

fn normalizeNode(arena: Allocator, value: *Value, depth: usize) Allocator.Error!void {
    if (depth > max_depth or value.* != .object) return;
    const obj = &value.object;
    const type_val = obj.get("type") orelse return;
    if (type_val != .string) return;
    const kind = std.meta.stringToEnum(NodeType, type_val.string) orelse return;
    switch (kind) {
        .stack, .grid => {
            if (obj.getPtr("children")) |kids| if (kids.* == .array) {
                for (kids.array.items) |*child| try normalizeNode(arena, child, depth + 1);
            };
        },
        .split => {
            try renameAlias(arena, obj, "left", "primary");
            try renameAlias(arena, obj, "right", "secondary");
            if (obj.getPtr("primary")) |p| try normalizeNode(arena, p, depth + 1);
            if (obj.getPtr("secondary")) |s| try normalizeNode(arena, s, depth + 1);
        },
        .tabs => {
            if (obj.getPtr("tabs")) |tabs| if (tabs.* == .array) {
                for (tabs.array.items) |*tab| if (tab.* == .object) {
                    try renameAlias(arena, &tab.object, "child", "content");
                    if (tab.object.getPtr("content")) |c| try normalizeNode(arena, c, depth + 1);
                };
            };
        },
        .collapse => {
            try renameAlias(arena, obj, "child", "content");
            if (obj.getPtr("content")) |c| try normalizeNode(arena, c, depth + 1);
        },
        .text => {
            try renameAlias(arena, obj, "content", "text");
        },
        .math => {
            try renameAlias(arena, obj, "formula", "latex");
            try renameAlias(arena, obj, "expression", "latex");
            try renameAlias(arena, obj, "expr", "latex");
        },
        .metric_row => {
            try renameAlias(arena, obj, "metrics", "items");
        },
        .kv => {
            try renameAlias(arena, obj, "entries", "items");
            try renameAlias(arena, obj, "pairs", "items");
        },
        .controls => {
            try renameAlias(arena, obj, "controls", "items");
        },
        .table => {
            if (obj.getPtr("columns")) |cols| if (cols.* == .array) {
                for (cols.array.items) |*col| {
                    if (col.* == .string) {
                        var map: ObjectMap = .empty;
                        try map.put(arena, "key", .{ .string = col.string });
                        try map.put(arena, "label", .{ .string = col.string });
                        col.* = .{ .object = map };
                    }
                }
            };
        },
        .chart => {
            if (obj.getPtr("series")) |series| if (series.* == .array) {
                for (series.array.items) |*s| if (s.* == .object) {
                    try renameAlias(arena, &s.object, "data", "points");
                };
            };
        },
        .canvas => {
            if (obj.getPtr("shapes")) |shapes| if (shapes.* == .array) {
                for (shapes.array.items) |*sh| if (sh.* == .object) {
                    const sk = sh.object.get("kind") orelse continue;
                    if (sk != .string) continue;
                    const shape_kind = std.meta.stringToEnum(ShapeKind, sk.string) orelse continue;
                    switch (shape_kind) {
                        .circle => {
                            try renameAlias(arena, &sh.object, "cx", "x");
                            try renameAlias(arena, &sh.object, "cy", "y");
                        },
                        .rect => {
                            try renameAlias(arena, &sh.object, "width", "w");
                            try renameAlias(arena, &sh.object, "height", "h");
                        },
                        .line, .arrow => {
                            try renameAlias(arena, &sh.object, "x1", "x");
                            try renameAlias(arena, &sh.object, "y1", "y");
                        },
                        else => {},
                    }
                };
            };
        },
        else => {},
    }
}

/// Validate a scene. Returns null when valid, otherwise the first problem;
/// the caller owns the diagnostic.
pub fn validateScene(alloc: Allocator, value: Value) Allocator.Error!?Diagnostic {
    var v: Validator = .{ .alloc = alloc };
    defer v.deinit();
    v.run(value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return v.diag,
    };
    return null;
}

const Validator = struct {
    alloc: Allocator,
    path: std.ArrayList(u8) = .empty,
    node_ids: std.StringHashMapUnmanaged(void) = .empty,
    control_ids: std.StringHashMapUnmanaged(void) = .empty,
    nodes: usize = 0,
    elements: usize = 0,
    diag: ?Diagnostic = null,

    fn deinit(v: *Validator) void {
        v.path.deinit(v.alloc);
        v.node_ids.deinit(v.alloc);
        v.control_ids.deinit(v.alloc);
    }

    fn run(v: *Validator, value: Value) Fail!void {
        try v.path.append(v.alloc, '$');
        try v.freeform(value, 0);
        try v.node(value, 1);
    }

    fn fail(v: *Validator, comptime fmt: []const u8, args: anytype) Fail {
        v.diag = try Diagnostic.init(v.alloc, v.path.items, fmt, args);
        return error.Invalid;
    }

    fn failAt(v: *Validator, key: []const u8, comptime fmt: []const u8, args: anytype) Fail {
        _ = try v.pushKey(key);
        return v.fail(fmt, args);
    }

    fn pushKey(v: *Validator, key: []const u8) Allocator.Error!usize {
        const mark = v.path.items.len;
        try v.path.append(v.alloc, '.');
        try v.path.appendSlice(v.alloc, key);
        return mark;
    }

    fn pushIndex(v: *Validator, index: usize) Allocator.Error!usize {
        const mark = v.path.items.len;
        try v.path.print(v.alloc, "[{d}]", .{index});
        return mark;
    }

    fn pop(v: *Validator, mark: usize) void {
        v.path.shrinkRetainingCapacity(mark);
    }

    fn element(v: *Validator) Fail!void {
        v.elements += 1;
        if (v.elements > max_elements) return v.fail("scene exceeds {d} data elements; bind large data with a source and query it", .{max_elements});
    }

    /// Whole-tree pass: free-form nesting cap and no terminal escapes in any string.
    fn freeform(v: *Validator, value: Value, depth: usize) Fail!void {
        if (depth > max_value_depth) return v.fail("value nesting exceeds {d} levels", .{max_value_depth});
        switch (value) {
            .string => |s| if (hasTerminalEscape(s)) return v.fail("string contains a terminal escape sequence; ANSI styling is not allowed, use a tone role", .{}),
            .array => |arr| for (arr.items, 0..) |item, i| {
                const mark = try v.pushIndex(i);
                try v.freeform(item, depth + 1);
                v.pop(mark);
            },
            .object => |obj| {
                var it = obj.iterator();
                while (it.next()) |entry| {
                    const mark = try v.pushKey(entry.key_ptr.*);
                    if (hasTerminalEscape(entry.key_ptr.*)) return v.fail("key contains a terminal escape sequence", .{});
                    try v.freeform(entry.value_ptr.*, depth + 1);
                    v.pop(mark);
                }
            },
            else => {},
        }
    }

    fn object(v: *Validator, value: Value, what: []const u8) Fail!ObjectMap {
        return switch (value) {
            .object => |obj| obj,
            else => v.fail("{s} must be an object, got {s}", .{ what, kindName(value) }),
        };
    }

    fn present(obj: ObjectMap, key: []const u8) ?Value {
        const value = obj.get(key) orelse return null;
        return if (value == .null) null else value;
    }

    fn requireString(v: *Validator, obj: ObjectMap, key: []const u8) Fail![]const u8 {
        return try v.optString(obj, key) orelse v.failAt(key, "missing required string field \"{s}\"", .{key});
    }

    fn requireNonEmpty(v: *Validator, obj: ObjectMap, key: []const u8) Fail![]const u8 {
        const s = try v.requireString(obj, key);
        if (s.len == 0) return v.failAt(key, "\"{s}\" must not be empty", .{key});
        return s;
    }

    fn optString(v: *Validator, obj: ObjectMap, key: []const u8) Fail!?[]const u8 {
        const value = present(obj, key) orelse return null;
        return switch (value) {
            .string => |s| s,
            else => v.failAt(key, "\"{s}\" must be a string, got {s}", .{ key, kindName(value) }),
        };
    }

    fn optBool(v: *Validator, obj: ObjectMap, key: []const u8) Fail!?bool {
        const value = present(obj, key) orelse return null;
        return switch (value) {
            .bool => |b| b,
            else => v.failAt(key, "\"{s}\" must be a boolean, got {s}", .{ key, kindName(value) }),
        };
    }

    fn requireBool(v: *Validator, obj: ObjectMap, key: []const u8) Fail!bool {
        return try v.optBool(obj, key) orelse v.failAt(key, "missing required boolean field \"{s}\"", .{key});
    }

    fn optInt(v: *Validator, obj: ObjectMap, key: []const u8, min: i64, max: i64) Fail!?i64 {
        const value = present(obj, key) orelse return null;
        const n: i64 = switch (value) {
            .integer => |n| n,
            .float => |f| if (f == @trunc(f) and @abs(f) < 1e15) @intFromFloat(f) else return v.failAt(key, "\"{s}\" must be an integer", .{key}),
            else => return v.failAt(key, "\"{s}\" must be an integer, got {s}", .{ key, kindName(value) }),
        };
        if (n < min or n > max) return v.failAt(key, "\"{s}\" must be between {d} and {d}, got {d}", .{ key, min, max, n });
        return n;
    }

    fn requireInt(v: *Validator, obj: ObjectMap, key: []const u8, min: i64, max: i64) Fail!i64 {
        return try v.optInt(obj, key, min, max) orelse v.failAt(key, "missing required integer field \"{s}\"", .{key});
    }

    fn optNumber(v: *Validator, obj: ObjectMap, key: []const u8) Fail!?f64 {
        const value = present(obj, key) orelse return null;
        return numberOf(value) orelse v.failAt(key, "\"{s}\" must be a finite number, got {s}", .{ key, kindName(value) });
    }

    fn requireNumber(v: *Validator, obj: ObjectMap, key: []const u8) Fail!f64 {
        return try v.optNumber(obj, key) orelse v.failAt(key, "missing required number field \"{s}\"", .{key});
    }

    fn optRole(v: *Validator, obj: ObjectMap, key: []const u8) Fail!?SemanticRole {
        const s = try v.optString(obj, key) orelse return null;
        if (SemanticRole.parse(s)) |role| return role;
        if (looksLikeRawColor(s)) return v.failAt(key, "raw color \"{s}\" is not allowed; use a semantic role: " ++ role_list, .{s});
        return v.failAt(key, "unknown role \"{s}\"; expected " ++ role_list, .{s});
    }

    fn optEnum(v: *Validator, comptime E: type, obj: ObjectMap, key: []const u8) Fail!?E {
        const s = try v.optString(obj, key) orelse return null;
        return std.meta.stringToEnum(E, s) orelse v.failAt(key, "invalid \"{s}\" value \"{s}\"; expected {s}", .{ key, s, comptime enumList(E) });
    }

    fn requireEnum(v: *Validator, comptime E: type, obj: ObjectMap, key: []const u8) Fail!E {
        return try v.optEnum(E, obj, key) orelse v.failAt(key, "missing required field \"{s}\"; expected {s}", .{ key, comptime enumList(E) });
    }

    fn optArray(v: *Validator, obj: ObjectMap, key: []const u8) Fail!?[]Value {
        const value = present(obj, key) orelse return null;
        return switch (value) {
            .array => |arr| arr.items,
            else => v.failAt(key, "\"{s}\" must be an array, got {s}", .{ key, kindName(value) }),
        };
    }

    fn requireArray(v: *Validator, obj: ObjectMap, key: []const u8) Fail![]Value {
        return try v.optArray(obj, key) orelse v.failAt(key, "missing required array field \"{s}\"", .{key});
    }

    fn optObject(v: *Validator, obj: ObjectMap, key: []const u8) Fail!?ObjectMap {
        const value = present(obj, key) orelse return null;
        return switch (value) {
            .object => |o| o,
            else => v.failAt(key, "\"{s}\" must be an object, got {s}", .{ key, kindName(value) }),
        };
    }

    fn rejectStyleKeys(v: *Validator, obj: ObjectMap) Fail!void {
        const banned = [_][]const u8{ "color", "background", "bg", "fg", "style", "css", "class" };
        for (banned) |key| {
            if (obj.contains(key)) return v.failAt(key, "styling key \"{s}\" is not allowed; use a semantic \"tone\" role (" ++ role_list ++ ")", .{key});
        }
    }

    fn child(v: *Validator, obj: ObjectMap, key: []const u8, depth: usize) Fail!void {
        const value = present(obj, key) orelse return v.failAt(key, "missing required scene node \"{s}\"", .{key});
        const mark = try v.pushKey(key);
        try v.node(value, depth + 1);
        v.pop(mark);
    }

    fn children(v: *Validator, obj: ObjectMap, key: []const u8, depth: usize) Fail!void {
        const items = try v.requireArray(obj, key);
        const mark = try v.pushKey(key);
        for (items, 0..) |item, i| {
            const at = try v.pushIndex(i);
            try v.node(item, depth + 1);
            v.pop(at);
        }
        v.pop(mark);
    }

    fn node(v: *Validator, value: Value, depth: usize) Fail!void {
        if (depth > max_depth) return v.fail("scene nesting exceeds {d} levels; flatten with tabs or grid", .{max_depth});
        v.nodes += 1;
        if (v.nodes > max_nodes) return v.fail("scene exceeds {d} nodes", .{max_nodes});
        const obj = try v.object(value, "scene node");
        const type_name = try v.requireString(obj, "type");
        const kind = std.meta.stringToEnum(NodeType, type_name) orelse
            return v.failAt("type", "unknown node type \"{s}\"; expected " ++ node_type_list, .{type_name});
        if (try v.optString(obj, "id")) |id| {
            if (id.len == 0) return v.failAt("id", "\"id\" must not be empty", .{});
            const gop = try v.node_ids.getOrPut(v.alloc, id);
            if (gop.found_existing) return v.failAt("id", "duplicate node id \"{s}\"; node ids must be unique for patching", .{id});
        }
        try v.rejectStyleKeys(obj);
        switch (kind) {
            .stack => {
                _ = try v.optEnum(enum { vertical, horizontal }, obj, "direction");
                _ = try v.optInt(obj, "gap", 0, 64);
                _ = try v.optString(obj, "title");
                try v.children(obj, "children", depth);
            },
            .split => {
                _ = try v.optEnum(enum { horizontal, vertical }, obj, "direction");
                if (try v.optNumber(obj, "ratio")) |ratio| {
                    if (ratio < 0.1 or ratio > 0.9) return v.failAt("ratio", "\"ratio\" must be between 0.1 and 0.9, got {d}", .{ratio});
                }
                try v.child(obj, "primary", depth);
                try v.child(obj, "secondary", depth);
            },
            .grid => {
                _ = try v.optInt(obj, "columns", 1, 6);
                try v.children(obj, "children", depth);
            },
            .tabs => try v.tabs(obj, depth),
            .collapse => {
                _ = try v.requireString(obj, "title");
                _ = try v.optBool(obj, "open");
                try v.child(obj, "content", depth);
            },
            .callout => {
                _ = try v.optRole(obj, "tone");
                _ = try v.optString(obj, "title");
                _ = try v.requireString(obj, "text");
            },
            .text => {
                _ = try v.requireString(obj, "text");
                _ = try v.optRole(obj, "tone");
                _ = try v.optBool(obj, "mono");
            },
            .math => {
                _ = try v.requireNonEmpty(obj, "latex");
                _ = try v.optBool(obj, "display");
                _ = try v.optRole(obj, "tone");
                _ = try v.optString(obj, "label");
            },
            .progress => {
                _ = try v.requireNumber(obj, "value");
                if (try v.optNumber(obj, "max")) |max_val| {
                    if (max_val <= 0) return v.failAt("max", "\"max\" must be positive", .{});
                }
                _ = try v.optString(obj, "label");
                _ = try v.optString(obj, "detail");
                _ = try v.optRole(obj, "tone");
                _ = try v.optBool(obj, "indeterminate");
            },
            .metric_row => try v.eachObject(obj, "items", true, metricItem),
            .kv => {
                _ = try v.optString(obj, "title");
                try v.eachObject(obj, "items", true, kvItem);
            },
            .table => {
                _ = try v.optString(obj, "title");
                _ = try v.optString(obj, "source");
                try v.eachObject(obj, "columns", true, tableColumn);
                try v.eachObject(obj, "rows", false, tableRow);
                _ = try v.optBool(obj, "sortable");
                _ = try v.optBool(obj, "filterable");
                _ = try v.optBool(obj, "selectable");
                try v.optAction(obj, "select_action");
            },
            .log_view => {
                _ = try v.optString(obj, "title");
                _ = try v.optString(obj, "source");
                try v.eachObject(obj, "entries", false, logEntry);
                if (try v.optArray(obj, "levels")) |levels| try v.stringItems("levels", levels);
            },
            .tree => {
                _ = try v.optString(obj, "title");
                const items = try v.requireArray(obj, "nodes");
                const mark = try v.pushKey("nodes");
                try v.treeNodes(items, depth);
                v.pop(mark);
                try v.optAction(obj, "select_action");
            },
            .code => {
                _ = try v.optString(obj, "language");
                _ = try v.optString(obj, "path");
                _ = try v.requireString(obj, "content");
                _ = try v.optInt(obj, "start_line", 1, std.math.maxInt(u32));
                try v.eachObject(obj, "annotations", false, codeAnnotation);
            },
            .diff => {
                _ = try v.requireString(obj, "path");
                _ = try v.requireString(obj, "patch");
            },
            .graph => try v.graph(obj),
            .chart => try v.chart(obj),
            .canvas => try v.canvas(obj),
            .image => {
                _ = try v.requireNonEmpty(obj, "blob_id");
                _ = try v.optString(obj, "alt");
                _ = try v.optString(obj, "caption");
                inline for (.{ "width", "height" }) |key| {
                    if (try v.optNumber(obj, key)) |n| {
                        if (n <= 0) return v.failAt(key, "\"{s}\" must be positive", .{key});
                    }
                }
                if (try v.optNumber(obj, "aspect_ratio")) |ar| {
                    if (ar <= 0 or ar > 100) return v.failAt("aspect_ratio", "\"aspect_ratio\" must be in (0, 100]", .{});
                }
            },
            .controls => {
                _ = try v.optString(obj, "title");
                try v.eachObject(obj, "items", true, controlItem);
            },
        }
    }

    fn eachObject(
        v: *Validator,
        obj: ObjectMap,
        key: []const u8,
        required: bool,
        comptime check: fn (*Validator, ObjectMap) Fail!void,
    ) Fail!void {
        const items = (if (required) try v.requireArray(obj, key) else try v.optArray(obj, key)) orelse return;
        const mark = try v.pushKey(key);
        for (items, 0..) |item, i| {
            const at = try v.pushIndex(i);
            try v.element();
            try check(v, try v.object(item, key));
            v.pop(at);
        }
        v.pop(mark);
    }

    fn stringItems(v: *Validator, key: []const u8, items: []Value) Fail!void {
        const mark = try v.pushKey(key);
        for (items, 0..) |item, i| {
            if (item != .string) {
                _ = try v.pushIndex(i);
                return v.fail("expected a string, got {s}", .{kindName(item)});
            }
        }
        v.pop(mark);
    }

    fn metricItem(v: *Validator, obj: ObjectMap) Fail!void {
        _ = try v.requireString(obj, "label");
        _ = try v.requireString(obj, "value");
        _ = try v.optString(obj, "delta");
        _ = try v.optRole(obj, "tone");
    }

    fn kvItem(v: *Validator, obj: ObjectMap) Fail!void {
        _ = try v.requireString(obj, "key");
        _ = try v.requireString(obj, "value");
        _ = try v.optRole(obj, "tone");
    }

    fn tableColumn(v: *Validator, obj: ObjectMap) Fail!void {
        _ = try v.requireNonEmpty(obj, "key");
        _ = try v.requireString(obj, "label");
        _ = try v.optEnum(enum { left, right, center }, obj, "align");
    }

    fn tableRow(_: *Validator, _: ObjectMap) Fail!void {}

    fn logEntry(v: *Validator, obj: ObjectMap) Fail!void {
        _ = try v.requireString(obj, "message");
        _ = try v.optString(obj, "ts");
        _ = try v.optString(obj, "level");
        _ = try v.optString(obj, "source");
        _ = try v.optObject(obj, "fields");
    }

    fn codeAnnotation(v: *Validator, obj: ObjectMap) Fail!void {
        _ = try v.requireInt(obj, "line", 1, std.math.maxInt(u32));
        _ = try v.optRole(obj, "tone");
        _ = try v.requireString(obj, "text");
    }

    fn tabs(v: *Validator, obj: ObjectMap, depth: usize) Fail!void {
        const items = try v.requireArray(obj, "tabs");
        if (items.len == 0) return v.failAt("tabs", "\"tabs\" needs at least one tab", .{});
        const active = try v.optString(obj, "active");
        var active_found = active == null;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(v.alloc);
        const mark = try v.pushKey("tabs");
        for (items, 0..) |item, i| {
            const at = try v.pushIndex(i);
            const tab = try v.object(item, "tab");
            const id = try v.requireNonEmpty(tab, "id");
            if ((try seen.getOrPut(v.alloc, id)).found_existing) return v.failAt("id", "duplicate tab id \"{s}\"", .{id});
            if (active) |a| active_found = active_found or std.mem.eql(u8, a, id);
            _ = try v.requireString(tab, "label");
            try v.child(tab, "content", depth);
            v.pop(at);
        }
        v.pop(mark);
        if (!active_found) return v.failAt("active", "\"active\" tab \"{s}\" does not match any tab id", .{active.?});
    }

    fn treeNodes(v: *Validator, items: []Value, depth: usize) Fail!void {
        if (depth > max_depth) return v.fail("tree nesting exceeds {d} levels", .{max_depth});
        for (items, 0..) |item, i| {
            const at = try v.pushIndex(i);
            v.nodes += 1;
            if (v.nodes > max_nodes) return v.fail("scene exceeds {d} nodes", .{max_nodes});
            const obj = try v.object(item, "tree node");
            _ = try v.requireNonEmpty(obj, "id");
            _ = try v.requireString(obj, "label");
            _ = try v.optString(obj, "badge");
            _ = try v.optRole(obj, "tone");
            _ = try v.optString(obj, "path");
            _ = try v.optBool(obj, "expanded");
            if (try v.optArray(obj, "children")) |kids| {
                const mark = try v.pushKey("children");
                try v.treeNodes(kids, depth + 1);
                v.pop(mark);
            }
            v.pop(at);
        }
    }

    fn graph(v: *Validator, obj: ObjectMap) Fail!void {
        _ = try v.optString(obj, "title");
        _ = try v.optEnum(GraphLayout, obj, "layout");
        var ids: std.StringHashMapUnmanaged(void) = .empty;
        defer ids.deinit(v.alloc);
        const nodes = try v.requireArray(obj, "nodes");
        var mark = try v.pushKey("nodes");
        for (nodes, 0..) |item, i| {
            const at = try v.pushIndex(i);
            try v.element();
            const n = try v.object(item, "graph node");
            const id = try v.requireNonEmpty(n, "id");
            if ((try ids.getOrPut(v.alloc, id)).found_existing) return v.failAt("id", "duplicate graph node id \"{s}\"", .{id});
            _ = try v.requireString(n, "label");
            _ = try v.optString(n, "sublabel");
            _ = try v.optString(n, "cluster");
            _ = try v.optRole(n, "tone");
            _ = try v.optBool(n, "active");
            _ = try v.optObject(n, "meta");
            v.pop(at);
        }
        v.pop(mark);
        const edges = try v.requireArray(obj, "edges");
        mark = try v.pushKey("edges");
        for (edges, 0..) |item, i| {
            const at = try v.pushIndex(i);
            try v.element();
            const e = try v.object(item, "graph edge");
            inline for (.{ "from", "to" }) |key| {
                const end = try v.requireString(e, key);
                if (!ids.contains(end)) return v.failAt(key, "edge endpoint \"{s}\" does not match any graph node id", .{end});
            }
            _ = try v.optString(e, "label");
            _ = try v.optBool(e, "dashed");
            _ = try v.optRole(e, "tone");
            v.pop(at);
        }
        v.pop(mark);
        try v.optAction(obj, "select_action");
    }

    fn chart(v: *Validator, obj: ObjectMap) Fail!void {
        _ = try v.optString(obj, "title");
        _ = try v.requireEnum(ChartKind, obj, "kind");
        _ = try v.optString(obj, "x_label");
        _ = try v.optString(obj, "y_label");
        const series = try v.requireArray(obj, "series");
        const mark = try v.pushKey("series");
        for (series, 0..) |item, i| {
            const at = try v.pushIndex(i);
            const s = try v.object(item, "series");
            _ = try v.requireString(s, "name");
            _ = try v.optRole(s, "tone");
            const points = try v.requireArray(s, "points");
            const pmark = try v.pushKey("points");
            for (points, 0..) |pitem, j| {
                const pat = try v.pushIndex(j);
                try v.element();
                const p = try v.object(pitem, "point");
                const x = present(p, "x") orelse return v.failAt("x", "missing required field \"x\" (number or string)", .{});
                if (x != .string and numberOf(x) == null) return v.failAt("x", "\"x\" must be a number or string, got {s}", .{kindName(x)});
                _ = try v.requireNumber(p, "y");
                _ = try v.optNumber(p, "y2");
                _ = try v.optString(p, "label");
                _ = try v.optNumber(p, "value");
                v.pop(pat);
            }
            v.pop(pmark);
            v.pop(at);
        }
        v.pop(mark);
    }

    fn canvas(v: *Validator, obj: ObjectMap) Fail!void {
        _ = try v.optString(obj, "title");
        inline for (.{ "width", "height" }) |key| {
            const n = try v.requireNumber(obj, key);
            if (n <= 0 or n > 4096) return v.failAt(key, "\"{s}\" must be in (0, 4096], got {d}", .{ key, n });
        }
        try v.eachObject(obj, "shapes", true, shape);
        try v.optAction(obj, "click_action");
    }

    fn shape(v: *Validator, obj: ObjectMap) Fail!void {
        const kind = try v.requireEnum(ShapeKind, obj, "kind");
        inline for (.{ "x", "y", "x2", "y2", "w", "h", "r" }) |key| _ = try v.optNumber(obj, key);
        if (try v.optNumber(obj, "stroke_width")) |w| {
            if (w < 0 or w > 64) return v.failAt("stroke_width", "\"stroke_width\" must be between 0 and 64", .{});
        }
        _ = try v.optString(obj, "text");
        _ = try v.optRole(obj, "fill");
        _ = try v.optRole(obj, "stroke");
        _ = try v.optString(obj, "hit_id");
        _ = try v.optString(obj, "label");
        var point_count: usize = 0;
        if (try v.optArray(obj, "points")) |points| {
            point_count = points.len;
            const mark = try v.pushKey("points");
            for (points, 0..) |p, i| {
                try v.element();
                const ok = p == .array and p.array.items.len == 2 and numberOf(p.array.items[0]) != null and numberOf(p.array.items[1]) != null;
                if (!ok) {
                    _ = try v.pushIndex(i);
                    return v.fail("point must be a [x, y] pair of numbers", .{});
                }
            }
            v.pop(mark);
        }
        switch (kind) {
            .rect => try v.requireNumbers(obj, &.{ "x", "y", "w", "h" }),
            .circle => try v.requireNumbers(obj, &.{ "x", "y", "r" }),
            .line, .arrow => try v.requireNumbers(obj, &.{ "x", "y", "x2", "y2" }),
            .polyline => if (point_count < 2) return v.failAt("points", "polyline needs at least 2 points", .{}),
            .polygon => if (point_count < 3) return v.failAt("points", "polygon needs at least 3 points", .{}),
            .text => {
                try v.requireNumbers(obj, &.{ "x", "y" });
                _ = try v.requireString(obj, "text");
            },
        }
    }

    fn requireNumbers(v: *Validator, obj: ObjectMap, keys: []const []const u8) Fail!void {
        for (keys) |key| _ = try v.requireNumber(obj, key);
    }

    fn controlItem(v: *Validator, obj: ObjectMap) Fail!void {
        const kind = try v.requireEnum(ControlKind, obj, "kind");
        const id = try v.requireNonEmpty(obj, "id");
        if ((try v.control_ids.getOrPut(v.alloc, id)).found_existing) return v.failAt("id", "duplicate control id \"{s}\"; control ids key the visual state", .{id});
        if (kind == .stepper) {
            _ = try v.optString(obj, "label");
        } else {
            _ = try v.requireString(obj, "label");
        }
        switch (kind) {
            .button => {
                _ = try v.optEnum(enum { primary, secondary, ghost, destructive }, obj, "variant");
                _ = try v.optBool(obj, "disabled");
                try v.requireAction(obj, "action");
            },
            .toggle, .checkbox => {
                _ = try v.requireBool(obj, "value");
                try v.optAction(obj, "action");
            },
            .slider => {
                const min = try v.requireNumber(obj, "min");
                const max = try v.requireNumber(obj, "max");
                if (min >= max) return v.failAt("max", "\"max\" must be greater than \"min\"", .{});
                if (try v.optNumber(obj, "step")) |step| {
                    if (step <= 0) return v.failAt("step", "\"step\" must be positive", .{});
                }
                const value = try v.requireNumber(obj, "value");
                if (value < min or value > max) return v.failAt("value", "\"value\" {d} is outside [{d}, {d}]", .{ value, min, max });
                try v.optAction(obj, "action");
            },
            .select, .radio => {
                const options = try v.requireArray(obj, "options");
                if (options.len == 0) return v.failAt("options", "\"options\" needs at least one option", .{});
                const value = try v.requireString(obj, "value");
                var matched = false;
                const mark = try v.pushKey("options");
                for (options, 0..) |item, i| {
                    const at = try v.pushIndex(i);
                    const opt = try v.object(item, "option");
                    const ov = try v.requireString(opt, "value");
                    _ = try v.requireString(opt, "label");
                    matched = matched or std.mem.eql(u8, ov, value);
                    v.pop(at);
                }
                v.pop(mark);
                if (!matched) return v.failAt("value", "\"value\" \"{s}\" does not match any option value", .{value});
                try v.optAction(obj, "action");
            },
            .text_input => {
                _ = try v.optString(obj, "value");
                _ = try v.optString(obj, "placeholder");
                _ = try v.optBool(obj, "secret");
                try v.optAction(obj, "action");
            },
            .stepper => {
                const step = try v.requireInt(obj, "step", 0, std.math.maxInt(u32));
                if (try v.optInt(obj, "total", 0, std.math.maxInt(u32))) |total| {
                    if (step > total) return v.failAt("step", "\"step\" {d} exceeds \"total\" {d}", .{ step, total });
                }
                _ = try v.optBool(obj, "playing");
                _ = try v.optBool(obj, "can_play");
                try v.requireAction(obj, "action");
            },
        }
    }

    fn requireAction(v: *Validator, obj: ObjectMap, key: []const u8) Fail!void {
        if (present(obj, key) == null) return v.failAt(key, "missing required action \"{s}\"", .{key});
        try v.optAction(obj, key);
    }

    fn optAction(v: *Validator, obj: ObjectMap, key: []const u8) Fail!void {
        const value = present(obj, key) orelse return;
        const mark = try v.pushKey(key);
        const action = try v.object(value, "action");
        switch (try v.requireEnum(ActionKind, action, "kind")) {
            .dispatch => _ = try v.requireNonEmpty(action, "event"),
            .submit => {
                _ = try v.requireNonEmpty(action, "action_id");
                _ = try v.requireString(action, "label");
                _ = try v.optBool(action, "include_state");
            },
        }
        v.pop(mark);
    }
};

fn enumList(comptime E: type) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (std.meta.fieldNames(E), 0..) |name, i| out = out ++ (if (i == 0) "" else "|") ++ name;
        return out;
    }
}

pub fn kindName(value: Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "boolean",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

/// Finite numeric value of a JSON number, else null.
pub fn numberOf(value: Value) ?f64 {
    const n: f64 = switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(n)) n else null;
}

/// ESC, the C1 CSI introducer (U+009B), and the raw C1 byte.
fn hasTerminalEscape(s: []const u8) bool {
    return std.mem.findScalar(u8, s, 0x1b) != null or std.mem.find(u8, s, "\u{9b}") != null;
}

fn looksLikeRawColor(s: []const u8) bool {
    if (s.len > 0 and s[0] == '#') return true;
    inline for (.{ "rgb(", "rgba(", "hsl(", "hsla(", "oklch(" }) |prefix| {
        if (std.ascii.startsWithIgnoreCase(s, prefix)) return true;
    }
    return false;
}

/// True when any `text_input` control in the scene has `secret: true`.
pub fn hasSecretControls(value: Value) bool {
    var found = false;
    walkControls(value, 0, &found, struct {
        fn visit(found_ptr: *bool, item: ObjectMap) void {
            if (isSecretControl(item)) found_ptr.* = true;
        }
    }.visit);
    return found;
}

pub fn isSecretControl(item: ObjectMap) bool {
    const kind = item.get("kind") orelse return false;
    const secret = item.get("secret") orelse return false;
    return kind == .string and std.mem.eql(u8, kind.string, "text_input") and secret == .bool and secret.bool;
}

/// Visit every control item object of every `controls` node.
pub fn walkControls(value: Value, depth: usize, ctx: anytype, comptime visit: fn (@TypeOf(ctx), ObjectMap) void) void {
    if (depth > max_depth) return;
    const obj = switch (value) {
        .object => |o| o,
        else => return,
    };
    if (nodeType(obj) == .controls) {
        if (obj.get("items")) |items| if (items == .array) for (items.array.items) |item| {
            if (item == .object) visit(ctx, item.object);
        };
    }
    var it = ChildIterator.init(obj);
    while (it.next()) |child| walkControls(child.*, depth + 1, ctx, visit);
}

/// The control item whose `id` equals `control_id`, mutable in place.
pub fn findControlPtr(root: *Value, control_id: []const u8) ?*ObjectMap {
    return findControlDepth(root, control_id, 0);
}

fn findControlDepth(node: *Value, control_id: []const u8, depth: usize) ?*ObjectMap {
    if (depth > max_depth or node.* != .object) return null;
    if (nodeType(node.object) == .controls) {
        if (node.object.getPtr("items")) |list| if (list.* == .array) for (list.array.items) |*item| {
            if (item.* != .object) continue;
            const id = item.object.get("id") orelse continue;
            if (id == .string and std.mem.eql(u8, id.string, control_id)) return &item.object;
        };
    }
    var it = ChildIterator.init(node.object);
    while (it.next()) |child| if (findControlDepth(child, control_id, depth + 1)) |found| return found;
    return null;
}

/// Drop the `value` of every secret `text_input` so secrets never persist
/// with the scene.
pub fn stripSecretValues(node: *Value) void {
    stripSecretDepth(node, 0);
}

fn stripSecretDepth(node: *Value, depth: usize) void {
    if (depth > max_depth or node.* != .object) return;
    if (nodeType(node.object) == .controls) {
        if (node.object.getPtr("items")) |list| if (list.* == .array) for (list.array.items) |*item| {
            if (item.* == .object and isSecretControl(item.object)) _ = item.object.orderedRemove("value");
        };
    }
    var it = ChildIterator.init(node.object);
    while (it.next()) |child| stripSecretDepth(child, depth + 1);
}

/// Every `image` node's `blob_id`, borrowed from `value`; caller frees the slice.
pub fn collectBlobIds(alloc: Allocator, value: Value) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(alloc);
    try collectBlobs(alloc, value, 0, &out);
    return out.toOwnedSlice(alloc);
}

fn collectBlobs(alloc: Allocator, value: Value, depth: usize, out: *std.ArrayList([]const u8)) Allocator.Error!void {
    if (depth > max_depth) return;
    const obj = switch (value) {
        .object => |o| o,
        else => return,
    };
    if (nodeType(obj) == .image) {
        if (obj.get("blob_id")) |id| if (id == .string) try out.append(alloc, id.string);
    }
    var it = ChildIterator.init(obj);
    while (it.next()) |child| try collectBlobs(alloc, child.*, depth + 1, out);
}

fn nodeType(obj: ObjectMap) ?NodeType {
    const t = obj.get("type") orelse return null;
    return if (t == .string) std.meta.stringToEnum(NodeType, t.string) else null;
}

fn nodeIdOf(value: Value) ?[]const u8 {
    if (value != .object) return null;
    const id = value.object.get("id") orelse return null;
    return if (id == .string) id.string else null;
}

/// Walks the SceneNode child slots of one node: `children` arrays, split
/// `primary`/`secondary`, collapse `content`, and each tab's `content`.
const ChildIterator = struct {
    obj: ObjectMap,
    stage: u8 = 0,
    index: usize = 0,

    fn init(obj: ObjectMap) ChildIterator {
        return .{ .obj = obj };
    }

    fn next(it: *ChildIterator) ?*Value {
        return (it.nextSlot() orelse return null).value;
    }

    const Slot = struct { value: *Value, array: ?*std.json.Array, index: usize };

    fn nextSlot(it: *ChildIterator) ?Slot {
        const t = nodeType(it.obj) orelse return null;
        switch (t) {
            .stack, .grid => {
                const arr = arrayPtr(it.obj, "children") orelse return null;
                if (it.index >= arr.items.len) return null;
                defer it.index += 1;
                return .{ .value = &arr.items[it.index], .array = arr, .index = it.index };
            },
            .split => while (it.stage < 2) {
                defer it.stage += 1;
                const key = if (it.stage == 0) "primary" else "secondary";
                if (it.obj.getPtr(key)) |ptr| return .{ .value = ptr, .array = null, .index = 0 };
            } else return null,
            .collapse => {
                if (it.stage > 0) return null;
                it.stage = 1;
                const ptr = it.obj.getPtr("content") orelse return null;
                return .{ .value = ptr, .array = null, .index = 0 };
            },
            .tabs => {
                const arr = arrayPtr(it.obj, "tabs") orelse return null;
                while (it.index < arr.items.len) {
                    defer it.index += 1;
                    const tab = &arr.items[it.index];
                    if (tab.* != .object) continue;
                    if (tab.object.getPtr("content")) |ptr| return .{ .value = ptr, .array = null, .index = 0 };
                }
                return null;
            },
            else => return null,
        }
    }

    fn arrayPtr(obj: ObjectMap, key: []const u8) ?*std.json.Array {
        const ptr = obj.getPtr(key) orelse return null;
        return switch (ptr.*) {
            .array => |*arr| arr,
            else => null,
        };
    }
};

/// The scene node whose `id` equals `node_id`, borrowed from `value`.
pub fn findNodeById(value: Value, node_id: []const u8) ?Value {
    var root = value;
    const loc = findLocation(&root, node_id) orelse return null;
    return loc.node.*;
}

const Location = struct {
    node: *Value,
    /// Owning `children` array, or null for the root and single-node slots.
    parent: ?*std.json.Array,
    index: usize,
    is_root: bool,
};

fn findLocation(root: *Value, node_id: []const u8) ?Location {
    if (nodeIdOf(root.*)) |id| if (std.mem.eql(u8, id, node_id)) return .{ .node = root, .parent = null, .index = 0, .is_root = true };
    return findBelow(root, node_id, 0);
}

fn findBelow(node: *Value, node_id: []const u8, depth: usize) ?Location {
    if (depth > max_depth or node.* != .object) return null;
    var it = ChildIterator.init(node.object);
    while (it.nextSlot()) |slot| {
        if (nodeIdOf(slot.value.*)) |id| if (std.mem.eql(u8, id, node_id)) return .{ .node = slot.value, .parent = slot.array, .index = slot.index, .is_root = false };
        if (findBelow(slot.value, node_id, depth + 1)) |loc| return loc;
    }
    return null;
}

/// Deep copy of a JSON value into `alloc`.
pub fn cloneValue(alloc: Allocator, value: Value) error{ OutOfMemory, TooDeep }!Value {
    return cloneDepth(alloc, value, 0);
}

fn cloneDepth(alloc: Allocator, value: Value, depth: usize) error{ OutOfMemory, TooDeep }!Value {
    if (depth > max_value_depth) return error.TooDeep;
    return switch (value) {
        .null, .bool, .integer, .float => value,
        .number_string => |s| .{ .number_string = try alloc.dupe(u8, s) },
        .string => |s| .{ .string = try alloc.dupe(u8, s) },
        .array => |arr| blk: {
            var out = std.json.Array.init(alloc);
            try out.ensureTotalCapacity(arr.items.len);
            for (arr.items) |item| out.appendAssumeCapacity(try cloneDepth(alloc, item, depth + 1));
            break :blk .{ .array = out };
        },
        .object => |obj| blk: {
            var out: ObjectMap = .empty;
            try out.ensureTotalCapacity(alloc, obj.count());
            var it = obj.iterator();
            while (it.next()) |entry| {
                out.putAssumeCapacity(try alloc.dupe(u8, entry.key_ptr.*), try cloneDepth(alloc, entry.value_ptr.*, depth + 1));
            }
            break :blk .{ .object = out };
        },
    };
}

/// RFC 7386 JSON merge patch: objects merge recursively, `null` deletes.
pub fn mergePatch(alloc: Allocator, target: *Value, patch: Value) error{ OutOfMemory, TooDeep }!void {
    return mergeDepth(alloc, target, patch, 0);
}

fn mergeDepth(alloc: Allocator, target: *Value, patch: Value, depth: usize) error{ OutOfMemory, TooDeep }!void {
    if (depth > max_value_depth) return error.TooDeep;
    if (patch != .object) {
        target.* = try cloneDepth(alloc, patch, depth);
        return;
    }
    if (target.* != .object) target.* = .{ .object = .empty };
    var it = patch.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (entry.value_ptr.* == .null) {
            _ = target.object.orderedRemove(key);
        } else if (target.object.getPtr(key)) |existing| {
            try mergeDepth(alloc, existing, entry.value_ptr.*, depth + 1);
        } else {
            var fresh: Value = .null;
            try mergeDepth(alloc, &fresh, entry.value_ptr.*, depth + 1);
            try target.object.put(alloc, try alloc.dupe(u8, key), fresh);
        }
    }
}

pub const PatchResult = struct {
    applied: usize = 0,
    scene_changed: bool = false,
    state_changed: bool = false,
    /// Set when an op or the resulting scene is invalid; scene and state may
    /// then be partially modified, so callers patch a private copy.
    diagnostic: ?Diagnostic = null,
};

const PatchOp = enum { set_props, replace_node, append_child, remove_node, merge_state };

/// Apply `ops` (an array of patch operations) to `scene_val` and
/// `state_val`, then re-validate the scene. `alloc` must own both trees
/// (typically their arena); new values are deep-copied into it.
pub fn applyPatchOps(alloc: Allocator, scene_val: *Value, state_val: *Value, ops: Value) Allocator.Error!PatchResult {
    var result: PatchResult = .{};
    const items = switch (ops) {
        .array => |arr| arr.items,
        else => {
            result.diagnostic = try Diagnostic.init(alloc, "$.ops", "\"ops\" must be an array of patch operations", .{});
            return result;
        },
    };
    if (items.len > max_patch_ops) {
        result.diagnostic = try Diagnostic.init(alloc, "$.ops", "at most {d} patch operations per call", .{max_patch_ops});
        return result;
    }
    var path_buf: [32]u8 = undefined;
    for (items, 0..) |item, i| {
        const path = std.fmt.bufPrint(&path_buf, "$.ops[{d}]", .{i}) catch unreachable;
        if (try applyOne(alloc, scene_val, state_val, item, path, &result)) |diag| {
            result.diagnostic = diag;
            return result;
        }
        result.applied += 1;
    }
    if (result.scene_changed) {
        try normalizeScene(alloc, scene_val);
        if (try validateScene(alloc, scene_val.*)) |diag| {
            defer diag.deinit(alloc);
            result.diagnostic = try Diagnostic.init(alloc, diag.path, "scene invalid after patch: {s}", .{diag.message});
        }
    }
    return result;
}

fn applyOne(alloc: Allocator, scene: *Value, state: *Value, item: Value, path: []const u8, result: *PatchResult) Allocator.Error!?Diagnostic {
    if (item != .object) return try Diagnostic.init(alloc, path, "patch operation must be an object", .{});
    const obj = item.object;
    const op_val = obj.get("op") orelse return try Diagnostic.init(alloc, path, "missing \"op\"; expected " ++ comptime enumList(PatchOp), .{});
    const op = (if (op_val == .string) std.meta.stringToEnum(PatchOp, op_val.string) else null) orelse
        return try Diagnostic.init(alloc, path, "unknown \"op\"; expected " ++ comptime enumList(PatchOp), .{});
    if (op == .merge_state) {
        const patch = obj.get("patch") orelse return try Diagnostic.init(alloc, path, "merge_state needs a \"patch\" object", .{});
        if (patch != .object) return try Diagnostic.init(alloc, path, "merge_state \"patch\" must be an object", .{});
        mergePatch(alloc, state, patch) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooDeep => return try Diagnostic.init(alloc, path, "merge_state patch nesting exceeds {d} levels", .{max_value_depth}),
        };
        result.state_changed = true;
        return null;
    }
    const id_val = obj.get("node_id") orelse .null;
    if (id_val != .string) return try Diagnostic.init(alloc, path, "{s} needs a string \"node_id\"", .{@tagName(op)});
    const node_id = id_val.string;
    const loc = findLocation(scene, node_id) orelse return try Diagnostic.init(alloc, path, "no scene node has id \"{s}\"", .{node_id});
    result.scene_changed = true;
    switch (op) {
        .set_props => {
            const props = obj.get("props") orelse .null;
            if (props != .object) return try Diagnostic.init(alloc, path, "set_props needs a \"props\" object", .{});
            if (loc.node.* != .object) return try Diagnostic.init(alloc, path, "node \"{s}\" is not an object", .{node_id});
            var it = props.object.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                if (std.mem.eql(u8, key, "type") or std.mem.eql(u8, key, "id")) {
                    return try Diagnostic.init(alloc, path, "set_props cannot change \"{s}\"; use replace_node", .{key});
                }
                if (entry.value_ptr.* == .null) {
                    _ = loc.node.object.orderedRemove(key);
                    continue;
                }
                const copy = cloneValue(alloc, entry.value_ptr.*) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooDeep => return try Diagnostic.init(alloc, path, "prop \"{s}\" nesting is too deep", .{key}),
                };
                const gop = try loc.node.object.getOrPut(alloc, key);
                if (!gop.found_existing) gop.key_ptr.* = try alloc.dupe(u8, key);
                gop.value_ptr.* = copy;
            }
        },
        .replace_node, .append_child => {
            const key = if (op == .replace_node) "node" else "child";
            const new_node = obj.get(key) orelse .null;
            if (new_node != .object) return try Diagnostic.init(alloc, path, "{s} needs a \"{s}\" scene node object", .{ @tagName(op), key });
            const copy = cloneValue(alloc, new_node) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooDeep => return try Diagnostic.init(alloc, path, "\"{s}\" nesting is too deep", .{key}),
            };
            if (op == .replace_node) {
                loc.node.* = copy;
            } else {
                const kids = if (loc.node.* == .object) loc.node.object.getPtr("children") else null;
                if (kids == null or kids.?.* != .array) {
                    return try Diagnostic.init(alloc, path, "append_child target \"{s}\" must be a stack or grid with \"children\"", .{node_id});
                }
                try kids.?.array.append(copy);
            }
        },
        .remove_node => {
            if (loc.is_root) return try Diagnostic.init(alloc, path, "cannot remove the root node; use replace_node", .{});
            const parent = loc.parent orelse
                return try Diagnostic.init(alloc, path, "node \"{s}\" fills a required slot; use replace_node instead", .{node_id});
            _ = parent.orderedRemove(loc.index);
        },
        .merge_state => unreachable,
    }
    return null;
}

const testing = std.testing;

fn parseTest(arena: Allocator, text: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, text, .{ .allocate = .alloc_always });
}

fn expectValid(text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const value = try parseTest(arena.allocator(), text);
    if (try validateScene(testing.allocator, value)) |diag| {
        defer diag.deinit(testing.allocator);
        std.debug.print("unexpected diagnostic at {s}: {s}\n", .{ diag.path, diag.message });
        return error.TestUnexpectedResult;
    }
}

fn expectInvalid(text: []const u8, path: []const u8, needle: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const value = try parseTest(arena.allocator(), text);
    const diag = (try validateScene(testing.allocator, value)) orelse return error.TestExpectedInvalid;
    defer diag.deinit(testing.allocator);
    try testing.expectEqualStrings(path, diag.path);
    if (std.mem.find(u8, diag.message, needle) == null) {
        std.debug.print("message \"{s}\" lacks \"{s}\"\n", .{ diag.message, needle });
        return error.TestUnexpectedResult;
    }
}

const all_nodes_scene =
    \\{"type":"stack","id":"root","direction":"vertical","gap":8,"title":"All","children":[
    \\ {"type":"split","id":"sp","ratio":0.4,"primary":{"type":"text","text":"left","tone":"muted","mono":true},
    \\   "secondary":{"type":"grid","columns":2,"children":[{"type":"callout","tone":"warn","title":"T","text":"careful"}]}},
    \\ {"type":"tabs","id":"tb","active":"a","tabs":[{"id":"a","label":"A","content":{"type":"collapse","title":"More","open":false,
    \\   "content":{"type":"metric_row","items":[{"label":"p50","value":"12ms","delta":"-3","tone":"good"}]}}}]},
    \\ {"type":"kv","items":[{"key":"k","value":"v","tone":"series_3"}]},
    \\ {"type":"table","id":"tbl","source":"rows","columns":[{"key":"a","label":"A","align":"right"}],"rows":[{"a":1}],
    \\   "sortable":true,"select_action":{"kind":"submit","action_id":"pick","label":"Pick","include_state":true}},
    \\ {"type":"log_view","entries":[{"ts":"1","level":"info","message":"hello","fields":{"x":1}}],"levels":["info"]},
    \\ {"type":"tree","nodes":[{"id":"n1","label":"src","children":[{"id":"n2","label":"main.zig","tone":"accent"}]}]},
    \\ {"type":"code","language":"zig","content":"const x = 1;","start_line":3,"annotations":[{"line":3,"text":"here"}]},
    \\ {"type":"diff","path":"a.zig","patch":"@@ -1 +1 @@"},
    \\ {"type":"graph","layout":"layered","nodes":[{"id":"a","label":"A"},{"id":"b","label":"B","active":true}],
    \\   "edges":[{"from":"a","to":"b","dashed":true}],"select_action":{"kind":"dispatch","event":"select"}},
    \\ {"type":"chart","kind":"line","series":[{"name":"s","points":[{"x":1,"y":2},{"x":"b","y":3,"y2":4}]}]},
    \\ {"type":"canvas","width":100,"height":50,"shapes":[{"kind":"rect","x":0,"y":0,"w":10,"h":10,"fill":"accent"},
    \\   {"kind":"polygon","points":[[0,0],[5,5],[0,5]]},{"kind":"text","x":1,"y":1,"text":"hi"}]},
    \\ {"type":"image","blob_id":"blob-1","alt":"pic","aspect_ratio":1.777,"caption":"Preview"},
    \\ {"type":"math","id":"eq1","latex":"f(x) = ax^2 + bx + c","display":true,"tone":"accent"},
    \\ {"type":"progress","id":"pg1","label":"Build","value":72,"max":100,"detail":"72%","tone":"good"},
    \\ {"type":"controls","id":"ctl","items":[
    \\   {"kind":"button","id":"go","label":"Go","variant":"primary","action":{"kind":"dispatch","event":"go"}},
    \\   {"kind":"toggle","id":"t","label":"T","value":true},
    \\   {"kind":"slider","id":"s","label":"S","min":0,"max":10,"step":1,"value":5},
    \\   {"kind":"select","id":"sel","label":"Sel","options":[{"value":"a","label":"A"}],"value":"a"},
    \\   {"kind":"checkbox","id":"c","label":"C","value":false},
    \\   {"kind":"radio","id":"r","label":"R","options":[{"value":"x","label":"X"}],"value":"x"},
    \\   {"kind":"text_input","id":"pw","label":"Password","secret":true},
    \\   {"kind":"stepper","id":"st","step":1,"total":5,"action":{"kind":"dispatch","event":"step"}}]}
    \\]}
;

test "visual schema accepts every scene node type" {
    try expectValid(all_nodes_scene);
}

test "visual schema rejects raw colors, ANSI escapes, and bad structure with paths" {
    try expectInvalid(
        \\{"type":"text","text":"x","tone":"#ff0000"}
    , "$.tone", "raw color");
    try expectInvalid(
        \\{"type":"text","text":"x","tone":"rgb(1,2,3)"}
    , "$.tone", "semantic role");
    try expectInvalid(
        \\{"type":"stack","children":[{"type":"text","text":"\u001b[31mred"}]}
    , "$.children[0].text", "terminal escape");
    try expectInvalid(
        \\{"type":"text","text":"x","color":"red"}
    , "$.color", "styling key");
    try expectInvalid(
        \\{"type":"bogus"}
    , "$.type", "unknown node type");
    try expectInvalid(
        \\{"type":"split","ratio":0.95,"primary":{"type":"text","text":"a"},"secondary":{"type":"text","text":"b"}}
    , "$.ratio", "0.1 and 0.9");
    try expectInvalid(
        \\{"type":"grid","columns":7,"children":[]}
    , "$.columns", "between 1 and 6");
    try expectInvalid(
        \\{"type":"graph","nodes":[{"id":"a","label":"A"}],"edges":[{"from":"a","to":"z"}]}
    , "$.edges[0].to", "does not match");
    try expectInvalid(
        \\{"type":"controls","items":[{"kind":"slider","id":"s","label":"S","min":0,"max":1,"value":3}]}
    , "$.items[0].value", "outside");
    try expectInvalid(
        \\{"type":"controls","items":[{"kind":"button","id":"b","label":"B","action":{"kind":"dispatch"}}]}
    , "$.items[0].action.event", "missing required");
    try expectInvalid(
        \\{"type":"stack","children":[{"type":"text","id":"x","text":"a"},{"type":"text","id":"x","text":"b"}]}
    , "$.children[1].id", "duplicate node id");
    try expectInvalid(
        \\{"type":"canvas","width":10,"height":10,"shapes":[{"kind":"polygon","points":[[0,0],[1,1]]}]}
    , "$.shapes[0].points", "at least 3");
}

test "visual schema enforces the nesting depth cap" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for (0..max_depth) |_| try buf.appendSlice(testing.allocator, "{\"type\":\"stack\",\"children\":[");
    try buf.appendSlice(testing.allocator, "{\"type\":\"text\",\"text\":\"deep\"}");
    for (0..max_depth) |_| try buf.appendSlice(testing.allocator, "]}");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const value = try parseTest(arena.allocator(), buf.items);
    const diag = (try validateScene(testing.allocator, value)) orelse return error.TestExpectedInvalid;
    defer diag.deinit(testing.allocator);
    try testing.expect(std.mem.find(u8, diag.message, "nesting exceeds") != null);
}

test "visual schema helpers find nodes, blobs, and secret controls" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const value = try parseTest(arena.allocator(), all_nodes_scene);
    try testing.expect(hasSecretControls(value));
    const blobs = try collectBlobIds(testing.allocator, value);
    defer testing.allocator.free(blobs);
    try testing.expectEqual(@as(usize, 1), blobs.len);
    try testing.expectEqualStrings("blob-1", blobs[0]);
    const found = findNodeById(value, "tbl") orelse return error.TestExpectedNode;
    try testing.expectEqualStrings("table", found.object.get("type").?.string);
    try testing.expect(findNodeById(value, "ctl") != null);
    try testing.expect(findNodeById(value, "missing") == null);
    const plain = try parseTest(arena.allocator(), "{\"type\":\"text\",\"text\":\"x\"}");
    try testing.expect(!hasSecretControls(plain));
}

test "visual schema patch ops apply by node id and revalidate" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var scene = try parseTest(a,
        \\{"type":"stack","id":"root","children":[{"type":"text","id":"t","text":"old"},{"type":"text","id":"gone","text":"x"}]}
    );
    var state = try parseTest(a, "{\"n\":1,\"keep\":true}");
    const ops = try parseTest(a,
        \\[{"op":"set_props","node_id":"t","props":{"text":"new","tone":"good"}},
        \\ {"op":"append_child","node_id":"root","child":{"type":"callout","id":"c","text":"hi"}},
        \\ {"op":"remove_node","node_id":"gone"},
        \\ {"op":"replace_node","node_id":"c","node":{"type":"text","id":"c2","text":"replaced"}},
        \\ {"op":"merge_state","patch":{"n":2,"keep":null,"nested":{"a":1}}}]
    );
    const result = try applyPatchOps(a, &scene, &state, ops);
    try testing.expect(result.diagnostic == null);
    try testing.expectEqual(@as(usize, 5), result.applied);
    const kids = scene.object.get("children").?.array.items;
    try testing.expectEqual(@as(usize, 2), kids.len);
    try testing.expectEqualStrings("new", kids[0].object.get("text").?.string);
    try testing.expectEqualStrings("c2", kids[1].object.get("id").?.string);
    try testing.expectEqual(@as(i64, 2), state.object.get("n").?.integer);
    try testing.expect(state.object.get("keep") == null);
    try testing.expect(state.object.get("nested").? == .object);

    const bad = try parseTest(a,
        \\[{"op":"set_props","node_id":"t","props":{"tone":"#123456"}}]
    );
    const rejected = try applyPatchOps(a, &scene, &state, bad);
    try testing.expect(rejected.diagnostic != null);
    try testing.expectEqualStrings("$.children[0].tone", rejected.diagnostic.?.path);

    const missing = try parseTest(a,
        \\[{"op":"remove_node","node_id":"nope"}]
    );
    const not_found = try applyPatchOps(a, &scene, &state, missing);
    try testing.expectEqualStrings("$.ops[0]", not_found.diagnostic.?.path);
    const root_remove = try parseTest(a,
        \\[{"op":"remove_node","node_id":"root"}]
    );
    try testing.expect((try applyPatchOps(a, &scene, &state, root_remove)).diagnostic != null);
}

test "visual schema normalizeScene canonicalizes common LLM field aliases" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var value = try parseTest(a,
        \\{"type":"stack","children":[
        \\  {"type":"text","content":"hello"},
        \\  {"type":"math","formula":"E = mc^2"},
        \\  {"type":"chart","kind":"bar","series":[{"name":"count","data":[{"x":"a","y":1}]}]},
        \\  {"type":"canvas","width":200,"height":100,"shapes":[
        \\    {"kind":"circle","cx":50,"cy":50,"r":10,"fill":"good"},
        \\    {"kind":"rect","x":10,"y":10,"width":20,"height":30},
        \\    {"kind":"line","x1":0,"y1":0,"x2":100,"y2":50}
        \\  ]},
        \\  {"type":"table","columns":["Name","Count"],"rows":[{"Name":"a","Count":1}]},
        \\  {"type":"collapse","title":"More","child":{"type":"metric_row","metrics":[{"label":"x","value":"1"}]}}
        \\]}
    );
    try normalizeScene(a, &value);
    const diag = try validateScene(testing.allocator, value);
    if (diag) |d| {
        defer d.deinit(testing.allocator);
        std.debug.print("unexpected diagnostic at {s}: {s}\n", .{ d.path, d.message });
        return error.TestUnexpectedResult;
    }
}
