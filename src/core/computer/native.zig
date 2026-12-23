//! Provider-native computer calls decoded into the shared permission/runtime seam.
//! Use a request arena: returned actions and JSON belong to it, while unescaped
//! input strings and the machine name may borrow args_json/machine until execution.
const std = @import("std");
const contract = @import("contract.zig");
const protocol = @import("protocol.zig");
const types = @import("../shared/types.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Object = std.json.ObjectMap;

pub const Kind = types.NativeComputerKind;
pub const Dimensions = struct { width: u32, height: u32 };
pub const CaptureLimits = struct { max_long_edge: u32, max_pixels: u32, max_visual_tokens: ?u32 = null };

/// Largest non-upscaled, aspect-preserving image within the provider budget.
/// Anthropic: https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool
/// OpenAI's 1024-pixel long edge is a host-selected budget, not an API limit.
pub fn screenshotSize(kind: Kind, model: []const u8, width: u32, height: u32) !Dimensions {
    const limits = try captureLimits(kind, model, width, height);
    const size = contract.imageSize(width, height, limits.max_long_edge, limits.max_pixels, limits.max_visual_tokens);
    return .{ .width = size[0], .height = size[1] };
}

/// Pass these provider budgets to the runtime, which sizes each full/crop capture
/// against its own source aspect ratio. Do not reuse a full image's pixel count
/// for crops: the visual-token ceiling depends on both rounded-up tile edges.
pub fn captureLimits(kind: Kind, model: []const u8, width: u32, height: u32) !CaptureLimits {
    if (width == 0 or height == 0) return error.InvalidDimensions;
    const modern = kind == .anthropic_toolset or (kind == .anthropic_20251124 and modernAnthropic(model));
    if (modern) return .{ .max_long_edge = 2576, .max_pixels = std.math.maxInt(u32), .max_visual_tokens = 4784 };
    return if (kind == .openai_computer)
        .{ .max_long_edge = 1024, .max_pixels = 1024 * 1024 }
    else
        .{ .max_long_edge = 1568, .max_pixels = 1_150_000 };
}

fn modernAnthropic(model: []const u8) bool {
    const marker = "claude-opus-";
    const start = std.mem.find(u8, model, marker) orelse return false;
    const version = model[start + marker.len ..];
    const separator = std.mem.findAny(u8, version, ".-") orelse return false;
    const major = std.fmt.parseInt(u32, version[0..separator], 10) catch return false;
    if (major > 4) return true;
    if (major != 4) return false;
    var end = separator + 1;
    while (end < version.len and std.ascii.isDigit(version[end])) : (end += 1) {}
    const minor = std.fmt.parseInt(u32, version[separator + 1 .. end], 10) catch return false;
    return minor >= 7;
}

/// Anthropic member calls use name; legacy computer calls use input.action.
/// OpenAI accepts an action object, or the SDK computer_call action/actions wrapper.
/// All coordinates are converted from the returned provider image to the latest
/// full runtime snapshot. A view never establishes a new coordinate space.
pub fn decode(alloc: Allocator, kind: Kind, name: []const u8, args_json: []const u8, machine: []const u8, snapshot: ?contract.Snapshot, model: []const u8) ![]contract.Action {
    if (machine.len == 0) return error.MissingMachine;
    const root = try std.json.parseFromSliceLeaky(Value, alloc, args_json, .{});
    const object = try asObject(root);
    const provider_size = if (snapshot) |image| blk: {
        if (image.width > std.math.maxInt(i32) or image.height > std.math.maxInt(i32)) return error.InvalidDimensions;
        break :blk try screenshotSize(kind, model, image.width, image.height);
    } else null;
    const context = Context{ .alloc = alloc, .snapshot = snapshot, .provider_size = provider_size };
    var values: []const Value = undefined;
    var single: [1]Value = .{root};
    if (kind == .openai_computer) {
        const batch = object.get("actions") orelse .null;
        if (batch != .null) {
            if (object.get("action")) |action| if (action != .null) return error.AmbiguousActions;
            if (batch != .array or batch.array.items.len == 0) return error.InvalidActions;
            values = batch.array.items;
        } else if (object.get("action")) |action| {
            single[0] = action;
            values = &single;
        } else values = &single;
    } else {
        values = &single;
    }
    const actions = try alloc.alloc(contract.Action, values.len);
    for (values, actions) |value, *action| {
        const fields = try asObject(value);
        const op = if (kind == .openai_computer)
            try context.openai(fields)
        else
            try context.anthropic(if (kind == .anthropic_20251124) try string(fields, "action") else name, fields);
        action.* = .{ .machine = machine, .op = op, .json = try canonicalJson(alloc, machine, op) };
    }
    return actions;
}

const Context = struct {
    alloc: Allocator,
    snapshot: ?contract.Snapshot,
    provider_size: ?Dimensions,

    fn requireSnapshot(self: Context) !contract.Snapshot {
        const snapshot = self.snapshot orelse return error.NoSnapshot;
        return snapshot;
    }

    fn point(self: Context, raw: Value) !contract.Point {
        if (raw != .array or raw.array.items.len != 2) return error.InvalidPoint;
        return self.xy(try integer(raw.array.items[0]), try integer(raw.array.items[1]));
    }

    fn xy(self: Context, x: i32, y: i32) !contract.Point {
        const snapshot = try self.requireSnapshot();
        const size = self.provider_size.?;
        if (x < 0 or y < 0 or @as(u32, @intCast(x)) >= size.width or @as(u32, @intCast(y)) >= size.height) return error.OutOfBounds;
        return .{ scalePoint(x, size.width, snapshot.width), scalePoint(y, size.height, snapshot.height) };
    }

    fn optionalPoint(self: Context, object: Object) !?contract.Point {
        _ = try self.requireSnapshot();
        return if (object.get("coordinate")) |raw| try self.point(raw) else null;
    }

    fn anthropic(self: Context, name: []const u8, object: Object) !contract.Operation {
        if (eq(name, "screenshot")) {
            try allowed(object, &.{});
            return .{ .observe = .{ .image = true } };
        }
        const clicks = .{ .{ "left_click", protocol.Button.left, @as(u8, 1) }, .{ "right_click", protocol.Button.right, @as(u8, 1) }, .{ "middle_click", protocol.Button.middle, @as(u8, 1) }, .{ "double_click", protocol.Button.left, @as(u8, 2) }, .{ "triple_click", protocol.Button.left, @as(u8, 3) } };
        inline for (clicks) |click| {
            if (eq(name, click[0])) {
                try allowed(object, &.{ "coordinate", "text" });
                return .{ .click = .{ .point = try self.optionalPoint(object), .button = click[1], .count = click[2], .modifiers = try self.anthropicModifiers(object) } };
            }
        }
        if (eq(name, "mouse_move")) {
            try allowed(object, &.{"coordinate"});
            return .{ .move = .{ .point = try self.point(object.get("coordinate") orelse return error.MissingPoint) } };
        }
        if (eq(name, "left_click_drag")) {
            try allowed(object, &.{ "start_coordinate", "coordinate", "text" });
            const path = try self.alloc.alloc(contract.Point, 2);
            path[0] = try self.point(object.get("start_coordinate") orelse return error.MissingStartPoint);
            path[1] = try self.point(object.get("coordinate") orelse return error.MissingPoint);
            return .{ .drag = .{ .path = path, .modifiers = try self.anthropicModifiers(object) } };
        }
        if (eq(name, "left_mouse_down") or eq(name, "left_mouse_up") or eq(name, "cursor_position")) {
            try allowed(object, &.{});
            _ = try self.requireSnapshot();
            return if (eq(name, "left_mouse_down")) .{ .mouse_down = .{} } else if (eq(name, "left_mouse_up")) .{ .mouse_up = .{} } else .{ .cursor = {} };
        }
        if (eq(name, "scroll")) {
            try allowed(object, &.{ "scroll_direction", "scroll_amount", "coordinate", "text" });
            const amount = try integer(object.get("scroll_amount") orelse return error.MissingScrollAmount);
            if (amount < 0) return error.InvalidScrollAmount;
            const direction = try string(object, "scroll_direction");
            var dx: i32 = 0;
            var dy: i32 = 0;
            if (eq(direction, "up")) dy = -amount else if (eq(direction, "down")) dy = amount else if (eq(direction, "left")) dx = -amount else if (eq(direction, "right")) dx = amount else return error.InvalidScrollDirection;
            return .{ .scroll = .{ .point = try self.optionalPoint(object), .dx = dx, .dy = dy, .modifiers = try self.anthropicModifiers(object) } };
        }
        if (eq(name, "type")) {
            try allowed(object, &.{"text"});
            return .{ .type = .{ .text = try text(object) } };
        }
        if (eq(name, "key")) {
            try allowed(object, &.{ "text", "repeat" });
            const repeat = if (object.get("repeat")) |raw| try integer(raw) else 1;
            if (repeat < 1 or repeat > 100) return error.InvalidRepeat;
            return .{ .key = .{ .chord = try normalizeChord(self.alloc, try string(object, "text")), .repeat = @intCast(repeat) } };
        }
        if (eq(name, "hold_key")) {
            try allowed(object, &.{ "text", "duration" });
            return .{ .hold_key = .{ .chord = try normalizeChord(self.alloc, try string(object, "text")), .seconds = try duration(object) } };
        }
        if (eq(name, "wait")) {
            try allowed(object, &.{"duration"});
            return .{ .wait = .{ .seconds = try duration(object) } };
        }
        return error.UnsupportedAction;
    }

    fn anthropicModifiers(self: Context, object: Object) ![]const protocol.Modifier {
        const raw = object.get("text") orelse return &.{};
        if (raw != .string) return error.ExpectedString;
        if (raw.string.len == 0) return &.{};
        var values: [4]protocol.Modifier = undefined;
        var count: usize = 0;
        var parts = std.mem.splitScalar(u8, raw.string, '+');
        while (parts.next()) |part| try appendModifier(&values, &count, try normalizeKey(part));
        return self.alloc.dupe(protocol.Modifier, values[0..count]);
    }

    fn openaiModifiers(self: Context, object: Object) ![]const protocol.Modifier {
        const raw = object.get("keys") orelse return &.{};
        if (raw == .null) return &.{};
        if (raw != .array or raw.array.items.len > 16) return error.InvalidKeys;
        var values: [4]protocol.Modifier = undefined;
        var count: usize = 0;
        for (raw.array.items) |value| {
            if (value != .string) return error.InvalidKeys;
            try appendModifier(&values, &count, try normalizeKey(value.string));
        }
        return self.alloc.dupe(protocol.Modifier, values[0..count]);
    }

    fn objectPoint(self: Context, object: Object) !contract.Point {
        return self.xy(try integer(object.get("x") orelse return error.MissingPoint), try integer(object.get("y") orelse return error.MissingPoint));
    }

    fn openai(self: Context, object: Object) !contract.Operation {
        const name = try string(object, "type");
        if (eq(name, "screenshot")) {
            try allowed(object, &.{"type"});
            return .{ .observe = .{ .image = true } };
        }
        if (eq(name, "click") or eq(name, "double_click")) {
            try allowed(object, &.{ "type", "x", "y", "button", "keys" });
            const button: protocol.Button = if (eq(name, "double_click")) .left else blk: {
                const value = try string(object, "button");
                if (eq(value, "wheel")) break :blk .middle;
                break :blk std.meta.stringToEnum(protocol.Button, value) orelse return error.InvalidButton;
            };
            return .{ .click = .{ .point = try self.objectPoint(object), .button = button, .count = if (eq(name, "double_click")) 2 else 1, .modifiers = try self.openaiModifiers(object) } };
        }
        if (eq(name, "move")) {
            try allowed(object, &.{ "type", "x", "y", "keys" });
            return .{ .move = .{ .point = try self.objectPoint(object), .modifiers = try self.openaiModifiers(object) } };
        }
        if (eq(name, "drag")) {
            try allowed(object, &.{ "type", "path", "keys" });
            const raw = object.get("path") orelse return error.MissingPath;
            if (raw != .array or raw.array.items.len < 2 or raw.array.items.len > protocol.max_drag_points) return error.InvalidDragPath;
            const path = try self.alloc.alloc(contract.Point, raw.array.items.len);
            for (path, raw.array.items) |*point_value, value| {
                const point_object = try asObject(value);
                try allowed(point_object, &.{ "x", "y" });
                point_value.* = try self.objectPoint(point_object);
            }
            return .{ .drag = .{ .path = path, .modifiers = try self.openaiModifiers(object) } };
        }
        if (eq(name, "scroll")) {
            try allowed(object, &.{ "type", "x", "y", "scroll_x", "scroll_y", "keys" });
            return .{ .scroll = .{
                .point = try self.objectPoint(object),
                .dx = wheelDetents(try integer(object.get("scroll_x") orelse return error.MissingScrollAmount)),
                .dy = wheelDetents(try integer(object.get("scroll_y") orelse return error.MissingScrollAmount)),
                .modifiers = try self.openaiModifiers(object),
            } };
        }
        if (eq(name, "keypress")) {
            try allowed(object, &.{ "type", "keys" });
            const raw = object.get("keys") orelse return error.InvalidKeys;
            if (raw != .array or raw.array.items.len == 0 or raw.array.items.len > 16) return error.InvalidKeys;
            var keys: [16][]const u8 = undefined;
            for (raw.array.items, 0..) |value, index| {
                if (value != .string) return error.InvalidKeys;
                const key = try normalizeKey(value.string);
                // SDK key labels denote physical keys; explicit SHIFT carries
                // case intent, unlike the separate literal-text action.
                const letters = "abcdefghijklmnopqrstuvwxyz";
                keys[index] = if (key.len == 1 and std.ascii.isUpper(key[0])) letters[key[0] - 'A' ..][0..1] else key;
            }
            return .{ .key = .{ .chord = if (raw.array.items.len == 1) keys[0] else try std.mem.join(self.alloc, "+", keys[0..raw.array.items.len]) } };
        }
        if (eq(name, "type")) {
            try allowed(object, &.{ "type", "text" });
            return .{ .type = .{ .text = try text(object) } };
        }
        if (eq(name, "wait")) {
            try allowed(object, &.{"type"});
            return .{ .wait = .{ .seconds = 1 } };
        }
        return error.UnsupportedAction;
    }
};

fn scalePoint(value: i32, from: u32, to: u32) i32 {
    return @intCast(@min(@as(i64, to) - 1, @divFloor(@as(i64, value) * to + from / 2, from)));
}

const scroll_pixels_per_detent: u32 = 120;
const max_scroll_detents: u32 = 100;

/// OpenAI distances stay in their reported units, independent of screenshot
/// resizing. The host approximates them as round(px/120) wheel detents, rounding
/// halves away from zero, preserving nonzero motion, and bounding it to 100.
fn wheelDetents(pixels: i32) i32 {
    if (pixels == 0) return 0;
    const magnitude = @abs(@as(i64, pixels));
    const detents: i32 = @intCast(@min(max_scroll_detents, @max(1, (magnitude + scroll_pixels_per_detent / 2) / scroll_pixels_per_detent)));
    return if (pixels < 0) -detents else detents;
}

fn canonicalJson(alloc: Allocator, machine: []const u8, op: contract.Operation) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"action\":");
    try std.json.Stringify.value(@tagName(op), .{}, &out.writer);
    try out.writer.writeAll(",\"machine\":");
    try std.json.Stringify.value(machine, .{}, &out.writer);
    switch (op) {
        inline else => |payload| {
            if (comptime @typeInfo(@TypeOf(payload)) == .@"struct") {
                inline for (std.meta.fields(@TypeOf(payload))) |field| {
                    const value = @field(payload, field.name);
                    const include = if (comptime @typeInfo(@TypeOf(value)) == .optional) value != null else true;
                    if (include) {
                        try out.writer.writeByte(',');
                        try std.json.Stringify.value(field.name, .{}, &out.writer);
                        try out.writer.writeByte(':');
                        try std.json.Stringify.value(value, .{}, &out.writer);
                    }
                }
            }
        },
    }
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn asObject(value: Value) !Object {
    if (value != .object) return error.ExpectedObject;
    return value.object;
}

