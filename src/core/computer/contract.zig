//! Paired desktop actions after model/tool decoding. Coordinates always refer
//! to the latest observation, never to a view crop.
const std = @import("std");
const protocol = @import("protocol.zig");

pub const Point = [2]i32;
pub const halt_note = "not executed: an earlier action failed";

pub const Action = struct {
    /// Exact unmasked action JSON supplied to permission admission.
    json: []const u8,
    op: Operation,
    /// Paired name; omitted only when one machine is paired.
    machine: ?[]const u8 = null,

    pub fn isObservation(self: Action) bool {
        return switch (self.op) {
            .observe, .windows, .view, .cursor, .machines, .use => true,
            else => false,
        };
    }
};

pub const Operation = union(enum) {
    observe: struct {
        window: ?u64 = null,
        region: ?[4]i32 = null,
        image: bool = false,
        settle: bool = false,
        find: []const []const u8 = &.{},
        ask: []const protocol.Question = &.{},
    },
    windows: void,
    machines: void,
    use: void,
    focus: struct { window: u64 },
    launch: protocol.Launch,
    click: struct {
        point: ?Point = null,
        element: ?[]const u8 = null,
        button: protocol.Button = .left,
        count: u8 = 1,
        modifiers: []const protocol.Modifier = &.{},
    },
    move: struct { point: Point, modifiers: []const protocol.Modifier = &.{} },
    drag: struct { path: []const Point, modifiers: []const protocol.Modifier = &.{} },
    mouse_down: struct { button: protocol.Button = .left },
    mouse_up: struct { button: protocol.Button = .left },
    scroll: struct { point: ?Point = null, element: ?[]const u8 = null, dx: i32 = 0, dy: i32 = 0, modifiers: []const protocol.Modifier = &.{} },
    type: struct { text: []const u8, element: ?[]const u8 = null },
    set_value: struct { element: []const u8, value: []const u8 },
    key: struct { chord: []const u8, repeat: u8 = 1 },
    hold_key: struct { chord: []const u8, seconds: f64 },
    view: struct { element: ?[]const u8 = null, region: ?[4]i32 = null },
    wait: struct { seconds: ?f64 = null, until: ?enum { stable } = null, timeout: f64 = 3, region: ?[4]i32 = null },
    cursor: void,
};

pub const ActionResult = struct {
    text: []const u8,
    images: []const protocol.Image = &.{},
    failed: bool = false,
    /// Resolved registry name, allocated in the batch arena.
    machine: ?[]const u8 = null,
};

