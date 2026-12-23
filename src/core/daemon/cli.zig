const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const endpoint = @import("endpoint.zig");
const failure_text = @import("failure_text.zig");
const server = @import("server.zig");
const autostart = @import("autostart.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const output_contracts = @import("../output/output_contracts.zig");
const i18n = @import("../i18n/i18n.zig");
const messages = @import("../i18n/messages/daemon.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;
const max_line_bytes = 16 * 1024 * 1024;
const Snapshot = output_contracts.DaemonSnapshot;
const Action = enum { run, status, stop, autostart };
const Options = struct {
    action: Action,
    format: output_contracts.OutputFormat = .text,
    force: bool = false,
    enabled: ?bool = null,
};

/// Response bounds for one daemon request, in milliseconds.
const Timeouts = struct {
    /// Covers connect and initialize.
    initialize_ms: u32,
    /// Null leaves the method unbounded.
    method_ms: ?u32,
};
const control_timeouts: Timeouts = .{ .initialize_ms = 5_000, .method_ms = 5_000 };
/// Changing autostart may run systemctl or launchctl inside the daemon.
const autostart_timeouts: Timeouts = .{ .initialize_ms = 5_000, .method_ms = 30_000 };
const stop_exit_timeout_ms = 5_000;
const exit_poll_ms = 10;

/// Handles arguments following `daemon`. False means a reported command failure.
pub fn run(alloc: Allocator, args: []const [:0]const u8, version: []const u8, debug_options: @import("../app/debug_options.zig").DebugOptions) !bool {
    const locale = i18n.resolve(.auto);
    const options = parseArgs(args) catch |err| {
        try writeFailure(alloc, locale, if (wantsJson(args)) .json else .text, err, .{});
        return false;
    };
    var detail: Detail = .{};
    defer detail.deinit(alloc);
    execute(alloc, locale, options, version, debug_options.bench, &detail) catch |err| {
        try writeFailure(alloc, locale, options.format, err, detail);
        return false;
    };
    return true;
}

fn parseArgs(args: []const [:0]const u8) !Options {
    if (args.len == 0) return error.InvalidDaemonArguments;
    var options: Options = .{ .action = std.meta.stringToEnum(Action, args[0]) orelse return error.InvalidDaemonArguments };
    var autostart_mode_seen = false;
    var json_seen = false;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            if (json_seen or options.action == .run) return error.InvalidDaemonArguments;
            options.format = .json;
            json_seen = true;
        } else if (std.mem.eql(u8, arg, "--force")) {
            if (options.action != .stop or options.force) return error.InvalidDaemonArguments;
            options.force = true;
        } else if (options.action == .autostart and !autostart_mode_seen) {
            if (std.mem.eql(u8, arg, "on")) {
                options.enabled = true;
            } else if (std.mem.eql(u8, arg, "off")) {
                options.enabled = false;
            } else if (!std.mem.eql(u8, arg, "status")) return error.InvalidDaemonArguments;
            autostart_mode_seen = true;
        } else return error.InvalidDaemonArguments;
    }
    return options;
}

fn execute(alloc: Allocator, locale: i18n.Locale, options: Options, version: []const u8, bench: bool, detail: *Detail) !void {
    switch (options.action) {
        .run => {
            server.run(alloc, .{ .version = version, .bench = bench }) catch |err| {
                if (@as(anyerror, err) != error.DaemonAlreadyRunning) return err;
                // Losing the profile lock is success: concurrent launchers and
                // a systemd unit with Restart=on-failure must settle quietly on
                // the running daemon. Only a person at a terminal is told why.
                if (!(std.Io.File.stderr().isTty(io_mod.getIo()) catch false)) return;
                const message = try alreadyRunningMessage(alloc, locale, version);
                defer alloc.free(message);
                const rendered = try std.fmt.allocPrint(alloc, "reirin daemon: {s}\n", .{message});
                defer alloc.free(rendered);
                try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), rendered);
            };
        },
        .autostart => {
            var exchanged = (if (options.enabled) |enabled|
                exchange(alloc, version, "_reirin/daemon/autostart", .{ .enabled = enabled }, autostart_timeouts, detail)
            else
                exchange(alloc, version, "_reirin/daemon/autostart", .{}, control_timeouts, detail)) catch |err| {
                if (err != error.DaemonNotRunning) return err;
                const state = (if (options.enabled) |enabled| autostart.set(alloc, enabled) else autostart.status(alloc)) catch |failure| {
                    try detail.set(alloc, messages.text(locale, messages.autostartFailure(failure)), null);
                    return failure;
                };
                defer alloc.free(state.unit_path);
                return writeSnapshot(alloc, .{ .autostart = .{ .enabled = state.enabled, .unit_path = state.unit_path } }, options.format);
            };
            defer exchanged.response.deinit();
            const result = try checkedResult(alloc, exchanged.response.value, detail);
            var state = std.json.parseFromValue(Snapshot.Autostart, alloc, result, .{ .ignore_unknown_fields = true }) catch return error.InvalidDaemonResponse;
            defer state.deinit();
            try writeSnapshot(alloc, .{ .autostart = state.value }, options.format);
        },
        .status => {
            var exchanged = exchange(alloc, version, "_reirin/daemon/status", .{}, control_timeouts, detail) catch |err| {
                if (err == error.DaemonNotRunning) return writeSnapshot(alloc, .{ .status = null }, options.format);
                return err;
            };
            defer exchanged.response.deinit();
            const result = try checkedResult(alloc, exchanged.response.value, detail);
            var status = std.json.parseFromValue(Snapshot.Status, alloc, result, .{ .ignore_unknown_fields = true }) catch return error.InvalidDaemonResponse;
            defer status.deinit();
            try writeSnapshot(alloc, .{ .status = status.value }, options.format);
        },
        .stop => {
            try stopDaemon(alloc, version, options.force, detail);
            try writeSnapshot(alloc, .stop, options.format);
        },
    }
}

