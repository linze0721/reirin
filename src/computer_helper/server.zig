const std = @import("std");
const test_tier = @import("test_tier");
const protocol = @import("computer_protocol");
const Backend = @import("backend.zig").Backend;
const Control = @import("control.zig").Control;
const observe = @import("observe.zig");

/// A frame transport carries one JSON value without an NDJSON delimiter.
/// The server owns each non-null frame returned by `receive` and frees it with
/// the supplied allocator. `send` borrows its frame only for the callback.
pub const Transport = struct {
    ctx: *anyopaque,
    receive: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!?[]u8,
    send: *const fn (ctx: *anyopaque, frame: []const u8) anyerror!void,
    /// Wake a blocked receive before the server cancels and joins its reader.
    /// Relay sockets must supply this; stdio uses cancellable std.Io reads.
    cancel_receive: ?*const fn (ctx: *anyopaque) void = null,
};

const StdioTransport = struct {
    io: std.Io,
    input: *std.Io.Reader,

    fn receive(ctx: *anyopaque, alloc: std.mem.Allocator) !?[]u8 {
        const self: *StdioTransport = @ptrCast(@alignCast(ctx));
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(alloc);
        while (true) {
            const byte = self.input.takeByte() catch |err| switch (err) {
                error.EndOfStream => {
                    if (line.items.len != 0) return error.IncompleteFrame;
                    return null;
                },
                else => return err,
            };
            if (byte == '\n') return try line.toOwnedSlice(alloc);
            if (line.items.len == protocol.max_frame_bytes) return error.FrameTooLarge;
            try line.append(alloc, byte);
        }
    }

    fn send(ctx: *anyopaque, frame: []const u8) !void {
        const self: *StdioTransport = @ptrCast(@alignCast(ctx));
        try std.Io.File.stdout().writeStreamingAll(self.io, frame);
        try std.Io.File.stdout().writeStreamingAll(self.io, "\n");
    }
};

