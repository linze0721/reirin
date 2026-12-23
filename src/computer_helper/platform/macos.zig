//! macOS 14+ agent backend. Cocoa objects stay request-local; asynchronous
//! ScreenCaptureKit callbacks retain their heap context past cancelled requests.
const std = @import("std");
const protocol = @import("computer_protocol");
const Control = @import("../control.zig").Control;
const image = @import("../image.zig");
const Journal = @import("../journal.zig").Journal;
const Allocator = std.mem.Allocator;
const Object = ?*anyopaque;
const Point = extern struct { x: f64, y: f64 };
const Size = extern struct { width: f64, height: f64 };
const Rect = extern struct { origin: Point, size: Size };
const image_limit = 5 * 1024 * 1024;
const synthetic_tag: i64 = 0x72656972696e;

extern "c" fn getpid() i32;
extern "c" fn proc_listpids(u32, u32, ?*anyopaque, i32) i32;
extern "c" fn proc_pidinfo(i32, i32, u64, *anyopaque, i32) i32;
extern "c" fn proc_name(i32, *anyopaque, u32) i32;
const BsdInfo = extern struct {
    flags: u32,
    status: u32,
    xstatus: u32,
    pid: u32,
    ppid: u32,
    uid: u32,
    gid: u32,
    ruid: u32,
    rgid: u32,
    svuid: u32,
    svgid: u32,
    reserved: u32,
    comm: [16]u8,
    name: [32]u8,
    nfiles: u32,
    pgid: u32,
    jobc: u32,
    tdev: u32,
    tpgid: u32,
    nice: i32,
    start_seconds: u64,
    start_microseconds: u64,
};

/// Caller owns the PID list. Protect all reirin processes and their complete
/// ancestry, including the terminal application that owns their windows.
pub fn protectedPids(alloc: Allocator, io: std.Io) ![]u32 {
    _ = io;
    const needed = proc_listpids(1, 0, null, 0);
    if (needed <= 0) return error.Internal;
    var capacity: usize = @intCast(needed);
    var pids: []i32 = &.{};
    defer alloc.free(pids);
    var count: usize = 0;
    while (true) {
        alloc.free(pids);
        pids = &.{};
        capacity += 512 * @sizeOf(i32);
        pids = try alloc.alloc(i32, capacity / @sizeOf(i32));
        const bytes = proc_listpids(1, 0, pids.ptr, std.math.cast(i32, capacity) orelse return error.OutOfMemory);
        if (bytes <= 0) return error.Internal;
        count = @as(usize, @intCast(bytes)) / @sizeOf(i32);
        if (count < pids.len) break;
    }
    var result: std.ArrayList(u32) = .empty;
    errdefer result.deinit(alloc);
    for (pids[0..count]) |pid| {
        if (pid <= 0) continue;
        var name: [128]u8 = @splat(0);
        const name_len = proc_name(pid, &name, name.len);
        const command = if (name_len > 0) std.mem.sliceTo(&name, 0) else "";
        if (pid != getpid() and !std.mem.eql(u8, command, "reirin") and !std.mem.eql(u8, command, "reirin-computer")) continue;
        var ancestor: u32 = @intCast(pid);
        while (ancestor != 0 and std.mem.findScalar(u32, result.items, ancestor) == null) {
            try result.append(alloc, ancestor);
            var info: BsdInfo = undefined;
            if (proc_pidinfo(@intCast(ancestor), 3, 0, &info, @sizeOf(BsdInfo)) != @sizeOf(BsdInfo)) break;
            ancestor = info.ppid;
        }
    }
    const own: u32 = @intCast(getpid());
    if (std.mem.findScalar(u32, result.items, own) == null) try result.append(alloc, own);
    return result.toOwnedSlice(alloc);
}

extern "c" fn objc_getClass([*:0]const u8) Object;
extern "c" fn sel_registerName([*:0]const u8) *anyopaque;
extern "c" fn objc_msgSend() callconv(.c) void;
extern "c" fn objc_autoreleasePoolPush() Object;
extern "c" fn objc_autoreleasePoolPop(Object) void;
extern "c" fn CFRetain(Object) Object;
extern "c" fn CFRelease(Object) void;
extern "c" fn CFArrayGetCount(Object) isize;
extern "c" fn CFArrayGetValueAtIndex(Object, isize) Object;
extern "c" fn CFDictionaryGetValue(Object, Object) Object;
extern "c" fn CFNumberGetValue(Object, i32, *anyopaque) bool;
extern "c" fn CFNumberCreate(Object, i32, *const anyopaque) Object;
extern "c" fn CFBooleanGetValue(Object) bool;
extern "c" fn CFStringCreateWithCString(Object, [*:0]const u8, u32) Object;
extern "c" fn CFStringCreateWithBytes(Object, [*]const u8, isize, u32, bool) Object;
extern "c" fn CFGetTypeID(Object) usize;
extern "c" fn CFStringGetTypeID() usize;
extern "c" fn CFNumberGetTypeID() usize;
extern "c" fn CFBooleanGetTypeID() usize;
extern "c" fn CFArrayGetTypeID() usize;
extern "c" fn CFEqual(Object, Object) bool;
extern "c" var kCFBooleanTrue: Object;
extern "c" var kCFBooleanFalse: Object;
const CFRange = extern struct { location: isize, length: isize };
extern "c" fn CFStringGetLength(Object) isize;
extern "c" fn CFStringGetBytes(Object, CFRange, u32, u8, bool, [*]u8, isize, *isize) isize;
extern "c" fn CGRectMakeWithDictionaryRepresentation(Object, *Rect) bool;
extern "c" fn CGGetActiveDisplayList(u32, [*]u32, *u32) i32;
extern "c" fn CGMainDisplayID() u32;
extern "c" fn CGDisplayBounds(u32) Rect;
extern "c" fn CGDisplayPixelsWide(u32) usize;
extern "c" fn CGDisplayPixelsHigh(u32) usize;
extern "c" fn CGPreflightScreenCaptureAccess() bool;
extern "c" fn AXIsProcessTrustedWithOptions(Object) bool;
extern "c" fn AXIsProcessTrusted() bool;
extern "c" fn CGWindowListCopyWindowInfo(u32, u32) Object;
extern "c" fn AXUIElementCreateApplication(i32) Object;
extern "c" fn AXUIElementCreateSystemWide() Object;
extern "c" fn AXUIElementCopyAttributeValue(Object, Object, *Object) i32;
extern "c" fn AXUIElementSetAttributeValue(Object, Object, Object) i32;
extern "c" fn AXUIElementPerformAction(Object, Object) i32;
extern "c" fn AXUIElementCopyActionNames(Object, *Object) i32;
extern "c" fn AXUIElementIsAttributeSettable(Object, Object, *bool) i32;
extern "c" fn AXUIElementSetMessagingTimeout(Object, f32) i32;
extern "c" fn AXValueGetTypeID() usize;
extern "c" fn AXValueGetValue(Object, u32, *anyopaque) bool;
extern "c" fn _AXUIElementGetWindow(Object, *u32) i32;
extern "c" fn CGEventCreate(Object) Object;
extern "c" fn CGEventGetLocation(Object) Point;
extern "c" fn CGEventCreateMouseEvent(Object, u32, Point, u32) Object;
extern "c" fn CGEventCreateKeyboardEvent(Object, u16, bool) Object;
extern "c" fn CGEventKeyboardSetUnicodeString(Object, usize, [*]const u16) void;
extern "c" fn CGEventCreateScrollWheelEvent2(Object, u32, u32, i32, i32, i32) Object;
extern "c" fn CGEventSetFlags(Object, u64) void;
extern "c" fn CGEventSetIntegerValueField(Object, u32, i64) void;
extern "c" fn CGEventPost(u32, Object) void;
extern "c" fn CGColorSpaceCreateDeviceRGB() Object;
extern "c" fn CGBitmapContextCreate(Object, usize, usize, usize, usize, Object, u32) Object;
extern "c" fn CGContextDrawImage(Object, Rect, Object) void;
extern "c" fn CGContextTranslateCTM(Object, f64, f64) void;
extern "c" fn CGContextScaleCTM(Object, f64, f64) void;
extern "c" fn CGBitmapContextCreateImage(Object) Object;
extern "c" fn CGImageGetWidth(Object) usize;
extern "c" fn CGImageGetHeight(Object) usize;
extern "c" fn CFDataCreateMutable(Object, isize) Object;
extern "c" fn CFDataGetLength(Object) isize;
extern "c" fn CFDataGetBytePtr(Object) [*]const u8;
extern "c" fn CGImageDestinationCreateWithData(Object, Object, usize, Object) Object;
extern "c" fn CGImageDestinationAddImage(Object, Object, Object) void;
extern "c" fn CGImageDestinationFinalize(Object) bool;
extern "c" var kCGImageDestinationLossyCompressionQuality: Object;
extern "c" fn dispatch_semaphore_create(isize) Object;
extern "c" fn dispatch_semaphore_signal(Object) isize;
extern "c" fn dispatch_semaphore_wait(Object, u64) isize;
extern "c" fn dispatch_time(u64, i64) u64;
extern "c" fn dispatch_release(Object) void;
extern "c" var _NSConcreteStackBlock: [32]usize;

// Each message send is cast to precisely the selector's ABI, including scalar,
// struct and callback arguments. No variadic objc_msgSend calls are used.
fn send(comptime Return: type, comptime Args: type, receiver: Object, selector: [*:0]const u8, args: Args) Return {
    const fields = @typeInfo(Args).@"struct".fields;
    comptime var types: [fields.len + 2]type = undefined;
    types[0] = Object;
    types[1] = *anyopaque;
    inline for (fields, 0..) |field, i| types[i + 2] = field.type;
    const Function = @Fn(&types, &@as([types.len]std.builtin.Type.Fn.Param.Attributes, @splat(.{})), Return, .{ .@"callconv" = .c });
    const function: *const Function = @ptrCast(&objc_msgSend);
    return @call(.auto, function, .{ receiver, sel_registerName(selector) } ++ args);
}
fn msg(comptime Return: type, receiver: Object, selector: [*:0]const u8) Return {
    return send(Return, @TypeOf(.{}), receiver, selector, .{});
}
fn key(name: [*:0]const u8) Object {
    return CFStringCreateWithCString(null, name, 0x08000100);
}
fn attribute(object: Object, name: [*:0]const u8) Object {
    const name_ref = key(name);
    defer CFRelease(name_ref);
    var value: Object = null;
    if (AXUIElementCopyAttributeValue(object, name_ref, &value) != 0) return null;
    return value;
}
fn dictionary(object: Object, name: [*:0]const u8) Object {
    const name_ref = key(name);
    defer CFRelease(name_ref);
    return CFDictionaryGetValue(object, name_ref);
}
fn number(object: Object) ?i64 {
    if (object == null) return null;
    var value: i64 = 0;
    return if (CFNumberGetValue(object, 4, &value)) value else null;
}
fn string(alloc: Allocator, object: Object) ![]const u8 {
    if (object == null) return alloc.dupe(u8, "");
    var buffer: [protocol.max_text_bytes]u8 = undefined;
    var used: isize = 0;
    _ = CFStringGetBytes(object, .{ .location = 0, .length = CFStringGetLength(object) }, 0x08000100, 0, false, &buffer, buffer.len, &used);
    return alloc.dupe(u8, buffer[0..@intCast(used)]);
}

