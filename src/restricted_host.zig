//! Composition-only bridge between the thin client and the restricted Host.
//! No daemon, endpoint, or worker is created. init is inert until connect.
//! Host sends copy into a bounded per-connection FIFO; staged sends reserve and
//! copy before an authoritative commit. The writer runs at unlocked poll/yield
//! boundaries; prepared tokens retain no Owner or receiver pointer.
const std = @import("std");
const connection_mod = @import("client/connection.zig");
const host_mod = @import("core/host/host.zig");
const restricted = @import("core/host/restricted.zig");
const jsonrpc = @import("core/shared/jsonrpc.zig");
const js_provider = @import("providers/js_host_stream_provider.zig");
const build_options = @import("build_options");
const host_target = @import("core/hosts/target.zig");
const js_host_workspace = @import("core/hosts/js_host_workspace.zig");
const outbound_fifo = @import("core/shared/outbound_fifo.zig");
const telemetry = @import("core/telemetry/telemetry.zig");

const OutboundState = struct {
    alloc: std.mem.Allocator,
    queue: outbound_fifo.Queue,
    refs: std.atomic.Value(usize) = .init(1),
    closed: bool = false,
    close_pending: bool = false,
    overflow_log_pending: bool = false,

    fn create(alloc: std.mem.Allocator) !*OutboundState {
        const self = try alloc.create(OutboundState);
        self.* = .{ .alloc = alloc, .queue = outbound_fifo.Queue.init(alloc, outbound_fifo.default_max_bytes) };
        return self;
    }

    fn retain(self: *OutboundState) void {
        const previous = self.refs.fetchAdd(1, .monotonic);
        std.debug.assert(previous != 0);
    }

    fn release(self: *OutboundState) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.queue.deinit();
        self.alloc.destroy(self);
    }

    fn cast(raw: *anyopaque) *OutboundState {
        return @ptrCast(@alignCast(raw));
    }

    fn send(raw: *anyopaque, line: []const u8) host_mod.SendError!void {
        const self = cast(raw);
        if (self.closed) return error.Disconnected;
        self.queue.push(line) catch |err| {
            self.fail();
            return switch (err) {
                error.Overflow => blk: {
                    self.overflow_log_pending = true;
                    break :blk error.Disconnected;
                },
                error.Closed => error.Disconnected,
                error.OutOfMemory => error.OutOfMemory,
            };
        };
    }

    fn prepare(raw: *anyopaque, line: []const u8) error{OutOfMemory}!host_mod.PreparedSend {
        const self = cast(raw);
        if (self.closed) return .disconnected;
        const token = self.queue.prepare(line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Closed => return .disconnected,
            error.Overflow => {
                self.fail();
                // Slow-consumer eviction cannot roll back product state.
                // The pump logs and notifies outside Host sends and locks.
                self.overflow_log_pending = true;
                return .disconnected;
            },
        };
        self.retain();
        return .{ .frame = .{
            .ctx = self,
            .token = token,
            .commit_fn = commitPrepared,
            .discard_fn = discardPrepared,
        } };
    }

    fn commitPrepared(raw: *anyopaque, token: *anyopaque) void {
        const self = cast(raw);
        // Queue.commit consumes even when disconnect already closed it. Never
        // copy/send again or look up a possibly destroyed/reconnected Owner.
        _ = self.queue.commit(@ptrCast(token));
        self.release();
    }

    fn discardPrepared(raw: *anyopaque, token: *anyopaque) void {
        const self = cast(raw);
        self.queue.discard(@ptrCast(token));
        self.release();
    }

    fn close(raw: *anyopaque) void {
        const self = cast(raw);
        if (self.closed) return;
        self.closed = true;
        self.close_pending = true;
        // Ordered EOF preserves committed final frames. Outstanding staged
        // tokens remain owned and will be dropped/discarded when consumed.
        self.queue.close(false);
    }

    fn fail(self: *OutboundState) void {
        self.closed = true;
        self.close_pending = true;
        self.queue.close(true);
    }

    fn logOverflow(self: *OutboundState) void {
        if (!self.overflow_log_pending) return;
        self.overflow_log_pending = false;
        telemetry.log(.warn, "host_transport", .{}, "restricted outbound queue overflow connection_id=1", .{});
    }
};

