//! The preview owns only Default-desktop windows; hidden-desktop work stays in
//! VirtualDesktop's worker. Frame pixels transfer from the helper to the UI.
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("computer_protocol");
const Allocator = std.mem.Allocator;
const VirtualDesktop = if (builtin.os.tag == .windows) @import("windows_virtual.zig").VirtualDesktop else opaque {};

pub const Preview = if (builtin.os.tag == .windows) native.WindowPreview else opaque {};

/// The allocator must support concurrent use and outlive the returned preview,
/// as must the desktop. stop frees the preview and all its frames.
pub fn start(alloc: Allocator, io: std.Io, desktop: *VirtualDesktop) !*Preview {
    if (comptime builtin.os.tag != .windows) return error.Unsupported;
    return native.WindowPreview.start(alloc, io, desktop);
}

fn letterbox(bounds: protocol.Rect, width: u32, height: u32) ?protocol.Rect {
    if (bounds.width == 0 or bounds.height == 0 or width == 0 or height == 0) return null;
    const fit_width = @as(u64, bounds.width) * height <= @as(u64, bounds.height) * width;
    const fitted_width: u32 = if (fit_width) bounds.width else @intCast(@max(1, @as(u64, bounds.height) * width / height));
    const fitted_height: u32 = if (fit_width) @intCast(@max(1, @as(u64, bounds.width) * height / width)) else bounds.height;
    return .{
        .x = std.math.cast(i32, @as(i64, bounds.x) + (bounds.width - fitted_width) / 2) orelse return null,
        .y = std.math.cast(i32, @as(i64, bounds.y) + (bounds.height - fitted_height) / 2) orelse return null,
        .width = fitted_width,
        .height = fitted_height,
    };
}

fn clientToDesktop(point: protocol.Point, destination: protocol.Rect, source: protocol.Rect) ?protocol.Point {
    if (destination.width == 0 or destination.height == 0 or source.width == 0 or source.height == 0) return null;
    const dx = @as(i64, point.x) - destination.x;
    const dy = @as(i64, point.y) - destination.y;
    if (dx < 0 or dy < 0 or dx >= destination.width or dy >= destination.height) return null;
    const x = @as(i64, source.x) + @as(i64, @intCast(@as(u64, @intCast(dx)) * source.width / destination.width));
    const y = @as(i64, source.y) + @as(i64, @intCast(@as(u64, @intCast(dy)) * source.height / destination.height));
    return .{ .x = std.math.cast(i32, x) orelse return null, .y = std.math.cast(i32, y) orelse return null };
}

/// Like `clientToDesktop`, but a point outside the image snaps to its nearest
/// edge pixel. Drags use this so the hidden window sees the pointer reach its
/// border instead of the drag stopping where the pointer left the image.
fn clientToDesktopClamped(point: protocol.Point, destination: protocol.Rect, source: protocol.Rect) ?protocol.Point {
    if (destination.width == 0 or destination.height == 0) return null;
    const x = std.math.clamp(@as(i64, point.x), destination.x, @as(i64, destination.x) + destination.width - 1);
    const y = std.math.clamp(@as(i64, point.y), destination.y, @as(i64, destination.y) + destination.height - 1);
    return clientToDesktop(.{ .x = @intCast(x), .y = @intCast(y) }, destination, source);
}

fn frameDue(now_ms: i64, last_ms: ?i64, controller_active: bool) bool {
    const interval: i64 = if (controller_active) 400 else 100;
    return if (last_ms) |last| now_ms -| last >= interval else true;
}