const Display = struct {
    id: u32,
    logical: Rect,
    frame: protocol.Rect,
    scale: f64,
    fn point(self: Display, at: protocol.Point) Point {
        return .{ .x = self.logical.origin.x + @as(f64, @floatFromInt(@as(i64, at.x) - self.frame.x)) / self.scale, .y = self.logical.origin.y + @as(f64, @floatFromInt(@as(i64, at.y) - self.frame.y)) / self.scale };
    }
    fn pixels(self: Display, rect: Rect) protocol.Rect {
        return .{ .x = self.frame.x + @as(i32, @intFromFloat(@floor((rect.origin.x - self.logical.origin.x) * self.scale))), .y = self.frame.y + @as(i32, @intFromFloat(@floor((rect.origin.y - self.logical.origin.y) * self.scale))), .width = @intFromFloat(@ceil(rect.size.width * self.scale)), .height = @intFromFloat(@ceil(rect.size.height * self.scale)) };
    }
};
fn displays(buffer: *[32]Display) ![]Display {
    var ids: [32]u32 = undefined;
    var count: u32 = 0;
    if (CGGetActiveDisplayList(ids.len, &ids, &count) != 0 or count == 0) return error.NoDisplay;
    for (ids[0..count], 0..) |id, i| {
        const bounds = CGDisplayBounds(id);
        const width = CGDisplayPixelsWide(id);
        const height = CGDisplayPixelsHigh(id);
        if (bounds.size.width <= 0 or width == 0 or height == 0) return error.NoDisplay;
        const scale = @as(f64, @floatFromInt(width)) / bounds.size.width;
        buffer[i] = .{ .id = id, .logical = bounds, .scale = scale, .frame = .{ .x = 0, .y = 0, .width = @intCast(width), .height = @intCast(height) } };
    }
    mapDisplayOrigins(buffer[0..count]);
    return buffer[0..count];
}

fn mapDisplayOrigins(screens: []Display) void {
    var max_scale: f64 = 1;
    for (screens) |screen| max_scale = @max(max_scale, screen.scale);
    // Scale global origins uniformly, but retain each display's physical
    // extents. Mixed-DPI arrangements can have gaps, never overlap.
    for (screens) |*screen| {
        screen.frame.x = @intFromFloat(@round(screen.logical.origin.x * max_scale));
        screen.frame.y = @intFromFloat(@round(screen.logical.origin.y * max_scale));
    }
}

// Bound every AX round trip by the remaining request deadline and one second.
fn axPrepare(element: Object, control: *const Control) !void {
    try control.check();
    const remaining = control.deadline.nanoseconds - std.Io.Timestamp.now(control.io, .awake).nanoseconds;
    if (remaining <= 0) return error.Timeout;
    var seconds: f32 = @floatCast(@min(@as(f64, @floatFromInt(remaining)) / std.time.ns_per_s, 1));
    seconds = @max(0, seconds - std.math.floatEps(f32));
    if (seconds <= 0) return error.Timeout;
    try axCheck(AXUIElementSetMessagingTimeout(element, seconds));
}
fn axCheck(code: i32) !void {
    switch (code) {
        0 => {},
        -25202 => return error.NoSuchElement,
        -25204 => return error.Timeout,
        -25211 => return error.PermissionDenied,
        -25205, -25206, -25212 => return error.Unsupported,
        else => return error.Internal,
    }
}
fn axAttribute(element: Object, name: [*:0]const u8, control: *const Control) !Object {
    try axPrepare(element, control);
    const name_ref = key(name) orelse return error.OutOfMemory;
    defer CFRelease(name_ref);
    var value: Object = null;
    const code = AXUIElementCopyAttributeValue(element, name_ref, &value);
    if (code == -25205 or code == -25212) return null;
    try axCheck(code);
    return value;
}
fn axText(alloc: Allocator, object: Object) ![]const u8 {
    if (object == null) return alloc.dupe(u8, "");
    const type_id = CFGetTypeID(object);
    if (type_id == CFStringGetTypeID()) return string(alloc, object);
    if (type_id == CFBooleanGetTypeID()) return alloc.dupe(u8, if (CFBooleanGetValue(object)) "true" else "false");
    if (type_id == CFNumberGetTypeID()) {
        var value: f64 = 0;
        if (CFNumberGetValue(object, 6, &value)) return std.fmt.allocPrint(alloc, "{d}", .{value});
    }
    return alloc.dupe(u8, "");
}
fn axTextValue(object: Object) bool {
    if (object == null) return true;
    const type_id = CFGetTypeID(object);
    return type_id == CFStringGetTypeID() or type_id == CFNumberGetTypeID() or type_id == CFBooleanGetTypeID();
}
fn axBool(element: Object, name: [*:0]const u8, fallback: bool, control: *const Control) !bool {
    const value = try axAttribute(element, name, control) orelse return fallback;
    defer CFRelease(value);
    return if (CFGetTypeID(value) == CFBooleanGetTypeID()) CFBooleanGetValue(value) else fallback;
}
fn axRect(element: Object, control: *const Control) !?Rect {
    const position = try axAttribute(element, "AXPosition", control) orelse return null;
    defer CFRelease(position);
    const size = try axAttribute(element, "AXSize", control) orelse return null;
    defer CFRelease(size);
    if (CFGetTypeID(position) != AXValueGetTypeID() or CFGetTypeID(size) != AXValueGetTypeID()) return null;
    var rect: Rect = undefined;
    if (!AXValueGetValue(position, 1, &rect.origin) or !AXValueGetValue(size, 2, &rect.size)) return null;
    if (!std.math.isFinite(rect.origin.x) or !std.math.isFinite(rect.origin.y) or !std.math.isFinite(rect.size.width) or !std.math.isFinite(rect.size.height) or rect.size.width < 0 or rect.size.height < 0) return null;
    return rect;
}
fn axFrame(screens: []const Display, rect: Rect) ?protocol.Rect {
    const center: Point = .{ .x = rect.origin.x + rect.size.width / 2, .y = rect.origin.y + rect.size.height / 2 };
    for (screens) |screen| if (logicalContains(screen.logical, center)) {
        const x = @as(f64, @floatFromInt(screen.frame.x)) + @floor((rect.origin.x - screen.logical.origin.x) * screen.scale);
        const y = @as(f64, @floatFromInt(screen.frame.y)) + @floor((rect.origin.y - screen.logical.origin.y) * screen.scale);
        const width = @ceil(rect.size.width * screen.scale);
        const height = @ceil(rect.size.height * screen.scale);
        if (x < std.math.minInt(i32) or x > std.math.maxInt(i32) or y < std.math.minInt(i32) or y > std.math.maxInt(i32) or width > std.math.maxInt(u32) or height > std.math.maxInt(u32)) return null;
        return screen.pixels(rect);
    };
    return null;
}
fn axVisibleFrame(screens: []const Display, native: ?Rect) error{ElementNotVisible}!protocol.Rect {
    const rect = native orelse return error.ElementNotVisible;
    if (rect.size.width <= 0 or rect.size.height <= 0) return error.ElementNotVisible;
    const frame = axFrame(screens, rect) orelse return error.ElementNotVisible;
    if (frame.width == 0 or frame.height == 0) return error.ElementNotVisible;
    return frame;
}
fn axRole(alloc: Allocator, native: []const u8) ![]const u8 {
    const roles = .{
        .{ "AXButton", "button" },        .{ "AXCheckBox", "check_box" },     .{ "AXRadioButton", "radio_button" },
        .{ "AXTextField", "text_field" }, .{ "AXTextArea", "text_field" },    .{ "AXStaticText", "static_text" },
        .{ "AXMenuItem", "menu_item" },   .{ "AXMenuBarItem", "menu_item" },  .{ "AXLink", "link" },
        .{ "AXRow", "list_item" },        .{ "AXCell", "cell" },              .{ "AXTab", "tab" },
        .{ "AXComboBox", "combo_box" },   .{ "AXPopUpButton", "combo_box" },  .{ "AXWindow", "window" },
        .{ "AXGroup", "group" },          .{ "AXList", "list" },              .{ "AXTable", "table" },
        .{ "AXSlider", "slider" },        .{ "AXScrollArea", "scroll_area" },
    };
    inline for (roles) |entry| if (std.mem.eql(u8, native, entry[0])) return alloc.dupe(u8, entry[1]);
    const result = try alloc.dupe(u8, native);
    _ = std.ascii.lowerString(result, native);
    return result;
}
fn axSettable(element: Object, name: [*:0]const u8, control: *const Control) !bool {
    try axPrepare(element, control);
    const name_ref = key(name) orelse return error.OutOfMemory;
    defer CFRelease(name_ref);
    var settable = false;
    const code = AXUIElementIsAttributeSettable(element, name_ref, &settable);
    if (code == -25205 or code == -25212) return false;
    try axCheck(code);
    return settable;
}
fn axPressable(element: Object, control: *const Control) !bool {
    try axPrepare(element, control);
    var names: Object = null;
    const code = AXUIElementCopyActionNames(element, &names);
    if (code == -25206 or code == -25212) return false;
    try axCheck(code);
    if (names == null) return false;
    defer CFRelease(names);
    const press = key("AXPress") orelse return error.OutOfMemory;
    defer CFRelease(press);
    var i: isize = 0;
    while (i < CFArrayGetCount(names)) : (i += 1) if (CFEqual(press, CFArrayGetValueAtIndex(names, i))) return true;
    return false;
}

const AxSnapshot = struct { id: u32, window: u64, pid: u32, elements: []Object };
const AxSnapshots = struct {
    entries: [32]?AxSnapshot = @splat(null),
    next_id: u32 = 0,

    fn remove(self: *AxSnapshots, alloc: Allocator, slot: usize, release: *const fn (Object) void) void {
        if (self.entries[slot]) |snapshot| {
            for (snapshot.elements) |element| release(element);
            alloc.free(snapshot.elements);
            self.entries[slot] = null;
        }
    }
    fn invalidate(self: *AxSnapshots, alloc: Allocator, window: u64, release: *const fn (Object) void) void {
        for (self.entries, 0..) |entry, i| if (entry != null and entry.?.window == window) self.remove(alloc, i, release);
    }
    fn insert(self: *AxSnapshots, alloc: Allocator, snapshot: AxSnapshot, release: *const fn (Object) void) void {
        self.invalidate(alloc, snapshot.window, release);
        var slot: usize = 0;
        for (self.entries, 0..) |entry, i| {
            if (entry == null) {
                slot = i;
                break;
            }
            if (entry.?.id < self.entries[slot].?.id) slot = i;
        }
        self.remove(alloc, slot, release);
        self.entries[slot] = snapshot;
    }
    fn get(self: *const AxSnapshots, id: u32) ?AxSnapshot {
        for (self.entries) |entry| if (entry != null and entry.?.id == id) return entry;
        return null;
    }
};
fn axRelease(element: Object) void {
    CFRelease(element);
}

