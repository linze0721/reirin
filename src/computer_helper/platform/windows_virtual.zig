//! Hidden Win32 desktop. All hidden HWND and UIA calls are serialized on one
//! desktop-bound worker. No global input injection or foreground activation.
//! The hidden desktop remains usable while the real session is locked; only
//! its Default-desktop preview becomes invisible. Focus requests are refused.
const std = @import("std");
const protocol = @import("computer_protocol");
const windows = @import("windows.zig");
const windows_argv = @import("windows_argv.zig");
const Control = @import("../control.zig").Control;
const image = @import("../image.zig");
const Uia = @import("windows_uia.zig").Automation;
const Allocator = std.mem.Allocator;
const winapi: std.builtin.CallingConvention = .winapi;
const Handle = ?*anyopaque;
const Point = extern struct { x: i32, y: i32 };
const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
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
const GuiThreadInfo = extern struct {
    size: u32 = @sizeOf(GuiThreadInfo),
    flags: u32 = 0,
    active: Handle = null,
    focus: Handle = null,
    capture: Handle = null,
    menu_owner: Handle = null,
    move_size: Handle = null,
    caret: Handle = null,
    caret_rect: Rect = std.mem.zeroes(Rect),
};
const StartupInfo = extern struct {
    size: u32 = @sizeOf(StartupInfo),
    reserved: ?[*:0]u16 = null,
    desktop: ?[*:0]u16 = null,
    title: ?[*:0]u16 = null,
    x: u32 = 0,
    y: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    x_chars: u32 = 0,
    y_chars: u32 = 0,
    fill: u32 = 0,
    flags: u32 = 0,
    show: u16 = 0,
    reserved_size: u16 = 0,
    reserved_bytes: ?[*]u8 = null,
    stdin: Handle = null,
    stdout: Handle = null,
    stderr: Handle = null,
};
const ProcessInfo = extern struct { process: Handle, thread: Handle, pid: u32, tid: u32 };
const JobLimits = extern struct {
    process_time: i64 = 0,
    job_time: i64 = 0,
    flags: u32 = 0x2000,
    min_working: usize = 0,
    max_working: usize = 0,
    active: u32 = 0,
    affinity: usize = 0,
    priority: u32 = 0,
    scheduling: u32 = 0,
    io: [6]u64 = @splat(0),
    process_memory: usize = 0,
    job_memory: usize = 0,
    peak_process: usize = 0,
    peak_job: usize = 0,
};
extern "user32" fn CreateDesktopW([*:0]const u16, ?[*:0]const u16, ?*anyopaque, u32, u32, ?*anyopaque) callconv(winapi) Handle;
extern "user32" fn CloseDesktop(Handle) callconv(winapi) i32;
extern "user32" fn SetThreadDesktop(Handle) callconv(winapi) i32;
extern "user32" fn GetTopWindow(Handle) callconv(winapi) Handle;
extern "user32" fn GetWindow(Handle, u32) callconv(winapi) Handle;
extern "user32" fn GetAncestor(Handle, u32) callconv(winapi) Handle;
extern "user32" fn IsWindow(Handle) callconv(winapi) i32;
extern "user32" fn IsWindowVisible(Handle) callconv(winapi) i32;
extern "user32" fn IsIconic(Handle) callconv(winapi) i32;
extern "user32" fn IsHungAppWindow(Handle) callconv(winapi) i32;
extern "user32" fn GetWindowRect(Handle, *Rect) callconv(winapi) i32;
extern "user32" fn GetClassNameW(Handle, [*]u16, i32) callconv(winapi) i32;
extern "user32" fn GetWindowThreadProcessId(Handle, ?*u32) callconv(winapi) u32;
extern "user32" fn GetGUIThreadInfo(u32, *GuiThreadInfo) callconv(winapi) i32;
extern "user32" fn AttachThreadInput(u32, u32, i32) callconv(winapi) i32;
extern "user32" fn GetKeyboardState(*[256]u8) callconv(winapi) i32;
extern "user32" fn SetKeyboardState(*const [256]u8) callconv(winapi) i32;
extern "kernel32" fn GetCurrentThreadId() callconv(winapi) u32;
extern "user32" fn GetWindowDpiAwarenessContext(Handle) callconv(winapi) Handle;
extern "user32" fn SetThreadDpiAwarenessContext(Handle) callconv(winapi) Handle;
extern "user32" fn PrintWindow(Handle, Handle, u32) callconv(winapi) i32;
extern "user32" fn SendMessageTimeoutW(Handle, u32, usize, isize, u32, u32, ?*usize) callconv(winapi) isize;
extern "user32" fn WindowFromPoint(Point) callconv(winapi) Handle;
extern "user32" fn ChildWindowFromPointEx(Handle, Point, u32) callconv(winapi) Handle;
extern "user32" fn ScreenToClient(Handle, *Point) callconv(winapi) i32;
extern "user32" fn PostMessageW(Handle, u32, usize, isize) callconv(winapi) i32;
extern "user32" fn MapVirtualKeyW(u32, u32) callconv(winapi) u32;
extern "gdi32" fn CreateCompatibleDC(Handle) callconv(winapi) Handle;
extern "gdi32" fn DeleteDC(Handle) callconv(winapi) i32;
extern "gdi32" fn CreateDIBSection(Handle, *const BitmapInfo, u32, *?[*]u8, Handle, u32) callconv(winapi) Handle;
extern "gdi32" fn SelectObject(Handle, Handle) callconv(winapi) Handle;
extern "gdi32" fn DeleteObject(Handle) callconv(winapi) i32;
extern "gdi32" fn BitBlt(Handle, i32, i32, i32, i32, Handle, i32, i32, u32) callconv(winapi) i32;
extern "gdi32" fn GdiFlush() callconv(winapi) i32;
extern "gdi32" fn StretchBlt(Handle, i32, i32, i32, i32, Handle, i32, i32, i32, i32, u32) callconv(winapi) i32;
extern "gdi32" fn SetStretchBltMode(Handle, i32) callconv(winapi) i32;
extern "gdi32" fn SetBrushOrgEx(Handle, i32, i32, ?*anyopaque) callconv(winapi) i32;
extern "gdi32" fn SaveDC(Handle) callconv(winapi) i32;
extern "gdi32" fn RestoreDC(Handle, i32) callconv(winapi) i32;
extern "gdi32" fn RectVisible(Handle, *const Rect) callconv(winapi) i32;
extern "gdi32" fn ExcludeClipRect(Handle, i32, i32, i32, i32) callconv(winapi) i32;
extern "gdi32" fn PatBlt(Handle, i32, i32, i32, i32, u32) callconv(winapi) i32;
extern "kernel32" fn GetCurrentProcessId() callconv(winapi) u32;
extern "kernel32" fn OutputDebugStringW([*:0]const u16) callconv(winapi) void;
extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(winapi) Handle;
extern "kernel32" fn SetInformationJobObject(Handle, i32, *const anyopaque, u32) callconv(winapi) i32;
extern "kernel32" fn AssignProcessToJobObject(Handle, Handle) callconv(winapi) i32;
extern "kernel32" fn IsProcessInJob(Handle, Handle, *i32) callconv(winapi) i32;
extern "kernel32" fn TerminateJobObject(Handle, u32) callconv(winapi) i32;
extern "kernel32" fn OpenProcess(u32, i32, u32) callconv(winapi) Handle;
extern "kernel32" fn QueryFullProcessImageNameW(Handle, u32, [*]u16, *u32) callconv(winapi) i32;
extern "kernel32" fn CloseHandle(Handle) callconv(winapi) i32;
extern "kernel32" fn CreateProcessW(?[*:0]const u16, [*:0]u16, ?*anyopaque, ?*anyopaque, i32, u32, ?*anyopaque, ?[*:0]const u16, *StartupInfo, *ProcessInfo) callconv(winapi) i32;
extern "kernel32" fn ResumeThread(Handle) callconv(winapi) u32;
extern "kernel32" fn TerminateProcess(Handle, u32) callconv(winapi) i32;
extern "kernel32" fn SearchPathW(?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, u32, [*]u16, ?*?[*:0]u16) callconv(winapi) u32;
extern "advapi32" fn RegGetValueW(usize, [*:0]const u16, ?[*:0]const u16, u32, ?*u32, ?*anyopaque, *u32) callconv(winapi) i32;

/// BGRA top-down pixels. The caller owns pixels; source uses desktop pixels.
pub const Frame = struct { pixels: []u8, width: u32, height: u32, source: protocol.Rect };
/// Preview input forwarded to the hidden desktop, in the order it happened.
pub const PointerEvent = struct {
    at: protocol.Point = .{ .x = 0, .y = 0 },
    kind: enum { move, leave, left_down, left_up, left_double, right_click, wheel, key, char },
    wheel_dy: i32 = 0,
    /// `key`: virtual key pressed with `modifiers` held. `char`: one UTF-16 unit.
    code: u16 = 0,
    modifiers: ModifierSet = .initEmpty(),
};