/// A dedicated reader accepts cancellation while the single backend worker runs.
/// Request storage crosses threads only while protected by `mutex`.
const Server = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    backend: *Backend,
    transport: Transport,
    protected_pids: ?[]const u32 = null,
    remote: bool = false,
    gateway: ?observe.Gateway = null,
    ocr_cache: observe.Cache,
    displays: []const protocol.Display = &.{},
    tree_supported: bool = false,
    mutex: std.Io.Mutex = .init,
    ready: std.Io.Condition = .init,
    output_mutex: std.Io.Mutex = .init,
    pending: ?std.json.Parsed(protocol.Request) = null,
    active_id: ?u64 = null,
    cancel_on_close: bool = false,
    cancel: std.atomic.Value(bool) = .init(false),
    closed: bool = false,
    reader_error: ?anyerror = null,
    handshake: bool = false,

    fn send(self: *Server, response: protocol.Response) !void {
        const frame = try protocol.encodeFrame(self.alloc, response);
        defer self.alloc.free(frame);
        self.output_mutex.lockUncancelable(self.io);
        defer self.output_mutex.unlock(self.io);
        try self.transport.send(self.transport.ctx, frame[0 .. frame.len - 1]);
    }

    fn fail(self: *Server, id: u64, code: protocol.ErrorCode, message: []const u8) !void {
        try self.send(.{ .id = id, .@"error" = .{ .code = code, .message = message } });
    }

    fn rejectInvalidRequest(self: *Server, frame: []const u8) !void {
        // Recover only an unambiguous envelope. The typed decoder remains strict
        // and this fallback never admits an unknown or malformed operation.
        const envelope = protocol.decodeFrame(struct {
            id: u64,
            deadline_ms: u32 = 30_000,
            op: std.json.Value,
        }, self.alloc, frame) catch {
            try self.fail(0, .bad_request, "Invalid computer helper request");
            return;
        };
        defer envelope.deinit();
        const op = envelope.value.op;
        if (op == .object and op.object.count() == 1) {
            const name = op.object.keys()[0];
            if (std.meta.stringToEnum(std.meta.Tag(protocol.Op), name) == null) {
                try self.fail(envelope.value.id, .unsupported, "Unknown computer helper operation");
                return;
            }
            if (op.object.get("act")) |action| {
                if (action == .object and action.object.count() == 1) {
                    if (std.meta.stringToEnum(std.meta.Tag(protocol.Action), action.object.keys()[0]) == null) {
                        try self.fail(envelope.value.id, .unsupported, "Unknown computer helper action");
                        return;
                    }
                }
            }
        }
        try self.fail(envelope.value.id, .bad_request, "Invalid computer helper request");
    }

    fn readerMain(self: *Server) void {
        self.readRequests() catch |err| {
            self.mutex.lockUncancelable(self.io);
            self.reader_error = err;
            self.mutex.unlock(self.io);
        };
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        // Remote disconnect aborts every operation. Stdio EOF still permits a
        // final hello or observation from a one-shot protocol client to finish.
        if (self.cancel_on_close)
            self.cancel.store(true, .release);
        self.ready.signal(self.io);
        self.mutex.unlock(self.io);
    }

    fn readRequests(self: *Server) !void {
        var greeting_received = false;
        while (true) {
            const frame = (self.transport.receive(self.transport.ctx, self.alloc) catch |err| {
                if (err == error.FrameTooLarge)
                    try self.fail(0, .bad_request, "Frame exceeds the 24 MiB limit");
                return err;
            }) orelse return;
            defer self.alloc.free(frame);
            if (frame.len > protocol.max_frame_bytes) {
                try self.fail(0, .bad_request, "Frame exceeds the 24 MiB limit");
                return error.FrameTooLarge;
            }
            const parsed = protocol.decodeFrame(protocol.Request, self.alloc, frame) catch {
                try self.rejectInvalidRequest(frame);
                continue;
            };
            const request = parsed.value;
            if (!greeting_received and request.op != .hello) {
                parsed.deinit();
                try self.fail(request.id, .bad_request, "hello must be the first request");
                continue;
            }
            self.mutex.lockUncancelable(self.io);
            if (request.op == .cancel) {
                if (self.active_id == request.op.cancel.target)
                    self.cancel.store(true, .release);
                self.mutex.unlock(self.io);
                parsed.deinit();
                try self.send(.{ .id = request.id, .result = .{ .done = .{} } });
                continue;
            }
            if (self.active_id != null) {
                self.mutex.unlock(self.io);
                parsed.deinit();
                try self.fail(request.id, .busy, "Another computer request is executing");
                continue;
            }
            self.cancel.store(false, .release);
            if (request.op == .hello) greeting_received = true;
            self.active_id = request.id;
            // A requested shutdown is graceful, not a lost relay connection.
            self.cancel_on_close = request.op != .shutdown and (self.remote or request.op == .act);
            self.pending = parsed;
            self.ready.signal(self.io);
            self.mutex.unlock(self.io);
            if (request.op == .shutdown) return;
        }
    }

    fn work(self: *Server) !void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.pending == null and !self.closed)
                self.ready.waitUncancelable(self.io, &self.mutex);
            const parsed = self.pending orelse {
                const err = self.reader_error;
                self.mutex.unlock(self.io);
                if (err) |value| return value;
                return;
            };
            self.pending = null;
            self.mutex.unlock(self.io);
            defer parsed.deinit();
            const request = parsed.value;
            var arena: std.heap.ArenaAllocator = .init(self.alloc);
            defer arena.deinit();
            const alloc = arena.allocator();
            const control: Control = .{
                .io = self.io,
                .cancel = &self.cancel,
                .deadline = std.Io.Timestamp.now(self.io, .awake).addDuration(.fromMilliseconds(@min(request.deadline_ms, 300_000))),
            };
            const response: protocol.Response = response: {
                const result = self.execute(alloc, request.op, &control) catch |err| {
                    self.backend.releaseAll() catch {};
                    break :response .{
                        .id = request.id,
                        .@"error" = .{
                            .code = errorCode(err),
                            // Static messages and error names contain no request text or window contents.
                            .message = switch (err) {
                                error.ElementNotVisible => "element not visible",
                                error.DesktopLocked => "screen saver or lock screen is active; someone at this machine must dismiss it",
                                error.UnsupportedVirtualDesktop => "virtual desktop is only available on Windows agents",
                                error.VirtualModifiersUnsupported => "hold_key and modifiers on pointer actions are not supported on virtual desktops; use a key chord instead",
                                error.VirtualFocusUnsupported => "foreground focus is not supported on virtual desktops; target a window or use a native UI Automation element",
                                error.LegacyProviderUnsupported => "legacy MSAA/Win32 UI Automation providers are unsafe on virtual desktops; use a native provider",
                                error.ConsoleLaunchUnsupported => "console applications are not supported on virtual desktops because Windows Terminal can escape to the real desktop",
                                error.ShellLaunchUnsupported => "explorer.exe is not supported on virtual desktops because shell windows are hosted outside the launch job; launch the target application directly",
                                error.LaunchWindowTimeout => "application produced no window on the virtual desktop within 10 seconds; launched processes were terminated; windows outside the launch job were asked to close, but closing cannot be guaranteed",
                                error.InvalidLaunchExecutable => "pass an explicit .exe executable name or absolute .exe path",
                                else => @errorName(err),
                            },
                        },
                    };
                };
                break :response .{ .id = request.id, .result = result };
            };
            // Finish admission before publishing the response: a controller can
            // submit its next request as soon as it receives that frame.
            self.mutex.lockUncancelable(self.io);
            self.active_id = null;
            self.mutex.unlock(self.io);
            try self.send(response);
            if (request.op == .shutdown) return;
        }
    }

    fn execute(self: *Server, alloc: std.mem.Allocator, op: protocol.Op, control: *const Control) !protocol.Result {
        try control.check();
        if (!self.handshake and op != .hello) return error.BadRequest;
        if (op == .hello) {
            if (self.handshake or op.hello.protocol != protocol.version) return error.BadRequest;
            const hello = try self.backend.hello(alloc, self.protected_pids orelse op.hello.protected_pids, op.hello.desktop, control);
            try control.check();
            self.handshake = true;
            self.displays = try self.alloc.dupe(protocol.Display, hello.displays);
            self.tree_supported = hello.capabilities.tree;
            return .{ .hello = hello };
        }
        if (op == .release_all or op == .shutdown) {
            try self.backend.releaseAll();
            return .{ .done = .{} };
        }
        if (op == .settle) return .{ .settled = try observe.settle(self.backend, alloc, op.settle, self.displays, control) };
        if (op == .observe) return .{ .scene = try observe.observe(self.backend, alloc, op.observe, self.displays, self.tree_supported, self.gateway, &self.ocr_cache, control) };
        const result = try self.backend.execute(alloc, op, control);
        try control.check();
        return result;
    }
};