pub const Owner = struct {
    alloc: std.mem.Allocator,
    inputs: restricted.WasmInputs = .{},
    host: ?*host_mod.Host = null,
    connection: host_mod.Connection = undefined,
    receiver: ?connection_mod.Receiver = null,
    outbound: ?*OutboundState = null,
    draining: bool = false,
    locale: ?[]u8 = null,
    pulse: ?@import("core/agent/stream_provider.zig").CooperativePulse = null,
    polling: bool = false,
    workspace_host: js_host_workspace.Runtime = .{},

    /// The returned owner may move until backend() is called. No I/O occurs.
    pub fn init(alloc: std.mem.Allocator) Owner {
        return .{ .alloc = alloc };
    }

    /// The owner stays stable until the client disconnects and releases Backend.
    pub fn backend(self: *Owner) connection_mod.Backend {
        return .{ .context = self, .connect_fn = connect, .message_fn = message, .poll_fn = poll, .disconnect_fn = disconnect };
    }

    /// The writer drains before/after this UI pulse, which flushes controls but
    /// must never recursively enter Host.poll or disconnect a suspended Host.
    pub fn setPulse(self: *Owner, context: *anyopaque, run: *const fn (*anyopaque) anyerror!void) void {
        self.pulse = .{ .ctx = context, .run = run };
    }

    /// Call after App.deinit has disconnected the borrowed receiver.
    pub fn deinit(self: *Owner) void {
        disconnect(self);
        self.* = undefined;
    }

    fn cast(raw: *anyopaque) *Owner {
        return @ptrCast(@alignCast(raw));
    }

    fn connect(raw: *anyopaque, receiver: connection_mod.Receiver) !void {
        const self = cast(raw);
        if (self.host != null or self.receiver != null) return error.AlreadyConnected;
        const outbound = try OutboundState.create(self.alloc);
        errdefer outbound.release();
        if (comptime host_target.is_wasm) {
            self.workspace_host = js_host_workspace.Runtime.init(self.alloc) catch |err| switch (err) {
                error.WorkspaceUnavailable => .{},
                else => return err,
            };
        }
        var cfg = restricted.config(.{
            .providers = .{
                .host_configured = if (comptime host_target.is_wasm) js_provider.factory() else null,
                .host_settings_json = self.inputs.provider_settings,
            },
            .effort = self.inputs.effort,
            .fast = self.inputs.fast,
            .browser_terminal = true,
            .workspace_host = if (comptime host_target.is_wasm) self.workspace_host.capability() else null,
        });
        cfg.cooperative = true;
        cfg.cooperative_transport_pulse = .{ .ctx = self, .run = transportPulse };
        const host = try host_mod.Host.create(self.alloc, .{ .cfg = cfg });
        self.connection = .{ .id = 1, .info = .{ .kind = .tui, .protocol = 0, .reirin = true }, .ctx = outbound, .send_fn = OutboundState.send, .prepare_fn = OutboundState.prepare, .close_fn = OutboundState.close };
        self.receiver = receiver;
        self.host = host;
        self.outbound = outbound;
    }

    fn message(raw: *anyopaque, line: []const u8) !void {
        const self = cast(raw);
        const host = self.host orelse return error.Disconnected;
        if ((self.outbound orelse return error.Disconnected).closed) return error.Disconnected;
        var msg = try jsonrpc.parseMessage(self.alloc, line);
        defer jsonrpc.freeMessage(self.alloc, &msg);
        if (std.mem.eql(u8, msg.method, "_reirin/connection/configure")) {
            if (self.connection.info.protocol != 0) return error.AlreadyInitialized;
            const params = try std.json.parseFromSlice(std.json.Value, self.alloc, msg.params_raw orelse return error.InvalidParams, .{});
            defer params.deinit();
            try host.configureConnection(&self.connection, params.value);
            var writer = jsonrpc.Writer.initCallback(self, write);
            return writer.writeResponse(self.alloc, msg.id, "{}");
        }
        if (std.mem.eql(u8, msg.method, "initialize")) {
            if (self.connection.info.protocol != 0) return error.AlreadyInitialized;
            const params = try std.json.parseFromSlice(std.json.Value, self.alloc, msg.params_raw orelse return error.InvalidParams, .{});
            defer params.deinit();
            const meta = field(field(params.value, "_meta") orelse .null, "reirin") orelse .null;
            if (field(meta, "reirin_protocol")) |protocol| {
                if (protocol != .integer or protocol.integer != 1) return error.UnsupportedProtocol;
            }
            const configured_locale = self.connection.info.locale orelse "en";
            const locale = if (field(meta, "locale")) |value| (if (value == .string) value.string else configured_locale) else configured_locale;
            if (!std.mem.eql(u8, locale, "en") and !std.mem.eql(u8, locale, "zh") and !std.mem.eql(u8, locale, "ja")) return error.InvalidLocale;
            const owned_locale = try self.alloc.dupe(u8, locale);
            var retained_locale = false;
            defer if (!retained_locale) self.alloc.free(owned_locale);
            try host.initializeConnection(&self.connection, msg.params_raw);
            self.locale = owned_locale;
            retained_locale = true;
            self.connection.info.locale = owned_locale;
            self.connection.info.protocol = 1;
            host.connected(&self.connection);
            var result: std.Io.Writer.Allocating = .init(self.alloc);
            defer result.deinit();
            const empty = .{};
            try std.json.Stringify.value(.{
                .protocolVersion = @as(u32, 1),
                .agentInfo = .{ .name = "reirin", .version = build_options.version },
                .agentCapabilities = .{ .loadSession = true, .promptCapabilities = .{ .image = true }, .sessionCapabilities = .{ .list = empty, .@"resume" = empty } },
                ._meta = .{ .reirin = .{
                    .reirin_protocol = @as(u32, 1),
                    .connection_id = self.connection.id,
                    .locale = locale,
                    .profile = .{ .language = locale, .animations = "full" },
                } },
            }, .{}, &result.writer);
            var writer = jsonrpc.Writer.initCallback(self, write);
            return writer.writeResponse(self.alloc, msg.id, result.written());
        }
        if (self.connection.info.protocol == 0) return error.NotInitialized;
        // Hosted prompt admission only queues roots. Execution belongs to poll.
        host.message(&self.connection, line);
    }

    fn poll(raw: *anyopaque) !void {
        const self = cast(raw);
        if (self.polling or self.draining) return;
        const host = self.host orelse return error.Disconnected;
        self.polling = true;
        defer self.polling = false;
        try self.drainOutbound();
        if (self.outbound.?.closed) return;
        host.poll();
        try self.drainOutbound();
    }

    fn transportPulse(raw: *anyopaque) !void {
        const self = cast(raw);
        if (self.host == null) return;
        // Host.poll can suspend inside a provider. Drain at its explicit
        // transport yield so broker requests reach the UI before it answers.
        // No Host send callback or dispatch mutex is held at this boundary.
        try self.drainOutbound();
        if (self.pulse) |pulse| try pulse.pulse();
        try self.drainOutbound();
    }

    fn disconnect(raw: *anyopaque) void {
        const self = cast(raw);
        std.debug.assert(!self.polling and !self.draining);
        // Explicit disconnect abandons delivery. Suppress pulses and sends
        // while Host quiesces, retaining the borrowed sink until it returns.
        const host = self.host;
        self.host = null;
        const outbound = self.outbound;
        self.outbound = null;
        if (outbound) |state| {
            state.closed = true;
            state.close_pending = false;
            state.queue.close(true);
            state.logOverflow();
        }
        if (host) |active_host| {
            if (self.connection.info.protocol != 0) active_host.disconnected(&self.connection);
            active_host.destroy();
        }
        self.receiver = null;
        // Host destruction settles its own staged sends first. External staged
        // sends retain this closed queue independently until commit/discard.
        if (outbound) |state| state.release();
        if (self.locale) |locale| self.alloc.free(locale);
        self.locale = null;
    }

    fn write(raw: ?*anyopaque, line: []const u8) !void {
        const self = cast(raw.?);
        const outbound = self.outbound orelse return error.Disconnected;
        return OutboundState.send(outbound, std.mem.trimEnd(u8, line, "\r\n"));
    }

    fn drainOutbound(self: *Owner) !void {
        if (self.draining) return;
        const outbound = self.outbound orelse return;
        self.draining = true;
        defer self.draining = false;
        defer self.notifyClosed(outbound);
        while (outbound.queue.tryNext()) |frame| {
            // The byte cap includes this frame until the callback returns.
            // Always finish it, including a receiver failure or lost sink.
            defer outbound.queue.finish(frame);
            const receiver = self.receiver orelse {
                outbound.fail();
                return;
            };
            receiver.receive_fn(receiver.context, frame.bytes) catch |err| {
                outbound.fail();
                return err;
            };
        }
    }

    fn notifyClosed(self: *Owner, outbound: *OutboundState) void {
        outbound.logOverflow();
        if (!outbound.close_pending) return;
        outbound.close_pending = false;
        const receiver = self.receiver orelse return;
        // Clear before notification, never retaining a receiver across close.
        self.receiver = null;
        receiver.close_fn(receiver.context);
    }
};

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(name) else null;
}

