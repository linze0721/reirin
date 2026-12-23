//! Agent-owned scene observation. Images leave the agent only for perception
//! or an explicitly requested image; input remains on the encrypted relay.
const std = @import("std");
const test_tier = @import("test_tier");
const protocol = @import("computer_protocol");
const http_proxy = @import("http_proxy");
const Control = @import("control.zig").Control;
const Allocator = std.mem.Allocator;

pub const Gateway = struct { url: []const u8, device_token: []const u8 };
const sample_interval_ms = 100;
const quiet_period_ms = 300;

const Target = struct { source: protocol.Rect, display: ?u32 = null, window: ?u64 = null };

/// One target per server. Cache storage never borrows a request allocator.
pub const Cache = struct {
    alloc: Allocator,
    storage: ?std.heap.ArenaAllocator = null,
    key: ?Target = null,
    sample: ?@import("image.zig").Image = null,
    elements: []const protocol.SceneElement = &.{},
    complete: bool = false,

    pub fn deinit(self: *Cache) void {
        if (self.storage) |*arena| arena.deinit();
        self.storage = null;
        self.key = null;
        self.sample = null;
        self.elements = &.{};
        self.complete = false;
    }

    fn update(self: *Cache, key: Target, sample: @import("image.zig").Image, elements: []const protocol.SceneElement) !void {
        var arena: std.heap.ArenaAllocator = .init(self.alloc);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        var copied_sample = sample;
        copied_sample.pixels = try alloc.dupe(u8, sample.pixels);
        var copied: std.ArrayList(protocol.SceneElement) = .empty;
        for (elements) |element| if (element.source == .ocr) {
            try copied.append(alloc, try cloneElement(alloc, element));
        };
        self.deinit();
        self.storage = arena;
        self.key = key;
        self.sample = copied_sample;
        self.elements = copied.items;
        self.complete = true;
    }
};

fn cloneElement(alloc: Allocator, element: protocol.SceneElement) !protocol.SceneElement {
    var result = element;
    result.role = try alloc.dupe(u8, element.role);
    result.text = try alloc.dupe(u8, element.text);
    const actions = try alloc.alloc([]const u8, element.actions.len);
    for (element.actions, actions) |action, *copy| copy.* = try alloc.dupe(u8, action);
    result.actions = actions;
    return result;
}

fn unionRect(a: protocol.Rect, b: protocol.Rect) protocol.Rect {
    const x = @min(a.x, b.x);
    const y = @min(a.y, b.y);
    return .{ .x = x, .y = y, .width = @intCast(@max(@as(i64, a.x) + a.width, @as(i64, b.x) + b.width) - x), .height = @intCast(@max(@as(i64, a.y) + a.height, @as(i64, b.y) + b.height) - y) };
}

fn changedRect(old: @import("image.zig").Image, current: @import("image.zig").Image, source: protocol.Rect, elements: []const protocol.SceneElement) ?protocol.Rect {
    var left = current.width;
    var top = current.height;
    var right: u32 = 0;
    var bottom: u32 = 0;
    for (0..@as(usize, current.width) * current.height) |pixel| {
        var changed = false;
        for (0..3) |channel| {
            const a: i16 = old.pixels[pixel * 3 + channel];
            const b: i16 = current.pixels[pixel * 3 + channel];
            if (@abs(a - b) > 8) changed = true;
        }
        if (!changed) continue;
        const x: u32 = @intCast(pixel % current.width);
        const y: u32 = @intCast(pixel / current.width);
        left = @min(left, x);
        top = @min(top, y);
        right = @max(right, x + 1);
        bottom = @max(bottom, y + 1);
    }
    if (right == 0) return null;
    // Round outward and include one sample pixel plus eight device pixels.
    const x0 = @as(i64, source.x) + @divTrunc(@as(i64, left -| 1) * source.width, current.width) - 8;
    const y0 = @as(i64, source.y) + @divTrunc(@as(i64, top -| 1) * source.height, current.height) - 8;
    const x1 = @as(i64, source.x) + @divTrunc(@as(i64, right + 1) * source.width + current.width - 1, current.width) + 8;
    const y1 = @as(i64, source.y) + @divTrunc(@as(i64, bottom + 1) * source.height + current.height - 1, current.height) + 8;
    const clipped_x0 = @max(x0, source.x);
    const clipped_y0 = @max(y0, source.y);
    var rect: protocol.Rect = .{ .x = @intCast(clipped_x0), .y = @intCast(clipped_y0), .width = @intCast(@min(x1, @as(i64, source.x) + source.width) - clipped_x0), .height = @intCast(@min(y1, @as(i64, source.y) + source.height) - clipped_y0) };
    while (true) {
        const previous = rect;
        for (elements) |element| if (intersection(rect, element.frame) != null) {
            rect = intersection(unionRect(rect, element.frame), source).?;
        };
        if (std.meta.eql(previous, rect)) return rect;
    }
}

fn mergeElements(alloc: Allocator, fresh: []const protocol.SceneElement, cached: []const protocol.SceneElement, crop: ?protocol.Rect, replacement: []const protocol.SceneElement) ![]protocol.SceneElement {
    var elements: std.ArrayList(protocol.SceneElement) = .empty;
    try elements.appendSlice(alloc, fresh);
    for (cached) |element| {
        if (crop) |rect| if (intersection(element.frame, rect) != null) continue;
        try elements.append(alloc, try cloneElement(alloc, element));
    }
    for (replacement) |element| if (element.source == .ocr) {
        try elements.append(alloc, element);
    };
    std.mem.sort(protocol.SceneElement, elements.items, {}, struct {
        fn less(_: void, a: protocol.SceneElement, b: protocol.SceneElement) bool {
            return if (a.frame.y == b.frame.y) a.frame.x < b.frame.x else a.frame.y < b.frame.y;
        }
    }.less);
    for (elements.items, 0..) |*element, index| element.index = @intCast(index + 1);
    return elements.items;
}

/// Matches the gateway's element text, so reused OCR and gateway scenes agree.
fn nodeText(alloc: Allocator, node: protocol.Node) ![]const u8 {
    const value = node.value orelse return node.name;
    if (node.name.len == 0) return value;
    if (value.len == 0 or std.mem.eql(u8, node.name, value)) return node.name;
    return std.mem.concat(alloc, u8, &.{ node.name, " ", value });
}

fn intersection(a: protocol.Rect, b: protocol.Rect) ?protocol.Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    const right = @min(@as(i64, a.x) + a.width, @as(i64, b.x) + b.width);
    const bottom = @min(@as(i64, a.y) + a.height, @as(i64, b.y) + b.height);
    if (right <= x or bottom <= y) return null;
    return .{ .x = x, .y = y, .width = @intCast(right - x), .height = @intCast(bottom - y) };
}

fn target(backend: anytype, alloc: Allocator, window: ?u64, region: ?protocol.Rect, displays: []const protocol.Display, control: *const Control) !Target {
    var primary: ?protocol.Display = null;
    for (displays) |display| if (primary == null or display.primary) {
        primary = display;
    };
    var result: Target = .{ .source = (primary orelse return error.NoDisplay).frame, .display = primary.?.id };
    if (window) |id| {
        const windows = (try backend.execute(alloc, .{ .windows = .{} }, control)).windows;
        var found = false;
        for (windows) |entry| if (entry.id == id) {
            if (entry.protected) return error.ProtectedTarget;
            result.source = entry.frame;
            result.window = id;
            result.display = null;
            for (displays) |display| if (intersection(display.frame, entry.frame)) |overlap| {
                if (std.meta.eql(overlap, entry.frame)) {
                    result.display = display.id;
                    break;
                }
            };
            found = true;
            break;
        };
        if (!found) return error.NoSuchWindow;
    }
    if (region) |rect| {
        const clipped = intersection(result.source, rect) orelse return error.OutOfBounds;
        if (!std.meta.eql(clipped, rect)) return error.OutOfBounds;
        result.source = rect;
    }
    if (result.source.width == 0 or result.source.height == 0) return error.OutOfBounds;
    return result;
}

fn elapsed(control: *const Control, start: std.Io.Timestamp) u32 {
    return @intCast(@min(std.math.maxInt(u32), @max(0, @divTrunc(std.Io.Timestamp.now(control.io, .awake).nanoseconds - start.nanoseconds, std.time.ns_per_ms))));
}