pub fn serve(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, journal_path: ?[]const u8) !void {
    var backend = try Backend.init(alloc, io, environ, journal_path);
    defer backend.deinit();
    var input_buffer: [8192]u8 = undefined;
    var input = std.Io.File.stdin().reader(io, &input_buffer);
    var stdio: StdioTransport = .{ .io = io, .input = &input.interface };
    try serveFrames(alloc, io, &backend, .{ .ctx = &stdio, .receive = StdioTransport.receive, .send = StdioTransport.send }, null, false, null);
}

/// Serve one authenticated relay session using the runtime's persistent backend.
/// The backend, PID slice, and transport context must outlive this call. The
/// controller's hello PIDs are ignored, including when this slice is empty.
/// The caller must enforce a 15-second idle timeout in `receive`; a timeout or
/// close cancels the active request. Every exit releases held input after the
/// reader has joined, without deinitializing the caller-owned backend.
pub fn serveTransport(alloc: std.mem.Allocator, io: std.Io, backend: *Backend, transport: Transport, protected_pids: []const u32, gateway: ?observe.Gateway) !void {
    const result = serveFrames(alloc, io, backend, transport, protected_pids, true, gateway);
    try backend.releaseAll();
    return result;
}

fn serveFrames(alloc: std.mem.Allocator, io: std.Io, backend: *Backend, transport: Transport, protected_pids: ?[]const u32, remote: bool, gateway: ?observe.Gateway) !void {
    var server: Server = .{
        .alloc = alloc,
        .io = io,
        .backend = backend,
        .transport = transport,
        .protected_pids = protected_pids,
        .remote = remote,
        .cancel_on_close = remote,
        .gateway = gateway,
        .ocr_cache = .{ .alloc = alloc },
    };
    defer alloc.free(server.displays);
    defer server.ocr_cache.deinit();
    defer if (server.pending) |parsed| parsed.deinit();
    // Native observation calls and image work do not yield to std.Io. Give
    // remote control frames their own OS thread so pings and cancellation can
    // be acknowledged even while the persistent backend worker is occupied.
    // Stdio retains cancellable I/O because it has no socket shutdown hook.
    if (remote) {
        const reader = try std.Thread.spawn(.{}, Server.readerMain, .{&server});
        defer {
            transport.cancel_receive.?(transport.ctx);
            reader.join();
        }
        try server.work();
        return;
    }
    var reader = try std.Io.concurrent(io, Server.readerMain, .{&server});
    defer reader.cancel(io);
    try server.work();
}