/// Returns once the daemon has acknowledged stop and is gone, so an immediate
/// client launches a fresh daemon instead of reaching the retiring one. A known
/// pid is authoritative: another client may already have launched a successor
/// on the same endpoint.
fn stopDaemon(alloc: Allocator, version: []const u8, force: bool, detail: *Detail) !void {
    var exchanged = exchange(alloc, version, "_reirin/daemon/stop", .{ .force = force }, control_timeouts, detail) catch |err| {
        // Racing a daemon that is already stopping: it closes without replying.
        return if (err == error.DaemonDisconnected) error.DaemonNotRunning else err;
    };
    defer exchanged.response.deinit();
    const result = try checkedResult(alloc, exchanged.response.value, detail);
    if (result != .object) return error.InvalidDaemonResponse;
    try awaitExit(alloc, exchanged.daemon_pid, monotonicMs() +| stop_exit_timeout_ms);
}

fn awaitExit(alloc: Allocator, daemon_pid: ?u32, deadline_ms: i64) !void {
    while (if (builtin.os.tag != .windows and daemon_pid != null) processAlive(daemon_pid.?) else endpointReachable(alloc)) {
        if (monotonicMs() >= deadline_ms) return error.DaemonStopTimeout;
        try io_mod.sleep(exit_poll_ms * std.time.ns_per_ms);
    }
}

fn processAlive(pid: u32) bool {
    std.posix.kill(@intCast(pid), @enumFromInt(0)) catch |err| return err != error.ProcessNotFound;
    return !zombie(pid);
}

/// A zombie has exited; only its parent can reap it.
fn zombie(pid: u32) bool {
    switch (builtin.os.tag) {
        .linux => {
            var path_buffer: [32]u8 = undefined;
            const stat_path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/stat", .{pid}) catch return false;
            var buffer: [256]u8 = undefined;
            const stat = std.Io.Dir.cwd().readFile(io_mod.getIo(), stat_path, &buffer) catch return false;
            // The state follows the parenthesized command name, which may contain ')'.
            const name_end = std.mem.findScalarLast(u8, stat, ')') orelse return false;
            return name_end + 2 < stat.len and stat[name_end + 2] == 'Z';
        },
        .macos => {
            // A zombie still answers kill(0), but has no BSD info left.
            const Darwin = struct {
                extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buffer: *anyopaque, size: c_int) c_int;
            };
            const bsd_info_flavor = 3;
            var info: [136]u8 align(8) = undefined;
            return Darwin.proc_pidinfo(@intCast(pid), bsd_info_flavor, 0, &info, info.len) == 0 and std.c._errno().* == @intFromEnum(std.c.E.SRCH);
        },
        else => return false,
    }
}

fn endpointReachable(alloc: Allocator) bool {
    var stream = endpoint.connect(alloc) catch return false;
    stream.close();
    return true;
}

/// Caller owns the returned sentence.
fn alreadyRunningMessage(alloc: Allocator, locale: i18n.Locale, version: []const u8) ![]u8 {
    const pid = runningPid(alloc, version) catch null orelse return alloc.dupe(u8, messages.text(locale, .daemon_already_running_unknown));
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try messages.Messages.format(&out.writer, locale, .daemon_already_running, .{pid});
    return out.toOwnedSlice();
}

fn runningPid(alloc: Allocator, version: []const u8) !?u32 {
    var detail: Detail = .{};
    defer detail.deinit(alloc);
    var exchanged = try exchange(alloc, version, "_reirin/daemon/status", .{}, control_timeouts, &detail);
    defer exchanged.response.deinit();
    return pidValue(objectField(try responseResult(exchanged.response.value), "pid"));
}

fn writeSnapshot(alloc: Allocator, snapshot: Snapshot, format: output_contracts.OutputFormat) !void {
    const rendered = try snapshot.render(alloc, format);
    defer alloc.free(rendered);
    try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), rendered);
    if (format == .json) try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), "\n");
}

fn wantsJson(args: []const [:0]const u8) bool {
    for (args) |arg| if (std.mem.eql(u8, arg, "--json")) return true;
    return false;
}

/// The daemon's own localized failure text, preferred over local error names.
const Detail = struct {
    message: ?[]u8 = null,
    /// The daemon's data.code, reported as the JSON failure code.
    code: ?[]u8 = null,

    fn set(self: *Detail, alloc: Allocator, message: []const u8, code: ?[]const u8) !void {
        self.deinit(alloc);
        self.message = try alloc.dupe(u8, message);
        if (code) |value| self.code = try alloc.dupe(u8, value);
    }

    fn deinit(self: *Detail, alloc: Allocator) void {
        if (self.message) |value| alloc.free(value);
        if (self.code) |value| alloc.free(value);
        self.* = .{};
    }
};

