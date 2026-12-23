const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const io_mod = @import("../shared/io.zig");
const endpoint = @import("endpoint.zig");
const lifecycle = @import("lifecycle.zig");
const autostart = @import("autostart.zig");
const host_mod = @import("../host/host.zig");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/daemon.zig");
const outbound_fifo = @import("../shared/outbound_fifo.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const prepared_send = @import("../shared/prepared_send.zig");
const DaemonSnapshot = @import("../output/output_contracts.zig").DaemonSnapshot;
const update_service = @import("../update/service.zig");

pub const protocol_version: u32 = 1;
pub const max_line_bytes: usize = 16 * 1024 * 1024;
const acp_max_line_bytes = @import("../shared/jsonrpc.zig").Reader.frame_resource_byte_limit;
const empty_object: struct {} = .{};
pub const Config = struct {
    version: []const u8,
    bench: bool = false,
    host_options: host_mod.HostOptions = .{},
    ready_event: if (builtin.is_test) ?*std.Io.Event else void = if (builtin.is_test) null else {},
};

/// Bounded framing shared by every local transport. A trailing CR is accepted
/// for ACP clients; an unterminated frame is never dispatched at EOF.
pub const LineFramer = struct {
    alloc: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn init(alloc: std.mem.Allocator) LineFramer {
        return .{ .alloc = alloc };
    }
    pub fn deinit(self: *LineFramer) void {
        std.crypto.secureZero(u8, self.bytes.items);
        self.bytes.deinit(self.alloc);
    }
    pub fn append(self: *LineFramer, bytes: []const u8) !void {
        try self.appendBounded(bytes, max_line_bytes);
    }
    pub fn appendBounded(self: *LineFramer, bytes: []const u8, limit: usize) !void {
        if (self.bytes.items.len > limit or bytes.len > limit - self.bytes.items.len) return error.FrameTooLarge;
        const needed = self.bytes.items.len + bytes.len;
        if (self.bytes.items.len != 0 and needed > self.bytes.capacity) {
            const capacity = @min(limit, @max(needed, self.bytes.capacity * 2));
            const old = self.bytes.allocatedSlice();
            if (self.alloc.resize(old, capacity)) {
                self.bytes.capacity = capacity;
            } else {
                const replacement = try self.alloc.alloc(u8, capacity);
                @memcpy(replacement[0..self.bytes.items.len], self.bytes.items);
                std.crypto.secureZero(u8, self.bytes.items);
                self.alloc.free(old);
                self.bytes = .{ .items = replacement[0..self.bytes.items.len], .capacity = capacity };
            }
        }
        try self.bytes.appendSlice(self.alloc, bytes);
    }
    /// A frame above this capacity is freed once dispatched, so one large
    /// request does not pin its buffer for the connection's lifetime.
    const retained_capacity: usize = 64 * 1024;
    pub fn clear(self: *LineFramer) void {
        std.crypto.secureZero(u8, self.bytes.items);
        if (self.bytes.capacity > retained_capacity) self.bytes.clearAndFree(self.alloc) else self.bytes.clearRetainingCapacity();
    }
};

const LocalConnection = struct {
    server: *Server,
    stream: endpoint.Stream,
    connection: host_mod.Connection,
    arena: std.heap.ArenaAllocator,
    outbound: outbound_fifo.Queue,
    writer_thread: ?std.Thread = null,
    writer_done: std.atomic.Value(bool) = .init(false),
    slow_consumer: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    closed: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(usize) = .init(1),
    stream_closed: std.atomic.Value(bool) = .init(false),
    lifecycle_mutex: std.Io.Mutex = .init,
    thread: ?std.Thread = null,

    fn send(ctx: *anyopaque, line: []const u8) host_mod.SendError!void {
        const self: *LocalConnection = @ptrCast(@alignCast(ctx));
        if (self.closed.load(.acquire)) return error.Disconnected;
        try self.checkFrame(line);
        self.outbound.push(line) catch |err| switch (err) {
            error.Closed => return error.Disconnected,
            error.Overflow => {
                self.slow_consumer.store(true, .release);
                self.abort();
                return error.Disconnected;
            },
            error.OutOfMemory => {
                self.abort();
                return error.OutOfMemory;
            },
        };
    }
    fn retain(self: *LocalConnection) void {
        _ = self.refs.fetchAdd(1, .monotonic);
    }
    fn release(self: *LocalConnection) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        // Reaping closes I/O before dropping map ownership. Outstanding
        // prepared tokens then retain only memory, never a live descriptor.
        std.debug.assert(self.stream_closed.load(.acquire));
        const alloc = self.arena.child_allocator;
        self.outbound.deinit();
        self.arena.deinit();
        alloc.destroy(self);
    }
    fn prepare(ctx: *anyopaque, line: []const u8) host_mod.SendError!prepared_send.PreparedSend {
        const self: *LocalConnection = @ptrCast(@alignCast(ctx));
        if (self.closed.load(.acquire)) return .disconnected;
        // A publication prepares one frame per client; an oversized one retires
        // only this consumer, which reattaches through a frame-bounded snapshot.
        self.checkFrame(line) catch {
            self.abort();
            return .disconnected;
        };
        self.retain();
        const token = self.outbound.prepare(line) catch |err| {
            defer self.release();
            switch (err) {
                error.Closed => return .disconnected,
                error.Overflow => {
                    self.slow_consumer.store(true, .release);
                    self.abort();
                    return .disconnected;
                },
                error.OutOfMemory => return error.OutOfMemory,
            }
        };
        return .{ .frame = .{ .ctx = self, .token = token, .commit_fn = commitPrepared, .discard_fn = discardPrepared } };
    }
    fn commitPrepared(ctx: *anyopaque, token: *anyopaque) void {
        const self: *LocalConnection = @ptrCast(@alignCast(ctx));
        _ = self.outbound.commit(@ptrCast(@alignCast(token)));
        self.release();
    }
    fn discardPrepared(ctx: *anyopaque, token: *anyopaque) void {
        const self: *LocalConnection = @ptrCast(@alignCast(ctx));
        self.outbound.discard(@ptrCast(@alignCast(token)));
        self.release();
    }
    /// A negotiated daemon client closes on a frame above its 16 MiB ceiling,
    /// so never write one; a request then fails with an ordinary error reply.
    /// Plain ACP keeps main's unbounded outbound frames.
    fn checkFrame(self: *LocalConnection, line: []const u8) error{WriteFailed}!void {
        if (!self.connection.info.reirin or line.len <= max_line_bytes) return;
        telemetry.log(.warn, "daemon", .{}, "refusing oversized outbound frame connection={d} bytes={d} limit={d}", .{ self.connection.id, line.len, max_line_bytes });
        return error.WriteFailed;
    }
    fn close(ctx: *anyopaque) void {
        const self: *LocalConnection = @ptrCast(@alignCast(ctx));
        self.closed.store(true, .release);
        self.outbound.close(false);
    }
    fn abort(self: *LocalConnection) void {
        self.closed.store(true, .release);
        self.outbound.close(true);
        self.lifecycle_mutex.lockUncancelable(io_mod.getIo());
        defer self.lifecycle_mutex.unlock(io_mod.getIo());
        if (!self.stream_closed.load(.acquire)) self.stream.interrupt();
    }
    fn closeStream(self: *LocalConnection) void {
        self.lifecycle_mutex.lockUncancelable(io_mod.getIo());
        defer self.lifecycle_mutex.unlock(io_mod.getIo());
        if (!self.stream_closed.swap(true, .acq_rel)) self.stream.close();
    }
    fn startWriter(self: *LocalConnection) !void {
        self.writer_thread = try std.Thread.spawn(.{}, writeLoop, .{self});
    }
    fn writeLoop(self: *LocalConnection) void {
        defer {
            self.stream.interrupt();
            self.writer_done.store(true, .release);
        }
        while (self.outbound.next()) |frame| {
            const sent = blk: {
                self.stream.writeAll(frame.bytes) catch break :blk false;
                self.stream.writeAll("\n") catch break :blk false;
                break :blk true;
            };
            self.outbound.finish(frame);
            if (!sent) {
                self.abort();
                break;
            }
        }
        if (self.slow_consumer.load(.acquire)) telemetry.log(.warn, "daemon", .{}, "disconnecting slow consumer connection={d} outbound_budget_bytes={d}", .{ self.connection.id, outbound_fifo.default_max_bytes });
    }
    fn nativeAcp(self: *LocalConnection) bool {
        return !self.connection.info.reirin;
    }
    fn lineLimit(self: *LocalConnection) usize {
        return if (self.nativeAcp()) acp_max_line_bytes else max_line_bytes;
    }
    /// Native ACP drains one rejected frame and resumes; negotiated daemon
    /// clients retain the protocol's 16 MiB close-on-overflow behavior.
    fn oversized(self: *LocalConnection) bool {
        _ = self.server.beginMessage(self.connection.id) catch {
            self.server.rpcFailure(&self.connection, .null, -32603, "internal_error", .internal_error, .{});
            return false;
        };
        if (self.nativeAcp()) {
            self.server.acpFailure(&self.connection, .null, -32000, .acp_frame_too_large);
            return true;
        }
        self.server.failure(&self.connection, .null, "blob_too_large", .frame_too_large, .{});
        return false;
    }
    fn run(self: *LocalConnection) void {
        defer self.finished.store(true, .release);
        defer close(self);
        defer {
            self.server.disconnected(&self.connection);
            self.server.host.disconnected(&self.connection);
        }
        var framer = LineFramer.init(self.server.alloc);
        defer framer.deinit();
        var discarding = false;
        var buf: [8192]u8 = undefined;
        while (!self.closed.load(.acquire) and !self.server.stopping.load(.acquire)) {
            const n = self.stream.read(&buf) catch return;
            if (n == 0) return;
            defer std.crypto.secureZero(u8, buf[0..n]);
            var start: usize = 0;
            for (buf[0..n], 0..) |byte, index| {
                if (byte != '\n') continue;
                if (discarding) {
                    discarding = false;
                    start = index + 1;
                    continue;
                }
                framer.appendBounded(buf[start..index], self.lineLimit()) catch |err| {
                    if (err != error.FrameTooLarge) {
                        self.server.rpcFailure(&self.connection, .null, -32603, "internal_error", .internal_error, .{});
                        return;
                    }
                    if (!self.oversized()) return;
                    framer.clear();
                    start = index + 1;
                    continue;
                };
                const line = std.mem.trimEnd(u8, framer.bytes.items, "\r");
                self.server.dispatch(&self.connection, line, self);
                if (self.closed.load(.acquire)) return;
                framer.clear();
                start = index + 1;
            }
            if (discarding) continue;
            framer.appendBounded(buf[start..n], self.lineLimit()) catch |err| {
                if (err != error.FrameTooLarge) {
                    self.server.rpcFailure(&self.connection, .null, -32603, "internal_error", .internal_error, .{});
                    return;
                }
                if (!self.oversized()) return;
                framer.clear();
                discarding = true;
            };
        }
    }
};

