//! Lazy local desktop sessions over a private Unix domain socket. Requests are
//! never replayed: losing a response cannot establish whether input landed.
//! Options are borrowed until deinit; the allocator must support concurrent use.
const std = @import("std");
const test_tier = @import("test_tier");
const io_mod = @import("../shared/io.zig");
const protocol = @import("protocol.zig");
const local_endpoint = @import("local_endpoint.zig");
const telemetry = @import("../telemetry/telemetry.zig");

const Allocator = std.mem.Allocator;
const ParsedResponse = std.json.Parsed(protocol.Response);
const stop_grace_ms: u32 = 1_000;
const heartbeat_ms: u32 = 5_000;
/// The agent closes a session after 15 seconds without a controller frame.
/// Heartbeats keep a fixed cadence from each send, so waiting this long for an
/// acknowledgement still leaves the agent a frame within its idle window. The
/// acknowledgement shares the agent's single output stream with large
/// screenshot responses and may queue behind one on a slow uplink.
const keepalive_timeout_ms: u32 = 10_000;

pub const LocalOptions = struct {
    socket_path: ?[]const u8 = null,
    helper_exe: ?[]const u8 = null,
    auto_launch: bool = true,
};

pub const Target = union(enum) {
    local: LocalOptions,
};

pub const Options = struct {
    target: Target = .{ .local = .{} },
    machine_id: []const u8 = "",
    public_key_b64: []const u8 = "",
    virtual_desktop: bool = false,
};

pub const virtual_desktop_unavailable_message = "Virtual desktop could not be established. Update the Windows reirin-computer agent or turn computer_virtual_desktop off. The controller did not fall back to the real desktop.";

pub fn deadlineMs(op: protocol.Op) u32 {
    const extra: u64 = switch (op) {
        .act => |action| switch (action) {
            .drag => |drag| @as(u64, @min(drag.path.len, 300_000 / 20)) * 20,
            .hold_key => |hold| hold.ms,
            .wait => |waiting| waiting.ms,
            else => 0,
        },
        .settle => |settle| settle.timeout_ms,
        .observe => |observe| @as(u64, 30_000) + if (observe.settle) |settle| settle.timeout_ms else @as(u64, 0),
        else => 0,
    };
    return @intCast(@min(@as(u64, 30_000) + extra, 300_000));
}

