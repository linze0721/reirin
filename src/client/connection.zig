//! TUI wire transport: native daemon sockets or a cooperative callback adapter.
//! create() is inert; start() is gated by the caller's first rendered frame.
//! Events and their JSON values belong to the UI thread until Event.deinit().
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const native_available = builtin.cpu.arch != .wasm32 and builtin.cpu.arch != .wasm64;
const NativeStream = if (native_available) endpoint.Stream else void;
const NativeThread = if (native_available) std.Thread else void;
const endpoint = @import("../core/daemon/endpoint.zig");
const launcher = @import("../core/daemon/launcher.zig");
const io_mod = @import("../core/shared/io.zig");
const failure_text = @import("../core/daemon/failure_text.zig");

const Allocator = std.mem.Allocator;
const max_line_bytes = 16 * 1024 * 1024;
const max_queued_bytes = 32 * 1024 * 1024;
const max_pending_requests = 1024;
const initialize_timeout_ms = 3_000;

/// The composition root supplies this adapter; clients never import Host.
/// All hooks and receiver calls run on the same UI thread. message_fn borrows
/// one complete JSON object without its framing newline, only for the call.
pub const Backend = struct {
    context: *anyopaque,
    connect_fn: *const fn (*anyopaque, Receiver) anyerror!void,
    message_fn: *const fn (*anyopaque, []const u8) anyerror!void,
    poll_fn: *const fn (*anyopaque) anyerror!void,
    /// Detaches the sink and quiesces callbacks before returning. Ownership of
    /// the adapter stays with the composition root, which destroys it last.
    disconnect_fn: *const fn (*anyopaque) void,
};

pub const Receiver = struct {
    context: *anyopaque,
    /// Copies the borrowed line into the client's ordinary owned event queue.
    receive_fn: *const fn (*anyopaque, []const u8) anyerror!void,
    close_fn: *const fn (*anyopaque) void,
};

const Cooperative = struct {
    active: bool = false,
    pumping: bool = false,
    flushing: bool = false,
    sent_configure: bool = false,
    sent_initialize: bool = false,
    started_ms: i64 = 0,
    retry_at_ms: i64 = 0,
    delay_ms: i64 = 100,
    failure: ?anyerror = null,
};

pub const Options = struct {
    /// Explicit CLI/environment override only. null omits initialize locale so
    /// the daemon's negotiated profile locale remains authoritative.
    locale: ?[]const u8 = null,
    version: []const u8 = "0.0.1-dev.1",
    /// Borrowed argv strings, valid for the lifetime of the connection.
    debug_options: @import("../core/app/debug_options.zig").DebugOptions = .{},
    /// Borrowed only during create(); serialized once, sent before initialize
    /// on every connection so client environment and launch overrides persist.
    configure: ?std.json.Value = null,
    backend: ?Backend = null,
    wake_context: ?*anyopaque = null,
    /// Runs on a native worker or the cooperative UI thread, without the mutex.
    wake_fn: ?*const fn (?*anyopaque) void = null,
    kitty_graphics: bool = false,
    sixel: bool = false,
};

/// `failed` is terminal: its cause cannot be repaired by reconnecting (see
/// failure_text.terminal), so it is the worker's last state before stopping.
pub const State = enum { connecting, connected, disconnected, reconnecting, stopped, failed };
pub const StateChange = struct { state: State, err: ?anyerror = null };

pub const Message = struct {
    pub const Kind = enum { notification, response, server_request };

    line: []u8,
    parsed: std.json.Parsed(std.json.Value),
    kind: Kind,
    /// Correlated client request id; initialize uses zero. Not a server id.
    request_id: ?u64 = null,
    generation: u64,

    pub fn value(self: *const Message) std.json.Value {
        return self.parsed.value;
    }

    pub fn deinit(self: *Message, alloc: Allocator) void {
        self.parsed.deinit();
        alloc.free(self.line);
        self.* = undefined;
    }

    /// Takes ownership of line on success only. JSON strings may borrow it.
    fn parse(alloc: Allocator, line: []u8, generation: u64) !Message {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        errdefer parsed.deinit();
        const root = parsed.value;
        if (!is_string(field(root, "jsonrpc"), "2.0")) return error.InvalidRpcEnvelope;
        const id = field(root, "id");
        if (id) |value_id| {
            if (value_id != .integer and value_id != .string) return error.InvalidRpcEnvelope;
        }
        const result = field(root, "result");
        const rpc_error = field(root, "error");
        const kind: Kind = if (field(root, "method")) |method| blk: {
            if (method != .string or method.string.len == 0 or result != null or rpc_error != null)
                return error.InvalidRpcEnvelope;
            break :blk if (id != null) .server_request else .notification;
        } else blk: {
            if (id == null or (result == null) == (rpc_error == null)) return error.InvalidRpcEnvelope;
            if (rpc_error) |value_error| {
                const code = field(value_error, "code") orelse return error.InvalidRpcEnvelope;
                const text = field(value_error, "message") orelse return error.InvalidRpcEnvelope;
                if (code != .integer or text != .string) return error.InvalidRpcEnvelope;
            }
            break :blk .response;
        };
        return .{ .line = line, .parsed = parsed, .kind = kind, .generation = generation };
    }
};

pub const Event = union(enum) {
    state: StateChange,
    message: Message,
    /// A request whose outcome is unknown is never automatically replayed.
    request_failed: struct { id: u64, err: anyerror },

    pub fn deinit(self: *Event, alloc: Allocator) void {
        switch (self.*) {
            .message => |*message| message.deinit(alloc),
            else => {},
        }
        self.* = undefined;
    }

    fn bytes(self: *const Event) usize {
        return switch (self.*) {
            .message => |message| message.line.len,
            else => 0,
        };
    }
};

const Frame = struct { line: []u8 };
const Queue = struct {
    items: [max_pending_requests]Frame = undefined,
    head: usize = 0,
    count: usize = 0,
    bytes: usize = 0,

    fn append(self: *Queue, _: Allocator, line: []u8) !void {
        if (self.count == self.items.len or line.len > max_queued_bytes -| self.bytes)
            return error.OutboundQueueFull;
        self.items[(self.head + self.count) % self.items.len] = .{ .line = line };
        self.count += 1;
        self.bytes += line.len;
    }

    fn pop(self: *Queue) ?Frame {
        if (self.count == 0) return null;
        const frame = self.items[self.head];
        self.head = (self.head + 1) % self.items.len;
        self.count -= 1;
        self.bytes -= frame.line.len;
        return frame;
    }

    fn clear(self: *Queue, alloc: Allocator) void {
        while (self.pop()) |frame| free_outbound(alloc, frame.line);
    }
};

