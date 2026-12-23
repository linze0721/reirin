//! Windows 10 1903+ desktop backend. Native declarations deliberately require no SDK.
//! Protocol coordinates and GDI captures are physical virtual-desktop pixels.
const std = @import("std");
const protocol = @import("computer_protocol");
const image = @import("../image.zig");
const Control = @import("../control.zig").Control;
const Journal = @import("../journal.zig").Journal;
const Uia = @import("windows_uia.zig").Automation;
const virtual = @import("windows_virtual.zig");
const preview = @import("windows_preview.zig");
const Allocator = std.mem.Allocator;
const winapi: std.builtin.CallingConvention = .winapi;
const Handle = ?*anyopaque;
const Bool = i32;
const Hresult = i32;
const Point = extern struct { x: i32, y: i32 };
const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const MonitorInfo = extern struct { size: u32 = @sizeOf(MonitorInfo), monitor: Rect = undefined, work: Rect = undefined, flags: u32 = 0 };
const BitmapInfo = extern struct {
    size: u32 = 40,
    width: i32,
    height: i32,
    planes: u16 = 1,
    bit_count: u16 = 32,
    compression: u32 = 0,
    size_image: u32 = 0,
    x_pixels_per_meter: i32 = 0,
    y_pixels_per_meter: i32 = 0,
    colors_used: u32 = 0,
    colors_important: u32 = 0,
};
const MouseInput = extern struct { dx: i32 = 0, dy: i32 = 0, data: u32 = 0, flags: u32, time: u32 = 0, extra: usize = 0 };
const KeyboardInput = extern struct { vk: u16 = 0, scan: u16 = 0, flags: u32 = 0, time: u32 = 0, extra: usize = 0 };
const Input = extern struct { kind: u32, data: extern union { mouse: MouseInput, keyboard: KeyboardInput } };
extern "user32" fn SetProcessDpiAwarenessContext(isize) callconv(winapi) Bool;
extern "user32" fn EnumDisplayMonitors(Handle, ?*const Rect, *const fn (Handle, Handle, *Rect, isize) callconv(winapi) Bool, isize) callconv(winapi) Bool;
extern "user32" fn GetMonitorInfoW(Handle, *MonitorInfo) callconv(winapi) Bool;
extern "shcore" fn GetDpiForMonitor(Handle, i32, *u32, *u32) callconv(winapi) Hresult;
extern "user32" fn GetSystemMetrics(i32) callconv(winapi) i32;
extern "user32" fn EnumWindows(*const fn (Handle, isize) callconv(winapi) Bool, isize) callconv(winapi) Bool;
extern "user32" fn IsWindow(Handle) callconv(winapi) Bool;
extern "user32" fn IsWindowVisible(Handle) callconv(winapi) Bool;
extern "user32" fn IsIconic(Handle) callconv(winapi) Bool;
extern "user32" fn GetWindowRect(Handle, *Rect) callconv(winapi) Bool;
extern "user32" fn GetWindowTextW(Handle, [*]u16, i32) callconv(winapi) i32;
extern "user32" fn GetWindowThreadProcessId(Handle, ?*u32) callconv(winapi) u32;
extern "user32" fn GetForegroundWindow() callconv(winapi) Handle;
extern "user32" fn SetForegroundWindow(Handle) callconv(winapi) Bool;
extern "user32" fn ShowWindow(Handle, i32) callconv(winapi) Bool;
extern "user32" fn AttachThreadInput(u32, u32, Bool) callconv(winapi) Bool;
extern "user32" fn GetAncestor(Handle, u32) callconv(winapi) Handle;
extern "user32" fn WindowFromPoint(Point) callconv(winapi) Handle;
extern "user32" fn GetCursorPos(*Point) callconv(winapi) Bool;
extern "user32" fn SendInput(u32, [*]const Input, i32) callconv(winapi) u32;
extern "user32" fn GetDC(Handle) callconv(winapi) Handle;
extern "user32" fn ReleaseDC(Handle, Handle) callconv(winapi) i32;
extern "gdi32" fn CreateCompatibleDC(Handle) callconv(winapi) Handle;
extern "gdi32" fn DeleteDC(Handle) callconv(winapi) Bool;
extern "gdi32" fn CreateDIBSection(Handle, *const BitmapInfo, u32, *?[*]u8, Handle, u32) callconv(winapi) Handle;
extern "gdi32" fn SelectObject(Handle, Handle) callconv(winapi) Handle;
extern "gdi32" fn DeleteObject(Handle) callconv(winapi) Bool;
extern "gdi32" fn BitBlt(Handle, i32, i32, i32, i32, Handle, i32, i32, u32) callconv(winapi) Bool;
extern "gdi32" fn GdiFlush() callconv(winapi) Bool;
extern "dwmapi" fn DwmGetWindowAttribute(Handle, u32, *anyopaque, u32) callconv(winapi) Hresult;
extern "kernel32" fn GetCurrentProcess() callconv(winapi) Handle;
extern "kernel32" fn GetConsoleWindow() callconv(winapi) Handle;
extern "kernel32" fn GetCurrentThreadId() callconv(winapi) u32;
extern "kernel32" fn OpenProcess(u32, Bool, u32) callconv(winapi) Handle;
extern "kernel32" fn CloseHandle(Handle) callconv(winapi) Bool;
extern "kernel32" fn IsProcessInJob(Handle, Handle, *Bool) callconv(winapi) Bool;
extern "kernel32" fn QueryFullProcessImageNameW(Handle, u32, [*]u16, *u32) callconv(winapi) Bool;
extern "kernel32" fn GlobalLock(Handle) callconv(winapi) ?[*]const u8;
extern "kernel32" fn GlobalUnlock(Handle) callconv(winapi) Bool;
extern "advapi32" fn OpenProcessToken(Handle, u32, *Handle) callconv(winapi) Bool;
extern "advapi32" fn GetTokenInformation(Handle, u32, ?*anyopaque, u32, *u32) callconv(winapi) Bool;
extern "advapi32" fn GetSidSubAuthorityCount(*const anyopaque) callconv(winapi) *const u8;
extern "advapi32" fn GetSidSubAuthority(*const anyopaque, u32) callconv(winapi) *const u32;

