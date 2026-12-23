//! Best-effort lifecycle reporter for the herdr agent multiplexer.
//!
//! Each report uses a short-lived Unix socket. Failures and reply timeouts are
//! ignored so the integration cannot block or terminate an reirin session.

const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const io_mod = @import("../../core/shared/io.zig");
const telemetry = @import("../../core/telemetry/telemetry.zig");
const host_target = @import("../../core/hosts/target.zig");
const jsonrpc = @import("../../core/shared/jsonrpc.zig");

pub const State = enum { idle, working, blocked };

// herdr protocol limits custom status to 32 bytes.
const custom_status_max = 32;
/// Maximum wait for herdr's one-line reply.
const response_timeout_ms = 250;

// Third-party reporters use the `custom:` source prefix.
const source = "custom:reirin";
const agent_name = "reirin";

const Request = union(enum) {
    report: struct { state: State, custom_status: ?[]const u8 },
    session: []const u8,
    /// null clears the pane label.
    pane_rename: ?[]const u8,
    /// null clears the agent name.
    agent_rename: ?[]const u8,
    clear_authority,
};

pub const Client = struct {
    enabled: bool = false,
    mutex: std.Io.Mutex = .init,
    alloc: ?std.mem.Allocator = null,
    socket_path: []u8 = &.{},
    pane_id: []u8 = &.{},
    next_id: u64 = 1,

    fn shouldEnable(
        socket_path: ?[]const u8,
        pane_id: ?[]const u8,
    ) bool {
        const path = socket_path orelse return false;
        const pane = pane_id orelse return false;
        return path.len > 0 and pane.len > 0;
    }

    pub fn initFromEnv(self: *Client, alloc: std.mem.Allocator) void {
        const socket_path = io_mod.getenv("HERDR_SOCKET_PATH");
        const pane_id = io_mod.getenv("HERDR_PANE_ID");
        if (!shouldEnable(socket_path, pane_id)) {
            telemetry.log(.debug, "herdr", .{}, "disabled socket={s} pane={s}", .{
                socket_path orelse "(unset)",
                pane_id orelse "(unset)",
            });
            return;
        }

        const path_copy = mem_utils.dupe(alloc, socket_path.?) catch |err| {
            telemetry.log(.err, "herdr", .{}, "socket path copy failed err={s}", .{@errorName(err)});
            return;
        };
        const pane_copy = mem_utils.dupe(alloc, pane_id.?) catch |err| {
            telemetry.log(.err, "herdr", .{}, "pane id copy failed err={s}", .{@errorName(err)});
            mem_utils.free(alloc, path_copy);
            return;
        };
        self.alloc = alloc;
        self.socket_path = path_copy;
        self.pane_id = pane_copy;
        self.enabled = true;
        telemetry.log(.info, "herdr", .{}, "enabled socket={s} pane_id={s}", .{ path_copy, pane_copy });
    }

    pub fn deinit(self: *Client) void {
        // Clear herdr's pane before freeing paths so exit does not leave a
        // stale idle "reirin" label behind.
        self.release();
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.alloc) |alloc| {
            mem_utils.free(alloc, self.socket_path);
            mem_utils.free(alloc, self.pane_id);
        }
        self.socket_path = &.{};
        self.pane_id = &.{};
        self.alloc = null;
        self.enabled = false;
    }

    /// Report a semantic lifecycle state. `custom_status` is a short (<=32 byte)
    /// activity label shown in herdr's UI; pass null to omit it.
    pub fn reportState(self: *Client, state: State, custom_status: ?[]const u8) void {
        self.send(.{ .report = .{ .state = state, .custom_status = clampStatus(custom_status) } });
    }

    /// Report reirin's session id so herdr can associate the pane with a resumable
    /// session. Does not affect herdr's semantic state.
    pub fn reportSession(self: *Client, session_id: []const u8) void {
        if (session_id.len == 0) return;
        self.send(.{ .session = session_id });
    }

    /// Name the pane/agent so herdr lists reirin even while idle. Best-effort;
    /// called once at startup after the first state report.
    pub fn announce(self: *Client) void {
        self.sendAll(&.{
            .{ .pane_rename = agent_name },
            .{ .agent_rename = agent_name },
        });
    }

    /// Remove reirin from the pane on exit: drop the reported agent and clear the
    /// label/name. Without this the pane keeps showing "reirin" after reirin is gone.
    pub fn release(self: *Client) void {
        self.sendAll(&.{
            .{ .agent_rename = null },
            .clear_authority,
            .{ .pane_rename = null },
        });
    }

    fn send(self: *Client, request: Request) void {
        self.sendAll(&.{request});
    }

    fn sendAll(self: *Client, requests: []const Request) void {
        if (comptime host_target.is_wasm) return;
        if (!self.enabled) return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (requests) |request| {
            self.sendLocked(request) catch |err| {
                telemetry.log(
                    .warn,
                    "herdr",
                    .{},
                    "send failed kind={s} err={s}",
                    .{ @tagName(request), @errorName(err) },
                );
            };
        }
    }

    fn sendLocked(self: *Client, request: Request) !void {
        const io = io_mod.getIo();
        var stream = try self.connectLocked();
        defer stream.close(io);

        var buffer: [1024]u8 = undefined;
        var stream_writer = stream.writer(io, &buffer);
        const w = &stream_writer.interface;
        const id = self.takeIdLocked();
        switch (request) {
            .report => |r| try writeReportAgent(w, id, self.pane_id, r.state, r.custom_status),
            .session => |session_id| try writeReportAgentSession(w, id, self.pane_id, session_id),
            .pane_rename => |label| try writeRename(w, id, "pane.rename", "pane_id", self.pane_id, "label", label),
            .agent_rename => |name| try writeRename(w, id, "agent.rename", "target", self.pane_id, "name", name),
            .clear_authority => try writeClearAuthority(w, id, self.pane_id),
        }
        try w.flush();
        try drainResponse(stream);
        telemetry.log(.debug, "herdr", .{}, "sent {s} pane_id={s}", .{ @tagName(request), self.pane_id });
    }

    fn connectLocked(self: *Client) !std.Io.net.Stream {
        const address = try std.Io.net.UnixAddress.init(self.socket_path);
        return address.connect(io_mod.getIo());
    }

    fn takeIdLocked(self: *Client) u64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }
};