pub const VirtualDesktop = struct {
    alloc: Allocator,
    io: std.Io,
    display: protocol.Display,
    profile: []const u8,
    desktop: Handle,
    desktop_name: [:0]u16,
    job: Handle,
    thread: ?std.Thread = null,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    pending: ?*Job = null,
    stopping: bool = false,
    ready: bool = false,
    startup_error: ?anyerror = null,
    uia: Uia = undefined,
    protected_pids: []const u32 = &.{},
    position: protocol.Point,
    active_window: ?u64 = null,
    button_targets: [5]Handle = @splat(null),
    // Innermost window under the preview pointer; it receives WM_MOUSELEAVE.
    hover_window: Handle = null,
    // Controller jobs waiting for the worker; preview frames yield to them.
    controller_waiting: u32 = 0,
    controller_in_flight: bool = false,
    last_controller_ms: ?i64 = null,
    launch_jobs: std.ArrayList(Handle) = .empty,
    // Scratch surfaces reused across frames; only the worker touches them.
    // Reallocating them per frame cost about 20 ms at 4K.
    canvas: ?Dib = null,
    layer: ?Dib = null,

    const Job = struct {
        ctx: *anyopaque,
        run: *const fn (*VirtualDesktop, *anyopaque) anyerror!void,
        failure: ?anyerror = null,
        done: bool = false,
        cancel: ?*const std.atomic.Value(bool) = null,
        controller: bool = false,
    };

    pub fn init(alloc: Allocator, io: std.Io, display: protocol.Display, profile: []const u8) !*VirtualDesktop {
        var random: [8]u8 = undefined;
        try io.randomSecure(&random);
        const name = try std.fmt.allocPrint(alloc, "reirin-{d}-{x}", .{ GetCurrentProcessId(), std.mem.readInt(u64, &random, .little) });
        defer alloc.free(name);
        const desktop_name = try std.unicode.utf8ToUtf16LeAllocZ(alloc, name);
        errdefer alloc.free(desktop_name);
        const desktop = CreateDesktopW(desktop_name.ptr, null, null, 0, 0x01ff, null) orelse return error.PermissionDenied;
        errdefer _ = CloseDesktop(desktop);
        const job = try createJob();
        errdefer _ = CloseHandle(job);
        const self = try alloc.create(VirtualDesktop);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .io = io, .display = display, .profile = profile, .desktop = desktop, .desktop_name = desktop_name, .job = job, .position = .{ .x = display.frame.x, .y = display.frame.y } };
        self.thread = try std.Thread.spawn(.{}, worker, .{self});
        self.mutex.lockUncancelable(io);
        while (!self.ready) self.changed.waitUncancelable(io, &self.mutex);
        const failure = self.startup_error;
        self.mutex.unlock(io);
        if (failure) |err| {
            self.thread.?.join();
            return err;
        }
        return self;
    }

    pub fn deinit(self: *VirtualDesktop) void {
        self.terminateApps();
        self.mutex.lockUncancelable(self.io);
        while (self.pending != null) self.changed.waitUncancelable(self.io, &self.mutex);
        self.stopping = true;
        self.changed.broadcast(self.io);
        self.mutex.unlock(self.io);
        if (self.thread) |thread| thread.join();
        _ = CloseHandle(self.job);
        for (self.launch_jobs.items) |job| _ = CloseHandle(job);
        self.launch_jobs.deinit(self.alloc);
        _ = CloseDesktop(self.desktop);
        self.alloc.free(self.protected_pids);
        self.alloc.free(self.desktop_name);
        self.alloc.destroy(self);
    }

    pub fn terminateApps(self: *VirtualDesktop) void {
        _ = TerminateJobObject(self.job, 1);
    }

    fn worker(self: *VirtualDesktop) void {
        const bound = SetThreadDesktop(self.desktop) != 0;
        if (bound) {
            self.uia = Uia.init(self.alloc);
            self.uia.virtual_desktop = true;
        }
        self.mutex.lockUncancelable(self.io);
        self.startup_error = if (bound) null else error.PermissionDenied;
        self.ready = true;
        self.changed.broadcast(self.io);
        if (!bound) {
            self.mutex.unlock(self.io);
            return;
        }
        while (true) {
            while (self.pending == null and !self.stopping) self.changed.waitUncancelable(self.io, &self.mutex);
            if (self.stopping) break;
            const job = self.pending.?;
            self.mutex.unlock(self.io);
            job.run(self, job.ctx) catch |err| {
                job.failure = err;
            };
            self.mutex.lockUncancelable(self.io);
            if (job.controller) {
                self.controller_in_flight = false;
                self.last_controller_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
            }
            job.done = true;
            self.pending = null;
            self.changed.broadcast(self.io);
        }
        self.mutex.unlock(self.io);
        self.releaseOnWorker() catch {};
        inline for (.{ &self.canvas, &self.layer }) |surface| if (surface.*) |*dib| dib.deinit();
        self.uia.deinit();
    }

    fn submit(self: *VirtualDesktop, job: *Job) !void {
        return self.submitWith(job, .controller);
    }

    /// Preview captures yield to controller work; preview pointer input keeps
    /// input priority without extending the controller activity cooldown.
    fn submitWith(self: *VirtualDesktop, job: *Job, priority: enum { controller, pointer, preview }) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (priority == .controller) self.controller_waiting += 1;
        while (!self.stopping and !(if (job.cancel) |cancel| cancel.load(.acquire) else false) and
            (self.pending != null or (priority == .preview and self.controller_waiting != 0)))
            self.changed.waitUncancelable(self.io, &self.mutex);
        if (priority == .controller) self.controller_waiting -= 1;
        if (self.stopping or (if (job.cancel) |cancel| cancel.load(.acquire) else false)) {
            self.changed.broadcast(self.io);
            return error.Cancelled;
        }
        job.controller = priority == .controller;
        if (job.controller) self.controller_in_flight = true;
        self.pending = job;
        self.changed.broadcast(self.io);
        while (!job.done) self.changed.waitUncancelable(self.io, &self.mutex);
        if (job.failure) |err| return err;
    }

    pub fn controllerRecentlyActive(self: *VirtualDesktop, now_ms: i64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return controllerRecent(self.controller_in_flight or self.controller_waiting != 0, self.last_controller_ms, now_ms);
    }

    /// Also wakes a preview submission waiting behind a controller job.
    pub fn cancelPreview(self: *VirtualDesktop, cancel: *std.atomic.Value(bool)) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        cancel.store(true, .release);
        self.changed.broadcast(self.io);
    }

    pub fn beginSession(self: *VirtualDesktop, pids: []const u32, display: protocol.Display, control: *const Control) !void {
        const Context = struct {
            pids: []const u32,
            display: protocol.Display,
            control: *const Control,
            fn run(desktop: *VirtualDesktop, raw: *anyopaque) !void {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                try ctx.control.check();
                try desktop.releaseOnWorker();
                const copied = try desktop.alloc.dupe(u32, ctx.pids);
                desktop.alloc.free(desktop.protected_pids);
                desktop.protected_pids = copied;
                desktop.display = ctx.display;
                if (!desktop.display.frame.contains(desktop.position)) desktop.position = .{ .x = ctx.display.frame.x, .y = ctx.display.frame.y };
                const serial = desktop.uia.serial;
                desktop.uia.deinit();
                desktop.uia = Uia.init(desktop.alloc);
                desktop.uia.serial = serial;
                desktop.uia.virtual_desktop = true;
                // The hidden desktop outlives sessions, and so does its notion
                // of the focused window; only drop it once the window is gone.
                if (desktop.active_window) |id| {
                    const hwnd: Handle = @ptrFromInt(id);
                    if (IsWindow(hwnd) == 0 or !desktop.member(hwnd)) desktop.active_window = null;
                }
            }
        };
        var context: Context = .{ .pids = pids, .display = display, .control = control };
        var job: Job = .{ .ctx = &context, .run = Context.run };
        try self.submit(&job);
    }

    pub fn releaseAll(self: *VirtualDesktop) !void {
        var job: Job = .{ .ctx = self, .run = struct {
            fn run(desktop: *VirtualDesktop, _: *anyopaque) !void {
                try desktop.releaseOnWorker();
            }
        }.run };
        try self.submit(&job);
    }

    fn releaseOnWorker(self: *VirtualDesktop) !void {
        var failure: ?anyerror = null;
        for (self.button_targets, 0..) |hwnd, index| if (hwnd != null) {
            self.button(@enumFromInt(index), true) catch |err| {
                self.button_targets[index] = null;
                failure = err;
            };
        };
        if (failure) |err| return err;
    }

    pub fn execute(self: *VirtualDesktop, alloc: Allocator, op: protocol.Op, control: *const Control) !protocol.Result {
        try control.check();
        if (op == .act) try rejectUnsafeInput(op.act);
        if (comptime @import("builtin").os.tag != .windows) return error.Unsupported;
        const Context = struct {
            alloc: Allocator,
            op: protocol.Op,
            control: *const Control,
            result: protocol.Result = undefined,
            fn run(desktop: *VirtualDesktop, raw: *anyopaque) !void {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                ctx.result = try desktop.executeOnWorker(ctx.alloc, ctx.op, ctx.control);
            }
        };
        var context: Context = .{ .alloc = alloc, .op = op, .control = control };
        var job: Job = .{ .ctx = &context, .run = Context.run };
        try self.submit(&job);
        return context.result;
    }

    /// Return caller-owned, masked RGB8 pixels on the desktop-bound worker.
    pub fn sample(self: *VirtualDesktop, alloc: Allocator, args: protocol.Capture, control: *const Control) !image.Image {
        try control.check();
        if (comptime @import("builtin").os.tag != .windows) return error.Unsupported;
        const Context = struct {
            alloc: Allocator,
            args: protocol.Capture,
            control: *const Control,
            result: image.Image = undefined,
            fn run(desktop: *VirtualDesktop, raw: *anyopaque) !void {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                const frame = try desktop.captureOnWorker(ctx.alloc, ctx.args, ctx.control);
                defer ctx.alloc.free(frame.pixels);
                ctx.result = try image.resizeBgra(ctx.alloc, frame.pixels, frame.width, frame.height, ctx.args.max_long_edge, ctx.args.max_pixels, ctx.control);
            }
        };
        var context: Context = .{ .alloc = alloc, .args = args, .control = control };
        var job: Job = .{ .ctx = &context, .run = Context.run };
        try self.submit(&job);
        return context.result;
    }

    pub fn nextSnapshot(self: *VirtualDesktop) !u32 {
        if (comptime @import("builtin").os.tag != .windows) return error.Unsupported;
        const Context = struct {
            result: u32 = undefined,
            fn run(desktop: *VirtualDesktop, raw: *anyopaque) !void {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                ctx.result = try desktop.uia.nextSnapshot();
            }
        };
        var context: Context = .{};
        var job: Job = .{ .ctx = &context, .run = Context.run };
        try self.submit(&job);
        return context.result;
    }

    fn captureOnWorker(self: *VirtualDesktop, alloc: Allocator, args: protocol.Capture, control: *const Control) !Frame {
        try control.check();
        if (args.display) |id| if (id != self.display.id) return error.NoDisplay;
        if (args.max_long_edge == 0 or args.max_pixels == 0) return error.BadRequest;
        const observation = control.observation(12_000);
        const source = args.region orelse self.display.frame;
        if (!containsRect(self.display.frame, source)) return error.OutOfBounds;
        return self.composeOnWorker(alloc, source, source.width + source.height, std.math.maxInt(u32), &observation, false);
    }

    fn executeOnWorker(self: *VirtualDesktop, alloc: Allocator, op: protocol.Op, control: *const Control) !protocol.Result {
        try control.check();
        return switch (op) {
            // The hidden desktop has no foreground window; report the window
            // that receives default keyboard input as focused.
            .windows => |args| .{ .windows = try windows.desktopWindows(alloc, args.all, self.protected_pids, if (self.active_window) |id| @ptrFromInt(id) else null, self.job) },
            .capture => |args| blk: {
                const observation = control.observation(12_000);
                const frame = try self.captureOnWorker(alloc, args, &observation);
                defer alloc.free(frame.pixels);
                break :blk .{ .image = try windows.encodeCapture(alloc, frame.pixels, frame.source, args, &observation) };
            },
            .tree => |args| blk: {
                const hwnd = try self.target(args.window);
                break :blk .{ .tree = try self.uia.tree(alloc, args, hwnd, self.protected_pids, control) };
            },
            .act => |action| try self.act(alloc, action, control),
            .release_all, .shutdown => blk: {
                try self.releaseOnWorker();
                break :blk .{ .done = .{} };
            },
            .cancel => .{ .done = .{} },
            .hello => error.BadRequest,
            .settle, .observe => error.Unsupported,
        };
    }

    pub fn composeFrame(self: *VirtualDesktop, alloc: Allocator, max_width: u32, max_height: u32, cancel: *std.atomic.Value(bool)) !Frame {
        const Context = struct {
            alloc: Allocator,
            width: u32,
            height: u32,
            cancel: *std.atomic.Value(bool),
            result: Frame = undefined,
            fn run(desktop: *VirtualDesktop, raw: *anyopaque) !void {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                const control: Control = .{ .io = desktop.io, .cancel = ctx.cancel, .deadline = std.Io.Timestamp.now(desktop.io, .awake).addDuration(.fromSeconds(10)) };
                const size = fitPreview(desktop.display.frame, ctx.width, ctx.height);
                ctx.result = try desktop.composeOnWorker(ctx.alloc, desktop.display.frame, @max(size.width, size.height), size.width * size.height, &control, true);
            }
        };
        if (max_width == 0 or max_height == 0) return error.BadRequest;
        var context: Context = .{ .alloc = alloc, .width = max_width, .height = max_height, .cancel = cancel };
        var job: Job = .{ .ctx = &context, .run = Context.run, .cancel = cancel };
        try self.submitWith(&job, .preview);
        return context.result;
    }

    fn composeOnWorker(self: *VirtualDesktop, alloc: Allocator, source: protocol.Rect, edge: u32, max_pixels: u32, control: *const Control, preview: bool) !Frame {
        if (edge == 0 or max_pixels == 0) return error.BadRequest;
        try validateSize(source.width, source.height);
        // Compose straight into an output-sized canvas: each window is scaled
        // from its own layer, so no full-resolution desktop surface is cleared
        // or downscaled per frame (about 20 ms and 45-70 ms at 4K).
        const size = scaledSize(source, edge, max_pixels);
        const canvas = try reuse(&self.canvas, size.width, size.height);
        @memset(canvas.pixels, 0x30);
        const scaling = size.width != source.width or size.height != source.height;
        // HALFTONE averages source pixels; COLORONCOLOR drops rows and
        // columns, which made small text unreadable in the preview.
        _ = SetStretchBltMode(canvas.dc, 4);
        _ = SetBrushOrgEx(canvas.dc, 0, 0, null);
        // Preview paints front to back and clips successful layers out of the
        // canvas. Covered windows then need neither a probe nor PrintWindow.
        // Controller capture retains its full-fidelity back-to-front path.
        const saved_dc = if (preview) SaveDC(canvas.dc) else 0;
        if (preview and saved_dc == 0) return error.Internal;
        defer if (preview) {
            _ = RestoreDC(canvas.dc, saved_dc);
        };
        var stack: std.ArrayList(Handle) = .empty;
        defer stack.deinit(alloc);
        var window = GetTopWindow(null);
        while (window != null) : (window = GetWindow(window, 2)) {
            try control.check();
            if (stack.items.len == 4096) return error.Unsupported;
            if (IsWindowVisible(window) == 0 or IsIconic(window) != 0 or helperOverlay(window)) continue;
            try stack.append(alloc, window);
        }
        for (0..stack.items.len) |order| {
            try control.check();
            const hwnd = stack.items[if (preview) order else stack.items.len - order - 1];
            const previous = SetThreadDpiAwarenessContext(GetWindowDpiAwarenessContext(hwnd));
            defer if (previous != null) {
                _ = SetThreadDpiAwarenessContext(previous);
            };
            var rect: Rect = undefined;
            if (GetWindowRect(hwnd, &rect) == 0) continue;
            const bounds = fromRect(rect);
            if (!intersects(source, bounds)) continue;
            const placed = mapRect(bounds, source, size.width, size.height);
            const clip: Rect = .{ .left = placed.x, .top = placed.y, .right = placed.x + @as(i32, @intCast(placed.width)), .bottom = placed.y + @as(i32, @intCast(placed.height)) };
            if (preview and RectVisible(canvas.dc, &clip) == 0) continue;
            if (self.protected(hwnd)) {
                if (preview) {
                    if (PatBlt(canvas.dc, placed.x, placed.y, @intCast(placed.width), @intCast(placed.height), 0x00000042) == 0) return error.Internal;
                    if (ExcludeClipRect(canvas.dc, clip.left, clip.top, clip.right, clip.bottom) == 0) return error.Internal;
                } else paint(canvas.pixels, .{ .x = 0, .y = 0, .width = size.width, .height = size.height }, placed);
                continue;
            }
            if (IsHungAppWindow(hwnd) != 0 or SendMessageTimeoutW(hwnd, 0, 0, 0, 2, 250, null) == 0) {
                OutputDebugStringW(std.unicode.utf8ToUtf16LeStringLiteral("reirin: skipped unresponsive hidden-desktop window\n"));
                continue;
            }
            validateSize(bounds.width, bounds.height) catch continue;
            // The layer only grows, so steady frames reuse it; the window
            // renders into its top-left corner and only that part is copied.
            const layer = if (self.layer) |*dib| if (dib.width >= bounds.width and dib.height >= bounds.height) dib else try reuse(&self.layer, @max(bounds.width, dib.width), @max(bounds.height, dib.height)) else try reuse(&self.layer, bounds.width, bounds.height);
            // A responsiveness probe cannot remove the race where the target
            // hangs inside PrintWindow. Native verification must cover this API.
            if (PrintWindow(hwnd, layer.dc, 2) == 0) continue;
            const copied = if (scaling)
                StretchBlt(canvas.dc, placed.x, placed.y, @intCast(placed.width), @intCast(placed.height), layer.dc, 0, 0, @intCast(bounds.width), @intCast(bounds.height), 0x00cc0020)
            else
                BitBlt(canvas.dc, placed.x, placed.y, @intCast(bounds.width), @intCast(bounds.height), layer.dc, 0, 0, 0x00cc0020);
            if (copied == 0) return error.Internal;
            if (preview and ExcludeClipRect(canvas.dc, clip.left, clip.top, clip.right, clip.bottom) == 0) return error.Internal;
        }
        if (GdiFlush() == 0) return error.Internal;
        try control.check();
        return .{ .pixels = try alloc.dupe(u8, canvas.pixels), .width = size.width, .height = size.height, .source = source };
    }

    pub fn pointer(self: *VirtualDesktop, event: PointerEvent) !void {
        const Context = struct {
            event: PointerEvent,
            fn run(desktop: *VirtualDesktop, raw: *anyopaque) !void {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                const at = ctx.event.at;
                // Keyboard goes to the hidden app's focused control, the window
                // the user last clicked; it never depends on the pointer.
                switch (ctx.event.kind) {
                    .key => return desktop.chord(try desktop.keyboardTarget(null), ctx.event.modifiers, ctx.event.code),
                    .char => return post(try desktop.keyboardTarget(null), 0x102, ctx.event.code, 1),
                    else => {},
                }
                // While the left button is held, moves and the release follow
                // the pressed window like real mouse capture, so drag-select and
                // slider drags keep working when the pointer leaves it.
                if (desktop.button_targets[0]) |held| switch (ctx.event.kind) {
                    .move, .left_up => {
                        if (IsWindow(held) == 0) {
                            desktop.button_targets[0] = null;
                            return;
                        }
                        desktop.position = at;
                        try desktop.mouseMessage(held, 0x200, desktop.mouseFlags(), at);
                        if (ctx.event.kind == .left_up) try desktop.button(.left, true);
                        return;
                    },
                    // The preview lost the release (focus change, capture loss);
                    // finish the stale press before starting anything new.
                    else => try desktop.button(.left, true),
                };
                switch (ctx.event.kind) {
                    .leave => return desktop.leaveOnWorker(),
                    .left_up => return, // release without a forwarded press
                    else => {},
                }
                errdefer desktop.releaseOnWorker() catch {};
                const hwnd = try desktop.pointTarget(at, null);
                // Crossing into another window ends hover state in the old one.
                if (desktop.hover_window != null and desktop.hover_window != hwnd) try desktop.leaveOnWorker();
                desktop.hover_window = hwnd;
                try desktop.move(at, hwnd);
                switch (ctx.event.kind) {
                    .move, .leave, .left_up, .key, .char => {},
                    .left_down => try desktop.button(.left, false),
                    // Windows sends the second press of a double-click as
                    // WM_LBUTTONDBLCLK; the matching release arrives as left_up.
                    .left_double => {
                        desktop.button_targets[0] = hwnd;
                        try desktop.mouseMessage(hwnd, 0x203, desktop.mouseFlags(), at);
                    },
                    .right_click => {
                        try desktop.button(.right, false);
                        try desktop.button(.right, true);
                    },
                    .wheel => try post(hwnd, 0x20a, try wheelParam(ctx.event.wheel_dy, desktop.mouseFlags()), try coordinates(at)),
                }
            }
        };
        var context: Context = .{ .event = event };
        var job: Job = .{ .ctx = &context, .run = Context.run };
        try self.submitWith(&job, .pointer);
    }

    /// Posts WM_MOUSELEAVE to the last hovered window so it drops hover state.
    /// Chromium and common controls request this via TrackMouseEvent, which
    /// posted input never triggers on its own.
    fn leaveOnWorker(self: *VirtualDesktop) !void {
        const hwnd = self.hover_window orelse return;
        self.hover_window = null;
        if (IsWindow(hwnd) == 0) return;
        try post(hwnd, 0x2a3, 0, 0);
    }

    fn protected(self: *VirtualDesktop, hwnd: Handle) bool {
        var pid: u32 = 0;
        _ = GetWindowThreadProcessId(hwnd, &pid);
        return std.mem.findScalar(u32, self.protected_pids, pid) != null;
    }

    fn member(self: *VirtualDesktop, hwnd: Handle) bool {
        if (!(windows.windowInJob(hwnd, self.job) catch false)) return false;
        var current = GetTopWindow(null);
        var count: usize = 0;
        while (current != null and count < 4096) : ({
            current = GetWindow(current, 2);
            count += 1;
        }) {
            if (current == hwnd) return true;
        }
        return false;
    }

    fn target(self: *VirtualDesktop, id: ?u64) !Handle {
        const value = id orelse self.active_window orelse return error.NoSuchWindow;
        const hwnd: Handle = if (value == 0) null else @ptrFromInt(value);
        if (hwnd == null or IsWindow(hwnd) == 0 or !self.member(hwnd)) return error.NoSuchWindow;
        if (self.protected(hwnd)) return error.ProtectedTarget;
        try windows.checkIntegrity(hwnd);
        return hwnd;
    }

    fn pointTarget(self: *VirtualDesktop, at: protocol.Point, id: ?u64) !Handle {
        if (!self.display.frame.contains(at)) return error.OutOfBounds;
        var target_window = WindowFromPoint(.{ .x = at.x, .y = at.y });
        const root = GetAncestor(target_window, 2);
        if (root == null or !self.member(root)) return error.NoSuchWindow;
        _ = try self.target(@intFromPtr(root.?));
        if (id) |expected| if (@intFromPtr(root.?) != expected) return error.TargetOccluded;
        if (self.protected(target_window)) return error.ProtectedTarget;
        for (0..64) |_| {
            var local: Point = .{ .x = at.x, .y = at.y };
            if (ScreenToClient(target_window, &local) == 0) return error.NoSuchWindow;
            const child = ChildWindowFromPointEx(target_window, local, 1 | 2 | 4);
            if (child == null or child == target_window) break;
            if (self.protected(child)) return error.ProtectedTarget;
            target_window = child;
        }
        try windows.checkIntegrity(target_window);
        self.active_window = @intFromPtr(root.?);
        return target_window;
    }

    fn mouseFlags(self: *VirtualDesktop) usize {
        var flags: usize = 0;
        const masks = [_]usize{ 1, 2, 0x10, 0x20, 0x40 };
        for (self.button_targets, masks) |target_window, mask| if (target_window != null) {
            flags |= mask;
        };
        return flags;
    }

    fn mouseMessage(self: *VirtualDesktop, hwnd: Handle, message: u32, flags: usize, at: protocol.Point) !void {
        _ = self;
        var local: Point = .{ .x = at.x, .y = at.y };
        if (ScreenToClient(hwnd, &local) == 0) return error.NoSuchWindow;
        try post(hwnd, message, flags, try coordinates(.{ .x = local.x, .y = local.y }));
    }

    fn move(self: *VirtualDesktop, at: protocol.Point, hwnd: Handle) !void {
        self.position = at;
        self.active_window = @intFromPtr(GetAncestor(hwnd, 2).?);
        try self.mouseMessage(hwnd, 0x200, self.mouseFlags(), at);
    }

    fn button(self: *VirtualDesktop, which: protocol.Button, up: bool) !void {
        const index = @intFromEnum(which);
        if (!up and self.button_targets[index] != null) return;
        const hwnd = if (up) self.button_targets[index] else try self.pointTarget(self.position, self.active_window);
        if (hwnd == null) return;
        if (self.protected(hwnd)) return error.ProtectedTarget;
        const root = GetAncestor(hwnd, 2);
        if (root != null) _ = try self.target(@intFromPtr(root.?));
        const messages = [_][2]u32{ .{ 0x201, 0x202 }, .{ 0x204, 0x205 }, .{ 0x207, 0x208 }, .{ 0x20b, 0x20c }, .{ 0x20b, 0x20c } };
        if (!up) self.button_targets[index] = hwnd;
        var flags = self.mouseFlags();
        if (up) {
            const masks = [_]usize{ 1, 2, 0x10, 0x20, 0x40 };
            flags &= ~masks[index];
        }
        if (which == .back or which == .forward) flags |= @as(usize, if (which == .back) 1 else 2) << 16;
        try self.mouseMessage(hwnd, messages[index][@intFromBool(up)], flags, self.position);
        if (up) self.button_targets[index] = null;
    }

    fn act(self: *VirtualDesktop, alloc: Allocator, action: protocol.Action, control: *const Control) !protocol.Result {
        if (action == .cursor) return .{ .cursor = self.position };
        if (action == .focus) return error.VirtualFocusUnsupported;
        if (action == .launch) return .{ .done = .{ .window = try self.launch(alloc, action.launch, control) } };
        if (action == .wait) {
            try control.sleep(action.wait.ms);
            return .{ .done = .{} };
        }
        if (action == .element) {
            const id = try self.uia.window(action.element.snapshot);
            const target_window = try self.target(id);
            const located = try self.uia.act(action.element, target_window, self.protected_pids, control);
            // Later type/key without an explicit window go where the user acted.
            if (action.element.kind != .locate) self.active_window = id;
            return .{ .done = .{ .window = id, .frame = located } };
        }
        errdefer self.releaseOnWorker() catch {};
        switch (action) {
            .move => |a| {
                var recipient: Handle = null;
                for (self.button_targets) |held| if (held != null) {
                    const root = GetAncestor(held, 2);
                    if (root == null) return error.NoSuchWindow;
                    _ = try self.target(@intFromPtr(root.?));
                    if (a.window) |id| if (id != @intFromPtr(root.?)) return error.TargetOccluded;
                    if (!self.display.frame.contains(a.at)) return error.OutOfBounds;
                    if (self.protected(held)) return error.ProtectedTarget;
                    try windows.checkIntegrity(held);
                    recipient = held;
                    break;
                };
                try self.move(a.at, recipient orelse try self.pointTarget(a.at, a.window));
            },
            .click => |a| {
                if (a.count < 1 or a.count > 3) return error.BadRequest;
                const hwnd = try self.pointTarget(a.at, a.window);
                try self.move(a.at, hwnd);
                for (0..a.count) |index| {
                    try control.check();
                    if (index == 1 and a.button == .left) {
                        self.button_targets[0] = hwnd;
                        try self.mouseMessage(hwnd, 0x203, self.mouseFlags(), a.at);
                    } else try self.button(a.button, false);
                    try self.button(a.button, true);
                }
            },
            .mouse_down => |a| {
                const root = try self.target(a.window);
                _ = try self.pointTarget(self.position, @intFromPtr(root.?));
                try self.button(a.button, false);
            },
            .mouse_up => |a| {
                if (a.window) |id| _ = try self.target(id);
                try self.button(a.button, true);
            },
            .drag => |a| {
                if (a.path.len < 2 or a.path.len > protocol.max_drag_points) return error.BadRequest;
                const hwnd = try self.pointTarget(a.path[0], a.window);
                try self.move(a.path[0], hwnd);
                try self.button(a.button, false);
                defer self.releaseOnWorker() catch {};
                for (a.path[1..]) |at| {
                    try control.check();
                    if (!self.display.frame.contains(at)) return error.OutOfBounds;
                    _ = try self.target(self.active_window);
                    try self.move(at, hwnd);
                    try control.sleep(20);
                }
                try self.button(a.button, true);
            },
            .scroll => |a| {
                const hwnd = try self.pointTarget(a.at, a.window);
                try self.move(a.at, hwnd);
                const dy = std.math.mul(i32, a.dy, -120) catch return error.BadRequest;
                const dx = std.math.mul(i32, a.dx, 120) catch return error.BadRequest;
                if (dy != 0) try post(hwnd, 0x20a, try wheelParam(dy, self.mouseFlags()), try coordinates(a.at));
                if (dx != 0) try post(hwnd, 0x20e, try wheelParam(dx, self.mouseFlags()), try coordinates(a.at));
            },
            .type => |a| {
                if (a.text.len > protocol.max_text_bytes) return error.BadRequest;
                const hwnd = try self.keyboardTarget(a.window);
                const units = std.unicode.utf8ToUtf16LeAlloc(alloc, a.text) catch return error.BadRequest;
                defer alloc.free(units);
                for (units) |unit| {
                    try control.check();
                    try post(hwnd, 0x102, unit, 1);
                }
            },
            .key => |a| {
                if (a.keys.len == 0 or a.repeat == 0 or a.repeat > 100) return error.BadRequest;
                const parsed = try parseChord(a.keys);
                const hwnd = try self.keyboardTarget(a.window);
                for (0..a.repeat) |_| {
                    try control.check();
                    try self.chord(hwnd, parsed.modifiers, parsed.key);
                }
            },
            else => unreachable,
        }
        return .{ .done = .{ .window = self.active_window } };
    }

    /// Delivers one key press with `modifiers` held. Apps read modifier state
    /// from their thread's keyboard state (GetKeyState), not from the message,
    /// so the worker attaches to the target thread and sets that state while
    /// the press is handled. This touches only the hidden app's input queue;
    /// the user's real keyboard belongs to a different thread.
    fn chord(self: *VirtualDesktop, hwnd: Handle, modifiers: ModifierSet, key: u16) !void {
        _ = self;
        if (modifiers.count() == 0) return postKey(hwnd, key);
        const target_thread = GetWindowThreadProcessId(hwnd, null);
        const own = GetCurrentThreadId();
        if (target_thread == 0 or target_thread == own or AttachThreadInput(own, target_thread, 1) == 0) return error.FocusFailed;
        defer _ = AttachThreadInput(own, target_thread, 0);
        var state: [256]u8 = undefined;
        if (GetKeyboardState(&state) == 0) return error.FocusFailed;
        const saved = state;
        defer _ = SetKeyboardState(&saved);
        var iterator = modifiers.iterator();
        while (iterator.next()) |modifier| for (modifierKeys(modifier)) |vk| {
            state[vk] = 0x80;
        };
        if (SetKeyboardState(&state) == 0) return error.FocusFailed;
        // Sent, not posted: a target handles sent messages before its posted
        // queue, so a posted key would run after this restores the state and
        // Ctrl+A would type "a". Sent keys also bypass the app's
        // TranslateMessage, so a chord never types its letter.
        iterator = modifiers.iterator();
        while (iterator.next()) |modifier| try sendKeyEdge(hwnd, modifierKeys(modifier)[0], .down);
        try sendKeyEdge(hwnd, key, .down);
        try sendKeyEdge(hwnd, key, .up);
        iterator = modifiers.iterator();
        while (iterator.next()) |modifier| try sendKeyEdge(hwnd, modifierKeys(modifier)[0], .up);
    }

    fn keyboardTarget(self: *VirtualDesktop, id: ?u64) !Handle {
        const root = try self.target(id);
        self.active_window = @intFromPtr(root.?);
        // Query the hidden thread's focused control without changing focus.
        var info: GuiThreadInfo = .{};
        const thread_id = GetWindowThreadProcessId(root, null);
        if (GetGUIThreadInfo(thread_id, &info) != 0 and info.focus != null and GetAncestor(info.focus, 2) == root) {
            if (self.protected(info.focus)) return error.ProtectedTarget;
            try windows.checkIntegrity(info.focus);
            return info.focus;
        }
        // Apps without a focused child still receive messages at the last hit.
        if (self.display.frame.contains(self.position)) {
            const child = self.pointTarget(self.position, self.active_window) catch return root;
            return child;
        }
        return root;
    }

    fn launch(self: *VirtualDesktop, alloc: Allocator, args: protocol.Launch, control: *const Control) !u64 {
        try validateLaunchApp(args.app);
        const app = try std.unicode.utf8ToUtf16LeAllocZ(alloc, args.app);
        defer alloc.free(app);
        var resolved: [32768]u16 = undefined;
        const length = try resolveExecutable(alloc, app, &resolved);
        const path = try std.unicode.utf16LeToUtf8Alloc(alloc, resolved[0..length]);
        defer alloc.free(path);
        try validateLaunchApp(path);
        try rejectConsole(self.io, path);
        const browser = chromiumName(args.app);
        const browser_profile: ?[]u8 = if (browser) |name| try std.fs.path.join(alloc, &.{ self.profile, name }) else null;
        defer if (browser_profile) |directory| alloc.free(directory);
        const profile: []const u8 = if (browser_profile) |directory| directory else self.profile;
        const line = try launchCommand(alloc, args, profile);
        defer alloc.free(line);
        if (browser_profile != null) try std.Io.Dir.cwd().createDirPath(self.io, profile);
        const command = try std.unicode.utf8ToUtf16LeAllocZ(alloc, line);
        defer alloc.free(command);
        const short_name = try std.unicode.utf16LeToUtf8Alloc(alloc, self.desktop_name);
        defer alloc.free(short_name);
        const desktop_text = try std.fmt.allocPrint(alloc, "WinSta0\\{s}", .{short_name});
        defer alloc.free(desktop_text);
        const desktop_name = try std.unicode.utf8ToUtf16LeAllocZ(alloc, desktop_text);
        defer alloc.free(desktop_name);
        var startup: StartupInfo = .{ .desktop = desktop_name.ptr };
        var process: ProcessInfo = undefined;
        var previous_windows: std.ArrayList(Handle) = .empty;
        defer previous_windows.deinit(alloc);
        var existing = GetTopWindow(null);
        while (existing != null) : (existing = GetWindow(existing, 2)) {
            if (previous_windows.items.len == 4096) return error.Unsupported;
            try previous_windows.append(alloc, existing);
        }
        // Each launch has a nested job, so failure kills only this launch tree.
        const launch_job = try createJob();
        var retain_job = false;
        defer if (!retain_job) {
            _ = TerminateJobObject(launch_job, 1);
            _ = CloseHandle(launch_job);
        };
        if (CreateProcessW(resolved[0..length :0].ptr, command.ptr, null, null, 0, 4, null, null, &startup, &process) == 0) return error.PermissionDenied;
        defer _ = CloseHandle(process.thread);
        defer _ = CloseHandle(process.process);
        errdefer {
            _ = TerminateProcess(process.process, 1);
            _ = TerminateJobObject(launch_job, 1);
            self.closeExternalLaunchWindows(previous_windows.items, control) catch {};
        }
        if (AssignProcessToJobObject(self.job, process.process) == 0 or AssignProcessToJobObject(launch_job, process.process) == 0) return error.PermissionDenied;
        if (ResumeThread(process.thread) == std.math.maxInt(u32)) return error.Internal;
        const deadline = std.Io.Timestamp.now(self.io, .awake).addDuration(.fromSeconds(10));
        while (std.Io.Timestamp.now(self.io, .awake).nanoseconds < deadline.nanoseconds) {
            try control.check();
            var hwnd = GetTopWindow(null);
            while (hwnd != null) : (hwnd = GetWindow(hwnd, 2)) {
                if (helperOverlay(hwnd)) continue;
                // VCL/Kirikiri can show a zero-area TApplication helper before
                // its owned main frame. Wait for a window observation can list.
                if ((windows.desktopWindowFrame(hwnd, false) catch null) == null) continue;
                if (std.mem.findScalar(Handle, previous_windows.items, hwnd) != null) continue;
                var pid: u32 = 0;
                _ = GetWindowThreadProcessId(hwnd, &pid);
                const owner = OpenProcess(0x1000, 0, pid) orelse continue;
                defer _ = CloseHandle(owner);
                var member_process: i32 = 0;
                if (IsProcessInJob(owner, launch_job, &member_process) == 0) continue;
                if (member_process == 0) {
                    // Chromium can forward to an existing hidden instance. Admit
                    // only a new HWND from the exact same executable in our job.
                    if (IsProcessInJob(owner, self.job, &member_process) == 0 or member_process == 0) continue;
                    var owner_path: [32768]u16 = undefined;
                    var owner_length: u32 = owner_path.len;
                    if (QueryFullProcessImageNameW(owner, 0, &owner_path, &owner_length) == 0 or
                        !equalWidePath(owner_path[0..owner_length], resolved[0..length])) continue;
                }
                _ = try self.target(@intFromPtr(hwnd.?));
                // Keep the nested kill-on-close job until desktop teardown.
                try self.launch_jobs.append(self.alloc, launch_job);
                retain_job = true;
                self.active_window = @intFromPtr(hwnd.?);
                return self.active_window.?;
            }
            try control.sleep(50);
        }
        return error.LaunchWindowTimeout;
    }

    /// COM factories can create hidden-desktop windows outside the launch job.
    /// Close only their new HWNDs, never their potentially shared processes.
    fn closeExternalLaunchWindows(self: *VirtualDesktop, previous_windows: []const Handle, control: *const Control) !void {
        const deadline = std.Io.Timestamp.now(self.io, .awake).addDuration(.fromSeconds(2));
        var posted: [4096]Handle = undefined;
        var posted_count: usize = 0;
        while (true) {
            var pending = false;
            var hwnd = GetTopWindow(null);
            while (hwnd != null) : (hwnd = GetWindow(hwnd, 2)) {
                if (helperOverlay(hwnd) or std.mem.findScalar(Handle, previous_windows, hwnd) != null) continue;
                if (windows.windowInJob(hwnd, self.job) catch continue) continue;
                pending = true;
                if (std.mem.findScalar(Handle, posted[0..posted_count], hwnd) == null) {
                    _ = PostMessageW(hwnd, 0x10, 0, 0); // WM_CLOSE
                    if (posted_count < posted.len) {
                        posted[posted_count] = hwnd;
                        posted_count += 1;
                    }
                }
            }
            if (!pending) return;
            // Always attempt the first close pass, even if launch was cancelled;
            // waiting for shutdown must still respect cancellation/deadlines.
            try control.check();
            if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= deadline.nanoseconds) return;
            try control.sleep(50);
        }
    }
};