fn errorCode(err: anyerror) protocol.ErrorCode {
    return switch (err) {
        error.BadRequest, error.InvalidUtf8, error.InvalidKey, error.InvalidCharacter, error.InvalidLaunchExecutable => .bad_request,
        error.Unsupported,
        error.UnsupportedVirtualDesktop,
        error.VirtualModifiersUnsupported,
        error.VirtualFocusUnsupported,
        error.LegacyProviderUnsupported,
        error.ConsoleLaunchUnsupported,
        error.ShellLaunchUnsupported,
        => .unsupported,
        error.UnsupportedWayland => .unsupported_wayland,
        error.PermissionDenied, error.AccessDenied => .permission_denied,
        error.NoDisplay => .no_display,
        error.NoSuchWindow => .no_such_window,
        error.StaleSnapshot => .stale_snapshot,
        error.NoSuchElement, error.ElementNotVisible => .no_such_element,
        error.OutOfBounds => .out_of_bounds,
        error.TargetOccluded => .target_occluded,
        error.ProtectedTarget => .protected_target,
        error.PointerGrabbed => .pointer_grabbed,
        error.FocusFailed => .focus_failed,
        error.ModalBlocked => .modal_blocked,
        error.UipiBlocked => .uipi_blocked,
        error.DesktopLocked => .desktop_locked,
        error.Timeout, error.LaunchWindowTimeout => .timeout,
        error.Cancelled, error.Canceled => .cancelled,
        error.Busy => .busy,
        else => .internal,
    };
}

test "computer helper requires one compatible hello before execution" {
    var server: Server = .{
        .alloc = std.testing.allocator,
        .io = std.testing.io,
        .ocr_cache = .{ .alloc = std.testing.allocator },
        // These preconditions must reject before consulting the backend.
        .backend = undefined,
        .transport = undefined,
    };
    const control: Control = .{
        .io = std.testing.io,
        .cancel = &server.cancel,
        .deadline = .fromNanoseconds(std.math.maxInt(i96)),
    };
    try std.testing.expectError(error.BadRequest, server.execute(std.testing.allocator, .release_all, &control));
    try std.testing.expectError(error.BadRequest, server.execute(std.testing.allocator, .{ .hello = .{ .protocol = protocol.version + 1 } }, &control));
    server.handshake = true;
    try std.testing.expectError(error.BadRequest, server.execute(std.testing.allocator, .{ .hello = .{} }, &control));
}