pub const Client = struct {
    alloc: Allocator,
    options: Options,
    generation: u64 = 0,
    /// Nested storage belongs to hello_response until disconnect or shutdown.
    hello: ?protocol.HelloResult = null,
    hello_response: ?ParsedResponse = null,
    connection: ?*Connection = null,
    operation_mutex: std.Io.Mutex = .init,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    /// Borrowed for the duration of a serialized runtime batch.
    cancel_flag: ?*const std.atomic.Value(bool) = null,

    pub fn init(alloc: Allocator, options: Options) Client {
        return .{ .alloc = alloc, .options = options };
    }

    pub fn deinit(self: *Client) void {
        self.shutdown();
    }

    /// Start a new caller-owned action only after the previous one has drained.
    /// Requests within that action must not erase an interrupt between calls.
    pub fn resetCancellation(self: *Client) void {
        self.operation_mutex.lockUncancelable(io_mod.getIo());
        defer self.operation_mutex.unlock(io_mod.getIo());
        self.cancel_requested.store(false, .release);
    }

    pub fn ensureStarted(self: *Client, telemetry_ctx: telemetry.Context) !void {
        self.operation_mutex.lockUncancelable(io_mod.getIo());
        defer self.operation_mutex.unlock(io_mod.getIo());
        try self.ensure_started_locked(telemetry_ctx);
    }

    /// Caller owns the parsed response, including every nested string/slice.
    pub fn request(self: *Client, op: protocol.Op, telemetry_ctx: telemetry.Context) !ParsedResponse {
        return self.request_with_timeout(op, deadlineMs(op), telemetry_ctx);
    }

    fn request_with_timeout(self: *Client, op: protocol.Op, timeout_ms: u32, telemetry_ctx: telemetry.Context) !ParsedResponse {
        self.operation_mutex.lockUncancelable(io_mod.getIo());
        defer self.operation_mutex.unlock(io_mod.getIo());
        if (self.connection) |connection| if (connection.failure_value() != null) {
            self.stop_locked();
            return error.ComputerConnectionClosed;
        };
        try self.ensure_started_locked(telemetry_ctx);
        return self.exchange_locked(op, timeout_ms, true) catch |err| {
            if ((err != error.Cancelled and err != error.ComputerTimedOut) or self.connection.?.failure_value() != null) self.stop_locked();
            return err;
        };
    }

    /// Interrupt-thread safe. The request owner sends cancel, waits for the
    /// interrupted operation to finish, then releases all input within 1 second.
    pub fn cancel(self: *Client) void {
        if (self.cancel_requested.swap(true, .acq_rel)) return;
        if (self.operation_mutex.tryLock()) {
            defer self.operation_mutex.unlock(io_mod.getIo());
            if (self.connection != null) self.cancel_locked(0, false) catch self.stop_locked();
        }
    }

    pub fn releaseAll(self: *Client) void {
        self.operation_mutex.lockUncancelable(io_mod.getIo());
        defer self.operation_mutex.unlock(io_mod.getIo());
        if (self.connection != null) self.release_locked();
    }

    /// Closing a controller session must not shut down the installed agent.
    pub fn shutdown(self: *Client) void {
        self.cancel_requested.store(true, .release);
        self.operation_mutex.lockUncancelable(io_mod.getIo());
        defer self.operation_mutex.unlock(io_mod.getIo());
        if (self.connection != null) self.release_locked();
        self.stop_locked();
    }

    fn ensure_started_locked(self: *Client, telemetry_ctx: telemetry.Context) !void {
        if (self.is_cancelled()) return error.Cancelled;
        if (self.connection) |connection| {
            if (connection.failure_value() == null) return;
            self.stop_locked();
        }
        self.connection = try Connection.create(self.alloc, self.options, &self.cancel_requested, self.cancel_flag, telemetry_ctx);
        errdefer self.stop_locked();
        var response = self.exchange_locked(.{ .hello = .{ .desktop = if (self.options.virtual_desktop) .virtual else null } }, 30_000, true) catch |err| {
            // Strict older agents reject the unknown field with an id=0 error.
            if (self.options.virtual_desktop and err == error.ComputerProtocolViolation) return error.ComputerVirtualDesktopUnavailable;
            return err;
        };
        errdefer response.deinit();
        if (response.value.@"error" != null) return if (self.options.virtual_desktop) error.ComputerVirtualDesktopUnavailable else error.ComputerHandshakeFailed;
        const hello = response.value.result.?.hello;
        if (hello.protocol != protocol.version) return error.ComputerProtocolViolation;
        if (self.options.virtual_desktop and hello.desktop != .virtual) return error.ComputerVirtualDesktopUnavailable;
        try self.connection.?.start_heartbeat();
        self.hello_response = response;
        self.hello = hello;
    }

    fn exchange_locked(self: *Client, op: protocol.Op, timeout_ms: u32, cancellable: bool) !ParsedResponse {
        const connection = self.connection.?;
        const id = connection.take_id();
        try connection.register(0, id, op);
        defer connection.clear(0);
        const deadline = after_ms(timeout_ms);
        connection.write(op, id, if (cancellable) deadlineMs(op) else timeout_ms, deadline, if (cancellable) &self.cancel_requested else null, if (cancellable) self.cancel_flag else null) catch |err| {
            // A canceled write may have delivered a complete input request.
            // Abort, never replay it or reuse the Noise nonce/socket.
            connection.fail(err);
            return err;
        };
        while (true) {
            if (cancellable and self.is_cancelled()) {
                self.cancel_locked(id, true) catch |err| connection.fail(err);
                return error.Cancelled;
            }
            if (try connection.take(0)) |response| return response;
            if (expired(deadline)) {
                // The write completed, so the Noise nonce is unambiguous.
                // Drain the original reply before clearing its request slot.
                if (cancellable) {
                    self.cancel_locked(id, true) catch |err| connection.fail(err);
                } else connection.fail(error.ComputerTimedOut);
                return error.ComputerTimedOut;
            }
            try connection.wait_change(0, deadline);
        }
    }

    fn cancel_locked(self: *Client, target: u64, pending_request: bool) !void {
        const connection = self.connection.?;
        const deadline = after_ms(stop_grace_ms);
        const ops = [_]protocol.Op{ .{ .cancel = .{ .target = target } }, .release_all };
        for (ops, 1..) |op, slot| try connection.register(slot, connection.take_id(), op);
        defer connection.clear(1);
        defer connection.clear(2);
        var received = [_]bool{ !pending_request, false, false };
        for (ops, 1..) |op, slot| {
            try connection.write(op, connection.pending[slot].id, stop_grace_ms, deadline, null, null);
            // release_all is serialized on the agent; do not enqueue it until
            // both the cancel acknowledgement and the original reply arrive.
            while (true) {
                var waiting_slot: ?usize = null;
                for (received[0 .. slot + 1], 0..) |*done, pending_slot| {
                    if (done.*) continue;
                    if (try connection.take(pending_slot)) |response| {
                        defer response.deinit();
                        if (pending_slot != 0 and response.value.@"error" != null) return error.ComputerReleaseFailed;
                        done.* = true;
                    } else if (waiting_slot == null) waiting_slot = pending_slot;
                }
                const pending_slot = waiting_slot orelse break;
                if (expired(deadline)) return error.ComputerTimedOut;
                try connection.wait_change(pending_slot, deadline);
            }
        }
    }

    fn release_locked(self: *Client) void {
        var response = self.exchange_locked(.release_all, stop_grace_ms, false) catch {
            self.stop_locked();
            return;
        };
        defer response.deinit();
        if (response.value.@"error" != null) self.stop_locked();
    }

    fn is_cancelled(self: *Client) bool {
        return self.cancel_requested.load(.acquire) or (if (self.cancel_flag) |flag| flag.load(.acquire) else false);
    }

    fn stop_locked(self: *Client) void {
        if (self.connection) |connection| {
            connection.destroy();
            self.connection = null;
            self.generation +%= 1;
        }
        self.hello = null;
        if (self.hello_response) |response| response.deinit();
        self.hello_response = null;
    }
};