fn allowed(object: Object, names: []const []const u8) !void {
    for (object.keys()) |key| {
        if (eq(key, "action")) continue;
        for (names) |name| {
            if (eq(key, name)) break;
        } else return error.UnsupportedArgument;
    }
}

fn string(object: Object, name: []const u8) ![]const u8 {
    const value = object.get(name) orelse return error.MissingString;
    if (value != .string) return error.ExpectedString;
    return value.string;
}

fn text(object: Object) ![]const u8 {
    const value = try string(object, "text");
    if (value.len > protocol.max_text_bytes or !std.unicode.utf8ValidateSlice(value)) return error.InvalidText;
    return value;
}

fn integer(value: Value) !i32 {
    if (value != .integer) return error.ExpectedInteger;
    return std.math.cast(i32, value.integer) orelse error.IntegerOutOfRange;
}

fn duration(object: Object) !f64 {
    const raw = object.get("duration") orelse return error.MissingDuration;
    const value: f64 = switch (raw) {
        .integer => |v| @floatFromInt(v),
        .float => |v| v,
        else => return error.InvalidDuration,
    };
    if (!std.math.isFinite(value) or value < 0 or value > 300) return error.InvalidDuration;
    return value;
}

fn appendModifier(values: *[4]protocol.Modifier, count: *usize, key: []const u8) !void {
    const modifier = std.meta.stringToEnum(protocol.Modifier, key) orelse return error.InvalidModifier;
    if (std.mem.findScalar(protocol.Modifier, values[0..count.*], modifier) != null) return;
    values[count.*] = modifier;
    count.* += 1;
}