const TestTransport = struct {
    io: std.Io = std.testing.io,
    mutex: std.Io.Mutex = .init,
    ready: std.Io.Condition = .init,
    requests: []const []const u8,
    responses: std.ArrayList([]u8) = .empty,
    next: usize = 0,
    wait_for_cancel: bool = false,
    cancelled: bool = false,

    fn deinit(self: *TestTransport) void {
        for (self.responses.items) |frame| std.testing.allocator.free(frame);
        self.responses.deinit(std.testing.allocator);
    }

    fn transport(self: *TestTransport) Transport {
        return .{ .ctx = self, .receive = receive, .send = send, .cancel_receive = cancelReceive };
    }

    fn receive(ctx: *anyopaque, alloc: std.mem.Allocator) !?[]u8 {
        const self: *TestTransport = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (!self.cancelled and (self.responses.items.len < self.next or
            (self.wait_for_cancel and self.next == self.requests.len)))
            self.ready.waitUncancelable(self.io, &self.mutex);
        if (self.cancelled or self.next == self.requests.len) return null;
        const frame = self.requests[self.next];
        self.next += 1;
        return try alloc.dupe(u8, frame);
    }

    fn send(ctx: *anyopaque, frame: []const u8) !void {
        const self: *TestTransport = @ptrCast(@alignCast(ctx));
        try std.testing.expect(std.mem.findScalar(u8, frame, '\n') == null);
        const copy = try std.testing.allocator.dupe(u8, frame);
        errdefer std.testing.allocator.free(copy);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.responses.append(std.testing.allocator, copy);
        self.ready.signal(self.io);
    }

    fn cancelReceive(ctx: *anyopaque) void {
        const self: *TestTransport = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.cancelled = true;
        self.ready.signal(self.io);
    }

    fn response(self: *TestTransport, index: usize) !std.json.Parsed(protocol.Response) {
        return protocol.decodeFrame(protocol.Response, std.testing.allocator, self.responses.items[index]);
    }
};

test "computer relay transport preserves hello ordering cancellation and deadlines" {
    var transport: TestTransport = .{ .requests = &.{
        "not json",
        "{\"id\":1,\"op\":{\"release_all\":{}}}",
        "{\"id\":2,\"op\":{\"hello\":{\"protected_pids\":[999999]}}}",
        "{\"id\":3,\"op\":{\"hello\":{}}}",
        "{\"id\":4,\"op\":{\"cancel\":{\"target\":0}}}",
        "{\"id\":5,\"deadline_ms\":0,\"op\":{\"release_all\":{}}}",
        "{\"id\":6,\"op\":{\"shutdown\":{}}}",
    } };
    defer transport.deinit();
    const entries = [_:null]?[*:0]const u8{"DISPLAY="};
    var backend = try Backend.init(std.testing.allocator, std.testing.io, .{ .block = .{ .slice = &entries } }, null);
    defer backend.deinit();
    try serveTransport(std.testing.allocator, std.testing.io, &backend, transport.transport(), &.{123}, null);
    try std.testing.expectEqualSlices(u32, &.{123}, backend.protected_pids);
    try std.testing.expectEqual(@as(usize, 7), transport.responses.items.len);
    for ([_]usize{ 0, 1, 3 }) |index| {
        const parsed = try transport.response(index);
        defer parsed.deinit();
        try std.testing.expectEqual(protocol.ErrorCode.bad_request, parsed.value.@"error".?.code);
    }
    const hello = try transport.response(2);
    defer hello.deinit();
    try std.testing.expect(hello.value.result.? == .hello);
    const heartbeat = try transport.response(4);
    defer heartbeat.deinit();
    try std.testing.expect(heartbeat.value.result.? == .done);
    const expired = try transport.response(5);
    defer expired.deinit();
    try std.testing.expectEqual(protocol.ErrorCode.timeout, expired.value.@"error".?.code);
    const shutdown = try transport.response(6);
    defer shutdown.deinit();
    try std.testing.expect(shutdown.value.result.? == .done);
    try std.testing.expect(transport.cancelled);

    var reconnect: TestTransport = .{ .requests = &.{
        "{\"id\":7,\"op\":{\"hello\":{\"protected_pids\":[999999]}}}",
        "{\"id\":8,\"op\":{\"shutdown\":{}}}",
    } };
    defer reconnect.deinit();
    try serveTransport(std.testing.allocator, std.testing.io, &backend, reconnect.transport(), &.{456}, null);
    try std.testing.expectEqualSlices(u32, &.{456}, backend.protected_pids);
    try std.testing.expectEqual(@as(usize, 2), reconnect.responses.items.len);
    const reconnected_hello = try reconnect.response(0);
    defer reconnected_hello.deinit();
    try std.testing.expect(reconnected_hello.value.result.? == .hello);
}