const Server = struct {
    alloc: std.mem.Allocator,
    config: Config,
    host: *host_mod.Host,
    autostart_unavailable: ?DaemonSnapshot.Unavailable = null,
    started_at_ms: i64,
    machine_name: []const u8 = "",
    connections: std.ArrayList(*LocalConnection) = .empty,
    subscribers: std.AutoHashMapUnmanaged(u64, *host_mod.Connection) = .empty,
    virtual_arenas: std.AutoHashMapUnmanaged(u64, *std.heap.ArenaAllocator) = .empty,
    /// Connections whose initialize failed but may still control the daemon.
    control_only: std.AutoHashMapUnmanaged(u64, ControlOnly) = .empty,
    seen_messages: std.AutoHashMapUnmanaged(u64, void) = .empty,
    mutex: std.Io.Mutex = .init,
    /// Orders profile resolution during initialize and profile broadcasts.
    profile_mutex: std.Io.Mutex = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    shutdown_notified: std.atomic.Value(bool) = .init(false),
    event_seq: std.atomic.Value(u64) = .init(0),
    next_id: u64 = 1,
    autostart_enabled: std.atomic.Value(bool) = .init(false),
    /// The listener could not claim the shared anchor endpoint.
    shared_endpoint_unavailable: bool = false,
    resource_warning_ms: ?i64 = null,
    update_published: update_service.Status = .{},
    desktop_update_started: bool = false,
    updater: ?update_service.Daemon = null,

    const ControlOnly = enum {
        /// Only an idle stop is admitted, so a newer client can relaunch.
        version_mismatch,
        /// Status and stop keep their normal semantics, including force, so
        /// an unreadable profile never leaves the daemon uncontrollable.
        invalid_settings,
    };

    fn startServices(self: *Server) !void {
        // Optional durable modules cannot prevent memory-only clients from
        // reaching the host. Keep an unsafe profile unavailable.
        const enabled = autostart.configuredEnabled(self.alloc) catch |err| switch (err) {
            error.DurablePathUnsafe, error.PrivateStatePermissionsUnsupported => blk: {
                self.autostart_unavailable = if (err == error.DurablePathUnsafe) .durable_path_unsafe else .private_state_permissions_unsupported;
                telemetry.log(.warn, "daemon", .{}, "autostart startup unavailable err={s}", .{@errorName(err)});
                break :blk false;
            },
            else => return err,
        };
        self.autostart_enabled.store(enabled, .release);
    }

    fn reply(self: *Server, conn: *host_mod.Connection, id: std.json.Value, result: anytype) void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = id, .result = result }, .{ .emit_null_optional_fields = false }, &out.writer) catch return;
        conn.send_fn(conn.ctx, out.written()) catch {};
    }
    fn acpError(self: *Server, conn: *host_mod.Connection, id: std.json.Value, code: i64, message: []const u8) void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } }, .{}, &out.writer) catch return;
        conn.send_fn(conn.ctx, out.written()) catch {};
    }
    fn acpFailure(self: *Server, conn: *host_mod.Connection, id: std.json.Value, code: i64, message: messages.Msg) void {
        const locale = conn.locale(.en);
        self.acpError(conn, id, code, messages.text(locale, message));
    }
    fn failure(self: *Server, conn: *host_mod.Connection, id: std.json.Value, code: []const u8, message: messages.Msg, extra: anytype) void {
        self.rpcFailure(conn, id, -32000, code, message, extra);
    }
    fn rpcFailure(self: *Server, conn: *host_mod.Connection, id: std.json.Value, numeric_code: i32, code: []const u8, message: messages.Msg, extra: anytype) void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        var json: std.json.Stringify = .{ .writer = &out.writer };
        json.beginObject() catch return;
        json.objectField("jsonrpc") catch return;
        json.write("2.0") catch return;
        json.objectField("id") catch return;
        json.write(id) catch return;
        json.objectField("error") catch return;
        json.beginObject() catch return;
        json.objectField("code") catch return;
        json.write(numeric_code) catch return;
        json.objectField("message") catch return;
        const locale = conn.locale(.en);
        json.write(messages.text(locale, message)) catch return;
        json.objectField("data") catch return;
        json.beginObject() catch return;
        json.objectField("code") catch return;
        json.write(code) catch return;
        inline for (@typeInfo(@TypeOf(extra)).@"struct".fields) |descriptor| {
            json.objectField(descriptor.name) catch return;
            json.write(@field(extra, descriptor.name)) catch return;
        }
        json.endObject() catch return;
        json.endObject() catch return;
        json.endObject() catch return;
        conn.send_fn(conn.ctx, out.written()) catch {};
    }
    fn idle(self: *Server) bool {
        const alive = self.host.keepAlive();
        return alive.running_turns == 0 and alive.background_roots == 0 and alive.pending_interactions == 0 and !alive.retained_work and !self.updateInstalling();
    }
    fn otherActiveConnections(self: *Server, requester_id: u64) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        var count: usize = 0;
        for (self.connections.items) |conn| {
            if (!conn.finished.load(.acquire) and conn.connection.id != requester_id) count += 1;
        }
        self.mutex.unlock(io_mod.getIo());
        return count;
    }
    fn otherActiveConnectionsFor(self: *Server, requester: *const host_mod.Connection) usize {
        return self.otherActiveConnections(requester.id);
    }
    fn idleFor(self: *Server, requester: *const host_mod.Connection) bool {
        return self.idle() and self.otherActiveConnectionsFor(requester) == 0;
    }
    fn notifyStopping(self: *Server, reason: []const u8, exclude_connection_id: ?u64) void {
        if (self.shutdown_notified.swap(true, .acq_rel)) return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const seq = self.event_seq.fetchAdd(1, .acq_rel) + 1;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        std.json.Stringify.value(.{
            .jsonrpc = "2.0",
            .method = "_reirin/daemon/event",
            .params = .{
                .seq = seq,
                .type = "daemon_stopping",
                .reason = reason,
            },
        }, .{}, &out.writer) catch return;
        const line = out.written();
        for (self.connections.items) |local_conn| {
            if (local_conn.finished.load(.acquire)) continue;
            if (local_conn.connection.info.protocol == 0 or !local_conn.connection.info.reirin) continue;
            if (exclude_connection_id) |excluded| if (local_conn.connection.id == excluded) continue;
            local_conn.connection.send_fn(local_conn.connection.ctx, line) catch {};
        }
        var iterator = self.subscribers.valueIterator();
        while (iterator.next()) |entry| {
            const conn = entry.*;
            if (conn.info.protocol == 0 or !conn.info.reirin) continue;
            if (exclude_connection_id) |excluded| if (conn.id == excluded) continue;
            const is_local = for (self.connections.items) |local_conn| {
                if (local_conn.connection.id == conn.id) break true;
            } else false;
            if (is_local) continue;
            conn.send_fn(conn.ctx, line) catch {};
        }
    }

    fn updateInstalling(self: *Server) bool {
        return self.updateStatus().state == .installing;
    }
    fn beginMessage(self: *Server, id: u64) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const entry = try self.seen_messages.getOrPut(self.alloc, id);
        return !entry.found_existing;
    }
    fn configureConnection(self: *Server, conn: *host_mod.Connection, id: std.json.Value, params: std.json.Value, first_message: bool) void {
        if (!first_message or conn.info.protocol != 0 or (id != .integer and id != .string)) {
            self.rpcFailure(conn, id, -32602, "invalid_params", .configure_order, .{});
            return;
        }
        self.host.configureConnection(conn, params) catch |err| {
            switch (@as(anyerror, err)) {
                error.InvalidParams, error.InvalidEnvironment => self.rpcFailure(conn, id, -32602, "invalid_params", .configure_invalid, .{}),
                else => self.rpcFailure(conn, id, -32603, "internal_error", .internal_error, .{}),
            }
            return;
        };
        self.reply(conn, id, empty_object);
    }
    fn dispatch(self: *Server, conn: *host_mod.Connection, line: []const u8, local: ?*LocalConnection) void {
        const first_message = self.beginMessage(conn.id) catch {
            self.rpcFailure(conn, .null, -32603, "internal_error", .internal_error, .{});
            conn.close_fn(conn.ctx);
            return;
        };
        if (conn.frame_limit) |limit| {
            if (line.len > limit) {
                if (!conn.info.reirin) self.acpFailure(conn, .null, -32000, .acp_frame_too_large) else {
                    self.failure(conn, .null, "blob_too_large", .frame_too_large, .{});
                    conn.close_fn(conn.ctx);
                }
                return;
            }
        }
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), line, .{ .allocate = .alloc_always }) catch {
            if (!conn.info.reirin) self.acpError(conn, .null, -32700, "Parse error") else self.failure(conn, .null, "invalid_params", .invalid_json, .{});
            return;
        };
        const root = parsed.value;
        const id = field(root, "id") orelse .null;
        const maybe_method = string(field(root, "method"));
        const params = field(root, "params") orelse .null;
        const method = maybe_method orelse {
            if (isResponse(root)) {
                if (conn.info.protocol != 0) self.host.message(conn, line);
                return;
            }
            if (!conn.info.reirin) self.acpError(conn, .null, -32600, "Parse error") else self.failure(conn, .null, "invalid_params", .invalid_json, .{});
            return;
        };
        if (std.mem.eql(u8, method, "_reirin/connection/configure")) {
            self.configureConnection(conn, id, params, first_message);
            return;
        }
        if (std.mem.eql(u8, method, "_reirin/connection/eof")) {
            self.host.eof(conn);
            conn.close_fn(conn.ctx);
            return;
        }
        if (std.mem.eql(u8, method, "initialize")) {
            if (conn.info.protocol != 0) {
                if (conn.info.kind == .acp and !conn.info.reirin) self.acpFailure(conn, id, -32600, .acp_already_initialized) else self.failure(conn, id, "invalid_params", .already_initialized, .{});
                return;
            }
            const meta = field(field(params, "_meta") orelse .null, "reirin") orelse .null;
            const original_locale = conn.info.locale;
            var initialized = false;
            defer if (!initialized) {
                conn.info.locale = original_locale;
            };
            if (string(field(meta, "locale"))) |requested| {
                if (std.meta.stringToEnum(i18n.Locale, requested)) |known| conn.info.locale = @tagName(known);
            }
            const major = integer(field(meta, "reirin_protocol")) orelse 1;
            if (!compatibleVersion(major)) {
                const previous_locale = conn.info.locale;
                conn.info.locale = string(field(meta, "locale"));
                defer conn.info.locale = previous_locale;
                self.mutex.lockUncancelable(io_mod.getIo());
                self.control_only.put(self.alloc, conn.id, .version_mismatch) catch {};
                self.mutex.unlock(io_mod.getIo());
                self.failure(conn, id, "daemon_version_mismatch", .protocol_mismatch, .{ .daemon_protocol = protocol_version, .idle = self.idleFor(conn) });
                return;
            }
            const owner = if (local) |value| value.arena.allocator() else self.virtualAllocator(conn.id) catch return;
            const explicit_locale = string(field(meta, "locale")) orelse original_locale;
            var initialize_params: std.Io.Writer.Allocating = .init(arena.allocator());
            std.json.Stringify.value(params, .{}, &initialize_params.writer) catch {
                self.rpcFailure(conn, id, -32603, "internal_error", .internal_error, .{});
                return;
            };
            const is_reirin = meta == .object;
            const client_kind = std.meta.stringToEnum(@TypeOf(conn.info.kind), string(field(meta, "client_kind")) orelse "acp") orelse .acp;
            const window_label = if (string(field(meta, "window_label"))) |value| owner.dupe(u8, value) catch return else null;
            // Run plain ACP startup validation outside profile_mutex so slow
            // provider checks never stall other connecting clients.
            if (!is_reirin) {
                const initial_presentation = self.host.registry.connectionPresentation(arena.allocator(), conn) catch {
                    self.mutex.lockUncancelable(io_mod.getIo());
                    self.control_only.put(self.alloc, conn.id, .invalid_settings) catch {};
                    self.mutex.unlock(io_mod.getIo());
                    self.acpError(conn, id, -32603, "Failed to load startup state");
                    return;
                };
                const initial_locale = if (explicit_locale) |name| std.meta.stringToEnum(i18n.Locale, name) orelse {
                    self.failure(conn, id, "invalid_params", .unsupported_locale, .{});
                    return;
                } else initial_presentation.locale;
                conn.info.locale = @tagName(initial_locale);
                self.host.initializeConnection(conn, initialize_params.written()) catch |err| {
                    switch (@as(anyerror, err)) {
                        error.InvalidInitializeParams, error.InvalidParams, error.InvalidEnvironment => self.acpFailure(conn, id, -32602, .initialize_invalid),
                        error.AlreadyInitialized => self.acpFailure(conn, id, -32600, .acp_already_initialized),
                        else => self.acpFailure(conn, id, -32603, .internal_error),
                    }
                    return;
                };
                conn.info.window_label = window_label;
                conn.info.kind = client_kind;
                conn.info.reirin = false;
                if (self.host.validateAcpInitialize(conn) catch {
                    self.acpFailure(conn, id, -32603, .internal_error);
                    return;
                }) |value| {
                    var rejection = value;
                    defer rejection.deinit(self.alloc);
                    self.acpError(conn, id, rejection.rpc_error.code, rejection.rpc_error.message);
                    return;
                }
            }
            const presentation, const locale = blk: {
                self.profile_mutex.lockUncancelable(io_mod.getIo());
                defer self.profile_mutex.unlock(io_mod.getIo());
                // Resolve from this connection's captured profile, cwd and environment.
                const resolved = self.host.registry.connectionPresentation(arena.allocator(), conn) catch |err| {
                    self.mutex.lockUncancelable(io_mod.getIo());
                    self.control_only.put(self.alloc, conn.id, .invalid_settings) catch {};
                    self.mutex.unlock(io_mod.getIo());
                    // Plain ACP keeps main's startup-state failure; reirin clients
                    // learn the settings loader's error to report it like main.
                    if (!is_reirin) self.acpError(conn, id, -32603, "Failed to load startup state") else self.failure(conn, id, "invalid_params", .invalid_profile_settings, .{ .settings_error = @errorName(err) });
                    return;
                };
                const resolved_locale = if (explicit_locale) |name| std.meta.stringToEnum(i18n.Locale, name) orelse {
                    self.failure(conn, id, "invalid_params", .unsupported_locale, .{});
                    return;
                } else resolved.locale;
                conn.info.locale = @tagName(resolved_locale);
                if (is_reirin) {
                    self.host.initializeConnection(conn, initialize_params.written()) catch |err| {
                        switch (@as(anyerror, err)) {
                            error.InvalidInitializeParams, error.InvalidParams, error.InvalidEnvironment => self.rpcFailure(conn, id, -32602, "invalid_params", .initialize_invalid, .{}),
                            error.AlreadyInitialized => self.rpcFailure(conn, id, -32602, "invalid_params", .already_initialized, .{}),
                            else => self.rpcFailure(conn, id, -32603, "internal_error", .internal_error, .{}),
                        }
                        return;
                    };
                    conn.info.window_label = window_label;
                    conn.info.kind = client_kind;
                    conn.info.reirin = true;
                }
                if (explicit_locale == null) conn.profile_locale = .init(resolved_locale);
                self.mutex.lockUncancelable(io_mod.getIo());
                conn.info.protocol = protocol_version;
                self.mutex.unlock(io_mod.getIo());
                if (conn.frame_limit != null) conn.frame_limit = if (conn.info.reirin) max_line_bytes else acp_max_line_bytes;
                initialized = true;
                self.host.connected(conn);
                break :blk .{ resolved, resolved_locale };
            };
            if (!conn.info.reirin) {
                var response: std.Io.Writer.Allocating = .init(arena.allocator());
                writePlainInitializeReply(&response.writer, id, params) catch {
                    conn.close_fn(conn.ctx);
                    return;
                };
                conn.send_fn(conn.ctx, response.written()) catch {};
                return;
            }
            self.reply(conn, id, .{
                .protocolVersion = @as(u32, 1),
                .agentInfo = .{ .name = "reirin", .version = self.config.version },
                .agentCapabilities = .{ .loadSession = true, .promptCapabilities = .{ .image = true }, .sessionCapabilities = .{ .list = empty_object, .@"resume" = empty_object } },
                ._meta = .{ .reirin = .{
                    .reirin_protocol = protocol_version,
                    .daemon_version = self.config.version,
                    .daemon_pid = processId(),
                    .connection_id = conn.id,
                    .machine = .{ .id = "local", .name = self.machine_name },
                    .locale = @tagName(locale),
                    .profile = .{ .language = @tagName(presentation.language), .animations = @tagName(presentation.animations) },
                } },
            });
            if (conn.info.kind == .desktop) self.startDesktopUpdate();
            return;
        }
        if (conn.info.protocol == 0 and !self.admitUninitialized(conn, id, method)) return;
        if (std.mem.eql(u8, method, "_reirin/update/respond")) {
            if (!conn.info.reirin) return self.acpError(conn, id, -32601, "Method not found");
            if (id != .null) self.respondUpdate(conn, id, params);
        } else if (std.mem.eql(u8, method, "_reirin/daemon/status")) {
            const alive = self.host.keepAlive();
            self.reply(conn, id, .{
                .version = self.config.version,
                .pid = processId(),
                .started_at_ms = self.started_at_ms,
                .connections = self.connectionCount(),
                .sessions_open = alive.sessions_open,
                .turns_running = alive.running_turns + alive.background_roots,
                .interactions_pending = alive.pending_interactions,
                .remote = .{ .online = false, .controllers = @as(usize, 0), .connections = @as(usize, 0) },
                .autostart = self.autostart_enabled.load(.acquire),
                .autostart_unavailable = self.autostart_unavailable,
                .update = self.updateStatus(),
                .shared_endpoint_unavailable = if (self.shared_endpoint_unavailable) @as(?bool, true) else null,
            });
        } else if (std.mem.eql(u8, method, "_reirin/daemon/stop")) {
            const force = boolean(field(params, "force")) orelse false;
            if (!force) {
                if (!self.idle()) {
                    self.failure(conn, id, "daemon_busy", .daemon_busy, .{});
                    return;
                }
                if (self.otherActiveConnectionsFor(conn) > 0) {
                    self.failure(conn, id, "daemon_busy", .daemon_busy_clients, .{});
                    return;
                }
            }
            self.notifyStopping("stop", conn.id);
            self.reply(conn, id, empty_object);
            self.stopping.store(true, .release);
        } else if (std.mem.eql(u8, method, "_reirin/daemon/subscribe")) {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            self.subscribers.put(self.alloc, conn.id, conn) catch {
                self.failure(conn, id, "not_supported", .subscribe_failed, .{});
                return;
            };
            self.reply(conn, id, .{ .seq = self.event_seq.load(.acquire) });
        } else if (std.mem.eql(u8, method, "_reirin/daemon/autostart")) {
            const snapshot = if (boolean(field(params, "enabled"))) |enabled| autostart.set(self.alloc, enabled) catch |err| {
                if (enabled) self.autostart_enabled.store(false, .release);
                self.failure(conn, id, "not_supported", messages.autostartFailure(err), .{});
                return;
            } else autostart.status(self.alloc) catch |err| {
                self.failure(conn, id, "not_supported", messages.autostartFailure(err), .{});
                return;
            };
            defer self.alloc.free(snapshot.unit_path);
            self.autostart_enabled.store(snapshot.enabled, .release);
            self.reply(conn, id, snapshot);
        } else self.host.message(conn, line);
    }

    fn emitDaemonEvent(self: *Server, body: anytype) void {
        const json = std.json.Stringify.valueAlloc(self.alloc, body, .{ .emit_null_optional_fields = false }) catch return;
        defer self.alloc.free(json);
        daemonEvent(self, json);
    }

    fn startDesktopUpdate(self: *Server) void {
        const updater = if (self.updater) |*value| value else return;
        updater.mutex.lockUncancelable(io_mod.getIo());
        defer updater.mutex.unlock(io_mod.getIo());
        if (self.desktop_update_started) return;
        self.desktop_update_started = true;
        update_service.Daemon.Flow.startAutomatic(updater);
    }

    fn updateStatus(self: *Server) update_service.Status {
        const updater = if (self.updater) |*value| value else return .{};
        updater.mutex.lockUncancelable(io_mod.getIo());
        defer updater.mutex.unlock(io_mod.getIo());
        return updater.state.status();
    }

    fn respondUpdate(self: *Server, conn: *host_mod.Connection, id: std.json.Value, params: std.json.Value) void {
        const choice = std.meta.stringToEnum(update_service.Choice, string(field(params, "choice")) orelse "") orelse return self.failure(conn, id, "invalid_params", .initialize_invalid, .{});
        const updater = if (self.updater) |*value| value else return self.failure(conn, id, "interaction_closed", .update_closed, .{});
        updater.mutex.lockUncancelable(io_mod.getIo());
        defer updater.mutex.unlock(io_mod.getIo());
        const result = update_service.Daemon.Flow.respond(updater, choice) catch |err| {
            if (err == error.InteractionClosed) return self.failure(conn, id, "interaction_closed", .update_closed, .{});
            return self.failure(conn, id, "update_response_failed", .update_response_failed, .{});
        };
        self.reply(conn, id, result);
        self.publishUpdateStatus(result);
    }

    fn pollUpdate(self: *Server) void {
        const updater = if (self.updater) |*value| value else return;
        updater.mutex.lockUncancelable(io_mod.getIo());
        defer updater.mutex.unlock(io_mod.getIo());
        update_service.Daemon.Flow.tickJob(updater) catch |err| {
            telemetry.log(.warn, "update", .{}, "daemon update polling failed err={s}", .{@errorName(err)});
        };
        self.publishUpdateStatus(updater.state.status());
    }

    /// Caller holds the updater mutex. Terminal actions are reflected here too.
    fn publishUpdateStatus(self: *Server, current: update_service.Status) void {
        if (current.state == self.update_published.state and std.meta.eql(current.available_version, self.update_published.available_version)) return;
        self.update_published = current;
        self.emitDaemonEvent(.{ .type = "update_changed", .update = current });
    }

    fn terminalUpdateNotice(raw: *anyopaque, notice: @import("../shared/types.zig").SemanticNotice) void {
        const self: *Server = @ptrCast(@alignCast(raw));
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var rendered: [3]?[]const u8 = @splat(null);
        var clients = self.subscribers.valueIterator();
        while (clients.next()) |slot| {
            const conn = slot.*;
            if (conn.info.kind != .tui) continue;
            const locale = conn.locale(.en);
            const index = @intFromEnum(locale);
            if (rendered[index] == null) {
                const text = notice.body.render(a, locale) catch continue;
                rendered[index] = std.json.Stringify.valueAlloc(a, .{
                    .jsonrpc = "2.0",
                    .method = "_reirin/update/notice",
                    .params = .{ .type = "notice", .code = "update", .level = if (notice.tone == .@"error") "error" else if (notice.tone == .warning) "warning" else "info", .text = text, .visibility = notice.visibility },
                }, .{}) catch continue;
            }
            conn.send_fn(conn.ctx, rendered[index].?) catch {};
        }
    }
    /// Before a successful initialize only a control-only connection may
    /// proceed, and only for daemon status or stop; anything else is answered
    /// here. True means dispatch continues as for an initialized connection.
    fn admitUninitialized(self: *Server, conn: *host_mod.Connection, id: std.json.Value, method: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        const control = self.control_only.get(conn.id);
        self.mutex.unlock(io_mod.getIo());
        const stop = std.mem.eql(u8, method, "_reirin/daemon/stop");
        if (control) |reason| switch (reason) {
            .invalid_settings => if (stop or std.mem.eql(u8, method, "_reirin/daemon/status")) return true,
            .version_mismatch => if (stop) {
                if (!self.idle()) {
                    self.failure(conn, id, "daemon_busy", .daemon_busy, .{});
                } else if (self.otherActiveConnectionsFor(conn) > 0) {
                    self.failure(conn, id, "daemon_busy", .daemon_busy_clients, .{});
                } else {
                    self.notifyStopping("stop", conn.id);
                    self.reply(conn, id, empty_object);
                    self.stopping.store(true, .release);
                }
                return false;
            },
        };
        if (std.mem.startsWith(u8, method, "_reirin/")) self.failure(conn, id, "invalid_params", .initialize_required, .{}) else self.acpFailure(conn, id, -32600, .acp_not_initialized);
        return false;
    }
    fn connectionCount(self: *Server) usize {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var count: usize = 0;
        for (self.connections.items) |conn| if (!conn.finished.load(.acquire)) {
            count += 1;
        };
        return count;
    }
    /// `params` is one bare daemon event object (`{"type":...}`). The server
    /// assigns the global sequence and owns the JSON-RPC envelope.
    fn daemonEvent(ctx: *anyopaque, params_json: []const u8) void {
        const self: *Server = @ptrCast(@alignCast(ctx));
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const parsed = std.json.parseFromSlice(std.json.Value, arena.allocator(), params_json, .{ .allocate = .alloc_always }) catch return;
        var params = parsed.value;
        if (params != .object) return;
        const profile_changed = std.mem.eql(u8, string(field(params, "type")) orelse "", "profile_changed");
        if (profile_changed) self.profile_mutex.lockUncancelable(io_mod.getIo());
        defer if (profile_changed) self.profile_mutex.unlock(io_mod.getIo());
        // Refresh all initialized connections, not just event subscribers. Do
        // not hold the subscriber lock while reading profiles or publishing status.
        const locale_changed = profile_changed and self.host.refreshProfileLocales();
        defer if (locale_changed) self.host.registry.republishStatus();
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const seq = self.event_seq.fetchAdd(1, .acq_rel) + 1;
        params.object.put(arena.allocator(), "seq", .{ .integer = @intCast(seq) }) catch return;
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        std.json.Stringify.value(.{ .jsonrpc = "2.0", .method = "_reirin/daemon/event", .params = params }, .{}, &out.writer) catch return;
        var rendered: [3]?[]const u8 = @splat(null);
        var iterator = self.subscribers.valueIterator();
        while (iterator.next()) |entry| {
            const conn = entry.*;
            const locale = conn.locale(.en);
            const index = @intFromEnum(locale);
            if (rendered[index] == null) {
                if (profile_changed) {
                    params.object.put(arena.allocator(), "locale", .{ .string = @tagName(locale) }) catch continue;
                    rendered[index] = std.json.Stringify.valueAlloc(arena.allocator(), .{ .jsonrpc = "2.0", .method = "_reirin/daemon/event", .params = params }, .{}) catch continue;
                } else {
                    rendered[index] = (host_mod.Host.localizeEventForLocale(arena.allocator(), out.written(), locale) catch continue) orelse out.written();
                }
            }
            conn.send_fn(conn.ctx, rendered[index].?) catch {};
        }
    }
    fn virtualAllocator(self: *Server, id: u64) !std.mem.Allocator {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.virtual_arenas.get(id)) |arena| return arena.allocator();
        const arena = try self.alloc.create(std.heap.ArenaAllocator);
        errdefer self.alloc.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(self.alloc);
        try self.virtual_arenas.put(self.alloc, id, arena);
        return arena.allocator();
    }
    fn disconnected(self: *Server, conn: *host_mod.Connection) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        _ = self.subscribers.remove(conn.id);
        _ = self.control_only.remove(conn.id);
        _ = self.seen_messages.remove(conn.id);
        if (self.virtual_arenas.fetchRemove(conn.id)) |entry| {
            entry.value.deinit();
            self.alloc.destroy(entry.value);
            conn.info.locale = null;
            conn.info.window_label = null;
        }
    }
    fn setAutostart(ctx: *anyopaque, enabled: bool) anyerror!void {
        const self: *Server = @ptrCast(@alignCast(ctx));
        const snapshot = autostart.set(self.alloc, enabled) catch |err| {
            if (enabled) self.autostart_enabled.store(false, .release);
            return err;
        };
        defer self.alloc.free(snapshot.unit_path);
        self.autostart_enabled.store(snapshot.enabled, .release);
    }
    fn reap(self: *Server, all: bool) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var index: usize = 0;
        while (index < self.connections.items.len) {
            const conn = self.connections.items[index];
            if (!all and (!conn.finished.load(.acquire) or !conn.writer_done.load(.acquire))) {
                index += 1;
                continue;
            }
            _ = self.connections.swapRemove(index);
            if (all) conn.abort();
            // A connection's final Host.disconnected can emit daemon events,
            // so never hold the list lock while joining it.
            self.mutex.unlock(io_mod.getIo());
            if (conn.thread) |thread| thread.join();
            if (conn.writer_thread) |thread| thread.join();
            conn.closeStream();
            conn.release();
            self.mutex.lockUncancelable(io_mod.getIo());
        }
    }
    fn serving(self: *Server) bool {
        return !self.stopping.load(.acquire) and termination_signal.load(.acquire) == 0;
    }
    /// Accepts at most one connection. Descriptor or memory exhaustion and a
    /// failed per-connection setup drop only that peer; the daemon and its
    /// running turns keep serving.
    fn acceptNext(self: *Server, listener: *endpoint.Listener) !void {
        var stream = listener.accept() catch |err| switch (acceptFailure(err)) {
            .retry => return,
            .exhausted => {
                self.resourceWarning("accept", err);
                // Linux keeps the peer queued and reports it ready again;
                // Darwin drops it, and its client sees a closed connection.
                io_mod.sleep(accept_backoff_ms * std.time.ns_per_ms) catch {};
                return;
            },
            .fatal => return err,
        };
        if (self.connectionCount() >= max_local_connections) {
            self.rejectBusy(&stream);
            return;
        }
        const conn = self.alloc.create(LocalConnection) catch |err| {
            stream.close();
            self.resourceWarning("connection", err);
            return;
        };
        conn.* = .{ .server = self, .stream = stream, .outbound = .init(self.alloc, outbound_fifo.default_max_bytes), .arena = std.heap.ArenaAllocator.init(self.alloc), .connection = .{
            .id = self.next_id,
            .frame_limit = acp_max_line_bytes,
            .info = .{ .kind = .acp, .protocol = 0 },
            .ctx = conn,
            .send_fn = LocalConnection.send,
            .prepare_fn = LocalConnection.prepare,
            .close_fn = LocalConnection.close,
        } };
        self.next_id += 1;
        conn.startWriter() catch |err| {
            conn.closeStream();
            conn.release();
            self.resourceWarning("writer", err);
            return;
        };
        self.mutex.lockUncancelable(io_mod.getIo());
        self.connections.append(self.alloc, conn) catch |err| {
            self.mutex.unlock(io_mod.getIo());
            conn.abort();
            if (conn.writer_thread) |thread| thread.join();
            conn.closeStream();
            conn.release();
            self.resourceWarning("connection", err);
            return;
        };
        conn.thread = io_mod.spawnThread(.{}, LocalConnection.run, .{conn}) catch |err| {
            _ = self.connections.pop();
            self.mutex.unlock(io_mod.getIo());
            conn.abort();
            if (conn.writer_thread) |thread| thread.join();
            conn.closeStream();
            conn.release();
            self.resourceWarning("reader", err);
            return;
        };
        self.mutex.unlock(io_mod.getIo());
    }
    /// Answers a connection above the cap with one error line and closes it.
    /// The write never waits on the peer: a fresh connection's empty send
    /// buffer takes the whole line, and anything left is dropped.
    fn rejectBusy(self: *Server, stream: *endpoint.Stream) void {
        defer stream.close();
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = null, .@"error" = .{
            .code = -32000,
            .message = messages.text(i18n.resolve(.auto), .too_many_connections),
            .data = .{ .code = "daemon_busy" },
        } }, .{}, &out.writer) catch return;
        out.writer.writeByte('\n') catch return;
        const line = out.written();
        if (comptime builtin.os.tag == .windows) {
            // Each pipe instance buffers 64 KiB, so this write completes at once.
            stream.writeAll(line) catch {};
        } else {
            _ = std.c.send(stream.native.socket.handle, line.ptr, line.len, std.c.MSG.DONTWAIT | std.c.MSG.NOSIGNAL);
        }
    }
    fn resourceWarning(self: *Server, stage: []const u8, err: anyerror) void {
        const now = io_mod.milliTimestamp();
        if (self.resource_warning_ms) |last| if (now - last < resource_warning_interval_ms) return;
        self.resource_warning_ms = now;
        telemetry.log(.warn, "daemon", .{}, "dropping local connection stage={s} err={s}", .{ stage, @errorName(err) });
    }
};