pub const Backend = struct {
    alloc: Allocator,
    io: std.Io,
    state_dir: []const u8,
    protected_pids: []const u32 = &.{},
    journal: Journal,
    keyboard_window: Handle = null,
    uia: Uia,
    desktop_mode: protocol.DesktopMode = .real,
    virtual_desktop: ?*virtual.VirtualDesktop = null,
    virtual_preview: ?*preview.Preview = null,
    virtual_profile: ?[]const u8 = null,

    pub fn init(alloc: Allocator, io: std.Io, _: std.process.Environ, journal_path: ?[]const u8) !Backend {
        const path = journal_path orelse return error.MissingJournalPath;
        const state_dir = std.fs.path.dirname(path) orelse return error.InvalidJournalPath;
        _ = SetProcessDpiAwarenessContext(-4); // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2
        var self: Backend = .{ .alloc = alloc, .io = io, .state_dir = state_dir, .journal = .{ .io = io }, .uia = Uia.init(alloc) };
        errdefer self.deinit();
        self.journal = try Journal.open(io, path);
        try restrictPrivate(self.journal.file.?.handle);
        try self.releaseAll();
        return self;
    }

    pub fn deinit(self: *Backend) void {
        // Killing hidden apps first also releases a native capture waiting in
        // their window procedure before preview.stop joins its frame helper.
        if (self.virtual_desktop) |desktop| desktop.terminateApps();
        self.releaseAll() catch {};
        if (self.virtual_preview) |window| window.stop();
        if (self.virtual_desktop) |desktop| desktop.deinit();
        if (self.virtual_profile) |path| self.alloc.free(path);
        self.uia.deinit();
        self.journal.deinit();
        self.alloc.free(self.protected_pids);
        self.* = undefined;
    }

    pub fn hello(self: *Backend, alloc: Allocator, pids: []const u32, desktop: ?protocol.DesktopMode, control: *const Control) !protocol.HelloResult {
        try control.check();
        try self.releaseAll();
        const copied = try self.alloc.dupe(u32, pids);
        self.alloc.free(self.protected_pids);
        self.protected_pids = copied;
        self.desktop_mode = desktop orelse .real;
        if (self.desktop_mode == .virtual) {
            const monitors = try displays(alloc);
            defer alloc.free(monitors);
            var primary: ?protocol.Display = null;
            for (monitors) |monitor| if (monitor.primary) {
                primary = monitor;
                break;
            };
            const display = primary orelse return error.NoDisplay;
            if (self.virtual_profile == null) self.virtual_profile = try std.fs.path.join(self.alloc, &.{ self.state_dir, "virtual-browser-profile" });
            if (self.virtual_desktop == null) self.virtual_desktop = try virtual.VirtualDesktop.init(self.alloc, self.io, display, self.virtual_profile.?);
            const hidden = self.virtual_desktop.?;
            try hidden.beginSession(pids, display, control);
            if (self.virtual_preview == null) self.virtual_preview = try preview.start(self.alloc, self.io, hidden);
            self.virtual_preview.?.show();
            const result_displays = try alloc.alloc(protocol.Display, 1);
            result_displays[0] = display;
            return .{
                .protocol = protocol.version,
                .helper_version = @import("build_options").version,
                .platform = .windows,
                .session = "windows",
                .displays = result_displays,
                .permissions = .{ .screen_capture = .not_required, .input = .not_required, .accessibility = .not_required },
                .capabilities = .{ .tree = true, .element_actions = true, .unicode_text = true, .jpeg = true },
                .desktop = .virtual,
            };
        }
        return .{
            .protocol = protocol.version,
            .helper_version = @import("build_options").version,
            .platform = .windows,
            .session = "windows",
            .displays = try displays(alloc),
            .permissions = .{ .screen_capture = .not_required, .input = .not_required, .accessibility = .not_required },
            .capabilities = blk: {
                const accessibility = try self.uia.available(control);
                break :blk .{ .tree = accessibility, .element_actions = accessibility, .unicode_text = true, .jpeg = true };
            },
        };
    }

    pub fn execute(self: *Backend, alloc: Allocator, op: protocol.Op, control: *const Control) !protocol.Result {
        try control.check();
        if (self.desktop_mode == .virtual and op != .hello) return self.virtual_desktop.?.execute(alloc, op, control);
        return switch (op) {
            .hello => |args| .{ .hello = try self.hello(alloc, args.protected_pids, args.desktop, control) },
            .windows => |args| .{ .windows = try self.windows(alloc, args.all) },
            .capture => |args| blk: {
                try requireInteractiveDesktop();
                break :blk .{ .image = try self.capture(alloc, args, control) };
            },
            .act => |action| blk: {
                if (action != .cursor) try requireInteractiveDesktop();
                break :blk try self.act(action, control);
            },
            .tree => |args| blk: {
                const window = try self.target(args.window);
                break :blk .{ .tree = try self.uia.tree(alloc, args, window, self.protected_pids, control) };
            },
            .release_all, .shutdown => blk: {
                try self.releaseAll();
                break :blk .{ .done = .{} };
            },
            .cancel => .{ .done = .{} },
            .settle, .observe => error.Unsupported,
        };
    }

    pub fn releaseAll(self: *Backend) !void {
        if (self.desktop_mode == .virtual) {
            if (self.virtual_desktop) |desktop| try desktop.releaseAll();
            return;
        }
        var failure: ?anyerror = null;
        for (self.journal.state.keys, 0..) |down, code| if (down) {
            if (code > 255) return error.InvalidJournal;
            self.keyUp(@intCast(code)) catch |err| {
                failure = err;
            };
        };
        for (self.journal.state.buttons, 0..) |down, code| if (down) {
            if (code >= 5) return error.InvalidJournal;
            self.buttonUp(@enumFromInt(code)) catch |err| {
                failure = err;
            };
        };
        if (self.journal.state.unicode) |unit| {
            sendKeyboard(0, unit, 4 | 2) catch |err| {
                failure = err;
            };
            if (failure == null) try self.journal.record(.unicode_up, unit);
        }
        if (failure) |err| return err;
        try self.journal.clearIfIdle();
    }

    fn protected(self: *const Backend, window: Handle) bool {
        var pid: u32 = 0;
        _ = GetWindowThreadProcessId(window, &pid);
        return std.mem.findScalar(u32, self.protected_pids, pid) != null;
    }

    fn target(self: *Backend, id: ?u64) !Handle {
        const window = if (id) |value| windowHandle(value) else GetForegroundWindow();
        if (window == null or IsWindow(window) == 0) return error.NoSuchWindow;
        if (self.protected(window)) return error.ProtectedTarget;
        try checkIntegrity(window);
        return window;
    }

    fn focus(self: *Backend, id: ?u64) !Handle {
        const window = try self.target(id);
        if (IsIconic(window) != 0) _ = ShowWindow(window, 9);
        _ = SetForegroundWindow(window);
        if (!sameRoot(GetForegroundWindow(), window)) {
            const current = GetCurrentThreadId();
            const foreground = GetWindowThreadProcessId(GetForegroundWindow(), null);
            const destination = GetWindowThreadProcessId(window, null);
            const attach_fg = foreground != 0 and foreground != current and AttachThreadInput(current, foreground, 1) != 0;
            defer if (attach_fg) {
                _ = AttachThreadInput(current, foreground, 0);
            };
            const attach_dest = destination != current and destination != foreground and AttachThreadInput(current, destination, 1) != 0;
            defer if (attach_dest) {
                _ = AttachThreadInput(current, destination, 0);
            };
            _ = SetForegroundWindow(window);
        }
        if (!sameRoot(GetForegroundWindow(), window)) return error.FocusFailed;
        return window;
    }

    fn safePoint(self: *Backend, control: *const Control) !void {
        try control.check();
        try self.verifyKeyboard();
    }

    fn verifyKeyboard(self: *Backend) !void {
        if (self.keyboard_window) |window| {
            _ = try self.target(@intFromPtr(window));
            if (!sameRoot(GetForegroundWindow(), window)) return error.FocusFailed;
        }
    }

    fn sleep(self: *Backend, control: *const Control, ms: u32) !void {
        var remaining = ms;
        while (remaining != 0) {
            try self.safePoint(control);
            const step = @min(remaining, 10);
            try control.sleep(step);
            remaining -= step;
        }
        try self.safePoint(control);
    }

    fn pointTarget(self: *Backend, point: protocol.Point, window: Handle) !void {
        if (!virtualDesktop().contains(point)) return error.OutOfBounds;
        if (!(try frame(window)).contains(point)) return error.OutOfBounds;
        const owner = GetAncestor(WindowFromPoint(.{ .x = point.x, .y = point.y }), 2);
        if (owner == null) return error.TargetOccluded;
        if (self.protected(owner)) return error.ProtectedTarget;
        if (!sameRoot(owner, window)) return error.TargetOccluded;
    }

    fn move(self: *Backend, point: protocol.Point, window: Handle, control: *const Control) !void {
        try self.safePoint(control);
        try self.pointTarget(point, window);
        const desk = virtualDesktop();
        const input: Input = .{ .kind = 0, .data = .{ .mouse = .{
            .dx = try normalizeAxis(point.x, desk.x, desk.width),
            .dy = try normalizeAxis(point.y, desk.y, desk.height),
            .flags = 0x8000 | 0x4000 | 1,
        } } };
        try send(&.{input});
    }

    fn keyDown(self: *Backend, vk: u16) !void {
        if (self.journal.state.keys[vk]) return;
        try self.journal.record(.key_down, vk);
        try self.verifyKeyboard();
        try sendKeyboard(vk, 0, extended(vk));
    }
    fn keyUp(self: *Backend, vk: u16) !void {
        try sendKeyboard(vk, 0, extended(vk) | 2);
        try self.journal.record(.key_up, vk);
    }
    fn buttonDown(self: *Backend, button: protocol.Button) !void {
        if (self.journal.state.buttons[@intFromEnum(button)]) return;
        try self.journal.record(.button_down, @intFromEnum(button));
        try self.verifyKeyboard();
        if (self.keyboard_window) |window| try self.pointTarget(try cursor(), window);
        try sendButton(button, false);
    }
    fn buttonUp(self: *Backend, button: protocol.Button) !void {
        try sendButton(button, true);
        try self.journal.record(.button_up, @intFromEnum(button));
    }
    fn modifiers(self: *Backend, mods: []const protocol.Modifier, control: *const Control) !void {
        for (mods) |modifier| {
            try self.safePoint(control);
            try self.keyDown(modifierKey(modifier));
        }
    }
    fn chord(self: *Backend, keys: []const []const u8, control: *const Control) !void {
        if (keys.len == 0 or keys.len > 16) return error.BadRequest;
        var codes: [16]u16 = undefined;
        // Validate the entire chord before pressing its first modifier.
        var shifted = false;
        for (keys, 0..) |key, index| {
            codes[index] = virtualKey(key) orelse return error.BadRequest;
            shifted = shifted or shiftedKey(key);
        }
        if (shifted) {
            try self.safePoint(control);
            try self.keyDown(0x10);
        }
        for (codes[0..keys.len]) |code| {
            try self.safePoint(control);
            try self.keyDown(code);
        }
    }

    fn act(self: *Backend, action: protocol.Action, control: *const Control) !protocol.Result {
        if (action == .launch) return error.Unsupported;
        if (action == .element) {
            const id = try self.uia.window(action.element.snapshot);
            const window = self.target(id) catch |err| return if (err == error.NoSuchWindow) error.NoSuchElement else err;
            const located = try self.uia.act(action.element, window, self.protected_pids, control);
            return .{ .done = .{ .window = id, .frame = located } };
        }
        if (action == .cursor) return .{ .cursor = try cursor() };
        if (action == .mouse_up) {
            try self.buttonUp(action.mouse_up.button);
            return .{ .done = .{ .window = action.mouse_up.window } };
        }
        errdefer if (action != .move) self.releaseAll() catch {};
        if (action == .wait) {
            try self.sleep(control, action.wait.ms);
            return .{ .done = .{} };
        }
        const id: ?u64 = switch (action) {
            .focus => |a| a.window,
            .click => |a| a.window,
            .move => |a| a.window,
            .drag => |a| a.window,
            .mouse_down => |a| a.window,
            .scroll => |a| a.window,
            .type => |a| a.window,
            .key => |a| a.window,
            .hold_key => |a| a.window,
            else => unreachable,
        };
        const window = try self.focus(id);
        self.keyboard_window = window;
        defer self.keyboard_window = null;
        try self.safePoint(control);
        switch (action) {
            .focus => {},
            .move => |a| {
                const added = newMoveModifiers(&self.journal.state.keys, a.modifiers);
                defer for (added) |code| {
                    if (code) |vk| {
                        if (self.journal.state.keys[vk]) self.keyUp(vk) catch {};
                    }
                };
                try self.modifiers(a.modifiers, control);
                try self.move(a.at, window, control);
            },
            .mouse_down => |a| {
                try self.pointTarget(try cursor(), window);
                try self.buttonDown(a.button);
            },
            .click => |a| {
                if (a.count < 1 or a.count > 3) return error.BadRequest;
                defer self.releaseAll() catch {};
                try self.move(a.at, window, control);
                try self.modifiers(a.modifiers, control);
                for (0..a.count) |_| {
                    try self.safePoint(control);
                    try self.pointTarget(a.at, window);
                    try self.buttonDown(a.button);
                    try self.buttonUp(a.button);
                    try self.sleep(control, 40);
                }
            },
            .drag => |a| {
                if (a.path.len < 2 or a.path.len > protocol.max_drag_points) return error.BadRequest;
                defer self.releaseAll() catch {};
                try self.move(a.path[0], window, control);
                try self.modifiers(a.modifiers, control);
                try self.buttonDown(a.button);
                for (a.path[1..]) |point| {
                    try self.move(point, window, control);
                    try self.sleep(control, 20);
                }
            },
            .scroll => |a| {
                defer self.releaseAll() catch {};
                try self.move(a.at, window, control);
                try self.modifiers(a.modifiers, control);
                const dx = std.math.mul(i32, a.dx, 120) catch return error.BadRequest;
                const dy = std.math.mul(i32, a.dy, -120) catch return error.BadRequest;
                try self.safePoint(control);
                try self.pointTarget(a.at, window);
                if (dy != 0) try send(&.{.{ .kind = 0, .data = .{ .mouse = .{ .data = @bitCast(dy), .flags = 0x800 } } }});
                if (dx != 0) try send(&.{.{ .kind = 0, .data = .{ .mouse = .{ .data = @bitCast(dx), .flags = 0x1000 } } }});
            },
            .type => |a| {
                if (a.text.len > protocol.max_text_bytes) return error.BadRequest;
                const units = std.unicode.utf8ToUtf16LeAlloc(self.alloc, a.text) catch return error.BadRequest;
                defer self.alloc.free(units);
                for (units) |unit| {
                    try self.safePoint(control);
                    try self.journal.record(.unicode_down, unit);
                    try self.safePoint(control);
                    try sendKeyboard(0, unit, 4);
                    try sendKeyboard(0, unit, 4 | 2);
                    try self.journal.record(.unicode_up, unit);
                }
            },
            .key => |a| {
                if (a.repeat < 1 or a.repeat > 100) return error.BadRequest;
                defer self.releaseAll() catch {};
                for (0..a.repeat) |_| {
                    try self.chord(a.keys, control);
                    try self.releaseAll();
                }
            },
            .hold_key => |a| {
                if (a.ms > 300_000) return error.BadRequest;
                defer self.releaseAll() catch {};
                try self.chord(a.keys, control);
                try self.sleep(control, a.ms);
            },
            else => unreachable,
        }
        return .{ .done = .{ .window = @intFromPtr(window.?) } };
    }

    fn windows(self: *Backend, alloc: Allocator, all: bool) ![]const protocol.Window {
        return desktopWindows(alloc, all, self.protected_pids, GetForegroundWindow(), null);
    }

    /// Return caller-owned, masked RGB8 pixels without encoding.
    pub fn sample(self: *Backend, alloc: Allocator, args: protocol.Capture, control: *const Control) !image.Image {
        try control.check();
        if (self.desktop_mode == .virtual) return self.virtual_desktop.?.sample(alloc, args, control);
        try requireInteractiveDesktop();
        return (try self.capturePixels(alloc, args, control)).rgb;
    }

    /// Allocate an OCR-only scene id from the same counter as accessibility trees.
    pub fn nextSnapshot(self: *Backend) !u32 {
        if (self.desktop_mode == .virtual) return self.virtual_desktop.?.nextSnapshot();
        return self.uia.nextSnapshot();
    }

    fn capture(self: *Backend, alloc: Allocator, args: protocol.Capture, request_control: *const Control) !protocol.Image {
        const observation = request_control.observation(12_000);
        var limits = args;
        limits.max_long_edge = @min(args.max_long_edge, 4096);
        limits.max_pixels = @min(args.max_pixels, 4 * 1024 * 1024);
        const captured = try self.capturePixels(alloc, limits, &observation);
        return encodeRgbCapture(alloc, captured.rgb, captured.source, args, &observation);
    }

    fn capturePixels(self: *Backend, alloc: Allocator, args: protocol.Capture, request_control: *const Control) !struct { rgb: image.Image, source: protocol.Rect } {
        const work_control = request_control.observation(12_000);
        const control = &work_control;
        try control.check();
        if (args.max_long_edge == 0 or args.max_pixels == 0) return error.BadRequest;
        var source = virtualDesktop();
        if (args.display) |id| {
            const monitors = try displays(alloc);
            defer alloc.free(monitors);
            var found = false;
            for (monitors) |monitor| if (monitor.id == id) {
                source = monitor.frame;
                found = true;
                break;
            };
            if (!found) return error.NoDisplay;
        }
        if (args.region) |region| {
            if (!containsRect(source, region)) return error.OutOfBounds;
            source = region;
        }
        if (source.width == 0 or source.height == 0 or source.width > 32768 or source.height > 32768) return error.NoDisplay;
        // Bound the DIB allocation even for very large virtual desktops.
        if (@as(u64, source.width) * source.height > 64 * 1024 * 1024) return error.Unsupported;
        const screen = GetDC(null) orelse return error.PermissionDenied;
        defer _ = ReleaseDC(null, screen);
        const memory = CreateCompatibleDC(screen) orelse return error.Internal;
        defer _ = DeleteDC(memory);
        const info: BitmapInfo = .{ .width = @intCast(source.width), .height = -@as(i32, @intCast(source.height)) };
        var bits: ?[*]u8 = null;
        const bitmap = CreateDIBSection(screen, &info, 0, &bits, null, 0) orelse return error.Internal;
        defer _ = DeleteObject(bitmap);
        const previous = SelectObject(memory, bitmap);
        defer _ = SelectObject(memory, previous);
        if (BitBlt(memory, 0, 0, @intCast(source.width), @intCast(source.height), screen, source.x, source.y, 0x00cc0020 | 0x40000000) == 0) return error.PermissionDenied;
        if (GdiFlush() == 0) return error.Internal;
        try control.check();
        const pixels = bits.?[0 .. @as(usize, source.width) * source.height * 4];
        // Mask physical pixels before downsampling. This path does not fetch
        // every window's title/executable just to discover protected frames.
        var masks: MaskContext = .{ .backend = self, .pixels = pixels, .source = source, .control = control };
        if (EnumWindows(maskProtectedWindow, @intCast(@intFromPtr(&masks))) == 0) return masks.failure orelse error.Internal;
        if (masks.failure) |err| return err;
        return .{ .rgb = try image.resizeBgra(alloc, pixels, source.width, source.height, args.max_long_edge, args.max_pixels, control), .source = source };
    }
};