const Dib = struct {
    dc: Handle,
    bitmap: Handle,
    previous: Handle,
    pixels: []u8,
    width: u32,
    height: u32,
    fn init(width: u32, height: u32) !Dib {
        try validateSize(width, height);
        const dc = CreateCompatibleDC(null) orelse return error.Internal;
        errdefer _ = DeleteDC(dc);
        const info: BitmapInfo = .{ .width = @intCast(width), .height = -@as(i32, @intCast(height)) };
        var bits: ?[*]u8 = null;
        const bitmap = CreateDIBSection(null, &info, 0, &bits, null, 0) orelse return error.Internal;
        return .{ .dc = dc, .bitmap = bitmap, .previous = SelectObject(dc, bitmap), .pixels = bits.?[0 .. @as(usize, width) * height * 4], .width = width, .height = height };
    }
    fn deinit(self: *Dib) void {
        _ = SelectObject(self.dc, self.previous);
        _ = DeleteObject(self.bitmap);
        _ = DeleteDC(self.dc);
    }
};

/// Returns a surface of exactly `width`x`height`, reallocating only on change.
fn reuse(slot: *?Dib, width: u32, height: u32) !*Dib {
    if (slot.*) |*dib| {
        if (dib.width == width and dib.height == height) return dib;
        dib.deinit();
        slot.* = null;
    }
    slot.* = try Dib.init(width, height);
    return &slot.*.?;
}

