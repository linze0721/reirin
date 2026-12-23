//! Ordered paired desktop actions. Policy and execution belong to the shared
//! computer runtime; this adapter owns only JSON decoding and rich results.
const std = @import("std");
const contract = @import("../../core/computer/contract.zig");
const protocol = @import("../../core/computer/protocol.zig");
const tool_dispatch = @import("../../core/tooling/tool_dispatch.zig");
const types = @import("../../core/shared/types.zig");

const Allocator = std.mem.Allocator;

pub const Input = struct {
    arena: std.heap.ArenaAllocator,
    actions: []const contract.Action,
    after: enum { observe, none } = .observe,

    pub fn deinit(self: *Input, _: Allocator) void {
        self.arena.deinit();
    }
};

pub fn decode(ctx: tool_dispatch.DispatchContext, args_json: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    var transferred = false;
    defer if (!transferred) arena.deinit();
    const alloc = arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, alloc, args_json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failure(ctx.allocator, "desktop arguments must be a JSON object with an ordered actions array"),
    };
    if (root != .object) return failure(ctx.allocator, "desktop arguments must be a JSON object with an ordered actions array");
    for (root.object.keys()) |key| {
        if (!std.mem.eql(u8, key, "actions") and !std.mem.eql(u8, key, "after")) return failure(ctx.allocator, "desktop accepts only actions and after");
    }
    const action_values = root.object.get("actions") orelse return failure(ctx.allocator, "desktop requires a nonempty ordered actions array");
    if (action_values != .array or action_values.array.items.len == 0) return failure(ctx.allocator, "desktop requires a nonempty ordered actions array");
    const after = if (root.object.get("after")) |raw| blk: {
        if (raw != .string) return failure(ctx.allocator, "desktop after must be observe or none");
        break :blk std.meta.stringToEnum(@FieldType(Input, "after"), raw.string) orelse return failure(ctx.allocator, "desktop after must be observe or none");
    } else .observe;
    const actions = try alloc.alloc(contract.Action, action_values.array.items.len);
    for (action_values.array.items, actions, 0..) |value, *action, index| {
        const op = parseAction(alloc, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LaunchRequiresExecutableExtension => return failure(ctx.allocator, "desktop launch requires an explicit executable filename with extension, for example msedge.exe; pass the .exe name, not an extensionless app name"),
            else => return .{ .failure = try std.fmt.allocPrint(ctx.allocator, "desktop action {d} is invalid: {s}", .{ index + 1, @errorName(err) }) },
        };
        if (ctx.native_computer) {
            switch (op) {
                .observe, .view => {},
                .click => |click| if (click.element == null) return failure(ctx.allocator, "native desktop click requires element"),
                .scroll => |scroll| if (scroll.element == null) return failure(ctx.allocator, "native desktop scroll requires element"),
                .type => |typing| if (typing.element == null) return failure(ctx.allocator, "native desktop type requires element"),
                .machines, .use, .windows, .focus, .set_value, .launch => {},
                else => return failure(ctx.allocator, "pixel actions must use the provider computer tool"),
            }
        }
        const machine = if (value.object.get("machine")) |raw| blk: {
            if (raw != .string or raw.string.len == 0) return failure(ctx.allocator, "desktop machine must be a nonempty paired name");
            break :blk raw.string;
        } else null;
        if (op == .use and machine == null) return failure(ctx.allocator, "desktop use requires machine");
        action.* = .{ .op = op, .machine = machine, .json = try std.json.Stringify.valueAlloc(alloc, value, .{}) };
    }
    const input = try ctx.allocator.create(Input);
    input.* = .{ .arena = arena, .actions = actions, .after = after };
    transferred = true;
    return .{ .input = .{ .ptr = input, .deinit_fn = tool_dispatch.deinitInput(Input) } };
}

