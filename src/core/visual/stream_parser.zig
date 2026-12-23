//! Progressive partial-JSON extractor for streaming visuals.
//! Turns an incomplete prefix of `visual` tool call arguments or an inline
//! `<reirin-visual>` body into a validated partial `VisualProjection` without
//! ever leaking raw tags, broken JSON, or half-streamed JavaScript.

const std = @import("std");
const schema = @import("schema.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;

pub const Action = enum { create, update, patch, close };

pub const PartialVisual = struct {
    action: Action = .create,
    visual_id: ?[]u8 = null,
    title: ?[]u8 = null,
    summary: ?[]u8 = null,
    placement: ?schema.Placement = null,
    mode: ?schema.Mode = null,
    tick_ms: ?u64 = null,
    scene_json: ?[]u8 = null,
    state_json: ?[]u8 = null,
    script: ?[]u8 = null,
    has_incomplete_script: bool = false,
    is_complete_json: bool = false,

    pub fn deinit(self: *PartialVisual, alloc: Allocator) void {
        if (self.visual_id) |v| alloc.free(v);
        if (self.title) |v| alloc.free(v);
        if (self.summary) |v| alloc.free(v);
        if (self.scene_json) |v| alloc.free(v);
        if (self.state_json) |v| alloc.free(v);
        if (self.script) |v| alloc.free(v);
        self.* = .{};
    }
};

pub const InlineHeaderMeta = struct {
    visual_id: []const u8 = "",
    title: []const u8 = "",
    summary: []const u8 = "",
    placement: ?schema.Placement = null,
    mode: ?schema.Mode = null,
    tick_ms: ?u64 = null,
};

/// Parses a growing prefix of `visual` tool-call `arguments_json`.
/// Returns `null` when not enough structure exists yet (e.g. before `visual_id`
/// or before any renderable metadata/scene is complete).
pub fn parsePartialToolArgs(alloc: Allocator, raw: []const u8) Allocator.Error!?PartialVisual {
    const repaired = (try repairJsonObjectPrefix(alloc, raw)) orelse return null;
    defer alloc.free(repaired.json);

    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = std.json.parseFromSliceLeaky(Value, a, repaired.json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    const obj = parsed.object;

    var out: PartialVisual = .{
        .has_incomplete_script = repaired.ended_in_script_string,
        .is_complete_json = repaired.was_complete,
    };
    errdefer out.deinit(alloc);

    if (getStr(obj, "action")) |act| {
        out.action = std.meta.stringToEnum(Action, act) orelse return null;
    }
    if (getStr(obj, "visual_id")) |vid| {
        if (vid.len > 0) out.visual_id = try alloc.dupe(u8, vid);
    }
    if (out.visual_id == null) return null;

    if (getStr(obj, "title")) |t| if (t.len > 0) {
        out.title = try alloc.dupe(u8, t);
    };
    if (getStr(obj, "summary")) |s| {
        out.summary = try alloc.dupe(u8, s);
    }
    if (getStr(obj, "placement")) |p| out.placement = schema.Placement.parse(p);
    if (getStr(obj, "mode")) |m| out.mode = schema.Mode.parse(m);
    if (getU64(obj, "tick_ms")) |t| out.tick_ms = t;

    // Never expose a half-streamed script string.
    if (!repaired.ended_in_script_string) {
        if (getStr(obj, "script")) |script_src| {
            if (script_src.len > 0) out.script = try alloc.dupe(u8, script_src);
        }
    }
    if (obj.get("state")) |state_val| {
        if (state_val == .object) {
            out.state_json = try std.json.Stringify.valueAlloc(alloc, state_val, .{});
        }
    }
    if (obj.get("scene")) |scene_val| {
        if (try extractValidPartialScene(alloc, a, scene_val)) |scene_json| {
            out.scene_json = scene_json;
        }
    }

    return out;
}

/// Parses a growing prefix of an inline `<reirin-visual>` body. Accepts either
/// a direct SceneNode (`{"type":"stack",...}`) or an envelope
/// (`{"title":...,"scene":{...},"script":...,"state":{...}}`).
pub fn parsePartialInlineBody(alloc: Allocator, raw: []const u8, meta: InlineHeaderMeta) Allocator.Error!?PartialVisual {
    const trimmed = std.mem.trimStart(u8, raw, " \t\r\n");
    if (trimmed.len == 0) {
        if (meta.visual_id.len == 0) return null;
        var empty_out: PartialVisual = .{
            .action = .create,
            .placement = meta.placement,
            .mode = meta.mode,
            .tick_ms = meta.tick_ms,
        };
        errdefer empty_out.deinit(alloc);
        empty_out.visual_id = try alloc.dupe(u8, meta.visual_id);
        if (meta.title.len > 0) empty_out.title = try alloc.dupe(u8, meta.title);
        if (meta.summary.len > 0) empty_out.summary = try alloc.dupe(u8, meta.summary);
        return empty_out;
    }

    const repaired = (try repairJsonObjectPrefix(alloc, trimmed)) orelse {
        if (meta.visual_id.len == 0) return null;
        var pending: PartialVisual = .{
            .action = .create,
            .placement = meta.placement,
            .mode = meta.mode,
            .tick_ms = meta.tick_ms,
        };
        errdefer pending.deinit(alloc);
        pending.visual_id = try alloc.dupe(u8, meta.visual_id);
        if (meta.title.len > 0) pending.title = try alloc.dupe(u8, meta.title);
        if (meta.summary.len > 0) pending.summary = try alloc.dupe(u8, meta.summary);
        return pending;
    };
    defer alloc.free(repaired.json);

    var arena_state: std.heap.ArenaAllocator = .init(alloc);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const parsed = std.json.parseFromSliceLeaky(Value, a, repaired.json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    const obj = parsed.object;

    var out: PartialVisual = .{
        .action = .create,
        .placement = meta.placement,
        .mode = meta.mode,
        .tick_ms = meta.tick_ms,
        .has_incomplete_script = repaired.ended_in_script_string,
        .is_complete_json = repaired.was_complete,
    };
    errdefer out.deinit(alloc);

    if (getStr(obj, "action")) |act| {
        if (std.meta.stringToEnum(Action, act)) |a_kind| out.action = a_kind;
    }
    const vid = getStr(obj, "visual_id") orelse getStr(obj, "id") orelse meta.visual_id;
    if (vid.len == 0) return null;
    out.visual_id = try alloc.dupe(u8, vid);

    const title_src = getStr(obj, "title") orelse meta.title;
    if (title_src.len > 0) out.title = try alloc.dupe(u8, title_src);

    const summary_src = getStr(obj, "summary") orelse meta.summary;
    if (summary_src.len > 0) out.summary = try alloc.dupe(u8, summary_src);

    if (getStr(obj, "placement")) |p| if (schema.Placement.parse(p)) |pl| {
        out.placement = pl;
    };
    if (getStr(obj, "mode")) |m| if (schema.Mode.parse(m)) |md| {
        out.mode = md;
    };
    if (getU64(obj, "tick_ms")) |t| out.tick_ms = t;

    // Direct SceneNode when top-level has `"type"` and no `"scene"` wrapper.
    if (obj.get("scene")) |scene_val| {
        if (!repaired.ended_in_script_string) {
            if (getStr(obj, "script")) |script_src| {
                if (script_src.len > 0) out.script = try alloc.dupe(u8, script_src);
            }
        }
        if (obj.get("state")) |state_val| {
            if (state_val == .object) {
                out.state_json = try std.json.Stringify.valueAlloc(alloc, state_val, .{});
            }
        }
        if (try extractValidPartialScene(alloc, a, scene_val)) |scene_json| {
            out.scene_json = scene_json;
        }
    } else if (obj.get("script") != null or repaired.ended_in_script_string) {
        if (!repaired.ended_in_script_string) {
            if (getStr(obj, "script")) |script_src| {
                if (script_src.len > 0) out.script = try alloc.dupe(u8, script_src);
            }
        }
        if (obj.get("state")) |state_val| {
            if (state_val == .object) {
                out.state_json = try std.json.Stringify.valueAlloc(alloc, state_val, .{});
            }
        }
    } else if (obj.get("type") != null) {
        if (try extractValidPartialScene(alloc, a, parsed)) |scene_json| {
            out.scene_json = scene_json;
        }
    }

    return out;
}

const RepairedJson = struct {
    json: []u8,
    ended_in_script_string: bool,
    was_complete: bool,
};

const ContainerKind = enum { object, array };

const ContainerFrame = struct {
    kind: ContainerKind,
    /// Byte index in `out` of the last clean boundary where a complete member
    /// or element finished (right after `{`, `[`, or a complete value).
    last_safe_len: usize,
    /// For object frames: true when we are currently reading a key, colon, or
    /// value of an incomplete pair (so rewinding to `last_safe_len` drops the
    /// unfinished key/value cleanly).
    in_member: bool = false,
    expect_key: bool = true,
    saw_colon: bool = false,
    last_key_is_script: bool = false,
    has_item: bool = false,
};

/// Repairs a truncated JSON object prefix by keeping only complete values and
/// closing all open containers cleanly. Incomplete trailing strings, numbers,
/// keywords, or dangling keys are dropped back to the last safe comma/brace
/// boundary so partial tokens never leak into rendered UI.
fn repairJsonObjectPrefix(alloc: Allocator, raw: []const u8) Allocator.Error!?RepairedJson {
    const start = std.mem.indexOfScalar(u8, raw, '{') orelse return null;
    const input = raw[start..];

    var stack: std.ArrayList(ContainerFrame) = .empty;
    defer stack.deinit(alloc);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, input.len + 16);

    var i: usize = 0;
    var ended_in_script = false;
    var root_closed = false;

    while (i < input.len and !root_closed) {
        const c = input[i];
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            i += 1;
            continue;
        }

        if (c == '{') {
            if (stack.items.len >= 64) break;
            if (stack.items.len > 0) {
                const parent = &stack.items[stack.items.len - 1];
                if (parent.kind == .array and parent.has_item) {
                    try out.append(alloc, ',');
                }
            }
            const safe_before_child = if (stack.items.len > 0) stack.items[stack.items.len - 1].last_safe_len else 0;
            _ = safe_before_child;
            try out.append(alloc, '{');
            try stack.append(alloc, .{
                .kind = .object,
                .last_safe_len = out.items.len,
                .expect_key = true,
            });
            i += 1;
            continue;
        }

        if (c == '[') {
            if (stack.items.len == 0 or stack.items.len >= 64) break;
            const parent = &stack.items[stack.items.len - 1];
            if (parent.kind == .array and parent.has_item) {
                try out.append(alloc, ',');
            }
            try out.append(alloc, '[');
            try stack.append(alloc, .{
                .kind = .array,
                .last_safe_len = out.items.len,
            });
            i += 1;
            continue;
        }

        if (stack.items.len == 0) break;

        if (c == '}' or c == ']') {
            const top = stack.items[stack.items.len - 1];
            const expected: u8 = if (top.kind == .object) '}' else ']';
            if (c != expected) break;
            _ = stack.pop();
            try out.append(alloc, c);
            if (stack.items.len == 0) {
                root_closed = true;
            } else {
                markValueCompleted(&stack.items[stack.items.len - 1], out.items.len);
            }
            i += 1;
            continue;
        }

        if (c == ',') {
            // Delay emitting commas until the next complete item starts, or
            // mark the parent ready for the next key/item.
            const top = &stack.items[stack.items.len - 1];
            if (top.kind == .object) {
                top.expect_key = true;
                top.saw_colon = false;
                top.in_member = false;
                top.last_key_is_script = false;
            }
            i += 1;
            continue;
        }

        if (c == ':') {
            const top = &stack.items[stack.items.len - 1];
            if (top.kind != .object or top.expect_key or top.saw_colon) break;
            try out.append(alloc, ':');
            top.saw_colon = true;
            i += 1;
            continue;
        }

        if (c == '"') {
            const str_end = scanCompleteJsonString(input, i) orelse {
                // Incomplete string at end of stream.
                const top = &stack.items[stack.items.len - 1];
                if (top.kind == .object and top.saw_colon and top.last_key_is_script) {
                    ended_in_script = true;
                }
                // Rewind incomplete member/element back to last_safe_len.
                out.shrinkRetainingCapacity(top.last_safe_len);
                break;
            };
            const token = input[i .. str_end + 1];
            const top = &stack.items[stack.items.len - 1];
            if (top.kind == .object and top.expect_key) {
                if (top.has_item) try out.append(alloc, ',');
                try out.appendSlice(alloc, token);
                top.expect_key = false;
                top.saw_colon = false;
                top.in_member = true;
                top.last_key_is_script = std.mem.eql(u8, token, "\"script\"");
            } else {
                if (top.kind == .array and top.has_item) try out.append(alloc, ',');
                try out.appendSlice(alloc, token);
                markValueCompleted(top, out.items.len);
            }
            i = str_end + 1;
            continue;
        }

        // Literal (true, false, null) or number.
        const lit_end = scanScalarToken(input, i);
        // If scalar reaches the exact end of input and might still be growing
        // (e.g. number `12` could become `123`, or `tr` could become `true`),
        // treat it as incomplete unless it is a valid delimiter-terminated token.
        if (lit_end == input.len) {
            const top = &stack.items[stack.items.len - 1];
            out.shrinkRetainingCapacity(top.last_safe_len);
            break;
        }
        const token = input[i..lit_end];
        if (!isValidJsonScalar(token)) {
            const top = &stack.items[stack.items.len - 1];
            out.shrinkRetainingCapacity(top.last_safe_len);
            break;
        }
        const top = &stack.items[stack.items.len - 1];
        if (top.kind == .array and top.has_item) try out.append(alloc, ',');
        try out.appendSlice(alloc, token);
        markValueCompleted(top, out.items.len);
        i = lit_end;
    }

    // If the stream ended mid-object-member (e.g. after `"key"` or `"key":`),
    // rewind that frame to its last_safe_len before closing open containers.
    if (!root_closed and stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        if (top.kind == .object and top.in_member) {
            if (top.saw_colon and top.last_key_is_script) ended_in_script = true;
            out.shrinkRetainingCapacity(top.last_safe_len);
        }
    }

    while (stack.items.len > 0) {
        const frame = stack.pop().?;
        try out.append(alloc, if (frame.kind == .object) '}' else ']');
    }

    if (out.items.len < 2) {
        out.deinit(alloc);
        return null;
    }

    return .{
        .json = try out.toOwnedSlice(alloc),
        .ended_in_script_string = ended_in_script,
        .was_complete = root_closed,
    };
}

fn markValueCompleted(frame: *ContainerFrame, new_len: usize) void {
    frame.last_safe_len = new_len;
    frame.has_item = true;
    if (frame.kind == .object) {
        frame.in_member = false;
        frame.expect_key = true;
        frame.saw_colon = false;
        frame.last_key_is_script = false;
    }
}

fn scanCompleteJsonString(input: []const u8, open_quote: usize) ?usize {
    var i = open_quote + 1;
    while (i < input.len) : (i += 1) {
        if (input[i] == '\\') {
            i += 1;
            if (i >= input.len) return null;
            continue;
        }
        if (input[i] == '"') return i;
    }
    return null;
}

fn scanScalarToken(input: []const u8, start: usize) usize {
    var i = start;
    while (i < input.len) : (i += 1) {
        switch (input[i]) {
            ' ', '\t', '\r', '\n', ',', '}', ']' => break,
            else => {},
        }
    }
    return i;
}

fn isValidJsonScalar(token: []const u8) bool {
    if (token.len == 0) return false;
    if (std.mem.eql(u8, token, "true") or std.mem.eql(u8, token, "false") or std.mem.eql(u8, token, "null")) return true;
    const parsed = std.fmt.parseFloat(f64, token) catch return false;
    return std.math.isFinite(parsed);
}

/// Prunes incomplete trailing children/items from a partially-streamed scene
/// tree and validates it against `schema.validateScene`.
fn extractValidPartialScene(alloc: Allocator, arena: Allocator, raw_scene: Value) Allocator.Error!?[]u8 {
    var cloned = schema.cloneValue(arena, raw_scene) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooDeep => return null,
    };
    try schema.normalizeScene(arena, &cloned);
    const pruned = try prunePartialNode(arena, &cloned, 0);
    if (!pruned) return null;
    if (try schema.validateScene(alloc, cloned)) |diag| {
        diag.deinit(alloc);
        return null;
    }
    schema.stripSecretValues(&cloned);
    return try std.json.Stringify.valueAlloc(alloc, cloned, .{});
}