fn createJob() !Handle {
    const job = CreateJobObjectW(null, null) orelse return error.PermissionDenied;
    errdefer _ = CloseHandle(job);
    const limits: JobLimits = .{};
    if (SetInformationJobObject(job, 9, &limits, @sizeOf(JobLimits)) == 0) return error.PermissionDenied;
    return job;
}

fn rejectConsole(io: std.Io, path: []const u8) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var dos: [64]u8 = undefined;
    if (try file.readPositionalAll(io, &dos, 0) != dos.len or !std.mem.eql(u8, dos[0..2], "MZ")) return error.Unsupported;
    const offset = std.mem.readInt(u32, dos[60..64], .little);
    var pe: [94]u8 = undefined;
    if (try file.readPositionalAll(io, &pe, offset) != pe.len or !std.mem.eql(u8, pe[0..4], "PE\x00\x00")) return error.Unsupported;
    const magic = std.mem.readInt(u16, pe[24..26], .little);
    if ((magic != 0x10b and magic != 0x20b) or std.mem.readInt(u16, pe[20..22], .little) < 70) return error.Unsupported;
    // IMAGE_OPTIONAL_HEADER.Subsystem has the same offset in PE32 and PE32+.
    const subsystem = std.mem.readInt(u16, pe[92..94], .little);
    if (subsystem != 2) return error.ConsoleLaunchUnsupported;
}