pub fn call(ctx: tool_dispatch.DispatchContext, erased: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const computer = ctx.computer_runtime orelse return .{ .failure = try ctx.allocator.dupe(u8, tool_dispatch.desktop_unavailable_message) };
    const admission = ctx.computer_admission orelse return .{ .failure = try ctx.allocator.dupe(u8, "Desktop control is unavailable: per-action permission admission is not installed.") };
    const input = erased.as(Input);
    var batch = try computer.executeWithCaptureLimits(ctx.allocator, input.actions, admission, ctx.cancel_flag, ctx.computer_turn_id, .{
        .automatic_capture = input.after == .observe,
        .preserve_coordinate_space = ctx.native_computer,
        .auto_image_on_sparse_scene = ctx.native_vision,
    });
    defer batch.deinit();
    if (batch.review_feedback) {
        if (ctx.tool_result_memory_sink) |sink| {
            var memory = sink.* orelse types.ToolResultMemory{};
            memory.review_feedback = true;
            sink.* = memory;
        }
    }

    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    defer out.deinit();
    var images: std.ArrayList(types.ToolImage) = .empty;
    errdefer {
        for (images.items) |image| {
            ctx.allocator.free(image.data);
            ctx.allocator.free(image.mime_type);
            if (image.machine) |name| ctx.allocator.free(name);
        }
        images.deinit(ctx.allocator);
    }
    var failed = false;
    out.writer.writeAll("<desktop>\n") catch return error.OutOfMemory;
    for (batch.results, 0..) |result, index| {
        out.writer.print("<action name=\"{s}\"", .{@tagName(input.actions[index].op)}) catch return error.OutOfMemory;
        if (result.machine) |machine| {
            out.writer.print(" machine=\"{s}\"", .{machine}) catch return error.OutOfMemory;
        }
        if (result.failed) {
            out.writer.writeAll(" failed=\"true\"") catch return error.OutOfMemory;
        }
        if (result.text.len > 0) {
            out.writer.print(">{s}</action>\n", .{result.text}) catch return error.OutOfMemory;
        } else {
            out.writer.writeAll("/>\n") catch return error.OutOfMemory;
        }
        failed = failed or result.failed;
        for (result.images) |image| {
            const data = try ctx.allocator.dupe(u8, image.data);
            errdefer ctx.allocator.free(data);
            const mime_type = try ctx.allocator.dupe(u8, switch (image.format) {
                .png => "image/png",
                .jpeg => "image/jpeg",
            });
            errdefer ctx.allocator.free(mime_type);
            const machine = if (result.machine) |name| try ctx.allocator.dupe(u8, name) else null;
            errdefer if (machine) |name| ctx.allocator.free(name);
            try images.append(ctx.allocator, .{ .data = data, .mime_type = mime_type, .machine = machine });
        }
    }
    out.writer.writeAll("</desktop>") catch return error.OutOfMemory;
    const text = try out.toOwnedSlice();
    errdefer ctx.allocator.free(text);
    return .{ .rich = .{ .text = text, .images = try images.toOwnedSlice(ctx.allocator), .is_error = failed } };
}

pub fn readsOnly(_: tool_dispatch.ToolInput) bool {
    // Even observing can expose secrets. False also keeps desktop calls serial.
    return false;
}

pub fn isIrreversible(_: tool_dispatch.ToolInput) bool {
    return true;
}

fn failure(alloc: Allocator, text: []const u8) Allocator.Error!tool_dispatch.DecodeResult {
    return .{ .failure = try alloc.dupe(u8, text) };
}