const native = if (builtin.os.tag == .windows) struct {
    const virtual = @import("windows_virtual.zig");
    const winapi: std.builtin.CallingConvention = .winapi;
    const Handle = ?*anyopaque;
    const Bool = i32;
    const Point = extern struct { x: i32, y: i32 };
    const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
    const WindowProc = *const fn (Handle, u32, usize, isize) callconv(winapi) isize;
    const WindowClass = extern struct {
        size: u32 = @sizeOf(WindowClass),
        style: u32 = 0x0008 | 0x0001 | 0x0002,
        procedure: WindowProc = windowProc,
        class_extra: i32 = 0,
        window_extra: i32 = 0,
        instance: Handle,
        icon: Handle,
        cursor: Handle,
        background: Handle = null,
        menu_name: ?[*:0]const u16 = null,
        class_name: [*:0]const u16,
        small_icon: Handle,
    };
    const CreateStruct = extern struct {
        parameter: ?*anyopaque,
        instance: Handle,
        menu: Handle,
        parent: Handle,
        height: i32,
        width: i32,
        y: i32,
        x: i32,
        style: i32,
        name: ?[*:0]const u16,
        class_name: ?[*:0]const u16,
        extended_style: u32,
    };
    const Message = extern struct {
        window: Handle,
        message: u32,
        wparam: usize,
        lparam: isize,
        time: u32,
        point: Point,
        private: u32,
    };
    const Paint = extern struct {
        dc: Handle,
        erase: Bool,
        rect: Rect,
        restore: Bool,
        incremental: Bool,
        reserved: [32]u8,
    };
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

    extern "user32" fn OpenDesktopW([*:0]const u16, u32, Bool, u32) callconv(winapi) Handle;
    extern "user32" fn CloseDesktop(Handle) callconv(winapi) Bool;
    extern "user32" fn GetThreadDesktop(u32) callconv(winapi) Handle;
    extern "user32" fn SetThreadDesktop(Handle) callconv(winapi) Bool;
    extern "user32" fn SetThreadDpiAwarenessContext(isize) callconv(winapi) isize;
    extern "user32" fn RegisterClassExW(*const WindowClass) callconv(winapi) u16;
    extern "user32" fn UnregisterClassW([*:0]const u16, Handle) callconv(winapi) Bool;
    extern "user32" fn CreateWindowExW(u32, [*:0]const u16, [*:0]const u16, u32, i32, i32, i32, i32, Handle, Handle, Handle, ?*anyopaque) callconv(winapi) Handle;
    extern "user32" fn DestroyWindow(Handle) callconv(winapi) Bool;
    extern "user32" fn DefWindowProcW(Handle, u32, usize, isize) callconv(winapi) isize;
    extern "user32" fn SetWindowLongPtrW(Handle, i32, isize) callconv(winapi) isize;
    extern "user32" fn GetWindowLongPtrW(Handle, i32) callconv(winapi) isize;
    extern "user32" fn GetMessageW(*Message, Handle, u32, u32) callconv(winapi) i32;
    extern "user32" fn TranslateMessage(*const Message) callconv(winapi) Bool;
    extern "user32" fn DispatchMessageW(*const Message) callconv(winapi) isize;
    extern "user32" fn PostMessageW(Handle, u32, usize, isize) callconv(winapi) Bool;
    extern "user32" fn PostQuitMessage(i32) callconv(winapi) void;
    extern "user32" fn ShowWindow(Handle, i32) callconv(winapi) Bool;
    extern "user32" fn IsWindowVisible(Handle) callconv(winapi) Bool;
    extern "user32" fn IsIconic(Handle) callconv(winapi) Bool;
    extern "user32" fn GetClientRect(Handle, *Rect) callconv(winapi) Bool;
    extern "user32" fn ScreenToClient(Handle, *Point) callconv(winapi) Bool;
    extern "user32" fn SystemParametersInfoW(u32, u32, ?*anyopaque, u32) callconv(winapi) Bool;
    extern "user32" fn GetDpiForWindow(Handle) callconv(winapi) u32;
    extern "user32" fn SetWindowPos(Handle, Handle, i32, i32, i32, i32, u32) callconv(winapi) Bool;
    extern "user32" fn SetTimer(Handle, usize, u32, ?*const fn (Handle, u32, usize, u32) callconv(winapi) void) callconv(winapi) usize;
    extern "user32" fn KillTimer(Handle, usize) callconv(winapi) Bool;
    extern "user32" fn SetCapture(Handle) callconv(winapi) Handle;
    extern "user32" fn ReleaseCapture() callconv(winapi) Bool;
    extern "user32" fn GetCapture() callconv(winapi) Handle;
    extern "user32" fn InvalidateRect(Handle, ?*const Rect, Bool) callconv(winapi) Bool;
    extern "user32" fn BeginPaint(Handle, *Paint) callconv(winapi) Handle;
    extern "user32" fn EndPaint(Handle, *const Paint) callconv(winapi) Bool;
    extern "user32" fn FillRect(Handle, *const Rect, Handle) callconv(winapi) i32;
    extern "user32" fn DrawTextW(Handle, [*]const u16, i32, *Rect, u32) callconv(winapi) i32;
    extern "user32" fn LoadCursorW(Handle, [*:0]const u16) callconv(winapi) Handle;
    extern "user32" fn LoadIconW(Handle, [*:0]const u16) callconv(winapi) Handle;
    extern "gdi32" fn GetStockObject(i32) callconv(winapi) Handle;
    extern "gdi32" fn SetDCBrushColor(Handle, u32) callconv(winapi) u32;
    extern "gdi32" fn SetBkMode(Handle, i32) callconv(winapi) i32;
    extern "gdi32" fn SetTextColor(Handle, u32) callconv(winapi) u32;
    extern "gdi32" fn SelectObject(Handle, Handle) callconv(winapi) Handle;
    extern "gdi32" fn DeleteObject(Handle) callconv(winapi) Bool;
    extern "gdi32" fn CreateFontW(i32, i32, i32, i32, i32, u32, u32, u32, u32, u32, u32, u32, u32, [*:0]const u16) callconv(winapi) Handle;
    extern "gdi32" fn SetStretchBltMode(Handle, i32) callconv(winapi) i32;
    extern "gdi32" fn SetBrushOrgEx(Handle, i32, i32, ?*Point) callconv(winapi) Bool;
    extern "gdi32" fn StretchDIBits(Handle, i32, i32, i32, i32, i32, i32, i32, i32, [*]const u8, *const BitmapInfo, u32, u32) callconv(winapi) i32;
    extern "gdi32" fn CreateCompatibleDC(Handle) callconv(winapi) Handle;
    extern "gdi32" fn CreateCompatibleBitmap(Handle, i32, i32) callconv(winapi) Handle;
    extern "gdi32" fn DeleteDC(Handle) callconv(winapi) Bool;
    extern "gdi32" fn BitBlt(Handle, i32, i32, i32, i32, Handle, i32, i32, u32) callconv(winapi) Bool;
    extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(winapi) Handle;
    extern "user32" fn TrackMouseEvent(*TrackMouse) callconv(winapi) Bool;
    const TrackMouse = extern struct { size: u32 = @sizeOf(TrackMouse), flags: u32, window: Handle, hover_time: u32 = 0 };
    extern "kernel32" fn GetCurrentThreadId() callconv(winapi) u32;

    const wm_show = 0x8001;
    const wm_stop = 0x8002;
    const wm_result = 0x8003;
    const refresh_timer = 1;
    const title = std.unicode.utf8ToUtf16LeStringLiteral("reirin virtual desktop");

    const CaptureRequest = struct { max_width: u32, max_height: u32 };
    const Completion = struct { frame: ?virtual.Frame, started_ms: i64 };

    const WindowPreview = struct {
        alloc: Allocator,
        io: std.Io,
        desktop: *VirtualDesktop,
        ui_thread: ?std.Thread = null,
        helper_thread: ?std.Thread = null,
        mutex: std.Io.Mutex = .init,
        ready: std.Io.Condition = .init,
        startup_finished: bool = false,
        startup_error: ?anyerror = null,
        stopping: bool = false,
        window: Handle = null,
        capture_request: ?CaptureRequest = null,
        capture_in_flight: bool = false,
        capture_cancel: std.atomic.Value(bool) = .init(false),
        completed: ?Completion = null,
        pointer_events: [64]virtual.PointerEvent = undefined,
        pointer_head: usize = 0,
        pointer_count: usize = 0,
        operation_failed: bool = false,
        // Latest hover position; moves coalesce so a fast pointer never queues
        // stale positions behind the worker. Clicks keep their own ordering.
        pending_move: ?virtual.PointerEvent = null,
        // The remaining fields are accessed exclusively by the UI thread.
        frame: ?virtual.Frame = null,
        frame_started_ms: i64 = 0,
        last_request_ms: ?i64 = null,
        failed: bool = false,
        dpi: u32 = 96,
        font: Handle = null,
        // The left button is down over the image; its release must be sent
        // even when the pointer leaves the preview or capture is lost.
        left_pressed: bool = false,
        last_point: protocol.Point = .{ .x = 0, .y = 0 },
        window_destroyed: bool = false,
        tracking_leave: bool = false,

        fn start(alloc: Allocator, io: std.Io, desktop: *VirtualDesktop) !*Preview {
            const self = try alloc.create(Preview);
            self.* = .{ .alloc = alloc, .io = io, .desktop = desktop };
            errdefer alloc.destroy(self);
            self.ui_thread = try std.Thread.spawn(.{}, uiMain, .{self});
            errdefer self.joinThreads();
            self.mutex.lockUncancelable(io);
            while (!self.startup_finished) self.ready.waitUncancelable(io, &self.mutex);
            const startup_error = self.startup_error;
            const stopped = self.stopping;
            self.mutex.unlock(io);
            if (startup_error) |err| return err;
            if (stopped) return error.PreviewWindowClosed;
            self.helper_thread = try std.Thread.spawn(.{}, helperMain, .{self});
            return self;
        }

        /// Show on Default without changing foreground activation or z-order.
        pub fn show(self: *Preview) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.stopping and self.window != null) _ = PostMessageW(self.window, wm_show, 0, 0);
        }

        /// Destroys the window, joins both owned threads, and frees the preview.
        pub fn stop(self: *Preview) void {
            self.joinThreads();
            if (self.completed) |completion| if (completion.frame) |frame| self.alloc.free(frame.pixels);
            self.alloc.destroy(self);
        }

        fn joinThreads(self: *Preview) void {
            self.mutex.lockUncancelable(self.io);
            self.stopping = true;
            self.desktop.cancelPreview(&self.capture_cancel);
            self.ready.broadcast(self.io);
            if (self.window != null) _ = PostMessageW(self.window, wm_stop, 0, 0);
            self.mutex.unlock(self.io);
            if (self.ui_thread) |thread| thread.join();
            if (self.helper_thread) |thread| thread.join();
            self.ui_thread = null;
            self.helper_thread = null;
        }

        fn nowMs(self: *const Preview) i64 {
            return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        }

        fn uiMain(self: *Preview) void {
            self.uiLoop() catch |err| {
                self.mutex.lockUncancelable(self.io);
                self.startup_error = err;
                self.mutex.unlock(self.io);
            };
            self.mutex.lockUncancelable(self.io);
            self.window = null;
            self.stopping = true;
            self.startup_finished = true;
            self.ready.broadcast(self.io);
            self.mutex.unlock(self.io);
        }

        fn uiLoop(self: *Preview) !void {
            const original_desktop = GetThreadDesktop(GetCurrentThreadId());
            const desktop = OpenDesktopW(std.unicode.utf8ToUtf16LeStringLiteral("Default"), 0, 0, 0x0001 | 0x0002 | 0x0080) orelse return error.PreviewDefaultDesktopUnavailable;
            defer _ = CloseDesktop(desktop);
            if (SetThreadDesktop(desktop) == 0) return error.PreviewDefaultDesktopUnavailable;
            defer _ = SetThreadDesktop(original_desktop);
            const original_dpi = SetThreadDpiAwarenessContext(-4);
            if (original_dpi == 0) return error.PreviewDpiAwarenessUnavailable;
            defer _ = SetThreadDpiAwarenessContext(original_dpi);
            const instance = GetModuleHandleW(null) orelse return error.PreviewWindowCreationFailed;
            var class_ascii: [96]u8 = undefined;
            const class_text = try std.fmt.bufPrint(&class_ascii, "reirin virtual desktop {x}", .{@intFromPtr(self)});
            var class_name: [96:0]u16 = @splat(0);
            for (class_text, 0..) |byte, i| class_name[i] = byte;
            const icon = LoadIconW(null, @ptrFromInt(32512));
            const window_class: WindowClass = .{
                .instance = instance,
                .icon = icon,
                .small_icon = icon,
                .cursor = LoadCursorW(null, @ptrFromInt(32512)),
                .class_name = &class_name,
            };
            if (RegisterClassExW(&window_class) == 0) return error.PreviewWindowClassFailed;
            defer _ = UnregisterClassW(&class_name, instance);
            var work: Rect = undefined;
            if (SystemParametersInfoW(0x0030, 0, &work, 0) == 0) return error.PreviewWorkAreaUnavailable;
            const width = @max(1, @divTrunc((work.right - work.left) * 3, 5));
            const height = @max(1, @divTrunc((work.bottom - work.top) * 3, 5));
            const window = CreateWindowExW(0x00040000, &class_name, title, 0x00cf0000, work.left + @divTrunc(work.right - work.left - width, 2), work.top + @divTrunc(work.bottom - work.top - height, 2), width, height, null, null, instance, self) orelse return error.PreviewWindowCreationFailed;
            defer {
                self.mutex.lockUncancelable(self.io);
                self.stopping = true;
                self.window = null;
                self.ready.broadcast(self.io);
                self.mutex.unlock(self.io);
                if (!self.window_destroyed) _ = DestroyWindow(window);
                if (self.frame) |frame| self.alloc.free(frame.pixels);
                if (self.font != null) _ = DeleteObject(self.font);
            }
            self.updateDpi(window);
            // Only timer ticks request frames, at most 10 fps. Controller work
            // and its cooldown reduce this further to at most 2.5 fps.
            if (SetTimer(window, refresh_timer, 100, null) == 0) return error.PreviewTimerFailed;
            self.mutex.lockUncancelable(self.io);
            self.window = window;
            self.startup_finished = true;
            self.ready.broadcast(self.io);
            self.mutex.unlock(self.io);
            var message: Message = undefined;
            while (true) {
                const result = GetMessageW(&message, null, 0, 0);
                if (result == 0) break;
                if (result < 0) return error.PreviewMessageLoopFailed;
                _ = TranslateMessage(&message);
                _ = DispatchMessageW(&message);
            }
        }

        fn helperMain(self: *Preview) void {
            while (true) {
                self.mutex.lockUncancelable(self.io);
                while (!self.stopping and self.pointer_count == 0 and self.pending_move == null and self.capture_request == null)
                    self.ready.waitUncancelable(self.io, &self.mutex);
                if (self.stopping) {
                    self.mutex.unlock(self.io);
                    return;
                }
                // Input before capture: the pointer must feel immediate, and a
                // frame taken after the move already shows its hover effect.
                const next: ?virtual.PointerEvent = if (self.pointer_count != 0) blk: {
                    const event = self.pointer_events[self.pointer_head];
                    self.pointer_head = (self.pointer_head + 1) % self.pointer_events.len;
                    self.pointer_count -= 1;
                    break :blk event;
                } else if (self.pending_move) |move| blk: {
                    self.pending_move = null;
                    break :blk move;
                } else null;
                if (next) |event| {
                    self.mutex.unlock(self.io);
                    self.desktop.pointer(event) catch {
                        // A move over the canvas background has no target; only
                        // failed clicks and wheel input are worth reporting.
                        if (event.kind != .move and event.kind != .leave) {
                            self.mutex.lockUncancelable(self.io);
                            self.operation_failed = true;
                            self.notifyResult();
                            self.mutex.unlock(self.io);
                        }
                    };
                    continue;
                }
                const request = self.capture_request.?;
                self.capture_request = null;
                self.capture_in_flight = true;
                self.mutex.unlock(self.io);
                const started_ms = self.nowMs();
                const frame: ?virtual.Frame = self.desktop.composeFrame(self.alloc, request.max_width, request.max_height, &self.capture_cancel) catch null;
                self.mutex.lockUncancelable(self.io);
                self.capture_in_flight = false;
                if (self.stopping) {
                    self.mutex.unlock(self.io);
                    if (frame) |owned| self.alloc.free(owned.pixels);
                    return;
                }
                if (self.capture_cancel.load(.acquire)) {
                    self.mutex.unlock(self.io);
                    if (frame) |owned| self.alloc.free(owned.pixels);
                    continue;
                }
                if (self.completed) |previous| if (previous.frame) |owned| self.alloc.free(owned.pixels);
                self.completed = .{ .frame = frame, .started_ms = started_ms };
                self.notifyResult();
                self.mutex.unlock(self.io);
            }
        }

        // Called with mutex held. Messages contain no allocation or borrowed frame.
        fn notifyResult(self: *Preview) void {
            if (!self.stopping and self.window != null) _ = PostMessageW(self.window, wm_result, 0, 0);
        }

        fn acceptResult(self: *Preview, window: Handle) void {
            self.mutex.lockUncancelable(self.io);
            const completion = self.completed;
            self.completed = null;
            const operation_failed = self.operation_failed;
            self.operation_failed = false;
            self.mutex.unlock(self.io);
            if (completion) |next| {
                if (next.frame) |frame| {
                    if (self.frame) |old| self.alloc.free(old.pixels);
                    self.frame = frame;
                    self.frame_started_ms = next.started_ms;
                    self.failed = false;
                } else self.failed = true;
            }
            if (operation_failed) self.failed = true;
            if (completion != null or operation_failed) _ = InvalidateRect(window, null, 0);
        }

        fn requestFrame(self: *Preview, window: Handle) void {
            if (IsWindowVisible(window) == 0 or IsIconic(window) != 0) {
                self.suspendCapture();
                return;
            }
            const area = self.imageArea(window) orelse {
                self.suspendCapture();
                return;
            };
            const now_ms = self.nowMs();
            if (!frameDue(now_ms, self.last_request_ms, self.desktop.controllerRecentlyActive(now_ms))) return;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stopping or self.capture_in_flight or self.capture_request != null) return;
            self.capture_cancel.store(false, .release);
            self.capture_request = .{ .max_width = area.width, .max_height = area.height };
            self.last_request_ms = now_ms;
            self.ready.signal(self.io);
        }

        fn suspendCapture(self: *Preview) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.capture_request = null;
            self.desktop.cancelPreview(&self.capture_cancel);
            if (self.completed) |completion| if (completion.frame) |frame| self.alloc.free(frame.pixels);
            self.completed = null;
        }

        fn enqueuePointer(self: *Preview, event: virtual.PointerEvent) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stopping) return;
            if (self.pointer_count == self.pointer_events.len) {
                self.operation_failed = true;
                self.notifyResult();
                return;
            }
            const tail = (self.pointer_head + self.pointer_count) % self.pointer_events.len;
            self.pointer_events[tail] = event;
            self.pointer_count += 1;
            self.ready.signal(self.io);
        }

        /// Replaces any unsent move: only the newest hover position matters.
        fn setMove(self: *Preview, event: virtual.PointerEvent) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stopping) return;
            self.pending_move = event;
            self.ready.signal(self.io);
        }

        /// Drops a queued move and tells the hidden window the pointer left.
        fn leave(self: *Preview) void {
            self.mutex.lockUncancelable(self.io);
            self.pending_move = null;
            self.mutex.unlock(self.io);
            self.enqueuePointer(.{ .at = .{ .x = 0, .y = 0 }, .kind = .leave });
        }

        fn headerHeight(self: *const Preview) i32 {
            return @intCast((@as(u64, self.dpi) * 30 + 95) / 96);
        }

        fn imageArea(self: *const Preview, window: Handle) ?protocol.Rect {
            var client: Rect = undefined;
            if (GetClientRect(window, &client) == 0) return null;
            const top = self.headerHeight();
            if (client.right <= 0 or client.bottom <= top) return null;
            return .{ .x = 0, .y = top, .width = @intCast(client.right), .height = @intCast(client.bottom - top) };
        }

        fn mappedPoint(self: *const Preview, window: Handle, point: Point) ?protocol.Point {
            const frame = self.frame orelse return null;
            const area = self.imageArea(window) orelse return null;
            const destination = letterbox(area, frame.width, frame.height) orelse return null;
            return clientToDesktop(.{ .x = point.x, .y = point.y }, destination, frame.source);
        }

        fn clampedPoint(self: *const Preview, window: Handle, point: Point) ?protocol.Point {
            const frame = self.frame orelse return null;
            const area = self.imageArea(window) orelse return null;
            const destination = letterbox(area, frame.width, frame.height) orelse return null;
            return clientToDesktopClamped(.{ .x = point.x, .y = point.y }, destination, frame.source);
        }

        /// Forwards the left-button release at the last mapped position.
        fn releaseLeft(self: *Preview) void {
            if (!self.left_pressed) return;
            self.left_pressed = false;
            self.enqueuePointer(.{ .at = self.last_point, .kind = .left_up });
        }

        fn updateDpi(self: *Preview, window: Handle) void {
            self.dpi = @max(96, GetDpiForWindow(window));
            if (self.font != null) _ = DeleteObject(self.font);
            self.font = CreateFontW(-@as(i32, @intCast((@as(u64, self.dpi) * 14 + 48) / 96)), 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI"));
        }

        fn paint(self: *Preview, window: Handle) void {
            var paint_state: Paint = undefined;
            const window_dc = BeginPaint(window, &paint_state);
            defer _ = EndPaint(window, &paint_state);
            if (window_dc == null) return;
            var client: Rect = undefined;
            if (GetClientRect(window, &client) == 0 or client.right <= 0 or client.bottom <= 0) return;
            // Compose the whole frame off screen and present it with one BitBlt.
            // Drawing the background and the stretched image straight onto the
            // window let DWM present the background-only state between the two,
            // which showed as flicker on every refresh.
            const dc = CreateCompatibleDC(window_dc) orelse return;
            defer _ = DeleteDC(dc);
            const buffer = CreateCompatibleBitmap(window_dc, client.right, client.bottom) orelse return;
            defer _ = DeleteObject(buffer);
            const previous_bitmap = SelectObject(dc, buffer);
            defer _ = SelectObject(dc, previous_bitmap);
            defer _ = BitBlt(window_dc, 0, 0, client.right, client.bottom, dc, 0, 0, 0x00cc0020);
            fill(dc, client, 0x00262220);
            const header_height = self.headerHeight();
            fill(dc, .{ .left = 0, .top = 0, .right = client.right, .bottom = header_height }, 0x00352f2a);
            const age = @max(0, self.nowMs() - self.frame_started_ms);
            const stale = self.frame == null or self.failed or age > 2000;
            var text_buffer: [160]u8 = undefined;
            const text = if (self.frame != null)
                std.fmt.bufPrint(&text_buffer, "reirin virtual desktop  |  {s}  |  age {d}.{d} s", .{ if (stale) "stale" else "live", @divTrunc(age, 1000), @divTrunc(@mod(age, 1000), 100) }) catch unreachable
            else
                "reirin virtual desktop  |  stale  |  age unavailable";
            const previous_font = SelectObject(dc, self.font orelse GetStockObject(17));
            defer _ = SelectObject(dc, previous_font);
            _ = SetBkMode(dc, 1);
            _ = SetTextColor(dc, if (stale) 0x009dc6fa else 0x00e8e8e8);
            var header: Rect = .{ .left = @intCast((@as(u64, self.dpi) * 10) / 96), .top = 0, .right = client.right - 4, .bottom = header_height };
            drawText(dc, text, &header, 0x00000020 | 0x00000004 | 0x00008000 | 0x00000800);
            const area = self.imageArea(window) orelse return;
            if (self.frame) |frame| {
                const destination = letterbox(area, frame.width, frame.height) orelse return;
                const bitmap: BitmapInfo = .{ .width = @intCast(frame.width), .height = -@as(i32, @intCast(frame.height)) };
                _ = SetStretchBltMode(dc, 4);
                _ = SetBrushOrgEx(dc, 0, 0, null);
                _ = StretchDIBits(dc, destination.x, destination.y, @intCast(destination.width), @intCast(destination.height), 0, 0, @intCast(frame.width), @intCast(frame.height), frame.pixels.ptr, &bitmap, 0, 0x00cc0020);
            } else {
                var message_rect: Rect = .{ .left = 12, .top = header_height + 12, .right = client.right - 12, .bottom = client.bottom - 12 };
                _ = SetTextColor(dc, 0x00c5c5c5);
                drawText(dc, if (self.failed) "Frame unavailable" else "Waiting for a frame", &message_rect, 0x00000020 | 0x00000800);
            }
        }
    };

    extern "user32" fn GetKeyState(i32) callconv(winapi) i16;

    /// Modifiers the user is holding on the preview, read from its own thread.
    fn heldModifiers() virtual.ModifierSet {
        var held: virtual.ModifierSet = .initEmpty();
        if (GetKeyState(0x10) < 0) held.insert(.shift);
        if (GetKeyState(0x11) < 0) held.insert(.ctrl);
        if (GetKeyState(0x12) < 0) held.insert(.alt);
        if (GetKeyState(0x5b) < 0 or GetKeyState(0x5c) < 0) held.insert(.super);
        return held;
    }

    fn isModifierKey(key: u16) bool {
        return switch (key) {
            0x10, 0x11, 0x12, 0x5b, 0x5c, 0xa0...0xa5 => true,
            else => false,
        };
    }

    /// Without Ctrl/Alt these keys type text, delivered via WM_CHAR instead.
    /// Enter, Tab, Backspace, and Escape are keys: apps act on their keydown.
    fn producesText(key: u16) bool {
        return switch (key) {
            0x20, 0x30...0x39, 0x41...0x5a, 0x60...0x6f, 0xba...0xc0, 0xdb...0xdf, 0xe2 => true,
            else => false,
        };
    }

    fn fill(dc: Handle, rect: Rect, color: u32) void {
        _ = SetDCBrushColor(dc, color);
        _ = FillRect(dc, &rect, GetStockObject(18));
    }

    fn drawText(dc: Handle, text: []const u8, rect: *Rect, flags: u32) void {
        var wide: [160]u16 = undefined;
        const count = @min(text.len, wide.len);
        for (text[0..count], 0..) |byte, i| wide[i] = byte;
        _ = DrawTextW(dc, &wide, @intCast(count), rect, flags);
    }

    fn messagePoint(lparam: isize) Point {
        const bits: usize = @bitCast(lparam);
        return .{ .x = @as(i16, @bitCast(@as(u16, @truncate(bits)))), .y = @as(i16, @bitCast(@as(u16, @truncate(bits >> 16)))) };
    }

    fn windowProc(window: Handle, message: u32, wparam: usize, lparam: isize) callconv(winapi) isize {
        if (message == 0x0081) { // WM_NCCREATE
            const creation: *const CreateStruct = @ptrFromInt(@as(usize, @bitCast(lparam)));
            if (creation.parameter) |parameter| _ = SetWindowLongPtrW(window, -21, @bitCast(@intFromPtr(parameter)));
        }
        const address: usize = @bitCast(GetWindowLongPtrW(window, -21));
        if (address == 0) return DefWindowProcW(window, message, wparam, lparam);
        const self: *Preview = @ptrFromInt(address);
        switch (message) {
            wm_show => {
                _ = ShowWindow(window, 4); // SW_SHOWNOACTIVATE
                _ = InvalidateRect(window, null, 0);
                return 0;
            },
            wm_stop => {
                _ = DestroyWindow(window);
                return 0;
            },
            wm_result => {
                self.acceptResult(window);
                return 0;
            },
            0x0010 => { // WM_CLOSE: closing the preview never ends the session.
                if (GetCapture() == window) _ = ReleaseCapture();
                self.releaseLeft();
                _ = ShowWindow(window, 0);
                self.suspendCapture();
                return 0;
            },
            0x0018 => { // WM_SHOWWINDOW
                if (wparam == 0) self.suspendCapture();
                return DefWindowProcW(window, message, wparam, lparam);
            },
            0x0002 => { // WM_DESTROY
                _ = KillTimer(window, refresh_timer);
                self.releaseLeft();
                self.mutex.lockUncancelable(self.io);
                self.window = null;
                self.stopping = true;
                self.desktop.cancelPreview(&self.capture_cancel);
                self.ready.broadcast(self.io);
                self.mutex.unlock(self.io);
                PostQuitMessage(0);
                return 0;
            },
            0x0082 => { // WM_NCDESTROY
                self.window_destroyed = true;
                _ = SetWindowLongPtrW(window, -21, 0);
                return DefWindowProcW(window, message, wparam, lparam);
            },
            0x0014 => return 1, // WM_ERASEBKGND: paint covers the client area.
            0x000f => { // WM_PAINT
                self.paint(window);
                return 0;
            },
            0x0113 => { // WM_TIMER
                self.mutex.lockUncancelable(self.io);
                const stopping = self.stopping;
                self.mutex.unlock(self.io);
                if (stopping) {
                    _ = DestroyWindow(window);
                    return 0;
                }
                if (wparam == refresh_timer) {
                    self.acceptResult(window);
                    self.requestFrame(window);
                }
                return 0;
            },
            0x0005 => { // WM_SIZE
                if (wparam == 1) self.suspendCapture(); // SIZE_MINIMIZED
                _ = InvalidateRect(window, null, 0);
                return 0;
            },
            0x02e0 => { // WM_DPICHANGED
                const suggested: *const Rect = @ptrFromInt(@as(usize, @bitCast(lparam)));
                _ = SetWindowPos(window, null, suggested.left, suggested.top, suggested.right - suggested.left, suggested.bottom - suggested.top, 0x0004 | 0x0010);
                self.updateDpi(window);
                _ = InvalidateRect(window, null, 0);
                return 0;
            },
            // Clicking the preview activates it like any window so it receives
            // the keyboard. It still never activates itself: show and refresh
            // use SW_SHOWNOACTIVATE and invalidate only.
            0x0100, 0x0104 => { // WM_KEYDOWN, WM_SYSKEYDOWN
                const key: u16 = @truncate(wparam);
                const held = heldModifiers();
                // Alt+F4 still closes (hides) the preview rather than the app.
                if (key == 0x73 and held.contains(.alt)) return DefWindowProcW(window, message, wparam, lparam);
                // Keys that type text arrive as WM_CHAR after TranslateMessage,
                // which applies the user's layout and IME. Everything else
                // (navigation, editing, F-keys, and any Ctrl/Alt chord) is sent
                // as a key so the hidden app sees the same shortcut.
                if (isModifierKey(key)) return 0;
                if (producesText(key) and !held.contains(.ctrl) and !held.contains(.alt) and !held.contains(.super)) return 0;
                self.enqueuePointer(.{ .kind = .key, .code = key, .modifiers = held });
                return 0;
            },
            0x0102 => { // WM_CHAR: text after layout and IME, one UTF-16 unit.
                const unit: u16 = @truncate(wparam);
                // Control characters were already forwarded as keys above.
                if (unit < 0x20 or unit == 0x7f) return 0;
                const held = heldModifiers();
                if (held.contains(.ctrl) or held.contains(.alt)) return 0;
                self.enqueuePointer(.{ .kind = .char, .code = unit });
                return 0;
            },
            0x0106 => return 0, // WM_SYSCHAR: Alt chords were sent as keys.
            0x0200 => { // WM_MOUSEMOVE forwards hover and drags.
                if (!self.tracking_leave) {
                    var track: TrackMouse = .{ .flags = 0x2, .window = window }; // TME_LEAVE
                    self.tracking_leave = TrackMouseEvent(&track) != 0;
                }
                const client = messagePoint(lparam);
                if (self.left_pressed) {
                    // A drag continues past the image edge, clamped to it, so a
                    // selection can be dragged to the edge of the hidden window.
                    self.last_point = self.clampedPoint(window, client) orelse self.last_point;
                    self.setMove(.{ .at = self.last_point, .kind = .move });
                } else if (self.mappedPoint(window, client)) |point| {
                    self.setMove(.{ .at = point, .kind = .move });
                } else self.leave(); // over the header or letterbox bars
                return 0;
            },
            0x02a3 => { // WM_MOUSELEAVE
                self.tracking_leave = false;
                if (!self.left_pressed) self.leave();
                return 0;
            },
            0x0201, 0x0203 => { // WM_LBUTTONDOWN, WM_LBUTTONDBLCLK
                const point = self.mappedPoint(window, messagePoint(lparam)) orelse return 0;
                self.releaseLeft();
                self.left_pressed = true;
                self.last_point = point;
                // Capture keeps drag moves and the release coming after the
                // pointer leaves the preview window.
                _ = SetCapture(window);
                self.enqueuePointer(.{ .at = point, .kind = if (message == 0x0203) .left_double else .left_down });
                return 0;
            },
            0x0202 => { // WM_LBUTTONUP
                if (self.left_pressed) {
                    self.last_point = self.clampedPoint(window, messagePoint(lparam)) orelse self.last_point;
                    self.releaseLeft();
                }
                if (GetCapture() == window) _ = ReleaseCapture();
                return 0;
            },
            0x0215 => { // WM_CAPTURECHANGED: never leave the hidden button stuck down.
                self.releaseLeft();
                return 0;
            },
            0x0205 => { // WM_RBUTTONUP
                if (self.mappedPoint(window, messagePoint(lparam))) |point| {
                    self.releaseLeft();
                    self.enqueuePointer(.{ .at = point, .kind = .right_click });
                }
                return 0;
            },
            0x020a => { // WM_MOUSEWHEEL lParam is in screen coordinates.
                var point = messagePoint(lparam);
                if (ScreenToClient(window, &point) != 0) {
                    if (self.mappedPoint(window, point)) |at| {
                        self.releaseLeft();
                        self.enqueuePointer(.{
                            .at = at,
                            .kind = .wheel,
                            .wheel_dy = @as(i16, @bitCast(@as(u16, @truncate(wparam >> 16)))),
                        });
                    }
                }
                return 0;
            },
            else => return DefWindowProcW(window, message, wparam, lparam),
        }
    }
} else struct {};