fn axMatches(node: protocol.Node, query: []const u8) bool {
    return std.ascii.indexOfIgnoreCase(node.role, query) != null or std.ascii.indexOfIgnoreCase(node.name, query) != null or (node.value != null and std.ascii.indexOfIgnoreCase(node.value.?, query) != null);
}

fn axFilter(alloc: Allocator, nodes: []const protocol.Node, query: ?[]const u8) ![]const protocol.Node {
    const text = query orelse return alloc.dupe(protocol.Node, nodes);
    const keep = try alloc.alloc(bool, nodes.len);
    defer alloc.free(keep);
    @memset(keep, false);
    for (nodes, 0..) |node, i| if (axMatches(node, text)) {
        keep[i] = true;
        var parent = node.parent;
        while (parent) |index| {
            if (keep[index]) break;
            keep[index] = true;
            parent = nodes[index].parent;
        }
    };
    var result: std.ArrayList(protocol.Node) = .empty;
    errdefer result.deinit(alloc);
    for (nodes, keep) |node, retain| if (retain) try result.append(alloc, node);
    return result.toOwnedSlice(alloc);
}

const AxWalk = struct {
    alloc: Allocator,
    handle_alloc: Allocator,
    control: *const Control,
    screens: []const Display,
    max_nodes: u32,
    max_depth: u32,
    nodes: std.ArrayList(protocol.Node) = .empty,
    elements: std.ArrayList(Object) = .empty,
    truncated: bool = false,

    fn visit(self: *AxWalk, element: Object, parent: ?u32, depth: u32) anyerror!void {
        try self.control.check();
        if (self.nodes.items.len >= self.max_nodes) {
            self.truncated = true;
            return;
        }
        // Broken AX providers occasionally expose cycles or duplicate children.
        for (self.elements.items) |previous| if (CFEqual(previous, element)) return;
        const role_ref = try axAttribute(element, "AXRole", self.control) orelse return;
        defer CFRelease(role_ref);
        const native_role = try axText(self.alloc, role_ref);
        defer self.alloc.free(native_role);
        const title_ref = try axAttribute(element, "AXTitle", self.control);
        defer if (title_ref != null) CFRelease(title_ref);
        var name = try axText(self.alloc, title_ref);
        if (name.len == 0) {
            self.alloc.free(name);
            const description = try axAttribute(element, "AXDescription", self.control);
            defer if (description != null) CFRelease(description);
            name = try axText(self.alloc, description);
        }
        const value_ref = try axAttribute(element, "AXValue", self.control);
        defer if (value_ref != null) CFRelease(value_ref);
        const role = try axRole(self.alloc, native_role);
        var actions: std.ArrayList([]const u8) = .empty;
        defer actions.deinit(self.alloc);
        if (try axPressable(element, self.control)) try actions.append(self.alloc, "press");
        if (axTextValue(value_ref) and try axSettable(element, "AXValue", self.control)) try actions.append(self.alloc, "set_value");
        if (try axSettable(element, "AXFocused", self.control)) try actions.append(self.alloc, "focus");
        const rect = try axRect(element, self.control);
        const index: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.alloc, .{
            .index = index,
            .parent = parent,
            .depth = depth,
            .role = role,
            .name = name,
            .value = if (value_ref != null) try axText(self.alloc, value_ref) else null,
            .frame = if (rect) |r| axFrame(self.screens, r) else null,
            .actions = try self.alloc.dupe([]const u8, actions.items),
            .focused = try axBool(element, "AXFocused", false, self.control),
            .enabled = try axBool(element, "AXEnabled", true, self.control),
        });
        try self.elements.append(self.handle_alloc, element);
        _ = CFRetain(element);
        const children = try axAttribute(element, "AXChildren", self.control) orelse return;
        defer CFRelease(children);
        if (CFGetTypeID(children) != CFArrayGetTypeID()) return;
        const count = CFArrayGetCount(children);
        if (depth >= self.max_depth) {
            self.truncated = self.truncated or count > 0;
            return;
        }
        var i: isize = 0;
        while (i < count) : (i += 1) {
            if (self.nodes.items.len >= self.max_nodes) {
                self.truncated = true;
                break;
            }
            self.visit(CFArrayGetValueAtIndex(children, i), index, depth + 1) catch |err| switch (err) {
                error.NoSuchElement => continue,
                else => return err,
            };
        }
    }
};

// Portable dictionary decoder shared by the native CF adapter and fixtures.
const WindowFields = struct { id: ?i64 = null, pid: ?i64 = null, layer: ?i64 = null, bounds: ?Rect = null, onscreen: bool = true };
fn decodeWindow(fields: WindowFields, display: Display) ?protocol.Window {
    const id = fields.id orelse return null;
    const pid = fields.pid orelse return null;
    const bounds = fields.bounds orelse return null;
    if (id <= 0 or pid <= 0 or fields.layer == null or fields.layer.? != 0 or bounds.size.width <= 0 or bounds.size.height <= 0) return null;
    return .{ .id = std.math.cast(u32, id) orelse return null, .pid = std.math.cast(u32, pid) orelse return null, .app = "", .title = "", .frame = display.pixels(bounds), .focused = false, .minimized = !fields.onscreen };
}
const NativeDictionary = struct {
    object: Object,
    fn integer(self: NativeDictionary, name: [:0]const u8) ?i64 {
        return number(dictionary(self.object, name));
    }
    fn rect(self: NativeDictionary, name: [:0]const u8) ?Rect {
        const value = dictionary(self.object, name);
        var result: Rect = undefined;
        return if (value != null and CGRectMakeWithDictionaryRepresentation(value, &result)) result else null;
    }
    fn boolean(self: NativeDictionary, name: [:0]const u8) bool {
        const value = dictionary(self.object, name);
        return value != null and CFBooleanGetValue(value);
    }
    fn fields(self: NativeDictionary) WindowFields {
        return windowFields(self);
    }
};
fn windowFields(reader: anytype) WindowFields {
    return .{ .id = reader.integer("kCGWindowNumber"), .pid = reader.integer("kCGWindowOwnerPID"), .layer = reader.integer("kCGWindowLayer"), .bounds = reader.rect("kCGWindowBounds"), .onscreen = reader.boolean("kCGWindowIsOnscreen") };
}

// Clang Blocks ABI, https://clang.llvm.org/docs/Block-ABI-Apple.html . The
// contexts are explicitly reference-counted: the API's copied block and the
// request each own one reference, so a deadline never invalidates a callback.
const BlockDescriptor = extern struct { reserved: usize = 0, size: usize };
const Block = extern struct {
    isa: *const anyopaque,
    flags: i32 = 0,
    reserved: i32 = 0,
    invoke: *const fn (*Block, Object, Object) callconv(.c) void,
    descriptor: *const BlockDescriptor,
    state: *Completion,
};
const Completion = struct {
    alloc: Allocator,
    refs: std.atomic.Value(u32) = .init(2),
    semaphore: Object,
    result: Object = null,
    failed: bool = false,
    fn create(alloc: Allocator) !*Completion {
        const self = try alloc.create(Completion);
        errdefer alloc.destroy(self);
        const semaphore = dispatch_semaphore_create(0) orelse return error.Internal;
        self.* = .{ .alloc = alloc, .semaphore = semaphore };
        return self;
    }
    fn release(self: *Completion) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            if (self.result != null) CFRelease(self.result);
            dispatch_release(self.semaphore);
            self.alloc.destroy(self);
        }
    }
    fn wait(self: *Completion, control: *const Control) !Object {
        while (true) {
            try control.check();
            const now = std.Io.Timestamp.now(control.io, .awake).nanoseconds;
            const remaining = control.deadline.nanoseconds - now;
            if (remaining <= 0) return error.Timeout;
            const wait_ns: i64 = @intCast(@min(remaining, 10 * std.time.ns_per_ms));
            if (dispatch_semaphore_wait(self.semaphore, dispatch_time(0, wait_ns)) == 0) break;
        }
        if (self.failed or self.result == null) return error.PermissionDenied;
        return self.result;
    }
};
const block_descriptor: BlockDescriptor = .{ .size = @sizeOf(Block) };
fn completion(block: *Block, value: Object, failure: Object) callconv(.c) void {
    const state = block.state;
    state.failed = failure != null;
    if (value != null) state.result = CFRetain(value);
    _ = dispatch_semaphore_signal(state.semaphore);
    state.release();
}
fn makeBlock(state: *Completion) Block {
    return .{ .isa = &_NSConcreteStackBlock, .invoke = completion, .descriptor = &block_descriptor, .state = state };
}