fn writeFailure(alloc: Allocator, locale: i18n.Locale, format: output_contracts.OutputFormat, err: anyerror, detail: Detail) !void {
    const message = try failureMessage(alloc, locale, err, detail);
    defer alloc.free(message);
    if (format == .json) {
        const rendered = try (output_contracts.CommandFailureSnapshot{ .kind = "daemon", .message = message, .code = detail.code orelse @errorName(err) }).renderJson(alloc);
        defer alloc.free(rendered);
        try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), rendered);
        try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), "\n");
    } else {
        const rendered = try std.fmt.allocPrint(alloc, "reirin daemon: {s}\n", .{message});
        defer alloc.free(rendered);
        try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), rendered);
        if (err == error.InvalidDaemonArguments) {
            try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), "usage: reirin " ++ command_specs.daemon_top_level_spec.usage ++ "\n");
        }
    }
}

/// Caller owns the returned sentence, printed without the error name.
fn failureMessage(alloc: Allocator, locale: i18n.Locale, err: anyerror, detail: Detail) ![]u8 {
    if (detail.message) |message| return alloc.dupe(u8, message);
    const fixed: ?[]const u8 = switch (err) {
        error.InvalidDaemonArguments => "invalid daemon arguments",
        error.DaemonNotRunning => "daemon is not running",
        error.DaemonLaunchDisabled => "daemon launch is disabled during benchmarks",
        error.DaemonBusy => "daemon is busy; use stop --force to cancel active work",
        error.DaemonVersionMismatch => "daemon protocol version differs; stop the daemon and restart when idle",
        error.InvalidDaemonResponse => "daemon returned an invalid response",
        error.DaemonStopTimeout => messages.text(locale, .daemon_stop_timeout),
        error.DaemonAlreadyRunning => messages.text(locale, .daemon_already_running_unknown),
        else => null,
    };
    if (fixed) |message| return alloc.dupe(u8, message);
    if (failure_text.message(alloc, locale, err) catch null) |message| return message;
    return alloc.dupe(u8, @errorName(err));
}

/// Connects without launching, initializes, then sends one daemon-wide request.
/// Returns the full response envelope (including remote errors). Caller deinit.
/// Two gateway operations can take up to 35 seconds each.
pub fn request(alloc: Allocator, version: []const u8, method: []const u8, params: anytype) !std.json.Parsed(std.json.Value) {
    const exchanged = try exchange(alloc, version, method, params, .{ .initialize_ms = control_timeouts.initialize_ms, .method_ms = 75_000 }, null);
    return exchanged.response;
}

const Exchange = struct {
    response: std.json.Parsed(std.json.Value),
    /// Null when initialize was refused but the connection stayed control-only.
    daemon_pid: ?u32,
};

/// A daemon whose profile settings fail to load refuses initialize with
/// data.settings_error but still answers daemon-wide status and stop.
fn exchange(alloc: Allocator, version: []const u8, method: []const u8, params: anytype, timeouts: Timeouts, detail: ?*Detail) !Exchange {
    const initialize_deadline = monotonicMs() +| timeouts.initialize_ms;
    var stream = endpoint.connect(alloc) catch |err| return connectionError(err);
    defer stream.close();
    var reader: ResponseReader = .{ .stream = &stream };
    const initialize = try encodeInitialize(alloc, version);
    defer alloc.free(initialize);
    var initialized = call(alloc, &reader, initialize, 1, initialize_deadline) catch |err| {
        // A retiring daemon resets connections still queued on its listener.
        return if (lostPeer(err)) error.DaemonNotRunning else err;
    };
    defer initialized.deinit();
    const daemon_pid = if (settingsError(initialized.value) != null) null else pid: {
        const result = try checkedResult(alloc, initialized.value, detail);
        try validateProtocol(result);
        break :pid pidValue(objectField(objectField(objectField(result, "_meta") orelse .null, "reirin") orelse .null, "daemon_pid"));
    };
    const frame = try encode(alloc, 2, method, params);
    defer alloc.free(frame);
    const method_deadline = if (timeouts.method_ms) |bound| monotonicMs() +| bound else null;
    const response = call(alloc, &reader, frame, 2, method_deadline) catch |err| {
        return if (lostPeer(err)) error.DaemonDisconnected else err;
    };
    return .{ .response = response, .daemon_pid = daemon_pid };
}

/// Sends one frame and reads its response. At the deadline the stream is
/// interrupted, so a suspended or wedged daemon cannot block the caller.
fn call(alloc: Allocator, reader: *ResponseReader, frame: []const u8, id: i64, deadline_ms: ?i64) !std.json.Parsed(std.json.Value) {
    const limit = deadline_ms orelse return transact(alloc, reader, frame, id);
    var deadline: StreamDeadline = .{ .stream = reader.stream, .deadline_ms = limit };
    try deadline.start();
    defer _ = deadline.stop();
    var response = transact(alloc, reader, frame, id) catch |err| {
        return if (deadline.stop()) error.DaemonResponseTimeout else err;
    };
    if (deadline.stop()) {
        response.deinit();
        return error.DaemonResponseTimeout;
    }
    return response;
}

fn transact(alloc: Allocator, reader: *ResponseReader, frame: []const u8, id: i64) !std.json.Parsed(std.json.Value) {
    try reader.stream.writeAll(frame);
    return reader.readResponse(alloc, id);
}