fn windowHandle(id: u64) Handle {
    return if (id == 0) null else @ptrFromInt(id);
}
fn sameRoot(a: Handle, b: Handle) bool {
    return a != null and b != null and GetAncestor(a, 2) == GetAncestor(b, 2);
}
fn cursor() !protocol.Point {
    var point: Point = undefined;
    if (GetCursorPos(&point) == 0) return error.PermissionDenied;
    return .{ .x = point.x, .y = point.y };
}
fn virtualDesktop() protocol.Rect {
    return .{ .x = GetSystemMetrics(76), .y = GetSystemMetrics(77), .width = @intCast(@max(0, GetSystemMetrics(78))), .height = @intCast(@max(0, GetSystemMetrics(79))) };
}

extern "user32" fn OpenInputDesktop(u32, Bool, u32) callconv(winapi) Handle;
extern "user32" fn CloseDesktop(Handle) callconv(winapi) Bool;
extern "user32" fn GetUserObjectInformationW(Handle, i32, ?*anyopaque, u32, ?*u32) callconv(winapi) Bool;

/// The screen saver ("Screen-saver") and lock or UAC screens ("Winlogon")
/// replace the user's "Default" input desktop. Windows then refuses screen
/// capture and input from that session, so report it instead of an
/// unrelated permission or BitBlt failure.
fn requireInteractiveDesktop() !void {
    // DESKTOP_READOBJECTS is enough to read the name; a null handle means the
    // secure Winlogon desktop, which this user token cannot open at all.
    const desktop = OpenInputDesktop(0, 0, 0x0001) orelse return error.DesktopLocked;
    defer _ = CloseDesktop(desktop);
    var name: [64]u16 = undefined;
    var needed: u32 = 0;
    if (GetUserObjectInformationW(desktop, 2, &name, @sizeOf(@TypeOf(name)), &needed) == 0) return error.DesktopLocked;
    if (!isDefaultDesktopName(name[0..@min(needed / 2, name.len)])) return error.DesktopLocked;
}