pub fn settle(backend: anytype, alloc: Allocator, args: protocol.Settle, displays: []const protocol.Display, control: *const Control) !protocol.SettleResult {
    const start = std.Io.Timestamp.now(control.io, .awake);
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const selected = try target(backend, arena.allocator(), args.window, args.region, displays, control);
    const capture: protocol.Capture = .{ .display = selected.display, .region = selected.source, .max_long_edge = 128, .max_pixels = 16384 };
    var previous: ?@import("image.zig").Image = null;
    defer if (previous) |image| alloc.free(image.pixels);
    var quiet_since: ?u32 = null;
    while (elapsed(control, start) < args.timeout_ms) {
        try control.check();
        const current = try backend.sample(alloc, capture, control);
        const now = elapsed(control, start);
        var quiet = false;
        if (previous) |old| {
            if (old.width == current.width and old.height == current.height) {
                var changed: usize = 0;
                var pixel: usize = 0;
                while (pixel < current.pixels.len) : (pixel += 3) {
                    if (!std.mem.eql(u8, old.pixels[pixel..][0..3], current.pixels[pixel..][0..3])) changed += 1;
                }
                // Strictly less than 0.2% of sampled pixels.
                quiet = changed * 500 < current.pixels.len / 3;
            }
            alloc.free(old.pixels);
        }
        previous = current;
        if (quiet) {
            if (quiet_since == null) quiet_since = now -| sample_interval_ms;
            if (now - quiet_since.? >= quiet_period_ms) return .{ .stable = true, .waited_ms = now };
        } else quiet_since = null;
        if (now >= args.timeout_ms) break;
        try control.sleep(@min(sample_interval_ms, args.timeout_ms - now));
    }
    return .{ .stable = false, .waited_ms = elapsed(control, start) };
}

const UploadNode = struct { index: u32, role: []const u8, name: []const u8, value: ?[]const u8, bbox: [4]f64, actions: []const []const u8 };
const RemoteElement = struct { role: []const u8, text: []const u8 = "", bbox: [4]f64, source: protocol.ElementSource, node: ?u32 = null, actions: []const []const u8 = &.{}, confidence: ?f32 = null };
const RemoteFind = struct { target: []const u8, present: f32, bbox: ?[4]f64 = null, element: ?u32 = null };
const RemoteScene = struct {
    ocr: enum { ok, unavailable },
    elements: []const RemoteElement,
    find: []const RemoteFind = &.{},
    ask: []const protocol.Answer = &.{},
    warnings: []const []const u8 = &.{},
    timing_ms: struct { ocr: u32 = 0, find: u32 = 0, ask: u32 = 0 } = .{},
};

fn imageBox(frame: protocol.Rect, image: protocol.Image) [4]f64 {
    const sx = @as(f64, @floatFromInt(image.width)) / @as(f64, @floatFromInt(image.source.width));
    const sy = @as(f64, @floatFromInt(image.height)) / @as(f64, @floatFromInt(image.source.height));
    return .{ @as(f64, @floatFromInt(@as(i64, frame.x) - image.source.x)) * sx, @as(f64, @floatFromInt(@as(i64, frame.y) - image.source.y)) * sy, @as(f64, @floatFromInt(@as(i64, frame.x) + frame.width - image.source.x)) * sx, @as(f64, @floatFromInt(@as(i64, frame.y) + frame.height - image.source.y)) * sy };
}

fn deviceBox(box: [4]f64, image: protocol.Image) !protocol.Rect {
    for (box) |coordinate| if (!std.math.isFinite(coordinate)) return error.InvalidPerceptionResponse;
    const x0 = @floor(std.math.clamp(box[0], 0, @as(f64, @floatFromInt(image.width))) * @as(f64, @floatFromInt(image.source.width)) / @as(f64, @floatFromInt(image.width)));
    const y0 = @floor(std.math.clamp(box[1], 0, @as(f64, @floatFromInt(image.height))) * @as(f64, @floatFromInt(image.source.height)) / @as(f64, @floatFromInt(image.height)));
    const x1 = @ceil(std.math.clamp(box[2], 0, @as(f64, @floatFromInt(image.width))) * @as(f64, @floatFromInt(image.source.width)) / @as(f64, @floatFromInt(image.width)));
    const y1 = @ceil(std.math.clamp(box[3], 0, @as(f64, @floatFromInt(image.height))) * @as(f64, @floatFromInt(image.source.height)) / @as(f64, @floatFromInt(image.height)));
    if (x1 < x0 or y1 < y0) return error.InvalidPerceptionResponse;
    return .{ .x = @intCast(@as(i64, image.source.x) + @as(i64, @intFromFloat(x0))), .y = @intCast(@as(i64, image.source.y) + @as(i64, @intFromFloat(y0))), .width = @intFromFloat(x1 - x0), .height = @intFromFloat(y1 - y0) };
}

pub fn observe(backend: anytype, alloc: Allocator, args: protocol.Observe, displays: []const protocol.Display, tree_supported: bool, gateway: ?Gateway, cache: *Cache, control: *const Control) !protocol.Scene {
    errdefer cache.deinit();
    var scene: protocol.Scene = .{ .snapshot = 0, .window = args.window, .source = undefined, .elements = &.{}, .perception = .unavailable };
    if (args.settle) |requested| {
        var settling = requested;
        if (settling.window == null) settling.window = args.window;
        if (settling.region == null) settling.region = args.region;
        scene.settled = try settle(backend, alloc, settling, displays, control);
        scene.timing_ms.settle = scene.settled.?.waited_ms;
    }
    const selected = try target(backend, alloc, args.window, args.region, displays, control);
    if (cache.key) |key| if (!std.meta.eql(key, selected)) cache.deinit();
    const reusable = gateway != null and args.find.len == 0 and args.ask.len == 0;
    if (!reusable) cache.deinit();
    scene.source = selected.source;
    const tree_start = std.Io.Timestamp.now(control.io, .awake);
    var tree_window = args.window;
    if (tree_supported and tree_window == null) {
        const windows = (try backend.execute(alloc, .{ .windows = .{} }, control)).windows;
        for (windows) |window| if (window.focused and !window.protected and !window.minimized and intersection(window.frame, selected.source) != null) {
            tree_window = window.id;
            break;
        };
    }
    var nodes: []const protocol.Node = &.{};
    var tree_omitted: u32 = 0;
    var tree_note: ?[]const u8 = null;
    if (tree_supported) if (tree_window) |id| {
        const tree_result = backend.execute(alloc, .{ .tree = .{ .window = id, .max_nodes = std.math.maxInt(u32), .max_depth = std.math.maxInt(u32) } }, control) catch |err| switch (err) {
            error.Cancelled, error.OutOfMemory => return err,
            else => failed: {
                tree_note = try std.fmt.allocPrint(alloc, "accessibility tree unavailable: {s}", .{@errorName(err)});
                break :failed null;
            },
        };
        if (tree_result) |result| {
            scene.snapshot = result.tree.snapshot;
            nodes = result.tree.nodes;
            if (nodes.len != 0) scene.window = result.tree.window;
            if (result.tree.truncated) {
                // The backend cannot count unvisited descendants after a deadline.
                tree_omitted = 1;
                tree_note = try std.fmt.allocPrint(alloc, "{s}; accessibility omitted count is a lower bound", .{result.tree.note orelse "Accessibility tree truncated"});
            } else tree_note = result.tree.note;
        }
    };
    if (scene.snapshot == 0) scene.snapshot = try backend.nextSnapshot();
    scene.timing_ms.tree = elapsed(control, tree_start);
    var fallback: std.ArrayList(protocol.SceneElement) = .empty;
    for (nodes) |node| {
        const frame = intersection(node.frame orelse continue, selected.source) orelse continue;
        try fallback.append(alloc, .{ .index = @intCast(fallback.items.len + 1), .role = node.role, .text = try nodeText(alloc, node), .frame = frame, .source = .uia, .node = node.index, .actions = node.actions });
    }
    scene.elements = fallback.items;
    const sample_start = std.Io.Timestamp.now(control.io, .awake);
    var sample: ?@import("image.zig").Image = if (reusable) backend.sample(alloc, .{ .display = selected.display, .region = selected.source, .max_long_edge = 256, .max_pixels = 65536 }, control) catch |err| failed: {
        if (err == error.Cancelled or err == error.OutOfMemory) return err;
        cache.deinit();
        break :failed null;
    } else null;
    scene.timing_ms.capture = elapsed(control, sample_start);
    const sample_ms = scene.timing_ms.capture;
    const perceive_start = std.Io.Timestamp.now(control.io, .awake);
    var reused = false;
    var complete = false;
    var retry_full = false;
    if (sample) |current| if (cache.complete) {
        const previous = cache.sample.?;
        if (previous.width == current.width and previous.height == current.height) {
            if (changedRect(previous, current, selected.source, cache.elements)) |rect| {
                if (@as(u64, rect.width) * rect.height * 100 <= @as(u64, selected.source.width) * selected.source.height * 55) {
                    retry_full = true;
                    var partial: protocol.Scene = .{ .snapshot = scene.snapshot, .source = selected.source, .elements = &.{}, .perception = .unavailable };
                    runPerception(backend, alloc, args, selected.display, rect, nodes, gateway, &partial, control) catch |err| {
                        if (err == error.Cancelled or err == error.OutOfMemory) return err;
                    };
                    scene.timing_ms.capture +|= partial.timing_ms.capture;
                    scene.timing_ms.ocr +|= partial.timing_ms.ocr;
                    // Incomplete crops cannot safely replace old OCR. Retry the full target.
                    if (partial.perception == .ok and partial.perception_error == null) {
                        scene.elements = try mergeElements(alloc, fallback.items, cache.elements, rect, partial.elements);
                        scene.perception = .ok;
                        scene.perception_error = try std.fmt.allocPrint(alloc, "ocr reused: partial {d}x{d} crop", .{ rect.width, rect.height });
                        reused = true;
                        complete = true;
                    }
                }
            } else {
                scene.elements = try mergeElements(alloc, fallback.items, cache.elements, null, &.{});
                scene.perception = .ok;
                scene.perception_error = "ocr reused: unchanged";
                reused = true;
                complete = true;
            }
        } else cache.deinit();
    };
    if (!reused) {
        if (retry_full) {
            // A failed crop may have spent seconds at the gateway. Sample again
            // beside the full capture rather than caching that older frame.
            const retry_start = std.Io.Timestamp.now(control.io, .awake);
            if (sample) |old| alloc.free(old.pixels);
            sample = backend.sample(alloc, .{ .display = selected.display, .region = selected.source, .max_long_edge = 256, .max_pixels = 65536 }, control) catch |err| failed: {
                if (err == error.Cancelled or err == error.OutOfMemory) return err;
                break :failed null;
            };
            scene.timing_ms.capture +|= elapsed(control, retry_start);
        }
        runPerception(backend, alloc, args, selected.display, selected.source, nodes, gateway, &scene, control) catch |err| {
            if (err == error.Cancelled or err == error.OutOfMemory) return err;
            scene.perception = .unavailable;
            if (scene.perception_error == null) scene.perception_error = try std.fmt.allocPrint(alloc, "{s}; use image:true to inspect pixels", .{@errorName(err)});
        };
        complete = scene.perception == .ok and scene.perception_error == null;
    }
    scene.timing_ms.perceive = elapsed(control, perceive_start) -| (scene.timing_ms.capture -| sample_ms);
    if (reusable and complete and tree_note == null and tree_omitted == 0 and sample != null) {
        try cache.update(selected, sample.?, scene.elements);
    } else cache.deinit();
    if (args.image) |image_request| {
        const image_start = std.Io.Timestamp.now(control.io, .awake);
        scene.image = (try backend.execute(alloc, .{ .capture = .{ .display = selected.display, .region = selected.source, .max_long_edge = image_request.max_long_edge, .max_pixels = image_request.max_pixels, .format = image_request.format } }, control)).image;
        scene.timing_ms.capture +|= elapsed(control, image_start);
    }
    scene.omitted +|= tree_omitted;
    if (tree_note) |note| {
        scene.perception_error = if (scene.perception_error) |existing|
            try std.fmt.allocPrint(alloc, "{s}; {s}", .{ existing, note })
        else
            note;
    }
    return scene;
}