pub const Backend = struct {
    alloc: Allocator,
    io: std.Io,
    journal: Journal,
    protected_pids: []const u32 = &.{},
    target: ?u64 = null,
    snapshots: AxSnapshots = .{},

    pub fn init(alloc: Allocator, io: std.Io, _: std.process.Environ, journal_path: ?[]const u8) !Backend {
        var self: Backend = .{ .alloc = alloc, .io = io, .journal = .{ .io = io } };
        errdefer self.deinit();
        if (journal_path) |path| self.journal = try Journal.open(io, path);
        try self.releaseAll();
        return self;
    }
    pub fn deinit(self: *Backend) void {
        self.releaseAll() catch {};
        self.journal.deinit();
        self.alloc.free(self.protected_pids);
        for (0..self.snapshots.entries.len) |i| self.snapshots.remove(self.alloc, i, axRelease);
    }
    pub fn hello(self: *Backend, alloc: Allocator, protected_pids: []const u32, desktop: ?protocol.DesktopMode, control: *const Control) !protocol.HelloResult {
        try control.check();
        if (desktop == .virtual) return error.UnsupportedVirtualDesktop;
        const copy = try self.alloc.dupe(u32, protected_pids);
        self.alloc.free(self.protected_pids);
        self.protected_pids = copy;
        var buffer: [32]Display = undefined;
        const native = try displays(&buffer);
        const result = try alloc.alloc(protocol.Display, native.len);
        for (native, result) |display, *out| out.* = .{ .id = display.id, .frame = display.frame, .primary = display.id == CGMainDisplayID(), .scale = @floatCast(display.scale) };
        const input = AXIsProcessTrusted();
        return .{ .protocol = protocol.version, .helper_version = @import("build_options").version, .platform = .macos, .session = "aqua", .displays = result, .permissions = .{ .screen_capture = if (CGPreflightScreenCaptureAccess()) .granted else .denied, .input = if (input) .granted else .denied, .accessibility = if (input) .granted else .denied }, .capabilities = .{ .tree = input, .element_actions = input, .unicode_text = input, .jpeg = true } };
    }
    pub fn execute(self: *Backend, alloc: Allocator, op: protocol.Op, control: *const Control) !protocol.Result {
        try control.check();
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        return switch (op) {
            .hello => |args| .{ .hello = try self.hello(alloc, args.protected_pids, args.desktop, control) },
            .windows => |args| .{ .windows = try self.windows(alloc, args.all) },
            .capture => |args| .{ .image = try self.capture(alloc, args, control) },
            .act => |action| try self.act(action, control),
            .release_all, .shutdown => blk: {
                try self.releaseAll();
                break :blk .{ .done = .{} };
            },
            .cancel => .{ .done = .{} },
            .tree => |args| .{ .tree = try self.tree(alloc, args, control) },
            .settle, .observe => error.Unsupported,
        };
    }
    fn protected(self: *const Backend, pid: u32) bool {
        return std.mem.findScalar(u32, self.protected_pids, pid) != null;
    }
    fn windows(self: *Backend, alloc: Allocator, all: bool) ![]const protocol.Window {
        return self.windowsNative(alloc, all, focusedWindow());
    }
    fn windowsNative(self: *Backend, alloc: Allocator, all: bool, focused: u64) ![]const protocol.Window {
        const list = CGWindowListCopyWindowInfo(if (all) 0 else 1, 0) orelse return error.NoDisplay;
        defer CFRelease(list);
        var buffer: [32]Display = undefined;
        const screens = try displays(&buffer);
        var result: std.ArrayList(protocol.Window) = .empty;
        errdefer {
            for (result.items) |window| {
                alloc.free(window.app);
                alloc.free(window.title);
            }
            result.deinit(alloc);
        }
        var i: isize = 0;
        while (i < CFArrayGetCount(list)) : (i += 1) {
            const dict = CFArrayGetValueAtIndex(list, i);
            const fields = (NativeDictionary{ .object = dict }).fields();
            const bounds = fields.bounds orelse continue;
            var screen = screens[0];
            const center: Point = .{ .x = bounds.origin.x + bounds.size.width / 2, .y = bounds.origin.y + bounds.size.height / 2 };
            for (screens) |candidate| if (logicalContains(candidate.logical, center)) {
                screen = candidate;
                break;
            };
            var window = decodeWindow(fields, screen) orelse continue;
            const app = send(Object, @TypeOf(.{@as(i32, @intCast(window.pid.?))}), objc_getClass("NSRunningApplication"), "runningApplicationWithProcessIdentifier:", .{@as(i32, @intCast(window.pid.?))});
            const bundle = if (app != null) msg(Object, app, "bundleIdentifier") else null;
            window.app = try string(alloc, if (bundle != null) bundle else dictionary(dict, "kCGWindowOwnerName"));
            errdefer alloc.free(window.app);
            window.title = try string(alloc, dictionary(dict, "kCGWindowName"));
            errdefer alloc.free(window.title);
            window.focused = window.id == focused;
            window.protected = self.protected(window.pid.?);
            try result.append(alloc, window);
        }
        return result.toOwnedSlice(alloc);
    }
    fn findWindow(self: *Backend, id: u64) !protocol.Window {
        const list = try self.windowsNative(self.alloc, true, 0);
        defer freeWindows(self.alloc, list);
        for (list) |window| if (window.id == id) {
            if (window.protected) return error.ProtectedTarget;
            var result = window;
            result.app = "";
            result.title = "";
            return result;
        };
        return error.NoSuchWindow;
    }
    fn axWindow(self: *Backend, window: protocol.Window, control: *const Control) !Object {
        const app = AXUIElementCreateApplication(@intCast(window.pid.?)) orelse return error.NoSuchWindow;
        defer CFRelease(app);
        const native = try axAttribute(app, "AXWindows", control) orelse return error.Unsupported;
        defer CFRelease(native);
        if (CFGetTypeID(native) != CFArrayGetTypeID()) return error.Unsupported;
        var buffer: [32]Display = undefined;
        const screens = try displays(&buffer);
        var fallback: Object = null;
        var ambiguous = false;
        var i: isize = 0;
        while (i < CFArrayGetCount(native)) : (i += 1) {
            const candidate = CFArrayGetValueAtIndex(native, i);
            try axPrepare(candidate, control);
            var id: u32 = 0;
            if (_AXUIElementGetWindow(candidate, &id) == 0 and id != 0) {
                if (id == window.id) return CFRetain(candidate);
                continue;
            }
            const rect = try axRect(candidate, control) orelse continue;
            const frame = axFrame(screens, rect) orelse continue;
            if (!std.meta.eql(frame, window.frame)) continue;
            const title_ref = try axAttribute(candidate, "AXTitle", control);
            defer if (title_ref != null) CFRelease(title_ref);
            const title = try axText(self.alloc, title_ref);
            defer self.alloc.free(title);
            if (window.title.len != 0 and !std.mem.eql(u8, title, window.title)) continue;
            if (fallback != null) ambiguous = true;
            fallback = candidate;
        }
        if (!ambiguous and fallback != null) return CFRetain(fallback);
        return error.NoSuchWindow;
    }
    fn tree(self: *Backend, alloc: Allocator, args: protocol.Tree, control: *const Control) !protocol.TreeResult {
        self.snapshots.invalidate(self.alloc, args.window, axRelease);
        const snapshot_id = try self.nextSnapshot();
        if (!AXIsProcessTrusted()) return error.PermissionDenied;
        if (args.max_nodes == 0) return error.BadRequest;
        const list = try self.windowsNative(self.alloc, true, 0);
        defer freeWindows(self.alloc, list);
        var window: ?protocol.Window = null;
        for (list) |candidate| if (candidate.id == args.window) {
            window = candidate;
            break;
        };
        const selected = window orelse return error.NoSuchWindow;
        if (selected.protected) return error.ProtectedTarget;
        const root = try self.axWindow(selected, control);
        defer CFRelease(root);
        var buffer: [32]Display = undefined;
        var walk: AxWalk = .{ .alloc = alloc, .handle_alloc = self.alloc, .control = control, .screens = try displays(&buffer), .max_nodes = if (args.max_nodes == std.math.maxInt(u32)) args.max_nodes else @min(args.max_nodes, protocol.max_tree_nodes), .max_depth = if (args.max_depth == std.math.maxInt(u32)) args.max_depth else @min(args.max_depth, 128) };
        defer walk.nodes.deinit(alloc);
        defer {
            for (walk.elements.items) |element| CFRelease(element);
            walk.elements.deinit(self.alloc);
        }
        try walk.visit(root, null, 0);
        const nodes = try axFilter(alloc, walk.nodes.items, args.query);
        const handles = try walk.elements.toOwnedSlice(self.alloc);
        self.snapshots.insert(self.alloc, .{ .id = snapshot_id, .window = args.window, .pid = selected.pid.?, .elements = handles }, axRelease);
        return .{ .snapshot = snapshot_id, .window = args.window, .nodes = nodes, .truncated = walk.truncated };
    }
    fn elementAction(self: *Backend, args: protocol.ElementAction, control: *const Control) !protocol.Result {
        if (!AXIsProcessTrusted()) return error.PermissionDenied;
        const snapshot = self.snapshots.get(args.snapshot) orelse return error.StaleSnapshot;
        if (args.index >= snapshot.elements.len) return error.NoSuchElement;
        if (self.protected(snapshot.pid)) return error.ProtectedTarget;
        const window = self.findWindow(snapshot.window) catch |err| switch (err) {
            error.NoSuchWindow => return error.NoSuchElement,
            else => return err,
        };
        if (window.pid != snapshot.pid) return error.NoSuchElement;
        const element = snapshot.elements[args.index];
        const role = try axAttribute(element, "AXRole", control) orelse return error.NoSuchElement;
        CFRelease(role);
        // A retained AX object can outlive its original window membership.
        if (!CFEqual(element, snapshot.elements[0])) {
            const owner = try axAttribute(element, "AXWindow", control) orelse return error.NoSuchElement;
            defer CFRelease(owner);
            if (!CFEqual(owner, snapshot.elements[0])) return error.NoSuchElement;
        }
        if (args.kind == .locate) {
            if (window.minimized) return error.ElementNotVisible;
            var buffer: [32]Display = undefined;
            const frame = try axVisibleFrame(try displays(&buffer), try axRect(element, control));
            return .{ .done = .{ .window = snapshot.window, .frame = frame } };
        }
        if (!try axBool(element, "AXEnabled", true, control)) return error.Unsupported;
        switch (args.kind) {
            .locate => unreachable,
            .press => {
                if (!try axPressable(element, control)) return error.Unsupported;
                const press = key("AXPress") orelse return error.OutOfMemory;
                defer CFRelease(press);
                try axPrepare(element, control);
                try axCheck(AXUIElementPerformAction(element, press));
            },
            .set_value, .focus => {
                const name: [*:0]const u8 = if (args.kind == .focus) "AXFocused" else "AXValue";
                if (!try axSettable(element, name, control)) return error.Unsupported;
                const name_ref = key(name) orelse return error.OutOfMemory;
                defer CFRelease(name_ref);
                var value = kCFBooleanTrue;
                if (args.kind == .set_value) {
                    const text = args.value orelse return error.BadRequest;
                    if (text.len > protocol.max_text_bytes or !std.unicode.utf8ValidateSlice(text)) return error.BadRequest;
                    const current = try axAttribute(element, "AXValue", control);
                    defer if (current != null) CFRelease(current);
                    if (!axTextValue(current)) return error.Unsupported;
                    if (current != null and CFGetTypeID(current) == CFBooleanGetTypeID()) {
                        const boolean = if (std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "1")) true else if (std.mem.eql(u8, text, "false") or std.mem.eql(u8, text, "0")) false else return error.BadRequest;
                        value = CFRetain(if (boolean) kCFBooleanTrue else kCFBooleanFalse);
                    } else if (current != null and CFGetTypeID(current) == CFNumberGetTypeID()) {
                        const numeric = std.fmt.parseFloat(f64, text) catch return error.BadRequest;
                        if (!std.math.isFinite(numeric)) return error.BadRequest;
                        value = CFNumberCreate(null, 6, &numeric) orelse return error.OutOfMemory;
                    } else {
                        value = CFStringCreateWithBytes(null, text.ptr, @intCast(text.len), 0x08000100, false) orelse return error.OutOfMemory;
                    }
                }
                defer if (args.kind == .set_value) CFRelease(value);
                if (args.kind == .focus) {
                    const app = send(Object, @TypeOf(.{@as(i32, @intCast(snapshot.pid))}), objc_getClass("NSRunningApplication"), "runningApplicationWithProcessIdentifier:", .{@as(i32, @intCast(snapshot.pid))});
                    if (app == null or !send(bool, @TypeOf(.{@as(usize, 2)}), app, "activateWithOptions:", .{@as(usize, 2)})) return error.FocusFailed;
                }
                try axPrepare(element, control);
                try axCheck(AXUIElementSetAttributeValue(element, name_ref, value));
                if (args.kind == .focus and !try axBool(element, "AXFocused", false, control)) return error.FocusFailed;
            },
        }
        return .{ .done = .{ .window = snapshot.window } };
    }
    fn focus(self: *Backend, id: u64, control: *const Control) !void {
        const window = try self.findWindow(id);
        if (!AXIsProcessTrustedWithOptions(null)) return error.PermissionDenied;
        const app = send(Object, @TypeOf(.{@as(i32, @intCast(window.pid.?))}), objc_getClass("NSRunningApplication"), "runningApplicationWithProcessIdentifier:", .{@as(i32, @intCast(window.pid.?))});
        if (app == null or !send(bool, @TypeOf(.{@as(usize, 2)}), app, "activateWithOptions:", .{@as(usize, 2)})) return error.FocusFailed;
        const ax_app = AXUIElementCreateApplication(@intCast(window.pid.?)) orelse return error.FocusFailed;
        defer CFRelease(ax_app);
        const ax_windows = attribute(ax_app, "AXWindows") orelse return error.FocusFailed;
        defer CFRelease(ax_windows);
        var i: isize = 0;
        var raised = false;
        while (i < CFArrayGetCount(ax_windows)) : (i += 1) {
            const ax_window = CFArrayGetValueAtIndex(ax_windows, i);
            var native_id: u32 = 0;
            if (_AXUIElementGetWindow(ax_window, &native_id) != 0 or native_id != id) continue;
            const raise_action = key("AXRaise");
            defer CFRelease(raise_action);
            if (AXUIElementPerformAction(ax_window, raise_action) != 0) return error.FocusFailed;
            const focused_attribute = key("AXFocusedWindow");
            defer CFRelease(focused_attribute);
            _ = AXUIElementSetAttributeValue(ax_app, focused_attribute, ax_window);
            raised = true;
            break;
        }
        if (!raised) return error.FocusFailed;
        var attempts: u8 = 0;
        while (focusedWindow() != id) : (attempts += 1) {
            if (attempts == 50) return error.FocusFailed;
            try self.sleep(control, 10);
        }
    }
    fn cursor(self: *Backend) !protocol.Point {
        _ = self;
        const event = CGEventCreate(null) orelse return error.Internal;
        defer CFRelease(event);
        const point = CGEventGetLocation(event);
        var buffer: [32]Display = undefined;
        for (try displays(&buffer)) |screen| if (logicalContains(screen.logical, point)) return .{ .x = screen.frame.x + @as(i32, @intFromFloat((point.x - screen.logical.origin.x) * screen.scale)), .y = screen.frame.y + @as(i32, @intFromFloat((point.y - screen.logical.origin.y) * screen.scale)) };
        return error.OutOfBounds;
    }
    fn quartzPoint(at: protocol.Point) !Point {
        var buffer: [32]Display = undefined;
        for (try displays(&buffer)) |screen| if (screen.frame.contains(at)) return screen.point(at);
        return error.OutOfBounds;
    }
    fn checkPoint(self: *Backend, at: protocol.Point, target: ?u64) !u64 {
        const point = try quartzPoint(at);
        if (target) |id| {
            const window = try self.findWindow(id);
            if (!window.frame.contains(at)) return error.OutOfBounds;
        }
        // Include nonzero-layer windows here: menus, sheets and overlays are
        // occluders even though the public top-level window list omits them.
        const list = CGWindowListCopyWindowInfo(1, 0) orelse return error.NoDisplay;
        defer CFRelease(list);
        var i: isize = 0;
        while (i < CFArrayGetCount(list)) : (i += 1) {
            const dict = CFArrayGetValueAtIndex(list, i);
            const fields = (NativeDictionary{ .object = dict }).fields();
            const bounds = fields.bounds orelse continue;
            if (!logicalContains(bounds, point)) continue;
            const alpha = dictionary(dict, "kCGWindowAlpha");
            var opacity: f64 = 1;
            if (alpha != null and CFNumberGetValue(alpha, 6, &opacity) and opacity <= 0) continue;
            const pid = std.math.cast(u32, fields.pid orelse continue) orelse continue;
            if (self.protected(pid)) return error.ProtectedTarget;
            const id = std.math.cast(u32, fields.id orelse continue) orelse continue;
            if (target != null and target.? != id) return error.TargetOccluded;
            return id;
        }
        return error.TargetOccluded;
    }
    fn pointerTarget(self: *Backend, at: protocol.Point, target: ?u64, control: *const Control) !u64 {
        _ = try self.checkPoint(at, target);
        if (target) |id| try self.focus(id, control);
        return self.checkPoint(at, target);
    }
    fn keyboardTarget(self: *Backend) !void {
        const id = self.target orelse return error.FocusFailed;
        _ = try self.findWindow(id);
        if (focusedWindow() != id) return error.FocusFailed;
    }
    fn post(self: *Backend, event: Object) !void {
        const ref = event orelse return error.Internal;
        defer CFRelease(ref);
        CGEventSetIntegerValueField(ref, 42, synthetic_tag);
        CGEventSetFlags(ref, self.flags());
        CGEventPost(0, ref);
    }
    fn flags(self: *Backend) u64 {
        return self.flagsExcept(null);
    }
    fn flagsExcept(self: *Backend, released: ?u8) u64 {
        var result: u64 = 0;
        for ([_]u8{ 56, 60, 59, 62, 58, 61, 55, 54 }, [_]u6{ 17, 17, 18, 18, 19, 19, 20, 20 }) |code, bit| if (released != code and self.journal.state.keys[code]) {
            result |= @as(u64, 1) << bit;
        };
        return result;
    }
    fn keyDown(self: *Backend, code: u8) !void {
        try self.keyboardTarget();
        if (self.journal.state.keys[code]) return;
        try self.journal.record(.key_down, code);
        try self.post(CGEventCreateKeyboardEvent(null, code, true));
    }
    fn keyUp(self: *Backend, code: u8) !void {
        const event = CGEventCreateKeyboardEvent(null, code, false) orelse return error.Internal;
        defer CFRelease(event);
        CGEventSetIntegerValueField(event, 42, synthetic_tag);
        CGEventSetFlags(event, self.flagsExcept(code));
        CGEventPost(0, event);
        try self.journal.record(.key_up, code);
    }
    fn mouse(self: *Backend, button: protocol.Button, down: bool, count: u8) !void {
        const code = buttonCode(button);
        // Releases must still work after a display is removed or rearranged.
        const cursor_event = CGEventCreate(null) orelse return error.Internal;
        defer CFRelease(cursor_event);
        const point = CGEventGetLocation(cursor_event);
        const kind: u32 = switch (button) {
            .left => if (down) 1 else 2,
            .right => if (down) 3 else 4,
            else => if (down) 25 else 26,
        };
        if (down) try self.journal.record(.button_down, code);
        const event = CGEventCreateMouseEvent(null, kind, point, code) orelse return error.Internal;
        CGEventSetIntegerValueField(event, 1, count);
        try self.post(event);
        if (!down) try self.journal.record(.button_up, code);
    }
    fn move(self: *Backend, at: protocol.Point) !void {
        var kind: u32 = 5;
        var button: u32 = 0;
        for (self.journal.state.buttons[0..5], 0..) |held, index| if (held) {
            button = @intCast(index);
            kind = switch (index) {
                0 => 6,
                1 => 7,
                else => 27,
            };
            break;
        };
        try self.post(CGEventCreateMouseEvent(null, kind, try quartzPoint(at), button));
    }
    fn safePoint(_: *Backend, control: *const Control) !void {
        try control.check();
    }
    fn sleep(self: *Backend, control: *const Control, milliseconds: u32) !void {
        var remaining = milliseconds;
        while (remaining > 0) {
            try self.safePoint(control);
            const step = @min(remaining, 10);
            try control.sleep(step);
            remaining -= step;
        }
        try self.safePoint(control);
    }
    pub fn releaseAll(self: *Backend) !void {
        var failure: ?anyerror = null;
        for (self.journal.state.keys[0..128], 0..) |held, code| if (held) {
            self.keyUp(@intCast(code)) catch |err| {
                failure = err;
            };
        };
        for (self.journal.state.buttons[0..5], 0..) |held, code| if (held) {
            self.mouse(buttonFromCode(@intCast(code)), false, 1) catch |err| {
                failure = err;
            };
        };
        if (failure) |err| return err;
        try self.journal.clearIfIdle();
    }
    fn modifierCode(value: protocol.Modifier) u8 {
        return switch (value) {
            .shift => 56,
            .ctrl => 59,
            .alt => 58,
            .super => 55,
        };
    }
    fn modifiers(self: *Backend, values: []const protocol.Modifier) !void {
        for (values) |value| try self.keyDown(modifierCode(value));
    }
    fn chord(self: *Backend, names: []const []const u8, hold_ms: u32, control: *const Control) !void {
        if (names.len == 0 or names.len > 16) return error.BadRequest;
        var codes: [17]u8 = undefined;
        var count: usize = 0;
        var needs_shift = false;
        for (names) |name| needs_shift = needs_shift or shiftedKey(name);
        if (needs_shift) {
            codes[0] = 56;
            count = 1;
        }
        for (names) |name| {
            codes[count] = keyCode(name) orelse return error.BadRequest;
            count += 1;
        }
        for (codes[0..count]) |code| {
            try self.safePoint(control);
            try self.keyDown(code);
        }
        try self.sleep(control, hold_ms);
        var i = count;
        while (i != 0) {
            i -= 1;
            try self.keyUp(codes[i]);
        }
    }
    fn act(self: *Backend, action: protocol.Action, control: *const Control) !protocol.Result {
        if (action == .cursor) return .{ .cursor = try self.cursor() };
        if (action == .element) return self.elementAction(action.element, control);
        // Only a Windows virtual desktop session can launch applications.
        if (action == .launch) return error.Unsupported;
        if (action == .mouse_up) {
            try self.mouse(action.mouse_up.button, false, 1);
            return .{ .done = .{ .window = action.mouse_up.window } };
        }
        if (!AXIsProcessTrustedWithOptions(null)) return error.PermissionDenied;
        errdefer if (action != .move) self.releaseAll() catch {};
        self.target = switch (action) {
            .focus => |v| v.window,
            .click => |v| v.window,
            .move => |v| v.window,
            .drag => |v| v.window,
            .mouse_down => |v| v.window,
            .mouse_up => |v| v.window,
            .scroll => |v| v.window,
            .type => |v| v.window,
            .key => |v| v.window,
            .hold_key => |v| v.window,
            else => null,
        };
        defer self.target = null;
        switch (action) {
            .focus => |args| try self.focus(args.window, control),
            .wait => |args| try self.sleep(control, args.ms),
            .click => |args| {
                if (args.count == 0 or args.count > 3) return error.BadRequest;
                self.target = try self.pointerTarget(args.at, args.window, control);
                try self.modifiers(args.modifiers);
                defer self.releaseModifiers(args.modifiers);
                try self.move(args.at);
                for (0..args.count) |index| {
                    try self.safePoint(control);
                    _ = try self.checkPoint(args.at, self.target);
                    try self.mouse(args.button, true, @intCast(index + 1));
                    try self.mouse(args.button, false, @intCast(index + 1));
                }
            },
            .move => |args| {
                self.target = try self.pointerTarget(args.at, args.window, control);
                var modifier_buffer: [4]protocol.Modifier = undefined;
                const added = newMoveModifiers(&self.journal.state.keys, args.modifiers, &modifier_buffer);
                defer {
                    var i = added.len;
                    while (i > 0) {
                        i -= 1;
                        const code = modifierCode(added[i]);
                        if (self.journal.state.keys[code]) self.keyUp(code) catch {};
                    }
                }
                try self.modifiers(added);
                try self.move(args.at);
            },
            .mouse_down => |args| {
                self.target = try self.pointerTarget(try self.cursor(), args.window, control);
                try self.mouse(args.button, true, 1);
            },
            .mouse_up => |args| try self.mouse(args.button, false, 1),
            .drag => |args| {
                if (args.path.len < 2 or args.path.len > protocol.max_drag_points) return error.BadRequest;
                self.target = try self.pointerTarget(args.path[0], args.window, control);
                try self.modifiers(args.modifiers);
                defer self.releaseModifiers(args.modifiers);
                try self.move(args.path[0]);
                try self.mouse(args.button, true, 1);
                for (args.path[1..]) |point| {
                    try self.safePoint(control);
                    _ = try self.checkPoint(point, self.target);
                    try self.move(point);
                    try self.sleep(control, 20);
                }
                try self.mouse(args.button, false, 1);
            },
            .scroll => |args| {
                self.target = try self.pointerTarget(args.at, args.window, control);
                try self.modifiers(args.modifiers);
                defer self.releaseModifiers(args.modifiers);
                try self.move(args.at);
                // Quartz line units are wheel clicks, opposite protocol signs.
                if (args.dx == std.math.minInt(i32) or args.dy == std.math.minInt(i32)) return error.BadRequest;
                try self.post(CGEventCreateScrollWheelEvent2(null, 1, 2, -args.dy, -args.dx, 0));
            },
            .type => |args| {
                const id = args.window orelse return error.FocusFailed;
                try self.focus(id, control);
                var utf8 = (try std.unicode.Utf8View.init(args.text)).iterator();
                while (utf8.nextCodepoint()) |cp| {
                    try self.safePoint(control);
                    try self.keyboardTarget();
                    if (cp == '\n' or cp == '\r' or cp == '\t') {
                        const code: u8 = if (cp == '\t') 48 else 36;
                        try self.keyDown(code);
                        try self.keyUp(code);
                        continue;
                    }
                    var units: [2]u16 = undefined;
                    const length: usize = if (cp <= 0xffff) blk: {
                        units[0] = @intCast(cp);
                        break :blk 1;
                    } else blk: {
                        const offset = @as(u32, cp) - 0x10000;
                        units = .{ @intCast(0xd800 + (offset >> 10)), @intCast(0xdc00 + (offset & 0x3ff)) };
                        break :blk 2;
                    };
                    for ([_]bool{ true, false }) |down| {
                        if (down) try self.journal.record(.key_down, 0);
                        try self.keyboardTarget();
                        const event = CGEventCreateKeyboardEvent(null, 0, down) orelse return error.Internal;
                        CGEventKeyboardSetUnicodeString(event, length, &units);
                        try self.post(event);
                        if (!down) try self.journal.record(.key_up, 0);
                    }
                }
            },
            .key => |args| {
                const id = args.window orelse return error.FocusFailed;
                try self.focus(id, control);
                if (args.repeat == 0 or args.repeat > 100) return error.BadRequest;
                for (0..args.repeat) |_| try self.chord(args.keys, 0, control);
            },
            .hold_key => |args| {
                const id = args.window orelse return error.FocusFailed;
                try self.focus(id, control);
                try self.chord(args.keys, args.ms, control);
            },
            .element, .cursor, .launch => unreachable,
        }
        try self.safePoint(control);
        return .{ .done = .{ .window = self.target } };
    }
    fn newMoveModifiers(keys: []const bool, requested: []const protocol.Modifier, buffer: *[4]protocol.Modifier) []const protocol.Modifier {
        var count: usize = 0;
        for ([_]protocol.Modifier{ .shift, .ctrl, .alt, .super }, [_][2]u8{ .{ 56, 60 }, .{ 59, 62 }, .{ 58, 61 }, .{ 55, 54 } }) |modifier, codes| {
            if (!keys[codes[0]] and !keys[codes[1]] and std.mem.findScalar(protocol.Modifier, requested, modifier) != null) {
                buffer[count] = modifier;
                count += 1;
            }
        }
        return buffer[0..count];
    }
    fn releaseModifiers(self: *Backend, values: []const protocol.Modifier) void {
        var i = values.len;
        while (i > 0) {
            i -= 1;
            self.keyUp(modifierCode(values[i])) catch {};
        }
    }
    /// Return caller-owned, masked RGB8 pixels without encoding.
    pub fn sample(self: *Backend, alloc: Allocator, args: protocol.Capture, control: *const Control) !image.Image {
        const captured = try self.capturePixels(alloc, args, control);
        if (@max(captured.rgb.width, captured.rgb.height) <= args.max_long_edge and @as(u64, captured.rgb.width) * captured.rgb.height <= args.max_pixels) return captured.rgb;
        defer alloc.free(captured.rgb.pixels);
        return image.resize(alloc, captured.rgb.pixels, captured.rgb.width, captured.rgb.height, args.max_long_edge, args.max_pixels);
    }

    /// Allocate an OCR-only scene id from the same counter as accessibility trees.
    pub fn nextSnapshot(self: *Backend) !u32 {
        if (self.snapshots.next_id == std.math.maxInt(u32)) return error.Internal;
        self.snapshots.next_id += 1;
        return self.snapshots.next_id;
    }

    fn capture(self: *Backend, alloc: Allocator, args: protocol.Capture, control: *const Control) !protocol.Image {
        const captured = try self.capturePixels(alloc, args, control);
        defer alloc.free(captured.rgb.pixels);
        const source = captured.source;
        var long_edge = args.max_long_edge;
        var max_pixels = args.max_pixels;
        while (true) {
            try control.check();
            const resized = try image.resize(alloc, captured.rgb.pixels, source.width, source.height, long_edge, max_pixels);
            defer alloc.free(resized.pixels);
            var format = args.format;
            var encoded = if (format == .jpeg) try encodeJpeg(alloc, resized) else try image.encodePng(alloc, resized.pixels, resized.width, resized.height);
            defer alloc.free(encoded);
            if (format == .png and encoded.len > image_limit) {
                const jpeg = try encodeJpeg(alloc, resized);
                alloc.free(encoded);
                encoded = jpeg;
                format = .jpeg;
            }
            try control.check();
            if (encoded.len <= image_limit) {
                const b64 = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(encoded.len));
                _ = std.base64.standard.Encoder.encode(b64, encoded);
                return .{ .format = format, .data = b64, .width = resized.width, .height = resized.height, .source = source };
            }
            if (resized.width == 1 and resized.height == 1) return error.Internal;
            long_edge = @max(1, @max(resized.width, resized.height) * 3 / 4);
            max_pixels = @max(1, @as(u32, @intCast(@as(u64, resized.width) * resized.height * 9 / 16)));
        }
    }

    fn capturePixels(self: *Backend, alloc: Allocator, args: protocol.Capture, control: *const Control) !struct { rgb: image.Image, source: protocol.Rect } {
        try control.check();
        const pool = objc_autoreleasePoolPush();
        defer objc_autoreleasePoolPop(pool);
        if (!CGPreflightScreenCaptureAccess()) return error.PermissionDenied;
        if (args.max_long_edge == 0 or args.max_pixels == 0) return error.BadRequest;
        var buffer: [32]Display = undefined;
        const screens = try displays(&buffer);
        const id = args.display orelse CGMainDisplayID();
        const screen = for (screens) |candidate| {
            if (candidate.id == id) break candidate;
        } else return error.NoDisplay;
        const source = args.region orelse screen.frame;
        if (source.width == 0 or source.height == 0 or !screen.frame.contains(.{ .x = source.x, .y = source.y }) or @as(i64, source.x) + source.width > @as(i64, screen.frame.x) + screen.frame.width or @as(i64, source.y) + source.height > @as(i64, screen.frame.y) + screen.frame.height) return error.OutOfBounds;
        const content_state = try Completion.create(self.alloc);
        defer content_state.release();
        var content_block = makeBlock(content_state);
        send(void, @TypeOf(.{ false, true, &content_block }), objc_getClass("SCShareableContent"), "getShareableContentExcludingDesktopWindows:onScreenWindowsOnly:completionHandler:", .{ false, true, &content_block });
        const content = try content_state.wait(control);
        const native_displays = msg(Object, content, "displays");
        var native_display: Object = null;
        var index: usize = 0;
        while (index < msg(usize, native_displays, "count")) : (index += 1) {
            const candidate = send(Object, @TypeOf(.{index}), native_displays, "objectAtIndex:", .{index});
            if (msg(u32, candidate, "displayID") == id) {
                native_display = candidate;
                break;
            }
        }
        if (native_display == null) return error.NoDisplay;
        const excluded = msg(Object, objc_getClass("NSMutableArray"), "array");
        const native_windows = msg(Object, content, "windows");
        index = 0;
        while (index < msg(usize, native_windows, "count")) : (index += 1) {
            const window = send(Object, @TypeOf(.{index}), native_windows, "objectAtIndex:", .{index});
            const app = msg(Object, window, "owningApplication");
            const pid = msg(i32, app, "processID");
            if (pid > 0 and self.protected(@intCast(pid))) send(void, @TypeOf(.{window}), excluded, "addObject:", .{window});
        }
        const filter = send(Object, @TypeOf(.{ native_display, excluded }), msg(Object, objc_getClass("SCContentFilter"), "alloc"), "initWithDisplay:excludingWindows:", .{ native_display, excluded }) orelse return error.Internal;
        defer CFRelease(filter);
        const config = msg(Object, objc_getClass("SCStreamConfiguration"), "new") orelse return error.Internal;
        defer CFRelease(config);
        send(void, @TypeOf(.{@as(usize, source.width)}), config, "setWidth:", .{@as(usize, source.width)});
        send(void, @TypeOf(.{@as(usize, source.height)}), config, "setHeight:", .{@as(usize, source.height)});
        const region: Rect = .{ .origin = .{ .x = @as(f64, @floatFromInt(@as(i64, source.x) - screen.frame.x)) / screen.scale, .y = @as(f64, @floatFromInt(@as(i64, source.y) - screen.frame.y)) / screen.scale }, .size = .{ .width = @as(f64, @floatFromInt(source.width)) / screen.scale, .height = @as(f64, @floatFromInt(source.height)) / screen.scale } };
        send(void, @TypeOf(.{region}), config, "setSourceRect:", .{region});
        send(void, @TypeOf(.{false}), config, "setShowsCursor:", .{false});
        const state = try Completion.create(self.alloc);
        defer state.release();
        var capture_block = makeBlock(state);
        send(void, @TypeOf(.{ filter, config, &capture_block }), objc_getClass("SCScreenshotManager"), "captureImageWithFilter:configuration:completionHandler:", .{ filter, config, &capture_block });
        const cg_image = try state.wait(control);
        const width = CGImageGetWidth(cg_image);
        const height = CGImageGetHeight(cg_image);
        if (width != source.width or height != source.height) return error.Internal;
        const bytes = std.math.mul(usize, std.math.mul(usize, width, height) catch return error.OutOfMemory, 4) catch return error.OutOfMemory;
        const rgba = try alloc.alloc(u8, bytes);
        defer alloc.free(rgba);
        const space = CGColorSpaceCreateDeviceRGB() orelse return error.Internal;
        defer CFRelease(space);
        const context = CGBitmapContextCreate(rgba.ptr, width, height, 8, width * 4, space, 0x4001) orelse return error.Internal;
        defer CFRelease(context);
        CGContextTranslateCTM(context, 0, @floatFromInt(height));
        CGContextScaleCTM(context, 1, -1);
        CGContextDrawImage(context, .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(width), .height = @floatFromInt(height) } }, cg_image);
        const rgb = try alloc.alloc(u8, width * height * 3);
        errdefer alloc.free(rgb);
        for (0..width * height) |pixel| @memcpy(rgb[pixel * 3 ..][0..3], rgba[pixel * 4 ..][0..3]);
        // Recheck current protected bounds after capture, covering windows that
        // moved since SCShareableContent was enumerated.
        const current_windows = try self.windows(alloc, false);
        defer freeWindows(alloc, current_windows);
        for (current_windows) |window| if (window.protected) paintOut(rgb, source, window.frame);
        try control.check();
        return .{ .rgb = .{ .pixels = rgb, .width = source.width, .height = source.height }, .source = source };
    }
};
fn focusedWindow() u64 {
    const system = AXUIElementCreateSystemWide() orelse return 0;
    defer CFRelease(system);
    const app = attribute(system, "AXFocusedApplication") orelse return 0;
    defer CFRelease(app);
    const window = attribute(app, "AXFocusedWindow") orelse return 0;
    defer CFRelease(window);
    var id: u32 = 0;
    return if (_AXUIElementGetWindow(window, &id) == 0) id else 0;
}
fn logicalContains(rect: Rect, point: Point) bool {
    return point.x >= rect.origin.x and point.y >= rect.origin.y and point.x < rect.origin.x + rect.size.width and point.y < rect.origin.y + rect.size.height;
}
fn buttonCode(button: protocol.Button) u8 {
    return switch (button) {
        .left => 0,
        .right => 1,
        .middle => 2,
        .back => 3,
        .forward => 4,
    };
}
fn buttonFromCode(code: u8) protocol.Button {
    return switch (code) {
        0 => .left,
        1 => .right,
        2 => .middle,
        3 => .back,
        else => .forward,
    };
}
fn freeWindows(alloc: Allocator, windows_list: []const protocol.Window) void {
    for (windows_list) |window| {
        alloc.free(window.app);
        alloc.free(window.title);
    }
    alloc.free(windows_list);
}
fn paintOut(pixels: []u8, source: protocol.Rect, protected_rect: protocol.Rect) void {
    const left = @max(@as(i64, source.x), protected_rect.x);
    const top = @max(@as(i64, source.y), protected_rect.y);
    const right = @min(@as(i64, source.x) + source.width, @as(i64, protected_rect.x) + protected_rect.width);
    const bottom = @min(@as(i64, source.y) + source.height, @as(i64, protected_rect.y) + protected_rect.height);
    if (left >= right or top >= bottom) return;
    var row = top;
    while (row < bottom) : (row += 1) {
        const offset: usize = @intCast(((row - source.y) * source.width + left - source.x) * 3);
        @memset(pixels[offset..][0..@intCast((right - left) * 3)], 0);
    }
}
fn encodeJpeg(alloc: Allocator, source: image.Image) ![]u8 {
    const rgba = try alloc.alloc(u8, @as(usize, source.width) * source.height * 4);
    defer alloc.free(rgba);
    for (0..@as(usize, source.width) * source.height) |pixel| {
        @memcpy(rgba[pixel * 4 ..][0..3], source.pixels[pixel * 3 ..][0..3]);
        rgba[pixel * 4 + 3] = 255;
    }
    const space = CGColorSpaceCreateDeviceRGB() orelse return error.Internal;
    defer CFRelease(space);
    const context = CGBitmapContextCreate(rgba.ptr, source.width, source.height, 8, @as(usize, source.width) * 4, space, 0x4001) orelse return error.Internal;
    defer CFRelease(context);
    const cg_image = CGBitmapContextCreateImage(context) orelse return error.Internal;
    defer CFRelease(cg_image);
    const data = CFDataCreateMutable(null, 0) orelse return error.Internal;
    defer CFRelease(data);
    const uti = key("public.jpeg");
    defer CFRelease(uti);
    const destination = CGImageDestinationCreateWithData(data, uti, 1, null) orelse return error.Internal;
    defer CFRelease(destination);
    const quality: f64 = 0.9;
    const quality_ref = CFNumberCreate(null, 6, &quality) orelse return error.OutOfMemory;
    defer CFRelease(quality_ref);
    const properties = msg(Object, objc_getClass("NSMutableDictionary"), "dictionary") orelse return error.Internal;
    send(void, @TypeOf(.{ quality_ref, kCGImageDestinationLossyCompressionQuality }), properties, "setObject:forKey:", .{ quality_ref, kCGImageDestinationLossyCompressionQuality });
    CGImageDestinationAddImage(destination, cg_image, properties);
    if (!CGImageDestinationFinalize(destination)) return error.Internal;
    return alloc.dupe(u8, CFDataGetBytePtr(data)[0..@intCast(CFDataGetLength(data))]);
}