/// Owns every result string and image until deinit. Image base64 is retained in
/// parsed helper responses, avoiding a second copy of each screenshot.
pub const BatchResult = struct {
    arena: std.heap.ArenaAllocator,
    results: []ActionResult = &.{},
    responses: std.ArrayList(std.json.Parsed(protocol.Response)) = .empty,
    review_feedback: bool = false,

    pub fn deinit(self: *BatchResult) void {
        for (self.responses.items) |response| response.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

/// An observation's coordinate mapping. View crops must not replace this state.
pub const Snapshot = struct {
    display: u32,
    generation: u64,
    source: protocol.Rect,
    width: u32,
    height: u32,

    pub fn init(display: u32, generation: u64, image: protocol.Image) !Snapshot {
        if (image.width == 0 or image.height == 0 or image.source.width == 0 or image.source.height == 0 or
            image.width > std.math.maxInt(i32) or image.height > std.math.maxInt(i32) or
            @as(i64, image.source.x) + image.source.width - 1 > std.math.maxInt(i32) or
            @as(i64, image.source.y) + image.source.height - 1 > std.math.maxInt(i32)) return error.InvalidSnapshot;
        return .{ .display = display, .generation = generation, .source = image.source, .width = image.width, .height = image.height };
    }

    pub fn toDevice(self: Snapshot, point: Point) !protocol.Point {
        if (point[0] < 0 or point[1] < 0 or @as(u32, @intCast(point[0])) >= self.width or @as(u32, @intCast(point[1])) >= self.height) return error.OutOfBounds;
        return .{
            .x = try mapPoint(point[0], self.width, self.source.x, self.source.width),
            .y = try mapPoint(point[1], self.height, self.source.y, self.source.height),
        };
    }

    pub fn fromDevice(self: Snapshot, point: protocol.Point) !Point {
        if (!self.source.contains(point)) return error.OutOfBounds;
        return .{
            @intCast(@min(@as(i64, self.width) - 1, @divFloor((@as(i64, point.x) - self.source.x) * self.width + self.source.width / 2, self.source.width))),
            @intCast(@min(@as(i64, self.height) - 1, @divFloor((@as(i64, point.y) - self.source.y) * self.height + self.source.height / 2, self.source.height))),
        };
    }

    pub fn regionToDevice(self: Snapshot, region: [4]i32) !protocol.Rect {
        if (region[0] < 0 or region[1] < 0 or region[2] <= region[0] or region[3] <= region[1] or
            @as(u32, @intCast(region[2])) > self.width or @as(u32, @intCast(region[3])) > self.height) return error.OutOfBounds;
        const x0 = @divFloor(@as(i64, region[0]) * self.source.width, self.width);
        const y0 = @divFloor(@as(i64, region[1]) * self.source.height, self.height);
        const x1 = @divFloor(@as(i64, region[2]) * self.source.width + self.width - 1, self.width);
        const y1 = @divFloor(@as(i64, region[3]) * self.source.height + self.height - 1, self.height);
        return .{
            .x = std.math.cast(i32, @as(i64, self.source.x) + x0) orelse return error.OutOfBounds,
            .y = std.math.cast(i32, @as(i64, self.source.y) + y0) orelse return error.OutOfBounds,
            .width = @intCast(x1 - x0),
            .height = @intCast(y1 - y0),
        };
    }
};

pub const ElementToken = struct {
    snapshot: u32,
    index: u32,

    pub fn parse(text: []const u8) !ElementToken {
        if (text.len < 4 or text[0] != 's') return error.InvalidElementToken;
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.InvalidElementToken;
        if (colon < 2 or colon + 1 == text.len) return error.InvalidElementToken;
        for (text[1..colon]) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidElementToken;
        for (text[colon + 1 ..]) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidElementToken;
        return .{
            .snapshot = std.fmt.parseInt(u32, text[1..colon], 10) catch return error.InvalidElementToken,
            .index = std.fmt.parseInt(u32, text[colon + 1 ..], 10) catch return error.InvalidElementToken,
        };
    }
};

test "computer element tokens reject malformed and overflowing identities" {
    try std.testing.expectEqualDeep(ElementToken{ .snapshot = 12, .index = 3 }, try ElementToken.parse("s12:3"));
    for ([_][]const u8{ "12:3", "s:3", "s1:", "s1:2:3", "s-1:2", "s4294967296:1" }) |text| {
        try std.testing.expectError(error.InvalidElementToken, ElementToken.parse(text));
    }
}

fn mapPoint(value: i32, image_size: u32, origin: i32, source_size: u32) !i32 {
    const offset = @min(@as(i64, source_size) - 1, @divFloor(@as(i64, value) * source_size + image_size / 2, image_size));
    return std.math.cast(i32, @as(i64, origin) + offset) orelse error.OutOfBounds;
}

test "computer screenshot coordinates round trip with scale and negative origin" {
    const snapshot = try Snapshot.init(4, 7, .{ .format = .png, .data = "", .width = 1200, .height = 800, .source = .{ .x = -2400, .y = 200, .width = 2400, .height = 1600 } });
    const device = try snapshot.toDevice(.{ 400, 300 });
    try std.testing.expectEqual(@as(i32, -1600), device.x);
    try std.testing.expectEqual(@as(i32, 800), device.y);
    try std.testing.expectEqualDeep(Point{ 400, 300 }, try snapshot.fromDevice(device));
    try std.testing.expectError(error.OutOfBounds, snapshot.toDevice(.{ 1200, 0 }));
    try std.testing.expectError(error.OutOfBounds, snapshot.toDevice(.{ -1, 0 }));
    const region = try snapshot.regionToDevice(.{ 100, 100, 400, 350 });
    try std.testing.expectEqualDeep(protocol.Rect{ .x = -2200, .y = 400, .width = 600, .height = 500 }, region);
    try std.testing.expectEqualDeep(snapshot.source, try snapshot.regionToDevice(.{ 0, 0, 1200, 800 }));
}

test "computer view preserves nonintegral screenshot scale at edges" {
    const snapshot = try Snapshot.init(1, 1, .{ .format = .png, .data = "", .width = 1000, .height = 563, .source = .{ .x = 1920, .y = -100, .width = 1920, .height = 1080 } });
    const region = try snapshot.regionToDevice(.{ 999, 562, 1000, 563 });
    try std.testing.expect(region.width > 0 and region.height > 0);
    try std.testing.expectEqual(@as(i64, 3840), @as(i64, region.x) + region.width);
    try std.testing.expectEqual(@as(i64, 980), @as(i64, region.y) + region.height);
    try std.testing.expectError(error.OutOfBounds, snapshot.regionToDevice(.{ 1, 1, 1, 2 }));
}

/// Fits source aspect using the agent resize policy (integer long edge, short
/// edge rounded down); visual tokens are 28-pixel tiles rounded up per edge.
pub fn imageSize(width: u32, height: u32, max_long_edge: u32, max_pixels: u32, max_visual_tokens: ?u32) [2]u32 {
    if (width == 0 or height == 0 or max_long_edge == 0 or max_pixels == 0 or max_visual_tokens == 0) return .{ 0, 0 };
    const long = @max(width, height);
    const short = @min(width, height);
    var low: u32 = 1;
    var high = @min(long, max_long_edge, max_pixels);
    while (low < high) {
        const candidate = low + (high - low + 1) / 2;
        const other = @max(1, @as(u64, short) * candidate / long);
        const tokens = ((@as(u64, candidate) + 27) / 28) * ((other + 27) / 28);
        if (@as(u64, candidate) * other <= max_pixels and (max_visual_tokens == null or tokens <= max_visual_tokens.?)) low = candidate else high = candidate - 1;
    }
    const other: u32 = @intCast(@max(1, @as(u64, short) * low / long));
    return if (width >= height) .{ low, other } else .{ other, low };
}

test "computer image sizing enforces visual tiles for full and crop aspect ratios" {
    for ([_][2]u32{ .{ 3840, 2160 }, .{ 2160, 3840 }, .{ 4000, 4000 }, .{ 1, 4000 }, .{ 23, 17 } }) |size| {
        const fitted = imageSize(size[0], size[1], 2576, std.math.maxInt(u32), 4784);
        try std.testing.expect(@max(fitted[0], fitted[1]) <= 2576);
        try std.testing.expect(((@as(u64, fitted[0]) + 27) / 28) * ((@as(u64, fitted[1]) + 27) / 28) <= 4784);
        try std.testing.expect(fitted[0] <= size[0] and fitted[1] <= size[1]);
    }
    try std.testing.expectEqualDeep([2]u32{ 50, 50 }, imageSize(100, 100, 50, 2500, null));
}

/// Borrowed Windows executable basename, matching Window.app without changing
/// extension or case. Require an explicit extension before permission admission.
pub fn launchAppBasename(app: []const u8) error{LaunchRequiresExecutableExtension}![]const u8 {
    var start: usize = 0;
    for (app, 0..) |byte, index| if (byte == '\\' or byte == '/') {
        start = index + 1;
    };
    const basename = app[start..];
    const dot = std.mem.lastIndexOfScalar(u8, basename, '.') orelse return error.LaunchRequiresExecutableExtension;
    if (dot == 0 or dot + 1 == basename.len) return error.LaunchRequiresExecutableExtension;
    return basename;
}

test "computer launch targets reject missing executable basenames and extensions" {
    for ([_][]const u8{ "", "notepad", ".exe", "app.", "C:\\Browser\\", "C:/Browser/", "C:/Browser.exe/notepad" }) |app| {
        try std.testing.expectError(error.LaunchRequiresExecutableExtension, launchAppBasename(app));
    }
    try std.testing.expectEqualStrings("MSEdge.EXE", try launchAppBasename("C:\\Program Files\\Browser/MSEdge.EXE"));
}