/// Interrupts a stream when its absolute monotonic deadline passes. stop()
/// joins the watcher and reports expiry; it is idempotent.
pub const StreamDeadline = struct {
    stream: *endpoint.Stream,
    deadline_ms: i64,
    finished: std.Io.Event = .unset,
    expired: std.atomic.Value(bool) = .init(false),
    watcher: ?std.Thread = null,

    /// The deadline must stay at a stable address until stop().
    pub fn start(self: *StreamDeadline) !void {
        self.watcher = try io_mod.spawnThread(.{}, watch, .{self});
    }

    pub fn stop(self: *StreamDeadline) bool {
        if (self.watcher) |thread| {
            self.finished.set(io_mod.getIo());
            thread.join();
            self.watcher = null;
        }
        return self.expired.load(.acquire);
    }

    fn watch(self: *StreamDeadline) void {
        while (!self.finished.isSet()) {
            const remaining = self.deadline_ms -| monotonicMs();
            if (remaining <= 0) break;
            self.finished.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .clock = .awake,
                .raw = .fromMilliseconds(remaining),
            } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return,
            };
        }
        if (self.finished.isSet()) return;
        self.expired.store(true, .release);
        self.stream.interrupt();
    }
};

pub fn monotonicMs() i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io_mod.getIo(), .awake).nanoseconds, std.time.ns_per_ms));
}

/// Errors from a peer that closed or reset the connection mid-exchange.
pub fn lostPeer(err: anyerror) bool {
    return switch (err) {
        error.DaemonDisconnected,
        error.ConnectionResetByPeer,
        error.ConnectionAborted,
        error.BrokenPipe,
        error.SocketUnconnected,
        => true,
        else => false,
    };
}

fn settingsError(response: std.json.Value) ?[]const u8 {
    const rpc_error = objectField(response, "error") orelse return null;
    const value = objectField(objectField(rpc_error, "data") orelse return null, "settings_error") orelse return null;
    return if (value == .string) value.string else null;
}

fn pidValue(value: ?std.json.Value) ?u32 {
    const pid = value orelse return null;
    if (pid != .integer or pid.integer <= 0) return null;
    return std.math.cast(u32, pid.integer);
}

/// Like responseResult, but keeps the daemon's localized message for errors
/// that have no local meaning, so the CLI does not print an error name.
fn checkedResult(alloc: Allocator, response: std.json.Value, detail: ?*Detail) !std.json.Value {
    return responseResult(response) catch |err| {
        const target = detail orelse return err;
        if (err != error.DaemonRpcFailed and err != error.NotSupported and err != error.DaemonBusy) return err;
        const rpc_error = objectField(response, "error") orelse return err;
        const message = objectField(rpc_error, "message") orelse return err;
        if (message != .string or message.string.len == 0) return err;
        const code = objectField(objectField(rpc_error, "data") orelse .null, "code");
        try target.set(alloc, message.string, if (code) |value| if (value == .string) value.string else null else null);
        return err;
    };
}

/// Probes a separate, disposable connection before a client owns its stream.
/// A protocol-mismatched daemon may only be retired when it reports idle.
pub fn probeProtocol(alloc: Allocator, stream: *endpoint.Stream, stop_idle_mismatch: bool) !enum { compatible, retiring } {
    var reader: ResponseReader = .{ .stream = stream };
    try sendInitialize(alloc, stream, "");
    var initialized = try reader.readResponse(alloc, 1);
    defer initialized.deinit();
    const result = responseResult(initialized.value) catch |err| {
        if (err != error.DaemonVersionMismatch) return err;
        const rpc_error = objectField(initialized.value, "error") orelse return err;
        const data = objectField(rpc_error, "data") orelse return err;
        const idle = objectField(data, "idle") orelse return err;
        if (idle != .bool or !idle.bool) return err;
        if (stop_idle_mismatch) {
            try send(alloc, stream, 2, "_reirin/daemon/stop", .{});
            var stopped = try reader.readResponse(alloc, 2);
            defer stopped.deinit();
            const stop_result = try responseResult(stopped.value);
            if (stop_result != .object) return error.InvalidDaemonResponse;
        }
        return .retiring;
    };
    try validateProtocol(result);
    return .compatible;
}

fn sendInitialize(alloc: Allocator, stream: *endpoint.Stream, version: []const u8) !void {
    const frame = try encodeInitialize(alloc, version);
    defer alloc.free(frame);
    try stream.writeAll(frame);
}

fn encodeInitialize(alloc: Allocator, version: []const u8) ![]u8 {
    return encode(alloc, 1, "initialize", .{
        .protocolVersion = 1,
        .clientInfo = .{ .name = "reirin-cli", .version = version },
        ._meta = .{ .reirin = .{ .reirin_protocol = 1, .client_kind = "acp", .locale = @as(?[]const u8, null) } },
    });
}

fn validateProtocol(result: std.json.Value) !void {
    const metadata = objectField(result, "_meta") orelse return error.InvalidDaemonResponse;
    const reirin = objectField(metadata, "reirin") orelse return error.InvalidDaemonResponse;
    const protocol = objectField(reirin, "reirin_protocol") orelse return error.InvalidDaemonResponse;
    if (protocol != .integer or protocol.integer != 1) return error.DaemonVersionMismatch;
}

fn connectionError(err: anyerror) anyerror {
    return switch (err) {
        error.FileNotFound,
        error.ConnectionRefused,
        error.WouldBlock,
        error.ConnectionResetByPeer,
        error.ConnectionAborted,
        error.PipeBusy,
        error.NotListening,
        => error.DaemonNotRunning,
        else => err,
    };
}