fn normalizeChord(alloc: Allocator, raw: []const u8) ![]const u8 {
    if (raw.len == 0) return error.InvalidKeys;
    var keys: [16][]const u8 = undefined;
    var count: usize = 0;
    var changed = false;
    var rest = raw;
    while (rest.len > 0) {
        if (count == keys.len) return error.InvalidKeys;
        if (eq(rest, "+")) {
            keys[count] = "plus";
            changed = true;
            count += 1;
            break;
        }
        const end = std.mem.findScalar(u8, rest, '+') orelse rest.len;
        keys[count] = try normalizeKey(rest[0..end]);
        changed = changed or !eq(keys[count], rest[0..end]);
        count += 1;
        if (end == rest.len) break;
        rest = rest[end + 1 ..];
        if (rest.len == 0) return error.InvalidKeys;
    }
    if (count == 1) return keys[0];
    if (!changed) return raw;
    return std.mem.join(alloc, "+", keys[0..count]);
}

fn normalizeKey(raw: []const u8) ![]const u8 {
    if (eq(raw, " ")) return "space";
    if (eq(raw, "+")) return "plus";
    const key = std.mem.trim(u8, raw, " \t\r\n");
    if (key.len == 1 and key[0] >= 0x21 and key[0] <= 0x7e) return key;
    const aliases = .{
        .{ "control", "ctrl" },       .{ "control_l", "ctrl" }, .{ "control_r", "ctrl" }, .{ "ctrl_l", "ctrl" },    .{ "ctrl_r", "ctrl" },
        .{ "shift_l", "shift" },      .{ "shift_r", "shift" },  .{ "option", "alt" },     .{ "alt_l", "alt" },      .{ "alt_r", "alt" },
        .{ "cmd", "super" },          .{ "command", "super" },  .{ "meta", "super" },     .{ "win", "super" },      .{ "windows", "super" },
        .{ "super_l", "super" },      .{ "super_r", "super" },  .{ "return", "enter" },   .{ "esc", "escape" },     .{ "back_space", "backspace" },
        .{ "bs", "backspace" },       .{ "del", "delete" },     .{ "ins", "insert" },     .{ "arrowleft", "left" }, .{ "arrowright", "right" },
        .{ "arrowup", "up" },         .{ "arrowdown", "down" }, .{ "page_up", "pageup" }, .{ "pgup", "pageup" },    .{ "prior", "pageup" },
        .{ "page_down", "pagedown" }, .{ "pgdn", "pagedown" },  .{ "next", "pagedown" },  .{ "spacebar", "space" }, .{ "caps_lock", "capslock" },
        .{ "minus", "-" },            .{ "equal", "=" },        .{ "comma", "," },        .{ "period", "." },       .{ "slash", "/" },
        .{ "backslash", "\\" },       .{ "semicolon", ";" },    .{ "apostrophe", "'" },   .{ "quote", "'" },        .{ "grave", "`" },
        .{ "bracketleft", "[" },      .{ "bracketright", "]" },
    };
    inline for (aliases) |alias| if (std.ascii.eqlIgnoreCase(key, alias[0])) return alias[1];
    inline for (.{ "ctrl", "shift", "alt", "super", "enter", "tab", "escape", "backspace", "delete", "insert", "left", "right", "up", "down", "home", "end", "pageup", "pagedown", "space", "capslock", "plus" }) |name| {
        if (std.ascii.eqlIgnoreCase(key, name)) return name;
    }
    if (key.len >= 2 and key.len <= 3 and std.ascii.toLower(key[0]) == 'f') {
        const number = std.fmt.parseInt(u8, key[1..], 10) catch return error.InvalidKey;
        if (number >= 1 and number <= 24) return key;
    }
    return error.InvalidKey;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn testSnapshot(width: u32, height: u32) contract.Snapshot {
    return .{ .display = 1, .generation = 1, .source = .{ .x = -100, .y = 30, .width = width * 2, .height = height * 2 }, .width = width, .height = height };
}

test "native computer screenshot dimensions honor tiled and legacy budgets" {
    for ([_]Dimensions{ .{ .width = 7680, .height = 4320 }, .{ .width = 4320, .height = 7680 }, .{ .width = 9000, .height = 1 }, .{ .width = 2560, .height = 2560 }, .{ .width = 2576, .height = 1456 }, .{ .width = 1, .height = 1 } }) |source| {
        const modern = try screenshotSize(.anthropic_toolset, "claude-opus-4-8", source.width, source.height);
        try std.testing.expect(modern.width <= source.width and modern.height <= source.height);
        try std.testing.expect(@max(modern.width, modern.height) <= 2576);
        try std.testing.expect(((@as(u64, modern.width) + 27) / 28) * ((@as(u64, modern.height) + 27) / 28) <= 4784);
        try std.testing.expectEqualDeep(modern, try screenshotSize(.anthropic_toolset, "", modern.width, modern.height));
        const old = try screenshotSize(.anthropic_20251124, "claude-sonnet-4-6", source.width, source.height);
        try std.testing.expect(@max(old.width, old.height) <= 1568);
        try std.testing.expect(@as(u64, old.width) * old.height <= 1_150_000);
        const openai = try screenshotSize(.openai_computer, "computer-use-preview", source.width, source.height);
        try std.testing.expect(@max(openai.width, openai.height) <= 1024);
    }
    try std.testing.expectEqualDeep(Dimensions{ .width = 2576, .height = 1456 }, try screenshotSize(.anthropic_20251124, "anthropic/claude-opus-4.7", 2576, 1456));
    try std.testing.expectError(error.InvalidDimensions, screenshotSize(.anthropic_toolset, "", 0, 10));
}

test "native computer Anthropic members and canonical permission JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cases = [_]struct { name: []const u8, args: []const u8, tag: std.meta.Tag(contract.Operation) }{
        .{ .name = "screenshot", .args = "{}", .tag = .observe },
        .{ .name = "left_click", .args = "{\"coordinate\":[20,30],\"text\":\"Control_L+SHIFT\"}", .tag = .click },
        .{ .name = "right_click", .args = "{}", .tag = .click },
        .{ .name = "middle_click", .args = "{}", .tag = .click },
        .{ .name = "double_click", .args = "{}", .tag = .click },
        .{ .name = "triple_click", .args = "{}", .tag = .click },
        .{ .name = "left_click_drag", .args = "{\"start_coordinate\":[1,2],\"coordinate\":[30,40]}", .tag = .drag },
        .{ .name = "mouse_move", .args = "{\"coordinate\":[1,2]}", .tag = .move },
        .{ .name = "left_mouse_down", .args = "{}", .tag = .mouse_down },
        .{ .name = "left_mouse_up", .args = "{}", .tag = .mouse_up },
        .{ .name = "cursor_position", .args = "{}", .tag = .cursor },
        .{ .name = "scroll", .args = "{\"scroll_direction\":\"down\",\"scroll_amount\":3}", .tag = .scroll },
        .{ .name = "type", .args = "{\"text\":\"hello \\\"desktop\\\"\"}", .tag = .type },
        .{ .name = "key", .args = "{\"text\":\"CTRL+Return\",\"repeat\":4}", .tag = .key },
        .{ .name = "hold_key", .args = "{\"text\":\"Command+ArrowLeft\",\"duration\":0.1}", .tag = .hold_key },
        .{ .name = "wait", .args = "{\"duration\":300}", .tag = .wait },
    };
    for (cases) |case| {
        const actions = try decode(alloc, .anthropic_toolset, case.name, case.args, "buildbox", testSnapshot(800, 600), "claude-opus-4-8");
        try std.testing.expectEqual(@as(usize, 1), actions.len);
        try std.testing.expectEqual(case.tag, std.meta.activeTag(actions[0].op));
        const json = try std.json.parseFromSliceLeaky(Value, alloc, actions[0].json, .{});
        try std.testing.expectEqualStrings(@tagName(case.tag), json.object.get("action").?.string);
        try std.testing.expectEqualStrings("buildbox", json.object.get("machine").?.string);
        try std.testing.expect(json.object.get("coordinate") == null);
        if (case.tag == .observe) try std.testing.expect(actions[0].op.observe.image);
        var legacy_value = try std.json.parseFromSliceLeaky(Value, alloc, case.args, .{});
        try legacy_value.object.put(alloc, "action", .{ .string = case.name });
        const legacy_actions = try decode(alloc, .anthropic_20251124, "computer", try std.json.Stringify.valueAlloc(alloc, legacy_value, .{}), "buildbox", testSnapshot(800, 600), "claude-opus-4-7");
        try std.testing.expectEqualDeep(actions[0].op, legacy_actions[0].op);
    }
    const legacy = try decode(alloc, .anthropic_20251124, "computer", "{\"action\":\"key\",\"text\":\"Ctrl+Page_Down\"}", "buildbox", null, "claude-sonnet-4-6");
    try std.testing.expectEqualStrings("ctrl+pagedown", legacy[0].op.key.chord);
}