fn isDefaultDesktopName(raw: []const u16) bool {
    const name = std.mem.sliceTo(raw, 0);
    const expected = std.unicode.utf8ToUtf16LeStringLiteral("Default");
    if (name.len != expected.len) return false;
    for (name, expected) |actual, wanted| {
        if (actual > 127 or std.ascii.toLower(@intCast(actual)) != std.ascii.toLower(@intCast(wanted))) return false;
    }
    return true;
}

test "Windows input desktop name check accepts only Default" {
    const literal = std.unicode.utf8ToUtf16LeStringLiteral;
    try std.testing.expect(isDefaultDesktopName(literal("Default") ++ [_]u16{0}));
    try std.testing.expect(isDefaultDesktopName(literal("default")));
    try std.testing.expect(!isDefaultDesktopName(literal("Screen-saver") ++ [_]u16{0}));
    try std.testing.expect(!isDefaultDesktopName(literal("Winlogon")));
    try std.testing.expect(!isDefaultDesktopName(&.{}));
}
fn frame(window: Handle) !protocol.Rect {
    var rect: Rect = undefined;
    if (DwmGetWindowAttribute(window, 9, &rect, @sizeOf(Rect)) < 0 and GetWindowRect(window, &rect) == 0) return error.NoSuchWindow;
    return rectFromNative(rect);
}

fn rectFromNative(rect: Rect) protocol.Rect {
    return .{ .x = rect.left, .y = rect.top, .width = @intCast(@max(0, @as(i64, rect.right) - rect.left)), .height = @intCast(@max(0, @as(i64, rect.bottom) - rect.top)) };
}
fn containsRect(outer: protocol.Rect, inner: protocol.Rect) bool {
    return inner.width != 0 and inner.height != 0 and inner.x >= outer.x and inner.y >= outer.y and
        @as(i64, inner.x) + inner.width <= @as(i64, outer.x) + outer.width and @as(i64, inner.y) + inner.height <= @as(i64, outer.y) + outer.height;
}
fn normalizeAxis(value: i32, origin: i32, extent: u32) !i32 {
    const offset = @as(i64, value) - origin;
    if (extent == 0 or offset < 0 or offset >= extent) return error.OutOfBounds;
    if (extent == 1) return 0;
    return @intCast(@divTrunc(offset * 65535 + (extent - 1) / 2, extent - 1));
}
fn send(inputs: []const Input) !void {
    if (SendInput(@intCast(inputs.len), inputs.ptr, @sizeOf(Input)) != inputs.len) return error.UipiBlocked;
}
fn extended(vk: u16) u32 {
    return switch (vk) {
        0x21...0x2e, 0x5b, 0x5c, 0x6f, 0xa3, 0xa5 => 1,
        else => 0,
    };
}
fn sendKeyboard(vk: u16, unit: u16, flags: u32) !void {
    try send(&.{.{ .kind = 1, .data = .{ .keyboard = .{ .vk = vk, .scan = unit, .flags = flags } } }});
}
fn sendButton(button: protocol.Button, up: bool) !void {
    const flags: u32 = switch (button) {
        .left => if (up) 4 else 2,
        .right => if (up) 16 else 8,
        .middle => if (up) 64 else 32,
        .back, .forward => if (up) 0x100 else 0x80,
    };
    try send(&.{.{ .kind = 0, .data = .{ .mouse = .{ .flags = flags, .data = switch (button) {
        .back => 1,
        .forward => 2,
        else => 0,
    } } } }});
}
pub fn virtualKey(name: []const u8) ?u16 {
    if (name.len == 1) {
        const c = std.ascii.toUpper(name[0]);
        if (std.ascii.isAlphanumeric(c)) return c;
        return switch (c) {
            ' ' => 0x20,
            ';', ':' => 0xba,
            '=', '+' => 0xbb,
            ',', '<' => 0xbc,
            '-', '_' => 0xbd,
            '.', '>' => 0xbe,
            '/', '?' => 0xbf,
            '`', '~' => 0xc0,
            '[', '{' => 0xdb,
            '\\', '|' => 0xdc,
            ']', '}' => 0xdd,
            '\'', '"' => 0xde,
            '!' => '1',
            '@' => '2',
            '#' => '3',
            '$' => '4',
            '%' => '5',
            '^' => '6',
            '&' => '7',
            '*' => '8',
            '(' => '9',
            ')' => '0',
            else => null,
        };
    }
    if (name.len >= 2 and (name[0] == 'f' or name[0] == 'F')) {
        const number = std.fmt.parseInt(u16, name[1..], 10) catch return null;
        if (number >= 1 and number <= 24) return 0x70 + number - 1;
    }
    const names = .{
        .{ "backspace", 0x08 },   .{ "tab", 0x09 },       .{ "enter", 0x0d },      .{ "return", 0x0d },
        .{ "shift", 0x10 },       .{ "ctrl", 0x11 },      .{ "control", 0x11 },    .{ "alt", 0x12 },
        .{ "option", 0x12 },      .{ "pause", 0x13 },     .{ "capslock", 0x14 },   .{ "escape", 0x1b },
        .{ "esc", 0x1b },         .{ "space", 0x20 },     .{ "pageup", 0x21 },     .{ "page_up", 0x21 },
        .{ "pagedown", 0x22 },    .{ "page_down", 0x22 }, .{ "end", 0x23 },        .{ "home", 0x24 },
        .{ "left", 0x25 },        .{ "up", 0x26 },        .{ "right", 0x27 },      .{ "down", 0x28 },
        .{ "printscreen", 0x2c }, .{ "insert", 0x2d },    .{ "delete", 0x2e },     .{ "super", 0x5b },
        .{ "win", 0x5b },         .{ "meta", 0x5b },      .{ "cmd", 0x5b },        .{ "command", 0x5b },
        .{ "menu", 0x5d },        .{ "numlock", 0x90 },   .{ "scrolllock", 0x91 }, .{ "plus", 0xbb },
    };
    inline for (names) |entry| if (std.ascii.eqlIgnoreCase(name, entry[0])) return entry[1];
    return null;
}