fn objectField(value: std.json.Value, name: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn responseResult(response: std.json.Value) !std.json.Value {
    if (objectField(response, "error")) |rpc_error| {
        const data = objectField(rpc_error, "data");
        if (data) |details| {
            if (objectField(details, "code")) |code| {
                if (code == .string) {
                    if (std.mem.eql(u8, code.string, "daemon_busy")) return error.DaemonBusy;
                    if (std.mem.eql(u8, code.string, "daemon_version_mismatch")) return error.DaemonVersionMismatch;
                    if (std.mem.eql(u8, code.string, "not_supported")) return error.NotSupported;
                }
            }
        }
        return error.DaemonRpcFailed;
    }
    return objectField(response, "result") orelse error.InvalidDaemonResponse;
}

fn send(alloc: Allocator, stream: *endpoint.Stream, id: u32, method: []const u8, params: anytype) !void {
    const frame = try encode(alloc, id, method, params);
    defer alloc.free(frame);
    try stream.writeAll(frame);
}

/// Caller owns the newline-terminated JSON-RPC request frame.
fn encode(alloc: Allocator, id: u32, method: []const u8, params: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = params }, .{}, &out.writer);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

const ResponseReader = struct {
    stream: *endpoint.Stream,
    buffer: [4096]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    fn readResponse(self: *ResponseReader, alloc: Allocator, id: i64) !std.json.Parsed(std.json.Value) {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(alloc);
        while (true) {
            if (self.start == self.end) {
                self.end = try self.stream.read(&self.buffer);
                self.start = 0;
                if (self.end == 0) return error.DaemonDisconnected;
            }
            const remaining = self.buffer[self.start..self.end];
            const newline = std.mem.findScalar(u8, remaining, '\n');
            const count = newline orelse remaining.len;
            if (line.items.len + count > max_line_bytes) return error.DaemonResponseTooLarge;
            try line.appendSlice(alloc, remaining[0..count]);
            self.start += count;
            if (newline == null) continue;
            self.start += 1;
            var parsed = std.json.parseFromSlice(std.json.Value, alloc, line.items, .{ .allocate = .alloc_always }) catch return error.InvalidDaemonResponse;
            errdefer parsed.deinit();
            const rpc = objectField(parsed.value, "jsonrpc") orelse return error.InvalidDaemonResponse;
            if (rpc != .string or !std.mem.eql(u8, rpc.string, "2.0")) return error.InvalidDaemonResponse;
            const response_id = objectField(parsed.value, "id") orelse {
                if (objectField(parsed.value, "method") == null) return error.InvalidDaemonResponse;
                parsed.deinit();
                line.clearRetainingCapacity();
                continue;
            };
            if (response_id != .integer or response_id.integer != id) return error.InvalidDaemonResponse;
            const has_result = objectField(parsed.value, "result") != null;
            const has_error = objectField(parsed.value, "error") != null;
            if (has_result == has_error or objectField(parsed.value, "method") != null) return error.InvalidDaemonResponse;
            return parsed;
        }
    }
};

test "daemon CLI parses connect-only status stop and autostart defaults" {
    try std.testing.expectEqual(Action.status, (try parseArgs(&.{"status"})).action);
    const stop = try parseArgs(&.{ "stop", "--json", "--force" });
    try std.testing.expectEqual(Action.stop, stop.action);
    try std.testing.expect(stop.force);
    try std.testing.expectEqual(output_contracts.OutputFormat.json, stop.format);
    try std.testing.expectEqual(@as(?bool, null), (try parseArgs(&.{"autostart"})).enabled);
    try std.testing.expectEqual(@as(?bool, null), (try parseArgs(&.{ "autostart", "status" })).enabled);
    try std.testing.expectEqual(@as(?bool, true), (try parseArgs(&.{ "autostart", "on", "--json" })).enabled);
    try std.testing.expectEqual(@as(?bool, false), (try parseArgs(&.{ "autostart", "--json", "off" })).enabled);
    try std.testing.expectEqual(Action.run, (try parseArgs(&.{"run"})).action);
}

test "daemon CLI rejects unrelated flags and duplicate actions" {
    const invalid = [_][]const [:0]const u8{
        &.{},                               &.{"unknown"},                  &.{ "status", "--force" },  &.{ "run", "--json" },
        &.{ "stop", "--force", "--force" }, &.{ "autostart", "on", "off" }, &.{ "autostart", "maybe" }, &.{ "status", "--json", "--json" },
    };
    for (invalid) |args| try std.testing.expectError(error.InvalidDaemonArguments, parseArgs(args));
}

test "daemon response errors preserve busy and version mismatch" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { json: []const u8, err: anyerror }{
        .{ .json = "{\"error\":{\"data\":{\"code\":\"daemon_busy\"}}}", .err = error.DaemonBusy },
        .{ .json = "{\"error\":{\"data\":{\"code\":\"daemon_version_mismatch\"}}}", .err = error.DaemonVersionMismatch },
        .{ .json = "{\"error\":{\"code\":-32601}}", .err = error.DaemonRpcFailed },
        .{ .json = "{}", .err = error.InvalidDaemonResponse },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        try std.testing.expectError(case.err, responseResult(parsed.value));
    }
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"error\":{\"code\":-32000,\"message\":\"Daemon has active client connections; close them or use stop --force\",\"data\":{\"code\":\"daemon_busy\"}}}", .{});
        defer parsed.deinit();
        var detail: Detail = .{};
        defer detail.deinit(alloc);
        try std.testing.expectError(error.DaemonBusy, checkedResult(alloc, parsed.value, &detail));
        const message = try failureMessage(alloc, .en, error.DaemonBusy, detail);
        defer alloc.free(message);
        try std.testing.expectEqualStrings("Daemon has active client connections; close them or use stop --force", message);
        try std.testing.expectEqualStrings("daemon_busy", detail.code.?);
    }
    try std.testing.expectEqual(error.DaemonNotRunning, connectionError(error.FileNotFound));
    try std.testing.expectEqual(error.DaemonNotRunning, connectionError(error.ConnectionRefused));
    try std.testing.expectEqual(error.PermissionDenied, connectionError(error.PermissionDenied));
    try std.testing.expectEqual(error.DaemonEndpointUnsafe, connectionError(error.DaemonEndpointUnsafe));
}