test "preview letterbox centers frames below the header and handles empty and tiny bounds" {
    const bounds: protocol.Rect = .{ .x = 0, .y = 30, .width = 1000, .height = 700 };
    const tiny: protocol.Rect = .{ .x = 0, .y = 30, .width = 1, .height = 1 };
    const cases = [_]struct { bounds: protocol.Rect, width: u32, height: u32, expected: ?protocol.Rect }{
        .{ .bounds = bounds, .width = 1920, .height = 1080, .expected = .{ .x = 0, .y = 99, .width = 1000, .height = 562 } },
        .{ .bounds = bounds, .width = 600, .height = 1200, .expected = .{ .x = 325, .y = 30, .width = 350, .height = 700 } },
        .{ .bounds = bounds, .width = 1000, .height = 700, .expected = bounds },
        .{ .bounds = tiny, .width = 4000, .height = 1, .expected = tiny },
        .{ .bounds = tiny, .width = 1, .height = 4000, .expected = tiny },
        .{ .bounds = tiny, .width = 0, .height = 4000, .expected = null },
        .{ .bounds = tiny, .width = 4000, .height = 0, .expected = null },
        .{ .bounds = .{ .x = 0, .y = 0, .width = 0, .height = 30 }, .width = 10, .height = 10, .expected = null },
        .{ .bounds = .{ .x = 0, .y = 0, .width = 30, .height = 0 }, .width = 10, .height = 10, .expected = null },
    };
    for (cases) |case| {
        try std.testing.expectEqualDeep(case.expected, letterbox(case.bounds, case.width, case.height));
    }
}