fn parseAction(alloc: Allocator, value: std.json.Value) !contract.Operation {
    if (value != .object) return error.ExpectedActionObject;
    const object = value.object;
    const name = try string(object, "action");
    const tag = std.meta.stringToEnum(std.meta.Tag(contract.Operation), name) orelse return error.UnsupportedAction;
    return switch (tag) {
        .observe => blk: {
            try fields(object, &.{ "window", "region", "image", "settle", "find", "ask" });
            break :blk .{ .observe = .{
                .window = if (object.get("window") != null) try window(object) else null,
                .region = if (object.get("region")) |raw| try region(raw) else null,
                .image = try boolean(object, "image", false),
                .settle = try boolean(object, "settle", false),
                .find = if (object.get("find")) |raw| try strings(alloc, raw) else &.{},
                .ask = if (object.get("ask")) |raw| try questions(alloc, raw) else &.{},
            } };
        },
        .windows, .cursor => blk: {
            try fields(object, &.{});
            break :blk if (tag == .windows) .{ .windows = {} } else .{ .cursor = {} };
        },
        .machines, .use => blk: {
            try fields(object, &.{});
            break :blk if (tag == .machines) .{ .machines = {} } else .{ .use = {} };
        },
        .focus => blk: {
            try fields(object, &.{"window"});
            break :blk .{ .focus = .{ .window = try window(object) } };
        },
        .launch => blk: {
            try fields(object, &.{ "app", "args" });
            const app = try string(object, "app");
            if (std.mem.trim(u8, app, " \t\r\n").len == 0) return error.EmptyApp;
            _ = try contract.launchAppBasename(app);
            const args: []const []const u8 = if (object.get("args")) |raw| args: {
                if (raw != .array) return error.ExpectedStringArray;
                const values = try alloc.alloc([]const u8, raw.array.items.len);
                for (raw.array.items, values) |item, *value_| {
                    if (item != .string) return error.ExpectedStringArray;
                    value_.* = item.string;
                }
                break :args values;
            } else &.{};
            break :blk .{ .launch = .{ .app = app, .args = args } };
        },
        .click => blk: {
            try fields(object, &.{ "point", "element", "button", "count", "modifiers" });
            try pointOrElement(object);
            break :blk .{ .click = .{
                .point = if (object.get("point")) |raw| try point(raw) else null,
                .element = try element(object),
                .button = try button(object),
                .count = try count(object, "count", 3),
                .modifiers = try modifiers(alloc, object),
            } };
        },
        .move => blk: {
            try fields(object, &.{ "point", "modifiers" });
            break :blk .{ .move = .{ .point = try point(object.get("point") orelse return error.MissingPoint), .modifiers = try modifiers(alloc, object) } };
        },
        .drag => blk: {
            try fields(object, &.{ "path", "modifiers" });
            const path_value = object.get("path") orelse return error.MissingPath;
            if (path_value != .array or path_value.array.items.len < 2 or path_value.array.items.len > protocol.max_drag_points) return error.InvalidDragPath;
            const path = try alloc.alloc(contract.Point, path_value.array.items.len);
            for (path, path_value.array.items) |*item, raw| item.* = try point(raw);
            break :blk .{ .drag = .{ .path = path, .modifiers = try modifiers(alloc, object) } };
        },
        .mouse_down, .mouse_up => blk: {
            try fields(object, &.{"button"});
            const pressed = try button(object);
            break :blk if (tag == .mouse_down) .{ .mouse_down = .{ .button = pressed } } else .{ .mouse_up = .{ .button = pressed } };
        },
        .scroll => blk: {
            try fields(object, &.{ "point", "element", "dx", "dy", "modifiers" });
            try pointOrElement(object);
            break :blk .{ .scroll = .{
                .point = if (object.get("point")) |raw| try point(raw) else null,
                .element = try element(object),
                .dx = if (object.get("dx")) |raw| try integer(raw) else 0,
                .dy = if (object.get("dy")) |raw| try integer(raw) else 0,
                .modifiers = try modifiers(alloc, object),
            } };
        },
        .type => blk: {
            try fields(object, &.{ "text", "element" });
            break :blk .{ .type = .{ .text = try string(object, "text"), .element = try element(object) } };
        },
        .set_value => blk: {
            try fields(object, &.{ "element", "value" });
            break :blk .{ .set_value = .{ .element = (try element(object)) orelse return error.MissingElement, .value = try string(object, "value") } };
        },
        .key => blk: {
            try fields(object, &.{ "chord", "repeat" });
            break :blk .{ .key = .{ .chord = try chord(object), .repeat = try count(object, "repeat", 100) } };
        },
        .hold_key => blk: {
            try fields(object, &.{ "chord", "seconds" });
            break :blk .{ .hold_key = .{ .chord = try chord(object), .seconds = try seconds(object) } };
        },
        .view => blk: {
            try fields(object, &.{ "element", "region" });
            if ((object.get("element") != null) == (object.get("region") != null)) return error.ExpectedElementOrRegion;
            break :blk .{ .view = .{
                .element = try element(object),
                .region = if (object.get("region")) |raw| try region(raw) else null,
            } };
        },
        .wait => blk: {
            try fields(object, &.{ "seconds", "until", "timeout", "region" });
            if ((object.get("seconds") != null) == (object.get("until") != null)) return error.ExpectedSecondsOrUntil;
            if (object.get("seconds") != null) {
                if (object.get("timeout") != null or object.get("region") != null) return error.UnsupportedArgument;
                break :blk .{ .wait = .{ .seconds = try seconds(object) } };
            }
            if (!std.mem.eql(u8, try string(object, "until"), "stable")) return error.InvalidUntil;
            break :blk .{ .wait = .{
                .until = .stable,
                .timeout = if (object.get("timeout")) |raw| blk_timeout: {
                    const timeout = try secondsValue(raw);
                    if (timeout > @as(f64, @floatFromInt(std.math.maxInt(u32))) / 1000) return error.SecondsOutOfRange;
                    break :blk_timeout timeout;
                } else 3,
                .region = if (object.get("region")) |raw| try region(raw) else null,
            } };
        },
    };
}

fn fields(object: std.json.ObjectMap, allowed: []const []const u8) !void {
    for (object.keys()) |key| {
        if (std.mem.eql(u8, key, "action") or std.mem.eql(u8, key, "machine")) continue;
        for (allowed) |name| {
            if (std.mem.eql(u8, key, name)) break;
        } else return error.UnsupportedArgument;
    }
}

fn pointOrElement(object: std.json.ObjectMap) !void {
    if ((object.get("point") != null) == (object.get("element") != null)) return error.ExpectedPointOrElement;
}

fn element(object: std.json.ObjectMap) !?[]const u8 {
    const raw = object.get("element") orelse return null;
    if (raw != .string) return error.InvalidElementToken;
    _ = try contract.ElementToken.parse(raw.string);
    return raw.string;
}

fn string(object: std.json.ObjectMap, name: []const u8) ![]const u8 {
    const value = object.get(name) orelse return error.MissingString;
    if (value != .string) return error.ExpectedString;
    return value.string;
}

fn chord(object: std.json.ObjectMap) ![]const u8 {
    const value = try string(object, "chord");
    if (std.mem.trim(u8, value, " \t\r\n").len == 0) return error.EmptyChord;
    return value;
}

fn boolean(object: std.json.ObjectMap, name: []const u8, default: bool) !bool {
    const value = object.get(name) orelse return default;
    if (value != .bool) return error.ExpectedBoolean;
    return value.bool;
}

fn window(object: std.json.ObjectMap) !u64 {
    const value = object.get("window") orelse return error.MissingWindow;
    return switch (value) {
        .integer => |number| std.math.cast(u64, number) orelse error.InvalidWindow,
        .number_string => |number| std.fmt.parseInt(u64, number, 10) catch error.InvalidWindow,
        else => error.InvalidWindow,
    };
}

fn integer(value: std.json.Value) !i32 {
    if (value != .integer) return error.ExpectedInteger;
    return std.math.cast(i32, value.integer) orelse error.IntegerOutOfRange;
}

