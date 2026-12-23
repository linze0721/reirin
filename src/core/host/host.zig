//! Transport-neutral session service. Connections are borrowed until disconnected.
//! Sends copy borrowed lines into a bounded per-connection FIFO without doing I/O;
//! the transport writer or cooperative pump serializes delivery.
const std = @import("std");
const registry_mod = @import("registry.zig");
const engine_config = @import("engine/config.zig");
const settings = @import("settings.zig");
const io_mod = @import("../shared/io.zig");
const i18n = @import("../i18n/i18n.zig");

pub const PreparedSend = @import("../shared/prepared_send.zig").PreparedSend;
pub const SendError = error{ Disconnected, OutOfMemory, WriteFailed };
pub const InitRejection = @import("engine/runtime.zig").InitializationRejection;
pub const ClientInfo = struct {
    kind: enum { tui, desktop, acp } = .acp,
    locale: ?[]const u8 = null,
    protocol: u32 = 1,
    /// Presence of initialize._meta.reirin, independent of client_kind.
    reirin: bool = false,
    window_label: ?[]const u8 = null,
    remote_origin: ?[]const u8 = null,
};
pub const Connection = struct {
    id: u64,
    info: ClientInfo,
    ctx: *anyopaque,
    /// Non-blocking, thread-safe enqueue into the connection's 32 MiB FIFO.
    /// Copies line; overflow returns Disconnected and closes only this consumer.
    send_fn: *const fn (ctx: *anyopaque, line: []const u8) SendError!void,
    /// Reserves and copies a frame before publication. Commit cannot allocate or fail.
    /// The transport retains the callback context until commit or discard consumes it.
    prepare_fn: *const fn (ctx: *anyopaque, line: []const u8) SendError!PreparedSend,
    /// Requests ordered FIFO draining; immediate abort remains transport-private.
    close_fn: *const fn (ctx: *anyopaque) void,
    /// Encoded frame ceiling for socket/remote transports; null for in-process delivery.
    frame_limit: ?usize = null,
    /// Owned by Host from initializeConnection until disconnection.
    initialize_params: ?[]u8 = null,
    client_capabilities: @import("engine/runtime.zig").ClientCapabilities = .{},
    /// Set at initialize only for connections following profile language.
    profile_locale: ?std.atomic.Value(i18n.Locale) = null,
    pub fn locale(self: *const Connection, fallback: i18n.Locale) i18n.Locale {
        if (self.profile_locale) |*current| return current.load(.acquire);
        return std.meta.stringToEnum(i18n.Locale, self.info.locale orelse return fallback) orelse fallback;
    }

    fn releaseInitialize(self: *Connection, alloc: std.mem.Allocator) void {
        if (self.initialize_params) |params| alloc.free(params);
        self.initialize_params = null;
        self.client_capabilities = .{};
    }
};
pub const KeepAlive = struct {
    running_turns: usize = 0,
    background_roots: usize = 0,
    pending_interactions: usize = 0,
    attached_sessions: usize = 0,
    sessions_open: usize = 0,
    retained_work: bool = false,

    pub fn active(self: KeepAlive) bool {
        return self.running_turns != 0 or self.background_roots != 0 or
            self.pending_interactions != 0 or self.attached_sessions != 0 or self.retained_work;
    }
};
pub const HostOptions = struct {
    cfg: ?engine_config.Config = null,
    daemon_event_ctx: ?*anyopaque = null,
    daemon_event_fn: ?*const fn (*anyopaque, []const u8) void = null,
    autostart: ?settings.Autostart = null,
};
pub const Host = struct {
    alloc: std.mem.Allocator,
    registry: registry_mod.Registry,
    mutex: std.Io.Mutex = .init,
    connections: std.AutoHashMapUnmanaged(u64, *Connection) = .empty,
    stopped: bool = false,
    polling: bool = false,

    /// Encodes the canonical ACP initialize result without daemon metadata.
    pub fn writeInitializeResponse(writer: *std.Io.Writer, params: std.json.Value) !void {
        try @import("engine/types.zig").writeInitializeResponseWithOrchestration(
            writer,
            true,
            @import("engine/orchestration.zig").negotiate(params),
        );
    }

    pub fn create(alloc: std.mem.Allocator, options: HostOptions) !*Host {
        const cfg = options.cfg orelse if (comptime @import("../hosts/target.zig").is_wasm) return error.RestrictedProfileRequired else defaultConfig();
        if (comptime @import("../hosts/target.zig").is_wasm) {
            if (!cfg.minimal_kernel or cfg.auth_mode != .host_managed or cfg.allow_native_tools or cfg.allow_acp_mcp) return error.RestrictedProfileRequired;
        }
        const self = try alloc.create(Host);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .registry = try registry_mod.Registry.init(alloc, cfg) };
        if (comptime !@import("../hosts/target.zig").is_wasm) {
            if (!cfg.minimal_kernel) @import("../providers/models_dev.zig").ensureLoadedAsync();
        }
        self.registry.setDaemonEvents(options.daemon_event_ctx, options.daemon_event_fn);
        self.registry.setAutostart(options.autostart);
        return self;
    }

    /// The daemon owns handshake ordering; Host owns retained negotiation data.
    pub fn initializeConnection(self: *Host, conn: *Connection, params: ?[]const u8) !void {
        if (conn.initialize_params != null) return error.AlreadyInitialized;
        const capabilities = try @import("acp.zig").negotiateClientCapabilities(self.alloc, params);
        const owned = try self.alloc.dupe(u8, params.?);
        conn.initialize_params = owned;
        conn.client_capabilities = capabilities;
    }

    /// Plain ACP preserves strict startup rejection; metadata-aware clients
    /// finish provider admission through their session-owned interaction broker.
    pub fn validateAcpInitialize(self: *Host, conn: *Connection) !?InitRejection {
        const rejection = self.registry.validateAcpInitialize(conn) catch |err| {
            self.resetInitialization(conn);
            return err;
        };
        if (rejection != null) self.resetInitialization(conn);
        return rejection;
    }

    fn resetInitialization(self: *Host, conn: *Connection) void {
        if (conn.initialize_params) |bytes| self.alloc.free(bytes);
        conn.initialize_params = null;
        conn.client_capabilities = .{};
    }

    pub fn connected(self: *Host, conn: *Connection) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const accepted = if (self.stopped) false else blk: {
            self.connections.put(self.alloc, conn.id, conn) catch break :blk false;
            break :blk true;
        };
        self.mutex.unlock(io_mod.getIo());
        if (!accepted) conn.close_fn(conn.ctx);
    }
    /// Optional connection preamble; the transport retains initialize ordering.
    pub fn configureConnection(self: *Host, conn: *Connection, params: std.json.Value) !void {
        return self.registry.configureConnection(conn, params);
    }

    /// Prompt admission does not wait for provider execution. Session close may
    /// join its cancelled prompt before returning the lifecycle response.
    pub fn message(self: *Host, conn: *Connection, line: []const u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        const admitted = !self.stopped and self.connections.get(conn.id) == conn;
        self.mutex.unlock(io_mod.getIo());
        if (admitted) self.registry.message(conn, line);
    }

    pub fn disconnected(self: *Host, conn: *Connection) void {
        self.registry.disconnected(conn);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        _ = self.connections.remove(conn.id);
        conn.releaseInitialize(self.alloc);
    }

    /// Ordered bridge EOF keeps output usable until cancelled prompts settle.
    /// The daemon closes its transport only after this call returns.
    pub fn eof(self: *Host, conn: *Connection) void {
        self.registry.eof(conn);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        _ = self.connections.remove(conn.id);
        conn.releaseInitialize(self.alloc);
    }

    /// Runs queued restricted-host work on the caller's thread. Provider pulses
    /// may deliver control messages, but recursive poll calls never start work.
    pub fn poll(self: *Host) void {
        if (self.polling or self.stopped) return;
        self.polling = true;
        defer self.polling = false;
        self.registry.pollSessions();
    }

    pub fn keepAlive(self: *Host) KeepAlive {
        return self.registry.keepAlive();
    }

    /// Re-resolve the same captured profile and environment as initialize.
    pub fn refreshProfileLocales(self: *Host) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var changed = false;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var iterator = self.connections.valueIterator();
        while (iterator.next()) |entry| {
            const conn = entry.*;
            if (conn.profile_locale) |*current| {
                defer _ = arena.reset(.retain_capacity);
                const presentation = self.registry.connectionPresentation(arena.allocator(), conn) catch continue;
                if (current.swap(presentation.locale, .acq_rel) != presentation.locale) changed = true;
            }
        }
        return changed;
    }

    /// The caller owns a non-null encoded line; null retains the original.
    /// Recursively encodes daemon/session envelopes with the replay/live encoder.
    pub fn localizeEvent(_: *Host, conn: *Connection, alloc: std.mem.Allocator, line: []const u8) !?[]u8 {
        if (std.mem.find(u8, line, "_reirin_localized") == null) return null;
        return localizeEventForLocale(alloc, line, conn.locale(i18n.resolve(.auto)));
    }

    pub fn localizeEventForLocale(alloc: std.mem.Allocator, line: []const u8, locale: i18n.Locale) !?[]u8 {
        if (std.mem.find(u8, line, "_reirin_localized") == null) return null;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        return try @import("encode.zig").snapshot(alloc, parsed.value, locale);
    }

    pub fn shutdown(self: *Host) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.stopped) {
            self.mutex.unlock(io_mod.getIo());
            return;
        }
        self.stopped = true;
        self.mutex.unlock(io_mod.getIo());
        self.registry.shutdown();
    }

    pub fn destroy(self: *Host) void {
        self.shutdown();
        self.registry.deinit();
        var iterator = self.connections.valueIterator();
        while (iterator.next()) |conn| conn.*.releaseInitialize(self.alloc);
        self.connections.deinit(self.alloc);
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

pub fn defaultConfig() engine_config.Config {
    const providers = @import("../../builtins/providers.zig");
    const context = @import("../../builtins/context.zig");
    return .{
        .default_model = "",
        .default_agent_step_limit = @import("../config/agent_steps.zig").default_max_agent_steps,
        .gateway_retry_count = providers.retry_count,
        .gateway_chat_url = "",
        .gateway_models_path = providers.models_path,
        .provider_set = providers.native,
        .process_provider = @import("../../tools/shell/process_provider.zig").provider,
        .prompt_policy = context.prompt_policy,
        .ignored_list_entries = &.{ ".git", ".zig-cache", "zig-out", "node_modules" },
        .max_list_entries = 100,
        .max_read_file_bytes = 50 * 1024,
        .max_read_file_lines = 400,
        .max_read_file_line_len = 2000,
        .max_command_output_bytes = 64 * 1024,
        .max_tool_result_bytes = 64 * 1024,
        .context_registry = .{ .default_provider = context.provider },
        .mode_registry = @import("../../builtins/modes.zig").registry,
    };
}

test "host keep alive excludes idle open sessions" {
    try std.testing.expect(!(KeepAlive{ .sessions_open = 3 }).active());
    try std.testing.expect((KeepAlive{ .running_turns = 1 }).active());
    try std.testing.expect((KeepAlive{ .background_roots = 1 }).active());
    try std.testing.expect((KeepAlive{ .pending_interactions = 1 }).active());
    try std.testing.expect((KeepAlive{ .attached_sessions = 1 }).active());
    try std.testing.expect((KeepAlive{ .retained_work = true }).active());
}

test "host rejects connections after shutdown without retaining callbacks" {
    const Capture = @import("connection_capture.zig").Capture;
    var capture = Capture.init(std.testing.allocator);
    defer capture.deinit();
    var host = Host{ .alloc = std.testing.allocator, .registry = undefined, .stopped = true };
    var conn = Connection{ .id = 7, .info = .{}, .ctx = &capture, .send_fn = Capture.send, .prepare_fn = Capture.prepare, .close_fn = Capture.close };
    host.connected(&conn);
    host.message(&conn, "{}");
    try std.testing.expect(capture.queue.closed);
    try std.testing.expectEqual(@as(usize, 0), host.connections.count());
    try std.testing.expectEqual(@as(?[]u8, null), try host.localizeEvent(&conn, std.testing.failing_allocator, "{\"type\":\"session_removed\"}"));
}

test "host localizes nested daemon and session events for zh and ja connections" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var cfg = defaultConfig();
    cfg.home_override = home;
    const host = try Host.create(alloc, .{ .cfg = cfg });
    defer host.destroy();
    const Transport = @import("connection_capture.zig").Capture;
    var transport = Transport.init(alloc);
    defer transport.deinit();
    var connections = [_]Connection{
        .{ .id = 1, .info = .{ .locale = "zh" }, .ctx = &transport, .send_fn = Transport.send, .prepare_fn = Transport.prepare, .close_fn = Transport.close },
        .{ .id = 2, .info = .{ .locale = "ja" }, .ctx = &transport, .send_fn = Transport.send, .prepare_fn = Transport.prepare, .close_fn = Transport.close },
    };
    for (&connections) |*conn| host.connected(conn);
    try std.testing.expectEqual(@as(usize, 2), host.connections.count());

    const semantic =
        \\{"text":{"_reirin_localized":{"catalog":"ui_approval","id":"title_subagent","args":["worker"]}},"details":{"items":[{"_reirin_localized":{"catalog":"output","id":"activity_thinking","args":[]}},{"label":{"_reirin_localized":{"parts":["literal ",{"_reirin_localized":{"catalog":"acp","id":"allow_once","args":[]}}]}}}]},"literal":"Thinking","count":3,"enabled":true,"absent":null}
    ;
    const cases = [_]struct { method: []const u8, field: []const u8, line: []const u8 }{
        .{
            .method = "_reirin/daemon/event",
            .field = "attention",
            .line = "{\"jsonrpc\":\"2.0\",\"method\":\"_reirin/daemon/event\",\"params\":{\"seq\":7,\"type\":\"attention\",\"attention\":" ++ semantic ++ "}}",
        },
        .{
            .method = "_reirin/session/event",
            .field = "block",
            .line = "{\"jsonrpc\":\"2.0\",\"method\":\"_reirin/session/event\",\"params\":{\"session_id\":\"session\",\"seq\":7,\"type\":\"block_added\",\"block\":" ++ semantic ++ "}}",
        },
    };
    for (&connections, [_]i18n.Locale{ .zh, .ja }) |*conn, locale| {
        for (cases) |case| {
            const line = (try host.localizeEvent(conn, alloc, case.line)) orelse return error.MissingLocalizedEvent;
            defer alloc.free(line);
            try std.testing.expect(std.mem.find(u8, line, "_reirin_localized") == null);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings(case.method, parsed.value.object.get("method").?.string);
            const params = parsed.value.object.get("params").?.object;
            try std.testing.expectEqual(@as(i64, 7), params.get("seq").?.integer);
            const payload = params.get(case.field).?.object;
            var expected_title: std.Io.Writer.Allocating = .init(alloc);
            defer expected_title.deinit();
            try i18n.ui_approval.format(&expected_title.writer, locale, .title_subagent, .{"worker"});
            try std.testing.expectEqualStrings(expected_title.written(), payload.get("text").?.string);
            const items = payload.get("details").?.object.get("items").?.array.items;
            try std.testing.expectEqualStrings(i18n.output.text(locale, .activity_thinking), items[0].string);
            const expected_label = try std.fmt.allocPrint(alloc, "literal {s}", .{i18n.acp.text(locale, .allow_once)});
            defer alloc.free(expected_label);
            try std.testing.expectEqualStrings(expected_label, items[1].object.get("label").?.string);
            try std.testing.expectEqualStrings("Thinking", payload.get("literal").?.string);
            try std.testing.expectEqual(@as(i64, 3), payload.get("count").?.integer);
            try std.testing.expect(payload.get("enabled").?.bool);
            try std.testing.expect(payload.get("absent").? == .null);
        }
    }
}