fn runPerception(backend: anytype, alloc: Allocator, args: protocol.Observe, display: ?u32, region: protocol.Rect, nodes: []const protocol.Node, gateway: ?Gateway, scene: *protocol.Scene, control: *const Control) !void {
    try control.check();
    const capture_start = std.Io.Timestamp.now(control.io, .awake);
    const result = backend.execute(alloc, .{ .capture = .{ .display = display, .region = region, .format = if (@import("builtin").os.tag == .linux) .png else .jpeg } }, control) catch |err| {
        scene.timing_ms.capture +|= elapsed(control, capture_start);
        return err;
    };
    scene.timing_ms.capture +|= elapsed(control, capture_start);
    const captured = result.image;
    var uploads: std.ArrayList(UploadNode) = .empty;
    for (nodes) |node| {
        const frame = intersection(node.frame orelse continue, captured.source) orelse continue;
        try uploads.append(alloc, .{ .index = node.index, .role = node.role, .name = node.name, .value = node.value, .bbox = imageBox(frame, captured), .actions = node.actions });
    }
    if (gateway) |endpoint| {
        try perceive(alloc, endpoint, args, captured, uploads.items, scene, control);
    } else scene.perception_error = "Agent is not paired with a perception gateway; use image:true to inspect pixels";
}

fn perceive(alloc: Allocator, gateway: Gateway, args: protocol.Observe, image: protocol.Image, nodes: []const UploadNode, scene: *protocol.Scene, control: *const Control) !void {
    const body_image = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(image.data));
    try std.base64.standard.Decoder.decode(body_image, image.data);
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer body.deinit();
    var random: [16]u8 = undefined;
    try control.io.randomSecure(&random);
    const boundary = std.fmt.bytesToHex(random, .lower);
    try body.writer.print("--{s}\r\nContent-Disposition: form-data; name=\"request\"\r\nContent-Type: application/json\r\n\r\n", .{boundary});
    try std.json.Stringify.value(.{ .width = image.width, .height = image.height, .nodes = nodes, .find = args.find, .ask = args.ask }, .{}, &body.writer);
    try body.writer.print("\r\n--{s}\r\nContent-Disposition: form-data; name=\"image\"; filename=\"capture.{s}\"\r\nContent-Type: image/{s}\r\n\r\n", .{ boundary, @tagName(image.format), @tagName(image.format) });
    try body.writer.writeAll(body_image);
    try body.writer.print("\r\n--{s}--\r\n", .{boundary});
    const url = try std.fmt.allocPrint(alloc, "{s}/v1/computer/perceive", .{std.mem.trimEnd(u8, gateway.url, "/")});
    const authorization = try std.fmt.allocPrint(alloc, "Bearer {s}", .{gateway.device_token});
    defer std.crypto.secureZero(u8, authorization);
    const content_type = try std.fmt.allocPrint(alloc, "multipart/form-data; boundary={s}", .{boundary});
    var operation: Exchange = .{ .alloc = alloc, .io = control.io, .url = url, .authorization = authorization, .content_type = content_type, .body = body.written() };
    const Event = union(enum) { request: anyerror!void, timeout: anyerror!void };
    var events: [2]Event = undefined;
    var select = std.Io.Select(Event).init(control.io, &events);
    defer select.cancelDiscard();
    try select.concurrent(.request, Exchange.run, .{&operation});
    try select.concurrent(.timeout, waitDeadline, .{control});
    switch (try select.await()) {
        .request => |result| try result,
        .timeout => |result| {
            try result;
            return error.Timeout;
        },
    }
    select.cancelDiscard();
    // The gateway commits its 200 before working, so a failure may arrive as a
    // `gateway_error` document instead of an HTTP status.
    const committed_failure = std.mem.startsWith(u8, std.mem.trimStart(u8, operation.response, " \t\r\n"), "{\"gateway_error\":true");
    if (operation.status != .ok or committed_failure) {
        const Failure = struct { @"error": []const u8 };
        const failure = std.json.parseFromSlice(Failure, alloc, operation.response, .{ .ignore_unknown_fields = true }) catch return error.PerceptionRejected;
        scene.perception_error = try std.fmt.allocPrint(alloc, "{s}; use image:true to inspect pixels", .{failure.value.@"error"});
        return error.PerceptionRejected;
    }
    const parsed = try std.json.parseFromSlice(RemoteScene, alloc, operation.response, .{ .ignore_unknown_fields = true });
    const remote = parsed.value;
    // Preserve work already spent even when mapping a malformed response fails.
    scene.timing_ms.ocr +|= remote.timing_ms.ocr;
    scene.timing_ms.find +|= remote.timing_ms.find;
    scene.timing_ms.ask +|= remote.timing_ms.ask;
    const elements = try alloc.alloc(protocol.SceneElement, remote.elements.len);
    for (remote.elements, 0..) |element, index| elements[index] = .{ .index = @intCast(index + 1), .role = element.role, .text = element.text, .frame = try deviceBox(element.bbox, image), .source = element.source, .node = element.node, .actions = element.actions, .confidence = element.confidence };
    const finds = try alloc.alloc(protocol.FindResult, remote.find.len);
    for (remote.find, 0..) |found, index| {
        if (found.element) |element| if (element >= elements.len) return error.InvalidPerceptionResponse;
        finds[index] = .{ .target = found.target, .present = found.present, .frame = if (found.bbox) |box| try deviceBox(box, image) else null, .element = if (found.element) |element| element + 1 else null };
    }
    scene.elements = elements;
    scene.find = finds;
    scene.ask = remote.ask;
    scene.perception = if (remote.ocr == .ok) .ok else .unavailable;
    if (remote.warnings.len != 0) scene.perception_error = try std.mem.join(alloc, "; ", remote.warnings);
    if (scene.perception == .unavailable) scene.perception_error = try std.fmt.allocPrint(alloc, "{s}; use image:true to inspect pixels", .{scene.perception_error orelse "OCR unavailable"});
}

