//! Wire contract between reirin and its paired `reirin-computer` agent.
//! One request or response per newline-terminated JSON frame. Both
//! executables import this file; it depends only on the standard library.
//!
//! Wire coordinates are desktop-absolute device pixels. The agent maps
//! gateway image-pixel boxes back to device pixels before returning a scene.
const std = @import("std");

pub const version: u32 = 2;
/// Largest accepted frame, newline excluded.
pub const max_frame_bytes: usize = 24 * 1024 * 1024;
/// Text, titles, names, and values are cut to this many bytes by the helper.
pub const max_text_bytes: usize = 4096;
pub const max_drag_points: usize = 4096;
pub const max_tree_nodes: u32 = 2000;
pub const default_tree_nodes: u32 = 250;
pub const default_tree_depth: u32 = 25;

pub const Point = struct { x: i32, y: i32 };

pub const Rect = struct {
    x: i32,
    y: i32,
    width: u32,
    height: u32,

    pub fn contains(self: Rect, point: Point) bool {
        const dx = @as(i64, point.x) - self.x;
        const dy = @as(i64, point.y) - self.y;
        return dx >= 0 and dy >= 0 and dx < self.width and dy < self.height;
    }
};

pub const Button = enum { left, right, middle, back, forward };
pub const Modifier = enum { shift, ctrl, alt, super };
pub const ImageFormat = enum { png, jpeg };

pub const Request = struct {
    id: u64,
    /// Relative deadline the helper enforces for this request.
    deadline_ms: u32 = 30_000,
    op: Op,
};

pub const Op = union(enum) {
    hello: Hello,
    capture: Capture,
    windows: Windows,
    tree: Tree,
    settle: Settle,
    observe: Observe,
    act: Action,
    release_all: void,
    cancel: Cancel,
    shutdown: void,
};

pub const Hello = struct {
    protocol: u32 = version,
    /// Processes whose windows the helper must never send input to and must
    /// paint out of every capture: reirin itself and its terminal ancestors.
    protected_pids: []const u32 = &.{},
    /// Omitted means the real interactive desktop. An agent that cannot honor
    /// `.virtual` must fail the hello instead of falling back.
    desktop: ?DesktopMode = null,
};

pub const DesktopMode = enum { real, virtual };

pub const Capture = struct {
    /// Display id from `HelloResult.displays`; null captures the primary.
    display: ?u32 = null,
    /// Device-pixel region inside the display; null captures it whole.
    region: ?Rect = null,
    /// Downscale until the long edge and pixel count fit; aspect is kept.
    max_long_edge: u32 = 1568,
    max_pixels: u32 = 1_150_000,
    format: ImageFormat = .png,
};

pub const Settle = struct {
    window: ?u64 = null,
    region: ?Rect = null,
    timeout_ms: u32 = 3000,
};
pub const SettleResult = struct { stable: bool, waited_ms: u32 };
pub const Question = struct {
    id: []const u8,
    question: []const u8,
    kind: enum { bool, choice },
    options: []const []const u8 = &.{},
};
pub const Observe = struct {
    window: ?u64 = null,
    region: ?Rect = null,
    settle: ?Settle = null,
    find: []const []const u8 = &.{},
    ask: []const Question = &.{},
    image: ?ImageRequest = null,
};
pub const ImageRequest = struct { max_long_edge: u32 = 1568, max_pixels: u32 = 1_150_000, format: ImageFormat = .png };
pub const ElementSource = enum { uia, ocr };
pub const SceneElement = struct {
    index: u32,
    role: []const u8,
    text: []const u8 = "",
    frame: Rect,
    source: ElementSource,
    node: ?u32 = null,
    actions: []const []const u8 = &.{},
    confidence: ?f32 = null,
};
pub const FindResult = struct { target: []const u8, present: f32, frame: ?Rect = null, element: ?u32 = null };
pub const Answer = struct { id: []const u8, value: ?bool = null, choice: ?[]const u8 = null, p: f32 };
pub const PerceptionState = enum { ok, unavailable, skipped };
pub const Scene = struct {
    snapshot: u32,
    window: ?u64 = null,
    source: Rect,
    settled: ?SettleResult = null,
    elements: []const SceneElement,
    /// Missing accessibility source data, not an output element-count limit.
    omitted: u32 = 0,
    find: []const FindResult = &.{},
    ask: []const Answer = &.{},
    perception: PerceptionState,
    perception_error: ?[]const u8 = null,
    image: ?Image = null,
    timing_ms: struct { settle: u32 = 0, capture: u32 = 0, tree: u32 = 0, perceive: u32 = 0, ocr: u32 = 0, find: u32 = 0, ask: u32 = 0 } = .{},
};