const Pending = struct {
    active: bool = false,
    id: u64 = 0,
    expected: std.meta.Tag(protocol.Result) = .done,
    response: ?ParsedResponse = null,
    received: bool = false,
    /// One waiter per request slot. Never reset while a waiter can be live;
    /// register/clear replace this event only after its owning wait has ended.
    changed: std.Io.Event = .unset,
};

const LocalChannel = struct {
    stream: local_endpoint.Stream,
    read_buf: [8192]u8 = undefined,
    read_pos: usize = 0,
    read_len: usize = 0,
};

const Channel = union(enum) {
    local: LocalChannel,

    fn abort(self: *Channel) void {
        switch (self.*) {
            .local => |*local| local.stream.interrupt(),
        }
    }

    fn deinit(self: *Channel) void {
        switch (self.*) {
            .local => |*local| local.stream.close(),
        }
    }
};

const Connection = struct {
    alloc: Allocator,
    channel: Channel,
    reader_thread: ?std.Thread = null,
    heartbeat_thread: ?std.Thread = null,
    mutex: std.Io.Mutex = .init,
    send_mutex: std.Io.Mutex = .init,
    stopped: std.Io.Event = .unset,
    stopping: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    next_id: std.atomic.Value(u64) = .init(1),
    pending: [4]Pending = .{ .{}, .{}, .{}, .{} },

    fn create(alloc: Allocator, options: Options, cancel: *const std.atomic.Value(bool), external_cancel: ?*const std.atomic.Value(bool), _: telemetry.Context) !*Connection {
        switch (options.target) {
            .local => |local| {
                var stream = try local_endpoint.connectOrLaunch(alloc, .{
                    .socket_path = local.socket_path,
                    .helper_exe = local.helper_exe,
                    .auto_launch = local.auto_launch,
                    .cancel = cancel,
                    .external_cancel = external_cancel,
                });
                errdefer stream.close();
                const self = try alloc.create(Connection);
                errdefer alloc.destroy(self);
                self.* = .{ .alloc = alloc, .channel = .{ .local = .{ .stream = stream } } };
                self.reader_thread = try io_mod.spawnThread(.{}, reader_main, .{self});
                return self;
            },
        }
    }

    fn start_heartbeat(self: *Connection) !void {
        self.heartbeat_thread = try io_mod.spawnThread(.{}, heartbeat_main, .{self});
    }

    fn destroy(self: *Connection) void {
        self.stopping.store(true, .release);
        self.channel.abort();
        self.stopped.set(io_mod.getIo());
        self.notify_all();
        if (self.heartbeat_thread) |thread| thread.join();
        if (self.reader_thread) |thread| thread.join();
        self.channel.deinit();
        for (0..self.pending.len) |slot| self.clear(slot);
        self.alloc.destroy(self);
    }

    fn take_id(self: *Connection) u64 {
        return self.next_id.fetchAdd(1, .monotonic);
    }

    fn register(self: *Connection, slot: usize, id: u64, op: protocol.Op) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.failure) |err| return err;
        self.pending[slot] = .{ .active = true, .id = id, .expected = switch (op) {
            .hello => .hello,
            .capture => .image,
            .windows => .windows,
            .tree => .tree,
            .settle => .settled,
            .observe => .scene,
            .act => |action| if (action == .cursor) .cursor else .done,
            else => .done,
        } };
    }

    fn clear(self: *Connection, slot: usize) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const response = self.pending[slot].response;
        self.pending[slot] = .{};
        self.mutex.unlock(io_mod.getIo());
        if (response) |parsed| parsed.deinit();
    }

    fn take(self: *Connection, slot: usize) !?ParsedResponse {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.failure) |err| return err;
        if (self.pending[slot].response) |response| {
            self.pending[slot].response = null;
            return response;
        }
        return null;
    }

    fn failure_value(self: *Connection) ?anyerror {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.failure;
    }

    fn fail(self: *Connection, err: anyerror) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.failure == null) self.failure = err;
        self.mutex.unlock(io_mod.getIo());
        self.stopping.store(true, .release);
        self.channel.abort();
        self.stopped.set(io_mod.getIo());
        self.notify_all();
    }

    fn notify_all(self: *Connection) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (&self.pending) |*pending| if (pending.active) pending.changed.set(io_mod.getIo());
    }

    fn wait_change(self: *Connection, slot: usize, deadline: std.Io.Clock.Timestamp) !void {
        // A response remains signaled until its sole owner takes it and clears
        // the slot. Independent request/heartbeat waits never share an Event.
        self.pending[slot].changed.waitTimeout(io_mod.getIo(), .{ .deadline = earlier(after_ms(5), deadline) }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return error.Cancelled,
        };
    }

    fn write(self: *Connection, op: protocol.Op, id: u64, timeout_ms: u32, deadline: std.Io.Clock.Timestamp, cancel: ?*const std.atomic.Value(bool), external_cancel: ?*const std.atomic.Value(bool)) !void {
        const frame = try protocol.encodeFrame(self.alloc, protocol.Request{ .id = id, .deadline_ms = timeout_ms, .op = op });
        defer self.alloc.free(frame);
        const Event = union(enum) { written: anyerror!void, control: anyerror!void };
        var buffer: [2]Event = undefined;
        var select: std.Io.Select(Event) = .init(io_mod.getIo(), &buffer);
        defer select.cancelDiscard();
        try io_mod.selectConcurrent(&select, .control, wait_control, .{ deadline, cancel, external_cancel });
        try io_mod.selectConcurrent(&select, .written, write_frame, .{ self, frame, deadline });
        switch (try select.await()) {
            .written => |result| try result,
            .control => |result| {
                try result;
                unreachable;
            },
        }
    }

    fn write_frame(self: *Connection, frame: []const u8, _: std.Io.Clock.Timestamp) anyerror!void {
        try self.send_mutex.lock(io_mod.getIo());
        defer self.send_mutex.unlock(io_mod.getIo());
        switch (self.channel) {
            .local => |*local| {
                try local.stream.writeAll(frame);
            },
        }
    }

    fn receive_frame(self: *Connection) !?[]u8 {
        switch (self.channel) {
            .local => |*local| {
                var line: std.ArrayList(u8) = .empty;
                defer line.deinit(self.alloc);
                while (true) {
                    if (self.stopping.load(.acquire)) return null;
                    if (local.read_pos < local.read_len) {
                        const chunk = local.read_buf[local.read_pos..local.read_len];
                        if (std.mem.findScalar(u8, chunk, '\n')) |nl| {
                            if (line.items.len + nl > protocol.max_frame_bytes) return error.ComputerProtocolViolation;
                            try line.appendSlice(self.alloc, chunk[0..nl]);
                            local.read_pos += nl + 1;
                            return try line.toOwnedSlice(self.alloc);
                        }
                        if (line.items.len + chunk.len > protocol.max_frame_bytes) return error.ComputerProtocolViolation;
                        try line.appendSlice(self.alloc, chunk);
                        local.read_pos = local.read_len;
                    }
                    const n = local.stream.read(&local.read_buf) catch {
                        if (self.stopping.load(.acquire)) return null;
                        return error.ComputerConnectionClosed;
                    };
                    if (n == 0) {
                        if (line.items.len != 0) return error.ComputerConnectionClosed;
                        return null;
                    }
                    local.read_pos = 0;
                    local.read_len = n;
                }
            },
        }
    }

    fn reader_main(self: *Connection) void {
        while (!self.stopping.load(.acquire)) {
            const plaintext = (self.receive_frame() catch |err| {
                self.fail(err);
                return;
            }) orelse {
                self.fail(error.ComputerConnectionClosed);
                return;
            };
            defer self.alloc.free(plaintext);
            if (plaintext.len == 0 or std.mem.findScalar(u8, plaintext, '\n') != null) {
                self.fail(error.ComputerProtocolViolation);
                return;
            }
            var response = protocol.decodeFrame(protocol.Response, self.alloc, plaintext) catch |err| {
                self.fail(if (err == error.OutOfMemory) err else error.ComputerProtocolViolation);
                return;
            };
            self.mutex.lockUncancelable(io_mod.getIo());
            var matched = false;
            const value = response.value;
            if ((value.result == null) != (value.@"error" == null)) {
                for (&self.pending) |*pending| {
                    if (pending.active and !pending.received and pending.id == value.id and
                        (value.result == null or std.meta.activeTag(value.result.?) == pending.expected))
                    {
                        pending.response = response;
                        pending.received = true;
                        pending.changed.set(io_mod.getIo());
                        matched = true;
                        break;
                    }
                }
            }
            self.mutex.unlock(io_mod.getIo());
            if (!matched) {
                response.deinit();
                self.fail(error.ComputerProtocolViolation);
                return;
            }
        }
    }

    fn heartbeat_main(self: *Connection) void {
        var next = after_ms(heartbeat_ms);
        while (!self.stopping.load(.acquire)) {
            self.stopped.waitTimeout(io_mod.getIo(), .{ .deadline = next }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return,
            };
            if (self.stopping.load(.acquire)) return;
            next = after_ms(heartbeat_ms);
            self.heartbeat() catch |err| {
                self.fail(err);
                return;
            };
        }
    }

    fn heartbeat(self: *Connection) !void {
        const id = self.take_id();
        const op: protocol.Op = .{ .cancel = .{ .target = 0 } };
        try self.register(3, id, op);
        defer self.clear(3);
        const deadline = after_ms(keepalive_timeout_ms);
        try self.write(op, id, keepalive_timeout_ms, deadline, null, null);
        while (true) {
            if (try self.take(3)) |response| {
                defer response.deinit();
                if (response.value.@"error" != null) return error.ComputerKeepaliveFailed;
                return;
            }
            if (expired(deadline)) return error.ComputerKeepaliveTimedOut;
            try self.wait_change(3, deadline);
        }
    }
};