test "restricted host owner is inert until the client connects" {
    var owner = Owner.init(std.testing.failing_allocator);
    defer owner.deinit();
    const backend = owner.backend();
    try std.testing.expect(owner.host == null);
    try std.testing.expect(owner.receiver == null);
    try std.testing.expect(owner.outbound == null);
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(&owner)), backend.context);
}

const TestReceiver = struct {
    lines: std.ArrayList([]u8) = .empty,
    closes: usize = 0,
    fail_receive: bool = false,

    fn receiver(self: *TestReceiver) connection_mod.Receiver {
        return .{ .context = self, .receive_fn = receive, .close_fn = closed };
    }

    fn receive(raw: *anyopaque, line: []const u8) !void {
        const self: *TestReceiver = @ptrCast(@alignCast(raw));
        if (self.fail_receive) return error.ReceiverFailed;
        const copy = try std.testing.allocator.dupe(u8, line);
        errdefer std.testing.allocator.free(copy);
        try self.lines.append(std.testing.allocator, copy);
    }

    fn closed(raw: *anyopaque) void {
        const self: *TestReceiver = @ptrCast(@alignCast(raw));
        self.closes += 1;
    }

    fn deinit(self: *TestReceiver) void {
        for (self.lines.items) |line| std.testing.allocator.free(line);
        self.lines.deinit(std.testing.allocator);
    }
};