pub const Windows = struct {
    /// Include minimized and off-screen windows.
    all: bool = false,
};

pub const Tree = struct {
    window: u64,
    max_nodes: u32 = default_tree_nodes,
    max_depth: u32 = default_tree_depth,
    /// Case-insensitive substring over role, name, and value; matches keep
    /// their ancestors.
    query: ?[]const u8 = null,
};

pub const Cancel = struct {
    /// Request id to abort at its next safe point.
    target: u64,
};

pub const Action = union(enum) {
    focus: struct { window: u64 },
    click: Click,
    move: struct { at: Point, window: ?u64 = null, modifiers: []const Modifier = &.{} },
    drag: Drag,
    mouse_down: struct { button: Button = .left, window: ?u64 = null },
    mouse_up: struct { button: Button = .left, window: ?u64 = null },
    scroll: Scroll,
    type: struct { text: []const u8, window: ?u64 = null },
    key: Key,
    hold_key: HoldKey,
    element: ElementAction,
    cursor: void,
    wait: struct { ms: u32 },
    /// Start an application on the session's desktop. Only a virtual desktop
    /// session accepts it; `done.window` names the new top-level window.
    launch: Launch,
};

pub const Launch = struct {
    /// Executable name or absolute path on the agent machine.
    app: []const u8,
    args: []const []const u8 = &.{},
};

pub const Click = struct {
    at: Point,
    button: Button = .left,
    count: u8 = 1,
    modifiers: []const Modifier = &.{},
    /// When set, the helper activates this window and refuses the click unless
    /// the point lies in its client area and the window owns the point.
    window: ?u64 = null,
};

pub const Drag = struct {
    path: []const Point,
    button: Button = .left,
    modifiers: []const Modifier = &.{},
    window: ?u64 = null,
};

pub const Scroll = struct {
    at: Point,
    /// Wheel clicks; positive is right and down.
    dx: i32 = 0,
    dy: i32 = 0,
    modifiers: []const Modifier = &.{},
    window: ?u64 = null,
};

pub const Key = struct {
    /// Normalized key names, modifiers first, for example `["ctrl","s"]`.
    keys: []const []const u8,
    repeat: u8 = 1,
    /// Exact recipient admitted by reirin; helper activates and verifies focus.
    window: ?u64 = null,
};

pub const HoldKey = struct {
    keys: []const []const u8,
    ms: u32,
    window: ?u64 = null,
};

pub const ElementAction = struct {
    snapshot: u32,
    index: u32,
    kind: enum { press, set_value, focus, locate },
    value: ?[]const u8 = null,
};

pub const Response = struct {
    id: u64,
    result: ?Result = null,
    @"error": ?Failure = null,
};

pub const Result = union(enum) {
    hello: HelloResult,
    image: Image,
    windows: []const Window,
    tree: TreeResult,
    settled: SettleResult,
    scene: Scene,
    done: Done,
    cursor: Point,
};

pub const Platform = enum { macos, windows, linux };

pub const HelloResult = struct {
    protocol: u32,
    helper_version: []const u8,
    platform: Platform,
    /// `x11`, `wayland`, `aqua`, `windows`, or `none`.
    session: []const u8,
    displays: []const Display,
    permissions: Permissions,
    capabilities: Capabilities,
    /// Echoes `.virtual` when the session operates on the agent's virtual desktop.
    desktop: ?DesktopMode = null,
};

pub const Display = struct {
    id: u32,
    frame: Rect,
    primary: bool,
    /// Device pixels per logical point.
    scale: f32 = 1,
};

pub const PermissionState = enum { granted, denied, unknown, not_required };

pub const Permissions = struct {
    screen_capture: PermissionState,
    input: PermissionState,
    accessibility: PermissionState,
};

pub const Capabilities = struct {
    tree: bool,
    element_actions: bool,
    unicode_text: bool,
    jpeg: bool,
};