fn wait_control(deadline: std.Io.Clock.Timestamp, cancel: ?*const std.atomic.Value(bool), external_cancel: ?*const std.atomic.Value(bool)) anyerror!void {
    while (true) {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
        if (external_cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
        if (expired(deadline)) return error.ComputerTimedOut;
        try earlier(after_ms(5), deadline).wait(io_mod.getIo());
    }
}

fn after_ms(ms: u32) std.Io.Clock.Timestamp {
    return .fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(ms) });
}

fn expired(deadline: std.Io.Clock.Timestamp) bool {
    return !std.Io.Clock.Timestamp.compare(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake), .lt, deadline);
}

fn earlier(a: std.Io.Clock.Timestamp, b: std.Io.Clock.Timestamp) std.Io.Clock.Timestamp {
    return if (std.Io.Clock.Timestamp.compare(a, .lt, b)) a else b;
}

test "computer remote client drag deadlines widen before multiplying bounded point counts" {
    // Deadline calculation inspects only length, never any point storage.
    const points: [15_001]protocol.Point = undefined;
    try std.testing.expectEqual(@as(u32, 50_020), deadlineMs(.{ .act = .{ .drag = .{ .path = points[0..1001] } } }));
    try std.testing.expectEqual(@as(u32, 111_920), deadlineMs(.{ .act = .{ .drag = .{ .path = points[0..protocol.max_drag_points] } } }));
    try std.testing.expectEqual(@as(u32, 300_000), deadlineMs(.{ .act = .{ .drag = .{ .path = points[0..13_500] } } }));
    try std.testing.expectEqual(@as(u32, 300_000), deadlineMs(.{ .act = .{ .drag = .{ .path = points[0..15_000] } } }));
    try std.testing.expectEqual(@as(u32, 300_000), deadlineMs(.{ .act = .{ .drag = .{ .path = &points } } }));
    try std.testing.expectEqual(@as(u32, 300_000), deadlineMs(.{ .act = .{ .hold_key = .{ .keys = &.{"shift"}, .ms = std.math.maxInt(u32) } } }));
}