fn prunePartialNode(arena: Allocator, node: *Value, depth: usize) Allocator.Error!bool {
    if (depth > schema.max_depth or node.* != .object) return false;
    const obj = &node.object;
    const type_val = obj.get("type") orelse return false;
    if (type_val != .string) return false;
    const kind = std.meta.stringToEnum(schema.NodeType, type_val.string) orelse return false;

    switch (kind) {
        .stack, .grid => {
            const kids = obj.getPtr("children") orelse return false;
            if (kids.* != .array) return false;
            var write_idx: usize = 0;
            for (kids.array.items) |*child| {
                if (try prunePartialNode(arena, child, depth + 1)) {
                    kids.array.items[write_idx] = child.*;
                    write_idx += 1;
                }
            }
            kids.array.items.len = write_idx;
            return write_idx > 0;
        },
        .split => {
            const primary = obj.getPtr("primary") orelse return false;
            const secondary = obj.getPtr("secondary") orelse return false;
            return (try prunePartialNode(arena, primary, depth + 1)) and
                (try prunePartialNode(arena, secondary, depth + 1));
        },
        .collapse => {
            if (getStr(obj.*, "title") == null) return false;
            const content = obj.getPtr("content") orelse return false;
            return try prunePartialNode(arena, content, depth + 1);
        },
        .tabs => {
            const tabs_val = obj.getPtr("tabs") orelse return false;
            if (tabs_val.* != .array) return false;
            var write_idx: usize = 0;
            for (tabs_val.array.items) |*tab| {
                if (tab.* != .object) continue;
                const id = getStr(tab.object, "id") orelse continue;
                if (id.len == 0 or getStr(tab.object, "label") == null) continue;
                const content = tab.object.getPtr("content") orelse continue;
                if (try prunePartialNode(arena, content, depth + 1)) {
                    tabs_val.array.items[write_idx] = tab.*;
                    write_idx += 1;
                }
            }
            tabs_val.array.items.len = write_idx;
            if (write_idx == 0) return false;
            // Ensure `active` matches one of the complete tabs if present.
            if (getStr(obj.*, "active")) |active| {
                var matched = false;
                for (tabs_val.array.items) |tab| {
                    if (std.mem.eql(u8, getStr(tab.object, "id") orelse "", active)) {
                        matched = true;
                        break;
                    }
                }
                if (!matched) _ = obj.orderedRemove("active");
            }
            return true;
        },
        .metric_row, .kv, .controls => {
            const items_val = obj.getPtr("items") orelse return false;
            if (items_val.* != .array) return false;
            var write_idx: usize = 0;
            for (items_val.array.items) |item| {
                if (try isValidLeafItem(arena, kind, item)) {
                    items_val.array.items[write_idx] = item;
                    write_idx += 1;
                }
            }
            items_val.array.items.len = write_idx;
            return write_idx > 0;
        },
        .table => {
            if (obj.get("columns") == null) return false;
            if (obj.getPtr("rows")) |rows_val| if (rows_val.* == .array) {
                var write_idx: usize = 0;
                for (rows_val.array.items) |row| {
                    if (row == .object) {
                        rows_val.array.items[write_idx] = row;
                        write_idx += 1;
                    }
                }
                rows_val.array.items.len = write_idx;
            };
            return try isValidSubtree(arena, node.*);
        },
        .canvas => {
            const shapes_val = obj.getPtr("shapes") orelse return false;
            if (shapes_val.* != .array) return false;
            var write_idx: usize = 0;
            for (shapes_val.array.items) |sh| {
                if (try isValidShape(arena, sh)) {
                    shapes_val.array.items[write_idx] = sh;
                    write_idx += 1;
                }
            }
            shapes_val.array.items.len = write_idx;
            return try isValidSubtree(arena, node.*);
        },
        else => return try isValidSubtree(arena, node.*),
    }
}