test "restricted cooperative writer copies and delivers FIFO only from poll" {
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var sink: TestReceiver = .{};
    defer sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    const backend = owner.backend();
    try backend.connect_fn(backend.context, sink.receiver());

    var first = [_]u8{ 'f', 'i', 'r', 's', 't' };
    try owner.connection.send_fn(owner.connection.ctx, &first);
    @memset(&first, 'x');
    try owner.connection.send_fn(owner.connection.ctx, "second");
    try std.testing.expectEqual(@as(usize, 0), sink.lines.items.len);
    try std.testing.expectEqual(@as(usize, 11), owner.outbound.?.queue.queuedBytes());

    try backend.poll_fn(backend.context);
    try std.testing.expectEqual(@as(usize, 2), sink.lines.items.len);
    try std.testing.expectEqualStrings("first", sink.lines.items[0]);
    try std.testing.expectEqualStrings("second", sink.lines.items[1]);
    try std.testing.expectEqual(@as(usize, 0), owner.outbound.?.queue.queuedBytes());
    try std.testing.expectEqual(@as(usize, 0), sink.closes);
}

test "restricted cooperative overflow closes only its consumer without synchronous callbacks" {
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var sink: TestReceiver = .{};
    defer sink.deinit();
    var healthy_sink: TestReceiver = .{};
    defer healthy_sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    var healthy = Owner.init(std.testing.allocator);
    defer healthy.deinit();
    const backend = owner.backend();
    const healthy_backend = healthy.backend();
    try backend.connect_fn(backend.context, sink.receiver());
    try healthy_backend.connect_fn(healthy_backend.context, healthy_sink.receiver());
    owner.outbound.?.queue.max_bytes = 4;

    try owner.connection.send_fn(owner.connection.ctx, "1234");
    try std.testing.expectError(error.Disconnected, owner.connection.send_fn(owner.connection.ctx, "5"));
    try std.testing.expectError(error.Disconnected, owner.connection.send_fn(owner.connection.ctx, "6"));
    try std.testing.expectEqual(@as(usize, 0), owner.outbound.?.queue.queuedBytes());
    try std.testing.expectEqual(@as(usize, 0), sink.lines.items.len);
    try std.testing.expectEqual(@as(usize, 0), sink.closes);
    try std.testing.expect(owner.outbound.?.overflow_log_pending);

    try healthy.connection.send_fn(healthy.connection.ctx, "healthy");
    try healthy_backend.poll_fn(healthy_backend.context);
    try std.testing.expectEqualStrings("healthy", healthy_sink.lines.items[0]);
    try std.testing.expectEqual(@as(usize, 0), healthy_sink.closes);
    try backend.poll_fn(backend.context);
    try backend.poll_fn(backend.context);
    try std.testing.expectEqual(@as(usize, 0), sink.lines.items.len);
    try std.testing.expectEqual(@as(usize, 1), sink.closes);
    try std.testing.expect(owner.receiver == null);
    try std.testing.expect(!owner.outbound.?.overflow_log_pending);
}