/// Each local connection costs a reader and a writer thread plus its framing
/// and outbound buffers. Desktop windows, TUIs, and ACP editors stay far below.
const max_local_connections = 128;
const accept_backoff_ms = 100;
const resource_warning_interval_ms = 10_000;

const AcceptFailure = enum { retry, exhausted, fatal };

fn acceptFailure(err: anyerror) AcceptFailure {
    return switch (err) {
        error.WouldBlock, error.PermissionDenied, error.ConnectionAborted, error.BrokenPipe => .retry,
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => .exhausted,
        else => .fatal,
    };
}

/// The first SIGTERM, SIGINT, or SIGHUP; zero when none. The accept loop then
/// shuts down as for `_reirin/daemon/stop`, removing daemon.json, the socket,
/// the lock, and the runtime directory.
var termination_signal: std.atomic.Value(u32) = .init(0);

const TerminationHandlers = if (builtin.os.tag == .windows) struct {
    fn install() @This() {
        return .{};
    }
    fn restore(_: *const @This()) void {}
} else struct {
    const signals = [_]std.posix.SIG{ .TERM, .INT, .HUP };
    previous: [signals.len]std.posix.Sigaction,

    fn install() @This() {
        termination_signal.store(0, .release);
        const action: std.posix.Sigaction = .{ .handler = .{ .handler = handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
        var self: @This() = undefined;
        for (signals, &self.previous) |sig, *previous| std.posix.sigaction(sig, &action, previous);
        return self;
    }
    fn restore(self: *const @This()) void {
        for (signals, &self.previous) |sig, *previous| std.posix.sigaction(sig, previous, null);
    }
    /// Async-signal-safe only: an atomic, sigaction(2), and raise(3). A
    /// repeated signal ends a stalled shutdown by its default action.
    fn handler(sig: std.posix.SIG) callconv(.c) void {
        if (termination_signal.cmpxchgStrong(0, @intFromEnum(sig), .acq_rel, .acquire) == null) return;
        const default_action: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(sig, &default_action, null);
        _ = std.c.raise(sig);
    }
};

/// glibc raises its mmap threshold to the size of each freed mapped block, so
/// after one large frame later multi-MiB frame buffers come from the heap and
/// stay resident after free. Lower fixed thresholds and a tight arena cap keep
/// daemon RSS bounded across idle and detached sessions.
fn useFixedMmapThreshold() void {
    const glibc = struct {
        extern "c" fn mallopt(param: c_int, value: c_int) c_int;
    };
    const m_trim_threshold = -1;
    const m_mmap_threshold = -3;
    const m_arena_max = -8;
    _ = glibc.mallopt(m_trim_threshold, 128 * 1024);
    _ = glibc.mallopt(m_mmap_threshold, 128 * 1024);
    _ = glibc.mallopt(m_arena_max, 2);
}

pub fn run(alloc: std.mem.Allocator, config: Config) !void {
    if (config.bench) return error.DaemonLaunchDisabled;
    const idle_grace = lifecycle.idleGraceWithTestOverride(@import("../config/test_config.zig").get().daemon_idle_ms);
    if (comptime builtin.os.tag == .linux and builtin.abi.isGnu()) useFixedMmapThreshold();
    const handlers = TerminationHandlers.install();
    defer handlers.restore();
    const lock_deadline = io_mod.milliTimestamp() + 200;
    var listener = while (true) {
        break endpoint.Listener.init(alloc) catch |err| switch (err) {
            error.LockBusy => {
                // Only retry across the narrow retirement gap after a stopping
                // daemon unlinks daemon.json and before it releases daemon.lock.
                // Once a live holder has published daemon.json, settle immediately
                // so a losing concurrent contender cannot linger and hijack the
                // lock if the winner is stopped moments later.
                if (identityExists(alloc) or io_mod.milliTimestamp() >= lock_deadline) return error.DaemonAlreadyRunning;
                try io_mod.sleep(10 * std.time.ns_per_ms);
                continue;
            },
            else => return err,
        };
    };
    defer listener.close();
    const machine_name = try machineName(alloc);
    defer alloc.free(machine_name);
    var server: Server = .{ .alloc = alloc, .config = config, .host = undefined, .machine_name = machine_name, .started_at_ms = io_mod.milliTimestamp(), .shared_endpoint_unavailable = listener.shared_endpoint_unavailable };
    defer {
        server.connections.deinit(alloc);
        server.subscribers.deinit(alloc);
        server.control_only.deinit(alloc);
        server.seen_messages.deinit(alloc);
        var arenas = server.virtual_arenas.valueIterator();
        while (arenas.next()) |arena| {
            arena.*.deinit();
            alloc.destroy(arena.*);
        }
        server.virtual_arenas.deinit(alloc);
    }
    const cfg = @import("../config/config_runtime.zig");
    const auto_update = enabled: {
        var settings = cfg.loadMergedSettings(alloc, io_mod.getenv("HOME") orelse ".") catch break :enabled false;
        defer settings.deinit(alloc);
        break :enabled settings.update_check orelse true;
    };
    server.updater = .{ .alloc = alloc, .update_check = auto_update, .notice_sink = .{ .ctx = &server, .send = Server.terminalUpdateNotice } };
    defer update_service.Daemon.Flow.stop(&server.updater.?);
    var options = config.host_options;
    options.daemon_event_ctx = &server;
    options.daemon_event_fn = Server.daemonEvent;
    options.autostart = .{ .ctx = &server, .set_fn = Server.setAutostart };
    const host = try host_mod.Host.create(alloc, options);
    defer host.destroy();
    server.host = host;
    host.registry.daemon_update = &server.updater.?;
    try server.startServices();
    const identity_path = try identityPath(alloc, listener.endpoint_path);
    defer alloc.free(identity_path);
    try writeIdentity(alloc, identity_path, config.version, listener.endpoint_path, server.started_at_ms);
    defer std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), identity_path) catch {};
    const AcceptLoop = struct {
        server: *Server,
        listener: *endpoint.Listener,
        mutex: std.Io.Mutex = .init,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            while (self.server.serving()) {
                self.server.acceptNext(self.listener) catch |err| {
                    self.mutex.lockUncancelable(io_mod.getIo());
                    self.failure = err;
                    self.mutex.unlock(io_mod.getIo());
                    self.server.stopping.store(true, .release);
                    return;
                };
            }
        }
    };
    var accept_loop: AcceptLoop = .{ .server = &server, .listener = &listener };
    var accept_thread: ?std.Thread = null;
    defer {
        if (termination_signal.load(.acquire) != 0) server.notifyStopping("signal", null);
        server.stopping.store(true, .release);
        if (accept_thread) |thread| thread.join();
        server.notifyStopping("signal", null);
        // Host sends are enqueue-only, so cancellation cannot wait on a client.
        // Preserve ordered EOF/stop responses by draining accepted frames first.
        host.shutdown();
        for (server.connections.items) |conn| LocalConnection.close(conn);
        const drain_deadline = io_mod.milliTimestamp() + 3000;
        while (io_mod.milliTimestamp() < drain_deadline) {
            var drained = true;
            for (server.connections.items) |conn| {
                if (!conn.writer_done.load(.acquire)) {
                    drained = false;
                    break;
                }
            }
            if (drained) break;
            io_mod.sleep(std.time.ns_per_ms) catch break;
        }
        server.reap(true);
    }
    accept_thread = try io_mod.spawnThread(.{}, AcceptLoop.run, .{&accept_loop});
    if (comptime builtin.is_test) if (config.ready_event) |event| event.set(io_mod.getIo());
    var idle_timer: lifecycle.IdleRetirement = .{ .grace_ms = idle_grace };
    while (server.serving()) {
        server.reap(false);
        server.pollUpdate();
        const alive = host.keepAlive();
        if (idle_timer.observe(io_mod.milliTimestamp(), .{
            .connections = server.connectionCount() + alive.attached_sessions,
            .turns = alive.running_turns,
            .background = alive.background_roots,
            .interactions = alive.pending_interactions,
            .retained_work = alive.retained_work or server.updateInstalling(),
            .remote_reachability = false,
            .autostart = server.autostart_enabled.load(.acquire),
        })) {
            server.stopping.store(true, .release);
            break;
        }
        io_mod.sleep(50 * std.time.ns_per_ms) catch break;
    }
    accept_loop.mutex.lockUncancelable(io_mod.getIo());
    const accept_failure = accept_loop.failure;
    accept_loop.mutex.unlock(io_mod.getIo());
    if (accept_failure) |err| return err;
}