fn point(value: std.json.Value) !contract.Point {
    if (value != .array or value.array.items.len != 2) return error.InvalidPoint;
    return .{ try integer(value.array.items[0]), try integer(value.array.items[1]) };
}

fn region(value: std.json.Value) ![4]i32 {
    if (value != .array or value.array.items.len != 4) return error.InvalidRegion;
    var coordinates: [4]i32 = undefined;
    for (&coordinates, value.array.items) |*coordinate, item| coordinate.* = try integer(item);
    if (coordinates[0] < 0 or coordinates[1] < 0 or coordinates[2] <= coordinates[0] or coordinates[3] <= coordinates[1]) return error.InvalidRegion;
    return coordinates;
}

fn strings(alloc: Allocator, value: std.json.Value) ![]const []const u8 {
    if (value != .array) return error.ExpectedStringArray;
    const items = try alloc.alloc([]const u8, value.array.items.len);
    for (items, value.array.items) |*item, raw| {
        if (raw != .string) return error.ExpectedStringArray;
        item.* = raw.string;
    }
    return items;
}

fn questions(alloc: Allocator, value: std.json.Value) ![]const protocol.Question {
    if (value != .array) return error.ExpectedQuestionArray;
    const items = try alloc.alloc(protocol.Question, value.array.items.len);
    for (items, value.array.items) |*item, raw| {
        if (raw != .object) return error.ExpectedQuestionObject;
        const object = raw.object;
        for (object.keys()) |key| {
            for ([_][]const u8{ "id", "question", "kind", "options" }) |allowed| {
                if (std.mem.eql(u8, key, allowed)) break;
            } else return error.UnsupportedQuestionArgument;
        }
        const kind = std.meta.stringToEnum(@FieldType(protocol.Question, "kind"), try string(object, "kind")) orelse return error.InvalidQuestionKind;
        const options = if (object.get("options")) |options| try strings(alloc, options) else &.{};
        if (kind == .choice and (options.len < 2 or options.len > 16)) return error.InvalidQuestionOptions;
        item.* = .{
            .id = try string(object, "id"),
            .question = try string(object, "question"),
            .kind = kind,
            .options = options,
        };
    }
    return items;
}

fn button(object: std.json.ObjectMap) !protocol.Button {
    if (object.get("button") == null) return .left;
    return std.meta.stringToEnum(protocol.Button, try string(object, "button")) orelse error.InvalidButton;
}

fn modifiers(alloc: Allocator, object: std.json.ObjectMap) ![]const protocol.Modifier {
    const value = object.get("modifiers") orelse return &.{};
    if (value != .array) return error.ExpectedModifiers;
    const items = try alloc.alloc(protocol.Modifier, value.array.items.len);
    for (items, value.array.items) |*item, raw| {
        if (raw != .string) return error.InvalidModifier;
        item.* = std.meta.stringToEnum(protocol.Modifier, raw.string) orelse return error.InvalidModifier;
    }
    return items;
}

fn count(object: std.json.ObjectMap, name: []const u8, maximum: u8) !u8 {
    const value = object.get(name) orelse return 1;
    const number = try integer(value);
    if (number < 1 or number > maximum) return error.CountOutOfRange;
    return @intCast(number);
}

fn seconds(object: std.json.ObjectMap) !f64 {
    const number = try secondsValue(object.get("seconds") orelse return error.MissingSeconds);
    if (number > 300) return error.SecondsOutOfRange;
    return number;
}

fn secondsValue(value: std.json.Value) !f64 {
    const number: f64 = switch (value) {
        .integer => |raw_number| @floatFromInt(raw_number),
        .float => |raw_number| raw_number,
        else => return error.ExpectedSeconds,
    };
    if (!std.math.isFinite(number) or number < 0) return error.SecondsOutOfRange;
    return number;
}