fn helperOverlay(hwnd: Handle) bool {
    var name: [128]u16 = undefined;
    const length = GetClassNameW(hwnd, &name, name.len);
    if (length <= 0) return false;
    const class = name[0..@intCast(length)];
    // Windows' per-process input indicator surfaces render solid black under
    // PrintWindow and would cover the app beneath them in the composed frame.
    return std.mem.eql(u16, class, std.unicode.utf8ToUtf16LeStringLiteral("UAC_InputIndicatorOverlayWnd")) or
        std.mem.eql(u16, class, std.unicode.utf8ToUtf16LeStringLiteral("UAC Input Indicator"));
}

fn validateSize(width: u32, height: u32) !void {
    if (width == 0 or height == 0 or width > 32768 or height > 32768 or @as(u64, width) * height > 64 * 1024 * 1024) return error.Unsupported;
}
fn fromRect(rect: Rect) protocol.Rect {
    return .{ .x = rect.left, .y = rect.top, .width = @intCast(@max(0, @as(i64, rect.right) - rect.left)), .height = @intCast(@max(0, @as(i64, rect.bottom) - rect.top)) };
}
fn intersects(a: protocol.Rect, b: protocol.Rect) bool {
    return @as(i64, a.x) < @as(i64, b.x) + b.width and @as(i64, b.x) < @as(i64, a.x) + a.width and
        @as(i64, a.y) < @as(i64, b.y) + b.height and @as(i64, b.y) < @as(i64, a.y) + a.height;
}
fn containsRect(outer: protocol.Rect, inner: protocol.Rect) bool {
    return inner.width > 0 and inner.height > 0 and inner.x >= outer.x and inner.y >= outer.y and
        @as(i64, inner.x) + inner.width <= @as(i64, outer.x) + outer.width and @as(i64, inner.y) + inner.height <= @as(i64, outer.y) + outer.height;
}