test "native computer points scale to full snapshot with strict bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const snapshot = testSnapshot(3840, 2160);
    const size = try screenshotSize(.anthropic_20251124, "claude-sonnet-4-6", snapshot.width, snapshot.height);
    const actions = try decode(alloc, .anthropic_20251124, "computer", try std.fmt.allocPrint(alloc, "{{\"action\":\"mouse_move\",\"coordinate\":[{d},{d}]}}", .{ size.width - 1, size.height - 1 }), "machine", snapshot, "claude-sonnet-4-6");
    try std.testing.expectEqualDeep(contract.Point{ scalePoint(@intCast(size.width - 1), size.width, snapshot.width), scalePoint(@intCast(size.height - 1), size.height, snapshot.height) }, actions[0].op.move.point);
    try std.testing.expectError(error.OutOfBounds, decode(alloc, .anthropic_toolset, "mouse_move", "{\"coordinate\":[-1,2]}", "machine", snapshot, ""));
    try std.testing.expectError(error.NoSnapshot, decode(alloc, .anthropic_toolset, "left_click", "{}", "machine", null, ""));
    try std.testing.expectError(error.NoSnapshot, decode(alloc, .anthropic_toolset, "scroll", "{\"scroll_direction\":\"up\",\"scroll_amount\":1}", "machine", null, ""));
}