test "desktop decodes every supported ordered action" {
    const decoded = try decode(.{ .allocator = std.testing.allocator },
        \\{"actions":[
        \\ {"action":"observe","window":42,"image":false},
        \\ {"action":"windows"},
        \\ {"action":"focus","window":42},
        \\ {"action":"click","point":[12,34],"button":"right","count":3,"modifiers":["ctrl","shift"]},
        \\ {"action":"move","point":[56,78]},
        \\ {"action":"drag","path":[[1,2],[3,4],[5,6]],"modifiers":["alt"]},
        \\ {"action":"mouse_down"},
        \\ {"action":"mouse_up","button":"forward"},
        \\ {"action":"scroll","point":[9,10],"dx":-2,"dy":3,"modifiers":["super"]},
        \\ {"action":"type","text":"こんにちは\n"},
        \\ {"action":"key","chord":"ctrl+s","repeat":100},
        \\ {"action":"hold_key","chord":"shift+a","seconds":0.25},
        \\ {"action":"view","region":[10,20,30,40]},
        \\ {"action":"wait","seconds":1.5},
        \\ {"action":"cursor"}
        \\]}
    );
    const input = switch (decoded) {
        .input => |value| value,
        .failure => |reason| {
            defer std.testing.allocator.free(reason);
            return error.TestUnexpectedDecodeFailure;
        },
    };
    defer input.deinit(std.testing.allocator);
    const actions = input.as(Input).actions;
    try std.testing.expectEqual(@as(usize, 15), actions.len);
    const names = [_][]const u8{ "observe", "windows", "focus", "click", "move", "drag", "mouse_down", "mouse_up", "scroll", "type", "key", "hold_key", "view", "wait", "cursor" };
    for (actions, names) |action, name| try std.testing.expectEqualStrings(name, @tagName(action.op));
    try std.testing.expectEqual(@as(?u64, 42), actions[0].op.observe.window);
    try std.testing.expect(!actions[0].op.observe.image);
    try std.testing.expectEqual(@as(i32, 12), actions[3].op.click.point.?[0]);
    try std.testing.expectEqual(protocol.Button.right, actions[3].op.click.button);
    try std.testing.expectEqual(@as(u8, 3), actions[3].op.click.count);
    try std.testing.expectEqual(protocol.Modifier.ctrl, actions[3].op.click.modifiers[0]);
    try std.testing.expectEqual(@as(usize, 3), actions[5].op.drag.path.len);
    try std.testing.expectEqual(@as(i32, 5), actions[5].op.drag.path[2][0]);
    try std.testing.expectEqual(protocol.Button.left, actions[6].op.mouse_down.button);
    try std.testing.expectEqual(@as(i32, -2), actions[8].op.scroll.dx);
    try std.testing.expectEqualStrings("こんにちは\n", actions[9].op.type.text);
    try std.testing.expectEqual(@as(u8, 100), actions[10].op.key.repeat);
    try std.testing.expectEqual(@as(f64, 0.25), actions[11].op.hold_key.seconds);
    try std.testing.expectEqual(@as(i32, 40), actions[12].op.view.region.?[3]);
    try std.testing.expectEqual(@as(f64, 1.5), actions[13].op.wait.seconds.?);
    try std.testing.expect(std.mem.find(u8, actions[9].json, "こんにちは") != null);
    try std.testing.expect(!readsOnly(input));
}

test "desktop retains paired machine names and element actions with exact action JSON" {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc },
        \\{"actions":[{"action":"machines"},{"action":"use","machine":"buildbox"},{"action":"observe","machine":"buildbox","find":["button"]},{"action":"click","machine":"first","element":"s7:2"},{"action":"scroll","element":"s7:2","dy":3},{"action":"type","machine":"workstation","element":"s7:3","text":"hello"},{"action":"set_value","element":"s7:3","value":"world"},{"action":"move","point":[1,2],"modifiers":["ctrl"]}]}
    );
    const input = switch (decoded) {
        .input => |value| value,
        .failure => |reason| {
            defer alloc.free(reason);
            return error.TestUnexpectedDecodeFailure;
        },
    };
    defer input.deinit(alloc);
    const actions = input.as(Input).actions;
    try std.testing.expect(actions[0].op == .machines);
    try std.testing.expect(actions[0].machine == null);
    try std.testing.expect(actions[1].op == .use);
    try std.testing.expectEqualStrings("buildbox", actions[1].machine.?);
    try std.testing.expectEqualStrings("buildbox", actions[2].machine.?);
    try std.testing.expectEqualStrings("button", actions[2].op.observe.find[0]);
    try std.testing.expectEqualStrings("s7:2", actions[3].op.click.element.?);
    try std.testing.expect(actions[3].op.click.point == null);
    try std.testing.expectEqualStrings("first", actions[3].machine.?);
    try std.testing.expectEqualStrings("workstation", actions[5].machine.?);
    try std.testing.expect(std.mem.find(u8, actions[5].json, "workstation") != null);
    try std.testing.expectEqualStrings("world", actions[6].op.set_value.value);
    try std.testing.expect(std.mem.find(u8, actions[6].json, "world") != null);
    const encoded = try std.json.Stringify.valueAlloc(alloc, actions[6].op, .{});
    defer alloc.free(encoded);
    try std.testing.expect(std.mem.find(u8, encoded, "s7:3") != null);
    try std.testing.expectEqual(protocol.Modifier.ctrl, actions[7].op.move.modifiers[0]);
}