pub fn processId() u32 {
    return if (builtin.os.tag == .windows) std.os.windows.GetCurrentProcessId() else @intCast(std.c.getpid());
}
fn identityPath(alloc: std.mem.Allocator, address: []const u8) ![]u8 {
    if (comptime builtin.os.tag == .windows) {
        const home = io_mod.getenv("USERPROFILE") orelse return error.HomeNotSet;
        return std.fs.path.join(alloc, &.{ home, ".reirin", "daemon", "daemon.json" });
    }
    return std.fs.path.join(alloc, &.{ std.fs.path.dirname(address) orelse return error.InvalidPath, "daemon.json" });
}
fn identityExists(alloc: std.mem.Allocator) bool {
    if (endpoint.path(alloc)) |address| {
        defer alloc.free(address);
        if (identityPath(alloc, address)) |path| {
            defer alloc.free(path);
            if (std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false })) |_| return true else |_| {}
        } else |_| {}
    } else |_| {}
    if (comptime builtin.os.tag != .windows) {
        if (endpoint.anchorDir(alloc)) |anchor_dir| {
            defer alloc.free(anchor_dir);
            if (std.fs.path.join(alloc, &.{ anchor_dir, "daemon.json" })) |path| {
                defer alloc.free(path);
                if (std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{ .follow_symlinks = false })) |_| return true else |_| {}
            } else |_| {}
        } else |_| {}
    }
    return false;
}
fn writeIdentity(alloc: std.mem.Allocator, path: []const u8, version: []const u8, address: []const u8, started: i64) !void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(.{ .pid = processId(), .version = version, .protocol = protocol_version, .endpoint = address, .started_at_ms = started }, .{}, &out.writer);
    if (comptime builtin.os.tag == .windows) return io_mod.writeFileAtomic(alloc, path, out.written());
    // Discovery metadata is transient runtime state, not a durable profile
    // mutation. Publish atomically without changing the durable-write sentinel.
    const dir = try io_mod.openDirAbsoluteNoFollow(std.fs.path.dirname(path) orelse return error.InvalidPath, .{});
    defer dir.close(io_mod.getIo());
    var random: [16]u8 = undefined;
    io_mod.getIo().random(&random);
    const suffix = std.fmt.bytesToHex(random, .lower);
    var temporary_buffer: [64]u8 = undefined;
    const temporary = try std.fmt.bufPrint(&temporary_buffer, ".daemon.json-{s}", .{suffix});
    var file = try dir.createFile(io_mod.getIo(), temporary, .{ .exclusive = true, .permissions = io_mod.private_file_permissions, .resolve_beneath = true });
    defer file.close(io_mod.getIo());
    defer dir.deleteFile(io_mod.getIo(), temporary) catch {};
    try file.writeStreamingAll(io_mod.getIo(), out.written());
    try dir.rename(temporary, dir, "daemon.json", io_mod.getIo());
}
fn field(value: std.json.Value, key: []const u8) ?std.json.Value {
    return if (value == .object) value.object.get(key) else null;
}
fn string(value: ?std.json.Value) ?[]const u8 {
    const item = value orelse return null;
    return if (item == .string) item.string else null;
}
fn integer(value: ?std.json.Value) ?i64 {
    const item = value orelse return null;
    return if (item == .integer) item.integer else null;
}
fn boolean(value: ?std.json.Value) ?bool {
    const item = value orelse return null;
    return if (item == .bool) item.bool else null;
}
fn compatibleVersion(version: i64) bool {
    return version == protocol_version;
}
/// A JSON-RPC response as main's ACP parser accepts it: no method, a scalar
/// id, and exactly one of result or error.
fn isResponse(root: std.json.Value) bool {
    if (root != .object or root.object.get("method") != null) return false;
    const id = root.object.get("id") orelse return false;
    if (id != .integer and id != .string and id != .null) return false;
    return (root.object.get("result") != null) != (root.object.get("error") != null);
}

test "daemon oversized line rejected without dispatch" {
    var framer = LineFramer.init(std.testing.allocator);
    defer framer.deinit();
    const bytes = try std.testing.allocator.alloc(u8, max_line_bytes);
    defer std.testing.allocator.free(bytes);
    @memset(bytes, 'x');
    try framer.append(bytes);
    try std.testing.expectError(error.FrameTooLarge, framer.append("x"));
    try std.testing.expectEqual(max_line_bytes, framer.bytes.items.len);
}

test "daemon negotiated connection never queues a frame above its 16 MiB ceiling" {
    const alloc = std.testing.allocator;
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = undefined, .started_at_ms = 0 };
    // No descriptor: the refused frame must never reach I/O.
    var local: LocalConnection = .{
        .server = &server,
        .stream = undefined,
        .stream_closed = .init(true),
        .arena = std.heap.ArenaAllocator.init(alloc),
        .outbound = .init(alloc, outbound_fifo.default_max_bytes),
        .connection = .{ .id = 403, .frame_limit = max_line_bytes, .info = .{ .reirin = true }, .ctx = undefined, .send_fn = LocalConnection.send, .prepare_fn = LocalConnection.prepare, .close_fn = LocalConnection.close },
    };
    local.connection.ctx = &local;
    defer {
        local.arena.deinit();
        local.outbound.deinit();
    }
    const line = try alloc.alloc(u8, max_line_bytes + 1);
    defer alloc.free(line);
    @memset(line, 'x');
    // A reply fails as a request error and leaves the connection usable.
    try std.testing.expectError(error.WriteFailed, local.connection.send_fn(local.connection.ctx, line));
    try std.testing.expect(!local.closed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), local.outbound.queuedBytes());
    try local.connection.send_fn(local.connection.ctx, line[0..max_line_bytes]);
    try std.testing.expectEqual(max_line_bytes, local.outbound.queuedBytes());
    // A prepared publication retires only this consumer, without a frame.
    const token = try local.connection.prepare_fn(local.connection.ctx, line);
    try std.testing.expect(token == .disconnected);
    try std.testing.expect(local.closed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), local.refs.load(.acquire));
    // Plain ACP keeps unbounded outbound frames.
    var acp: LocalConnection = .{
        .server = &server,
        .stream = undefined,
        .stream_closed = .init(true),
        .arena = std.heap.ArenaAllocator.init(alloc),
        .outbound = .init(alloc, outbound_fifo.default_max_bytes),
        .connection = .{ .id = 404, .frame_limit = acp_max_line_bytes, .info = .{ .reirin = false }, .ctx = undefined, .send_fn = LocalConnection.send, .prepare_fn = LocalConnection.prepare, .close_fn = LocalConnection.close },
    };
    acp.connection.ctx = &acp;
    defer {
        acp.arena.deinit();
        acp.outbound.deinit();
    }
    try acp.connection.send_fn(acp.connection.ctx, line);
    try std.testing.expectEqual(line.len, acp.outbound.queuedBytes());
}

test "daemon protocol major mismatch" {
    try std.testing.expect(compatibleVersion(1));
    try std.testing.expect(!compatibleVersion(0));
    try std.testing.expect(!compatibleVersion(2));
}

test "daemon mismatch error preserves request id and stable code" {
    var sink = FrameCapture.init(std.testing.allocator);
    defer sink.deinit();
    var conn: host_mod.Connection = .{ .id = 7, .info = .{ .locale = "zh" }, .ctx = &sink, .send_fn = FrameCapture.send, .prepare_fn = FrameCapture.prepare, .close_fn = FrameCapture.close };
    var server: Server = .{ .alloc = std.testing.allocator, .config = .{ .version = "test" }, .host = undefined, .started_at_ms = 0 };
    server.failure(&conn, .{ .string = "request-7" }, "daemon_version_mismatch", .protocol_mismatch, .{ .daemon_protocol = protocol_version, .idle = true });
    const frame = try sink.next();
    defer sink.queue.finish(frame);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame.bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("request-7", parsed.value.object.get("id").?.string);
    const rpc_error = parsed.value.object.get("error").?;
    try std.testing.expectEqual(@as(i64, -32000), rpc_error.object.get("code").?.integer);
    try std.testing.expectEqualStrings("daemon_version_mismatch", rpc_error.object.get("data").?.object.get("code").?.string);
    try std.testing.expectEqualStrings("守护进程协议版本不匹配", rpc_error.object.get("message").?.string);
    try std.testing.expect(rpc_error.object.get("data").?.object.get("idle").?.bool);
}

test "daemon invalid profile settings fail initialize like main yet keep status and stop" {
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_env.writeTempFile(&tmp, "client/.reirin/settings.json", "{\"providers\":{\"local\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"http://127.0.0.1:1/v1\",\"auth\":{\"type\":\"none\"},\"models\":[\"a\"]}}}");
    const daemon_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(daemon_home);
    const client_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "client");
    defer alloc.free(client_home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", daemon_home);
    var binding = io_mod.bindEnvironment(&environment);
    defer binding.deinit();
    var cfg = host_mod.defaultConfig();
    cfg.minimal_kernel = true;
    const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
    defer host.destroy();
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = host, .started_at_ms = 0 };
    defer server.seen_messages.deinit(alloc);
    defer server.subscribers.deinit(alloc);
    defer server.control_only.deinit(alloc);
    defer server.virtual_arenas.deinit(alloc);
    for ([_]bool{ true, false }, 0..) |meta, index| {
        var sink = FrameCapture.init(alloc);
        defer sink.deinit();
        var conn: host_mod.Connection = .{ .id = index + 500, .info = .{ .protocol = 0 }, .ctx = &sink, .send_fn = FrameCapture.send, .prepare_fn = FrameCapture.prepare, .close_fn = FrameCapture.close };
        defer server.disconnected(&conn);
        defer host.disconnected(&conn);
        const configure = try std.json.Stringify.valueAlloc(alloc, .{ .jsonrpc = "2.0", .id = 1, .method = "_reirin/connection/configure", .params = .{ .environment = .{ .HOME = client_home, .PWD = client_home } } }, .{});
        defer alloc.free(configure);
        server.dispatch(&conn, configure, null);
        sink.clear();
        server.dispatch(&conn, if (meta)
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"_meta\":{\"reirin\":{\"reirin_protocol\":1,\"client_kind\":\"acp\"}}}}"
        else
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}", null);
        {
            const frame = try sink.next();
            defer sink.queue.finish(frame);
            if (meta) {
                const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
                defer parsed.deinit();
                const rpc_error = parsed.value.object.get("error").?;
                try std.testing.expectEqual(@as(i64, -32000), rpc_error.object.get("code").?.integer);
                try std.testing.expectEqualStrings(messages.text(.en, .invalid_profile_settings), rpc_error.object.get("message").?.string);
                try std.testing.expectEqualStrings("invalid_params", rpc_error.object.get("data").?.object.get("code").?.string);
                try std.testing.expectEqualStrings("UnknownField", rpc_error.object.get("data").?.object.get("settings_error").?.string);
            } else {
                try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32603,\"message\":\"Failed to load startup state\"}}", frame.bytes);
            }
        }
        try std.testing.expectEqual(@as(u32, 0), conn.info.protocol);
        server.dispatch(&conn, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"_reirin/daemon/status\"}", null);
        {
            const frame = try sink.next();
            defer sink.queue.finish(frame);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings("test", parsed.value.object.get("result").?.object.get("version").?.string);
        }
        server.dispatch(&conn, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/new\",\"params\":{\"cwd\":\"/\",\"mcpServers\":[]}}", null);
        {
            const frame = try sink.next();
            defer sink.queue.finish(frame);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
            defer parsed.deinit();
            try std.testing.expectEqual(@as(i64, -32600), parsed.value.object.get("error").?.object.get("code").?.integer);
        }
        server.dispatch(&conn, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"_reirin/session/list\",\"params\":{}}", null);
        {
            const frame = try sink.next();
            defer sink.queue.finish(frame);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings("invalid_params", parsed.value.object.get("error").?.object.get("data").?.object.get("code").?.string);
        }
        try std.testing.expect(!server.stopping.load(.acquire));
        server.dispatch(&conn, "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"_reirin/daemon/stop\",\"params\":{\"force\":true}}", null);
        {
            const frame = try sink.next();
            defer sink.queue.finish(frame);
            try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":{}}", frame.bytes);
        }
        try std.testing.expect(server.stopping.load(.acquire));
        server.stopping.store(false, .release);
    }
}