fn keyCode(name: []const u8) ?u8 {
    if (std.ascii.eqlIgnoreCase(name, "plus")) return 24;
    if (name.len == 1) {
        const shifted = "~!@#$%^&*()_+{}|:\"<>?";
        // Keep the physical US virtual-key table separate from text entry,
        // which always uses Unicode and is independent of keyboard layout.
        const bases = "`1234567890-=[]\\;',./";
        if (std.mem.findScalar(u8, shifted, name[0])) |index| return keyCode(bases[index .. index + 1]);
    }
    const entries = .{
        .{ "ctrl_l", 59 },     .{ "ctrl_r", 62 },      .{ "windows", 55 },   .{ "bs", 51 },         .{ "ins", 114 },       .{ "pgup", 116 },    .{ "prior", 116 },   .{ "pgdn", 121 },       .{ "next", 121 },
        .{ "a", 0 },           .{ "s", 1 },            .{ "d", 2 },          .{ "f", 3 },           .{ "h", 4 },           .{ "g", 5 },         .{ "z", 6 },         .{ "x", 7 },            .{ "c", 8 },
        .{ "v", 9 },           .{ "b", 11 },           .{ "q", 12 },         .{ "w", 13 },          .{ "e", 14 },          .{ "r", 15 },        .{ "y", 16 },        .{ "t", 17 },           .{ "1", 18 },
        .{ "2", 19 },          .{ "3", 20 },           .{ "4", 21 },         .{ "6", 22 },          .{ "5", 23 },          .{ "=", 24 },        .{ "9", 25 },        .{ "7", 26 },           .{ "-", 27 },
        .{ "8", 28 },          .{ "0", 29 },           .{ "]", 30 },         .{ "o", 31 },          .{ "u", 32 },          .{ "[", 33 },        .{ "i", 34 },        .{ "p", 35 },           .{ "l", 37 },
        .{ "j", 38 },          .{ "'", 39 },           .{ "k", 40 },         .{ ";", 41 },          .{ "\\", 42 },         .{ ",", 43 },        .{ "/", 44 },        .{ "n", 45 },           .{ "m", 46 },
        .{ ".", 47 },          .{ "`", 50 },           .{ "return", 36 },    .{ "enter", 36 },      .{ "tab", 48 },        .{ "space", 49 },    .{ "spacebar", 49 }, .{ " ", 49 },           .{ "backspace", 51 },
        .{ "back_space", 51 }, .{ "escape", 53 },      .{ "esc", 53 },       .{ "cmd", 55 },        .{ "command", 55 },    .{ "super", 55 },    .{ "meta", 55 },     .{ "win", 55 },         .{ "super_l", 55 },
        .{ "super_r", 54 },    .{ "shift", 56 },       .{ "shift_l", 56 },   .{ "shift_r", 60 },    .{ "alt", 58 },        .{ "option", 58 },   .{ "alt_l", 58 },    .{ "alt_r", 61 },       .{ "ctrl", 59 },
        .{ "control", 59 },    .{ "control_l", 59 },   .{ "control_r", 62 }, .{ "capslock", 57 },   .{ "caps_lock", 57 },  .{ "f1", 122 },      .{ "f2", 120 },      .{ "f3", 99 },          .{ "f4", 118 },
        .{ "f5", 96 },         .{ "f6", 97 },          .{ "f7", 98 },        .{ "f8", 100 },        .{ "f9", 101 },        .{ "f10", 109 },     .{ "f11", 103 },     .{ "f12", 111 },        .{ "f13", 105 },
        .{ "f14", 107 },       .{ "f15", 113 },        .{ "f16", 106 },      .{ "f17", 64 },        .{ "f18", 79 },        .{ "f19", 80 },      .{ "f20", 90 },      .{ "home", 115 },       .{ "end", 119 },
        .{ "pageup", 116 },    .{ "page_up", 116 },    .{ "pagedown", 121 }, .{ "page_down", 121 }, .{ "delete", 117 },    .{ "del", 117 },     .{ "insert", 114 },  .{ "left", 123 },       .{ "arrowleft", 123 },
        .{ "right", 124 },     .{ "arrowright", 124 }, .{ "down", 125 },     .{ "arrowdown", 125 }, .{ "up", 126 },        .{ "arrowup", 126 }, .{ "minus", 27 },    .{ "equal", 24 },       .{ "comma", 43 },
        .{ "period", 47 },     .{ "slash", 44 },       .{ "backslash", 42 }, .{ "semicolon", 41 },  .{ "apostrophe", 39 }, .{ "quote", 39 },    .{ "grave", 50 },    .{ "bracketleft", 33 }, .{ "bracketright", 30 },
    };
    inline for (entries) |entry| if (std.ascii.eqlIgnoreCase(name, entry[0])) return entry[1];
    return null;
}