test "preview maps scaled client pixels to negative desktop origins" {
    const destination: protocol.Rect = .{ .x = 100, .y = 80, .width = 960, .height = 540 };
    const source: protocol.Rect = .{ .x = -1920, .y = -1080, .width = 3840, .height = 2160 };
    try std.testing.expectEqual(protocol.Point{ .x = -1920, .y = -1080 }, clientToDesktop(.{ .x = 100, .y = 80 }, destination, source).?);
    try std.testing.expectEqual(protocol.Point{ .x = 0, .y = 0 }, clientToDesktop(.{ .x = 580, .y = 350 }, destination, source).?);
    try std.testing.expectEqual(protocol.Point{ .x = 1916, .y = 1076 }, clientToDesktop(.{ .x = 1059, .y = 619 }, destination, source).?);
}

test "preview ignores header letterbox and exclusive image edges" {
    const source: protocol.Rect = .{ .x = -10, .y = 20, .width = 100, .height = 200 };
    const destination = letterbox(.{ .x = 0, .y = 30, .width = 800, .height = 400 }, 100, 200).?;
    for ([_]protocol.Point{ .{ .x = 400, .y = 29 }, .{ .x = 299, .y = 100 }, .{ .x = 500, .y = 100 }, .{ .x = 400, .y = 430 } }) |point|
        try std.testing.expect(clientToDesktop(point, destination, source) == null);
    try std.testing.expectEqual(protocol.Point{ .x = 40, .y = 120 }, clientToDesktop(.{ .x = 400, .y = 230 }, destination, source).?);
}