test "daemon answers valid JSON that is not a request with main's canonical bytes" {
    const alloc = std.testing.allocator;
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = undefined, .started_at_ms = 0 };
    defer server.seen_messages.deinit(alloc);
    var sink = FrameCapture.init(alloc);
    defer sink.deinit();
    const canonical = "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Parse error\"}}";
    const lines = [_][]const u8{ "[1,2,3]", "42", "\"s\"", "null", "{\"jsonrpc\":\"2.0\",\"id\":5}", "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":5}", "{\"jsonrpc\":\"2.0\",\"id\":8,\"result\":{},\"error\":{}}", "[1]" };
    // Before initialize, and on an initialized plain ACP connection.
    for ([_]u32{ 0, protocol_version }, 0..) |protocol, index| {
        var conn: host_mod.Connection = .{ .id = index + 600, .info = .{ .protocol = protocol }, .ctx = &sink, .send_fn = FrameCapture.send, .prepare_fn = FrameCapture.prepare, .close_fn = FrameCapture.close };
        for (lines) |line| {
            server.dispatch(&conn, line, null);
            const frame = try sink.next();
            defer sink.queue.finish(frame);
            try std.testing.expectEqualStrings(canonical, frame.bytes);
        }
    }
    // A genuine response before initialize has no request to answer.
    var fresh: host_mod.Connection = .{ .id = 602, .info = .{ .protocol = 0 }, .ctx = &sink, .send_fn = FrameCapture.send, .prepare_fn = FrameCapture.prepare, .close_fn = FrameCapture.close };
    server.dispatch(&fresh, "{\"jsonrpc\":\"2.0\",\"id\":6,\"result\":{}}", null);
    try std.testing.expectError(error.MissingOutput, sink.next());
    // Negotiated reirin clients keep their structured invalid JSON error.
    var negotiated: host_mod.Connection = .{ .id = 603, .info = .{ .protocol = protocol_version, .reirin = true }, .ctx = &sink, .send_fn = FrameCapture.send, .prepare_fn = FrameCapture.prepare, .close_fn = FrameCapture.close };
    server.dispatch(&negotiated, "[1]", null);
    const frame = try sink.next();
    defer sink.queue.finish(frame);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("invalid_params", parsed.value.object.get("error").?.object.get("data").?.object.get("code").?.string);
}

test "daemon frame buffer frees capacity above 64 KiB after dispatch" {
    var framer = LineFramer.init(std.testing.allocator);
    defer framer.deinit();
    try framer.append("small");
    framer.clear();
    const small_capacity = framer.bytes.capacity;
    try std.testing.expect(small_capacity > 0);
    const medium = try std.testing.allocator.alloc(u8, 128 * 1024);
    defer std.testing.allocator.free(medium);
    @memset(medium, 'm');
    try framer.append(medium);
    framer.clear();
    try std.testing.expectEqual(@as(usize, 0), framer.bytes.capacity);
    try std.testing.expectEqual(@as(usize, 0), framer.bytes.items.len);
    const large = try std.testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer std.testing.allocator.free(large);
    @memset(large, 'x');
    try framer.append(large);
    framer.clear();
    try std.testing.expectEqual(@as(usize, 0), framer.bytes.capacity);
    try std.testing.expectEqual(@as(usize, 0), framer.bytes.items.len);
}

test "daemon accept exhaustion backs off instead of ending the server" {
    for ([_]anyerror{ error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources }) |err| {
        try std.testing.expectEqual(AcceptFailure.exhausted, acceptFailure(err));
    }
    for ([_]anyerror{ error.WouldBlock, error.PermissionDenied, error.ConnectionAborted, error.BrokenPipe }) |err| {
        try std.testing.expectEqual(AcceptFailure.retry, acceptFailure(err));
    }
    try std.testing.expectEqual(AcceptFailure.fatal, acceptFailure(error.SocketNotListening));
}

const ListenerFixture = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    environment: std.process.Environ.Map,
    binding: io_mod.EnvironmentScope,
    runtime_address: []u8,
    listener: endpoint.Listener,

    fn init(self: *ListenerFixture, alloc: std.mem.Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        self.environment = std.process.Environ.Map.init(alloc);
        errdefer self.environment.deinit();
        try self.environment.put("HOME", self.home);
        self.binding = io_mod.bindEnvironment(&self.environment);
        errdefer self.binding.deinit();
        self.runtime_address = try endpoint.path(alloc);
        errdefer alloc.free(self.runtime_address);
        self.listener = try endpoint.Listener.init(alloc);
    }
    fn deinit(self: *ListenerFixture, alloc: std.mem.Allocator) void {
        self.listener.close();
        std.Io.Dir.cwd().deleteTree(std.testing.io, std.fs.path.dirname(self.runtime_address).?) catch {};
        alloc.free(self.runtime_address);
        self.binding.deinit();
        self.environment.deinit();
        alloc.free(self.home);
        self.tmp.cleanup();
    }
};

test "daemon above the connection cap answers daemon_busy and closes without blocking" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon socket fixtures require Linux or macOS");
    const alloc = std.testing.allocator;
    var fixture: ListenerFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = undefined, .started_at_ms = 0 };
    defer server.connections.deinit(alloc);
    // Live entries only need an unfinished flag to count against the cap.
    var occupied: LocalConnection = undefined;
    occupied.finished = .init(false);
    try server.connections.appendNTimes(alloc, &occupied, max_local_connections);
    var client = try endpoint.connect(alloc);
    defer client.close();
    // A connected Unix peer is ready at once; it never reads, yet the accept
    // loop is not held by it.
    try server.acceptNext(&fixture.listener);
    try std.testing.expectEqual(@as(u64, 1), server.next_id);
    try std.testing.expectEqual(@as(usize, max_local_connections), server.connections.items.len);
    const line = try readFramingTestLine(alloc, &client);
    defer alloc.free(line);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("id").? == .null);
    const rpc_error = parsed.value.object.get("error").?;
    try std.testing.expectEqual(@as(i64, -32000), rpc_error.object.get("code").?.integer);
    try std.testing.expectEqualStrings(messages.text(.en, .too_many_connections), rpc_error.object.get("message").?.string);
    try std.testing.expectEqualStrings("daemon_busy", rpc_error.object.get("data").?.object.get("code").?.string);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try client.read(&byte));
}

test "daemon accept descriptor exhaustion keeps the server accepting" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon socket fixtures require Linux or macOS");
    const alloc = std.testing.allocator;
    var fixture: ListenerFixture = undefined;
    try fixture.init(alloc);
    defer fixture.deinit(alloc);
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = undefined, .started_at_ms = 0 };
    var client = try endpoint.connect(alloc);
    defer client.close();
    // Cap descriptors at the lowest free one, so accept fails with EMFILE.
    const probe = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (probe < 0) return error.ProbeFailed;
    _ = std.c.close(probe);
    var original: std.c.rlimit = undefined;
    if (std.c.getrlimit(.NOFILE, &original) != 0) return error.RlimitUnavailable;
    var lowered = original;
    lowered.cur = @intCast(probe);
    if (std.c.setrlimit(.NOFILE, &lowered) != 0) return error.RlimitUnavailable;
    const result = server.acceptNext(&fixture.listener);
    if (std.c.setrlimit(.NOFILE, &original) != 0) return error.RlimitUnavailable;
    try result;
    try std.testing.expectEqual(@as(u64, 1), server.next_id);
    try std.testing.expect(server.resource_warning_ms != null);
    // Linux keeps the refused peer queued; Darwin drops it, so a new client
    // proves the server still accepts once descriptors free up.
    var late_client: ?endpoint.Stream = if (builtin.os.tag == .macos) try endpoint.connect(alloc) else null;
    defer if (late_client) |*stream| stream.close();
    var accepted = while (true) {
        break fixture.listener.accept() catch |err| switch (@as(anyerror, err)) {
            error.WouldBlock => continue,
            else => return err,
        };
    };
    accepted.close();
}

test "daemon termination signal stops the accept loop and restores handlers" {
    if (comptime builtin.os.tag == .windows) return test_tier.skip(.platform_unsupported, "POSIX signals");
    var server: Server = .{ .alloc = std.testing.allocator, .config = .{ .version = "test" }, .host = undefined, .started_at_ms = 0 };
    defer termination_signal.store(0, .release);
    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, null, &before);
    {
        const handlers = TerminationHandlers.install();
        defer handlers.restore();
        try std.testing.expect(server.serving());
        _ = std.c.raise(std.posix.SIG.TERM);
        try std.testing.expectEqual(@as(u32, @intFromEnum(std.posix.SIG.TERM)), termination_signal.load(.acquire));
        try std.testing.expect(!server.serving());
    }
    var after: std.posix.Sigaction = undefined;
    std.posix.sigaction(std.posix.SIG.TERM, null, &after);
    try std.testing.expectEqual(before.handler.handler, after.handler.handler);
}

fn machineName(alloc: std.mem.Allocator) ![]u8 {
    if (comptime builtin.os.tag == .windows) {
        const Native = struct {
            extern "kernel32" fn GetComputerNameW(buffer: [*]u16, length: *u32) callconv(.winapi) std.os.windows.BOOL;
        };
        var buffer: [256]u16 = undefined;
        var length: u32 = buffer.len;
        if (!Native.GetComputerNameW(&buffer, &length).toBool()) return error.HostnameUnavailable;
        return std.unicode.utf16LeToUtf8Alloc(alloc, buffer[0..length]);
    }
    var buffer: [256]u8 = @splat(0);
    if (std.c.gethostname(&buffer, buffer.len) != 0) return error.HostnameUnavailable;
    const length = std.mem.findScalar(u8, &buffer, 0) orelse return error.HostnameTooLong;
    return alloc.dupe(u8, buffer[0..length]);
}

test "daemon empty success result is a JSON object rather than tuple array" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try std.json.Stringify.value(empty_object, .{}, &out.writer);
    try std.testing.expectEqualStrings("{}", out.written());
}

fn writePlainInitializeReply(writer: *std.Io.Writer, id: std.json.Value, params: std.json.Value) !void {
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, writer);
    try writer.writeAll(",\"result\":");
    try host_mod.Host.writeInitializeResponse(writer, params);
    try writer.writeByte('}');
}

test "daemon plain ACP initialize preserves the canonical legacy response bytes" {
    const alloc = std.testing.allocator;
    const params = try std.json.parseFromSlice(std.json.Value, alloc, "{\"protocolVersion\":1,\"clientCapabilities\":{}}", .{});
    defer params.deinit();
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writePlainInitializeReply(&out.writer, .{ .integer = 7 }, params.value);
    var version: std.Io.Writer.Allocating = .init(alloc);
    defer version.deinit();
    try std.json.Stringify.value(@import("build_options").version, .{}, &version.writer);
    const expected = try std.mem.concat(alloc, u8, &.{
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true,\"promptCapabilities\":{\"image\":true,\"audio\":false,\"embeddedContext\":true},\"mcpCapabilities\":{\"http\":true,\"sse\":true},\"sessionCapabilities\":{\"list\":{},\"resume\":{},\"close\":{}}},\"agentInfo\":{\"name\":\"reirin\",\"title\":\"reirin\",\"version\":",
        version.written(),
        "},\"authMethods\":[]}}",
    });
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, out.written());
    try std.testing.expect(std.mem.find(u8, out.written(), "daemon_pid") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "_meta") == null);
}

test "daemon plain ACP parse error preserves canonical bytes and consumes configure admission" {
    var sink = FrameCapture.init(std.testing.allocator);
    defer sink.deinit();
    var conn: host_mod.Connection = .{ .id = 8, .info = .{ .protocol = 0 }, .ctx = &sink, .send_fn = FrameCapture.send, .prepare_fn = FrameCapture.prepare, .close_fn = FrameCapture.close };
    var server: Server = .{ .alloc = std.testing.allocator, .config = .{ .version = "test" }, .host = undefined, .started_at_ms = 0 };
    defer server.seen_messages.deinit(std.testing.allocator);
    server.dispatch(&conn, "not JSON", null);
    {
        const rejected = try sink.next();
        defer sink.queue.finish(rejected);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}", rejected.bytes);
    }
    sink.clear();
    server.dispatch(&conn, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"_reirin/connection/configure\",\"params\":{\"environment\":{}}}", null);
    const frame = try sink.next();
    defer sink.queue.finish(frame);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame.bytes, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, -32602), parsed.value.object.get("error").?.object.get("code").?.integer);
    try std.testing.expectEqualStrings("invalid_params", parsed.value.object.get("error").?.object.get("data").?.object.get("code").?.string);
    try std.testing.expectEqual(@as(u32, 0), conn.info.protocol);
}

test "daemon configure admission accepts plain ACP initialize and rejects every later preamble" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var binding = io_mod.bindEnvironment(&environment);
    defer binding.deinit();
    // This exercises transport ordering without starting a provider runtime.
    var cfg = host_mod.defaultConfig();
    cfg.minimal_kernel = true;
    const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
    defer host.destroy();
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = host, .started_at_ms = 0 };
    defer server.seen_messages.deinit(alloc);
    defer server.subscribers.deinit(alloc);
    defer server.control_only.deinit(alloc);
    defer server.virtual_arenas.deinit(alloc);
    const configure = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"_reirin/connection/configure\",\"params\":{\"environment\":{}}}";
    const initialize = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{}}}";
    const valid_params = try std.json.parseFromSlice(std.json.Value, alloc, "{\"environment\":{}}", .{});
    defer valid_params.deinit();
    const prefixes = [_][]const u8{
        configure,
        initialize,
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
        "not JSON",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"_reirin/connection/configure\",\"params\":{\"environment\":{\"BAD=KEY\":\"x\"}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"_reirin/connection/configure\",\"params\":{\"environment\":{}}}",
    };
    for (0..prefixes.len + 1) |index| {
        var sink = FrameCapture.init(alloc);
        defer sink.deinit();
        var conn: host_mod.Connection = .{ .id = index + 100, .info = .{ .protocol = 0 }, .ctx = &sink, .send_fn = FrameCapture.send, .prepare_fn = FrameCapture.prepare, .close_fn = FrameCapture.close };
        defer server.disconnected(&conn);
        defer host.disconnected(&conn);
        if (index == 0) {
            server.dispatch(&conn, configure, null);
            const configured_frame = try sink.next();
            defer sink.queue.finish(configured_frame);
            var configured = try std.json.parseFromSlice(std.json.Value, alloc, configured_frame.bytes, .{});
            defer configured.deinit();
            try std.testing.expect(configured.value.object.get("result").? == .object);
            try std.testing.expectEqual(@as(u32, 0), conn.info.protocol);
            try std.testing.expect(conn.initialize_params == null);
            server.dispatch(&conn, initialize, null);
            const initialized_frame = try sink.next();
            defer sink.queue.finish(initialized_frame);
            var initialized = try std.json.parseFromSlice(std.json.Value, alloc, initialized_frame.bytes, .{});
            defer initialized.deinit();
            try std.testing.expectEqual(@as(u32, 1), conn.info.protocol);
            try std.testing.expect(!conn.info.reirin);
            try std.testing.expect(initialized.value.object.get("result").?.object.get("_meta") == null);
        } else {
            server.dispatch(&conn, prefixes[index - 1], null);
            sink.clear();
            // Invoke the same production handler directly after initialize:
            // there is deliberately no relay service in this isolated test.
            server.configureConnection(&conn, .{ .integer = 4 }, valid_params.value, try server.beginMessage(conn.id));
            const rejected_frame = try sink.next();
            defer sink.queue.finish(rejected_frame);
            var rejected = try std.json.parseFromSlice(std.json.Value, alloc, rejected_frame.bytes, .{});
            defer rejected.deinit();
            try std.testing.expectEqual(@as(i64, -32602), rejected.value.object.get("error").?.object.get("code").?.integer);
        }
    }
}