test "native computer OpenAI action batches retain order keys and desktop permission arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const args =
        \\{"action":null,"actions":[{"type":"click","x":10,"y":20,"button":"wheel","keys":["SHIFT"]},{"type":"double_click","x":11,"y":21},{"type":"move","x":12,"y":22,"keys":["CTRL"]},{"type":"drag","path":[{"x":1,"y":2},{"x":3,"y":4}],"keys":["ALT"]},{"type":"scroll","x":1,"y":2,"scroll_x":-100,"scroll_y":250},{"type":"keypress","keys":["META","ARROWRIGHT"]},{"type":"type","text":"hello"},{"type":"wait"},{"type":"screenshot"}]}
    ;
    const actions = try decode(alloc, .openai_computer, "computer", args, "machine", testSnapshot(1024, 768), "computer-use-preview");
    try std.testing.expectEqual(@as(usize, 9), actions.len);
    try std.testing.expectEqual(protocol.Button.middle, actions[0].op.click.button);
    try std.testing.expectEqualSlices(protocol.Modifier, &.{.ctrl}, actions[2].op.move.modifiers);
    try std.testing.expectEqual(@as(i32, -1), actions[4].op.scroll.dx);
    try std.testing.expectEqual(@as(i32, 2), actions[4].op.scroll.dy);
    try std.testing.expectEqualStrings("super+right", actions[5].op.key.chord);
    try std.testing.expect(actions[8].op.observe.image);
    const permission = try std.json.parseFromSliceLeaky(Value, alloc, actions[0].json, .{});
    try std.testing.expectEqualStrings("click", permission.object.get("action").?.string);
    try std.testing.expect(permission.object.get("type") == null);
    try std.testing.expectEqualDeep(contract.Point{ 10, 20 }, actions[0].op.click.point.?);
    const single = try decode(alloc, .openai_computer, "computer", "{\"action\":{\"type\":\"keypress\",\"keys\":[\"CTRL\",\"+\"]}}", "machine", null, "");
    try std.testing.expectEqualStrings("ctrl+plus", single[0].op.key.chord);
    const shortcut = try decode(alloc, .openai_computer, "computer", "{\"type\":\"keypress\",\"keys\":[\"CTRL\",\"A\"]}", "machine", null, "");
    try std.testing.expectEqualStrings("ctrl+a", shortcut[0].op.key.chord);
    try std.testing.expectError(error.InvalidKey, decode(alloc, .openai_computer, "computer", "{\"type\":\"move\",\"x\":0,\"y\":0,\"keys\":[\"unknown\"]}", "machine", testSnapshot(800, 600), ""));
    try std.testing.expectError(error.InvalidModifier, decode(alloc, .openai_computer, "computer", "{\"type\":\"move\",\"x\":0,\"y\":0,\"keys\":[\"a\"]}", "machine", testSnapshot(800, 600), ""));
}