test "daemon RPC request initializes before its method over a real endpoint" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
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
    const socket_path = try endpoint.path(alloc);
    defer alloc.free(socket_path);
    defer std.Io.Dir.cwd().deleteTree(io_mod.getIo(), std.fs.path.dirname(socket_path).?) catch {};
    var listener = try endpoint.Listener.init(alloc);
    defer listener.close();
    const Boundary = struct {
        listener: *endpoint.Listener,
        failure: ?anyerror = null,
        mismatch_idle: ?bool = null,
        stop_expected: bool = true,
        cancel_accept: std.Io.Event = .unset,

        fn run(self: *@This()) void {
            self.exchange() catch |err| {
                self.failure = err;
            };
        }

        fn exchange(self: *@This()) !void {
            var stream = while (!self.cancel_accept.isSet()) {
                break self.listener.accept() catch |err| {
                    if (err == error.WouldBlock) continue;
                    return err;
                };
            } else return error.Canceled;
            defer stream.close();
            var bytes: [2048]u8 = undefined;
            const initialize = try readRequest(&stream, &bytes);
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, initialize, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings("initialize", parsed.value.object.get("method").?.string);
            if (self.mismatch_idle) |idle| {
                if (idle) {
                    try stream.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"data\":{\"code\":\"daemon_version_mismatch\",\"daemon_protocol\":2,\"idle\":true}}}\n");
                } else {
                    try stream.writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"data\":{\"code\":\"daemon_version_mismatch\",\"daemon_protocol\":2,\"idle\":false}}}\n");
                }
                if (!idle or !self.stop_expected) return;
                const stop_request = try readRequest(&stream, &bytes);
                var stopped = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, stop_request, .{});
                defer stopped.deinit();
                try std.testing.expectEqualStrings("_reirin/daemon/stop", stopped.value.object.get("method").?.string);
                try stream.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n");
                return;
            }
            try std.testing.expectEqualStrings("test\"version", parsed.value.object.get("params").?.object.get("clientInfo").?.object.get("version").?.string);
            // Notifications may share a read with the response; the next frame
            // must not be discarded when consuming the initialize reply.
            try stream.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"notice\",\"params\":{}}\n{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"_meta\":{\"reirin\":{\"reirin_protocol\":1}}}}\n");
            const method = try readRequest(&stream, &bytes);
            var requested = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, method, .{});
            defer requested.deinit();
            try std.testing.expectEqualStrings("_reirin/daemon/status", requested.value.object.get("method").?.string);
            try std.testing.expectEqual(@as(i64, 2), requested.value.object.get("id").?.integer);
            try stream.writeAll("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"pid\":321}}\n");
        }

        fn readRequest(stream: *endpoint.Stream, bytes: []u8) ![]const u8 {
            var count: usize = 0;
            while (count < bytes.len) : (count += 1) {
                if (try stream.read(bytes[count..][0..1]) == 0) return error.DaemonDisconnected;
                if (bytes[count] == '\n') return bytes[0..count];
            }
            return error.DaemonResponseTooLarge;
        }
    };
    var boundary: Boundary = .{ .listener = &listener };
    const thread = try io_mod.spawnThread(.{}, Boundary.run, .{&boundary});
    var joined = false;
    defer if (!joined) {
        boundary.cancel_accept.set(io_mod.getIo());
        thread.join();
    };
    var response = try request(alloc, "test\"version", "_reirin/daemon/status", .{});
    defer response.deinit();
    thread.join();
    joined = true;
    if (boundary.failure) |err| return err;
    try std.testing.expectEqual(@as(i64, 321), response.value.object.get("result").?.object.get("pid").?.integer);
    for ([_]struct { idle: bool, stop: bool }{
        .{ .idle = false, .stop = true }, .{ .idle = true, .stop = true }, .{ .idle = true, .stop = false },
    }) |case| {
        var mismatch: Boundary = .{ .listener = &listener, .mismatch_idle = case.idle, .stop_expected = case.stop };
        const mismatch_thread = try io_mod.spawnThread(.{}, Boundary.run, .{&mismatch});
        var stream = endpoint.connect(alloc) catch |err| {
            mismatch.cancel_accept.set(io_mod.getIo());
            mismatch_thread.join();
            return err;
        };
        const probe = probeProtocol(alloc, &stream, case.stop);
        stream.close();
        mismatch_thread.join();
        if (mismatch.failure) |err| return err;
        if (case.idle) {
            try std.testing.expect((try probe) == .retiring);
        } else {
            try std.testing.expectError(error.DaemonVersionMismatch, probe);
        }
    }
}

test "daemon RPC request without a listener never launches a server" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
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
    try std.testing.expectError(error.DaemonNotRunning, request(alloc, "test", "_reirin/daemon/status", .{}));
    try std.testing.expectError(error.DaemonNotRunning, request(alloc, "test", "_reirin/daemon/stop", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io_mod.getIo(), ".reirin", .{}));
    const socket_path = try endpoint.path(alloc);
    defer alloc.free(socket_path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io_mod.getIo(), std.fs.path.dirname(socket_path).?, .{}));
}