test "computer relay correlates unknown operations and actions without closing the session" {
    var transport: TestTransport = .{ .requests = &.{
        "{\"id\":20,\"op\":{\"hello\":{}}}",
        "{\"id\":21,\"op\":{\"retired_capture_mode\":{}}}",
        "{\"id\":22,\"op\":{\"act\":{\"retired_pointer_mode\":{\"window\":42}}}}",
        "{\"id\":23,\"op\":{\"act\":{\"click\":{}}}}",
        "{\"id\":24,\"id\":25,\"op\":{\"act\":{\"retired_pointer_mode\":{}}}}",
        "{\"id\":26,\"op\":{\"release_all\":{}}}",
        "{\"id\":27,\"op\":{\"shutdown\":{}}}",
    } };
    defer transport.deinit();
    const entries = [_:null]?[*:0]const u8{"DISPLAY="};
    var backend = try Backend.init(std.testing.allocator, std.testing.io, .{ .block = .{ .slice = &entries } }, null);
    defer backend.deinit();
    try serveTransport(std.testing.allocator, std.testing.io, &backend, transport.transport(), &.{}, null);
    try std.testing.expectEqual(@as(usize, 7), transport.responses.items.len);
    for ([_]u64{ 20, 21, 22, 23, 0, 26, 27 }, 0..) |id, index| {
        const response = try transport.response(index);
        defer response.deinit();
        try std.testing.expectEqual(id, response.value.id);
        switch (index) {
            0 => try std.testing.expect(response.value.result.? == .hello),
            1, 2 => try std.testing.expectEqual(protocol.ErrorCode.unsupported, response.value.@"error".?.code),
            3, 4 => try std.testing.expectEqual(protocol.ErrorCode.bad_request, response.value.@"error".?.code),
            else => try std.testing.expect(response.value.result.? == .done),
        }
    }
}