fn shiftedKey(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "plus") or (name.len == 1 and (std.ascii.isUpper(name[0]) or std.mem.findScalar(u8, "~!@#$%^&*()_+{}|:\"<>?", name[0]) != null));
}

test "macos mixed DPI origins preserve left above negative and single arrangements" {
    var screens = [_]Display{
        .{ .id = 1, .logical = .{ .origin = .{ .x = -1440, .y = 0 }, .size = .{ .width = 1440, .height = 900 } }, .frame = .{ .x = 0, .y = 0, .width = 2880, .height = 1800 }, .scale = 2 },
        .{ .id = 2, .logical = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 1920, .height = 1080 } }, .frame = .{ .x = 0, .y = 0, .width = 1920, .height = 1080 }, .scale = 1 },
        .{ .id = 3, .logical = .{ .origin = .{ .x = 0, .y = -1080 }, .size = .{ .width = 1920, .height = 1080 } }, .frame = .{ .x = 0, .y = 0, .width = 1920, .height = 1080 }, .scale = 1 },
    };
    mapDisplayOrigins(&screens);
    try std.testing.expectEqual(@as(i32, -2880), screens[0].frame.x);
    try std.testing.expectEqual(@as(i32, 0), screens[1].frame.x);
    try std.testing.expectEqual(@as(i32, -2160), screens[2].frame.y);
    try std.testing.expect(!screens[2].frame.contains(.{ .x = 0, .y = -500 }));
    try std.testing.expectEqual(Point{ .x = 100, .y = -980 }, screens[2].point(.{ .x = 100, .y = -2060 }));
    var single = [_]Display{screens[1]};
    mapDisplayOrigins(&single);
    try std.testing.expectEqual(Point{ .x = 500, .y = 700 }, single[0].point(.{ .x = 500, .y = 700 }));
}
const FixtureDictionary = struct {
    value: std.json.Value,
    fn get(self: FixtureDictionary, name: []const u8) ?std.json.Value {
        return if (self.value == .object) self.value.object.get(name) else null;
    }
    fn integer(self: FixtureDictionary, name: [:0]const u8) ?i64 {
        const value = self.get(name) orelse return null;
        return if (value == .integer) value.integer else null;
    }
    fn boolean(self: FixtureDictionary, name: [:0]const u8) bool {
        const value = self.get(name) orelse return false;
        return value == .bool and value.bool;
    }
    fn rect(self: FixtureDictionary, name: [:0]const u8) ?Rect {
        const bounds: FixtureDictionary = .{ .value = self.get(name) orelse return null };
        return .{ .origin = .{ .x = @floatFromInt(bounds.integer("X") orelse return null), .y = @floatFromInt(bounds.integer("Y") orelse return null) }, .size = .{ .width = @floatFromInt(bounds.integer("Width") orelse return null), .height = @floatFromInt(bounds.integer("Height") orelse return null) } };
    }
};
test "macos CGWindow dictionary fixtures reject malformed and nonwindow records" {
    const display: Display = .{ .id = 1, .logical = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 100, .height = 100 } }, .frame = .{ .x = 0, .y = 0, .width = 200, .height = 200 }, .scale = 2 };
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"kCGWindowNumber":42,"kCGWindowOwnerPID":1234,"kCGWindowLayer":0,"kCGWindowBounds":{"X":10,"Y":20,"Width":30,"Height":40},"kCGWindowIsOnscreen":false}
    , .{});
    defer parsed.deinit();
    const fixture = windowFields(FixtureDictionary{ .value = parsed.value });
    const window = decodeWindow(fixture, display).?;
    try std.testing.expectEqual(@as(u64, 42), window.id);
    try std.testing.expectEqual(@as(?u32, 1234), window.pid);
    try std.testing.expect(window.minimized);
    try std.testing.expectEqual(protocol.Rect{ .x = 20, .y = 40, .width = 60, .height = 80 }, window.frame);
    var invalid = fixture;
    invalid.id = null;
    try std.testing.expect(decodeWindow(invalid, display) == null);
    invalid = fixture;
    invalid.layer = 2;
    try std.testing.expect(decodeWindow(invalid, display) == null);
    invalid = fixture;
    invalid.pid = -1;
    try std.testing.expect(decodeWindow(invalid, display) == null);
    invalid = fixture;
    invalid.bounds = null;
    try std.testing.expect(decodeWindow(invalid, display) == null);
}