test "preview drags snap points outside the image to its edge" {
    const destination: protocol.Rect = .{ .x = 100, .y = 80, .width = 960, .height = 540 };
    const source: protocol.Rect = .{ .x = -1920, .y = -1080, .width = 3840, .height = 2160 };
    // Past the right and bottom edges: the last desktop pixel row and column.
    try std.testing.expectEqual(protocol.Point{ .x = 1916, .y = 1076 }, clientToDesktopClamped(.{ .x = 5000, .y = 5000 }, destination, source).?);
    // Above the image (over the header) and left of it: the first pixel.
    try std.testing.expectEqual(protocol.Point{ .x = -1920, .y = -1080 }, clientToDesktopClamped(.{ .x = -30, .y = 0 }, destination, source).?);
    // Inside the image it matches the unclamped mapping.
    try std.testing.expectEqual(clientToDesktop(.{ .x = 580, .y = 350 }, destination, source).?, clientToDesktopClamped(.{ .x = 580, .y = 350 }, destination, source).?);
}

test "preview mapping handles upscaling and refuses unrepresentable desktop points" {
    const destination: protocol.Rect = .{ .x = -100, .y = -50, .width = 200, .height = 100 };
    const source: protocol.Rect = .{ .x = -5, .y = 7, .width = 100, .height = 50 };
    try std.testing.expectEqual(protocol.Point{ .x = 94, .y = 56 }, clientToDesktop(.{ .x = 99, .y = 49 }, destination, source).?);
    try std.testing.expect(clientToDesktop(.{ .x = 99, .y = 49 }, destination, .{ .x = std.math.maxInt(i32), .y = 0, .width = 100, .height = 50 }) == null);
    try std.testing.expect(clientToDesktop(.{ .x = 0, .y = 0 }, .{ .x = 0, .y = 0, .width = 0, .height = 10 }, source) == null);
}

test "preview timer caps requests and slows during controller activity" {
    try std.testing.expect(frameDue(0, null, false));
    try std.testing.expect(frameDue(0, null, true));
    try std.testing.expect(!frameDue(1099, 1000, false));
    try std.testing.expect(frameDue(1100, 1000, false));
    try std.testing.expect(!frameDue(1399, 1000, true));
    try std.testing.expect(frameDue(1400, 1000, true));
    try std.testing.expect(!frameDue(999, 1000, false));
}