fn isValidSubtree(arena: Allocator, val: Value) Allocator.Error!bool {
    if (try schema.validateScene(arena, val)) |diag| {
        diag.deinit(arena);
        return false;
    }
    return true;
}

fn isValidLeafItem(arena: Allocator, parent_kind: schema.NodeType, item: Value) Allocator.Error!bool {
    if (item != .object) return false;
    var arr = std.json.Array.init(arena);
    try arr.append(item);
    var wrapper: ObjectMap = .empty;
    try wrapper.put(arena, "type", .{ .string = @tagName(parent_kind) });
    try wrapper.put(arena, "items", .{ .array = arr });
    return isValidSubtree(arena, .{ .object = wrapper });
}

fn isValidShape(arena: Allocator, shape: Value) Allocator.Error!bool {
    if (shape != .object) return false;
    var arr = std.json.Array.init(arena);
    try arr.append(shape);
    var wrapper: ObjectMap = .empty;
    try wrapper.put(arena, "type", .{ .string = "canvas" });
    try wrapper.put(arena, "width", .{ .integer = 100 });
    try wrapper.put(arena, "height", .{ .integer = 100 });
    try wrapper.put(arena, "shapes", .{ .array = arr });
    return isValidSubtree(arena, .{ .object = wrapper });
}