pub const Connection = struct {
    alloc: Allocator,
    options: Options,
    configure_line: ?[]u8 = null,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Event = .unset,
    stopped_wait_parked: if (builtin.is_test) std.Io.Event else void = if (builtin.is_test) .unset else {},
    event_space: std.Io.Condition = .init,
    worker: ?NativeThread = null,
    started: bool = false,
    stopping: bool = false,
    ready: bool = false,
    was_ready: bool = false,
    daemon_stopped: bool = false,
    reconnect_requested: bool = false,
    reconnect_delay_ms: i64 = 100,
    configured: bool = false,
    stream: ?NativeStream = null,
    read_failure: ?anyerror = null,
    generation: u64 = 0,
    next_id: u64 = 1,
    pending: std.AutoHashMapUnmanaged(u64, void) = .empty,
    requests: Queue = .{},
    responses: Queue = .{},
    events: [256]Event = undefined,
    event_head: usize = 0,
    event_count: usize = 0,
    event_bytes: usize = 0,
    stopped_event: bool = false,
    cooperative: Cooperative = .{},

    /// Native allocators must support concurrent use. Callback backends are
    /// single-threaded. Options strings/configuration are copied; backend and
    /// wake contexts stay borrowed until stop(). No I/O occurs before start().
    pub fn create(alloc: Allocator, options: Options) !*Connection {
        if (options.locale) |locale| {
            if (!std.mem.eql(u8, locale, "en") and !std.mem.eql(u8, locale, "zh") and !std.mem.eql(u8, locale, "ja"))
                return error.InvalidLocale;
        }
        const self = try alloc.create(Connection);
        errdefer alloc.destroy(self);
        const version = try alloc.dupe(u8, options.version);
        errdefer alloc.free(version);
        const locale = if (options.locale) |value_locale| try alloc.dupe(u8, value_locale) else null;
        errdefer if (locale) |value_locale| alloc.free(value_locale);
        const configure_line = if (options.configure) |configure|
            try encode(alloc, .{ .jsonrpc = "2.0", .id = @as(i64, -1), .method = "_reirin/connection/configure", .params = configure })
        else
            null;
        self.* = .{ .alloc = alloc, .options = .{
            .version = version,
            .locale = locale,
            .debug_options = options.debug_options,
            .wake_context = options.wake_context,
            .wake_fn = options.wake_fn,
            .backend = options.backend,
            .kitty_graphics = options.kitty_graphics,
            .sixel = options.sixel,
        }, .configure_line = configure_line };
        return self;
    }

    pub fn setGraphicsCapabilities(self: *Connection, kitty_graphics: bool, sixel: bool) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.options.kitty_graphics = kitty_graphics;
        self.options.sixel = sixel;
    }

    /// Call only after the first frame. Native I/O runs in background workers;
    /// a callback backend starts on the next poll(). Benchmarks never launch.
    pub fn start(self: *Connection) !void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stopping) return error.ClientStopped;
        if (self.started) return error.ClientAlreadyStarted;
        if (self.options.debug_options.bench) return error.DaemonLaunchDisabled;
        self.started = true;
        if (self.options.backend != null) {
            _ = self.push_locked(.{ .state = .{ .state = .connecting } });
        } else if (comptime native_available) {
            self.worker = io_mod.spawnThread(.{}, run, .{self}) catch |err| {
                self.started = false;
                return err;
            };
        } else {
            self.started = false;
            return error.DaemonEndpointUnsupported;
        }
    }

    /// Serializes borrowed params before returning. Before start, requests may
    /// queue; after start, admission requires a successfully initialized stream.
    /// A disconnect fails every admitted request instead of replaying mutations.
    pub fn request(self: *Connection, method: []const u8, params: anytype) !u64 {
        if (method.len == 0 or std.mem.eql(u8, method, "initialize")) return error.InvalidClientMethod;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stopping) return error.ClientStopped;
        if (self.started and !self.ready) return error.ClientDisconnected;
        if (self.pending.count() >= max_pending_requests) return error.TooManyRequests;
        if (self.next_id > std.math.maxInt(i64)) return error.RequestIdsExhausted;
        const id = self.next_id;
        const line = try encode(self.alloc, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params });
        errdefer free_outbound(self.alloc, line);
        try self.pending.ensureUnusedCapacity(self.alloc, 1);
        try self.requests.append(self.alloc, line);
        self.pending.putAssumeCapacity(id, {});
        self.next_id += 1;
        self.changed.set(io);
        return id;
    }

    /// Replies to this exact server request, preserving integer/string ids and
    /// rejecting requests retained across a reconnect. result is borrowed.
    pub fn respond(self: *Connection, message: *const Message, result: anytype) !void {
        const id = try server_id(message);
        const line = try encode(self.alloc, .{ .jsonrpc = "2.0", .id = id, .result = result });
        errdefer free_outbound(self.alloc, line);
        try self.queue_response(message.generation, line);
    }

    pub fn respond_error(self: *Connection, message: *const Message, code: i64, text: []const u8, data: anytype) !void {
        const id = try server_id(message);
        const line = try encode(self.alloc, .{
            .jsonrpc = "2.0",
            .id = id,
            .@"error" = .{ .code = code, .message = text, .data = data },
        });
        errdefer free_outbound(self.alloc, line);
        try self.queue_response(message.generation, line);
    }

    fn queue_response(self: *Connection, generation: u64, line: []u8) !void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stopping) return error.ClientStopped;
        const active = if (self.options.backend != null) self.cooperative.active else self.stream != null;
        if (!active or self.generation != generation or self.read_failure != null)
            return error.StaleServerRequest;
        try self.responses.append(self.alloc, line);
        self.changed.set(io);
    }

    /// Nonblocking; the caller owns the returned event and deinitializes it with
    /// the allocator passed to create(). Only the UI thread consumes events.
    pub fn next_event(self: *Connection) ?Event {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.event_count == 0) {
            if (!self.stopped_event) return null;
            self.stopped_event = false;
            return .{ .state = .{ .state = .stopped } };
        }
        const event = self.events[self.event_head];
        self.event_head = (self.event_head + 1) % self.events.len;
        self.event_count -= 1;
        self.event_bytes -= event.bytes();
        self.event_space.broadcast(io);
        return event;
    }

    /// UI-thread lifecycle operation. Native streams interrupt before join;
    /// callback adapters detach their receiver. Never close a native handle
    /// while a worker uses it. Stop/destroy only after a cooperative poll has
    /// returned, not from inside a suspended provider's UI pulse. Idempotent.
    pub fn stop(self: *Connection) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.stopping = true;
        self.ready = false;
        if (comptime native_available) {
            if (self.stream) |*stream| stream.interrupt();
        }
        self.changed.set(io);
        self.event_space.broadcast(io);
        self.mutex.unlock(io);
        if (self.options.backend) |backend| {
            if (self.cooperative.active) {
                self.cooperative.active = false;
                backend.disconnect_fn(backend.context);
            }
            self.stopped_event = true;
        } else if (comptime native_available) {
            if (self.worker) |worker| {
                worker.join();
                self.worker = null;
            }
        }
    }

    /// Resumes reconnecting after a graceful daemon stop or skips the current
    /// reconnect backoff. Safe to call from the UI thread; no-op when stopping,
    /// not started, or already connected.
    pub fn reconnect(self: *Connection) void {
        const io = io_mod.getIo();
        var should_wake = false;
        self.mutex.lockUncancelable(io);
        if (self.stopping or !self.started or (self.ready and !self.daemon_stopped)) {
            self.mutex.unlock(io);
            return;
        }
        const was_paused = self.options.backend != null and self.daemon_stopped and !self.cooperative.active and self.cooperative.failure == null;
        self.daemon_stopped = false;
        self.reconnect_requested = true;
        self.reconnect_delay_ms = 100;
        if (self.options.backend != null) {
            self.cooperative.retry_at_ms = 0;
            self.cooperative.delay_ms = 100;
            if (was_paused) {
                should_wake = self.push_locked(.{ .state = .{ .state = .reconnecting } });
            }
        }
        self.changed.set(io);
        self.mutex.unlock(io);
        if (should_wake) self.wake();
    }

    /// All events already taken by the caller must be released before destroy.
    pub fn destroy(self: *Connection) void {
        self.stop();
        while (self.next_event()) |event_value| {
            var event = event_value;
            event.deinit(self.alloc);
        }
        self.requests.clear(self.alloc);
        self.responses.clear(self.alloc);
        self.pending.deinit(self.alloc);
        self.alloc.free(self.options.version);
        if (self.options.locale) |locale| self.alloc.free(locale);
        if (self.configure_line) |line| free_outbound(self.alloc, line);
        const alloc = self.alloc;
        alloc.destroy(self);
    }

    fn wake(self: *Connection) void {
        if (self.options.wake_fn) |wake_fn| wake_fn(self.options.wake_context);
    }

    /// Requires mutex. Waiting releases it so UI consumption and stop proceed.
    /// Returns false only on shutdown; ownership is consumed in both cases.
    fn push_locked(self: *Connection, event: Event) bool {
        const io = io_mod.getIo();
        while (!self.stopping and (self.event_count == self.events.len or
            event.bytes() > max_queued_bytes -| self.event_bytes))
        {
            // A cooperative producer cannot wait for its own UI consumer.
            // Surface backpressure as a disconnect; the controller reattaches.
            if (self.options.backend != null or !native_available) {
                self.read_failure = error.IncomingQueueFull;
                var discarded = event;
                discarded.deinit(self.alloc);
                return false;
            }
            // A producer can fill the queue in one batch (failed requests).
            // Wake before waiting, never while holding the UI's queue mutex.
            self.mutex.unlock(io);
            self.wake();
            self.mutex.lockUncancelable(io);
            if (!self.stopping and (self.event_count == self.events.len or
                event.bytes() > max_queued_bytes -| self.event_bytes))
            {
                self.event_space.waitUncancelable(io, &self.mutex);
            }
        }
        if (self.stopping) {
            var discarded = event;
            discarded.deinit(self.alloc);
            return false;
        }
        const slot = (self.event_head + self.event_count) % self.events.len;
        self.events[slot] = event;
        self.event_count += 1;
        self.event_bytes += event.bytes();
        return true;
    }

    fn push(self: *Connection, event: Event) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const accepted = self.push_locked(event);
        self.mutex.unlock(io);
        if (accepted) self.wake();
    }

    fn run(self: *Connection) void {
        const io = io_mod.getIo();
        defer {
            self.mutex.lockUncancelable(io);
            self.ready = false;
            self.stopped_event = true;
            self.mutex.unlock(io);
            self.wake();
        }
        self.push(.{ .state = .{ .state = .connecting } });
        while (!self.is_stopping()) {
            const failure: anyerror = self.connect_and_run() catch |err| err;
            self.fail_requests(failure);
            if (self.is_stopping()) break;
            self.mutex.lockUncancelable(io);
            const was_ready = self.was_ready;
            const daemon_stopped = self.daemon_stopped;
            const reconnect_requested = self.reconnect_requested;
            self.was_ready = false;
            if (was_ready) self.reconnect_delay_ms = 100;
            self.mutex.unlock(io);
            if (daemon_stopped and !reconnect_requested) {
                self.push(.{ .state = .{ .state = .stopped, .err = error.DaemonStopped } });
                self.mutex.lockUncancelable(io);
                while (!self.stopping and !self.reconnect_requested) {
                    self.changed.reset();
                    if (comptime builtin.is_test) self.stopped_wait_parked.set(io);
                    self.mutex.unlock(io);
                    self.changed.waitUncancelable(io);
                    self.mutex.lockUncancelable(io);
                }
                if (comptime builtin.is_test) self.stopped_wait_parked.reset();
                const stopping = self.stopping;
                if (!stopping) {
                    self.daemon_stopped = false;
                    self.reconnect_requested = false;
                    self.reconnect_delay_ms = 100;
                }
                self.mutex.unlock(io);
                if (stopping) break;
                self.push(.{ .state = .{ .state = .reconnecting } });
                continue;
            }
            if (failure_text.terminal(failure)) {
                self.push(.{ .state = .{ .state = .failed, .err = failure } });
                break;
            }
            self.push(.{ .state = .{ .state = .disconnected, .err = failure } });
            self.push(.{ .state = .{ .state = .reconnecting } });
            self.mutex.lockUncancelable(io);
            self.changed.reset();
            const stopping = self.stopping;
            const retry_now = self.reconnect_requested;
            if (retry_now) {
                self.daemon_stopped = false;
                self.reconnect_requested = false;
                self.reconnect_delay_ms = 100;
            }
            const delay_ms = self.reconnect_delay_ms;
            self.mutex.unlock(io);
            if (stopping) break;
            if (retry_now) continue;
            self.changed.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(delay_ms) } }) catch {};
            self.mutex.lockUncancelable(io);
            const woken_by_reconnect = self.reconnect_requested;
            if (woken_by_reconnect) {
                self.daemon_stopped = false;
                self.reconnect_requested = false;
                self.reconnect_delay_ms = 100;
            } else {
                self.reconnect_delay_ms = @min(delay_ms * 2, 2_000);
            }
            self.mutex.unlock(io);
        }
    }

    fn is_stopping(self: *Connection) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.stopping;
    }

    fn connect_and_run(self: *Connection) !noreturn {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.was_ready = false;
        self.mutex.unlock(io);
        var stream = try launcher.ensureDaemon(self.alloc, self.options.debug_options);
        self.mutex.lockUncancelable(io);
        if (self.stopping or self.generation == std.math.maxInt(u64)) {
            self.mutex.unlock(io);
            stream.close();
            return error.ClientStopped;
        }
        self.generation += 1;
        self.read_failure = null;
        self.ready = false;
        self.was_ready = false;
        self.daemon_stopped = false;
        self.reconnect_requested = false;
        self.configured = self.configure_line == null;
        self.stream = stream;
        self.mutex.unlock(io);
        var reader: ?std.Thread = null;
        defer {
            self.mutex.lockUncancelable(io);
            self.ready = false;
            self.stream.?.interrupt();
            self.mutex.unlock(io);
            if (reader) |thread| thread.join();
            self.mutex.lockUncancelable(io);
            self.stream.?.close();
            self.stream = null;
            self.mutex.unlock(io);
        }
        const started_ms = monotonic_ms();
        const initialize = try self.initialize_line();
        defer free_outbound(self.alloc, initialize);
        reader = try io_mod.spawnThread(.{}, read_entry, .{self});
        var initialize_sent = false;
        if (self.configure_line) |line| try self.stream.?.writeAll(line);
        while (true) {
            self.mutex.lockUncancelable(io);
            self.changed.reset();
            const stopping = self.stopping;
            const read_failure = self.read_failure;
            const ready = self.ready;
            const configured = self.configured;
            const expired = !ready and (monotonic_ms() -| started_ms) >= initialize_timeout_ms;
            const frame = if (!stopping and read_failure == null and !expired and (!configured or initialize_sent))
                self.responses.pop() orelse (if (ready) self.requests.pop() else null)
            else
                null;
            self.mutex.unlock(io);
            if (stopping) return error.ClientStopped;
            if (read_failure) |err| return err;
            if (expired) return error.DaemonInitializeTimeout;
            if (configured and !initialize_sent) {
                try self.stream.?.writeAll(initialize);
                initialize_sent = true;
                continue;
            }
            if (frame) |outbound| {
                defer free_outbound(self.alloc, outbound.line);
                try self.stream.?.writeAll(outbound.line);
                continue;
            }
            if (ready) {
                self.changed.waitUncancelable(io);
            } else {
                const remaining = initialize_timeout_ms -| (monotonic_ms() -| started_ms);
                if (remaining <= 0) return error.DaemonInitializeTimeout;
                self.changed.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(remaining) } }) catch {};
            }
        }
    }

    fn read_entry(self: *Connection) void {
        self.read_loop() catch |err| {
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            self.read_failure = err;
            // A reader failure must also unblock a concurrent full socket write.
            self.stream.?.interrupt();
            self.changed.set(io);
            self.mutex.unlock(io);
        };
    }

    fn read_loop(self: *Connection) !void {
        var framer: Framer = .{};
        defer framer.deinit(self.alloc);
        while (true) {
            const line = try framer.read_line(self.alloc, &self.stream.?);
            const message = Message.parse(self.alloc, line, self.generation) catch |err| {
                self.alloc.free(line);
                return err;
            };
            try self.accept_message(message);
        }
    }

    /// Consumes message on every path. Both adapters share correlation,
    /// handshake validation and event ordering, rather than separate reducers.
    fn accept_message(self: *Connection, incoming: Message) !void {
        var message = incoming;
        const io = io_mod.getIo();
        var should_wake = false;
        self.mutex.lockUncancelable(io);
        defer {
            self.mutex.unlock(io);
            if (should_wake) self.wake();
        }
        if (self.options.backend != null and (self.event_count + 2 > self.events.len or
            message.line.len > max_queued_bytes -| self.event_bytes))
        {
            message.deinit(self.alloc);
            return error.IncomingQueueFull;
        }
        if (message.kind == .notification) {
            if (is_string(field(message.value(), "method"), "_reirin/daemon/event")) {
                if (field(message.value(), "params")) |params| {
                    if (is_string(field(params, "type"), "daemon_stopping")) {
                        self.daemon_stopped = true;
                        self.reconnect_requested = false;
                    }
                }
            }
        } else if (message.kind == .response) {
            const id = field(message.value(), "id").?;
            if (id == .integer and id.integer == -1 and !self.configured) {
                const result = field(message.value(), "result");
                if (result != null and result.? == .object) {
                    self.configured = true;
                    self.changed.set(io);
                    message.deinit(self.alloc);
                    return;
                }
                should_wake = self.push_locked(.{ .message = message });
                return error.InvalidConnectionConfiguration;
            }
            const numeric_id: ?u64 = if (id == .integer and id.integer >= 0) @intCast(id.integer) else null;
            if (numeric_id != null and numeric_id.? == 0 and !self.ready) {
                message.request_id = 0;
                const valid = valid_initialize(message.value());
                const settings_invalid = field(field(field(message.value(), "error") orelse .null, "data") orelse .null, "settings_error") != null;
                should_wake = self.push_locked(.{ .message = message });
                if (!should_wake) return error.ClientStopped;
                if (settings_invalid) return error.DaemonProfileSettingsInvalid;
                if (!valid) return error.InvalidDaemonInitialize;
                if (!self.push_locked(.{ .state = .{ .state = .connected } })) return error.ClientStopped;
                self.ready = true;
                self.was_ready = true;
                self.reconnect_delay_ms = 100;
                self.cooperative.delay_ms = 100;
                self.changed.set(io);
                return;
            }
            if (numeric_id == null or !self.pending.contains(numeric_id.?)) {
                message.deinit(self.alloc);
                return;
            }
            message.request_id = numeric_id;
        }
        const request_id = message.request_id;
        should_wake = self.push_locked(.{ .message = message });
        if (!should_wake) return error.ClientStopped;
        if (request_id) |id| _ = self.pending.remove(id);
    }

    fn initialize_line(self: *Connection) ![]u8 {
        var caps_buf: [7][]const u8 = undefined;
        var caps_len: usize = 0;
        caps_buf[caps_len] = "interactions";
        caps_len += 1;
        caps_buf[caps_len] = "drafts";
        caps_len += 1;
        caps_buf[caps_len] = "blobs";
        caps_len += 1;
        caps_buf[caps_len] = "remote";
        caps_len += 1;
        caps_buf[caps_len] = "visuals";
        caps_len += 1;
        if (self.options.kitty_graphics) {
            caps_buf[caps_len] = "kitty_graphics";
            caps_len += 1;
        }
        if (self.options.sixel) {
            caps_buf[caps_len] = "sixel";
            caps_len += 1;
        }
        return encode_options(self.alloc, .{
            .jsonrpc = "2.0",
            .id = @as(u64, 0),
            .method = "initialize",
            .params = .{
                .protocolVersion = 1,
                .clientInfo = .{ .name = "reirin-tui", .version = self.options.version },
                ._meta = .{ .reirin = .{
                    .reirin_protocol = 1,
                    .client_kind = "tui",
                    .locale = self.options.locale,
                    .capabilities = caps_buf[0..caps_len],
                } },
            },
        }, .{ .emit_null_optional_fields = false });
    }

    /// Drive once per UI iteration, separately from draining next_event(). The
    /// native worker drives itself. The guard remains set across JSPI suspension
    /// so another UI callback cannot reenter Host.poll. Pulses may flush below.
    pub fn poll(self: *Connection) void {
        const backend = self.options.backend orelse return;
        if (!self.started or self.stopping or self.cooperative.pumping) return;
        self.cooperative.pumping = true;
        defer self.cooperative.pumping = false;
        if (self.cooperative.failure != null) {
            self.drain_backend_failure();
            return;
        }
        self.drive_backend(backend) catch |err| {
            self.fail_backend(backend, err);
            return;
        };
        if (self.read_failure) |err| self.fail_backend(backend, err);
    }

    /// Deliver already-queued requests during a cooperative provider/UI pulse.
    /// This never connects, initializes, or calls backend.poll_fn; it is safe
    /// while poll() is suspended. Native workers already drain their queues.
    pub fn flush_pending(self: *Connection) !void {
        const backend = self.options.backend orelse return;
        if (self.stopping) return error.ClientStopped;
        if (self.cooperative.flushing) return;
        if (!self.cooperative.active or self.cooperative.failure != null) return error.ClientDisconnected;
        self.cooperative.flushing = true;
        defer self.cooperative.flushing = false;
        self.flush_backend(backend) catch |err| {
            // Do not disconnect or destroy a suspended Host from its pulse.
            // The outer poll observes this failure when its stack resumes.
            self.ready = false;
            self.read_failure = err;
            self.wake();
            return err;
        };
    }

    fn flush_backend(self: *Connection, backend: Backend) !void {
        if (self.read_failure) |err| return err;
        // Bound work per pulse even when replies arrive synchronously.
        for (0..32) |_| {
            if (self.event_count + 2 >= self.events.len) break;
            const frame = self.responses.pop() orelse (if (self.ready) self.requests.pop() else null) orelse break;
            defer free_outbound(self.alloc, frame.line);
            try backend.message_fn(backend.context, frame.line[0 .. frame.line.len - 1]);
            if (self.read_failure) |err| return err;
        }
    }

    fn drive_backend(self: *Connection, backend: Backend) !void {
        if (!self.cooperative.active) {
            if (self.daemon_stopped and !self.reconnect_requested) return;
            const now = monotonic_ms();
            if (now < self.cooperative.retry_at_ms) return;
            if (self.generation == std.math.maxInt(u64)) return error.ConnectionGenerationExhausted;
            self.generation += 1;
            self.configured = self.configure_line == null;
            self.ready = false;
            self.was_ready = false;
            self.daemon_stopped = false;
            self.reconnect_requested = false;
            self.read_failure = null;
            self.cooperative.sent_configure = false;
            self.cooperative.sent_initialize = false;
            self.cooperative.started_ms = now;
            self.cooperative.active = true;
            try backend.connect_fn(backend.context, .{
                .context = self,
                .receive_fn = receive_backend,
                .close_fn = close_backend,
            });
        }
        if (!self.configured and !self.cooperative.sent_configure) {
            self.cooperative.sent_configure = true;
            const line = self.configure_line.?;
            try backend.message_fn(backend.context, line[0 .. line.len - 1]);
        } else if (self.configured and !self.cooperative.sent_initialize) {
            self.cooperative.sent_initialize = true;
            const line = try self.initialize_line();
            defer free_outbound(self.alloc, line);
            try backend.message_fn(backend.context, line[0 .. line.len - 1]);
        }
        if (self.read_failure) |err| return err;
        try self.flush_pending();
        try backend.poll_fn(backend.context);
        if (!self.ready and (monotonic_ms() -| self.cooperative.started_ms) >= initialize_timeout_ms)
            return error.DaemonInitializeTimeout;
    }

    fn receive_backend(context: *anyopaque, borrowed: []const u8) !void {
        const self: *Connection = @ptrCast(@alignCast(context));
        if (self.stopping or !self.cooperative.active) return error.ClientStopped;
        self.receive_backend_line(borrowed) catch |err| {
            self.read_failure = err;
            return err;
        };
    }

    fn receive_backend_line(self: *Connection, borrowed: []const u8) !void {
        if (borrowed.len > max_line_bytes) return error.ProtocolLineTooLarge;
        if (std.mem.findScalar(u8, borrowed, '\n') != null) return error.InvalidRpcEnvelope;
        const line = try self.alloc.dupe(u8, borrowed);
        const message = Message.parse(self.alloc, line, self.generation) catch |err| {
            self.alloc.free(line);
            return err;
        };
        try self.accept_message(message);
    }

    fn close_backend(context: *anyopaque) void {
        const self: *Connection = @ptrCast(@alignCast(context));
        if (!self.stopping) {
            self.ready = false;
            self.read_failure = error.ClientDisconnected;
            self.wake();
        }
    }

    fn fail_backend(self: *Connection, backend: Backend, err: anyerror) void {
        self.ready = false;
        self.read_failure = err;
        self.cooperative.failure = err;
        self.requests.clear(self.alloc);
        self.responses.clear(self.alloc);
        if (self.cooperative.active) {
            self.cooperative.active = false;
            backend.disconnect_fn(backend.context);
        }
        self.wake();
    }

    fn drain_backend_failure(self: *Connection) void {
        const err = self.cooperative.failure.?;
        // Do not block the single UI thread when more requests failed than fit
        // in one event batch. Preserve each id until its failure is enqueued.
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.pending.count() != 0 and self.event_count + 2 < self.events.len) {
            var iterator = self.pending.keyIterator();
            const id = iterator.next().?.*;
            _ = self.push_locked(.{ .request_failed = .{ .id = id, .err = err } });
            _ = self.pending.remove(id);
        }
        if (self.pending.count() == 0 and self.event_count + 2 <= self.events.len) {
            if (failure_text.terminal(err)) {
                // Like the native worker: report once and never reconnect.
                _ = self.push_locked(.{ .state = .{ .state = .failed, .err = err } });
                self.stopping = true;
                return;
            }
            if (self.daemon_stopped and !self.reconnect_requested) {
                _ = self.push_locked(.{ .state = .{ .state = .stopped, .err = error.DaemonStopped } });
                self.cooperative.failure = null;
                self.read_failure = null;
                return;
            }
            _ = self.push_locked(.{ .state = .{ .state = .disconnected, .err = err } });
            _ = self.push_locked(.{ .state = .{ .state = .reconnecting } });
            if (self.reconnect_requested) {
                self.reconnect_requested = false;
                self.cooperative.retry_at_ms = 0;
                self.cooperative.delay_ms = 100;
            } else {
                self.cooperative.retry_at_ms = monotonic_ms() +| self.cooperative.delay_ms;
                self.cooperative.delay_ms = @min(self.cooperative.delay_ms * 2, 2_000);
            }
            self.cooperative.failure = null;
            self.read_failure = null;
        }
    }

    fn fail_requests(self: *Connection, err: anyerror) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.ready = false;
        self.requests.clear(self.alloc);
        self.responses.clear(self.alloc);
        var iterator = self.pending.keyIterator();
        while (iterator.next()) |id| {
            _ = self.push_locked(.{ .request_failed = .{ .id = id.*, .err = err } });
        }
        self.pending.clearRetainingCapacity();
        self.mutex.unlock(io);
        self.wake();
    }
};