fn controllerRecent(in_flight: bool, last_ms: ?i64, now_ms: i64) bool {
    return in_flight or (if (last_ms) |last| now_ms -| last < 1500 else false);
}

const ImageSize = struct { width: u32, height: u32 };

fn fitPreview(source: protocol.Rect, max_width: u32, max_height: u32) ImageSize {
    const width = @min(max_width, source.width, 4096);
    const height = @min(max_height, source.height, 4096);
    const fit_width = @as(u64, width) * source.height <= @as(u64, height) * source.width;
    const fitted_width: u32 = if (fit_width) width else @intCast(@max(1, @as(u64, height) * source.width / source.height));
    const fitted_height: u32 = if (fit_width) @intCast(@max(1, @as(u64, width) * source.height / source.width)) else height;
    return scaledSize(.{ .x = 0, .y = 0, .width = fitted_width, .height = fitted_height }, 4096, 4_000_000);
}

test "virtual preview cooldown excludes idle time after controller activity" {
    try std.testing.expect(!controllerRecent(false, null, 100));
    try std.testing.expect(controllerRecent(true, null, 100));
    try std.testing.expect(controllerRecent(false, 100, 1599));
    try std.testing.expect(!controllerRecent(false, 100, 1600));
    try std.testing.expect(controllerRecent(false, 100, 99));
}

test "virtual preview fits both client dimensions without upscaling" {
    const landscape: protocol.Rect = .{ .x = -1920, .y = 0, .width = 3840, .height = 2160 };
    const portrait: protocol.Rect = .{ .x = 0, .y = 0, .width = 2160, .height = 3840 };
    const wide = fitPreview(landscape, 1000, 200);
    try std.testing.expectEqual(@as(u32, 355), wide.width);
    try std.testing.expectEqual(@as(u32, 200), wide.height);
    const tall = fitPreview(portrait, 200, 1000);
    try std.testing.expectEqual(@as(u32, 200), tall.width);
    try std.testing.expectEqual(@as(u32, 355), tall.height);
    const tiny = fitPreview(landscape, 1, 1);
    try std.testing.expectEqual(@as(u32, 1), tiny.width);
    try std.testing.expectEqual(@as(u32, 1), tiny.height);
    const large = fitPreview(landscape, 8000, 8000);
    try std.testing.expect(large.width <= landscape.width and large.height <= landscape.height);
    try std.testing.expect(@as(u64, large.width) * large.height <= 4_000_000);
}
fn paint(pixels: []u8, source: protocol.Rect, mask: protocol.Rect) void {
    if (!intersects(source, mask)) return;
    const left: usize = @intCast(@max(@as(i64, source.x), mask.x) - source.x);
    const top: usize = @intCast(@max(@as(i64, source.y), mask.y) - source.y);
    const right: usize = @intCast(@min(@as(i64, source.x) + source.width, @as(i64, mask.x) + mask.width) - source.x);
    const bottom: usize = @intCast(@min(@as(i64, source.y) + source.height, @as(i64, mask.y) + mask.height) - source.y);
    for (top..bottom) |y| @memset(pixels[(y * source.width + left) * 4 .. (y * source.width + right) * 4], 0);
}
/// Maps a desktop rectangle into a `width`x`height` image of `source`. Edges
/// round outward so adjacent windows leave no gaps and masks cover fully.
fn mapRect(rect: protocol.Rect, source: protocol.Rect, width: u32, height: u32) protocol.Rect {
    const sw: i64 = source.width;
    const sh: i64 = source.height;
    const left = @divFloor((@as(i64, rect.x) - source.x) * width, sw);
    const top = @divFloor((@as(i64, rect.y) - source.y) * height, sh);
    const right = -@divFloor(-((@as(i64, rect.x) + rect.width - source.x) * width), sw);
    const bottom = -@divFloor(-((@as(i64, rect.y) + rect.height - source.y) * height), sh);
    const clamp = struct {
        fn f(value: i64) i32 {
            return @intCast(std.math.clamp(value, -32768 * 4, 32768 * 4));
        }
    }.f;
    return .{ .x = clamp(left), .y = clamp(top), .width = @intCast(@max(1, clamp(right) - clamp(left))), .height = @intCast(@max(1, clamp(bottom) - clamp(top))) };
}