fn clampStatus(custom_status: ?[]const u8) ?[]const u8 {
    const status = custom_status orelse return null;
    if (status.len == 0) return null;
    return status[0..@min(status.len, custom_status_max)];
}

/// Wait briefly for herdr's single-line response before closing. herdr applies
/// each request as it reads it; waiting serializes rapid-fire reports so a
/// later one cannot race ahead of an earlier one.
fn drainResponse(stream: std.Io.net.Stream) !void {
    const Event = union(enum) {
        reply: void,
        timeout: std.Io.Cancelable!void,
    };
    var select_buffer: [2]Event = undefined;
    var select: std.Io.Select(Event) = .init(io_mod.getIo(), &select_buffer);
    defer select.cancelDiscard();
    try select.concurrent(.timeout, waitForResponseTimeout, .{});
    try select.concurrent(.reply, readResponse, .{stream});
    switch (try select.await()) {
        .reply => {},
        .timeout => |result| try result,
    }
}

fn waitForResponseTimeout() std.Io.Cancelable!void {
    try io_mod.getIo().sleep(.fromMilliseconds(response_timeout_ms), .awake);
}

fn readResponse(stream: std.Io.net.Stream) void {
    var buffer: [512]u8 = undefined;
    var stream_reader = stream.reader(io_mod.getIo(), &buffer);
    _ = stream_reader.interface.takeDelimiterInclusive('\n') catch |err| {
        if (err != error.EndOfStream) telemetry.log(.warn, "herdr", .{}, "response read failed err={s}", .{@errorName(err)});
    };
}

/// herdr's JSON-RPC requires the request id to be a string, not a number.
fn writeId(w: *std.Io.Writer, id: u64) !void {
    try w.writeAll("{\"id\":\"");
    try w.print("{d}", .{id});
    try w.writeAll("\"");
}

fn writeReportAgent(
    w: *std.Io.Writer,
    id: u64,
    pane_id: []const u8,
    state: State,
    custom_status: ?[]const u8,
) !void {
    try writeId(w, id);
    try w.writeAll(",\"method\":\"pane.report_agent\",\"params\":{\"pane_id\":");
    try jsonrpc.writeJsonStr(pane_id, w);
    try w.writeAll(",\"source\":");
    try jsonrpc.writeJsonStr(source, w);
    try w.writeAll(",\"agent\":");
    try jsonrpc.writeJsonStr(agent_name, w);
    try w.writeAll(",\"state\":");
    try jsonrpc.writeJsonStr(@tagName(state), w);
    if (custom_status) |status| {
        try w.writeAll(",\"custom_status\":");
        try jsonrpc.writeJsonStr(status, w);
    }
    try w.writeAll("}}\n");
}

fn writeReportAgentSession(
    w: *std.Io.Writer,
    id: u64,
    pane_id: []const u8,
    session_id: []const u8,
) !void {
    try writeId(w, id);
    try w.writeAll(",\"method\":\"pane.report_agent_session\",\"params\":{\"pane_id\":");
    try jsonrpc.writeJsonStr(pane_id, w);
    try w.writeAll(",\"source\":");
    try jsonrpc.writeJsonStr(source, w);
    try w.writeAll(",\"agent\":");
    try jsonrpc.writeJsonStr(agent_name, w);
    try w.writeAll(",\"agent_session_id\":");
    try jsonrpc.writeJsonStr(session_id, w);
    try w.writeAll("}}\n");
}