test "desktop rejects unsupported surfaces and malformed action arguments" {
    const cases = [_][]const u8{
        "[]",
        "{}",
        "{\"actions\":[]}",
        "{\"actions\":\"observe\"}",
        "{\"actions\":[{\"action\":\"observe\"}],\"machine\":\"local\"}",
        "{\"actions\":[{\"action\":\"observe\",\"machine\":42}]}",
        "{\"actions\":[{\"action\":\"observe\",\"machine\":\"\"}]}",
        "{\"actions\":[{\"action\":\"use\"}]}",
        "{\"actions\":[{\"action\":\"launch\"}]}",
        "{\"actions\":[{\"action\":\"launch\",\"app\":\" \"}]}",
        "{\"actions\":[{\"action\":\"launch\",\"app\":\"msedge\"}]}",
        "{\"actions\":[{\"action\":\"launch\",\"app\":\"C:\\\\apps.with.dots\\\\msedge\"}]}",
        "{\"actions\":[{\"action\":\"launch\",\"app\":\"edge.exe\",\"args\":[1]}]}",
        "{\"actions\":[{\"action\":\"set_value\",\"element\":\"s1:1\"}]}",
        "{\"actions\":[{\"action\":\"click\",\"element\":\"s1:1\",\"point\":[1,2]}]}",
        "{\"actions\":[{\"action\":\"scroll\"}]}",
        "{\"actions\":[{\"action\":\"type\",\"text\":\"x\",\"element\":\"broken\"}]}",
        "{\"actions\":[{\"action\":\"focus\",\"window\":\"42\"}]}",
        "{\"actions\":[{\"action\":\"click\",\"point\":[1]}]}",
        "{\"actions\":[{\"action\":\"move\",\"point\":[1.5,2]}]}",
        "{\"actions\":[{\"action\":\"move\",\"point\":[2147483648,2]}]}",
        "{\"actions\":[{\"action\":\"click\",\"point\":[1,2],\"count\":4}]}",
        "{\"actions\":[{\"action\":\"mouse_down\",\"button\":\"wheel\"}]}",
        "{\"actions\":[{\"action\":\"click\",\"point\":[1,2],\"modifiers\":[\"meta\"]}]}",
        "{\"actions\":[{\"action\":\"drag\",\"path\":[[1,2]]}]}",
        "{\"actions\":[{\"action\":\"scroll\",\"point\":[1,2],\"dy\":1.5}]}",
        "{\"actions\":[{\"action\":\"key\",\"chord\":\"\"}]}",
        "{\"actions\":[{\"action\":\"key\",\"chord\":\"ctrl+s\",\"repeat\":101}]}",
        "{\"actions\":[{\"action\":\"hold_key\",\"chord\":\"a\",\"seconds\":301}]}",
        "{\"actions\":[{\"action\":\"wait\",\"seconds\":-1}]}",
        "{\"actions\":[{\"action\":\"view\",\"region\":[10,20,5,40]}]}",
        "{\"actions\":[{\"action\":\"windows\",\"point\":[1,2]}]}",
    };
    for (cases) |json| {
        const decoded = try decode(.{ .allocator = std.testing.allocator }, json);
        switch (decoded) {
            .failure => |reason| std.testing.allocator.free(reason),
            .input => |input| {
                defer input.deinit(std.testing.allocator);
                return error.TestExpectedDecodeFailure;
            },
        }
    }
}

test "desktop fails closed without a runtime or per-action admission" {
    const computer_runtime = @import("../../core/computer/runtime.zig");
    const alloc = std.testing.allocator;
    var computer = computer_runtime.Runtime.init(alloc, .{});
    defer computer.deinit();
    const decoded = try decode(.{ .allocator = alloc }, "{\"actions\":[{\"action\":\"windows\"}]}");
    const input = switch (decoded) {
        .input => |value| value,
        .failure => |reason| {
            defer alloc.free(reason);
            return error.TestUnexpectedDecodeFailure;
        },
    };
    defer input.deinit(alloc);

    const no_runtime = try call(.{ .allocator = alloc }, input);
    defer no_runtime.deinit(alloc);
    try std.testing.expect(no_runtime == .failure);
    try std.testing.expectEqualStrings(tool_dispatch.desktop_unavailable_message, no_runtime.failure);

    const no_admission = try call(.{ .allocator = alloc, .computer_runtime = &computer }, input);
    defer no_admission.deinit(alloc);
    switch (no_admission) {
        .failure => |body| try std.testing.expectEqualStrings("Desktop control is unavailable: per-action permission admission is not installed.", body),
        else => return error.TestExpectedFailure,
    }
}

test "enabled desktop halts before admission without pairing, gateway, or login" {
    const computer_runtime = @import("../../core/computer/runtime.zig");
    const test_env = @import("../../core/shared/test_env.zig");
    const Gate = struct {
        calls: usize = 0,

        fn check(raw: *anyopaque, _: Allocator, _: []const u8, _: []const u8, _: []const u8, _: bool) !computer_runtime.AdmissionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return .{};
        }
    };
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var gate: Gate = .{};
    var computer = computer_runtime.Runtime.init(alloc, .{});
    defer computer.deinit();
    const decoded = try decode(.{ .allocator = alloc }, "{\"actions\":[{\"action\":\"windows\"},{\"action\":\"machines\"}]}");
    const input = switch (decoded) {
        .input => |value| value,
        .failure => |reason| {
            defer alloc.free(reason);
            return error.TestUnexpectedDecodeFailure;
        },
    };
    defer input.deinit(alloc);
    const cases = [_]enum { no_pairing, no_gateway }{ .no_pairing, .no_gateway };
    for (cases) |case| {
        if (case == .no_gateway) try @import("../../core/computer/machines.zig").add(alloc, .{
            .name = "buildbox",
            .machine_id = "m_0123456789abcdef",
            .public_key_b64 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            .platform = "linux",
            .paired_at = 1,
        });
        const result = try call(.{
            .allocator = alloc,
            .computer_runtime = &computer,
            .computer_admission = .{ .context = &gate, .check_fn = Gate.check },
        }, input);
        defer result.deinit(alloc);
        const rich = switch (result) {
            .rich => |value| value,
            else => return error.TestExpectedRichResult,
        };
        try std.testing.expect(rich.is_error);
        try std.testing.expectEqual(@as(usize, 0), rich.images.len);
        const xml_prefix = "<desktop>\n";
        const xml_suffix = "\n</desktop>";
        try std.testing.expect(std.mem.startsWith(u8, rich.text, xml_prefix));
        try std.testing.expect(std.mem.endsWith(u8, rich.text, xml_suffix));
        const inner = rich.text[xml_prefix.len .. rich.text.len - xml_suffix.len];
        var lines = std.mem.splitScalar(u8, inner, '\n');
        const first_action = lines.next() orelse return error.TestUnexpectedResult;
        const second_action = lines.next() orelse return error.TestUnexpectedResult;
        try std.testing.expect(lines.next() == null);
        try std.testing.expect(std.mem.startsWith(u8, first_action, "<action name=\"windows\""));
        try std.testing.expect(std.mem.find(u8, first_action, " failed=\"true\">") != null);
        try std.testing.expect(std.mem.endsWith(u8, first_action, "</action>"));
        try std.testing.expectEqualStrings("<action name=\"machines\" failed=\"true\">" ++ contract.halt_note ++ "</action>", second_action);
        try std.testing.expectEqual(@as(usize, 0), gate.calls);
    }
}