/// A scripted daemon on the real endpoint of a temporary HOME. It serves one
/// connection, answering each expected method in order.
const FakeDaemon = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    environment: std.process.Environ.Map,
    scope: io_mod.EnvironmentScope,
    socket_dir: []u8,
    listener: ?endpoint.Listener,
    steps: []const Step = &.{},
    /// Retire the listener after the script, like a stopping daemon.
    close_after: bool = false,
    release: std.Io.Event = .unset,
    failure: ?anyerror = null,
    thread: ?std.Thread = null,

    const Step = struct {
        method: []const u8,
        /// Null withholds the reply until release; an empty reply closes the connection.
        reply: ?[]const u8,
    };

    /// The fixture binds the calling thread's environment and must not move.
    fn init(self: *FakeDaemon, alloc: Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        self.environment = .init(alloc);
        errdefer self.environment.deinit();
        try self.environment.put("HOME", self.home);
        self.scope = io_mod.bindEnvironment(&self.environment);
        errdefer self.scope.deinit();
        const socket_path = try endpoint.path(alloc);
        defer alloc.free(socket_path);
        self.socket_dir = try alloc.dupe(u8, std.fs.path.dirname(socket_path).?);
        errdefer alloc.free(self.socket_dir);
        self.listener = try endpoint.Listener.init(alloc);
        self.steps = &.{};
        self.close_after = false;
        self.release = .unset;
        self.failure = null;
        self.thread = null;
    }

    fn serve(self: *FakeDaemon, steps: []const Step) !void {
        self.steps = steps;
        self.thread = try io_mod.spawnThread(.{}, serveConnection, .{self});
    }

    fn finish(self: *FakeDaemon) !void {
        self.release.set(io_mod.getIo());
        if (self.thread) |thread| thread.join();
        self.thread = null;
        if (self.failure) |err| return err;
    }

    fn deinit(self: *FakeDaemon, alloc: Allocator) void {
        self.finish() catch {};
        if (self.listener) |*listener| listener.close();
        std.Io.Dir.cwd().deleteTree(io_mod.getIo(), self.socket_dir) catch {};
        alloc.free(self.socket_dir);
        self.scope.deinit();
        self.environment.deinit();
        alloc.free(self.home);
        self.tmp.cleanup();
    }

    fn serveConnection(self: *FakeDaemon) void {
        self.script() catch |err| {
            self.failure = err;
        };
        if (self.close_after) {
            self.listener.?.close();
            self.listener = null;
        }
    }

    fn script(self: *FakeDaemon) !void {
        var stream = while (!self.release.isSet()) {
            break self.listener.?.accept() catch |err| {
                if (err == error.WouldBlock) continue;
                return err;
            };
        } else return;
        defer stream.close();
        var bytes: [2048]u8 = undefined;
        for (self.steps) |step| {
            var count: usize = 0;
            while (true) : (count += 1) {
                if (count == bytes.len) return error.DaemonResponseTooLarge;
                if (try stream.read(bytes[count..][0..1]) == 0) return error.DaemonDisconnected;
                if (bytes[count] == '\n') break;
            }
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, bytes[0..count], .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings(step.method, parsed.value.object.get("method").?.string);
            const reply = step.reply orelse {
                self.release.waitUncancelable(io_mod.getIo());
                return;
            };
            if (reply.len == 0) return;
            try stream.writeAll(reply);
        }
    }
};

const initialized_reply = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"_meta\":{\"reirin\":{\"reirin_protocol\":1}}}}\n";

test "daemon request times out on a daemon that accepts but never answers" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    const bound: Timeouts = .{ .initialize_ms = 100, .method_ms = 100 };
    for ([_][]const FakeDaemon.Step{
        &.{.{ .method = "initialize", .reply = null }},
        &.{ .{ .method = "initialize", .reply = initialized_reply }, .{ .method = "_reirin/daemon/status", .reply = null } },
    }) |steps| {
        var daemon: FakeDaemon = undefined;
        try daemon.init(alloc);
        defer daemon.deinit(alloc);
        try daemon.serve(steps);
        const started = monotonicMs();
        try std.testing.expectError(error.DaemonResponseTimeout, exchange(alloc, "test", "_reirin/daemon/status", .{}, bound, null));
        try std.testing.expect(monotonicMs() - started < 2_000);
        try daemon.finish();
    }
}