fn server_id(message: *const Message) !std.json.Value {
    if (message.kind != .server_request) return error.NotServerRequest;
    return field(message.value(), "id") orelse error.NotServerRequest;
}

fn field(value: std.json.Value, name: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(name) else null;
}

fn is_string(value: ?std.json.Value, expected: []const u8) bool {
    const actual = value orelse return false;
    return actual == .string and std.mem.eql(u8, actual.string, expected);
}

fn valid_initialize(envelope: std.json.Value) bool {
    const result = field(envelope, "result") orelse return false;
    const meta = field(result, "_meta") orelse return false;
    const reirin = field(meta, "reirin") orelse return false;
    const protocol = field(reirin, "reirin_protocol") orelse return false;
    return protocol == .integer and protocol.integer == 1;
}

/// Requests and server replies can contain interaction secrets. Wipe before
/// returning encoded storage to any allocator, on success and every drop path.
fn free_outbound(alloc: Allocator, line: []u8) void {
    if (line.len == 0) return;
    std.crypto.secureZero(u8, line);
    // Allocator.free poisons the slice in safety builds before calling free.
    // Release directly so the allocator boundary observes the actual wipe.
    alloc.rawFree(line, .of(u8), @returnAddress());
}

fn encode(alloc: Allocator, value: anytype) ![]u8 {
    return encode_options(alloc, value, .{});
}