fn waitDeadline(control: *const Control) !void {
    const deadline = std.Io.Timestamp.now(control.io, .awake).addDuration(.fromSeconds(30));
    while (true) {
        try control.check();
        if (std.Io.Timestamp.now(control.io, .awake).nanoseconds >= deadline.nanoseconds) return;
        try std.Io.sleep(control.io, .fromMilliseconds(10), .awake);
    }
}

const Exchange = struct {
    alloc: Allocator,
    io: std.Io,
    url: []const u8,
    authorization: []const u8,
    content_type: []const u8,
    body: []const u8,
    status: std.http.Status = .internal_server_error,
    response: []const u8 = "",

    fn run(self: *Exchange) !void {
        const uri = try std.Uri.parse(self.url);
        var client: http_proxy.Client = .{ .allocator = self.alloc, .io = self.io };
        defer client.deinit();
        var request = try client.request(.POST, uri, .{ .headers = .{ .content_type = .{ .override = self.content_type }, .authorization = .{ .override = self.authorization }, .accept_encoding = .omit }, .keep_alive = false, .redirect_behavior = .unhandled });
        defer request.deinit();
        request.transfer_encoding = .{ .content_length = self.body.len };
        var buffer: [1024]u8 = undefined;
        var writer = try request.sendBodyUnflushed(&buffer);
        try writer.writer.writeAll(self.body);
        try writer.end();
        if (request.connection) |connection| try connection.flush();
        var response = try request.receiveHead(&.{});
        self.status = response.head.status;
        var transfer: [4096]u8 = undefined;
        self.response = try response.reader(&transfer).allocRemaining(self.alloc, .limited(16 * 1024 * 1024));
    }
};

test "cu v2 image boxes preserve source offsets and downscaled device coverage" {
    const image: protocol.Image = .{
        .format = .png,
        .data = "",
        .width = 250,
        .height = 300,
        .source = .{ .x = -120, .y = 45, .width = 1000, .height = 600 },
    };
    const frame: protocol.Rect = .{ .x = -113, .y = 56, .width = 27, .height = 23 };
    const box = imageBox(frame, image);
    try std.testing.expectEqualSlices(f64, &.{ 1.75, 5.5, 8.5, 17 }, &box);
    try std.testing.expectEqual(frame, try deviceBox(box, image));
    try std.testing.expectEqual(protocol.Rect{ .x = -116, .y = 49, .width = 10, .height = 5 }, try deviceBox(.{ 1.1, 2.2, 3.3, 4.4 }, image));
    try std.testing.expectEqual(image.source, try deviceBox(.{ -2.5, -3.1, 260, 301 }, image));
    try std.testing.expectEqual(protocol.Rect{ .x = 876, .y = 643, .width = 4, .height = 2 }, try deviceBox(.{ 249.1, 299.1, 251, 302 }, image));
}

test "cu v2 device boxes reject nonfinite and inverted perception coordinates" {
    const image: protocol.Image = .{
        .format = .png,
        .data = "",
        .width = 100,
        .height = 50,
        .source = .{ .x = 25, .y = -10, .width = 200, .height = 100 },
    };
    for (0..4) |coordinate| {
        for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |invalid| {
            var box: [4]f64 = .{ 1, 2, 10, 20 };
            box[coordinate] = invalid;
            try std.testing.expectError(error.InvalidPerceptionResponse, deviceBox(box, image));
        }
    }
    try std.testing.expectError(error.InvalidPerceptionResponse, deviceBox(.{ 9, 2, 1, 20 }, image));
    try std.testing.expectError(error.InvalidPerceptionResponse, deviceBox(.{ 1, 20, 9, 2 }, image));
}