test "macos accessibility frames share mixed DPI window coordinates" {
    var screens = [_]Display{
        .{ .id = 1, .logical = .{ .origin = .{ .x = -100, .y = -100 }, .size = .{ .width = 100, .height = 100 } }, .frame = .{ .x = 0, .y = 0, .width = 200, .height = 200 }, .scale = 2 },
        .{ .id = 2, .logical = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 100, .height = 100 } }, .frame = .{ .x = 0, .y = 0, .width = 100, .height = 100 }, .scale = 1 },
    };
    mapDisplayOrigins(&screens);
    try std.testing.expectEqual(protocol.Rect{ .x = -180, .y = -159, .width = 21, .height = 11 }, axFrame(&screens, .{ .origin = .{ .x = -89.75, .y = -79.25 }, .size = .{ .width = 10.25, .height = 5.25 } }).?);
    try std.testing.expectEqual(protocol.Rect{ .x = 10, .y = 20, .width = 11, .height = 6 }, axFrame(&screens, .{ .origin = .{ .x = 10.25, .y = 20.75 }, .size = .{ .width = 10.25, .height = 5.25 } }).?);
    try std.testing.expect(axFrame(&screens, .{ .origin = .{ .x = 500, .y = 500 }, .size = .{ .width = 1, .height = 1 } }) == null);
}