fn checkDecodeAllocationFailures(alloc: Allocator) !void {
    const decoded = try decode(.{ .allocator = alloc }, "{\"actions\":[{\"action\":\"drag\",\"path\":[[1,2],[3,4],[5,6]],\"modifiers\":[\"ctrl\"]},{\"action\":\"type\",\"text\":\"hello\"}]}");
    switch (decoded) {
        .input => |input| input.deinit(alloc),
        .failure => |reason| {
            defer alloc.free(reason);
            return error.TestUnexpectedDecodeFailure;
        },
    }
}

test "desktop decoder releases all partial allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkDecodeAllocationFailures, .{});
}

test "desktop native mode restricts pixel input and defaults observation to scene data" {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc, .native_computer = true }, "{\"actions\":[{\"action\":\"observe\"},{\"action\":\"click\",\"element\":\"s1:2\"}]}");
    const input = switch (decoded) {
        .input => |value| value,
        .failure => |reason| {
            defer alloc.free(reason);
            return error.TestUnexpectedDecodeFailure;
        },
    };
    defer input.deinit(alloc);
    try std.testing.expect(!input.as(Input).actions[0].op.observe.image);
    for ([_][]const u8{
        "{\"actions\":[{\"action\":\"click\",\"point\":[1,2]}]}",
        "{\"actions\":[{\"action\":\"type\",\"text\":\"hello\"}]}",
        "{\"actions\":[{\"action\":\"key\",\"chord\":\"ctrl+s\"}]}",
    }) |json| {
        switch (try decode(.{ .allocator = alloc, .native_computer = true }, json)) {
            .failure => |reason| alloc.free(reason),
            .input => |unexpected| {
                unexpected.deinit(alloc);
                return error.TestExpectedDecodeFailure;
            },
        }
    }
}

test "desktop launch decodes executable and ordered string arguments" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |native| {
        const decoded = try decode(.{ .allocator = alloc, .native_computer = native }, "{\"actions\":[{\"action\":\"launch\",\"app\":\"msedge.exe\",\"args\":[\"--new-window\",\"https://example.com\"]},{\"action\":\"launch\",\"app\":\"notepad.exe\"}]}");
        const input = switch (decoded) {
            .input => |value| value,
            .failure => |reason| {
                defer alloc.free(reason);
                return error.TestUnexpectedDecodeFailure;
            },
        };
        defer input.deinit(alloc);
        const actions = input.as(Input).actions;
        try std.testing.expectEqualStrings("msedge.exe", actions[0].op.launch.app);
        try std.testing.expectEqualStrings("--new-window", actions[0].op.launch.args[0]);
        try std.testing.expectEqualStrings("https://example.com", actions[0].op.launch.args[1]);
        try std.testing.expectEqual(@as(usize, 0), actions[1].op.launch.args.len);
        try std.testing.expect(!actions[0].isObservation());
    }
}

test "desktop view accepts one element or one region in full and native modes" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |native| {
        const decoded = try decode(.{ .allocator = alloc, .native_computer = native },
            \\{"actions":[{"action":"view","element":"s12:3"},{"action":"view","region":[10,20,130,240]}]}
        );
        const input = switch (decoded) {
            .input => |value| value,
            .failure => |reason| {
                defer alloc.free(reason);
                return error.TestUnexpectedDecodeFailure;
            },
        };
        defer input.deinit(alloc);
        const actions = input.as(Input).actions;
        try std.testing.expectEqual(@as(usize, 2), actions.len);
        try std.testing.expect(actions[0].op == .view);
        try std.testing.expectEqualStrings("s12:3", actions[0].op.view.element.?);
        try std.testing.expect(actions[0].op.view.region == null);
        try std.testing.expect(actions[1].op == .view);
        try std.testing.expect(actions[1].op.view.element == null);
        try std.testing.expectEqualDeep([4]i32{ 10, 20, 130, 240 }, actions[1].op.view.region.?);
    }
}