test "native computer OpenAI scroll distances round preserve direction and clamp" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cases = [_]struct { pixels: i32, detents: i32 }{
        .{ .pixels = 0, .detents = 0 },
        .{ .pixels = 1, .detents = 1 },
        .{ .pixels = 59, .detents = 1 },
        .{ .pixels = 60, .detents = 1 },
        .{ .pixels = 119, .detents = 1 },
        .{ .pixels = 120, .detents = 1 },
        .{ .pixels = 300, .detents = 3 },
        .{ .pixels = std.math.maxInt(i32), .detents = 100 },
    };
    for (cases) |case| {
        for ([_]i32{ 1, -1 }) |sign| {
            const json = try std.fmt.allocPrint(alloc, "{{\"type\":\"scroll\",\"x\":0,\"y\":0,\"scroll_x\":{d},\"scroll_y\":{d}}}", .{ case.pixels * sign, case.pixels * sign });
            const actions = try decode(alloc, .openai_computer, "computer", json, "machine", testSnapshot(800, 600), "");
            try std.testing.expectEqual(case.detents * sign, actions[0].op.scroll.dx);
            try std.testing.expectEqual(case.detents * sign, actions[0].op.scroll.dy);
        }
    }
    const minimum = try decode(alloc, .openai_computer, "computer", "{\"type\":\"scroll\",\"x\":0,\"y\":0,\"scroll_x\":-2147483648,\"scroll_y\":0}", "machine", testSnapshot(800, 600), "");
    try std.testing.expectEqual(@as(i32, -100), minimum[0].op.scroll.dx);
    try std.testing.expectError(error.IntegerOutOfRange, decode(alloc, .openai_computer, "computer", "{\"type\":\"scroll\",\"x\":0,\"y\":0,\"scroll_x\":2147483648,\"scroll_y\":0}", "machine", testSnapshot(800, 600), ""));
}