test "cu v2 perception HTTP maps merged ids and preserves UIA fallback on rejection" {
    try test_tier.requireSlow();
    const Fixture = struct {
        fn serve(listener: *std.Io.net.Server, status: std.http.Status, response: []const u8) !void {
            const io = std.testing.io;
            const stream = try listener.accept(io);
            defer stream.close(io);
            var read_buffer: [8192]u8 = undefined;
            var write_buffer: [4096]u8 = undefined;
            var reader = stream.reader(io, &read_buffer);
            var writer = stream.writer(io, &write_buffer);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            try std.testing.expectEqual(std.http.Method.POST, request.head.method);
            try std.testing.expectEqualStrings("/v1/computer/perceive", request.head.target);
            var headers = request.iterateHeaders();
            var authorized = false;
            while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
                    try std.testing.expectEqualStrings("Bearer cu-v2-fake-device", header.value);
                    authorized = true;
                }
            }
            try std.testing.expect(authorized);
            var transfer: [1024]u8 = undefined;
            const body_reader = try request.readerExpectContinue(&transfer);
            const body = try body_reader.allocRemaining(std.testing.allocator, .limited(16 * 1024));
            defer std.testing.allocator.free(body);
            const json_start = (std.mem.find(u8, body, "Content-Type: application/json\r\n\r\n") orelse return error.MissingRequestPart) + "Content-Type: application/json\r\n\r\n".len;
            const json_end = std.mem.findPos(u8, body, json_start, "\r\n--") orelse return error.MissingImagePart;
            const UploadRequest = struct { width: u32, height: u32, nodes: []const UploadNode, find: []const []const u8, ask: []const protocol.Question };
            const parsed = try std.json.parseFromSlice(UploadRequest, std.testing.allocator, body[json_start..json_end], .{});
            defer parsed.deinit();
            try std.testing.expectEqual(@as(u32, 250), parsed.value.width);
            try std.testing.expectEqual(@as(u32, 300), parsed.value.height);
            try std.testing.expectEqual(@as(usize, 1), parsed.value.nodes.len);
            try std.testing.expectEqual(@as(u32, 41), parsed.value.nodes[0].index);
            try std.testing.expectEqualStrings("Launch", parsed.value.nodes[0].name);
            try std.testing.expectEqualSlices(f64, &.{ 1.75, 5.5, 8.5, 17 }, &parsed.value.nodes[0].bbox);
            try std.testing.expectEqualStrings("Launch", parsed.value.find[0]);
            try std.testing.expectEqualStrings("finished", parsed.value.ask[0].id);
            try std.testing.expect(std.mem.find(u8, body[json_end..], "Content-Type: image/png\r\n\r\npng\r\n--") != null);
            try request.respond(response, .{ .status = status, .keep_alive = false });
        }
    };
    const Outcome = enum { mapped, rejected, invalid, warned, noted, unavailable_without_warning };
    const cases = [_]struct { status: std.http.Status = .ok, response: []const u8, outcome: Outcome }{
        .{
            .response =
            \\{"ocr":"ok","elements":[{"role":"text","text":"Heading","bbox":[0,0,25,10],"source":"ocr","confidence":0.9},{"role":"button","text":"Launch","bbox":[1.75,5.5,8.5,17],"source":"uia","node":41,"actions":["press"]}],"find":[{"target":"Heading","present":1,"bbox":[0,0,25,10],"element":0},{"target":"Launch","present":1,"bbox":[1.75,5.5,8.5,17],"element":1},{"target":"missing","present":0,"bbox":null,"element":null}],"ask":[{"id":"finished","value":true,"p":0.95}],"timing_ms":{"ocr":11,"find":22,"ask":33}}
            ,
            .outcome = .mapped,
        },
        .{ .status = .service_unavailable, .response = "{\"error\":\"no active controller session\"}", .outcome = .rejected },
        .{ .response = "  {\"gateway_error\":true,\"error\":\"no active controller session\",\"status\":409}\n", .outcome = .rejected },
        .{ .response = "{\"ocr\":\"ok\",\"elements\":[{\"role\":\"text\",\"text\":\"Heading\",\"bbox\":[0,0,25,10],\"source\":\"ocr\"}],\"find\":[{\"target\":\"bad\",\"present\":1,\"element\":1}]}", .outcome = .invalid },
        .{ .response = "{\"ocr\":\"ok\",\"elements\":[{\"role\":\"text\",\"bbox\":[25,0,1,10],\"source\":\"ocr\"}]}", .outcome = .invalid },
        .{ .response = "{\"ocr\":\"unavailable\",\"elements\":[{\"role\":\"button\",\"text\":\"Launch\",\"bbox\":[1.75,5.5,8.5,17],\"source\":\"uia\",\"node\":41}],\"warnings\":[\"OCR unavailable\",\"find unavailable\"]}", .outcome = .warned },
        .{ .response = "{\"ocr\":\"ok\",\"elements\":[{\"role\":\"text\",\"text\":\"Heading\",\"bbox\":[0,0,25,10],\"source\":\"ocr\"}],\"warnings\":[\"find unavailable\",\"ask unavailable\"]}", .outcome = .noted },
        .{ .response = "{\"ocr\":\"unavailable\",\"elements\":[{\"role\":\"button\",\"text\":\"Launch\",\"bbox\":[1.75,5.5,8.5,17],\"source\":\"uia\",\"node\":41}]}", .outcome = .unavailable_without_warning },
    };
    const image: protocol.Image = .{
        .format = .png,
        .data = "cG5n",
        .width = 250,
        .height = 300,
        .source = .{ .x = -120, .y = 45, .width = 1000, .height = 600 },
    };
    const frame: protocol.Rect = .{ .x = -113, .y = 56, .width = 27, .height = 23 };
    const fallback = [_]protocol.SceneElement{.{ .index = 1, .role = "button", .text = "Launch", .frame = frame, .source = .uia, .node = 41, .actions = &.{"press"} }};
    const nodes = [_]UploadNode{.{ .index = 41, .role = "button", .name = "Launch", .value = null, .bbox = imageBox(frame, image), .actions = &.{"press"} }};
    const saved_getenv = http_proxy.getenv;
    http_proxy.getenv = struct {
        fn empty(_: []const u8) ?[]const u8 {
            return null;
        }
    }.empty;
    defer http_proxy.getenv = saved_getenv;
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(std.testing.io, .{ .reuse_address = true });
        defer listener.deinit(std.testing.io);
        var serving = try std.Io.concurrent(std.testing.io, Fixture.serve, .{ &listener, case.status, case.response });
        defer serving.cancel(std.testing.io) catch {};
        const gateway: Gateway = .{
            .url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/", .{listener.socket.address.getPort()}),
            .device_token = "cu-v2-fake-device",
        };
        var cancel: std.atomic.Value(bool) = .init(false);
        const control: Control = .{ .io = std.testing.io, .cancel = &cancel, .deadline = std.Io.Timestamp.now(std.testing.io, .awake).addDuration(.fromSeconds(5)) };
        var scene: protocol.Scene = .{ .snapshot = 23, .window = 17, .source = image.source, .elements = &fallback, .perception = .unavailable };
        const result = perceive(arena.allocator(), gateway, .{ .find = &.{"Launch"}, .ask = &.{.{ .id = "finished", .question = "Is it finished?", .kind = .bool }} }, image, &nodes, &scene, &control);
        try serving.await(std.testing.io);
        try std.testing.expectEqual(@as(u32, 23), scene.snapshot);
        try std.testing.expectEqual(@as(?u64, 17), scene.window);
        try std.testing.expectEqual(image.source, scene.source);
        try std.testing.expect(scene.image == null);
        try std.testing.expectEqual(@as(u32, if (case.outcome == .mapped) 11 else 0), scene.timing_ms.ocr);
        try std.testing.expectEqual(@as(u32, if (case.outcome == .mapped) 22 else 0), scene.timing_ms.find);
        try std.testing.expectEqual(@as(u32, if (case.outcome == .mapped) 33 else 0), scene.timing_ms.ask);
        switch (case.outcome) {
            .mapped => {
                try result;
                try std.testing.expectEqual(protocol.PerceptionState.ok, scene.perception);
                try std.testing.expect(scene.perception_error == null);
                try std.testing.expectEqual(@as(u32, 0), scene.omitted);
                try std.testing.expectEqual(@as(usize, 2), scene.elements.len);
                try std.testing.expectEqual(@as(u32, 1), scene.elements[0].index);
                try std.testing.expectEqual(@as(u32, 2), scene.elements[1].index);
                try std.testing.expectEqual(protocol.ElementSource.ocr, scene.elements[0].source);
                try std.testing.expect(scene.elements[0].node == null);
                try std.testing.expectEqual(@as(?f32, 0.9), scene.elements[0].confidence);
                try std.testing.expectEqual(protocol.Rect{ .x = -120, .y = 45, .width = 100, .height = 20 }, scene.elements[0].frame);
                try std.testing.expectEqual(@as(?u32, 41), scene.elements[1].node);
                try std.testing.expectEqualStrings("press", scene.elements[1].actions[0]);
                try std.testing.expectEqual(frame, scene.elements[1].frame);
                try std.testing.expectEqual(@as(usize, 3), scene.find.len);
                try std.testing.expectEqual(@as(?u32, 1), scene.find[0].element);
                try std.testing.expectEqual(@as(?u32, 2), scene.find[1].element);
                try std.testing.expectEqual(frame, scene.find[1].frame.?);
                try std.testing.expect(scene.find[2].element == null);
                try std.testing.expect(scene.find[2].frame == null);
                try std.testing.expectEqualStrings("Launch", scene.elements[scene.find[1].element.? - 1].text);
                try std.testing.expectEqual(@as(usize, 1), scene.ask.len);
                try std.testing.expectEqualStrings("finished", scene.ask[0].id);
                try std.testing.expectEqual(@as(?bool, true), scene.ask[0].value);
            },
            .rejected, .invalid => {
                try std.testing.expectError(if (case.outcome == .rejected) error.PerceptionRejected else error.InvalidPerceptionResponse, result);
                try std.testing.expectEqual(protocol.PerceptionState.unavailable, scene.perception);
                try std.testing.expectEqualSlices(protocol.SceneElement, &fallback, scene.elements);
                try std.testing.expectEqual(@as(usize, 0), scene.find.len);
                try std.testing.expectEqual(@as(usize, 0), scene.ask.len);
                if (case.outcome == .rejected) try std.testing.expectEqualStrings("no active controller session; use image:true to inspect pixels", scene.perception_error.?);
            },
            .noted => {
                try result;
                try std.testing.expectEqual(protocol.PerceptionState.ok, scene.perception);
                try std.testing.expectEqualStrings("find unavailable; ask unavailable", scene.perception_error.?);
                try std.testing.expectEqual(@as(usize, 1), scene.elements.len);
                try std.testing.expectEqual(protocol.ElementSource.ocr, scene.elements[0].source);
                try std.testing.expectEqualStrings("Heading", scene.elements[0].text);
                try std.testing.expectEqual(protocol.Rect{ .x = -120, .y = 45, .width = 100, .height = 20 }, scene.elements[0].frame);
                try std.testing.expectEqual(@as(usize, 0), scene.find.len);
                try std.testing.expectEqual(@as(usize, 0), scene.ask.len);
            },
            .warned, .unavailable_without_warning => {
                try result;
                try std.testing.expectEqual(protocol.PerceptionState.unavailable, scene.perception);
                try std.testing.expectEqualStrings(if (case.outcome == .warned) "OCR unavailable; find unavailable; use image:true to inspect pixels" else "OCR unavailable; use image:true to inspect pixels", scene.perception_error.?);
                try std.testing.expectEqual(@as(usize, 1), scene.elements.len);
                try std.testing.expectEqual(@as(?u32, 41), scene.elements[0].node);
                try std.testing.expectEqual(frame, scene.elements[0].frame);
            },
        }
    }
}