test "daemon initialize isolates connection home cwd locale motion and telemetry consent" {
    const alloc = std.testing.allocator;
    const test_env = @import("../shared/test_env.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try test_env.writeTempFile(&tmp, ".reirin/settings.json", "{\"language\":\"zh\",\"animations\":\"off\",\"telemetry\":{\"enabled\":false}}");
    try tmp.dir.createDirPath(std.testing.io, "client/workspace");
    const daemon_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(daemon_home);
    const client_home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "client");
    defer alloc.free(client_home);
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "client/workspace");
    defer alloc.free(workspace);
    var profile: std.Io.Writer.Allocating = .init(alloc);
    defer profile.deinit();
    try profile.writer.writeAll("{\"language\":\"zh\",\"animations\":\"subtle\",\"telemetry\":{\"enabled\":false},\"workspaces\":{");
    try @import("../shared/jsonrpc.zig").writeJsonStr(workspace, &profile.writer);
    try profile.writer.writeAll(":{\"language\":\"auto\",\"animations\":\"full\"}}}");
    try test_env.writeTempFile(&tmp, "client/.reirin/settings.json", profile.written());
    var daemon_environment: std.process.Environ.Map = .init(alloc);
    defer daemon_environment.deinit();
    try daemon_environment.put("HOME", daemon_home);
    try daemon_environment.put("LANG", "zh_CN.UTF-8");
    var binding = io_mod.bindEnvironment(&daemon_environment);
    defer binding.deinit();
    const previous_consent = telemetry.settings();
    defer telemetry.configure(previous_consent);
    telemetry.configure(.{ .enabled = true, .content = false });
    var cfg = host_mod.defaultConfig();
    cfg.minimal_kernel = true;
    const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
    defer host.destroy();
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = host, .started_at_ms = 0 };
    defer server.seen_messages.deinit(alloc);
    defer server.subscribers.deinit(alloc);
    defer server.control_only.deinit(alloc);
    defer server.virtual_arenas.deinit(alloc);
    const cases = [_]struct {
        home: bool = true,
        cwd: ?[]const u8 = null,
        pin: ?[]const u8 = null,
        lang: ?[]const u8 = null,
        plain: bool = false,
        expected_language: []const u8 = "auto",
        expected_locale: []const u8 = "en",
        expected_motion: []const u8 = "full",
    }{
        .{ .cwd = client_home, .pin = "ja", .lang = "en_US.UTF-8", .expected_language = "zh", .expected_locale = "ja", .expected_motion = "subtle" },
        .{ .cwd = workspace, .lang = "ja_JP.UTF-8", .expected_locale = "ja" },
        .{ .cwd = workspace },
        .{ .cwd = client_home, .lang = "en_US.UTF-8", .expected_language = "zh", .expected_locale = "zh", .expected_motion = "subtle" },
        .{ .home = false },
        .{ .cwd = workspace, .lang = "ja_JP.UTF-8", .plain = true, .expected_locale = "ja" },
    };
    for (cases, 0..) |case, index| {
        var sink = FrameCapture.init(alloc);
        defer sink.deinit();
        var conn: host_mod.Connection = .{ .id = index + 200, .info = .{ .protocol = 0 }, .ctx = &sink, .send_fn = FrameCapture.send, .prepare_fn = FrameCapture.prepare, .close_fn = FrameCapture.close };
        defer server.disconnected(&conn);
        defer host.disconnected(&conn);
        var environment: std.json.ObjectMap = .empty;
        defer environment.deinit(alloc);
        if (case.home) try environment.put(alloc, "HOME", .{ .string = client_home });
        if (case.cwd) |cwd| try environment.put(alloc, "PWD", .{ .string = cwd });
        if (case.lang) |lang| try environment.put(alloc, "LANG", .{ .string = lang });
        var configure: std.Io.Writer.Allocating = .init(alloc);
        defer configure.deinit();
        try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = 1, .method = "_reirin/connection/configure", .params = .{ .locale = case.pin, .environment = std.json.Value{ .object = environment } } }, .{ .emit_null_optional_fields = false }, &configure.writer);
        server.dispatch(&conn, configure.written(), null);
        {
            const configured = try sink.next();
            defer sink.queue.finish(configured);
            try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", configured.bytes);
        }
        const initialize = if (case.plain)
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}"
        else
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"_meta\":{\"reirin\":{}}}}";
        server.dispatch(&conn, initialize, null);
        const initialized = try sink.next();
        defer sink.queue.finish(initialized);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, initialized.bytes, .{});
        defer parsed.deinit();
        const result = parsed.value.object.get("result") orelse return error.MissingInitializeResult;
        try std.testing.expectEqualStrings(case.expected_locale, conn.info.locale.?);
        if (case.plain) {
            try std.testing.expect(result.object.get("_meta") == null);
        } else {
            const meta = result.object.get("_meta").?.object.get("reirin").?;
            try std.testing.expectEqualStrings(case.expected_locale, meta.object.get("locale").?.string);
            const preferences = meta.object.get("profile").?;
            try std.testing.expectEqualStrings(case.expected_language, preferences.object.get("language").?.string);
            try std.testing.expectEqualStrings(case.expected_motion, preferences.object.get("animations").?.string);
        }
        try std.testing.expect(telemetry.settings().enabled);
        try std.testing.expect(!telemetry.settings().content);
        try std.testing.expectEqualStrings("zh_CN.UTF-8", io_mod.getenv("LANG").?);
        try std.testing.expectEqualStrings(daemon_home, io_mod.environMap().?.get("HOME").?);
    }
}

test "daemon profile language relocalizes attached status and settings without changing pinned locales" {
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var cfg = host_mod.defaultConfig();
    cfg.home_override = home.home;
    const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
    defer host.destroy();
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = host, .started_at_ms = 0 };
    defer server.seen_messages.deinit(alloc);
    defer server.subscribers.deinit(alloc);
    defer server.control_only.deinit(alloc);
    defer server.virtual_arenas.deinit(alloc);
    host.registry.setDaemonEvents(&server, Server.daemonEvent);

    const Peer = struct {
        capture: FrameCapture,
        conn: host_mod.Connection,

        fn connect(peer: *@This(), owner: *Server, id: u64, lang: []const u8, pin: ?[]const u8, kind: []const u8, paths: *const @import("../shared/test_env.zig").LeaseHome) !void {
            peer.* = .{
                .capture = FrameCapture.init(owner.alloc),
                .conn = .{ .id = id, .info = .{ .protocol = 0 }, .ctx = &peer.capture, .send_fn = FrameCapture.send, .prepare_fn = FrameCapture.prepare, .close_fn = FrameCapture.close },
            };
            errdefer peer.deinit(owner);
            var arena = std.heap.ArenaAllocator.init(owner.alloc);
            defer arena.deinit();
            _ = try peer.call(owner, arena.allocator(), "_reirin/connection/configure", .{ .locale = pin, .environment = .{ .HOME = paths.home, .PWD = paths.root, .LANG = lang } });
            _ = try peer.call(owner, arena.allocator(), "initialize", .{ .protocolVersion = 1, ._meta = .{ .reirin = .{ .reirin_protocol = 1, .client_kind = kind } } });
            _ = try peer.call(owner, arena.allocator(), "_reirin/daemon/subscribe", .{});
        }

        fn deinit(peer: *@This(), owner: *Server) void {
            owner.disconnected(&peer.conn);
            owner.host.disconnected(&peer.conn);
            peer.capture.deinit();
        }

        fn call(peer: *@This(), owner: *Server, arena: std.mem.Allocator, method: []const u8, params: anytype) !std.json.Value {
            const line = try std.json.Stringify.valueAlloc(owner.alloc, .{ .jsonrpc = "2.0", .id = 1, .method = method, .params = params }, .{});
            defer owner.alloc.free(line);
            owner.dispatch(&peer.conn, line, null);
            while (peer.capture.queue.tryNext()) |frame| {
                defer peer.capture.queue.finish(frame);
                const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, frame.bytes, .{ .allocate = .alloc_always });
                if (integer(field(value, "id")) != 1) continue;
                if (field(value, "result")) |result| return result;
                std.debug.print("{s}: {s}\n", .{ method, frame.bytes });
                return error.RpcFailed;
            }
            return error.MissingOutput;
        }

        fn expectLanguageRow(rows: std.json.Value, label: []const u8) !void {
            for (rows.array.items) |row| {
                if (std.mem.eql(u8, string(field(row, "id")) orelse "", "language")) {
                    return std.testing.expectEqualStrings(label, string(field(row, "label")).?);
                }
            }
            return error.MissingLanguageRow;
        }
    };
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var desktop: Peer = undefined;
    try desktop.connect(&server, 251, "en_US.UTF-8", null, "desktop", &home);
    defer desktop.deinit(&server);
    var pinned: Peer = undefined;
    try pinned.connect(&server, 252, "en_US.UTF-8", "en", "tui", &home);
    defer pinned.deinit(&server);
    var terminal: Peer = undefined;
    try terminal.connect(&server, 253, "ja_JP.UTF-8", null, "tui", &home);
    defer terminal.deinit(&server);
    const initial = try desktop.call(&server, arena, "_reirin/settings/get", .{ .scope = "profile", .workspace_root = home.root });
    try Peer.expectLanguageRow(field(initial, "rows").?, "Language");
    const initial_terminal = try terminal.call(&server, arena, "_reirin/settings/get", .{ .scope = "profile", .workspace_root = home.root });
    try Peer.expectLanguageRow(field(initial_terminal, "rows").?, "言語");
    const created = try desktop.call(&server, arena, "_reirin/session/create", .{ .workspace_root = home.root });
    const id = string(field(field(created, "session").?, "session_id")).?;
    const attached = try desktop.call(&server, arena, "_reirin/session/attach", .{ .session_id = id });
    const status = field(field(attached, "snapshot").?, "status").?;
    try std.testing.expectEqualStrings("idle", string(field(status, "label")).?);
    _ = try pinned.call(&server, arena, "_reirin/session/attach", .{ .session_id = id });
    _ = try terminal.call(&server, arena, "_reirin/session/attach", .{ .session_id = id });

    _ = try pinned.call(&server, arena, "_reirin/command/execute", .{ .session_id = id, .line = "/settings language zh" });
    var localized_status = false;
    while (desktop.capture.queue.tryNext()) |frame| {
        defer desktop.capture.queue.finish(frame);
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, frame.bytes, .{});
        const params = field(value, "params") orelse continue;
        if (std.mem.eql(u8, string(field(params, "type")) orelse "", "status")) {
            localized_status = std.mem.eql(u8, string(field(field(params, "status").?, "label")).?, "空闲");
        }
    }
    const translated = try desktop.call(&server, arena, "_reirin/settings/get", .{ .scope = "profile", .workspace_root = home.root });
    try Peer.expectLanguageRow(field(translated, "rows").?, "语言");
    try std.testing.expect(localized_status);
    const translated_terminal = try terminal.call(&server, arena, "_reirin/settings/get", .{ .scope = "profile", .workspace_root = home.root });
    try Peer.expectLanguageRow(field(translated_terminal, "rows").?, "语言");
    const explicit = try pinned.call(&server, arena, "_reirin/settings/get", .{ .scope = "profile", .workspace_root = home.root });
    try Peer.expectLanguageRow(field(explicit, "rows").?, "Language");

    _ = try desktop.call(&server, arena, "_reirin/settings/set", .{ .scope = "profile", .workspace_root = home.root, .id = "language", .value = "auto" });
    // An unpinned peer follows its own OS locale as soon as the profile returns to auto.
    const automatic = try terminal.call(&server, arena, "_reirin/settings/get", .{ .scope = "profile", .workspace_root = home.root });
    try Peer.expectLanguageRow(field(automatic, "rows").?, "言語");
}

test "daemon native unsafe profile initializes creates and attaches before local commands" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "requires POSIX profile symlinks");
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.environ.put("PWD", home.root);
    try home.tmp.dir.createDir(std.testing.io, "rejected-profile", io_mod.private_dir_permissions);
    try home.tmp.dir.symLink(std.testing.io, "rejected-profile", ".reirin", .{ .is_directory = true });
    // Production defaults: no minimal kernel, host provider, or managed auth.
    const host = try host_mod.Host.create(alloc, .{});
    defer host.destroy();
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = host, .started_at_ms = 0 };
    try server.startServices();
    defer server.seen_messages.deinit(alloc);
    defer server.subscribers.deinit(alloc);
    defer server.control_only.deinit(alloc);
    defer {
        var arenas = server.virtual_arenas.valueIterator();
        while (arenas.next()) |arena| {
            arena.*.deinit();
            alloc.destroy(arena.*);
        }
        server.virtual_arenas.deinit(alloc);
    }
    try std.testing.expectEqual(DaemonSnapshot.Unavailable.durable_path_unsafe, server.autostart_unavailable.?);
    try std.testing.expect(!server.autostart_enabled.load(.acquire));
    var capture = FrameCapture.init(alloc);
    defer capture.deinit();
    var connection: host_mod.Connection = .{ .id = 91, .info = .{ .protocol = 0 }, .ctx = &capture, .send_fn = FrameCapture.send, .prepare_fn = FrameCapture.prepare, .close_fn = FrameCapture.close };
    defer host.disconnected(&connection);
    defer server.disconnected(&connection);
    const Rpc = struct {
        fn call(owner: *Server, conn: *host_mod.Connection, sink: *FrameCapture, id: i64, method: []const u8, params: anytype) !std.json.Parsed(std.json.Value) {
            const line = try std.json.Stringify.valueAlloc(owner.alloc, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }, .{});
            defer owner.alloc.free(line);
            owner.dispatch(conn, line, null);
            while (sink.queue.tryNext()) |frame| {
                defer sink.queue.finish(frame);
                var parsed = try std.json.parseFromSlice(std.json.Value, owner.alloc, frame.bytes, .{ .allocate = .alloc_always });
                if (integer(field(parsed.value, "id")) == id) return parsed;
                parsed.deinit();
            }
            return error.MissingOutput;
        }
    };
    var configured = try Rpc.call(&server, &connection, &capture, -1, "_reirin/connection/configure", .{ .environment = .{ .HOME = home.home, .PWD = home.root } });
    defer configured.deinit();
    try std.testing.expect(configured.value.object.get("result") != null);
    var initialized = try Rpc.call(&server, &connection, &capture, 0, "initialize", .{ .protocolVersion = 1, ._meta = .{ .reirin = .{ .reirin_protocol = 1, .client_kind = "tui" } } });
    defer initialized.deinit();
    try std.testing.expect(initialized.value.object.get("result") != null);
    try std.testing.expect(connection.info.reirin);
    var created = try Rpc.call(&server, &connection, &capture, 1, "_reirin/session/create", .{ .workspace_root = home.root });
    defer created.deinit();
    const id = created.value.object.get("result").?.object.get("session").?.object.get("session_id").?.string;
    const session = host.registry.get(id).?;
    try std.testing.expect(session.state().?.store == null);
    try std.testing.expect(session.state().?.writable == null);
    var attached = try Rpc.call(&server, &connection, &capture, 2, "_reirin/session/attach", .{ .session_id = id });
    defer attached.deinit();
    try std.testing.expectEqualStrings(id, attached.value.object.get("result").?.object.get("snapshot").?.object.get("session").?.object.get("session_id").?.string);
    var status = try Rpc.call(&server, &connection, &capture, 3, "_reirin/command/execute", .{ .session_id = id, .line = "/status" });
    defer status.deinit();
    try std.testing.expect(status.value.object.get("result") != null);
    var usage = try Rpc.call(&server, &connection, &capture, 4, "_reirin/usage/get", .{ .session_id = id, .scope = "days_30" });
    defer usage.deinit();
    try std.testing.expect(usage.value.object.get("error") != null);
    var daemon_status = try Rpc.call(&server, &connection, &capture, 5, "_reirin/daemon/status", .{});
    defer daemon_status.deinit();
    const daemon_state = daemon_status.value.object.get("result").?;
    try std.testing.expectEqualStrings("durable_path_unsafe", field(daemon_state, "autostart_unavailable").?.string);
    try std.testing.expectEqual(.sym_link, (try home.tmp.dir.statFile(std.testing.io, ".reirin", .{ .follow_symlinks = false })).kind);
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.access(std.testing.io, "rejected-profile/sessions", .{}));
}

test "daemon run retains local startup and clean idle retirement with an unsafe profile" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "requires POSIX profile symlinks");
    const fixture = std.c.getenv("REIRIN_TEST_PRODUCT_EXE") orelse return test_tier.skip(.missing_fixture, "full tier supplies the native product executable");
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try home.tmp.dir.createDir(std.testing.io, "rejected-profile", io_mod.private_dir_permissions);
    try @import("../shared/test_env.zig").writeTempFile(&home.tmp, "rejected-profile/test.json", "{\"daemon_idle_ms\":100}");
    try home.tmp.dir.symLink(std.testing.io, "rejected-profile", ".reirin", .{ .is_directory = true });
    const address = try endpoint.path(alloc);
    defer alloc.free(address);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, std.fs.path.dirname(address).?) catch {};
    const result = try std.process.run(alloc, std.testing.io, .{
        .argv = &.{ std.mem.span(fixture), "daemon", "run" },
        .cwd = .{ .path = home.root },
        .environ_map = &home.environ,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    defer alloc.free(result.stdout);
    defer alloc.free(result.stderr);
    try std.testing.expectEqualStrings("", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
    switch (result.term) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 0), code),
        else => return error.DaemonDidNotExitCleanly,
    }
    try std.testing.expectEqual(.sym_link, (try home.tmp.dir.statFile(std.testing.io, ".reirin", .{ .follow_symlinks = false })).kind);
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.access(std.testing.io, "rejected-profile/settings.json", .{}));
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.access(std.testing.io, "rejected-profile/daemon", .{}));
}