test "virtual compose maps desktop rectangles into the scaled canvas" {
    const source: protocol.Rect = .{ .x = 0, .y = 0, .width = 3840, .height = 2160 };
    // Identity at full size.
    try std.testing.expectEqual(protocol.Rect{ .x = 10, .y = 20, .width = 300, .height = 400 }, mapRect(.{ .x = 10, .y = 20, .width = 300, .height = 400 }, source, 3840, 2160));
    // Half size: exact multiples stay exact.
    try std.testing.expectEqual(protocol.Rect{ .x = 0, .y = 0, .width = 960, .height = 540 }, mapRect(.{ .x = 0, .y = 0, .width = 1920, .height = 1080 }, source, 1920, 1080));
    // Maximized windows extend past the desktop edge; their origin goes negative.
    try std.testing.expectEqual(protocol.Rect{ .x = -4, .y = -4, .width = 1928, .height = 1088 }, mapRect(.{ .x = -7, .y = -7, .width = 3854, .height = 2174 }, source, 1920, 1080));
    // Fractional edges round outward so a protected mask is never undersized:
    // x 1..3 at half scale spans 0.5..1.5, which must cover pixels 0 and 1.
    try std.testing.expectEqual(protocol.Rect{ .x = 0, .y = 0, .width = 2, .height = 2 }, mapRect(.{ .x = 1, .y = 1, .width = 2, .height = 2 }, source, 1920, 1080));
    // A non-zero source origin is subtracted before scaling.
    try std.testing.expectEqual(protocol.Rect{ .x = 0, .y = 0, .width = 50, .height = 50 }, mapRect(.{ .x = -100, .y = 200, .width = 100, .height = 100 }, .{ .x = -100, .y = 200, .width = 1000, .height = 1000 }, 500, 500));
}

test "virtual compose mask ignores rectangles outside the canvas" {
    var pixels = [_]u8{0xff} ** (4 * 4 * 4);
    const canvas: protocol.Rect = .{ .x = 0, .y = 0, .width = 4, .height = 4 };
    paint(&pixels, canvas, .{ .x = 10, .y = 10, .width = 5, .height = 5 });
    try std.testing.expect(std.mem.allEqual(u8, &pixels, 0xff));
    paint(&pixels, canvas, .{ .x = -2, .y = -2, .width = 3, .height = 3 });
    try std.testing.expectEqual(@as(u8, 0), pixels[0]);
    try std.testing.expectEqual(@as(u8, 0xff), pixels[4]);
}
/// Largest size within `edge` and `max_pixels` that keeps the aspect ratio.
fn scaledSize(source: protocol.Rect, edge: u32, max_pixels: u32) ImageSize {
    var width = source.width;
    var height = source.height;
    const ratio = @min(@as(f64, 1), @as(f64, @floatFromInt(edge)) / @as(f64, @floatFromInt(@max(width, height))), @sqrt(@as(f64, @floatFromInt(max_pixels)) / @as(f64, @floatFromInt(@as(u64, width) * height))));
    width = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(width)) * ratio)));
    height = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(height)) * ratio)));
    while (@as(u64, width) * height > max_pixels) {
        if (width >= height) width -= 1 else height -= 1;
    }
    return .{ .width = width, .height = height };
}
fn post(hwnd: Handle, message: u32, wparam: usize, lparam: isize) !void {
    if (PostMessageW(hwnd, message, wparam, lparam) == 0) return error.UipiBlocked;
}
fn coordinates(at: protocol.Point) !isize {
    const x = std.math.cast(i16, at.x) orelse return error.OutOfBounds;
    const y = std.math.cast(i16, at.y) orelse return error.OutOfBounds;
    const encoded: u32 = @as(u16, @bitCast(x)) | (@as(u32, @as(u16, @bitCast(y))) << 16);
    return @as(i32, @bitCast(encoded));
}
fn wheelParam(delta: i32, flags: usize) !usize {
    const narrowed = std.math.cast(i16, delta) orelse return error.BadRequest;
    return flags | (@as(usize, @as(u16, @bitCast(narrowed))) << 16);
}
fn rejectUnsafeInput(action: protocol.Action) !void {
    const modifiers: []const protocol.Modifier = switch (action) {
        .click => |a| a.modifiers,
        .move => |a| a.modifiers,
        .drag => |a| a.modifiers,
        .scroll => |a| a.modifiers,
        else => &.{},
    };
    if (modifiers.len != 0 or action == .hold_key) return error.VirtualModifiersUnsupported;
    if (action == .key) _ = try parseChord(action.key.keys);
}

pub const ModifierSet = std.EnumSet(protocol.Modifier);
const Chord = struct { modifiers: ModifierSet, key: u16 };

/// Splits `["ctrl","shift","a"]` into held modifiers and the one key pressed.
/// A shifted character such as `"A"` or `"!"` adds Shift itself. A lone
/// modifier is pressed and released like any other key.
fn parseChord(keys: []const []const u8) !Chord {
    if (keys.len == 0) return error.BadRequest;
    var modifiers: ModifierSet = .initEmpty();
    for (keys[0 .. keys.len - 1]) |name| modifiers.insert(modifierNamed(name) orelse return error.BadRequest);
    const last = keys[keys.len - 1];
    const key = windows.virtualKey(last) orelse return error.BadRequest;
    if (windows.shiftedKey(last)) modifiers.insert(.shift);
    return .{ .modifiers = modifiers, .key = key };
}

fn modifierNamed(name: []const u8) ?protocol.Modifier {
    const vk = windows.virtualKey(name) orelse return null;
    return switch (vk) {
        0x10 => .shift,
        0x11 => .ctrl,
        0x12 => .alt,
        0x5b => .super,
        else => null,
    };
}

/// Generic first (the one posted), then the left-hand key apps also check.
fn modifierKeys(modifier: protocol.Modifier) [2]u8 {
    return switch (modifier) {
        .shift => .{ 0x10, 0xa0 },
        .ctrl => .{ 0x11, 0xa2 },
        .alt => .{ 0x12, 0xa4 },
        .super => .{ 0x5b, 0x5b },
    };
}

fn keyParams(key: u16, edge: KeyEdge) struct { message: u32, lparam: isize } {
    const scan = MapVirtualKeyW(key, 0) & 0xff;
    const extended: u32 = if ((key >= 0x21 and key <= 0x2e) or key == 0x6f) 1 << 24 else 0;
    const down: u32 = 1 | (scan << 16) | extended;
    return switch (edge) {
        .down => .{ .message = 0x100, .lparam = @intCast(down) },
        .up => .{ .message = 0x101, .lparam = @as(i32, @bitCast(down | 0xc0000000)) },
    };
}
const KeyEdge = enum { down, up };

fn postKeyEdge(hwnd: Handle, key: u16, edge: KeyEdge) !void {
    const params = keyParams(key, edge);
    try post(hwnd, params.message, key, params.lparam);
}

/// Bounded so a hung hidden app cannot stall the worker.
fn sendKeyEdge(hwnd: Handle, key: u16, edge: KeyEdge) !void {
    const params = keyParams(key, edge);
    if (SendMessageTimeoutW(hwnd, params.message, key, params.lparam, 2, 1000, null) == 0) return error.Timeout;
}

fn postKey(hwnd: Handle, key: u16) !void {
    try postKeyEdge(hwnd, key, .down);
    try postKeyEdge(hwnd, key, .up);
}

/// Windows CommandLineToArgvW-compatible quoting. The caller owns the result.
fn launchCommand(alloc: Allocator, args: protocol.Launch, profile: []const u8) ![]u8 {
    try validateLaunchApp(args.app);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try windows_argv.append(alloc, &out, args.app);
    const chromium = chromiumName(args.app) != null;
    var has_profile = false;
    for (args.args, 0..) |arg, index| {
        if (std.mem.findScalar(u8, arg, 0) != null) return error.BadRequest;
        if (chromium and std.mem.eql(u8, arg, "--user-data-dir")) {
            if (index + 1 == args.args.len or args.args[index + 1].len == 0) return error.BadRequest;
            has_profile = true;
        } else if (chromium and std.mem.startsWith(u8, arg, "--user-data-dir=")) {
            if (arg.len == "--user-data-dir=".len) return error.BadRequest;
            has_profile = true;
        }
        try out.append(alloc, ' ');
        try windows_argv.append(alloc, &out, arg);
    }
    if (chromium and !has_profile) {
        const flag = try std.fmt.allocPrint(alloc, "--user-data-dir={s}", .{profile});
        defer alloc.free(flag);
        try out.append(alloc, ' ');
        try windows_argv.append(alloc, &out, flag);
        // The agent owns this profile, so its first-run and default-browser
        // prompts would only cover the page with a dialog nobody can see.
        try out.appendSlice(alloc, " --no-first-run --no-default-browser-check");
    }
    return out.toOwnedSlice(alloc);
}