test "cu v2 stable wait decodes timeout seconds and region independently of timed waits" {
    const alloc = std.testing.allocator;
    const decoded = try decode(.{ .allocator = alloc },
        \\{"actions":[
        \\ {"action":"wait","until":"stable","timeout":1.25,"region":[3,5,127,241]},
        \\ {"action":"wait","until":"stable"},
        \\ {"action":"wait","until":"stable","timeout":0},
        \\ {"action":"wait","seconds":2.5}
        \\]}
    );
    const input = switch (decoded) {
        .input => |value| value,
        .failure => |reason| {
            defer alloc.free(reason);
            return error.TestUnexpectedDecodeFailure;
        },
    };
    defer input.deinit(alloc);
    const actions = input.as(Input).actions;
    try std.testing.expectEqual(@as(usize, 4), actions.len);
    for (actions) |action| try std.testing.expect(action.op == .wait);
    const explicit = actions[0].op.wait;
    try std.testing.expect(explicit.until.? == .stable);
    try std.testing.expect(explicit.seconds == null);
    try std.testing.expectEqual(@as(f64, 1.25), explicit.timeout);
    try std.testing.expectEqualDeep([4]i32{ 3, 5, 127, 241 }, explicit.region.?);
    const defaults = actions[1].op.wait;
    try std.testing.expect(defaults.until.? == .stable);
    try std.testing.expect(defaults.seconds == null);
    try std.testing.expectEqual(@as(f64, 3), defaults.timeout);
    try std.testing.expect(defaults.region == null);
    try std.testing.expect(actions[2].op.wait.until.? == .stable);
    try std.testing.expectEqual(@as(f64, 0), actions[2].op.wait.timeout);
    try std.testing.expectEqual(@as(?f64, 2.5), actions[3].op.wait.seconds);
    try std.testing.expect(actions[3].op.wait.until == null);
    try std.testing.expect(actions[3].op.wait.region == null);
}

test "desktop after defaults to observe and accepts only observe or none" {
    const alloc = std.testing.allocator;
    const accepted = [_]struct { json: []const u8, after: @FieldType(Input, "after") }{
        .{ .json = "{\"actions\":[{\"action\":\"windows\"}]}", .after = .observe },
        .{ .json = "{\"actions\":[{\"action\":\"windows\"}],\"after\":\"observe\"}", .after = .observe },
        .{ .json = "{\"actions\":[{\"action\":\"windows\"}],\"after\":\"none\"}", .after = .none },
    };
    for (accepted) |case| {
        const input = switch (try decode(.{ .allocator = alloc }, case.json)) {
            .input => |value| value,
            .failure => |reason| {
                defer alloc.free(reason);
                return error.TestUnexpectedDecodeFailure;
            },
        };
        defer input.deinit(alloc);
        try std.testing.expectEqual(case.after, input.as(Input).after);
    }
    for ([_][]const u8{ "\"capture\"", "\"Observe\"", "\"\"", "null", "false", "0", "[]", "{}" }) |raw| {
        const json = try std.fmt.allocPrint(alloc, "{{\"actions\":[{{\"action\":\"windows\"}}],\"after\":{s}}}", .{raw});
        defer alloc.free(json);
        switch (try decode(.{ .allocator = alloc }, json)) {
            .failure => |reason| {
                defer alloc.free(reason);
                try std.testing.expectEqualStrings("desktop after must be observe or none", reason);
            },
            .input => |unexpected| {
                unexpected.deinit(alloc);
                return error.TestExpectedDecodeFailure;
            },
        }
    }
}

test "desktop rejects removed actions and ambiguous view selectors with exact reasons in full and native modes" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { action: []const u8, reason: []const u8 }{
        .{ .action = "{\"action\":\"zoom\",\"region\":[10,20,130,240]}", .reason = "UnsupportedAction" },
        .{ .action = "{\"action\":\"observe\",\"tree\":true}", .reason = "UnsupportedArgument" },
        .{ .action = "{\"action\":\"observe\",\"query\":\"button\"}", .reason = "UnsupportedArgument" },
        .{ .action = "{\"action\":\"view\"}", .reason = "ExpectedElementOrRegion" },
        .{ .action = "{\"action\":\"view\",\"element\":\"s12:3\",\"region\":[10,20,130,240]}", .reason = "ExpectedElementOrRegion" },
    };
    for ([_]bool{ false, true }) |native| {
        for (cases) |case| {
            const json = try std.fmt.allocPrint(alloc, "{{\"actions\":[{s}]}}", .{case.action});
            defer alloc.free(json);
            switch (try decode(.{ .allocator = alloc, .native_computer = native }, json)) {
                .failure => |reason| {
                    defer alloc.free(reason);
                    const expected = try std.fmt.allocPrint(alloc, "desktop action 1 is invalid: {s}", .{case.reason});
                    defer alloc.free(expected);
                    try std.testing.expectEqualStrings(expected, reason);
                },
                .input => |unexpected| {
                    unexpected.deinit(alloc);
                    return error.TestExpectedDecodeFailure;
                },
            }
        }
    }
}