test "cu v2 perception uploads capture-limited pixels and restores device boxes at actual scale" {
    try test_tier.requireSlow();
    const Fixture = struct {
        fn serve(listener: *std.Io.net.Server, width: u32, height: u32, png: []const u8) !void {
            const io = std.testing.io;
            const stream = try listener.accept(io);
            defer stream.close(io);
            var read_buffer: [8192]u8 = undefined;
            var write_buffer: [4096]u8 = undefined;
            var reader = stream.reader(io, &read_buffer);
            var writer = stream.writer(io, &write_buffer);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            try std.testing.expectEqual(std.http.Method.POST, request.head.method);
            try std.testing.expectEqualStrings("/v1/computer/perceive", request.head.target);
            var transfer: [4096]u8 = undefined;
            const body_reader = try request.readerExpectContinue(&transfer);
            const body = try body_reader.allocRemaining(std.testing.allocator, .limited(16 * 1024 * 1024));
            defer std.testing.allocator.free(body);
            const json_marker = "Content-Type: application/json\r\n\r\n";
            const json_start = (std.mem.find(u8, body, json_marker) orelse return error.MissingRequestPart) + json_marker.len;
            const json_end = std.mem.findPos(u8, body, json_start, "\r\n--") orelse return error.MissingImagePart;
            const UploadRequest = struct { width: u32, height: u32, nodes: []const UploadNode };
            const parsed = try std.json.parseFromSlice(UploadRequest, std.testing.allocator, body[json_start..json_end], .{ .ignore_unknown_fields = true });
            defer parsed.deinit();
            try std.testing.expectEqual(width, parsed.value.width);
            try std.testing.expectEqual(height, parsed.value.height);
            try std.testing.expect(@max(parsed.value.width, parsed.value.height) <= 1568);
            try std.testing.expect(@as(u64, parsed.value.width) * parsed.value.height <= 1_150_000);
            try std.testing.expectEqual(@as(usize, 1), parsed.value.nodes.len);
            try std.testing.expectEqual(@as(u32, 41), parsed.value.nodes[0].index);
            const expected_node = [_]f64{
                @as(f64, @floatFromInt(width)) * 100 / 2578,
                @as(f64, @floatFromInt(height)) * 200 / 1881,
                @as(f64, @floatFromInt(width)) * 400 / 2578,
                @as(f64, @floatFromInt(height)) * 600 / 1881,
            };
            for (expected_node, parsed.value.nodes[0].bbox) |expected, actual| try std.testing.expectApproxEqAbs(expected, actual, 0.000001);
            const image_marker = "Content-Type: image/png\r\n\r\n";
            const image_start = (std.mem.findPos(u8, body, json_end, image_marker) orelse return error.MissingImagePart) + image_marker.len;
            try std.testing.expectEqualSlices(u8, png, body[image_start..][0..png.len]);
            try std.testing.expect(std.mem.startsWith(u8, body[image_start + png.len ..], "\r\n--"));
            try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", png[0..8]);
            try std.testing.expectEqual(width, std.mem.readInt(u32, png[16..20], .big));
            try std.testing.expectEqual(height, std.mem.readInt(u32, png[20..24], .big));
            const box = [4]f64{
                @as(f64, @floatFromInt(width)) / 4,
                @as(f64, @floatFromInt(height)) * 200.25 / 1881,
                @as(f64, @floatFromInt(width)) * 3 / 4,
                @as(f64, @floatFromInt(height)) * 1700.25 / 1881,
            };
            var response: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer response.deinit();
            try std.json.Stringify.value(.{
                .ocr = "ok",
                .elements = .{.{ .role = "text", .text = "Continue", .bbox = box, .source = "ocr" }},
                .find = .{.{ .target = "Continue", .present = @as(f32, 1), .bbox = box, .element = @as(u32, 0) }},
            }, .{}, &response.writer);
            try request.respond(response.written(), .{ .keep_alive = false });
        }
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const source: protocol.Rect = .{ .x = -333, .y = 71, .width = 2578, .height = 1881 };
    const capture: protocol.Capture = .{ .region = source };
    const pixels = try alloc.alloc(u8, @as(usize, source.width) * source.height * 3);
    @memset(pixels, 0x37);
    const image_mod = @import("image.zig");
    const resized = try image_mod.resize(alloc, pixels, source.width, source.height, capture.max_long_edge, capture.max_pixels);
    try std.testing.expect(resized.width < source.width and resized.height < source.height);
    try std.testing.expect(@max(resized.width, resized.height) <= 1568);
    try std.testing.expect(@as(u64, resized.width) * resized.height <= 1_150_000);
    const png = try image_mod.encodePng(alloc, resized.pixels, resized.width, resized.height);
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    const image: protocol.Image = .{
        .format = .png,
        .data = std.base64.standard.Encoder.encode(encoded, png),
        .width = resized.width,
        .height = resized.height,
        .source = source,
    };
    const node_frame: protocol.Rect = .{ .x = -233, .y = 271, .width = 300, .height = 400 };
    const nodes = [_]UploadNode{.{ .index = 41, .role = "button", .name = "Continue", .value = null, .bbox = imageBox(node_frame, image), .actions = &.{"press"} }};
    const saved_getenv = http_proxy.getenv;
    http_proxy.getenv = struct {
        fn empty(_: []const u8) ?[]const u8 {
            return null;
        }
    }.empty;
    defer http_proxy.getenv = saved_getenv;
    var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(std.testing.io, .{ .reuse_address = true });
    defer listener.deinit(std.testing.io);
    var serving = try std.Io.concurrent(std.testing.io, Fixture.serve, .{ &listener, image.width, image.height, png });
    defer serving.cancel(std.testing.io) catch {};
    const gateway: Gateway = .{
        .url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()}),
        .device_token = "cu-v2-fake-device",
    };
    var cancel: std.atomic.Value(bool) = .init(false);
    const control: Control = .{ .io = std.testing.io, .cancel = &cancel, .deadline = std.Io.Timestamp.now(std.testing.io, .awake).addDuration(.fromSeconds(5)) };
    var scene: protocol.Scene = .{ .snapshot = 24, .source = source, .elements = &.{}, .perception = .unavailable };
    const result = perceive(alloc, gateway, .{ .find = &.{"Continue"} }, image, &nodes, &scene, &control);
    try serving.await(std.testing.io);
    try result;
    try std.testing.expectEqual(protocol.PerceptionState.ok, scene.perception);
    try std.testing.expect(scene.perception_error == null);
    try std.testing.expect(scene.image == null);
    try std.testing.expectEqual(source, scene.source);
    try std.testing.expectEqual(@as(usize, 1), scene.elements.len);
    const expected_frame: protocol.Rect = .{ .x = 311, .y = 271, .width = 1290, .height = 1501 };
    try std.testing.expectEqual(expected_frame, scene.elements[0].frame);
    try std.testing.expectEqual(protocol.ElementSource.ocr, scene.elements[0].source);
    try std.testing.expectEqualStrings("Continue", scene.elements[0].text);
    try std.testing.expectEqual(@as(usize, 1), scene.find.len);
    try std.testing.expectEqual(expected_frame, scene.find[0].frame.?);
    try std.testing.expectEqual(@as(?u32, 1), scene.find[0].element);
}