test "daemon optional startup propagates OOM and unrelated profile failures" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const host = try host_mod.Host.create(alloc, .{});
    defer host.destroy();
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    var server: Server = .{ .alloc = failing.allocator(), .config = .{ .version = "test" }, .host = host, .started_at_ms = 0 };
    try std.testing.expectError(error.OutOfMemory, server.startServices());
    server.alloc = alloc;
    var store = try @import("../config/settings_store.zig").Store.initFromHome(alloc, home.home, .writable);
    defer store.deinit(alloc);
    try io_mod.durableReplaceVerified(alloc, &store.durable_home.?, "settings.json", "{\"daemon_autostart\":\"invalid\"}");
    try std.testing.expectError(error.InvalidSettingsFormat, server.startServices());
    try std.testing.expect(server.autostart_unavailable == null);
}

test "daemon startup and runtime metadata leave an unused profile unchanged" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon runtime requires Linux or macOS");
    const alloc = std.testing.allocator;
    var home: @import("../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var cfg = host_mod.defaultConfig();
    cfg.minimal_kernel = true;
    const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
    defer host.destroy();
    const address = try endpoint.path(alloc);
    defer alloc.free(address);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, std.fs.path.dirname(address).?) catch {};
    var listener = try endpoint.Listener.init(alloc);
    defer listener.close();
    const metadata_path = try identityPath(alloc, listener.endpoint_path);
    defer alloc.free(metadata_path);
    try writeIdentity(alloc, metadata_path, "test", listener.endpoint_path, 123);
    const encoded = try @import("../shared/test_env.zig").readAbsoluteFile(alloc, metadata_path, 4096);
    defer alloc.free(encoded);
    const metadata = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
    defer metadata.deinit();
    try std.testing.expectEqualStrings(listener.endpoint_path, metadata.value.object.get("endpoint").?.string);
    try std.testing.expectEqual(@as(i64, processId()), metadata.value.object.get("pid").?.integer);
    try std.testing.expectEqual(@as(i64, 123), metadata.value.object.get("started_at_ms").?.integer);
    try std.testing.expectError(error.FileNotFound, home.tmp.dir.access(std.testing.io, ".reirin", .{}));
}

fn readFramingTestLine(alloc: std.mem.Allocator, stream: *endpoint.Stream) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(alloc);
    var byte: [1]u8 = undefined;
    while (true) {
        if (try stream.read(&byte) == 0) return error.EndOfStream;
        if (byte[0] == '\n') return bytes.toOwnedSlice(alloc);
        if (bytes.items.len >= 4096) return error.UnexpectedFrame;
        try bytes.append(alloc, byte[0]);
    }
}

fn writeFramingTestFrame(alloc: std.mem.Allocator, stream: *endpoint.Stream, total: usize, method: []const u8) !void {
    const prefix = try std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"{s}\",\"padding\":\"", .{method});
    defer alloc.free(prefix);
    const suffix = "\"}\n";
    const frame = try alloc.alloc(u8, total + 1);
    defer alloc.free(frame);
    @memcpy(frame[0..prefix.len], prefix);
    @memset(frame[prefix.len .. frame.len - suffix.len], 'x');
    @memcpy(frame[frame.len - suffix.len ..], suffix);
    try stream.writeAll(frame);
}

test "daemon real socket drains 9 MiB before initialize and switches from ACP 8 MiB to negotiated 16 MiB" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon socket fixtures require Linux or macOS");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var binding = io_mod.bindEnvironment(&environment);
    defer binding.deinit();
    var cfg = host_mod.defaultConfig();
    cfg.minimal_kernel = true;
    const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
    defer host.destroy();
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = host, .started_at_ms = 0 };
    defer server.seen_messages.deinit(alloc);
    defer server.subscribers.deinit(alloc);
    defer server.control_only.deinit(alloc);
    defer server.virtual_arenas.deinit(alloc);
    const runtime_address = try endpoint.path(alloc);
    defer alloc.free(runtime_address);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, std.fs.path.dirname(runtime_address).?) catch {};
    var listener = try endpoint.Listener.init(alloc);
    defer listener.close();
    for ([_]bool{ false, true }, 0..) |negotiated, index| {
        var client = try endpoint.connect(alloc);
        defer client.close();
        const accepted = while (true) {
            break listener.accept() catch |err| switch (@as(anyerror, err)) {
                error.WouldBlock => continue,
                else => return err,
            };
        };
        var local: LocalConnection = .{
            .server = &server,
            .stream = accepted,
            .arena = std.heap.ArenaAllocator.init(alloc),
            .outbound = .init(alloc, outbound_fifo.default_max_bytes),
            .connection = .{ .id = index + 200, .frame_limit = acp_max_line_bytes, .info = .{ .protocol = 0 }, .ctx = undefined, .send_fn = LocalConnection.send, .prepare_fn = LocalConnection.prepare, .close_fn = LocalConnection.close },
        };
        local.connection.ctx = &local;
        defer local.outbound.deinit();
        defer local.arena.deinit();
        defer local.closeStream();
        try local.startWriter();
        defer {
            local.abort();
            if (local.writer_thread) |writer| writer.join();
        }
        if (negotiated) {
            // Negotiate synchronously under the fixture's HOME binding before
            // the transport worker starts; no real-user profile is observed.
            server.dispatch(&local.connection, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"_meta\":{\"reirin\":{\"reirin_protocol\":1,\"client_kind\":\"desktop\",\"locale\":\"en\"}}}}", &local);
            const initialized = try readFramingTestLine(alloc, &client);
            defer alloc.free(initialized);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, initialized, .{});
            defer parsed.deinit();
            try std.testing.expect(parsed.value.object.get("result") != null);
            try std.testing.expect(local.connection.info.reirin);
        }
        const thread = try std.Thread.spawn(.{}, LocalConnection.run, .{&local});
        defer {
            local.abort();
            thread.join();
        }
        if (!negotiated) {
            try writeFramingTestFrame(alloc, &client, acp_max_line_bytes, "session/new");
            const exact = try readFramingTestLine(alloc, &client);
            defer alloc.free(exact);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, exact, .{});
            defer parsed.deinit();
            try std.testing.expectEqual(@as(i64, -32600), parsed.value.object.get("error").?.object.get("code").?.integer);
        }
        try writeFramingTestFrame(alloc, &client, 9 * 1024 * 1024, if (negotiated) "_reirin/daemon/status" else "session/new");
        const response = try readFramingTestLine(alloc, &client);
        defer alloc.free(response);
        if (!negotiated) {
            try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32000,\"message\":\"Request frame too large\"}}", response);
            // The rejected frame is drained through its newline; the next
            // ordinary ACP request is still parsed on the same live stream.
            try client.writeAll("{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"session/new\",\"params\":{}}\n");
            const recovered = try readFramingTestLine(alloc, &client);
            defer alloc.free(recovered);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, recovered, .{});
            defer parsed.deinit();
            try std.testing.expectEqual(@as(i64, 10), parsed.value.object.get("id").?.integer);
            try std.testing.expectEqual(@as(i64, -32600), parsed.value.object.get("error").?.object.get("code").?.integer);
        } else {
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, response, .{});
            defer parsed.deinit();
            try std.testing.expectEqual(@as(i64, 9), parsed.value.object.get("id").?.integer);
            try std.testing.expect(parsed.value.object.get("result") != null);
            const oversize = try alloc.alloc(u8, max_line_bytes + 1);
            defer alloc.free(oversize);
            @memset(oversize, 'x');
            client.writeAll(oversize) catch |err| switch (@as(anyerror, err)) {
                error.BrokenPipe, error.ConnectionResetByPeer, error.ConnectionAborted, error.WriteFailed => {},
                else => return err,
            };
            const rejected = try readFramingTestLine(alloc, &client);
            defer alloc.free(rejected);
            const overflow = try std.json.parseFromSlice(std.json.Value, alloc, rejected, .{});
            defer overflow.deinit();
            try std.testing.expectEqualStrings("blob_too_large", overflow.value.object.get("error").?.object.get("data").?.object.get("code").?.string);
            var byte: [1]u8 = undefined;
            try std.testing.expectEqual(@as(usize, 0), try client.read(&byte));
        }
    }
}

const SocketWriterFixture = struct {
    client: endpoint.Stream,
    local: LocalConnection,

    fn init(alloc: std.mem.Allocator, server: *Server, listener: *endpoint.Listener, id: u64, budget: usize) !SocketWriterFixture {
        var client = try endpoint.connect(alloc);
        errdefer client.close();
        const stream = while (true) {
            break listener.accept() catch |err| switch (@as(anyerror, err)) {
                error.WouldBlock => continue,
                else => return err,
            };
        };
        return .{ .client = client, .local = .{
            .server = server,
            .stream = stream,
            .arena = std.heap.ArenaAllocator.init(alloc),
            .outbound = .init(alloc, budget),
            .connection = .{ .id = id, .frame_limit = acp_max_line_bytes, .info = .{}, .ctx = undefined, .send_fn = LocalConnection.send, .prepare_fn = LocalConnection.prepare, .close_fn = LocalConnection.close },
        } };
    }
    fn start(self: *SocketWriterFixture) !void {
        self.local.connection.ctx = &self.local;
        try self.local.startWriter();
    }
    fn deinit(self: *SocketWriterFixture) void {
        self.local.abort();
        if (self.local.writer_thread) |thread| thread.join();
        self.local.closeStream();
        self.client.close();
        std.debug.assert(self.local.refs.load(.acquire) == 1);
        self.local.arena.deinit();
        self.local.outbound.deinit();
    }
};

test "daemon stalled reader never blocks another connection and overflow retires only its FIFO" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon socket fixtures require Linux or macOS");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var binding = io_mod.bindEnvironment(&environment);
    defer binding.deinit();
    const runtime_address = try endpoint.path(alloc);
    defer alloc.free(runtime_address);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, std.fs.path.dirname(runtime_address).?) catch {};
    var listener = try endpoint.Listener.init(alloc);
    defer listener.close();
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = undefined, .started_at_ms = 0 };
    const budget = 64 * 1024;
    var stalled = try SocketWriterFixture.init(alloc, &server, &listener, 301, budget);
    defer stalled.deinit();
    const send_buffer: c_int = 4096;
    if (std.c.setsockopt(stalled.local.stream.native.socket.handle, std.c.SOL.SOCKET, std.c.SO.SNDBUF, &send_buffer, @sizeOf(c_int)) != 0) return error.SocketBufferSetupFailed;
    try stalled.start();
    var healthy = try SocketWriterFixture.init(alloc, &server, &listener, 302, outbound_fifo.default_max_bytes);
    defer healthy.deinit();
    try healthy.start();
    const payload = try alloc.alloc(u8, budget);
    defer alloc.free(payload);
    @memset(payload, 'x');
    const Producer = struct {
        stalled: *LocalConnection,
        healthy: *LocalConnection,
        payload: []const u8,
        host_mutex: std.Io.Mutex = .init,
        done: std.Io.Event = .unset,
        failed: bool = false,
        fn run(self: *@This()) void {
            defer self.done.set(io_mod.getIo());
            self.host_mutex.lockUncancelable(io_mod.getIo());
            defer self.host_mutex.unlock(io_mod.getIo());
            self.stalled.connection.send_fn(self.stalled.connection.ctx, self.payload) catch {
                self.failed = true;
                return;
            };
            self.healthy.connection.send_fn(self.healthy.connection.ctx, "{\"event\":1}") catch {
                self.failed = true;
            };
        }
    };
    var producer: Producer = .{ .stalled = &stalled.local, .healthy = &healthy.local, .payload = payload };
    const producer_thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});
    producer.done.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .clock = .awake,
        .raw = .fromMilliseconds(1000),
    } }) catch |err| {
        stalled.local.abort();
        producer_thread.join();
        return err;
    };
    producer_thread.join();
    try std.testing.expect(!producer.failed);
    const first = try readFramingTestLine(alloc, &healthy.client);
    defer alloc.free(first);
    try std.testing.expectEqualStrings("{\"event\":1}", first);
    try std.testing.expectEqual(@as(usize, budget), stalled.local.outbound.queuedBytes());
    try std.testing.expect(!stalled.local.closed.load(.acquire));
    try std.testing.expectError(error.Disconnected, stalled.local.connection.send_fn(stalled.local.connection.ctx, "overflow"));
    try std.testing.expect(stalled.local.closed.load(.acquire));
    try std.testing.expect(stalled.local.slow_consumer.load(.acquire));
    try std.testing.expect(!healthy.local.closed.load(.acquire));
    try healthy.local.connection.send_fn(healthy.local.connection.ctx, "{\"event\":2}");
    const second = try readFramingTestLine(alloc, &healthy.client);
    defer alloc.free(second);
    try std.testing.expectEqualStrings("{\"event\":2}", second);
    LocalConnection.close(&healthy.local);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try healthy.client.read(&byte));
}

test "daemon socket FIFO preserves host sequence order across concurrent producers" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon socket fixtures require Linux or macOS");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var binding = io_mod.bindEnvironment(&environment);
    defer binding.deinit();
    const runtime_address = try endpoint.path(alloc);
    defer alloc.free(runtime_address);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, std.fs.path.dirname(runtime_address).?) catch {};
    var listener = try endpoint.Listener.init(alloc);
    defer listener.close();
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = undefined, .started_at_ms = 0 };
    var socket = try SocketWriterFixture.init(alloc, &server, &listener, 303, outbound_fifo.default_max_bytes);
    defer socket.deinit();
    try socket.start();
    const Producers = struct {
        connection: *host_mod.Connection,
        mutex: std.Io.Mutex = .init,
        seq: usize = 0,
        failed: std.atomic.Value(bool) = .init(false),
        fn run(self: *@This()) void {
            for (0..128) |_| {
                self.mutex.lockUncancelable(io_mod.getIo());
                self.seq += 1;
                var buffer: [64]u8 = undefined;
                const line = std.fmt.bufPrint(&buffer, "{{\"seq\":{d}}}", .{self.seq}) catch unreachable;
                self.connection.send_fn(self.connection.ctx, line) catch self.failed.store(true, .release);
                self.mutex.unlock(io_mod.getIo());
            }
        }
    };
    var producers: Producers = .{ .connection = &socket.local.connection };
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, Producers.run, .{&producers});
        started += 1;
    }
    for (1..513) |expected_seq| {
        const line = try readFramingTestLine(alloc, &socket.client);
        defer alloc.free(line);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        try std.testing.expectEqual(@as(i64, @intCast(expected_seq)), parsed.value.object.get("seq").?.integer);
    }
    try std.testing.expect(!producers.failed.load(.acquire));
}