test "computer relay rejects virtual desktops with an unsupported response" {
    if (comptime @import("builtin").os.tag != .linux) return test_tier.skip(.platform_unsupported, "virtual desktop rejection fixture requires Linux");
    var transport: TestTransport = .{ .requests = &.{
        "{\"id\":1,\"op\":{\"hello\":{\"desktop\":\"virtual\",\"protected_pids\":[999999]}}}",
        "{\"id\":2,\"op\":{\"release_all\":{}}}",
        "{\"id\":3,\"op\":{\"hello\":{\"desktop\":\"real\"}}}",
        "{\"id\":4,\"op\":{\"shutdown\":{}}}",
    } };
    defer transport.deinit();
    const entries = [_:null]?[*:0]const u8{"DISPLAY="};
    var backend = try Backend.init(std.testing.allocator, std.testing.io, .{ .block = .{ .slice = &entries } }, null);
    defer backend.deinit();
    try serveTransport(std.testing.allocator, std.testing.io, &backend, transport.transport(), &.{123}, null);
    try std.testing.expectEqual(@as(usize, 4), transport.responses.items.len);
    const rejected = try transport.response(0);
    defer rejected.deinit();
    try std.testing.expectEqual(@as(u64, 1), rejected.value.id);
    try std.testing.expectEqual(protocol.ErrorCode.unsupported, rejected.value.@"error".?.code);
    try std.testing.expectEqualStrings("virtual desktop is only available on Windows agents", rejected.value.@"error".?.message);
    const before_hello = try transport.response(1);
    defer before_hello.deinit();
    try std.testing.expectEqual(protocol.ErrorCode.bad_request, before_hello.value.@"error".?.code);
    const accepted = try transport.response(2);
    defer accepted.deinit();
    try std.testing.expect(accepted.value.result.? == .hello);
    try std.testing.expect(accepted.value.result.?.hello.desktop == null);
    try std.testing.expectEqualSlices(u32, &.{123}, backend.protected_pids);
    const shutdown = try transport.response(3);
    defer shutdown.deinit();
    try std.testing.expect(shutdown.value.result.? == .done);
}

test "computer helper maps virtual desktop errors to wire failures" {
    for ([_]anyerror{
        error.UnsupportedVirtualDesktop,
        error.VirtualModifiersUnsupported,
        error.VirtualFocusUnsupported,
        error.LegacyProviderUnsupported,
        error.ConsoleLaunchUnsupported,
        error.ShellLaunchUnsupported,
    }) |err| try std.testing.expectEqual(protocol.ErrorCode.unsupported, errorCode(err));
    try std.testing.expectEqual(protocol.ErrorCode.timeout, errorCode(error.LaunchWindowTimeout));
    try std.testing.expectEqual(protocol.ErrorCode.bad_request, errorCode(error.InvalidLaunchExecutable));
}

test "computer relay transport wakes a blocked reader when response delivery fails" {
    const BrokenTransport = struct {
        input: TestTransport,

        fn send(_: *anyopaque, _: []const u8) !void {
            return error.ConnectionClosed;
        }
    };
    var transport: BrokenTransport = .{ .input = .{
        .requests = &.{"{\"id\":1,\"op\":{\"hello\":{\"protected_pids\":[999999]}}}"},
        .wait_for_cancel = true,
    } };
    defer transport.input.deinit();
    var callbacks = transport.input.transport();
    callbacks.send = BrokenTransport.send;
    const entries = [_:null]?[*:0]const u8{"DISPLAY="};
    var backend = try Backend.init(std.testing.allocator, std.testing.io, .{ .block = .{ .slice = &entries } }, null);
    defer backend.deinit();
    try std.testing.expectError(error.ConnectionClosed, serveTransport(std.testing.allocator, std.testing.io, &backend, callbacks, &.{}, null));
    try std.testing.expectEqual(@as(usize, 0), backend.protected_pids.len);
    try std.testing.expect(transport.input.cancelled);
}