test "restricted cooperative close delivers final frames before one deferred EOF" {
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var sink: TestReceiver = .{};
    defer sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    const backend = owner.backend();
    try backend.connect_fn(backend.context, sink.receiver());

    try owner.connection.send_fn(owner.connection.ctx, "last");
    owner.connection.close_fn(owner.connection.ctx);
    owner.connection.close_fn(owner.connection.ctx);
    try std.testing.expectEqual(@as(usize, 0), sink.lines.items.len);
    try std.testing.expectEqual(@as(usize, 0), sink.closes);
    try std.testing.expectError(error.Disconnected, owner.connection.send_fn(owner.connection.ctx, "too late"));
    try backend.poll_fn(backend.context);
    try std.testing.expectEqualStrings("last", sink.lines.items[0]);
    try std.testing.expectEqual(@as(usize, 1), sink.closes);
    try std.testing.expectEqual(@as(usize, 0), owner.outbound.?.queue.queuedBytes());
    try backend.poll_fn(backend.context);
    try std.testing.expectEqual(@as(usize, 1), sink.closes);
}

test "restricted cooperative receiver failure releases in-flight and queued frames" {
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var sink: TestReceiver = .{ .fail_receive = true };
    defer sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    const backend = owner.backend();
    try backend.connect_fn(backend.context, sink.receiver());
    try owner.connection.send_fn(owner.connection.ctx, "first");
    try owner.connection.send_fn(owner.connection.ctx, "discarded");

    try std.testing.expectError(error.ReceiverFailed, backend.poll_fn(backend.context));
    try std.testing.expectEqual(@as(usize, 0), owner.outbound.?.queue.queuedBytes());
    try std.testing.expectEqual(@as(usize, 1), sink.closes);
    try std.testing.expect(owner.receiver == null);
    try std.testing.expectError(error.Disconnected, owner.connection.send_fn(owner.connection.ctx, "late"));
}

test "restricted cooperative disconnect drops buffers and never retains an old receiver" {
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var old_sink: TestReceiver = .{};
    defer old_sink.deinit();
    var new_sink: TestReceiver = .{};
    defer new_sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    const backend = owner.backend();
    try backend.connect_fn(backend.context, old_sink.receiver());
    try owner.connection.send_fn(owner.connection.ctx, "discarded");
    owner.connection.close_fn(owner.connection.ctx);
    backend.disconnect_fn(backend.context);
    try std.testing.expect(owner.receiver == null);
    try std.testing.expect(owner.outbound == null);
    try std.testing.expectEqual(@as(usize, 0), old_sink.closes);

    try backend.connect_fn(backend.context, new_sink.receiver());
    try owner.connection.send_fn(owner.connection.ctx, "new");
    try backend.poll_fn(backend.context);
    try std.testing.expectEqual(@as(usize, 0), old_sink.lines.items.len);
    try std.testing.expectEqual(@as(usize, 0), old_sink.closes);
    try std.testing.expectEqualStrings("new", new_sink.lines.items[0]);
    try std.testing.expectEqual(@as(usize, 0), new_sink.closes);
}