const FrameCapture = struct {
    queue: outbound_fifo.Queue,

    fn init(alloc: std.mem.Allocator) FrameCapture {
        return .{ .queue = .init(alloc, outbound_fifo.default_max_bytes) };
    }
    fn deinit(self: *FrameCapture) void {
        self.queue.deinit();
    }
    fn send(ctx: *anyopaque, line: []const u8) host_mod.SendError!void {
        const self: *FrameCapture = @ptrCast(@alignCast(ctx));
        self.queue.push(line) catch |err| switch (err) {
            error.Closed => return error.Disconnected,
            error.Overflow => {
                self.queue.close(true);
                return error.Disconnected;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
    }
    fn prepare(ctx: *anyopaque, line: []const u8) host_mod.SendError!prepared_send.PreparedSend {
        const self: *FrameCapture = @ptrCast(@alignCast(ctx));
        const token = self.queue.prepare(line) catch |err| switch (err) {
            error.Closed => return .disconnected,
            error.Overflow => {
                self.queue.close(true);
                return .disconnected;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        return .{ .frame = .{ .ctx = self, .token = token, .commit_fn = commitPrepared, .discard_fn = discardPrepared } };
    }
    fn commitPrepared(ctx: *anyopaque, token: *anyopaque) void {
        const self: *FrameCapture = @ptrCast(@alignCast(ctx));
        _ = self.queue.commit(@ptrCast(@alignCast(token)));
    }
    fn discardPrepared(ctx: *anyopaque, token: *anyopaque) void {
        const self: *FrameCapture = @ptrCast(@alignCast(ctx));
        self.queue.discard(@ptrCast(@alignCast(token)));
    }
    fn close(ctx: *anyopaque) void {
        const self: *FrameCapture = @ptrCast(@alignCast(ctx));
        self.queue.close(false);
    }
    fn clear(self: *FrameCapture) void {
        while (self.queue.tryNext()) |frame| self.queue.finish(frame);
    }
    fn next(self: *FrameCapture) !outbound_fifo.Frame {
        return self.queue.tryNext() orelse error.MissingOutput;
    }
};

test "daemon prepared socket delivery allocates only before commit" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon socket fixtures require Linux or macOS");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var binding = io_mod.bindEnvironment(&environment);
    defer binding.deinit();
    const runtime_address = try endpoint.path(alloc);
    defer alloc.free(runtime_address);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, std.fs.path.dirname(runtime_address).?) catch {};
    var listener = try endpoint.Listener.init(alloc);
    defer listener.close();
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = undefined, .started_at_ms = 0 };
    var socket = try SocketWriterFixture.init(alloc, &server, &listener, 401, outbound_fifo.default_max_bytes);
    defer socket.deinit();
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    socket.local.outbound.deinit();
    socket.local.outbound = .init(failing.allocator(), outbound_fifo.default_max_bytes);
    try socket.start();
    try std.testing.expectError(error.OutOfMemory, socket.local.connection.prepare_fn(socket.local.connection.ctx, "{\"prepared\":true}"));
    try std.testing.expect(!socket.local.closed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), socket.local.refs.load(.acquire));
    failing.fail_index = std.math.maxInt(usize);
    var token = try socket.local.connection.prepare_fn(socket.local.connection.ctx, "{\"prepared\":true}");
    defer token.deinit();
    try std.testing.expectEqual(@as(usize, 2), socket.local.refs.load(.acquire));
    const allocations = failing.alloc_index;
    failing.fail_index = allocations;
    token.commit();
    try std.testing.expectEqual(allocations, failing.alloc_index);
    try std.testing.expectEqual(@as(usize, 1), socket.local.refs.load(.acquire));
    const line = try readFramingTestLine(alloc, &socket.client);
    defer alloc.free(line);
    try std.testing.expectEqualStrings("{\"prepared\":true}", line);
    try std.testing.expect(token == .disconnected);
}

test "daemon prepared socket token survives descriptor reaping and settles without I/O" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon socket fixtures require Linux or macOS");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var binding = io_mod.bindEnvironment(&environment);
    defer binding.deinit();
    const runtime_address = try endpoint.path(alloc);
    defer alloc.free(runtime_address);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, std.fs.path.dirname(runtime_address).?) catch {};
    var listener = try endpoint.Listener.init(alloc);
    defer listener.close();
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = undefined, .started_at_ms = 0 };
    defer server.connections.deinit(alloc);
    var socket = try SocketWriterFixture.init(alloc, &server, &listener, 402, outbound_fifo.default_max_bytes);
    defer socket.client.close();
    const conn = try alloc.create(LocalConnection);
    conn.* = socket.local;
    socket.local = undefined;
    conn.connection.ctx = conn;
    server.connections.append(alloc, conn) catch |err| {
        conn.closeStream();
        conn.release();
        return err;
    };
    defer server.reap(true);
    try conn.startWriter();
    var token = try conn.connection.prepare_fn(conn.connection.ctx, "{\"late\":true}");
    defer token.deinit();
    try std.testing.expectEqual(@as(usize, 2), conn.refs.load(.acquire));
    server.reap(true);
    try std.testing.expectEqual(@as(usize, 0), server.connections.items.len);
    try std.testing.expect(conn.stream_closed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), conn.refs.load(.acquire));
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try socket.client.read(&byte));
    token.commit(); // Releases the final retained connection and prepared frame.
    try std.testing.expect(token == .disconnected);
}

test "daemon stop rejects active clients without force and broadcasts daemon_stopping on force" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var cfg = host_mod.defaultConfig();
    cfg.minimal_kernel = true;
    cfg.home_override = home;
    const host = try host_mod.Host.create(alloc, .{ .cfg = cfg });
    defer host.destroy();
    var server: Server = .{ .alloc = alloc, .config = .{ .version = "test" }, .host = host, .started_at_ms = 0 };
    defer server.connections.deinit(alloc);
    defer server.seen_messages.deinit(alloc);
    defer server.subscribers.deinit(alloc);
    defer server.control_only.deinit(alloc);
    defer server.virtual_arenas.deinit(alloc);
    var other: LocalConnection = .{
        .server = &server,
        .stream = undefined,
        .stream_closed = .init(true),
        .arena = std.heap.ArenaAllocator.init(alloc),
        .outbound = .init(alloc, outbound_fifo.default_max_bytes),
        .connection = .{
            .id = 701,
            .frame_limit = max_line_bytes,
            .info = .{ .kind = .tui, .protocol = protocol_version, .reirin = true, .locale = "en" },
            .ctx = undefined,
            .send_fn = LocalConnection.send,
            .prepare_fn = LocalConnection.prepare,
            .close_fn = LocalConnection.close,
        },
    };
    other.connection.ctx = &other;
    defer {
        other.arena.deinit();
        other.outbound.deinit();
    }
    var requester: LocalConnection = .{
        .server = &server,
        .stream = undefined,
        .stream_closed = .init(true),
        .arena = std.heap.ArenaAllocator.init(alloc),
        .outbound = .init(alloc, outbound_fifo.default_max_bytes),
        .connection = .{
            .id = 702,
            .frame_limit = max_line_bytes,
            .info = .{ .kind = .acp, .protocol = protocol_version, .reirin = true, .locale = "en" },
            .ctx = undefined,
            .send_fn = LocalConnection.send,
            .prepare_fn = LocalConnection.prepare,
            .close_fn = LocalConnection.close,
        },
    };
    requester.connection.ctx = &requester;
    defer {
        requester.arena.deinit();
        requester.outbound.deinit();
    }
    try server.connections.append(alloc, &other);
    try server.connections.append(alloc, &requester);

    // Stop without force is rejected with daemon_busy_clients while another client is active.
    server.dispatch(&requester.connection, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"_reirin/daemon/stop\",\"params\":{}}", &requester);
    {
        const frame = requester.outbound.tryNext() orelse return error.MissingOutput;
        defer requester.outbound.finish(frame);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
        defer parsed.deinit();
        const rpc_error = parsed.value.object.get("error") orelse return error.ExpectedRejection;
        try std.testing.expectEqualStrings("daemon_busy", rpc_error.object.get("data").?.object.get("code").?.string);
        try std.testing.expectEqualStrings(messages.text(.en, .daemon_busy_clients), rpc_error.object.get("message").?.string);
    }
    try std.testing.expect(!server.stopping.load(.acquire));
    try std.testing.expect(other.outbound.tryNext() == null);

    // Version mismatch reports idle=false and rejects control-only stop when another client is active.
    var mismatch_sink = FrameCapture.init(alloc);
    defer mismatch_sink.deinit();
    var mismatched: host_mod.Connection = .{
        .id = 703,
        .info = .{ .protocol = 0, .locale = "en" },
        .ctx = &mismatch_sink,
        .send_fn = FrameCapture.send,
        .prepare_fn = FrameCapture.prepare,
        .close_fn = FrameCapture.close,
    };
    defer server.disconnected(&mismatched);
    server.dispatch(&mismatched, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"_meta\":{\"reirin\":{\"reirin_protocol\":999,\"locale\":\"en\"}}}}", null);
    {
        const frame = try mismatch_sink.next();
        defer mismatch_sink.queue.finish(frame);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
        defer parsed.deinit();
        const data = parsed.value.object.get("error").?.object.get("data").?;
        try std.testing.expectEqualStrings("daemon_version_mismatch", data.object.get("code").?.string);
        try std.testing.expect(!data.object.get("idle").?.bool);
    }
    server.dispatch(&mismatched, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"_reirin/daemon/stop\",\"params\":{}}", null);
    {
        const frame = try mismatch_sink.next();
        defer mismatch_sink.queue.finish(frame);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
        defer parsed.deinit();
        const rpc_error = parsed.value.object.get("error").?;
        try std.testing.expectEqualStrings("daemon_busy", rpc_error.object.get("data").?.object.get("code").?.string);
        try std.testing.expectEqualStrings(messages.text(.en, .daemon_busy_clients), rpc_error.object.get("message").?.string);
    }
    try std.testing.expect(!server.stopping.load(.acquire));

    // Force stop succeeds, broadcasts daemon_stopping to other initialized reirin clients, and excludes the requester.
    server.dispatch(&requester.connection, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"_reirin/daemon/stop\",\"params\":{\"force\":true}}", &requester);
    try std.testing.expect(server.stopping.load(.acquire));
    {
        const frame = requester.outbound.tryNext() orelse return error.MissingOutput;
        defer requester.outbound.finish(frame);
        try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}", frame.bytes);
    }
    try std.testing.expect(requester.outbound.tryNext() == null);
    {
        const frame = other.outbound.tryNext() orelse return error.MissingOutput;
        defer other.outbound.finish(frame);
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, frame.bytes, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("_reirin/daemon/event", parsed.value.object.get("method").?.string);
        const params = parsed.value.object.get("params").?;
        try std.testing.expectEqualStrings("daemon_stopping", params.object.get("type").?.string);
        try std.testing.expectEqualStrings("stop", params.object.get("reason").?.string);
        try std.testing.expect(params.object.get("seq").?.integer >= 1);
    }
    // Repeated notifyStopping calls are no-ops.
    server.notifyStopping("signal", null);
    try std.testing.expect(other.outbound.tryNext() == null);
}

test "daemon accepts and initializes multiple concurrent clients over a real Unix socket" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon socket fixtures require Linux or macOS");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", home);
    var binding = io_mod.bindEnvironment(&environment);
    defer binding.deinit();
    const runtime_address = try endpoint.path(alloc);
    defer alloc.free(runtime_address);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, std.fs.path.dirname(runtime_address).?) catch {};

    var cfg = host_mod.defaultConfig();
    cfg.minimal_kernel = true;
    cfg.home_override = home;

    const DaemonRunner = struct {
        alloc: std.mem.Allocator,
        cfg: @TypeOf(host_mod.defaultConfig()),
        ready: std.Io.Event = .unset,
        done: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn entry(self: *@This()) void {
            defer {
                self.done.store(true, .release);
                self.ready.set(io_mod.getIo());
            }
            run(self.alloc, .{ .version = "test", .host_options = .{ .cfg = self.cfg }, .ready_event = &self.ready }) catch |err| {
                self.failure = err;
            };
        }
    };
    var daemon_runner: DaemonRunner = .{ .alloc = alloc, .cfg = cfg };
    const daemon_thread = try io_mod.spawnThread(.{}, DaemonRunner.entry, .{&daemon_runner});
    var daemon_joined = false;
    defer if (!daemon_joined) {
        if (!daemon_runner.done.load(.acquire)) {
            if (endpoint.connect(alloc)) |connected| {
                var stop_stream = connected;
                defer stop_stream.close();
                stop_stream.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"_meta\":{\"reirin\":{\"reirin_protocol\":1,\"client_kind\":\"acp\",\"locale\":\"en\"}}}}\n") catch {};
                stop_stream.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"_reirin/daemon/stop\",\"params\":{\"force\":true}}\n") catch {};
                if (readFramingTestLine(alloc, &stop_stream)) |line| alloc.free(line) else |_| {}
                if (readFramingTestLine(alloc, &stop_stream)) |line| alloc.free(line) else |_| {}
            } else |_| {}
        }
        daemon_thread.join();
    };

    try daemon_runner.ready.waitTimeout(io_mod.getIo(), .{ .duration = .{
        .clock = .awake,
        .raw = .fromMilliseconds(5_000),
    } });
    if (daemon_runner.failure) |err| return err;
    try std.testing.expect(!daemon_runner.done.load(.acquire));

    const client_count = 4;
    const Shared = struct {
        initialized_count: std.atomic.Value(usize) = .init(0),
        all_initialized: std.Io.Event = .unset,
        failed: std.atomic.Value(bool) = .init(false),
    };
    const ClientWorker = struct {
        alloc: std.mem.Allocator,
        index: usize,
        shared: *Shared,
        failure: ?anyerror = null,

        fn entry(self: *@This()) void {
            self.execute() catch |err| {
                self.failure = err;
                self.shared.failed.store(true, .release);
                self.shared.all_initialized.set(io_mod.getIo());
            };
        }

        fn execute(self: *@This()) !void {
            var stream = try endpoint.connect(self.alloc);
            defer stream.close();
            try stream.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"_meta\":{\"reirin\":{\"reirin_protocol\":1,\"client_kind\":\"tui\",\"locale\":\"en\"}}}}\n");
            const init_line = try readFramingTestLine(self.alloc, &stream);
            defer self.alloc.free(init_line);
            const init_parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, init_line, .{});
            defer init_parsed.deinit();
            const result = init_parsed.value.object.get("result") orelse return error.MissingResult;
            const reirin_meta = result.object.get("_meta").?.object.get("reirin").?;
            try std.testing.expectEqual(@as(i64, protocol_version), reirin_meta.object.get("reirin_protocol").?.integer);

            if (self.shared.initialized_count.fetchAdd(1, .acq_rel) + 1 == client_count) {
                self.shared.all_initialized.set(io_mod.getIo());
            }
            try self.shared.all_initialized.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(5_000),
            } });
            if (self.shared.failed.load(.acquire)) return error.PeerFailed;

            if (self.index == 0) {
                var forced_stop = false;
                defer if (!forced_stop) {
                    stream.writeAll("{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"_reirin/daemon/stop\",\"params\":{\"force\":true}}\n") catch {};
                };
                try stream.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"_reirin/daemon/stop\",\"params\":{}}\n");
                const busy_line = try readFramingTestLine(self.alloc, &stream);
                defer self.alloc.free(busy_line);
                const busy_parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, busy_line, .{});
                defer busy_parsed.deinit();
                const rpc_error = busy_parsed.value.object.get("error") orelse return error.ExpectedRejection;
                try std.testing.expectEqualStrings("daemon_busy", rpc_error.object.get("data").?.object.get("code").?.string);
                try std.testing.expectEqualStrings(messages.text(.en, .daemon_busy_clients), rpc_error.object.get("message").?.string);

                try stream.writeAll("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"_reirin/daemon/stop\",\"params\":{\"force\":true}}\n");
                forced_stop = true;
                const stop_line = try readFramingTestLine(self.alloc, &stream);
                defer self.alloc.free(stop_line);
                const stop_parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, stop_line, .{});
                defer stop_parsed.deinit();
                try std.testing.expect(stop_parsed.value.object.get("result") != null);
            } else {
                const notice_line = try readFramingTestLine(self.alloc, &stream);
                defer self.alloc.free(notice_line);
                const notice_parsed = try std.json.parseFromSlice(std.json.Value, self.alloc, notice_line, .{});
                defer notice_parsed.deinit();
                try std.testing.expectEqualStrings("_reirin/daemon/event", notice_parsed.value.object.get("method").?.string);
                const params = notice_parsed.value.object.get("params").?;
                try std.testing.expectEqualStrings("daemon_stopping", params.object.get("type").?.string);
                try std.testing.expectEqualStrings("stop", params.object.get("reason").?.string);
            }
        }
    };

    var shared: Shared = .{};
    var workers: [client_count]ClientWorker = undefined;
    var threads: [client_count]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |thread| thread.join();
    for (0..client_count) |index| {
        workers[index] = .{ .alloc = alloc, .index = index, .shared = &shared };
        threads[index] = try io_mod.spawnThread(.{}, ClientWorker.entry, .{&workers[index]});
        started += 1;
    }
    for (threads[0..started]) |thread| thread.join();
    started = 0;
    for (&workers) |*worker| {
        if (worker.failure) |err| return err;
    }
    daemon_thread.join();
    daemon_joined = true;
    if (daemon_runner.failure) |err| return err;
}