pub const Image = struct {
    format: ImageFormat,
    /// Base64 without line breaks.
    data: []const u8,
    width: u32,
    height: u32,
    /// Device-pixel source rectangle the image shows.
    source: Rect,
};

pub const Window = struct {
    id: u64,
    pid: ?u32 = null,
    /// Bundle id, executable name, or WM_CLASS.
    app: []const u8,
    title: []const u8,
    frame: Rect,
    focused: bool,
    minimized: bool = false,
    protected: bool = false,
};

pub const TreeResult = struct {
    snapshot: u32,
    window: u64,
    nodes: []const Node,
    truncated: bool,
    /// Explains a partial observation without discarding its usable nodes.
    note: ?[]const u8 = null,
};

pub const Node = struct {
    index: u32,
    parent: ?u32 = null,
    depth: u32,
    role: []const u8,
    name: []const u8 = "",
    value: ?[]const u8 = null,
    frame: ?Rect = null,
    actions: []const []const u8 = &.{},
    focused: bool = false,
    enabled: bool = true,
};

pub const Done = struct {
    /// Window that received the input, when known.
    window: ?u64 = null,
    /// Current device-pixel element bounds returned by locate.
    frame: ?Rect = null,
};

pub const ErrorCode = enum {
    bad_request,
    unsupported,
    unsupported_wayland,
    permission_denied,
    no_display,
    no_such_window,
    stale_snapshot,
    no_such_element,
    out_of_bounds,
    target_occluded,
    protected_target,
    pointer_grabbed,
    focus_failed,
    modal_blocked,
    uipi_blocked,
    /// The target's screen saver, lock screen, or secure desktop is active.
    desktop_locked,
    timeout,
    cancelled,
    busy,
    internal,
};

pub const Failure = struct {
    code: ErrorCode,
    message: []const u8,
};