test "restricted cooperative handshake responses use the same deferred FIFO" {
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var sink: TestReceiver = .{};
    defer sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    const backend = owner.backend();
    try backend.connect_fn(backend.context, sink.receiver());
    try backend.message_fn(backend.context,
        \\{"jsonrpc":"2.0","id":-1,"method":"_reirin/connection/configure","params":{"environment":{}}}
    );
    try backend.message_fn(backend.context,
        \\{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{},"clientInfo":{"name":"test","version":"0"},"_meta":{"reirin":{"reirin_protocol":1,"locale":"en"}}}}
    );
    try std.testing.expectEqual(@as(usize, 0), sink.lines.items.len);
    try backend.poll_fn(backend.context);
    try std.testing.expectEqual(@as(usize, 2), sink.lines.items.len);
    for (sink.lines.items, [_]i64{ -1, 0 }) |line, id| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, line, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(id, parsed.value.object.get("id").?.integer);
        try std.testing.expect(parsed.value.object.get("result") != null);
        try std.testing.expect(std.mem.findScalar(u8, line, '\n') == null);
    }
}

test "restricted cooperative transport yield pumps before UI and after control delivery" {
    const Pulse = struct {
        owner: *Owner,
        sink: *TestReceiver,
        called: bool = false,

        fn run(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqual(@as(usize, 1), self.sink.lines.items.len);
            try std.testing.expectEqualStrings("before UI", self.sink.lines.items[0]);
            try self.owner.connection.send_fn(self.owner.connection.ctx, "control reply");
            try std.testing.expectEqual(@as(usize, 1), self.sink.lines.items.len);
            self.called = true;
        }
    };
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var sink: TestReceiver = .{};
    defer sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    const backend = owner.backend();
    try backend.connect_fn(backend.context, sink.receiver());
    var ui: Pulse = .{ .owner = &owner, .sink = &sink };
    owner.setPulse(&ui, Pulse.run);
    try owner.connection.send_fn(owner.connection.ctx, "before UI");

    const transport_pulse = owner.host.?.registry.cfg.cooperative_transport_pulse.?;
    try transport_pulse.pulse();
    try std.testing.expect(ui.called);
    try std.testing.expectEqual(@as(usize, 2), sink.lines.items.len);
    try std.testing.expectEqualStrings("control reply", sink.lines.items[1]);
    try std.testing.expectEqual(@as(usize, 0), owner.outbound.?.queue.queuedBytes());
}

test "restricted cooperative overflow retains the active frame until its callback returns" {
    const Sink = struct {
        owner: *Owner,
        received: bool = false,
        closes: usize = 0,

        fn receive(raw: *anyopaque, line: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqual(@as(usize, 4), self.owner.outbound.?.queue.queuedBytes());
            try std.testing.expectError(error.Disconnected, self.owner.connection.send_fn(self.owner.connection.ctx, "x"));
            try std.testing.expectEqual(@as(usize, 0), self.closes);
            try std.testing.expectEqual(@as(usize, 4), self.owner.outbound.?.queue.queuedBytes());
            // Discarding queued frames cannot invalidate this borrowed frame.
            try std.testing.expectEqualStrings("full", line);
            self.received = true;
        }

        fn close(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.closes += 1;
        }
    };
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    var sink: Sink = .{ .owner = &owner };
    const backend = owner.backend();
    try backend.connect_fn(backend.context, .{ .context = &sink, .receive_fn = Sink.receive, .close_fn = Sink.close });
    owner.outbound.?.queue.max_bytes = 4;
    try owner.connection.send_fn(owner.connection.ctx, "full");

    try backend.poll_fn(backend.context);
    try std.testing.expect(sink.received);
    try std.testing.expectEqual(@as(usize, 1), sink.closes);
    try std.testing.expectEqual(@as(usize, 0), owner.outbound.?.queue.queuedBytes());
}