fn encode_options(alloc: Allocator, value: anytype, options: std.json.Stringify.Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer {
        // Serialization/size/allocation failures can leave a partial secret.
        std.crypto.secureZero(u8, out.writer.buffer);
        out.deinit();
    }
    try std.json.Stringify.value(value, options, &out.writer);
    if (out.written().len > max_line_bytes) return error.ProtocolLineTooLarge;
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

fn monotonic_ms() i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io_mod.getIo(), .awake).nanoseconds, std.time.ns_per_ms));
}

const Framer = struct {
    buffer: [8192]u8 = undefined,
    start: usize = 0,
    end: usize = 0,
    line: std.ArrayList(u8) = .empty,

    fn deinit(self: *Framer, alloc: Allocator) void {
        self.line.deinit(alloc);
    }

    fn read_line(self: *Framer, alloc: Allocator, stream: anytype) ![]u8 {
        while (true) {
            if (self.start == self.end) {
                self.start = 0;
                self.end = try stream.read(&self.buffer);
                if (self.end == 0) return if (self.line.items.len == 0) error.ClientDisconnected else error.TruncatedProtocolLine;
            }
            const pending = self.buffer[self.start..self.end];
            const newline = std.mem.findScalar(u8, pending, '\n');
            const count = newline orelse pending.len;
            if (count > max_line_bytes -| self.line.items.len) return error.ProtocolLineTooLarge;
            try self.line.appendSlice(alloc, pending[0..count]);
            self.start += count;
            if (newline != null) {
                self.start += 1;
                return self.line.toOwnedSlice(alloc);
            }
        }
    }
};

test "TUI connection is inert until start and benchmarks cannot launch" {
    const alloc = std.testing.allocator;
    const connection = try Connection.create(alloc, .{ .locale = "ja", .debug_options = .{ .bench = true } });
    defer connection.destroy();
    _ = try connection.request("_reirin/session/list", .{});
    try std.testing.expect(connection.next_event() == null);
    try std.testing.expectError(error.DaemonLaunchDisabled, connection.start());
    try std.testing.expect(connection.worker == null);
    try std.testing.expectError(error.InvalidLocale, Connection.create(alloc, .{ .locale = "zh_CN" }));
}

const TestWake = struct {
    changed: std.Io.Event = .unset,

    fn wake(context: ?*anyopaque) void {
        const self: *TestWake = @ptrCast(@alignCast(context.?));
        self.changed.set(io_mod.getIo());
    }

    fn next(self: *TestWake, connection: *Connection) !Event {
        while (true) {
            self.changed.reset();
            if (connection.next_event()) |event| return event;
            try self.changed.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .clock = .awake,
                .raw = .fromSeconds(5),
            } });
        }
    }
};