fn writeRename(
    w: *std.Io.Writer,
    id: u64,
    method: []const u8,
    target_key: []const u8,
    target: []const u8,
    value_key: []const u8,
    value: ?[]const u8,
) !void {
    try writeId(w, id);
    try w.writeAll(",\"method\":");
    try jsonrpc.writeJsonStr(method, w);
    try w.writeAll(",\"params\":{");
    try jsonrpc.writeJsonStr(target_key, w);
    try w.writeAll(":");
    try jsonrpc.writeJsonStr(target, w);
    try w.writeAll(",");
    try jsonrpc.writeJsonStr(value_key, w);
    try w.writeAll(":");
    if (value) |v| try jsonrpc.writeJsonStr(v, w) else try w.writeAll("null");
    try w.writeAll("}}\n");
}

fn writeClearAuthority(w: *std.Io.Writer, id: u64, pane_id: []const u8) !void {
    try writeId(w, id);
    try w.writeAll(",\"method\":\"pane.clear_agent_authority\",\"params\":{\"pane_id\":");
    try jsonrpc.writeJsonStr(pane_id, w);
    try w.writeAll(",\"source\":");
    try jsonrpc.writeJsonStr(source, w);
    try w.writeAll("}}\n");
}

test "shouldEnable requires complete herdr routing" {
    const cases = [_]struct { socket: ?[]const u8 = "/tmp/herdr.sock", pane: ?[]const u8 = "w1:p1", expected: bool }{
        .{ .expected = true },
        .{ .socket = null, .expected = false },
        .{ .pane = null, .expected = false },
        .{ .socket = "", .expected = false },
        .{ .pane = "", .expected = false },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.expected, Client.shouldEnable(case.socket, case.pane));
    }
}

test "report_agent escapes pane id" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeReportAgent(&out.writer, 2, "pane\"x", .blocked, null);
    try std.testing.expectEqualStrings(
        "{\"id\":\"2\",\"method\":\"pane.report_agent\",\"params\":{\"pane_id\":\"pane\\\"x\"," ++
            "\"source\":\"custom:reirin\",\"agent\":\"reirin\",\"state\":\"blocked\"}}\n",
        out.written(),
    );
}

const ReplyTimeoutTest = struct {
    const Mode = enum { reply, silent, partial };

    fn serve(listener: *std.Io.net.Server, mode: Mode) !void {
        const io = std.testing.io;
        const stream = try listener.accept(io);
        defer stream.close(io);
        var buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        const request = try reader.interface.takeDelimiterInclusive('\n');
        try std.testing.expectEqualStrings(
            "{\"id\":\"1\",\"method\":\"pane.report_agent\",\"params\":{\"pane_id\":\"w1:p1\"," ++
                "\"source\":\"custom:reirin\",\"agent\":\"reirin\",\"state\":\"working\"}}\n",
            request,
        );
        if (mode != .silent) {
            var writer = stream.writer(io, &.{});
            try writer.interface.writeAll(if (mode == .reply) "{\"id\":\"1\",\"result\":{}}\n" else "{");
            try writer.interface.flush();
        }
        if (mode != .reply) {
            // The reporting client must close a silent or incomplete reply
            // instead of letting it hold the lifecycle reporter indefinitely.
            try std.testing.expectError(error.EndOfStream, reader.interface.takeByte());
        }
    }

    fn run(mode: Mode) !void {
        if (comptime host_target.is_wasm or !std.Io.net.has_unix_sockets) return test_tier.skip(.platform_unsupported, "Unix sockets are unavailable");
        const alloc = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const directory = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(directory);
        const path = try std.fs.path.join(alloc, &.{ directory, "herdr.sock" });
        defer alloc.free(path);
        const address = try std.Io.net.UnixAddress.init(path);
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);
        var server = try io.concurrent(serve, .{ &listener, mode });
        defer server.cancel(io) catch {};
        var client: Client = .{
            .enabled = true,
            .socket_path = path,
            .pane_id = @constCast("w1:p1"),
        };
        defer {
            client.enabled = false;
            client.deinit();
        }
        const started = std.Io.Clock.awake.now(io);
        client.reportState(.working, null);
        const elapsed = std.Io.Clock.awake.now(io).nanoseconds - started.nanoseconds;
        try std.testing.expectEqual(@as(u64, 2), client.next_id);
        try std.testing.expect(elapsed < 2 * std.time.ns_per_s);
        if (mode != .reply) try std.testing.expect(elapsed >= (response_timeout_ms / 2) * std.time.ns_per_ms);
        try server.await(io);
    }
};

test "herdr reporting waits for a Unix socket acknowledgement and bounds a silent or incomplete reply" {
    try test_tier.requireSlow();
    for ([_]ReplyTimeoutTest.Mode{ .reply, .silent, .partial }) |mode| {
        try ReplyTimeoutTest.run(mode);
    }
}