pub fn shiftedKey(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "plus") or
        (name.len == 1 and (std.ascii.isUpper(name[0]) or std.mem.findScalar(u8, "!@#$%^&*()_+{}|:\"<>?~", name[0]) != null));
}

const MonitorContext = struct { alloc: Allocator, items: std.ArrayList(protocol.Display) = .empty, failure: ?anyerror = null };
fn enumerateMonitor(monitor: Handle, _: Handle, _: *Rect, parameter: isize) callconv(winapi) Bool {
    const context: *MonitorContext = @ptrFromInt(@as(usize, @bitCast(parameter)));
    var info: MonitorInfo = .{};
    if (GetMonitorInfoW(monitor, &info) == 0) {
        context.failure = error.Internal;
        return 0;
    }
    var x: u32 = 96;
    var y: u32 = 96;
    _ = GetDpiForMonitor(monitor, 0, &x, &y);
    context.items.append(context.alloc, .{ .id = @intCast(context.items.items.len + 1), .frame = rectFromNative(info.monitor), .primary = info.flags & 1 != 0, .scale = @as(f32, @floatFromInt(x)) / 96 }) catch |err| {
        context.failure = err;
        return 0;
    };
    return 1;
}
fn displays(alloc: Allocator) ![]const protocol.Display {
    var context: MonitorContext = .{ .alloc = alloc };
    errdefer context.items.deinit(alloc);
    if (EnumDisplayMonitors(null, null, enumerateMonitor, @intCast(@intFromPtr(&context))) == 0) return context.failure orelse error.NoDisplay;
    return context.items.toOwnedSlice(alloc);
}
const WindowContext = struct {
    protected_pids: []const u32,
    alloc: Allocator,
    all: bool,
    /// Root reported as focused; the real path uses the foreground window.
    focused: Handle,
    /// Null lists the real desktop; virtual desktops admit only job members.
    job: Handle,
    items: std.ArrayList(protocol.Window) = .empty,
    failure: ?anyerror = null,
};
/// Match window enumeration without excluding owned application frames.
/// The caller must already be on the window's desktop.
pub fn desktopWindowFrame(window: Handle, all: bool) !?protocol.Rect {
    if (IsWindowVisible(window) == 0) return null;
    if (all) return try frame(window);
    var cloaked: u32 = 0;
    _ = DwmGetWindowAttribute(window, 14, &cloaked, @sizeOf(u32));
    if (IsIconic(window) != 0 or cloaked != 0) return null;
    const bounds = try frame(window);
    return if (renderableFrame(bounds)) bounds else null;
}

fn renderableFrame(bounds: protocol.Rect) bool {
    return bounds.width > 0 and bounds.height > 0;
}

test "observable Windows frames reject zero-area application helpers" {
    try std.testing.expect(!renderableFrame(.{ .x = 1280, .y = 720, .width = 0, .height = 0 }));
    try std.testing.expect(!renderableFrame(.{ .x = 1280, .y = 720, .width = 0, .height = 849 }));
    try std.testing.expect(!renderableFrame(.{ .x = 329, .y = 329, .width = 1073, .height = 0 }));
    try std.testing.expect(renderableFrame(.{ .x = 329, .y = 329, .width = 1073, .height = 849 }));
}

fn enumerateWindow(window: Handle, parameter: isize) callconv(winapi) Bool {
    const context: *WindowContext = @ptrFromInt(@as(usize, @bitCast(parameter)));
    if (context.job) |job| if (!(windowInJob(window, job) catch false)) return 1;
    const bounds = desktopWindowFrame(window, context.all) catch {
        if (windowProtected(window, context.protected_pids)) {
            context.failure = error.PermissionDenied;
            return 0;
        }
        return 1;
    };
    const listed_bounds = bounds orelse return 1;
    appendWindow(context, window, listed_bounds) catch |err| {
        context.failure = err;
        return 0;
    };
    return 1;
}
fn appendWindow(context: *WindowContext, window: Handle, bounds: protocol.Rect) !void {
    var pid: u32 = 0;
    _ = GetWindowThreadProcessId(window, &pid);
    var title_buffer: [protocol.max_text_bytes]u16 = undefined;
    const title_len = GetWindowTextW(window, &title_buffer, title_buffer.len);
    const title = try utf16Text(context.alloc, title_buffer[0..@intCast(@max(0, title_len))]);
    errdefer context.alloc.free(title);
    var path_buffer: [32768]u16 = undefined;
    var path_len: u32 = path_buffer.len;
    var executable: []const u16 = &.{};
    if (OpenProcess(0x1000, 0, pid)) |process| {
        defer _ = CloseHandle(process);
        if (QueryFullProcessImageNameW(process, 0, &path_buffer, &path_len) != 0) {
            const path = path_buffer[0..path_len];
            const start = if (std.mem.lastIndexOfScalar(u16, path, '\\')) |index| index + 1 else 0;
            executable = path[start..];
        }
    }
    const app = try utf16Text(context.alloc, executable);
    errdefer context.alloc.free(app);
    try context.items.append(context.alloc, .{
        .id = @intFromPtr(window.?),
        .pid = pid,
        .app = app,
        .title = title,
        .frame = bounds,
        .focused = sameRoot(window, context.focused),
        .minimized = IsIconic(window) != 0,
        .protected = windowProtected(window, context.protected_pids),
    });
}
fn utf16Text(alloc: Allocator, text: []const u16) ![]u8 {
    const converted = std.unicode.utf16LeToUtf8Alloc(alloc, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return alloc.dupe(u8, ""),
    };
    if (converted.len <= protocol.max_text_bytes) return converted;
    defer alloc.free(converted);
    var end: usize = protocol.max_text_bytes;
    while (end > 0 and converted[end] & 0xc0 == 0x80) end -= 1;
    return alloc.dupe(u8, converted[0..end]);
}

const Integrity = enum { untrusted, low, medium, high, system, protected_process };
fn classifyIntegrity(rid: u32) Integrity {
    return if (rid < 0x1000) .untrusted else if (rid < 0x2000) .low else if (rid < 0x3000) .medium else if (rid < 0x4000) .high else if (rid < 0x5000) .system else .protected_process;
}
fn integrityRid(process: Handle) !u32 {
    var token: Handle = null;
    if (OpenProcessToken(process, 8, &token) == 0) return error.PermissionDenied;
    defer _ = CloseHandle(token);
    var bytes: [256]u8 align(@alignOf(usize)) = undefined;
    var needed: u32 = 0;
    if (GetTokenInformation(token, 25, &bytes, bytes.len, &needed) == 0) return error.PermissionDenied;
    const label: *const extern struct { sid: *const anyopaque, attributes: u32 } = @ptrCast(&bytes);
    const count = GetSidSubAuthorityCount(label.sid).*;
    if (count == 0) return error.PermissionDenied;
    return GetSidSubAuthority(label.sid, count - 1).*;
}