/// The external daemon is the mocked system boundary. The client uses its real
/// launcher probe, endpoint, framing, worker threads and public request API.
const TestDaemon = struct {
    alloc: Allocator,
    listener: *endpoint.Listener,
    mutex: std.Io.Mutex = .init,
    stream: ?endpoint.Stream = null,
    stopping: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    cycles: usize = 0,

    fn run(self: *TestDaemon) void {
        self.serve() catch |err| {
            if (!self.stopping.load(.acquire)) self.failure = err;
        };
    }

    fn interrupt(self: *TestDaemon) void {
        self.stopping.store(true, .release);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stream) |*stream| stream.interrupt();
    }

    fn accept(self: *TestDaemon) !void {
        while (!self.stopping.load(.acquire)) {
            var stream = self.listener.accept() catch |err| switch (err) {
                error.WouldBlock => continue,
                else => return err,
            };
            self.mutex.lockUncancelable(io_mod.getIo());
            if (self.stopping.load(.acquire)) {
                self.mutex.unlock(io_mod.getIo());
                stream.close();
                return error.TestStopped;
            }
            self.stream = stream;
            self.mutex.unlock(io_mod.getIo());
            return;
        }
        return error.TestStopped;
    }

    fn close(self: *TestDaemon) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.stream.?.close();
        self.stream = null;
    }

    fn receive(self: *TestDaemon, framer: *Framer) !Message {
        const line = try framer.read_line(self.alloc, &self.stream.?);
        errdefer self.alloc.free(line);
        return Message.parse(self.alloc, line, 0);
    }

    fn send(self: *TestDaemon, value: anytype) !void {
        const line = try encode(self.alloc, value);
        defer self.alloc.free(line);
        try self.stream.?.writeAll(line);
    }

    fn initialize(self: *TestDaemon, id: std.json.Value) !void {
        try self.send(.{ .jsonrpc = "2.0", .id = id, .result = .{ ._meta = .{ .reirin = .{
            .reirin_protocol = 1,
            .locale = "zh",
            .profile = .{ .language = "zh", .animations = "full" },
        } } } });
    }

    fn open_client(self: *TestDaemon, client_framer: *Framer) !void {
        // ensureDaemon probes the existing daemon on a disposable connection.
        try self.accept();
        {
            defer self.close();
            var framer: Framer = .{};
            defer framer.deinit(self.alloc);
            var probe = try self.receive(&framer);
            defer probe.deinit(self.alloc);
            try std.testing.expect(is_string(field(probe.value(), "method"), "initialize"));
            try self.initialize(field(probe.value(), "id").?);
        }
        try self.accept();
        errdefer self.close();
        var configure = try self.receive(client_framer);
        defer configure.deinit(self.alloc);
        try std.testing.expect(is_string(field(configure.value(), "method"), "_reirin/connection/configure"));
        const params = field(configure.value(), "params").?;
        const environment = field(params, "environment").?;
        try std.testing.expect(is_string(field(environment, "CLIENT_ONLY"), "captured"));
        try self.send(.{ .jsonrpc = "2.0", .id = field(configure.value(), "id").?, .result = @as(struct {}, .{}) });
        var initialized = try self.receive(client_framer);
        defer initialized.deinit(self.alloc);
        try std.testing.expect(is_string(field(initialized.value(), "method"), "initialize"));
        const metadata = field(field(field(initialized.value(), "params").?, "_meta").?, "reirin").?;
        try std.testing.expect(is_string(field(metadata, "client_kind"), "tui"));
        try std.testing.expect(is_string(field(metadata, "locale"), "zh"));
        try self.initialize(field(initialized.value(), "id").?);
    }

    fn serve(self: *TestDaemon) !void {
        var framer: Framer = .{};
        defer framer.deinit(self.alloc);
        try self.open_client(&framer);
        {
            defer self.close();
            var first = try self.receive(&framer);
            defer first.deinit(self.alloc);
            var second = try self.receive(&framer);
            defer second.deinit(self.alloc);
            try self.send(.{ .jsonrpc = "2.0", .id = field(second.value(), "id").?, .result = .{ .order = 2 } });
            try self.send(.{ .jsonrpc = "2.0", .id = field(first.value(), "id").?, .result = .{ .order = 1 } });
            try self.send(.{ .jsonrpc = "2.0", .method = "test/event", .params = .{ .text = "owned UTF-8: 中文" } });
            try self.send(.{ .jsonrpc = "2.0", .id = "server-1", .method = "test/prompt", .params = .{} });
            var response = try self.receive(&framer);
            defer response.deinit(self.alloc);
            try std.testing.expect(is_string(field(response.value(), "id"), "server-1"));
            try std.testing.expectEqual(@as(i64, -32601), field(field(response.value(), "error").?, "code").?.integer);
            try self.send(.{ .jsonrpc = "2.0", .method = "test/accepted", .params = .{} });
            var disconnect = try self.receive(&framer);
            defer disconnect.deinit(self.alloc);
            try std.testing.expect(is_string(field(disconnect.value(), "method"), "test/disconnect"));
            self.cycles += 1;
        }
        framer.deinit(self.alloc);
        framer = .{};
        try self.open_client(&framer);
        defer self.close();
        try self.send(.{ .jsonrpc = "2.0", .id = "server-1", .method = "test/prompt", .params = .{} });
        var response = try self.receive(&framer);
        defer response.deinit(self.alloc);
        try std.testing.expect(is_string(field(response.value(), "id"), "server-1"));
        try std.testing.expect(field(response.value(), "result") != null);
        self.cycles += 1;
        try self.send(.{ .jsonrpc = "2.0", .method = "test/ready_to_stop", .params = @as(struct {}, .{}) });
        // A live, idle read must be unblocked by Connection.stop().
        var byte: [1]u8 = undefined;
        _ = try self.stream.?.read(&byte);
    }
};

test "TUI transport correlates queued requests, answers server requests, reconnects and joins idle reads" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "native daemon sockets require Linux or macOS");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    const endpoint_path = try endpoint.path(alloc);
    defer alloc.free(endpoint_path);
    defer std.Io.Dir.cwd().deleteDir(io_mod.getIo(), std.fs.path.dirname(endpoint_path).?) catch {};
    var listener = try endpoint.Listener.init(alloc);
    defer listener.close();
    var daemon: TestDaemon = .{ .alloc = alloc, .listener = &listener };
    const server = try io_mod.spawnThread(.{}, TestDaemon.run, .{&daemon});
    var server_joined = false;
    defer if (!server_joined) {
        daemon.interrupt();
        server.join();
    };
    var wake: TestWake = .{};
    const connection = blk: {
        var configure = try std.json.parseFromSlice(std.json.Value, alloc, "{\"environment\":{\"CLIENT_ONLY\":\"captured\"},\"locale\":\"zh\"}", .{});
        defer configure.deinit();
        break :blk try Connection.create(alloc, .{
            .locale = "zh",
            .configure = configure.value,
            .wake_context = &wake,
            .wake_fn = TestWake.wake,
        });
    };
    defer connection.destroy();
    const first = try connection.request("test/first", .{ .borrowed = "copied" });
    try connection.start();
    var second: ?u64 = null;
    var disconnect_id: ?u64 = null;
    var first_replied = false;
    var second_replied = false;
    var saw_owned_notification = false;
    var saw_failed = false;
    var connected_count: usize = 0;
    var initialize_seen = false;
    var retained: ?Event = null;
    defer if (retained) |*event| event.deinit(alloc);
    while (true) {
        var event = try wake.next(connection);
        var keep = false;
        defer if (!keep) event.deinit(alloc);
        switch (event) {
            .state => |change| switch (change.state) {
                .connected => {
                    try std.testing.expect(initialize_seen);
                    initialize_seen = false;
                    connected_count += 1;
                    if (connected_count == 1) {
                        second = try connection.request("test/second", .{});
                    } else {
                        try std.testing.expect(saw_failed);
                        try std.testing.expectError(error.StaleServerRequest, connection.respond_error(&retained.?.message, -32601, "old", null));
                    }
                },
                else => {},
            },
            .request_failed => |failure| {
                try std.testing.expectEqual(disconnect_id.?, failure.id);
                saw_failed = true;
            },
            .message => |message| switch (message.kind) {
                .response => {
                    if (message.request_id == 0) {
                        initialize_seen = true;
                    } else if (message.request_id == second) {
                        try std.testing.expect(!first_replied);
                        second_replied = true;
                    } else if (message.request_id == first) {
                        try std.testing.expect(second_replied);
                        first_replied = true;
                    }
                },
                .notification => {
                    if (is_string(field(message.value(), "method"), "test/event")) {
                        const params = field(message.value(), "params").?;
                        try std.testing.expect(is_string(field(params, "text"), "owned UTF-8: 中文"));
                        saw_owned_notification = true;
                    } else if (is_string(field(message.value(), "method"), "test/accepted")) {
                        disconnect_id = try connection.request("test/disconnect", .{});
                    } else if (is_string(field(message.value(), "method"), "test/ready_to_stop")) {
                        break;
                    }
                },
                .server_request => {
                    if (connected_count == 1) {
                        try connection.respond_error(&event.message, -32601, "method not found", null);
                        retained = event;
                        keep = true;
                    } else {
                        try connection.respond(&event.message, .{ .accepted = true });
                    }
                },
            },
        }
    }
    connection.stop();
    // stop is idempotent and joins both workers before destroy frees state.
    connection.stop();
    daemon.interrupt();
    server.join();
    server_joined = true;
    if (daemon.failure) |failure| return failure;
    try std.testing.expectEqual(@as(usize, 2), daemon.cycles);
    try std.testing.expect(first_replied and second_replied and saw_owned_notification and saw_failed);
    try std.testing.expectEqual(@as(usize, 2), connected_count);
}