test "computer hello omits desktop when off and decodes optional v2 hello fields" {
    const alloc = std.testing.allocator;
    const real = try protocol.encodeFrame(alloc, protocol.Request{ .id = 1, .op = .{ .hello = .{} } });
    defer alloc.free(real);
    try std.testing.expectEqualStrings("{\"id\":1,\"deadline_ms\":30000,\"op\":{\"hello\":{\"protocol\":2,\"protected_pids\":[]}}}\n", real);
    const virtual = try protocol.encodeFrame(alloc, protocol.Request{ .id = 1, .op = .{ .hello = .{ .desktop = .virtual } } });
    defer alloc.free(virtual);
    try std.testing.expect(std.mem.find(u8, virtual, "\"desktop\":\"virtual\"") != null);
    const old = try protocol.decodeFrame(protocol.Request, alloc, real);
    defer old.deinit();
    try std.testing.expect(old.value.op.hello.desktop == null);
    const old_result = try protocol.decodeFrame(protocol.Response, alloc, "{\"id\":1,\"result\":{\"hello\":{\"protocol\":2,\"helper_version\":\"old\",\"platform\":\"windows\",\"session\":\"win32\",\"displays\":[],\"permissions\":{\"screen_capture\":\"granted\",\"input\":\"granted\",\"accessibility\":\"granted\"},\"capabilities\":{\"tree\":false,\"element_actions\":false,\"unicode_text\":true,\"jpeg\":false}}}}");
    defer old_result.deinit();
    try std.testing.expect(old_result.value.result.?.hello.desktop == null);
}