fn getStr(obj: ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

fn getU64(obj: ObjectMap, key: []const u8) ?u64 {
    const val = obj.get(key) orelse return null;
    return if (val == .integer and val.integer >= 0) @intCast(val.integer) else null;
}

const testing = std.testing;

test "stream parser progressively extracts complete children from partial visual tool arguments" {
    const full =
        \\{"action":"create","visual_id":"sec-01","title":"01 Basics","mode":"interactive","scene":{"type":"stack","id":"root","children":[
        \\{"type":"callout","id":"c1","tone":"accent","text":"First ready"},
        \\{"type":"metric_row","id":"m1","items":[{"label":"Latency","value":"12ms","tone":"good"},{"label":"QPS","value":"9.4k"}]},
        \\{"type":"progress","id":"p1","label":"Build","value":80,"max":100}
        \\]}}
    ;

    var saw_one_child = false;
    var saw_two_children = false;
    var saw_three_children = false;

    for (1..full.len + 1) |prefix_len| {
        // Test every structural delimiter and its immediate neighbor (covers every
        // state transition in the prefix repairer while staying well within the fast-tier budget).
        const c = full[prefix_len - 1];
        const interesting = prefix_len == full.len or prefix_len <= 24 or
            c == '{' or c == '}' or c == '[' or c == ']' or c == ',' or c == ':' or c == '"' or
            (prefix_len >= 2 and (full[prefix_len - 2] == '{' or full[prefix_len - 2] == ',' or full[prefix_len - 2] == ':'));
        if (!interesting) continue;
        var partial = (try parsePartialToolArgs(testing.allocator, full[0..prefix_len])) orelse continue;
        defer partial.deinit(testing.allocator);
        try testing.expectEqualStrings("sec-01", partial.visual_id.?);
        if (partial.scene_json) |sj| {
            var parsed = try std.json.parseFromSlice(Value, testing.allocator, sj, .{});
            defer parsed.deinit();
            // Every emitted partial scene must be strictly schema-valid.
            try testing.expect((try schema.validateScene(testing.allocator, parsed.value)) == null);
            const count = parsed.value.object.get("children").?.array.items.len;
            if (count == 1) saw_one_child = true;
            if (count == 2) saw_two_children = true;
            if (count == 3) saw_three_children = true;
        }
    }
    try testing.expect(saw_one_child);
    try testing.expect(saw_two_children);
    try testing.expect(saw_three_children);
}

test "stream parser never exposes half-streamed script JS until closing quote arrives" {
    const full =
        \\{"action":"create","visual_id":"counter","title":"Counter","mode":"interactive","script":"function init(){return {n:0};} function view(s){return {type:'text',text:String(s.n)};}"}
    ;
    const script_quote_start = std.mem.indexOf(u8, full, "\"function init").?;
    const script_quote_end = std.mem.lastIndexOfScalar(u8, full, '"').?;

    // Mid-script prefix must flag has_incomplete_script and leave script == null.
    const mid = (script_quote_start + script_quote_end) / 2;
    var mid_res = (try parsePartialToolArgs(testing.allocator, full[0..mid])).?;
    defer mid_res.deinit(testing.allocator);
    try testing.expect(mid_res.has_incomplete_script);
    try testing.expect(mid_res.script == null);
    try testing.expectEqualStrings("Counter", mid_res.title.?);

    // Once the closing quote of script arrives, script is available.
    var done_res = (try parsePartialToolArgs(testing.allocator, full[0 .. script_quote_end + 1])).?;
    defer done_res.deinit(testing.allocator);
    try testing.expect(!done_res.has_incomplete_script);
    try testing.expect(done_res.script != null);
    try testing.expect(std.mem.startsWith(u8, done_res.script.?, "function init()"));
}

test "stream parser handles direct SceneNode inline body with header metadata" {
    const body =
        \\{"type":"stack","children":[{"type":"math","id":"eq","latex":"f(x)=ax^2+bx+c"},{"type":"text","text":"incomplete
    ;
    var res = (try parsePartialInlineBody(testing.allocator, body, .{
        .visual_id = "math-1",
        .title = "03 Math",
        .mode = .interactive,
    })).?;
    defer res.deinit(testing.allocator);
    try testing.expectEqualStrings("math-1", res.visual_id.?);
    try testing.expectEqualStrings("03 Math", res.title.?);
    try testing.expect(res.scene_json != null);
    try testing.expect(std.mem.find(u8, res.scene_json.?, "ax^2") != null);
    try testing.expect(std.mem.find(u8, res.scene_json.?, "incomplete") == null);
}