const AxReleaseFixture = struct {
    released: usize = 0,
    fn release(object: Object) void {
        const self: *AxReleaseFixture = @ptrCast(@alignCast(object.?));
        self.released += 1;
    }
};
test "macos accessibility snapshot replacement eviction and teardown release handles" {
    var snapshots: AxSnapshots = .{};
    var fixture: AxReleaseFixture = .{};
    const alloc = std.testing.allocator;
    for (1..34) |id| {
        const elements = try alloc.alloc(Object, 1);
        elements[0] = &fixture;
        snapshots.insert(alloc, .{ .id = @intCast(id), .window = id, .pid = 1, .elements = elements }, AxReleaseFixture.release);
    }
    try std.testing.expect(snapshots.get(1) == null);
    try std.testing.expect(snapshots.get(33) != null);
    try std.testing.expectEqual(@as(usize, 1), fixture.released);
    const replacement = try alloc.alloc(Object, 1);
    replacement[0] = &fixture;
    snapshots.insert(alloc, .{ .id = 34, .window = 33, .pid = 1, .elements = replacement }, AxReleaseFixture.release);
    try std.testing.expect(snapshots.get(33) == null);
    try std.testing.expect(snapshots.get(34) != null);
    try std.testing.expectEqual(@as(usize, 2), fixture.released);
    snapshots.invalidate(alloc, 33, AxReleaseFixture.release);
    try std.testing.expect(snapshots.get(34) == null);
    try std.testing.expectEqual(@as(usize, 3), fixture.released);
    for (0..snapshots.entries.len) |slot| snapshots.remove(alloc, slot, AxReleaseFixture.release);
    try std.testing.expectEqual(@as(usize, 34), fixture.released);
}

test "macos accessibility query retains ancestors and original element indices" {
    const nodes = [_]protocol.Node{
        .{ .index = 0, .parent = null, .depth = 0, .role = "window" },
        .{ .index = 1, .parent = 0, .depth = 1, .role = "group" },
        .{ .index = 2, .parent = 1, .depth = 2, .role = "button", .name = "Save" },
        .{ .index = 3, .parent = 0, .depth = 1, .role = "text_field", .value = "needle" },
    };
    const filtered = try axFilter(std.testing.allocator, &nodes, "SAVE");
    defer std.testing.allocator.free(filtered);
    try std.testing.expectEqual(@as(usize, 3), filtered.len);
    try std.testing.expectEqual(@as(u32, 2), filtered[2].index);
    const value = try axFilter(std.testing.allocator, &nodes, "NEEDLE");
    defer std.testing.allocator.free(value);
    try std.testing.expectEqual(@as(usize, 2), value.len);
    try std.testing.expectEqual(@as(u32, 3), value[1].index);
}

test "macos accessibility move modifiers preserve mouse drag and previously held keys" {
    var journal: Journal = .{ .io = std.testing.io };
    // mouse_down followed by an already-held right-control key.
    try journal.record(.button_down, 0);
    try journal.record(.key_down, 62);
    var buffer: [4]protocol.Modifier = undefined;
    const added = Backend.newMoveModifiers(&journal.state.keys, &.{ .ctrl, .shift, .shift }, &buffer);
    try std.testing.expectEqualSlices(protocol.Modifier, &.{.shift}, added);
    for (added) |modifier| try journal.record(.key_down, Backend.modifierCode(modifier));
    // A move is still a drag while these temporary modifiers are active.
    try std.testing.expect(journal.state.buttons[0]);
    try std.testing.expect(journal.state.keys[56]);
    try std.testing.expect(journal.state.keys[62]);
    for (added) |modifier| try journal.record(.key_up, Backend.modifierCode(modifier));
    try std.testing.expect(journal.state.buttons[0]);
    try std.testing.expect(journal.state.keys[62]);
    try std.testing.expect(!journal.state.keys[56]);
    try std.testing.expectEqual(@as(usize, 0), Backend.newMoveModifiers(&journal.state.keys, &.{}, &buffer).len);
    try std.testing.expect(journal.state.buttons[0]);
    // Only the explicit mouse_up ends the drag.
    try journal.record(.button_up, 0);
    try std.testing.expect(!journal.state.buttons[0]);
    try std.testing.expect(journal.state.keys[62]);
}

test "macos accessibility locate reads moved frame and rejects invisible elements" {
    const screens = [_]Display{.{ .id = 1, .logical = .{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = 200, .height = 100 } }, .frame = .{ .x = 0, .y = 0, .width = 400, .height = 200 }, .scale = 2 }};
    const old: Rect = .{ .origin = .{ .x = 10, .y = 10 }, .size = .{ .width = 20, .height = 10 } };
    const moved: Rect = .{ .origin = .{ .x = 100, .y = 50 }, .size = old.size };
    try std.testing.expectEqual(protocol.Rect{ .x = 20, .y = 20, .width = 40, .height = 20 }, try axVisibleFrame(&screens, old));
    try std.testing.expectEqual(protocol.Rect{ .x = 200, .y = 100, .width = 40, .height = 20 }, try axVisibleFrame(&screens, moved));
    try std.testing.expectError(error.ElementNotVisible, axVisibleFrame(&screens, null));
    try std.testing.expectError(error.ElementNotVisible, axVisibleFrame(&screens, .{ .origin = old.origin, .size = .{ .width = 0, .height = 10 } }));
    try std.testing.expectError(error.ElementNotVisible, axVisibleFrame(&screens, .{ .origin = old.origin, .size = .{ .width = 20, .height = 0 } }));
    try std.testing.expectError(error.ElementNotVisible, axVisibleFrame(&screens, .{ .origin = .{ .x = 300, .y = 0 }, .size = old.size }));
}