test "restricted prepared sends copy before commit and publish only in commit order" {
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var sink: TestReceiver = .{};
    defer sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    const backend = owner.backend();
    try backend.connect_fn(backend.context, sink.receiver());
    var allocation_gate = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    const outbound = owner.outbound.?;
    outbound.queue.alloc = allocation_gate.allocator();
    defer outbound.queue.alloc = std.testing.allocator;
    var borrowed = "first".*;
    var first = try owner.connection.prepare_fn(owner.connection.ctx, &borrowed);
    defer first.deinit();
    @memset(&borrowed, 'x');
    var second = try owner.connection.prepare_fn(owner.connection.ctx, "second");
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 3), owner.outbound.?.refs.load(.acquire));
    try std.testing.expectEqual(@as(usize, 11), owner.outbound.?.queue.queuedBytes());
    try backend.poll_fn(backend.context);
    try std.testing.expectEqual(@as(usize, 0), sink.lines.items.len);
    allocation_gate.fail_index = allocation_gate.alloc_index;

    second.commit();
    first.commit();
    try std.testing.expect(!allocation_gate.has_induced_failure);
    try std.testing.expect(first == .disconnected and second == .disconnected);
    try std.testing.expectEqual(@as(usize, 1), owner.outbound.?.refs.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), sink.lines.items.len);
    try backend.poll_fn(backend.context);
    try std.testing.expectEqual(@as(usize, 2), sink.lines.items.len);
    try std.testing.expectEqualStrings("second", sink.lines.items[0]);
    try std.testing.expectEqualStrings("first", sink.lines.items[1]);
}

test "restricted prepared send discard restores capacity without delivery" {
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var sink: TestReceiver = .{};
    defer sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    const backend = owner.backend();
    try backend.connect_fn(backend.context, sink.receiver());
    owner.outbound.?.queue.max_bytes = 4;
    var prepared = try owner.connection.prepare_fn(owner.connection.ctx, "full");
    defer prepared.deinit();
    prepared.deinit();
    try std.testing.expectEqual(@as(usize, 0), owner.outbound.?.queue.queuedBytes());
    try std.testing.expectEqual(@as(usize, 1), owner.outbound.?.refs.load(.acquire));
    try owner.connection.send_fn(owner.connection.ctx, "next");
    try backend.poll_fn(backend.context);
    try std.testing.expectEqual(@as(usize, 1), sink.lines.items.len);
    try std.testing.expectEqualStrings("next", sink.lines.items[0]);
}

test "restricted prepared overflow succeeds as a disconnected drop without synchronous callbacks" {
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var sink: TestReceiver = .{};
    defer sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    const backend = owner.backend();
    try backend.connect_fn(backend.context, sink.receiver());
    owner.outbound.?.queue.max_bytes = 4;
    var reserved = try owner.connection.prepare_fn(owner.connection.ctx, "full");
    defer reserved.deinit();
    var overflow = try owner.connection.prepare_fn(owner.connection.ctx, "x");
    defer overflow.deinit();
    try std.testing.expect(overflow == .disconnected);
    try std.testing.expect(owner.outbound.?.closed);
    try std.testing.expect(owner.outbound.?.overflow_log_pending);
    try std.testing.expectEqual(@as(usize, 0), sink.closes);
    try std.testing.expectEqual(@as(usize, 0), sink.lines.items.len);
    try std.testing.expectEqual(@as(usize, 4), owner.outbound.?.queue.queuedBytes());
    reserved.commit();
    try std.testing.expectEqual(@as(usize, 0), owner.outbound.?.queue.queuedBytes());
    try std.testing.expectEqual(@as(usize, 0), sink.closes);
    try backend.poll_fn(backend.context);
    try std.testing.expectEqual(@as(usize, 1), sink.closes);
    try std.testing.expectEqual(@as(usize, 0), sink.lines.items.len);
}