fn chromiumName(app: []const u8) ?[]const u8 {
    const basename = std.fs.path.basenameWindows(app);
    if (std.ascii.eqlIgnoreCase(basename, "chrome.exe")) return "chrome";
    if (std.ascii.eqlIgnoreCase(basename, "msedge.exe")) return "msedge";
    return null;
}

/// Resolves like the shell: PATH search first, then the per-user and machine
/// `App Paths` registrations (msedge.exe and chrome.exe live only there).
/// Writes a NUL-terminated path into `out` and returns its length.
fn resolveExecutable(alloc: Allocator, app: [:0]const u16, out: *[32768]u16) !u32 {
    const length = SearchPathW(null, app.ptr, null, out.len, out, null);
    if (length != 0 and length < out.len) return length;
    const basename = try std.unicode.utf16LeToUtf8Alloc(alloc, app);
    defer alloc.free(basename);
    if (std.fs.path.isAbsoluteWindows(basename)) return error.InvalidLaunchExecutable;
    const key_text = try std.fmt.allocPrint(alloc, "SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\App Paths\\{s}", .{basename});
    defer alloc.free(key_text);
    const key = try std.unicode.utf8ToUtf16LeAllocZ(alloc, key_text);
    defer alloc.free(key);
    // HKEY_CURRENT_USER, then HKEY_LOCAL_MACHINE. RRF_RT_REG_SZ also accepts
    // REG_EXPAND_SZ values, which RegGetValueW expands without RRF_NOEXPAND.
    for ([_]usize{ 0x80000001, 0x80000002 }) |root| {
        var bytes: u32 = @intCast(out.len * 2);
        if (RegGetValueW(root, key.ptr, null, 0x2, null, out, &bytes) != 0) continue;
        const units: u32 = bytes / 2;
        if (units < 2) continue;
        const end = units - 1;
        // Registered values may be quoted; strip one surrounding pair.
        if (out[0] == '"' and end >= 2 and out[end - 1] == '"') {
            std.mem.copyForwards(u16, out[0 .. end - 2], out[1 .. end - 1]);
            out[end - 2] = 0;
            return end - 2;
        }
        out[end] = 0;
        return end;
    }
    return error.InvalidLaunchExecutable;
}

fn validateLaunchApp(app: []const u8) !void {
    if (std.mem.findScalar(u8, app, 0) != null) return error.BadRequest;
    const basename = std.fs.path.basenameWindows(app);
    if (basename.len != app.len and !std.fs.path.isAbsoluteWindows(app)) return error.InvalidLaunchExecutable;
    if (basename.len <= 4 or !std.ascii.eqlIgnoreCase(basename[basename.len - 4 ..], ".exe")) return error.InvalidLaunchExecutable;
    if (std.ascii.eqlIgnoreCase(basename, "explorer.exe")) return error.ShellLaunchUnsupported;
}

fn equalWidePath(a: []const u16, b: []const u16) bool {
    if (a.len != b.len) return false;
    for (a, b) |left, right| {
        if (left == right) continue;
        if (left > 127 or right > 127 or std.ascii.toLower(@intCast(left)) != std.ascii.toLower(@intCast(right))) return false;
    }
    return true;
}

test "virtual input rejects pointer modifiers and hold key before any input" {
    var desktop: VirtualDesktop = undefined;
    var cancel: std.atomic.Value(bool) = .init(false);
    const control: Control = .{ .io = std.testing.io, .cancel = &cancel, .deadline = .fromNanoseconds(std.math.maxInt(i96)) };
    try std.testing.expectError(error.VirtualModifiersUnsupported, desktop.execute(std.testing.allocator, .{ .act = .{ .click = .{ .at = .{ .x = 0, .y = 0 }, .modifiers = &.{.shift} } } }, &control));
    try std.testing.expectError(error.VirtualModifiersUnsupported, desktop.execute(std.testing.allocator, .{ .act = .{ .hold_key = .{ .keys = &.{"a"}, .ms = 1 } } }, &control));
    // A modifier anywhere but the end, or an unknown key, is malformed.
    try std.testing.expectError(error.BadRequest, desktop.execute(std.testing.allocator, .{ .act = .{ .key = .{ .keys = &.{ "a", "ctrl" } } } }, &control));
    try std.testing.expectError(error.BadRequest, desktop.execute(std.testing.allocator, .{ .act = .{ .key = .{ .keys = &.{ "ctrl", "nosuchkey" } } } }, &control));
}

test "virtual key chords split held modifiers from the pressed key" {
    const select_all = try parseChord(&.{ "ctrl", "a" });
    try std.testing.expectEqual(@as(u16, 'A'), select_all.key);
    try std.testing.expect(select_all.modifiers.contains(.ctrl) and select_all.modifiers.count() == 1);
    // A shifted character implies Shift even without naming it.
    const bang = try parseChord(&.{ "ctrl", "!" });
    try std.testing.expect(bang.modifiers.contains(.ctrl) and bang.modifiers.contains(.shift));
    // Aliases map to the same modifier, and a lone modifier is just a key.
    const word = try parseChord(&.{ "control", "option", "left" });
    try std.testing.expect(word.modifiers.contains(.ctrl) and word.modifiers.contains(.alt));
    try std.testing.expectEqual(@as(u16, 0x25), word.key);
    const lone = try parseChord(&.{"shift"});
    try std.testing.expectEqual(@as(u16, 0x10), lone.key);
    try std.testing.expect(lone.modifiers.count() == 0);
}
test "virtual launch rejects shell windows hosted outside the launch job" {
    for ([_][]const u8{
        "explorer.exe",
        "EXPLORER.EXE",
        "C:\\Windows\\Explorer.Exe",
        "C:/Windows/EXPLORER.exe",
        "\\\\host\\share\\explorer.exe",
    }) |app| try std.testing.expectError(error.ShellLaunchUnsupported, validateLaunchApp(app));
    try validateLaunchApp("notepad.exe");
    try validateLaunchApp("C:\\apps\\myexplorer.exe");
    try std.testing.expectError(error.InvalidLaunchExecutable, validateLaunchApp("relative\\explorer.exe"));
    try std.testing.expectError(error.BadRequest, validateLaunchApp("explorer.exe\x00"));
}

test "virtual launch quotes Windows arguments and injects only missing Chromium profiles" {
    const alloc = std.testing.allocator;
    const added = try launchCommand(alloc, .{ .app = "C:\\Program Files\\msedge.exe", .args = &.{ "a b", "q\"r", "tail\\" } }, "C:\\agent profile");
    defer alloc.free(added);
    try std.testing.expectEqualStrings("\"C:\\Program Files\\msedge.exe\" \"a b\" \"q\\\"r\" \"tail\\\\\" \"--user-data-dir=C:\\agent profile\" --no-first-run --no-default-browser-check", added);
    const existing = try launchCommand(alloc, .{ .app = "chrome.exe", .args = &.{ "--user-data-dir", "custom" } }, "unused");
    defer alloc.free(existing);
    try std.testing.expectEqualStrings("\"chrome.exe\" \"--user-data-dir\" \"custom\"", existing);
    const other = try launchCommand(alloc, .{ .app = "notepad.exe" }, "unused");
    defer alloc.free(other);
    try std.testing.expectEqualStrings("\"notepad.exe\"", other);
    const assigned = try launchCommand(alloc, .{ .app = "CHROME.EXE", .args = &.{"--user-data-dir=chosen"} }, "unused");
    defer alloc.free(assigned);
    try std.testing.expectEqualStrings("\"CHROME.EXE\" \"--user-data-dir=chosen\"", assigned);
    try std.testing.expectError(error.InvalidLaunchExecutable, launchCommand(alloc, .{ .app = "msedge" }, "unused"));
    try std.testing.expectError(error.BadRequest, launchCommand(alloc, .{ .app = "msedge.exe", .args = &.{"--user-data-dir="} }, "unused"));
    try std.testing.expectError(error.BadRequest, launchCommand(alloc, .{ .app = "msedge.exe", .args = &.{"--user-data-dir"} }, "unused"));
    try std.testing.expectEqualStrings("msedge", chromiumName("C:\\Program Files\\MSEDGE.EXE").?);
}
test "virtual pointer coordinates preserve signed screen and client coordinates" {
    try std.testing.expectEqual(@as(isize, -65537), try coordinates(.{ .x = -1, .y = -2 }));
    try std.testing.expectError(error.OutOfBounds, coordinates(.{ .x = 32768, .y = 0 }));
    try std.testing.expect(containsRect(.{ .x = -100, .y = -10, .width = 200, .height = 100 }, .{ .x = -50, .y = 0, .width = 10, .height = 10 }));
    try std.testing.expectEqual(@as(usize, 0xff880001), try wheelParam(-120, 1));
    try std.testing.expectError(error.BadRequest, wheelParam(32768, 0));
}