test "computer relay native reader acknowledges heartbeat and cancellation while backend blocks" {
    const Boundary = struct {
        input: TestTransport,
        armed: std.atomic.Value(bool) = .init(false),
        entered: std.atomic.Value(bool) = .init(false),
        released: std.atomic.Value(bool) = .init(false),
        timed_out: std.atomic.Value(bool) = .init(false),

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = allocate, .resize = resize, .remap = remap, .free = free } };
        }
        fn waitFor(self: *@This(), flag: *const std.atomic.Value(bool)) void {
            const deadline = std.Io.Timestamp.now(std.testing.io, .awake).addDuration(.fromSeconds(3));
            while (!flag.load(.acquire)) {
                // Deliberately do not yield to std.Io: native desktop work and
                // CPU-bound image encoding likewise cannot schedule a reader.
                if (std.Io.Timestamp.now(std.testing.io, .awake).nanoseconds >= deadline.nanoseconds) {
                    self.timed_out.store(true, .release);
                    return;
                }
                std.atomic.spinLoopHint();
            }
        }
        fn allocate(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, return_address: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.armed.swap(false, .acq_rel)) {
                self.entered.store(true, .release);
                self.waitFor(&self.released);
            }
            return std.testing.allocator.rawAlloc(len, alignment, return_address);
        }
        fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) bool {
            return std.testing.allocator.rawResize(memory, alignment, new_len, return_address);
        }
        fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, return_address: usize) ?[*]u8 {
            return std.testing.allocator.rawRemap(memory, alignment, new_len, return_address);
        }
        fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, return_address: usize) void {
            std.testing.allocator.rawFree(memory, alignment, return_address);
        }
        fn receive(ctx: *anyopaque, alloc: std.mem.Allocator) !?[]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const index = self.input.next;
            if (index == self.input.requests.len) return null;
            if (index == 1) self.waitFor(&self.entered);
            self.input.mutex.lockUncancelable(self.input.io);
            defer self.input.mutex.unlock(self.input.io);
            const required: usize = switch (index) {
                0, 1 => 0,
                2 => 1,
                3 => 2,
                else => index,
            };
            while (!self.input.cancelled and self.input.responses.items.len < required)
                self.input.ready.waitUncancelable(self.input.io, &self.input.mutex);
            if (index == 3) {
                self.released.store(true, .release);
                while (!self.input.cancelled and self.input.responses.items.len < 3)
                    self.input.ready.waitUncancelable(self.input.io, &self.input.mutex);
            }
            if (self.input.cancelled) return null;
            self.input.next += 1;
            return try alloc.dupe(u8, self.input.requests[index]);
        }
        fn send(ctx: *anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try TestTransport.send(&self.input, frame);
        }
        fn cancelReceive(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.released.store(true, .release);
            TestTransport.cancelReceive(&self.input);
        }
    };
    var boundary: Boundary = .{ .input = .{ .requests = &.{
        "{\"id\":1,\"op\":{\"hello\":{}}}",
        "{\"id\":2,\"op\":{\"cancel\":{\"target\":0}}}",
        "{\"id\":3,\"op\":{\"cancel\":{\"target\":1}}}",
        "{\"id\":4,\"op\":{\"hello\":{}}}",
        "{\"id\":5,\"op\":{\"shutdown\":{}}}",
    } } };
    defer boundary.input.deinit();
    const entries = [_:null]?[*:0]const u8{"DISPLAY="};
    // Use the real backend. Only its allocator system boundary blocks, at the
    // protected PID copy during hello; no backend collaborator is mocked.
    var backend = try Backend.init(boundary.allocator(), std.testing.io, .{ .block = .{ .slice = &entries } }, null);
    defer backend.deinit();
    boundary.armed.store(true, .release);
    try serveTransport(std.testing.allocator, std.testing.io, &backend, .{ .ctx = &boundary, .receive = Boundary.receive, .send = Boundary.send, .cancel_receive = Boundary.cancelReceive }, &.{123}, null);
    try std.testing.expect(!boundary.timed_out.load(.acquire));
    try std.testing.expectEqual(@as(usize, 5), boundary.input.responses.items.len);
    for ([_]u64{ 2, 3, 1, 4, 5 }, 0..) |id, index| {
        const response = try boundary.input.response(index);
        defer response.deinit();
        try std.testing.expectEqual(id, response.value.id);
        if (id == 1) {
            try std.testing.expectEqual(protocol.ErrorCode.cancelled, response.value.@"error".?.code);
        } else if (id == 4) {
            try std.testing.expect(response.value.result.? == .hello);
        } else try std.testing.expect(response.value.result.? == .done);
    }
}