test "daemon framing owns fragmented and coalesced lines and rejects partial EOF" {
    const MemoryStream = struct {
        bytes: []const u8,
        chunk: usize,

        fn read(self: *@This(), buffer: []u8) !usize {
            const count = @min(self.bytes.len, self.chunk, buffer.len);
            @memcpy(buffer[0..count], self.bytes[0..count]);
            self.bytes = self.bytes[count..];
            return count;
        }
    };
    const alloc = std.testing.allocator;
    var framer: Framer = .{};
    defer framer.deinit(alloc);
    var stream: MemoryStream = .{ .bytes = "one\n中文\npartial", .chunk = 5 };
    const first = try framer.read_line(alloc, &stream);
    defer alloc.free(first);
    const second = try framer.read_line(alloc, &stream);
    defer alloc.free(second);
    try std.testing.expectEqualStrings("one", first);
    try std.testing.expectEqualStrings("中文", second);
    try std.testing.expectError(error.TruncatedProtocolLine, framer.read_line(alloc, &stream));
    // Ownership of previously returned lines is independent of the framer.
    try std.testing.expectEqualStrings("one", first);
}

test "daemon messages preserve server string ids and reject malformed envelopes" {
    const alloc = std.testing.allocator;
    const valid = try alloc.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":\"server:1\",\"method\":\"future/request\",\"params\":{}}");
    var message = try Message.parse(alloc, valid, 7);
    defer message.deinit(alloc);
    try std.testing.expectEqual(Message.Kind.server_request, message.kind);
    try std.testing.expectEqual(@as(u64, 7), message.generation);
    try std.testing.expect(is_string(try server_id(&message), "server:1"));
    for ([_][]const u8{
        "{\"jsonrpc\":\"1.0\",\"method\":\"event\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"request\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"error\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-1}}",
    }) |invalid| {
        const line = try alloc.dupe(u8, invalid);
        defer alloc.free(line);
        try std.testing.expectError(error.InvalidRpcEnvelope, Message.parse(alloc, line, 0));
    }
}

const TestBackend = struct {
    alloc: Allocator,
    receiver: ?Receiver = null,
    connection: ?*Connection = null,
    connects: usize = 0,
    disconnects: usize = 0,
    polls: usize = 0,
    configurations: usize = 0,
    replies: usize = 0,
    flood: bool = false,
    inject_pulse: bool = false,
    pulse_request: ?u64 = null,
    expect_locale_absent: bool = false,
    expected_locale: ?[]const u8 = null,
    settings_error: ?[]const u8 = null,

    fn backend(self: *TestBackend) Backend {
        return .{ .context = self, .connect_fn = connect, .message_fn = message, .poll_fn = poll, .disconnect_fn = disconnect };
    }

    fn connect(context: *anyopaque, receiver: Receiver) !void {
        const self: *TestBackend = @ptrCast(@alignCast(context));
        self.connects += 1;
        self.receiver = receiver;
    }

    fn emit(self: *TestBackend, value: anytype) !void {
        const line = try encode(self.alloc, value);
        defer self.alloc.free(line);
        const receiver = self.receiver.?;
        // The receiver must own the line before this temporary is freed.
        try receiver.receive_fn(receiver.context, line[0 .. line.len - 1]);
    }

    fn message(context: *anyopaque, line: []const u8) !void {
        const self: *TestBackend = @ptrCast(@alignCast(context));
        var parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, line, .{});
        defer parsed.deinit();
        const root = parsed.value;
        const id = field(root, "id").?;
        if (is_string(field(root, "method"), "_reirin/connection/configure")) {
            self.configurations += 1;
            try self.emit(.{ .jsonrpc = "2.0", .id = id, .result = @as(struct {}, .{}) });
        } else if (is_string(field(root, "method"), "initialize")) {
            if (self.settings_error) |name| {
                return self.emit(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32000, .message = "Unable to read profile settings", .data = .{ .code = "invalid_params", .settings_error = name } } });
            }
            const params = field(root, "params").?;
            const metadata = field(field(params, "_meta").?, "reirin").?;
            try std.testing.expect(is_string(field(metadata, "client_kind"), "tui"));
            if (self.expect_locale_absent) {
                try std.testing.expect(field(metadata, "locale") == null);
            } else if (self.expected_locale) |locale| {
                try std.testing.expect(is_string(field(metadata, "locale"), locale));
            }
            try self.emit(.{ .jsonrpc = "2.0", .id = id, .result = .{ ._meta = .{ .reirin = .{
                .reirin_protocol = 1,
                .locale = "ja",
            } } } });
        } else if (is_string(field(root, "method"), "test/roundtrip")) {
            if (self.connection) |connection| try connection.flush_pending();
            try self.emit(.{ .jsonrpc = "2.0", .id = id, .result = field(root, "params").? });
            try self.emit(.{ .jsonrpc = "2.0", .id = "local-server", .method = "test/question", .params = @as(struct {}, .{}) });
        } else if (is_string(field(root, "method"), "_reirin/interaction/respond")) {
            const value = field(field(root, "params").?, "value").?;
            try std.testing.expect(is_string(field(value, "secret"), "transport-secret"));
            try self.emit(.{ .jsonrpc = "2.0", .id = id, .result = @as(struct {}, .{}) });
        } else if (is_string(field(root, "method"), "test/drop")) {
            self.receiver.?.close_fn(self.receiver.?.context);
        } else if (field(root, "method") == null) {
            try std.testing.expect(is_string(id, "local-server"));
            try std.testing.expect(field(root, "result") != null);
            self.replies += 1;
        } else {
            try std.testing.expect(is_string(field(root, "method"), "test/no_reply"));
        }
    }

    fn poll(context: *anyopaque) !void {
        const self: *TestBackend = @ptrCast(@alignCast(context));
        self.polls += 1;
        // Models a JSPI/UI callback during a suspended cooperative Host.poll.
        if (self.connection) |connection| connection.poll();
        if (self.connection) |connection| {
            if (self.inject_pulse and self.pulse_request == null and connection.ready) {
                self.pulse_request = try connection.request("test/roundtrip", .{ .text = "during-pulse" });
                try connection.flush_pending();
            }
        }
        if (self.flood) {
            for (0..300) |index| {
                try self.emit(.{ .jsonrpc = "2.0", .method = "test/notification", .params = .{ .index = index } });
            }
        }
    }

    fn disconnect(context: *anyopaque) void {
        const self: *TestBackend = @ptrCast(@alignCast(context));
        self.disconnects += 1;
        self.receiver = null;
    }
};

test "cooperative client shares handshake, correlation and server replies without reentrant polling" {
    const alloc = std.testing.allocator;
    var backend: TestBackend = .{ .alloc = alloc };
    var configuration = try std.json.parseFromSlice(std.json.Value, alloc, "{\"environment\":{}}", .{});
    defer configuration.deinit();
    const connection = try Connection.create(alloc, .{ .configure = configuration.value, .backend = backend.backend() });
    defer connection.destroy();
    backend.connection = connection;
    const request_id = try connection.request("test/roundtrip", .{ .text = "borrowed 日本語" });
    try std.testing.expectEqual(@as(usize, 0), backend.connects);
    try connection.start();
    try std.testing.expectEqual(@as(usize, 0), backend.connects);
    var connecting = connection.next_event().?;
    defer connecting.deinit(alloc);
    try std.testing.expectEqual(State.connecting, connecting.state.state);
    connection.poll(); // Configure only; initialize waits for its response.
    try std.testing.expectEqual(@as(usize, 1), backend.configurations);
    try std.testing.expect(connection.next_event() == null);
    connection.poll();
    var initialized = false;
    var connected = false;
    var replied = false;
    var answered = false;
    while (connection.next_event()) |value_event| {
        var event = value_event;
        defer event.deinit(alloc);
        switch (event) {
            .state => |change| {
                try std.testing.expect(initialized);
                try std.testing.expectEqual(State.connected, change.state);
                connected = true;
            },
            .message => |message| switch (message.kind) {
                .response => {
                    if (message.request_id == 0) {
                        initialized = true;
                    } else {
                        try std.testing.expect(connected);
                        try std.testing.expectEqual(request_id, message.request_id.?);
                        try std.testing.expect(is_string(field(field(message.value(), "result").?, "text"), "borrowed 日本語"));
                        replied = true;
                    }
                },
                .server_request => {
                    try connection.respond(&event.message, .{ .accepted = true });
                    answered = true;
                },
                .notification => return error.UnexpectedNotification,
            },
            .request_failed => return error.UnexpectedRequestFailure,
        }
    }
    try std.testing.expect(initialized and connected and replied and answered);
    connection.poll();
    try std.testing.expectEqual(@as(usize, 1), backend.replies);
    try std.testing.expectEqual(@as(usize, 3), backend.polls);
    const dropped = try connection.request("test/drop", .{});
    const queued = try connection.request("test/no_reply", .{});
    connection.poll();
    connection.poll();
    var failed: usize = 0;
    while (connection.next_event()) |value_event| {
        var event = value_event;
        defer event.deinit(alloc);
        if (event == .request_failed) {
            try std.testing.expect(event.request_failed.id == dropped or event.request_failed.id == queued);
            failed += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), failed);
    try std.testing.expectError(error.ClientDisconnected, connection.request("test/no_reply", .{}));
    connection.stop();
    connection.stop();
    try std.testing.expectEqual(@as(usize, 1), backend.disconnects);
}

test "an invalid profile ends the client with one terminal failure instead of reconnecting" {
    const alloc = std.testing.allocator;
    var backend: TestBackend = .{ .alloc = alloc, .settings_error = "UnknownField" };
    const connection = try Connection.create(alloc, .{ .backend = backend.backend() });
    defer connection.destroy();
    try connection.start();
    var rejected = false;
    var failed = false;
    for (0..8) |_| {
        connection.poll();
        while (connection.next_event()) |value_event| {
            var event = value_event;
            defer event.deinit(alloc);
            switch (event) {
                .message => |message| {
                    try std.testing.expectEqual(@as(?u64, 0), message.request_id);
                    try std.testing.expect(is_string(field(field(field(message.value(), "error").?, "data").?, "settings_error"), "UnknownField"));
                    rejected = true;
                },
                .state => |change| {
                    try std.testing.expect(change.state != .disconnected and change.state != .reconnecting and change.state != .connected);
                    if (change.state == .failed) {
                        try std.testing.expect(!failed);
                        try std.testing.expectEqual(@as(?anyerror, error.DaemonProfileSettingsInvalid), change.err);
                        failed = true;
                    }
                },
                .request_failed => return error.UnexpectedRequestFailure,
            }
        }
    }
    try std.testing.expect(rejected and failed);
    try std.testing.expectEqual(@as(usize, 1), backend.connects);
    try std.testing.expectError(error.ClientStopped, connection.request("test/no_reply", .{}));
}