test "restricted prepared allocation failure leaves its live connection unchanged" {
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var sink: TestReceiver = .{};
    defer sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    const backend = owner.backend();
    try backend.connect_fn(backend.context, sink.receiver());
    const outbound = owner.outbound.?;
    const alloc = outbound.queue.alloc;
    outbound.queue.alloc = std.testing.failing_allocator;
    const result = owner.connection.prepare_fn(owner.connection.ctx, "allocation fails");
    outbound.queue.alloc = alloc;
    try std.testing.expectError(error.OutOfMemory, result);
    try std.testing.expect(!outbound.closed);
    try std.testing.expectEqual(@as(usize, 0), outbound.queue.queuedBytes());
    try std.testing.expectEqual(@as(usize, 1), outbound.refs.load(.acquire));
    try owner.connection.send_fn(owner.connection.ctx, "still connected");
    try backend.poll_fn(backend.context);
    try std.testing.expectEqualStrings("still connected", sink.lines.items[0]);
    try std.testing.expectEqual(@as(usize, 0), sink.closes);
}

test "restricted prepared tokens retain their old connection across reconnect" {
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var old_sink: TestReceiver = .{};
    defer old_sink.deinit();
    var new_sink: TestReceiver = .{};
    defer new_sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    defer owner.deinit();
    const backend = owner.backend();
    try backend.connect_fn(backend.context, old_sink.receiver());
    const old_outbound = owner.outbound.?;
    var committed = try owner.connection.prepare_fn(owner.connection.ctx, "old commit");
    defer committed.deinit();
    var discarded = try owner.connection.prepare_fn(owner.connection.ctx, "old discard");
    defer discarded.deinit();
    backend.disconnect_fn(backend.context);
    try std.testing.expect(owner.outbound == null);
    try std.testing.expect(old_outbound.closed);
    try std.testing.expectEqual(@as(usize, 2), old_outbound.refs.load(.acquire));

    try backend.connect_fn(backend.context, new_sink.receiver());
    try std.testing.expect(owner.outbound.? != old_outbound);
    committed.commit();
    try std.testing.expectEqual(@as(usize, 1), old_outbound.refs.load(.acquire));
    try std.testing.expectEqual(@as(usize, "old discard".len), old_outbound.queue.queuedBytes());
    discarded.deinit();
    try owner.connection.send_fn(owner.connection.ctx, "new connection");
    try backend.poll_fn(backend.context);
    try std.testing.expectEqual(@as(usize, 0), old_sink.lines.items.len);
    try std.testing.expectEqual(@as(usize, 0), old_sink.closes);
    try std.testing.expectEqual(@as(usize, 1), new_sink.lines.items.len);
    try std.testing.expectEqualStrings("new connection", new_sink.lines.items[0]);
}

test "restricted prepared tokens settle safely after their Owner is destroyed" {
    var home: @import("core/shared/test_env.zig").LeaseHome = undefined;
    try home.install(std.testing.allocator);
    defer home.deinit(std.testing.allocator);
    var sink: TestReceiver = .{};
    defer sink.deinit();
    var owner = Owner.init(std.testing.allocator);
    var owner_live = true;
    defer if (owner_live) owner.deinit();
    const backend = owner.backend();
    try backend.connect_fn(backend.context, sink.receiver());
    const outbound = owner.outbound.?;
    var committed = try owner.connection.prepare_fn(owner.connection.ctx, "commit after destroy");
    defer committed.deinit();
    var discarded = try owner.connection.prepare_fn(owner.connection.ctx, "discard after destroy");
    defer discarded.deinit();
    try std.testing.expectEqual(@as(*anyopaque, @ptrCast(outbound)), committed.frame.ctx);
    owner.deinit();
    owner_live = false;
    try std.testing.expectEqual(@as(usize, 2), outbound.refs.load(.acquire));
    committed.commit();
    committed.commit();
    try std.testing.expectEqual(@as(usize, 1), outbound.refs.load(.acquire));
    discarded.deinit();
    discarded.deinit();
    try std.testing.expectEqual(@as(usize, 0), sink.lines.items.len);
    try std.testing.expectEqual(@as(usize, 0), sink.closes);
}