fn paintBlack(pixels: []u8, source: protocol.Rect, mask: protocol.Rect, comptime channels: usize) void {
    const x0 = @max(@as(i64, source.x), mask.x);
    const y0 = @max(@as(i64, source.y), mask.y);
    const x1 = @min(@as(i64, source.x) + source.width, @as(i64, mask.x) + mask.width);
    const y1 = @min(@as(i64, source.y) + source.height, @as(i64, mask.y) + mask.height);
    if (x1 <= x0 or y1 <= y0) return;
    for (@as(usize, @intCast(y0 - source.y))..@as(usize, @intCast(y1 - source.y))) |y| {
        @memset(pixels[(y * source.width + @as(usize, @intCast(x0 - source.x))) * channels .. (y * source.width + @as(usize, @intCast(x1 - source.x))) * channels], 0);
    }
}

const MaskContext = struct { backend: *Backend, pixels: []u8, source: protocol.Rect, control: *const Control, failure: ?anyerror = null };

fn maskProtectedWindow(window: Handle, parameter: isize) callconv(winapi) Bool {
    const context: *MaskContext = @ptrFromInt(@as(usize, @bitCast(parameter)));
    context.control.check() catch |err| {
        context.failure = err;
        return 0;
    };
    if (IsWindowVisible(window) == 0 or IsIconic(window) != 0 or !context.backend.protected(window)) return 1;
    const bounds = frame(window) catch {
        context.failure = error.PermissionDenied;
        return 0;
    };
    paintBlack(context.pixels, context.source, bounds, 4);
    return 1;
}

const Guid = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const clsid_factory: Guid = .{ .a = 0xcacaf262, .b = 0x9370, .c = 0x4615, .d = .{ 0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a } };
const iid_factory: Guid = .{ .a = 0xec5ec8a9, .b = 0xc395, .c = 0x4314, .d = .{ 0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70 } };
const container_jpeg: Guid = .{ .a = 0x19e4a5aa, .b = 0x5662, .c = 0x4fc5, .d = .{ 0xa0, 0xc0, 0x17, 0x58, 0x02, 0x8e, 0x10, 0x57 } };
const container_png: Guid = .{ .a = 0x1b7cfaf4, .b = 0x713f, .c = 0x473c, .d = .{ 0xbb, 0xcd, 0x61, 0x37, 0x42, 0x5f, 0xae, 0xaf } };
const pixel_bgr: Guid = .{ .a = 0x6fddc324, .b = 0x4e03, .c = 0x4bfe, .d = .{ 0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0c } };
const Unknown = extern struct { vtable: *const UnknownVtable };
const UnknownVtable = extern struct {
    query: *const fn (*anyopaque, *const Guid, *?*anyopaque) callconv(winapi) Hresult,
    add_ref: *const fn (*anyopaque) callconv(winapi) u32,
    release: *const fn (*anyopaque) callconv(winapi) u32,
};
const StreamVtable = extern struct {
    unknown: UnknownVtable,
    read_write: [2]*const anyopaque,
    seek: *const fn (*Unknown, i64, u32, *u64) callconv(winapi) Hresult,
};
const Factory = extern struct { vtable: *const FactoryVtable };
const FactoryVtable = extern struct {
    unknown: UnknownVtable,
    decoder_methods: [5]*const anyopaque,
    create_encoder: *const fn (*Factory, *const Guid, ?*const Guid, *?*Encoder) callconv(winapi) Hresult,
};
const Encoder = extern struct { vtable: *const EncoderVtable };
const EncoderVtable = extern struct {
    unknown: UnknownVtable,
    initialize: *const fn (*Encoder, *Unknown, u32) callconv(winapi) Hresult,
    metadata_methods: [6]*const anyopaque,
    create_frame: *const fn (*Encoder, *?*Frame, *?*Unknown) callconv(winapi) Hresult,
    commit: *const fn (*Encoder) callconv(winapi) Hresult,
};
const Frame = extern struct { vtable: *const FrameVtable };
const FrameVtable = extern struct {
    unknown: UnknownVtable,
    initialize: *const fn (*Frame, ?*Unknown) callconv(winapi) Hresult,
    set_size: *const fn (*Frame, u32, u32) callconv(winapi) Hresult,
    set_resolution: *const anyopaque,
    set_pixel_format: *const fn (*Frame, *Guid) callconv(winapi) Hresult,
    metadata_methods: [3]*const anyopaque,
    write_pixels: *const fn (*Frame, u32, u32, u32, [*]const u8) callconv(winapi) Hresult,
    write_source: *const anyopaque,
    commit: *const fn (*Frame) callconv(winapi) Hresult,
};
const PropertyBag = extern struct { vtable: *const PropertyBagVtable };
const PropertyBagVtable = extern struct {
    unknown: UnknownVtable,
    read: *const anyopaque,
    write: *const fn (*PropertyBag, u32, *const Property, *const Variant) callconv(winapi) Hresult,
};
const Property = extern struct {
    kind: u32 = 0,
    variant_type: u16 = 4, // VT_R4
    clipboard_type: u16 = 0,
    hint: u32 = 0,
    name: [*:0]const u16,
    class: Guid = .{ .a = 0, .b = 0, .c = 0, .d = @splat(0) },
};
const Variant = extern struct {
    kind: u16 = 4, // VT_R4
    reserved: [3]u16 = @splat(0),
    value: extern union { float: f32, storage: [2]usize },
};
extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(winapi) Hresult;
extern "ole32" fn CoUninitialize() callconv(winapi) void;
extern "ole32" fn CoCreateInstance(*const Guid, ?*anyopaque, u32, *const Guid, *?*Factory) callconv(winapi) Hresult;
extern "ole32" fn CreateStreamOnHGlobal(Handle, Bool, *?*Unknown) callconv(winapi) Hresult;
extern "ole32" fn GetHGlobalFromStream(*Unknown, *Handle) callconv(winapi) Hresult;
fn checked(control: *const Control, result: Hresult) !void {
    try control.check();
    if (result < 0) return error.Internal;
}
fn encodeImage(alloc: Allocator, rgb: []const u8, width: u32, height: u32, image_format: protocol.ImageFormat, control: *const Control) ![]u8 {
    try control.check();
    const initialized = CoInitializeEx(null, 0);
    if (initialized < 0 and initialized != @as(i32, @bitCast(@as(u32, 0x80010106)))) return error.Internal;
    defer if (initialized >= 0) CoUninitialize();
    var factory: ?*Factory = null;
    defer if (factory) |object| release(object);
    try checked(control, CoCreateInstance(&clsid_factory, null, 1, &iid_factory, &factory));
    var stream: ?*Unknown = null;
    defer if (stream) |object| release(object);
    try checked(control, CreateStreamOnHGlobal(null, 1, &stream));
    var encoder: ?*Encoder = null;
    defer if (encoder) |object| release(object);
    const container = if (image_format == .jpeg) &container_jpeg else &container_png;
    try checked(control, factory.?.vtable.create_encoder(factory.?, container, null, &encoder));
    try checked(control, encoder.?.vtable.initialize(encoder.?, stream.?, 2));
    var frame_encoder: ?*Frame = null;
    var options: ?*Unknown = null;
    defer if (frame_encoder) |object| release(object);
    defer if (options) |object| release(object);
    try checked(control, encoder.?.vtable.create_frame(encoder.?, &frame_encoder, &options));
    if (image_format == .jpeg) {
        const bag: *PropertyBag = @ptrCast(options orelse return error.Internal);
        const property: Property = .{ .name = std.unicode.utf8ToUtf16LeStringLiteral("ImageQuality") };
        const quality: Variant = .{ .value = .{ .float = 0.9 } };
        try checked(control, bag.vtable.write(bag, 1, &property, &quality));
    }
    try checked(control, frame_encoder.?.vtable.initialize(frame_encoder.?, options));
    try checked(control, frame_encoder.?.vtable.set_size(frame_encoder.?, width, height));
    var format = pixel_bgr;
    try checked(control, frame_encoder.?.vtable.set_pixel_format(frame_encoder.?, &format));
    if (!std.meta.eql(format, pixel_bgr)) return error.Internal;
    // Native codecs avoid the pure-Zig PNG compressor's CPU-bound hot path.
    // Feed a bounded row group instead of copying another entire RGB image;
    // cancellation/deadline checks run between every codec invocation.
    const stride = @as(usize, width) * 3;
    const bgr = try alloc.alloc(u8, stride * @min(height, 32));
    defer alloc.free(bgr);
    var y: u32 = 0;
    while (y < height) {
        try control.check();
        const rows = @min(height - y, 32);
        const chunk = bgr[0 .. stride * rows];
        const source = rgb[@as(usize, y) * stride ..][0..chunk.len];
        var offset: usize = 0;
        while (offset < chunk.len) : (offset += 3) chunk[offset..][0..3].* = .{ source[offset + 2], source[offset + 1], source[offset] };
        try checked(control, frame_encoder.?.vtable.write_pixels(frame_encoder.?, rows, @intCast(stride), @intCast(chunk.len), chunk.ptr));
        y += rows;
    }
    try checked(control, frame_encoder.?.vtable.commit(frame_encoder.?));
    try checked(control, encoder.?.vtable.commit(encoder.?));
    var global: Handle = null;
    try checked(control, GetHGlobalFromStream(stream.?, &global));
    const stream_vtable: *const StreamVtable = @ptrCast(stream.?.vtable);
    var size: u64 = 0;
    try checked(control, stream_vtable.seek(stream.?, 0, 2, &size));
    const bytes = GlobalLock(global) orelse return error.Internal;
    defer _ = GlobalUnlock(global);
    if (image_format == .jpeg) {
        if (size < 4 or bytes[0] != 0xff or bytes[1] != 0xd8 or bytes[size - 2] != 0xff or bytes[size - 1] != 0xd9) return error.Internal;
    } else if (size < 8 or !std.mem.eql(u8, bytes[0..8], "\x89PNG\r\n\x1a\n")) return error.Internal;
    return alloc.dupe(u8, bytes[0..@intCast(size)]);
}
fn release(object: anytype) void {
    const unknown: *Unknown = @ptrCast(object);
    _ = unknown.vtable.release(unknown);
}