test "daemon stop returns only after the daemon process has exited" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    var daemon: FakeDaemon = undefined;
    try daemon.init(alloc);
    defer daemon.deinit(alloc);
    // The acknowledged daemon outlives its stop reply, as a real one does.
    var child = try std.process.spawn(io_mod.getIo(), .{ .argv = &.{ "sleep", "0.3" }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    defer child.kill(io_mod.getIo());
    const pid: u32 = @intCast(child.id.?);
    const initialized = try std.fmt.allocPrint(alloc, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"_meta\":{{\"reirin\":{{\"reirin_protocol\":1,\"daemon_pid\":{d}}}}}}}}}\n", .{pid});
    defer alloc.free(initialized);
    daemon.close_after = true;
    try daemon.serve(&.{
        .{ .method = "initialize", .reply = initialized },
        .{ .method = "_reirin/daemon/stop", .reply = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n" },
    });
    var detail: Detail = .{};
    defer detail.deinit(alloc);
    try stopDaemon(alloc, "test", false, &detail);
    // The unreaped child is a zombie: exited, which is what stop waits for.
    try std.testing.expect(!processAlive(pid));
    try std.testing.expect(!endpointReachable(alloc));
    try daemon.finish();
}

test "daemon stop racing a daemon that is already stopping reports it is not running" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    for ([_][]const FakeDaemon.Step{
        &.{.{ .method = "initialize", .reply = "" }},
        &.{ .{ .method = "initialize", .reply = initialized_reply }, .{ .method = "_reirin/daemon/stop", .reply = "" } },
    }) |steps| {
        var daemon: FakeDaemon = undefined;
        try daemon.init(alloc);
        defer daemon.deinit(alloc);
        try daemon.serve(steps);
        var detail: Detail = .{};
        defer detail.deinit(alloc);
        try std.testing.expectError(error.DaemonNotRunning, stopDaemon(alloc, "test", false, &detail));
        try daemon.finish();
    }
}

test "daemon CLI reports the daemon's localized error message and code" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    var daemon: FakeDaemon = undefined;
    try daemon.init(alloc);
    defer daemon.deinit(alloc);
    try daemon.serve(&.{
        .{ .method = "initialize", .reply = initialized_reply },
        .{ .method = "_reirin/daemon/autostart", .reply = "{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32000,\"message\":\"systemctl was not found\",\"data\":{\"code\":\"not_supported\"}}}\n" },
    });
    var detail: Detail = .{};
    defer detail.deinit(alloc);
    var exchanged = try exchange(alloc, "test", "_reirin/daemon/autostart", .{ .enabled = true }, autostart_timeouts, &detail);
    defer exchanged.response.deinit();
    try std.testing.expectError(error.NotSupported, checkedResult(alloc, exchanged.response.value, &detail));
    const message = try failureMessage(alloc, .en, error.NotSupported, detail);
    defer alloc.free(message);
    try std.testing.expectEqualStrings("systemctl was not found", message);
    try std.testing.expectEqualStrings("not_supported", detail.code.?);
    try daemon.finish();
}

test "daemon CLI controls a daemon whose profile settings are invalid" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    var daemon: FakeDaemon = undefined;
    try daemon.init(alloc);
    defer daemon.deinit(alloc);
    try daemon.serve(&.{
        .{ .method = "initialize", .reply = "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"Unable to read profile settings\",\"data\":{\"code\":\"invalid_params\",\"settings_error\":\"UnknownField\"}}}\n" },
        .{ .method = "_reirin/daemon/status", .reply = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"pid\":77}}\n" },
    });
    var response = try request(alloc, "test", "_reirin/daemon/status", .{});
    defer response.deinit();
    try std.testing.expectEqual(@as(i64, 77), response.value.object.get("result").?.object.get("pid").?.integer);
    try daemon.finish();
}

test "a second daemon run names the running daemon's pid" {
    try test_tier.requireSlow();
    if (comptime builtin.os.tag != .linux and builtin.os.tag != .macos) return test_tier.skip(.platform_unsupported, "Unix daemon endpoint requires Linux or macOS");
    const alloc = std.testing.allocator;
    var daemon: FakeDaemon = undefined;
    try daemon.init(alloc);
    defer daemon.deinit(alloc);
    try daemon.serve(&.{
        .{ .method = "initialize", .reply = initialized_reply },
        .{ .method = "_reirin/daemon/status", .reply = "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"pid\":4242}}\n" },
    });
    const message = try alreadyRunningMessage(alloc, .en, "test");
    defer alloc.free(message);
    try std.testing.expectEqualStrings("a daemon is already running for this profile (pid 4242)", message);
    try daemon.finish();
    daemon.listener.?.close();
    daemon.listener = null;
    const unknown = try alreadyRunningMessage(alloc, .ja, "test");
    defer alloc.free(unknown);
    try std.testing.expectEqualStrings(messages.Messages.text(.ja, .daemon_already_running_unknown), unknown);
}

test "daemon CLI failures render localized text instead of error names" {
    const alloc = std.testing.allocator;
    var environment = std.process.Environ.Map.init(alloc);
    defer environment.deinit();
    try environment.put("HOME", "/home/alice");
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    const socket = try endpoint.path(alloc);
    defer alloc.free(socket);
    for ([_]anyerror{
        error.DaemonDirectoryUnsafe, error.DaemonEndpointUnsafe,  error.HomeNotSet,        error.InvalidHome,
        error.DaemonDisconnected,    error.DaemonResponseTimeout, error.DaemonStopTimeout, error.DaemonAlreadyRunning,
    }) |err| {
        inline for (std.meta.tags(i18n.Locale)) |locale| {
            const message = try failureMessage(alloc, locale, err, .{});
            defer alloc.free(message);
            try std.testing.expect(message.len > 0);
            try std.testing.expect(std.mem.find(u8, message, @errorName(err)) == null);
            if (err == error.DaemonDirectoryUnsafe) try std.testing.expect(std.mem.find(u8, message, std.fs.path.dirname(socket).?) != null);
            if (err == error.DaemonEndpointUnsafe) try std.testing.expect(std.mem.find(u8, message, socket) != null);
        }
    }
    const timeout = try failureMessage(alloc, .zh, error.DaemonResponseTimeout, .{});
    defer alloc.free(timeout);
    try std.testing.expectEqualStrings(messages.Messages.text(.zh, .startup_daemon_unresponsive), timeout);
}