test "computer local client exchanges NDJSON frames, releases on shutdown, and skips gateway" {
    try test_tier.requireSlow();
    if (comptime !local_endpoint.supported()) return test_tier.skip(.platform_unsupported, "local Unix socket client requires Linux or macOS");
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "p", .fromMode(0o700));
    var priv_dir = try tmp.dir.openDir(io, "p", .{ .iterate = true });
    defer priv_dir.close(io);
    try priv_dir.setPermissions(io, .fromMode(0o700));
    const priv_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "p");
    defer alloc.free(priv_path);
    const sock_path = try std.fs.path.join(alloc, &.{ priv_path, "c.sock" });
    defer alloc.free(sock_path);
    if (sock_path.len >= std.Io.net.UnixAddress.max_len) return;

    const LocalServer = struct {
        io_backend: std.Io.Threaded = .init_single_threaded,
        listener: std.Io.net.Server,
        thread: ?std.Thread = null,
        failure: ?anyerror = null,
        releases: std.atomic.Value(u32) = .init(0),

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            const server_io = self.io_backend.io();
            const stream = try self.listener.accept(server_io);
            defer stream.close(server_io);
            var read_buf: [4096]u8 = undefined;
            var reader = stream.reader(server_io, &read_buf);
            var writer = stream.writer(server_io, &.{});
            while (true) {
                var line: std.ArrayList(u8) = .empty;
                defer line.deinit(std.testing.allocator);
                while (true) {
                    const byte = reader.interface.takeByte() catch |err| switch (err) {
                        error.EndOfStream => return,
                        else => return err,
                    };
                    if (byte == '\n') break;
                    try line.append(std.testing.allocator, byte);
                }
                var parsed = try protocol.decodeFrame(protocol.Request, std.testing.allocator, line.items);
                defer parsed.deinit();
                const req = parsed.value;
                const result: protocol.Result = switch (req.op) {
                    .hello => .{ .hello = .{
                        .protocol = protocol.version,
                        .helper_version = "local-test",
                        .platform = .linux,
                        .session = "x11",
                        .displays = &.{.{ .id = 1, .frame = .{ .x = 0, .y = 0, .width = 1280, .height = 720 }, .primary = true }},
                        .permissions = .{ .screen_capture = .granted, .input = .granted, .accessibility = .granted },
                        .capabilities = .{ .tree = true, .element_actions = true, .unicode_text = true, .jpeg = false },
                    } },
                    .windows => .{ .windows = &.{.{ .id = 7, .app = "terminal", .title = "Local", .frame = .{ .x = 0, .y = 0, .width = 800, .height = 600 }, .focused = true }} },
                    .release_all => blk: {
                        _ = self.releases.fetchAdd(1, .release);
                        break :blk .{ .done = .{} };
                    },
                    .cancel => .{ .done = .{} },
                    else => return error.UnexpectedLocalTestOp,
                };
                const frame = try protocol.encodeFrame(std.testing.allocator, protocol.Response{ .id = req.id, .result = result });
                defer std.testing.allocator.free(frame);
                writer.interface.writeAll(frame) catch return writer.err orelse error.WriteFailed;
            }
        }
    };

    var server_state: LocalServer = .{ .listener = undefined };
    const address = try std.Io.net.UnixAddress.init(sock_path);
    server_state.listener = try address.listen(server_state.io_backend.io(), .{});
    defer server_state.listener.deinit(server_state.io_backend.io());
    try priv_dir.setFilePermissions(io, "c.sock", .fromMode(0o600), .{ .follow_symlinks = false });
    server_state.thread = try io_mod.spawnThread(.{}, LocalServer.run, .{&server_state});
    defer if (server_state.thread) |thread| thread.join();

    var client = Client.init(alloc, .{ .target = .{ .local = .{ .socket_path = sock_path, .auto_launch = false } } });
    defer client.deinit();
    try client.ensureStarted(.{});
    try std.testing.expectEqualStrings("local-test", client.hello.?.helper_version);

    var windows_resp = try client.request(.{ .windows = .{} }, .{});
    defer windows_resp.deinit();
    try std.testing.expectEqual(@as(usize, 1), windows_resp.value.result.?.windows.len);
    try std.testing.expectEqualStrings("Local", windows_resp.value.result.?.windows[0].title);

    client.shutdown();
    server_state.thread.?.join();
    server_state.thread = null;
    if (server_state.failure) |err| return err;
    try std.testing.expectEqual(@as(u32, 1), server_state.releases.load(.acquire));
}