const OcrFixture = struct {
    const source: protocol.Rect = .{ .x = -20, .y = 10, .width = 400, .height = 400 };
    const crop: protocol.Rect = .{ .x = 40, .y = 318, .width = 280, .height = 47 };
    const initial =
        \\{"ocr":"ok","elements":[{"role":"text","text":"Heading","bbox":[20,20,70,40],"source":"ocr","confidence":0.9},{"role":"text","text":"old dialogue","bbox":[60,310,340,355],"source":"ocr"}],"timing_ms":{"ocr":11}}
    ;
    const replacement =
        \\{"ocr":"ok","elements":[{"role":"button","text":"ignored remote UIA","bbox":[0,12,80,32],"source":"uia","node":41},{"role":"text","text":"new dialogue","bbox":[0,2,280,47],"source":"ocr"}],"timing_ms":{"ocr":7}}
    ;
    const BackendFixture = struct {
        mode: enum { unchanged, band, large, noise } = .unchanged,
        captures: [4]protocol.Rect = undefined,
        capture_count: usize = 0,
        next_snapshot: u32 = 0,
        node_name: []const u8 = "fresh UIA",
        tree_truncated: bool = false,

        fn nextSnapshot(self: *@This()) !u32 {
            self.next_snapshot += 1;
            return self.next_snapshot;
        }

        fn sample(self: *@This(), alloc: Allocator, _: protocol.Capture, control: *const Control) !@import("image.zig").Image {
            try control.check();
            const pixels = try alloc.alloc(u8, 100 * 100 * 3);
            @memset(pixels, if (self.mode == .large) 200 else if (self.mode == .noise) 8 else 0);
            if (self.mode == .band) {
                for (80..85) |y| for (30..70) |x| {
                    @memset(pixels[(y * 100 + x) * 3 ..][0..3], 200);
                };
            }
            return .{ .pixels = pixels, .width = 100, .height = 100 };
        }

        fn execute(self: *@This(), alloc: Allocator, op: protocol.Op, control: *const Control) !protocol.Result {
            try control.check();
            return switch (op) {
                .windows => .{ .windows = &.{.{ .id = 17, .app = "game", .title = "Novel", .focused = true, .frame = source }} },
                .tree => tree: {
                    const nodes = try alloc.alloc(protocol.Node, 2);
                    nodes[0] = .{ .index = 41, .depth = 0, .role = "button", .name = self.node_name, .frame = .{ .x = 20, .y = 330, .width = 100, .height = 20 }, .actions = &.{"press"} };
                    nodes[1] = .{ .index = 42, .depth = 0, .role = "button", .name = "outside crop", .frame = .{ .x = 0, .y = 100, .width = 30, .height = 20 } };
                    break :tree .{ .tree = .{ .snapshot = try self.nextSnapshot(), .window = 17, .nodes = nodes, .truncated = self.tree_truncated, .note = if (self.tree_truncated) "Accessibility deadline reached" else null } };
                },
                .capture => |capture| capture: {
                    const region = capture.region.?;
                    self.captures[self.capture_count] = region;
                    self.capture_count += 1;
                    break :capture .{ .image = .{ .format = capture.format, .data = "cG5n", .width = region.width, .height = region.height, .source = region } };
                },
                else => error.Unsupported,
            };
        }
    };

    const Request = struct { width: u32, height: u32, nodes: []const UploadNode, find: []const []const u8, ask: []const protocol.Question };
    const Reply = struct { region: protocol.Rect = source, response: []const u8 = initial, status: std.http.Status = .ok, crop_nodes: bool = false, find: bool = false, ask: bool = false };

    fn serve(listener: *std.Io.net.Server, replies: []const Reply) !void {
        for (replies) |reply| {
            const io = std.testing.io;
            const stream = try listener.accept(io);
            defer stream.close(io);
            var read_buffer: [8192]u8 = undefined;
            var write_buffer: [4096]u8 = undefined;
            var reader = stream.reader(io, &read_buffer);
            var writer = stream.writer(io, &write_buffer);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var request = try server.receiveHead();
            var transfer: [1024]u8 = undefined;
            const body_reader = try request.readerExpectContinue(&transfer);
            const body = try body_reader.allocRemaining(std.testing.allocator, .limited(16 * 1024));
            defer std.testing.allocator.free(body);
            const marker = "Content-Type: application/json\r\n\r\n";
            const start = (std.mem.find(u8, body, marker) orelse return error.MissingRequestPart) + marker.len;
            const end = std.mem.findPos(u8, body, start, "\r\n--") orelse return error.MissingImagePart;
            const parsed = try std.json.parseFromSlice(Request, std.testing.allocator, body[start..end], .{});
            defer parsed.deinit();
            try std.testing.expectEqual(reply.region.width, parsed.value.width);
            try std.testing.expectEqual(reply.region.height, parsed.value.height);
            try std.testing.expectEqual(reply.find, parsed.value.find.len != 0);
            try std.testing.expectEqual(reply.ask, parsed.value.ask.len != 0);
            if (reply.crop_nodes) {
                try std.testing.expectEqual(@as(usize, 1), parsed.value.nodes.len);
                try std.testing.expectEqual(@as(u32, 41), parsed.value.nodes[0].index);
                try std.testing.expectEqualSlices(f64, &.{ 0, 12, 80, 32 }, &parsed.value.nodes[0].bbox);
            }
            for (parsed.value.nodes) |node| {
                try std.testing.expect(node.bbox[0] >= 0 and node.bbox[1] >= 0);
                try std.testing.expect(node.bbox[2] <= @as(f64, @floatFromInt(reply.region.width)));
                try std.testing.expect(node.bbox[3] <= @as(f64, @floatFromInt(reply.region.height)));
            }
            try request.respond(reply.response, .{ .status = reply.status, .keep_alive = false });
        }
    }

    fn run(backend: *BackendFixture, alloc: Allocator, cache: *Cache, gateway: Gateway, args: protocol.Observe, control: *const Control) !protocol.Scene {
        return observe(backend, alloc, args, &.{.{ .id = 1, .frame = source, .primary = true }}, true, gateway, cache, control);
    }

    fn noProxy(_: []const u8) ?[]const u8 {
        return null;
    }
};

test "cu v2 perception retains large scenes and only reports missing accessibility source data" {
    try test_tier.requireSlow();
    const saved_getenv = http_proxy.getenv;
    http_proxy.getenv = OcrFixture.noProxy;
    defer http_proxy.getenv = saved_getenv;
    for ([_]bool{ false, true }) |tree_truncated| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        const count = 4097;
        const elements = try alloc.alloc(RemoteElement, count);
        for (elements) |*element| element.* = .{ .role = "text", .text = "Heading", .bbox = .{ 20, 20, 70, 40 }, .source = .ocr };
        const response = try std.json.Stringify.valueAlloc(alloc, RemoteScene{
            .ocr = .ok,
            .elements = elements,
            .find = &.{.{ .target = "Heading", .present = 1, .bbox = .{ 20, 20, 70, 40 }, .element = count - 1 }},
        }, .{});
        var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(std.testing.io, .{ .reuse_address = true });
        defer listener.deinit(std.testing.io);
        var serving = try std.Io.concurrent(std.testing.io, OcrFixture.serve, .{ &listener, &[_]OcrFixture.Reply{.{ .response = response, .find = true }} });
        defer serving.cancel(std.testing.io) catch {};
        const gateway: Gateway = .{ .url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()}), .device_token = "test" };
        var backend: OcrFixture.BackendFixture = .{ .tree_truncated = tree_truncated };
        var cache: Cache = .{ .alloc = std.testing.allocator };
        defer cache.deinit();
        var cancel: std.atomic.Value(bool) = .init(false);
        const control: Control = .{ .io = std.testing.io, .cancel = &cancel, .deadline = std.Io.Timestamp.now(std.testing.io, .awake).addDuration(.fromSeconds(5)) };
        const scene = try OcrFixture.run(&backend, alloc, &cache, gateway, .{ .find = &.{"Heading"} }, &control);
        try serving.await(std.testing.io);
        try std.testing.expectEqual(protocol.PerceptionState.ok, scene.perception);
        try std.testing.expectEqual(@as(usize, count), scene.elements.len);
        try std.testing.expectEqual(@as(u32, count), scene.elements[count - 1].index);
        try std.testing.expectEqual(@as(?u32, count), scene.find[0].element);
        try std.testing.expectEqual(@as(u32, if (tree_truncated) 1 else 0), scene.omitted);
        if (tree_truncated) {
            try std.testing.expect(std.mem.find(u8, scene.perception_error.?, "Accessibility deadline reached; accessibility omitted count is a lower bound") != null);
        } else try std.testing.expect(scene.perception_error == null);
    }
}

test "cu v2 incremental OCR unchanged skips capture and gateway with fresh UIA and owned cache" {
    try test_tier.requireSlow();
    const saved_getenv = http_proxy.getenv;
    http_proxy.getenv = OcrFixture.noProxy;
    defer http_proxy.getenv = saved_getenv;
    var cache: Cache = .{ .alloc = std.testing.allocator };
    defer cache.deinit();
    var backend: OcrFixture.BackendFixture = .{};
    var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(std.testing.io, .{ .reuse_address = true });
    defer listener.deinit(std.testing.io);
    var serving = try std.Io.concurrent(std.testing.io, OcrFixture.serve, .{ &listener, &[_]OcrFixture.Reply{.{}} });
    defer serving.cancel(std.testing.io) catch {};
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gateway: Gateway = .{ .url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}", .{listener.socket.address.getPort()}), .device_token = "test" };
    var cancel: std.atomic.Value(bool) = .init(false);
    const control: Control = .{ .io = std.testing.io, .cancel = &cancel, .deadline = std.Io.Timestamp.now(std.testing.io, .awake).addDuration(.fromSeconds(5)) };
    // Drop all initial request storage before reusing the server-owned entry.
    {
        var first: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer first.deinit();
        const scene = try OcrFixture.run(&backend, first.allocator(), &cache, gateway, .{}, &control);
        try serving.await(std.testing.io);
        try std.testing.expectEqual(protocol.PerceptionState.ok, scene.perception);
        try std.testing.expect(cache.complete);
        try std.testing.expectEqual(@as(usize, 2), cache.elements.len);
    }
    // A dead endpoint makes an accidental gateway request fail the observation.
    const offline: Gateway = .{ .url = "http://127.0.0.1:0", .device_token = "test" };
    backend.node_name = "updated UIA";
    backend.mode = .noise;
    const reused = try OcrFixture.run(&backend, arena.allocator(), &cache, offline, .{}, &control);
    try std.testing.expectEqual(@as(usize, 1), backend.capture_count);
    try std.testing.expectEqual(protocol.PerceptionState.ok, reused.perception);
    try std.testing.expectEqualStrings("ocr reused: unchanged", reused.perception_error.?);
    try std.testing.expectEqual(@as(u32, 0), reused.timing_ms.ocr);
    try std.testing.expectEqual(@as(usize, 4), reused.elements.len);
    try std.testing.expectEqualStrings("Heading", reused.elements[0].text);
    try std.testing.expectEqualStrings("old dialogue", reused.elements[2].text);
    try std.testing.expectEqualStrings("updated UIA", reused.elements[3].text);
    try std.testing.expectEqual(@as(?f32, 0.9), reused.elements[0].confidence);
    for (reused.elements, 0..) |element, index| try std.testing.expectEqual(@as(u32, @intCast(index + 1)), element.index);
    const again = try OcrFixture.run(&backend, arena.allocator(), &cache, offline, .{}, &control);
    try std.testing.expectEqual(@as(usize, 4), again.elements.len);
    try std.testing.expectEqual(@as(u32, 0), again.omitted);
    try std.testing.expectEqual(@as(usize, 2), cache.elements.len);
    try std.testing.expectEqual(@as(usize, 1), backend.capture_count);
}