test "native computer decoder rejects malformed native actions at the public boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const snapshot = testSnapshot(800, 600);
    try std.testing.expectError(error.ExpectedObject, decode(alloc, .anthropic_toolset, "screenshot", "[]", "machine", null, ""));
    try std.testing.expectError(error.MissingMachine, decode(alloc, .anthropic_toolset, "screenshot", "{}", "", null, ""));
    try std.testing.expectError(error.UnsupportedAction, decode(alloc, .anthropic_toolset, "execute", "{}", "machine", null, ""));
    try std.testing.expectError(error.UnsupportedArgument, decode(alloc, .anthropic_toolset, "screenshot", "{\"machine\":\"other\"}", "machine", null, ""));
    try std.testing.expectError(error.ExpectedInteger, decode(alloc, .anthropic_toolset, "mouse_move", "{\"coordinate\":[1.5,2]}", "machine", snapshot, ""));
    try std.testing.expectError(error.OutOfBounds, decode(alloc, .anthropic_toolset, "mouse_move", "{\"coordinate\":[800,0]}", "machine", snapshot, ""));
    try std.testing.expectError(error.InvalidRepeat, decode(alloc, .anthropic_toolset, "key", "{\"text\":\"Tab\",\"repeat\":101}", "machine", null, ""));
    try std.testing.expectError(error.InvalidDuration, decode(alloc, .anthropic_toolset, "wait", "{\"duration\":300.1}", "machine", null, ""));
    try std.testing.expectError(error.InvalidKey, decode(alloc, .anthropic_toolset, "key", "{\"text\":\"unknown\"}", "machine", null, ""));
    try std.testing.expectError(error.InvalidModifier, decode(alloc, .anthropic_toolset, "left_click", "{\"text\":\"Tab\"}", "machine", snapshot, ""));
    try std.testing.expectError(error.NoSnapshot, decode(alloc, .anthropic_toolset, "left_mouse_down", "{}", "machine", null, ""));
    try std.testing.expectError(error.NoSnapshot, decode(alloc, .anthropic_toolset, "left_mouse_up", "{}", "machine", null, ""));
    try std.testing.expectError(error.AmbiguousActions, decode(alloc, .openai_computer, "computer", "{\"action\":{\"type\":\"wait\"},\"actions\":[{\"type\":\"wait\"}]}", "machine", null, ""));
    try std.testing.expectError(error.InvalidActions, decode(alloc, .openai_computer, "computer", "{\"actions\":[]}", "machine", null, ""));
    const nullable = try decode(alloc, .openai_computer, "computer", "{\"action\":{\"type\":\"wait\"},\"actions\":null}", "machine", null, "");
    try std.testing.expectEqual(@as(f64, 1), nullable[0].op.wait.seconds);
    const identity = try decode(alloc, .anthropic_toolset, "mouse_move", "{\"coordinate\":[799,599]}", "machine", snapshot, "");
    try std.testing.expectEqualDeep(contract.Point{ 799, 599 }, identity[0].op.move.point);
    const permission = try std.json.parseFromSliceLeaky(Value, alloc, identity[0].json, .{});
    try std.testing.expectEqual(@as(i64, 799), permission.object.get("point").?.array.items[0].integer);
    const scroll = try decode(alloc, .anthropic_toolset, "scroll", "{\"scroll_direction\":\"left\",\"scroll_amount\":3,\"text\":\"Alt+Shift\"}", "machine", snapshot, "");
    try std.testing.expect(scroll[0].op.scroll.point == null);
    try std.testing.expectEqual(@as(i32, -3), scroll[0].op.scroll.dx);
    try std.testing.expectEqualSlices(protocol.Modifier, &.{ .alt, .shift }, scroll[0].op.scroll.modifiers);
}