/// Serializes `value` as one frame (JSON plus `\n`). Caller owns the bytes.
pub fn encodeFrame(alloc: std.mem.Allocator, value: anytype) error{ OutOfMemory, FrameTooLarge }![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    if (out.written().len > max_frame_bytes) return error.FrameTooLarge;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

/// Parses one frame body (without its newline). Caller owns the result.
/// Responses tolerate extra fields from other agent versions; requests stay strict.
pub fn decodeFrame(comptime T: type, alloc: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(T) {
    if (bytes.len > max_frame_bytes) return error.FrameTooLarge;
    return std.json.parseFromSlice(T, alloc, bytes, .{ .duplicate_field_behavior = .@"error", .allocate = .alloc_always, .ignore_unknown_fields = T == Response });
}

test "request frames round trip through the wire format" {
    const alloc = std.testing.allocator;
    const path = [_]Point{ .{ .x = 1, .y = 2 }, .{ .x = 30, .y = -4 } };
    const request: Request = .{ .id = 9, .deadline_ms = 1200, .op = .{ .act = .{ .drag = .{ .path = &path, .modifiers = &.{.shift}, .window = 77 } } } };
    const frame = try encodeFrame(alloc, request);
    defer alloc.free(frame);
    try std.testing.expect(frame[frame.len - 1] == '\n');
    try std.testing.expectEqualStrings(
        "{\"id\":9,\"deadline_ms\":1200,\"op\":{\"act\":{\"drag\":{\"path\":[{\"x\":1,\"y\":2},{\"x\":30,\"y\":-4}],\"button\":\"left\",\"modifiers\":[\"shift\"],\"window\":77}}}}\n",
        frame,
    );
    const parsed = try decodeFrame(Request, alloc, frame[0 .. frame.len - 1]);
    defer parsed.deinit();
    const drag = parsed.value.op.act.drag;
    try std.testing.expectEqual(@as(usize, 2), drag.path.len);
    try std.testing.expectEqual(@as(i32, -4), drag.path[1].y);
    try std.testing.expectEqual(@as(?u64, 77), drag.window);
}

test "recipient-bound keyboard and move requests preserve actions and decode legacy omissions" {
    const alloc = std.testing.allocator;
    const requests = [_]Request{
        .{ .id = 10, .op = .{ .act = .{ .key = .{ .keys = &.{ "ctrl", "a" }, .window = 99 } } } },
        .{ .id = 12, .op = .{ .act = .{ .move = .{ .at = .{ .x = -10, .y = 20 }, .window = 42, .modifiers = &.{ .ctrl, .shift } } } } },
    };
    for (requests) |request| {
        const frame = try encodeFrame(alloc, request);
        defer alloc.free(frame);
        const parsed = try decodeFrame(Request, alloc, frame);
        defer parsed.deinit();
        try std.testing.expectEqualDeep(request, parsed.value);
    }
    const old = try decodeFrame(Request, alloc, "{\"id\":11,\"op\":{\"act\":{\"move\":{\"at\":{\"x\":1,\"y\":2}}}}}");
    defer old.deinit();
    try std.testing.expectEqual(@as(?u64, null), old.value.op.act.move.window);
    try std.testing.expectEqual(@as(usize, 0), old.value.op.act.move.modifiers.len);
}

test "void ops and failures decode, and duplicate fields are rejected" {
    const alloc = std.testing.allocator;
    const release = try decodeFrame(Request, alloc, "{\"id\":1,\"op\":{\"release_all\":{}}}");
    defer release.deinit();
    try std.testing.expect(release.value.op == .release_all);
    try std.testing.expectEqual(@as(u32, 30_000), release.value.deadline_ms);

    const failed = try decodeFrame(Response, alloc, "{\"id\":4,\"error\":{\"code\":\"target_occluded\",\"message\":\"popup over target\"}}");
    defer failed.deinit();
    try std.testing.expect(failed.value.result == null);
    try std.testing.expectEqual(ErrorCode.target_occluded, failed.value.@"error".?.code);

    try std.testing.expectError(error.DuplicateField, decodeFrame(Request, alloc, "{\"id\":1,\"id\":2,\"op\":{\"shutdown\":{}}}"));
}

test "hello responses tolerate unknown capability fields" {
    const parsed = try decodeFrame(Response, std.testing.allocator,
        \\{"id":20,"result":{"hello":{"protocol":2,"helper_version":"legacy","platform":"linux","session":"none","displays":[],"permissions":{"screen_capture":"unknown","input":"unknown","accessibility":"unknown"},"capabilities":{"tree":false,"element_actions":false,"unicode_text":true,"jpeg":false,"legacy_capture_hint":true}}}}
    );
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u64, 20), parsed.value.id);
    const hello = parsed.value.result.?.hello;
    try std.testing.expectEqual(version, hello.protocol);
    try std.testing.expect(!hello.capabilities.tree);
    try std.testing.expect(hello.capabilities.unicode_text);
}

test "requests reject unknown fields and action tags" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.UnknownField, decodeFrame(Request, alloc, "{\"id\":21,\"op\":{\"hello\":{\"legacy_capture_hint\":true}}}"));
    try std.testing.expectError(error.UnknownField, decodeFrame(Request, alloc, "{\"id\":22,\"op\":{\"act\":{\"retired_pointer_mode\":{}}}}"));
}

test "partial tree notes round trip and older tree responses default to no note" {
    const alloc = std.testing.allocator;
    const frame = try encodeFrame(alloc, Response{ .id = 12, .result = .{ .tree = .{ .snapshot = 2, .window = 7, .nodes = &.{}, .truncated = true, .note = "Windows accessibility time budget reached" } } });
    defer alloc.free(frame);
    const parsed = try decodeFrame(Response, alloc, frame);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.result.?.tree.truncated);
    try std.testing.expectEqualStrings("Windows accessibility time budget reached", parsed.value.result.?.tree.note.?);
    const old = try decodeFrame(Response, alloc, "{\"id\":13,\"result\":{\"tree\":{\"snapshot\":3,\"window\":7,\"nodes\":[],\"truncated\":false}}}");
    defer old.deinit();
    try std.testing.expect(old.value.result.?.tree.note == null);
}

test "rect containment uses half-open bounds and survives extreme coordinates" {
    const rect: Rect = .{ .x = -10, .y = 5, .width = 20, .height = 10 };
    try std.testing.expect(rect.contains(.{ .x = -10, .y = 5 }));
    try std.testing.expect(rect.contains(.{ .x = 9, .y = 14 }));
    try std.testing.expect(!rect.contains(.{ .x = 10, .y = 14 }));
    try std.testing.expect(!rect.contains(.{ .x = 9, .y = 15 }));
    try std.testing.expect(!rect.contains(.{ .x = std.math.minInt(i32), .y = 5 }));
}