test "Windows virtual desktop normalization supports negative origins and endpoints" {
    try std.testing.expectEqual(@as(i32, 0), try normalizeAxis(-1920, -1920, 3840));
    try std.testing.expectEqual(@as(i32, 65535), try normalizeAxis(1919, -1920, 3840));
    try std.testing.expectEqual(@as(i32, 32776), try normalizeAxis(0, -1920, 3840));
    try std.testing.expectEqual(@as(i32, 0), try normalizeAxis(8, 8, 1));
    try std.testing.expectError(error.OutOfBounds, normalizeAxis(-1921, -1920, 3840));
    try std.testing.expectError(error.OutOfBounds, normalizeAxis(1920, -1920, 3840));
    try std.testing.expectError(error.OutOfBounds, normalizeAxis(0, 0, 0));
}
test "Windows integrity RID classification includes medium-plus and protected processes" {
    try std.testing.expectEqual(Integrity.untrusted, classifyIntegrity(0));
    try std.testing.expectEqual(Integrity.low, classifyIntegrity(0x1000));
    try std.testing.expectEqual(Integrity.medium, classifyIntegrity(0x2000));
    try std.testing.expectEqual(Integrity.medium, classifyIntegrity(0x2100));
    try std.testing.expectEqual(Integrity.high, classifyIntegrity(0x3000));
    try std.testing.expectEqual(Integrity.system, classifyIntegrity(0x4000));
    try std.testing.expectEqual(Integrity.protected_process, classifyIntegrity(0x5000));
}

const ProcessEntry = extern struct {
    size: u32 = @sizeOf(ProcessEntry),
    usage: u32 = 0,
    pid: u32 = 0,
    heap: usize = 0,
    module: u32 = 0,
    threads: u32 = 0,
    parent: u32 = 0,
    priority: i32 = 0,
    flags: u32 = 0,
    executable: [260]u16 = @splat(0),
};
extern "kernel32" fn CreateToolhelp32Snapshot(u32, u32) callconv(winapi) Handle;
extern "kernel32" fn Process32FirstW(Handle, *ProcessEntry) callconv(winapi) Bool;
extern "kernel32" fn Process32NextW(Handle, *ProcessEntry) callconv(winapi) Bool;
extern "kernel32" fn GetCurrentProcessId() callconv(winapi) u32;
extern "kernel32" fn GetLastError() callconv(winapi) u32;
extern "kernel32" fn SetLastError(u32) callconv(winapi) void;

/// Caller owns the list. Protect self, every controller, and their process
/// ancestors so terminal windows remain protected even with hosted consoles.
pub fn protectedPids(alloc: Allocator, _: std.Io) ![]u32 {
    const snapshot = CreateToolhelp32Snapshot(2, 0);
    if (snapshot == null or @intFromPtr(snapshot.?) == std.math.maxInt(usize)) return error.PermissionDenied;
    defer _ = CloseHandle(snapshot);
    const Process = struct { pid: u32, parent: u32, controller: bool };
    var processes: std.ArrayList(Process) = .empty;
    defer processes.deinit(alloc);
    var entry: ProcessEntry = .{};
    if (Process32FirstW(snapshot, &entry) == 0) return error.PermissionDenied;
    while (true) {
        const name = std.mem.sliceTo(&entry.executable, 0);
        const expected = std.unicode.utf8ToUtf16LeStringLiteral("reirin.exe");
        var controller = name.len == expected.len;
        if (controller) for (name, expected) |actual, wanted| {
            if (actual > 127 or std.ascii.toLower(@intCast(actual)) != wanted) {
                controller = false;
                break;
            }
        };
        try processes.append(alloc, .{ .pid = entry.pid, .parent = entry.parent, .controller = controller });
        if (Process32NextW(snapshot, &entry) == 0) {
            if (GetLastError() != 18) return error.PermissionDenied; // ERROR_NO_MORE_FILES
            break;
        }
    }
    var result: std.ArrayList(u32) = .empty;
    errdefer result.deinit(alloc);
    if (GetConsoleWindow()) |console| {
        var console_pid: u32 = 0;
        _ = GetWindowThreadProcessId(console, &console_pid);
        if (console_pid != 0) try result.append(alloc, console_pid);
    }
    for (processes.items) |process| {
        if (!process.controller and process.pid != GetCurrentProcessId()) continue;
        var pid = process.pid;
        // The visited set both deduplicates shared ancestors and breaks cycles
        // introduced by PID reuse while the snapshot was being collected.
        while (pid != 0 and std.mem.findScalar(u32, result.items, pid) == null) {
            try result.append(alloc, pid);
            var parent: u32 = 0;
            for (processes.items) |candidate| if (candidate.pid == pid) {
                parent = candidate.parent;
                break;
            };
            pid = parent;
        }
    }
    return result.toOwnedSlice(alloc);
}

extern "advapi32" fn GetLengthSid(*const anyopaque) callconv(winapi) u32;
extern "advapi32" fn InitializeAcl(*anyopaque, u32, u32) callconv(winapi) Bool;
extern "advapi32" fn AddAccessAllowedAceEx(*anyopaque, u32, u32, u32, *const anyopaque) callconv(winapi) Bool;
extern "advapi32" fn SetSecurityInfo(Handle, u32, u32, ?*const anyopaque, ?*const anyopaque, ?*anyopaque, ?*anyopaque) callconv(winapi) u32;
extern "kernel32" fn GetFinalPathNameByHandleW(Handle, [*]u16, u32, u32) callconv(winapi) u32;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, Handle) callconv(winapi) Handle;