test "cu v2 incremental OCR dialogue crop replaces stale text and clips UIA uploads" {
    try test_tier.requireSlow();
    const saved_getenv = http_proxy.getenv;
    http_proxy.getenv = OcrFixture.noProxy;
    defer http_proxy.getenv = saved_getenv;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var cache: Cache = .{ .alloc = std.testing.allocator };
    defer cache.deinit();
    var backend: OcrFixture.BackendFixture = .{};
    var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(std.testing.io, .{ .reuse_address = true });
    defer listener.deinit(std.testing.io);
    var serving = try std.Io.concurrent(std.testing.io, OcrFixture.serve, .{ &listener, &[_]OcrFixture.Reply{ .{}, .{ .region = OcrFixture.crop, .response = OcrFixture.replacement, .crop_nodes = true } } });
    defer serving.cancel(std.testing.io) catch {};
    const gateway: Gateway = .{ .url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}", .{listener.socket.address.getPort()}), .device_token = "test" };
    var cancel: std.atomic.Value(bool) = .init(false);
    const control: Control = .{ .io = std.testing.io, .cancel = &cancel, .deadline = std.Io.Timestamp.now(std.testing.io, .awake).addDuration(.fromSeconds(5)) };
    _ = try OcrFixture.run(&backend, arena.allocator(), &cache, gateway, .{}, &control);
    backend.mode = .band;
    const scene = try OcrFixture.run(&backend, arena.allocator(), &cache, gateway, .{}, &control);
    try serving.await(std.testing.io);
    try std.testing.expectEqual(OcrFixture.crop, backend.captures[1]);
    try std.testing.expectEqualStrings("ocr reused: partial 280x47 crop", scene.perception_error.?);
    try std.testing.expectEqual(@as(u32, 7), scene.timing_ms.ocr);
    try std.testing.expectEqual(@as(u32, 0), scene.omitted);
    try std.testing.expectEqual(@as(usize, 4), scene.elements.len);
    try std.testing.expectEqualStrings("new dialogue", scene.elements[2].text);
    try std.testing.expectEqual(protocol.Rect{ .x = 40, .y = 320, .width = 280, .height = 45 }, scene.elements[2].frame);
    try std.testing.expectEqual(@as(usize, 2), cache.elements.len);
    try std.testing.expectEqualStrings("new dialogue", cache.elements[1].text);
    const again = try OcrFixture.run(&backend, arena.allocator(), &cache, .{ .url = "http://127.0.0.1:0", .device_token = "test" }, .{}, &control);
    try std.testing.expectEqualStrings("new dialogue", again.elements[2].text);
    try std.testing.expectEqual(@as(usize, 2), backend.capture_count);
}

test "cu v2 incremental OCR full paths cover large changes find ask and crop failures" {
    try test_tier.requireSlow();
    const saved_getenv = http_proxy.getenv;
    http_proxy.getenv = OcrFixture.noProxy;
    defer http_proxy.getenv = saved_getenv;
    const Case = enum { large, find, ask, rejected, unavailable, warned, invalid, key };
    for (std.enums.values(Case)) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var cache: Cache = .{ .alloc = std.testing.allocator };
        defer cache.deinit();
        var backend: OcrFixture.BackendFixture = .{};
        var replies: std.ArrayList(OcrFixture.Reply) = .empty;
        try replies.append(alloc, .{});
        const partial = switch (case) {
            .rejected, .unavailable, .warned, .invalid => true,
            else => false,
        };
        if (partial) try replies.append(alloc, .{ .region = OcrFixture.crop, .crop_nodes = true, .status = if (case == .rejected) .service_unavailable else .ok, .response = switch (case) {
            .rejected => "{\"error\":\"try full\"}",
            .unavailable => "{\"ocr\":\"unavailable\",\"elements\":[],\"timing_ms\":{\"ocr\":3}}",
            .warned => "{\"ocr\":\"ok\",\"elements\":[],\"warnings\":[\"partial\"],\"timing_ms\":{\"ocr\":3}}",
            .invalid => "invalid json",
            else => unreachable,
        } });
        try replies.append(alloc, .{ .find = case == .find, .ask = case == .ask });
        var listener = try (try std.Io.net.IpAddress.parse("127.0.0.1", 0)).listen(std.testing.io, .{ .reuse_address = true });
        defer listener.deinit(std.testing.io);
        var serving = try std.Io.concurrent(std.testing.io, OcrFixture.serve, .{ &listener, replies.items });
        defer serving.cancel(std.testing.io) catch {};
        const gateway: Gateway = .{ .url = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{listener.socket.address.getPort()}), .device_token = "test" };
        var cancel: std.atomic.Value(bool) = .init(false);
        const control: Control = .{ .io = std.testing.io, .cancel = &cancel, .deadline = std.Io.Timestamp.now(std.testing.io, .awake).addDuration(.fromSeconds(5)) };
        _ = try OcrFixture.run(&backend, alloc, &cache, gateway, .{}, &control);
        backend.mode = if (partial) .band else if (case == .large) .large else .unchanged;
        const args: protocol.Observe = .{ .window = if (case == .key) 17 else null, .find = if (case == .find) &.{"Heading"} else &.{}, .ask = if (case == .ask) &.{.{ .id = "ready", .question = "Ready?", .kind = .bool }} else &.{} };
        const scene = try OcrFixture.run(&backend, alloc, &cache, gateway, args, &control);
        try serving.await(std.testing.io);
        try std.testing.expectEqual(protocol.PerceptionState.ok, scene.perception);
        try std.testing.expect(scene.perception_error == null);
        try std.testing.expectEqual(@as(usize, if (partial) 3 else 2), backend.capture_count);
        try std.testing.expectEqual(OcrFixture.source, backend.captures[backend.capture_count - 1]);
        try std.testing.expectEqual(@as(u32, if (case == .unavailable or case == .warned) 14 else 11), scene.timing_ms.ocr);
        try std.testing.expectEqual(case != .find and case != .ask, cache.complete);
    }
}

test "cu v2 incremental OCR expands intersecting boxes to a fixed point" {
    const alloc = std.testing.allocator;
    const old = try alloc.alloc(u8, 100 * 100 * 3);
    defer alloc.free(old);
    @memset(old, 0);
    const current = try alloc.dupe(u8, old);
    defer alloc.free(current);
    current[(50 * 100 + 50) * 3] = 9;
    const elements = [_]protocol.SceneElement{
        .{ .index = 1, .role = "text", .source = .ocr, .frame = .{ .x = 260, .y = 190, .width = 50, .height = 30 } },
        .{ .index = 2, .role = "text", .source = .ocr, .frame = .{ .x = 180, .y = 190, .width = 90, .height = 30 } },
    };
    const rect = changedRect(.{ .pixels = old, .width = 100, .height = 100 }, .{ .pixels = current, .width = 100, .height = 100 }, .{ .x = 0, .y = 0, .width = 400, .height = 400 }, &elements).?;
    try std.testing.expectEqual(protocol.Rect{ .x = 180, .y = 188, .width = 130, .height = 32 }, rect);
}