test "computer accessibility actions and responses preserve payloads and legacy omissions" {
    const alloc = std.testing.allocator;
    for ([_]Request{
        .{ .id = 13, .op = .{ .act = .{ .element = .{ .snapshot = 7, .index = 3, .kind = .set_value, .value = "hello\nworld" } } } },
        .{ .id = 15, .op = .{ .act = .{ .element = .{ .snapshot = 7, .index = 3, .kind = .locate } } } },
    }) |request| {
        const action_frame = try encodeFrame(alloc, request);
        defer alloc.free(action_frame);
        const action = try decodeFrame(Request, alloc, action_frame);
        defer action.deinit();
        try std.testing.expectEqualDeep(request, action.value);
    }
    const frame = try encodeFrame(alloc, Response{ .id = 14, .result = .{ .tree = .{ .snapshot = 7, .window = 42, .nodes = &.{.{ .index = 3, .parent = null, .depth = 0, .role = "text_field", .name = "Document", .value = "draft", .frame = .{ .x = -20, .y = 10, .width = 80, .height = 30 }, .actions = &.{ "focus", "set_value" } }}, .truncated = true } } });
    defer alloc.free(frame);
    const tree = try decodeFrame(Response, alloc, frame);
    defer tree.deinit();
    try std.testing.expect(tree.value.result.?.tree.truncated);
    try std.testing.expectEqual(@as(u64, 42), tree.value.result.?.tree.window);
    try std.testing.expectEqual(@as(i32, -20), tree.value.result.?.tree.nodes[0].frame.?.x);
    try std.testing.expectEqualStrings("set_value", tree.value.result.?.tree.nodes[0].actions[1]);
    const response_frame = try encodeFrame(alloc, Response{ .id = 15, .result = .{ .done = .{ .window = 42, .frame = .{ .x = -10, .y = 20, .width = 30, .height = 40 } } } });
    defer alloc.free(response_frame);
    const response = try decodeFrame(Response, alloc, response_frame);
    defer response.deinit();
    try std.testing.expectEqual(@as(i32, -10), response.value.result.?.done.frame.?.x);
    const old = try decodeFrame(Response, alloc, "{\"id\":1,\"result\":{\"done\":{\"window\":42}}}");
    defer old.deinit();
    try std.testing.expect(old.value.result.?.done.frame == null);
}

test "computer scene timing frames round trip and older responses default to zero" {
    const alloc = std.testing.allocator;
    const scene: Scene = .{
        .snapshot = 7,
        .source = .{ .x = 0, .y = 0, .width = 800, .height = 600 },
        .elements = &.{},
        .perception = .ok,
        .timing_ms = .{ .settle = 1, .capture = 2, .tree = 3, .perceive = 40, .ocr = 11, .find = 12, .ask = 13 },
    };
    const frame = try encodeFrame(alloc, Response{ .id = 16, .result = .{ .scene = scene } });
    defer alloc.free(frame);
    const parsed = try decodeFrame(Response, alloc, frame);
    defer parsed.deinit();
    try std.testing.expectEqualDeep(scene.timing_ms, parsed.value.result.?.scene.timing_ms);

    const old = try decodeFrame(Response, alloc,
        \\{"id":17,"result":{"scene":{"snapshot":8,"source":{"x":0,"y":0,"width":800,"height":600},"elements":[],"perception":"ok","timing_ms":{"settle":1,"capture":2,"tree":3,"perceive":40}}}}
    );
    defer old.deinit();
    try std.testing.expectEqualDeep(@as(@FieldType(Scene, "timing_ms"), .{ .settle = 1, .capture = 2, .tree = 3, .perceive = 40 }), old.value.result.?.scene.timing_ms);

    const absent = try decodeFrame(Response, alloc,
        \\{"id":18,"result":{"scene":{"snapshot":9,"source":{"x":0,"y":0,"width":800,"height":600},"elements":[],"perception":"ok"}}}
    );
    defer absent.deinit();
    try std.testing.expectEqualDeep(@as(@FieldType(Scene, "timing_ms"), .{}), absent.value.result.?.scene.timing_ms);
}