test "cooperative incoming backpressure fails every queued request without blocking the UI" {
    const alloc = std.testing.allocator;
    var backend: TestBackend = .{ .alloc = alloc, .flood = true };
    const connection = try Connection.create(alloc, .{ .backend = backend.backend() });
    defer connection.destroy();
    for (0..300) |_| _ = try connection.request("test/no_reply", .{});
    try connection.start();
    connection.poll();
    var failures: usize = 0;
    var disconnected = false;
    var ids: [301]bool = @splat(false);
    for (0..4) |_| {
        while (connection.next_event()) |value_event| {
            var event = value_event;
            defer event.deinit(alloc);
            switch (event) {
                .request_failed => |failure| {
                    try std.testing.expect(failure.id > 0 and failure.id <= 300);
                    const id: usize = @intCast(failure.id);
                    try std.testing.expect(!ids[id]);
                    ids[id] = true;
                    failures += 1;
                },
                .state => |change| {
                    if (change.state == .disconnected) {
                        try std.testing.expectEqual(error.IncomingQueueFull, change.err.?);
                        disconnected = true;
                    }
                },
                .message => {},
            }
        }
        if (disconnected) break;
        connection.poll();
    }
    try std.testing.expectEqual(@as(usize, 300), failures);
    try std.testing.expect(disconnected);
    try std.testing.expectEqual(@as(usize, 1), backend.disconnects);
}

test "cooperative provider pulse flushes requests without recursive Host polling" {
    const alloc = std.testing.allocator;
    var backend: TestBackend = .{ .alloc = alloc, .inject_pulse = true };
    const connection = try Connection.create(alloc, .{ .backend = backend.backend() });
    defer connection.destroy();
    backend.connection = connection;
    try connection.start();
    connection.poll();
    try std.testing.expectEqual(@as(usize, 1), backend.polls);
    var replied = false;
    while (connection.next_event()) |value_event| {
        var event = value_event;
        defer event.deinit(alloc);
        if (event == .message) {
            const message = event.message;
            if (message.kind == .response and message.request_id == backend.pulse_request) {
                try std.testing.expect(is_string(field(field(message.value(), "result").?, "text"), "during-pulse"));
                replied = true;
            } else if (message.kind == .server_request) {
                try connection.respond(&event.message, .{ .accepted = true });
            }
        }
    }
    try std.testing.expect(replied);
    try connection.flush_pending();
    try std.testing.expectEqual(@as(usize, 1), backend.replies);
    try std.testing.expectEqual(@as(usize, 1), backend.polls);
}

const TestWipeAllocator = struct {
    child: Allocator,
    watched: ?[*]u8 = null,
    observed: bool = false,
    zeroed: bool = false,

    fn allocator(self: *TestWipeAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = release,
        } };
    }

    fn watch(self: *TestWipeAllocator, line: []u8) void {
        self.watched = line.ptr;
        self.observed = false;
        self.zeroed = false;
    }

    fn allocate(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *TestWipeAllocator = @ptrCast(@alignCast(raw));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn release(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *TestWipeAllocator = @ptrCast(@alignCast(raw));
        if (self.watched != null and memory.ptr == self.watched.?) {
            self.observed = true;
            self.zeroed = std.mem.allEqual(u8, memory, 0);
            self.watched = null;
        }
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "interaction response frames are wiped before send completion, disconnect discard and destruction free" {
    var boundary: TestWipeAllocator = .{ .child = std.testing.allocator };
    const alloc = boundary.allocator();
    const params = .{ .session_id = "session", .interaction_id = "secret", .value = .{ .secret = "transport-secret" } };
    {
        var backend: TestBackend = .{ .alloc = alloc };
        const connection = try Connection.create(alloc, .{ .backend = backend.backend() });
        defer connection.destroy();
        try connection.start();
        connection.poll();
        while (connection.next_event()) |value_event| {
            var event = value_event;
            event.deinit(alloc);
        }
        _ = try connection.request("_reirin/interaction/respond", params);
        boundary.watch(connection.requests.items[connection.requests.head].line);
        try connection.flush_pending();
        try std.testing.expect(boundary.observed and boundary.zeroed);

        _ = try connection.request("_reirin/interaction/respond", params);
        boundary.watch(connection.requests.items[connection.requests.head].line);
        backend.receiver.?.close_fn(backend.receiver.?.context);
        connection.poll();
        try std.testing.expect(boundary.observed and boundary.zeroed);
    }
    {
        const connection = try Connection.create(alloc, .{});
        var destroyed = false;
        defer if (!destroyed) connection.destroy();
        _ = try connection.request("_reirin/interaction/respond", params);
        boundary.watch(connection.requests.items[connection.requests.head].line);
        connection.destroy();
        destroyed = true;
        try std.testing.expect(boundary.observed and boundary.zeroed);
    }
}

test "initialize omits implicit locale and preserves only explicit locale overrides" {
    const alloc = std.testing.allocator;
    for ([_]?[]const u8{ null, "zh", "ja", "en" }) |locale| {
        var backend: TestBackend = .{
            .alloc = alloc,
            .expect_locale_absent = locale == null,
            .expected_locale = locale,
        };
        const connection = try Connection.create(alloc, .{ .backend = backend.backend(), .locale = locale });
        defer connection.destroy();
        try connection.start();
        connection.poll();
        var connected = false;
        while (connection.next_event()) |value_event| {
            var event = value_event;
            defer event.deinit(alloc);
            if (event == .state and event.state.state == .connected) connected = true;
        }
        try std.testing.expect(connected);
    }
}

test "cooperative client pauses auto-reconnect on daemon_stopping until explicit reconnect" {
    const alloc = std.testing.allocator;
    var backend: TestBackend = .{ .alloc = alloc };
    const connection = try Connection.create(alloc, .{ .backend = backend.backend() });
    defer connection.destroy();
    try connection.start();
    connection.poll();
    var connected: usize = 0;
    while (connection.next_event()) |value_event| {
        var event = value_event;
        defer event.deinit(alloc);
        if (event == .state and event.state.state == .connected) connected += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), connected);
    try std.testing.expectEqual(@as(usize, 1), backend.connects);

    try backend.emit(.{ .jsonrpc = "2.0", .method = "_reirin/daemon/event", .params = .{ .seq = 1, .type = "daemon_stopping", .reason = "stop" } });
    backend.receiver.?.close_fn(backend.receiver.?.context);
    connection.poll();
    connection.poll();
    var stopped = false;
    while (connection.next_event()) |value_event| {
        var event = value_event;
        defer event.deinit(alloc);
        if (event == .state) {
            try std.testing.expect(event.state.state != .reconnecting and event.state.state != .disconnected);
            if (event.state.state == .stopped) {
                try std.testing.expectEqual(@as(?anyerror, error.DaemonStopped), event.state.err);
                stopped = true;
            }
        }
    }
    try std.testing.expect(stopped);

    for (0..4) |_| connection.poll();
    try std.testing.expectEqual(@as(usize, 1), backend.connects);
    try std.testing.expect(connection.next_event() == null);

    connection.reconnect();
    var reconnecting = false;
    while (connection.next_event()) |value_event| {
        var event = value_event;
        defer event.deinit(alloc);
        if (event == .state and event.state.state == .reconnecting) reconnecting = true;
    }
    try std.testing.expect(reconnecting);
    connection.poll();
    while (connection.next_event()) |value_event| {
        var event = value_event;
        defer event.deinit(alloc);
        if (event == .state and event.state.state == .connected) connected += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), connected);
    try std.testing.expectEqual(@as(usize, 2), backend.connects);
}