/// Replace inherited permissions with an inheritable, protected DACL containing
/// only the current token user. Reopen with WRITE_DAC | READ_CONTROL: ordinary
/// std.Io handles lack ACL rights, and a protected DACL write must read the
/// existing descriptor first (WRITE_DAC alone fails with ERROR_ACCESS_DENIED).
pub fn restrictPrivate(handle: std.os.windows.HANDLE) !void {
    var path: [32768]u16 = undefined;
    const path_len = GetFinalPathNameByHandleW(handle, &path, path.len, 0);
    if (path_len == 0 or path_len >= path.len) return error.PermissionDenied;
    path[path_len] = 0;
    const acl_handle = CreateFileW(@ptrCast(&path), 0x40000 | 0x20000, 7, null, 3, 0x02000000, null);
    if (acl_handle == null or @intFromPtr(acl_handle.?) == std.math.maxInt(usize)) return error.PermissionDenied;
    defer _ = CloseHandle(acl_handle);
    var token: Handle = null;
    if (OpenProcessToken(GetCurrentProcess(), 8, &token) == 0) return error.PermissionDenied;
    defer _ = CloseHandle(token);
    var user: [256]u8 align(@alignOf(usize)) = undefined;
    var needed: u32 = 0;
    if (GetTokenInformation(token, 1, &user, user.len, &needed) == 0) return error.PermissionDenied;
    const sid_and_attributes: *const extern struct { sid: *const anyopaque, attributes: u32 } = @ptrCast(&user);
    var acl: [256]u8 align(4) = undefined;
    const size = 8 + 8 + GetLengthSid(sid_and_attributes.sid);
    if (size > acl.len) return error.PermissionDenied;
    if (InitializeAcl(&acl, size, 2) == 0 or AddAccessAllowedAceEx(&acl, 2, 3, 0x001f01ff, sid_and_attributes.sid) == 0) return error.PermissionDenied;
    if (SetSecurityInfo(acl_handle, 1, 4 | 0x80000000, null, null, &acl, null) != 0) return error.PermissionDenied;
}

test "Windows protected frame masking clips negative desktop coordinates" {
    var pixels = [_]u8{255} ** (3 * 2 * 3);
    paintBlack(&pixels, .{ .x = -2, .y = -1, .width = 3, .height = 2 }, .{ .x = -5, .y = -1, .width = 4, .height = 2 }, 3);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255, 255, 255, 255, 255, 255, 0, 0, 0, 255, 255, 255, 255, 255, 255 }, &pixels);
}

fn modifierKey(modifier: protocol.Modifier) u16 {
    return switch (modifier) {
        .shift => 0x10,
        .ctrl => 0x11,
        .alt => 0x12,
        .super => 0x5b,
    };
}

fn newMoveModifiers(keys: []const bool, mods: []const protocol.Modifier) [4]?u16 {
    var added: [4]?u16 = @splat(null);
    for (mods) |modifier| {
        const vk = modifierKey(modifier);
        if (!keys[vk]) added[@intFromEnum(modifier)] = vk;
    }
    return added;
}

test "Windows capture masks physical BGRA pixels before area downsampling" {
    const alloc = std.testing.allocator;
    var cancel: std.atomic.Value(bool) = .init(false);
    const control: Control = .{ .io = std.testing.io, .cancel = &cancel, .deadline = .fromNanoseconds(std.math.maxInt(i96)) };
    var pixels = [_]u8{ 0, 0, 255, 255, 255, 255, 255, 255 };
    const source: protocol.Rect = .{ .x = -1, .y = 0, .width = 2, .height = 1 };
    paintBlack(&pixels, source, .{ .x = -1, .y = 0, .width = 1, .height = 1 }, 4);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, pixels[0..4]);
    const scaled = try image.resizeBgra(alloc, &pixels, 2, 1, 1, 1, &control);
    defer alloc.free(scaled.pixels);
    try std.testing.expectEqualSlices(u8, &.{ 128, 128, 128 }, scaled.pixels);
}

/// Encode a masked BGRA source through the same bounds and codec path as real captures.
pub fn encodeCapture(alloc: Allocator, pixels: []const u8, source: protocol.Rect, args: protocol.Capture, control: *const Control) !protocol.Image {
    const scaled = try image.resizeBgra(alloc, pixels, source.width, source.height, @min(args.max_long_edge, 4096), @min(args.max_pixels, 4 * 1024 * 1024), control);
    return encodeRgbCapture(alloc, scaled, source, args, control);
}

/// Takes ownership of the masked RGB pixels, including on failure.
fn encodeRgbCapture(alloc: Allocator, initial: image.Image, source: protocol.Rect, args: protocol.Capture, control: *const Control) !protocol.Image {
    var scaled = initial;
    defer alloc.free(scaled.pixels);
    const limit = 5 * 1024 * 1024;
    try control.check();
    var format = args.format;
    var encoded = try encodeImage(alloc, scaled.pixels, scaled.width, scaled.height, format, control);
    defer alloc.free(encoded);
    if (encoded.len > limit and format == .png) {
        const jpeg = try encodeImage(alloc, scaled.pixels, scaled.width, scaled.height, .jpeg, control);
        alloc.free(encoded);
        encoded = jpeg;
        format = .jpeg;
    }
    while (encoded.len > limit) {
        if (@max(scaled.width, scaled.height) <= 1) return error.Internal;
        const smaller = try image.resize(alloc, scaled.pixels, scaled.width, scaled.height, @max(1, @max(scaled.width, scaled.height) * 3 / 4), args.max_pixels);
        alloc.free(scaled.pixels);
        scaled = smaller;
        const jpeg = try encodeImage(alloc, scaled.pixels, scaled.width, scaled.height, .jpeg, control);
        alloc.free(encoded);
        encoded = jpeg;
        format = .jpeg;
        try control.check();
    }
    const base64 = std.base64.standard.Encoder;
    const data = try alloc.alloc(u8, base64.calcSize(encoded.len));
    errdefer alloc.free(data);
    _ = base64.encode(data, encoded);
    try control.check();
    return .{ .format = format, .data = data, .width = scaled.width, .height = scaled.height, .source = source };
}

/// The caller must run on the desktop whose HWNDs it wants to enumerate.
/// `focused` is the window whose root is reported as focused.
/// A non-null `job` restricts listing to windows owned by its processes.
pub fn desktopWindows(alloc: Allocator, all: bool, protected_pids: []const u32, focused: Handle, job: Handle) ![]const protocol.Window {
    var context: WindowContext = .{ .protected_pids = protected_pids, .alloc = alloc, .all = all, .focused = focused, .job = job };
    errdefer {
        for (context.items.items) |item| {
            alloc.free(item.app);
            alloc.free(item.title);
        }
        context.items.deinit(alloc);
    }
    // EnumWindows reports FALSE with no error on a desktop that has no windows
    // yet, which is the normal state of a freshly created virtual desktop.
    SetLastError(0);
    if (EnumWindows(enumerateWindow, @intCast(@intFromPtr(&context))) == 0) {
        if (context.failure) |err| return err;
        if (GetLastError() != 0) return error.Internal;
    }
    if (context.failure) |err| return err;
    return context.items.toOwnedSlice(alloc);
}

/// Queries ownership without opening the process for termination or mutation.
pub fn windowInJob(window: Handle, job: Handle) !bool {
    var pid: u32 = 0;
    if (GetWindowThreadProcessId(window, &pid) == 0) return error.NoSuchWindow;
    const process = OpenProcess(0x1000, 0, pid) orelse return error.PermissionDenied;
    defer _ = CloseHandle(process);
    var member_process: Bool = 0;
    if (IsProcessInJob(process, job, &member_process) == 0) return error.PermissionDenied;
    return member_process != 0;
}

fn windowProtected(window: Handle, pids: []const u32) bool {
    var pid: u32 = 0;
    _ = GetWindowThreadProcessId(window, &pid);
    return std.mem.findScalar(u32, pids, pid) != null;
}

pub fn checkIntegrity(window: Handle) !void {
    var pid: u32 = 0;
    _ = GetWindowThreadProcessId(window, &pid);
    const process = OpenProcess(0x1000, 0, pid) orelse return error.PermissionDenied;
    defer _ = CloseHandle(process);
    if (try integrityRid(process) > try integrityRid(GetCurrentProcess())) return error.UipiBlocked;
}