test "native client pauses auto-reconnect on daemon_stopping and resumes on reconnect" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "native daemon sockets require Linux or macOS");
    const StopDaemon = struct {
        alloc: Allocator,
        listener: *endpoint.Listener,
        mutex: std.Io.Mutex = .init,
        stream: ?endpoint.Stream = null,
        stopping: std.atomic.Value(bool) = .init(false),
        client_accepts: std.atomic.Value(usize) = .init(0),
        failure: ?anyerror = null,

        fn interrupt(self: *@This()) void {
            self.stopping.store(true, .release);
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.stream) |*stream| stream.interrupt();
        }

        fn accept(self: *@This()) !void {
            while (!self.stopping.load(.acquire)) {
                var stream = self.listener.accept() catch |err| switch (err) {
                    error.WouldBlock => continue,
                    else => return err,
                };
                self.mutex.lockUncancelable(io_mod.getIo());
                if (self.stopping.load(.acquire)) {
                    self.mutex.unlock(io_mod.getIo());
                    stream.close();
                    return error.TestStopped;
                }
                self.stream = stream;
                self.mutex.unlock(io_mod.getIo());
                return;
            }
            return error.TestStopped;
        }

        fn close(self: *@This()) void {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            if (self.stream) |*stream| {
                stream.close();
                self.stream = null;
            }
        }

        fn send(self: *@This(), value: anytype) !void {
            const line = try encode(self.alloc, value);
            defer self.alloc.free(line);
            try self.stream.?.writeAll(line);
        }

        fn receive(self: *@This(), framer: *Framer) !Message {
            const line = try framer.read_line(self.alloc, &self.stream.?);
            errdefer self.alloc.free(line);
            return Message.parse(self.alloc, line, 0);
        }

        fn open_client(self: *@This(), framer: *Framer) !void {
            try self.accept();
            {
                defer self.close();
                var probe_framer: Framer = .{};
                defer probe_framer.deinit(self.alloc);
                var probe = try self.receive(&probe_framer);
                defer probe.deinit(self.alloc);
                try self.send(.{ .jsonrpc = "2.0", .id = field(probe.value(), "id").?, .result = .{ ._meta = .{ .reirin = .{ .reirin_protocol = 1, .locale = "en" } } } });
            }
            try self.accept();
            errdefer self.close();
            _ = self.client_accepts.fetchAdd(1, .acq_rel);
            var init_req = try self.receive(framer);
            defer init_req.deinit(self.alloc);
            try self.send(.{ .jsonrpc = "2.0", .id = field(init_req.value(), "id").?, .result = .{ ._meta = .{ .reirin = .{ .reirin_protocol = 1, .locale = "en" } } } });
        }

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                if (!self.stopping.load(.acquire)) self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            {
                var framer: Framer = .{};
                defer framer.deinit(self.alloc);
                try self.open_client(&framer);
                defer self.close();
                try self.send(.{ .jsonrpc = "2.0", .method = "_reirin/daemon/event", .params = .{ .seq = 1, .type = "daemon_stopping", .reason = "stop" } });
            }
            var framer: Framer = .{};
            defer framer.deinit(self.alloc);
            try self.open_client(&framer);
            defer self.close();
            var byte: [1]u8 = undefined;
            _ = self.stream.?.read(&byte) catch {};
        }
    };

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    const endpoint_path = try endpoint.path(alloc);
    defer alloc.free(endpoint_path);
    defer std.Io.Dir.cwd().deleteDir(io_mod.getIo(), std.fs.path.dirname(endpoint_path).?) catch {};
    var listener = try endpoint.Listener.init(alloc);
    defer listener.close();
    var daemon: StopDaemon = .{ .alloc = alloc, .listener = &listener };
    const server = try io_mod.spawnThread(.{}, StopDaemon.run, .{&daemon});
    var server_joined = false;
    defer if (!server_joined) {
        daemon.interrupt();
        server.join();
    };
    var wake: TestWake = .{};
    const connection = try Connection.create(alloc, .{
        .wake_context = &wake,
        .wake_fn = TestWake.wake,
    });
    defer connection.destroy();
    try connection.start();

    var saw_connected = false;
    var saw_stopped = false;
    while (!saw_stopped) {
        var event = try wake.next(connection);
        defer event.deinit(alloc);
        if (event == .state) {
            switch (event.state.state) {
                .connected => saw_connected = true,
                .stopped => {
                    try std.testing.expectEqual(@as(?anyerror, error.DaemonStopped), event.state.err);
                    saw_stopped = true;
                },
                .reconnecting, .disconnected => return error.UnexpectedAutoReconnect,
                else => {},
            }
        }
    }
    try std.testing.expect(saw_connected and saw_stopped);
    // Wait until the worker parks in the explicit-reconnect wait; no auto-reconnect occurs.
    try connection.stopped_wait_parked.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .clock = .awake,
        .raw = .fromMilliseconds(5_000),
    } });
    try std.testing.expectEqual(@as(usize, 1), daemon.client_accepts.load(.acquire));
    try std.testing.expect(connection.next_event() == null);

    connection.reconnect();
    var saw_reconnecting = false;
    var saw_reconnected = false;
    while (!saw_reconnected) {
        var event = try wake.next(connection);
        defer event.deinit(alloc);
        if (event == .state) {
            if (event.state.state == .reconnecting) saw_reconnecting = true;
            if (event.state.state == .connected) saw_reconnected = true;
        }
    }
    try std.testing.expect(saw_reconnecting and saw_reconnected);
    try std.testing.expectEqual(@as(usize, 2), daemon.client_accepts.load(.acquire));
    connection.stop();
    daemon.interrupt();
    server.join();
    server_joined = true;
    if (daemon.failure) |failure| return failure;
}

test "native worker resets reconnect backoff delay after a ready connection" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "native daemon sockets require Linux or macOS");
    const BackoffDaemon = struct {
        alloc: Allocator,
        listener: *endpoint.Listener,
        connection: *Connection,
        mutex: std.Io.Mutex = .init,
        stream: ?endpoint.Stream = null,
        stopping: std.atomic.Value(bool) = .init(false),
        delay_before_ready: i64 = 0,
        delay_after_ready_drop: i64 = 0,
        failure: ?anyerror = null,

        fn interrupt(self: *@This()) void {
            self.stopping.store(true, .release);
            const io = io_mod.getIo();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.stream) |*stream| stream.interrupt();
        }

        fn accept(self: *@This()) !void {
            while (!self.stopping.load(.acquire)) {
                var stream = self.listener.accept() catch |err| switch (err) {
                    error.WouldBlock => continue,
                    else => return err,
                };
                self.mutex.lockUncancelable(io_mod.getIo());
                if (self.stopping.load(.acquire)) {
                    self.mutex.unlock(io_mod.getIo());
                    stream.close();
                    return error.TestStopped;
                }
                self.stream = stream;
                self.mutex.unlock(io_mod.getIo());
                return;
            }
            return error.TestStopped;
        }

        fn close(self: *@This()) void {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            if (self.stream) |*stream| {
                stream.close();
                self.stream = null;
            }
        }

        fn send(self: *@This(), value: anytype) !void {
            const line = try encode(self.alloc, value);
            defer self.alloc.free(line);
            try self.stream.?.writeAll(line);
        }

        fn receive(self: *@This(), framer: *Framer) !Message {
            const line = try framer.read_line(self.alloc, &self.stream.?);
            errdefer self.alloc.free(line);
            return Message.parse(self.alloc, line, 0);
        }

        fn answer_probe(self: *@This()) !void {
            try self.accept();
            defer self.close();
            var probe_framer: Framer = .{};
            defer probe_framer.deinit(self.alloc);
            var probe = try self.receive(&probe_framer);
            defer probe.deinit(self.alloc);
            try self.send(.{ .jsonrpc = "2.0", .id = field(probe.value(), "id").?, .result = .{ ._meta = .{ .reirin = .{ .reirin_protocol = 1, .locale = "en" } } } });
        }

        fn observed_delay(self: *@This()) i64 {
            const io = io_mod.getIo();
            self.connection.mutex.lockUncancelable(io);
            defer self.connection.mutex.unlock(io);
            return self.connection.reconnect_delay_ms;
        }

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                if (!self.stopping.load(.acquire)) self.failure = err;
            };
        }

        fn serve(self: *@This()) !void {
            // Two pre-ready failures grow backoff: 100ms -> 200ms -> 400ms.
            for (0..2) |_| {
                try self.answer_probe();
                try self.accept();
                self.close();
            }
            // Third attempt succeeds, reaches ready, then drops unexpectedly.
            {
                try self.answer_probe();
                try self.accept();
                defer self.close();
                var framer: Framer = .{};
                defer framer.deinit(self.alloc);
                var init_req = try self.receive(&framer);
                defer init_req.deinit(self.alloc);
                self.delay_before_ready = self.observed_delay();
                try self.send(.{ .jsonrpc = "2.0", .id = field(init_req.value(), "id").?, .result = .{ ._meta = .{ .reirin = .{ .reirin_protocol = 1, .locale = "en" } } } });
                var drop_req = try self.receive(&framer);
                defer drop_req.deinit(self.alloc);
            }
            // Fourth attempt observes backoff reset to 100ms (doubled to 200ms after sleeping).
            try self.answer_probe();
            try self.accept();
            defer self.close();
            var framer: Framer = .{};
            defer framer.deinit(self.alloc);
            var init_req = try self.receive(&framer);
            defer init_req.deinit(self.alloc);
            self.delay_after_ready_drop = self.observed_delay();
            try self.send(.{ .jsonrpc = "2.0", .id = field(init_req.value(), "id").?, .result = .{ ._meta = .{ .reirin = .{ .reirin_protocol = 1, .locale = "en" } } } });
            var byte: [1]u8 = undefined;
            _ = self.stream.?.read(&byte) catch {};
        }
    };

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    const endpoint_path = try endpoint.path(alloc);
    defer alloc.free(endpoint_path);
    defer std.Io.Dir.cwd().deleteDir(io_mod.getIo(), std.fs.path.dirname(endpoint_path).?) catch {};
    var listener = try endpoint.Listener.init(alloc);
    defer listener.close();
    var wake: TestWake = .{};
    const connection = try Connection.create(alloc, .{
        .wake_context = &wake,
        .wake_fn = TestWake.wake,
    });
    defer connection.destroy();
    var daemon: BackoffDaemon = .{ .alloc = alloc, .listener = &listener, .connection = connection };
    const server = try io_mod.spawnThread(.{}, BackoffDaemon.run, .{&daemon});
    var server_joined = false;
    defer if (!server_joined) {
        daemon.interrupt();
        server.join();
    };
    try connection.start();

    var connected_count: usize = 0;
    while (connected_count < 2) {
        var event = try wake.next(connection);
        defer event.deinit(alloc);
        if (event == .state and event.state.state == .connected) {
            connected_count += 1;
            if (connected_count == 1) {
                _ = try connection.request("test/drop", .{});
            }
        }
    }
    connection.stop();
    daemon.interrupt();
    server.join();
    server_joined = true;
    if (daemon.failure) |failure| return failure;
    try std.testing.expectEqual(@as(i64, 400), daemon.delay_before_ready);
    try std.testing.expectEqual(@as(i64, 200), daemon.delay_after_ready_drop);
}
