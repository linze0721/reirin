const std = @import("std");
const endpoint = @import("../daemon/endpoint.zig");
const launcher = @import("../daemon/launcher.zig");
const io_mod = @import("../shared/io.zig");
const jsonrpc = @import("../shared/jsonrpc.zig");
const test_tier = @import("test_tier");
const context_limits = @import("../config/context_limits.zig");
const failure_text = @import("../daemon/failure_text.zig");
const i18n = @import("../i18n/i18n.zig");

const Allocator = std.mem.Allocator;

pub const Config = @import("../host/engine/config.zig").Config;

const RunFn = *const fn (?*anyopaque, Allocator, Config) anyerror!void;

pub const Runner = struct {
    context: ?*anyopaque = null,
    run_fn: RunFn,

    pub fn run(self: Runner, alloc: Allocator, cfg: Config) !void {
        return self.run_fn(self.context, alloc, cfg);
    }
};

/// Windows reads its standard handles from the PEB at runtime, so these can
/// not be comptime field defaults.
pub const Stdio = struct {
    input: std.Io.File,
    output: std.Io.File,
    diagnostics: std.Io.File,

    fn process() Stdio {
        return .{ .input = .stdin(), .output = .stdout(), .diagnostics = .stderr() };
    }
};

/// The launcher returns an uninitialized connection. Only the private startup
/// request belongs to this process; the ACP client's bytes remain untouched.
pub fn run(alloc: Allocator, cfg: Config) !void {
    if (cfg.launch.permission_mode == .full_access) try acknowledgeFullAccess(alloc, cfg);
    var daemon = launcher.ensureDaemon(alloc, cfg.debug_options) catch |err| return reportStartupFailure(alloc, cfg, err, std.Io.File.stderr());
    defer daemon.close();
    return runWithTransport(alloc, cfg, &daemon, .process());
}

fn acknowledgeFullAccess(alloc: Allocator, cfg: Config) !void {
    const config = @import("../config/config_runtime.zig");
    const workspace = try io_mod.realpathAlloc(alloc, cfg.workspace_root_override orelse ".");
    defer alloc.free(workspace);
    var detailed = try config.loadMergedSettingsDetailed(alloc, workspace);
    defer detailed.deinit(alloc);
    if (detailed.settings.yolo_acknowledged == true) return;
    const locale = if (cfg.locale) |name| std.meta.stringToEnum(i18n.Locale, name) orelse .en else i18n.resolve(detailed.settings.language orelse .auto);
    const diagnostics: std.Io.File = .stderr();
    try diagnostics.writeStreamingAll(io_mod.getIo(), @import("../permissions/permissions.zig").yoloWarningText(locale));
    try diagnostics.writeStreamingAll(io_mod.getIo(), "\n");
    switch (config.attemptUserPreferences(alloc, .{ .yolo_acknowledged = true })) {
        .outcome => {},
        .failure => |err| {
            var message: std.Io.Writer.Allocating = .init(alloc);
            defer message.deinit();
            try @import("../i18n/messages/cli.zig").format(&message.writer, locale, .ask_acknowledgment_save, .{@errorName(err)});
            try diagnostics.writeStreamingAll(io_mod.getIo(), message.written());
        },
    }
}

/// Prints a daemon startup failure as one actionable line, never a raw error
/// name. FailureReported tells the entry point the user was already told.
fn reportStartupFailure(alloc: Allocator, cfg: Config, err: anyerror, diagnostics: std.Io.File) anyerror {
    const locale = if (cfg.locale) |name| std.meta.stringToEnum(i18n.Locale, name) orelse i18n.resolve(.auto) else i18n.resolve(.auto);
    const text = (try failure_text.message(alloc, locale, err)) orelse return err;
    defer alloc.free(text);
    try diagnostics.writeStreamingAll(io_mod.getIo(), "reirin acp: ");
    try diagnostics.writeStreamingAll(io_mod.getIo(), text);
    try diagnostics.writeStreamingAll(io_mod.getIo(), "\n");
    return error.FailureReported;
}

/// Borrows all handles. Both directions are joined before returning, including
/// when stdin closes while the daemon or stdout is applying backpressure.
pub fn runWithTransport(alloc: Allocator, cfg: Config, daemon: *endpoint.Stream, stdio: Stdio) !void {
    errdefer daemon.interrupt();
    var configuration: Configuration = .{ .alloc = alloc, .cfg = cfg, .daemon = daemon, .diagnostics = stdio.diagnostics };
    try configuration.configure();

    const Completion = union(enum) { input: anyerror!void, output: anyerror!void };
    var completions: [2]Completion = undefined;
    var select: std.Io.Select(Completion) = .init(io_mod.getIo(), &completions);
    defer {
        // Windows pipe I/O uses overlapped operations outside std.Io; interrupt
        // those before canceling the std.Io stdin/stdout operations and joining.
        daemon.interrupt();
        select.cancelDiscard();
    }
    try io_mod.selectConcurrent(&select, .input, pumpInput, .{ daemon, stdio.input });
    try io_mod.selectConcurrent(&select, .output, pumpOutput, .{ daemon, stdio.output, configuration.pending() });
    while (true) switch (try select.await()) {
        // EOF is a one-way control notification. Keep stdout alive until the
        // daemon has canceled pending work and flushed its earlier responses.
        .input => |result| try result,
        .output => |result| return result,
    };
}

const buffer_bytes = 64 * 1024;
const max_frame_bytes = 16 * 1024 * 1024;
const configure_id = "reirin-acp-configure";
const eof_notification = "{\"jsonrpc\":\"2.0\",\"method\":\"_reirin/connection/eof\",\"params\":{}}\n";

fn pumpInput(daemon: *endpoint.Stream, input: std.Io.File) anyerror!void {
    var buffer: [buffer_bytes]u8 = undefined;
    var at_line_start = true;
    while (true) {
        // readStreaming uses readv on POSIX, so socket-based stdin also works.
        // Unlike raw read(2), this can be canceled when the daemon closes.
        const count = input.readStreaming(io_mod.getIo(), &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (count == 0) break;
        try daemon.writeAll(buffer[0..count]);
        at_line_start = buffer[count - 1] == '\n';
    }
    if (!at_line_start) try daemon.writeAll("\n");
    try daemon.writeAll(eof_notification);
}

fn pumpOutput(daemon: *endpoint.Stream, output: std.Io.File, prefix: []const u8) anyerror!void {
    try output.writeStreamingAll(io_mod.getIo(), prefix);
    var buffer: [buffer_bytes]u8 = undefined;
    while (true) {
        const count = try daemon.read(&buffer);
        if (count == 0) return;
        // A slow client stops reads here. There is no response or event queue,
        // and input continues independently for cancellation and client replies.
        try output.writeStreamingAll(io_mod.getIo(), buffer[0..count]);
    }
}

const Configuration = struct {
    alloc: Allocator,
    cfg: Config,
    daemon: *endpoint.Stream,
    diagnostics: std.Io.File,
    buffer: [4096]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    fn pending(self: *const Configuration) []const u8 {
        return self.buffer[self.start..self.end];
    }

    fn configure(self: *Configuration) !void {
        const Completion = union(enum) { configured: anyerror!void, timeout: anyerror!void };
        var completions: [2]Completion = undefined;
        var select: std.Io.Select(Completion) = .init(io_mod.getIo(), &completions);
        var finished = false;
        defer {
            if (!finished) self.daemon.interrupt();
            select.cancelDiscard();
        }
        try io_mod.selectConcurrent(&select, .configured, exchange, .{self});
        try io_mod.selectConcurrent(&select, .timeout, configurationDeadline, .{});
        switch (try select.await()) {
            .configured => |result| {
                finished = true;
                try result;
            },
            .timeout => |result| {
                try result;
                return error.DaemonConnectTimeout;
            },
        }
    }

    fn exchange(self: *Configuration) anyerror!void {
        var environment = try io_mod.cloneEnvironMap(self.alloc);
        defer environment.deinit();
        // PWD may be inherited from an earlier chdir. The daemon must resolve
        // omitted ACP cwd from this launch, not its own long-lived directory.
        const workspace = try io_mod.realpathAlloc(self.alloc, self.cfg.workspace_root_override orelse ".");
        defer self.alloc.free(workspace);
        try environment.put("PWD", workspace);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        try out.writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":\"" ++ configure_id ++ "\",\"method\":\"_reirin/connection/configure\",\"params\":{\"environment\":{");
        var entries = environment.iterator();
        var first = true;
        while (entries.next()) |entry| {
            if (!first) try out.writer.writeByte(',');
            first = false;
            try jsonrpc.writeJsonStr(entry.key_ptr.*, &out.writer);
            try out.writer.writeByte(':');
            try jsonrpc.writeJsonStr(entry.value_ptr.*, &out.writer);
        }
        try out.writer.writeByte('}');
        if (self.cfg.model_override) |model| {
            try out.writer.writeAll(",\"model\":");
            try jsonrpc.writeJsonStr(model, &out.writer);
        }
        if (self.cfg.launch.permission_mode) |mode| {
            try out.writer.writeAll(",\"permission_mode\":");
            try jsonrpc.writeJsonStr(mode.id(), &out.writer);
        }
        if (self.cfg.log_file) |path| {
            const absolute = try std.fs.path.resolve(self.alloc, &.{ workspace, path });
            defer self.alloc.free(absolute);
            try out.writer.writeAll(",\"log_file\":");
            try jsonrpc.writeJsonStr(absolute, &out.writer);
        }
        if (self.cfg.locale) |locale| {
            try out.writer.writeAll(",\"locale\":");
            try jsonrpc.writeJsonStr(locale, &out.writer);
        }
        if (self.cfg.context_limit_overrides.len != 0) {
            var values: std.EnumArray(context_limits.Name, ?context_limits.Value) = .initFill(null);
            for (self.cfg.context_limit_overrides) |override| values.set(override.name, override.value);
            try out.writer.writeAll(",\"context_limits\":{");
            first = true;
            inline for (std.meta.fields(context_limits.Name)) |field| {
                if (values.get(@enumFromInt(field.value))) |value| {
                    if (!first) try out.writer.writeByte(',');
                    first = false;
                    try jsonrpc.writeJsonStr(field.name, &out.writer);
                    try out.writer.writeByte(':');
                    switch (value) {
                        .bytes => |bytes| try out.writer.print("{d}", .{bytes}),
                        .off => try out.writer.writeAll("\"off\""),
                    }
                }
            }
            try out.writer.writeByte('}');
        }
        if (self.cfg.additional_directories.len != 0) {
            try out.writer.writeAll(",\"additional_workspace_dirs\":[");
            for (self.cfg.additional_directories, 0..) |path, index| {
                if (index != 0) try out.writer.writeByte(',');
                const absolute = try std.fs.path.resolve(self.alloc, &.{ workspace, path });
                defer self.alloc.free(absolute);
                try jsonrpc.writeJsonStr(absolute, &out.writer);
            }
            try out.writer.writeByte(']');
        }
        if (self.cfg.saved_directories_suppressed) try out.writer.writeAll(",\"no_additional_dirs\":true");
        try out.writer.writeAll("}}\n");
        if (out.written().len - 1 > max_frame_bytes) return error.AcpConfigurationTooLarge;
        try self.daemon.writeAll(out.written());
        try self.readResponse();
    }

    fn readResponse(self: *Configuration) !void {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.alloc);
        while (true) {
            if (self.start == self.end) {
                self.end = try self.daemon.read(&self.buffer);
                self.start = 0;
                if (self.end == 0) return error.DaemonDisconnected;
            }
            const remaining = self.pending();
            const newline = std.mem.findScalar(u8, remaining, '\n');
            const count = newline orelse remaining.len;
            if (count > max_frame_bytes - line.items.len) return error.DaemonResponseTooLarge;
            try line.appendSlice(self.alloc, remaining[0..count]);
            self.start += count;
            if (newline == null) continue;
            self.start += 1;
            var parsed = std.json.parseFromSlice(std.json.Value, self.alloc, line.items, .{}) catch return error.InvalidDaemonResponse;
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidDaemonResponse;
            const envelope = parsed.value.object;
            const rpc = envelope.get("jsonrpc") orelse return error.InvalidDaemonResponse;
            if (rpc != .string or !std.mem.eql(u8, rpc.string, "2.0")) return error.InvalidDaemonResponse;
            const id = envelope.get("id") orelse return error.InvalidDaemonResponse;
            if (id != .string or !std.mem.eql(u8, id.string, configure_id)) return error.InvalidDaemonResponse;
            if (envelope.contains("method")) return error.InvalidDaemonResponse;
            if (envelope.get("error")) |rpc_error| {
                if (envelope.contains("result") or rpc_error != .object) return error.InvalidDaemonResponse;
                const message = rpc_error.object.get("message") orelse return error.InvalidDaemonResponse;
                if (message != .string) return error.InvalidDaemonResponse;
                try self.diagnostics.writeStreamingAll(io_mod.getIo(), "reirin acp: ");
                try self.diagnostics.writeStreamingAll(io_mod.getIo(), message.string);
                try self.diagnostics.writeStreamingAll(io_mod.getIo(), "\n");
                return error.FailureReported;
            }
            const result = envelope.get("result") orelse return error.InvalidDaemonResponse;
            if (result != .object) return error.InvalidDaemonResponse;
            return;
        }
    }
};

fn configurationDeadline() anyerror!void {
    try io_mod.getIo().sleep(.fromMilliseconds(3_000), .awake);
}

const configure_success = "{\"jsonrpc\":\"2.0\",\"id\":\"" ++ configure_id ++ "\",\"result\":{}}\n";

const BridgeFixture = struct {
    daemon: [2]endpoint.Stream,
    input: [2]endpoint.Stream,
    output: [2]std.Io.File,
    diagnostics: [2]std.Io.File,
    cfg: Config = testConfig(),
    output_override: ?std.Io.File = null,
    thread: ?std.Thread = null,
    completed: std.Io.Event = .unset,
    failure: ?anyerror = null,

    fn init() !BridgeFixture {
        var daemon = try socketPair();
        errdefer for (&daemon) |*stream| stream.close();
        var input = try socketPair();
        errdefer for (&input) |*stream| stream.close();
        const output = try pipe();
        errdefer for (output) |file| file.close(io_mod.getIo());
        return .{ .daemon = daemon, .input = input, .output = output, .diagnostics = try pipe() };
    }

    fn deinit(self: *BridgeFixture) void {
        self.daemon[0].interrupt();
        self.daemon[1].interrupt();
        if (self.thread) |thread| thread.join();
        for (&self.daemon) |*stream| stream.close();
        for (&self.input) |*stream| stream.close();
        for (self.output) |file| file.close(io_mod.getIo());
        for (self.diagnostics) |file| file.close(io_mod.getIo());
    }

    fn start(self: *BridgeFixture) !void {
        self.thread = try io_mod.spawnThread(.{}, worker, .{self});
    }

    fn worker(self: *BridgeFixture) void {
        runWithTransport(std.testing.allocator, self.cfg, &self.daemon[0], .{
            .input = .{ .handle = self.input[0].native.socket.handle, .flags = .{ .nonblocking = false } },
            .output = self.output_override orelse self.output[1],
            .diagnostics = self.diagnostics[1],
        }) catch |err| {
            self.failure = err;
        };
        self.completed.set(io_mod.getIo());
    }

    fn finish(self: *BridgeFixture) !void {
        try self.completed.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        self.thread.?.join();
        self.thread = null;
        if (self.failure) |err| return err;
    }

    fn readConfiguration(self: *BridgeFixture) !std.json.Parsed(std.json.Value) {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(std.testing.allocator);
        var buffer: [4096]u8 = undefined;
        while (true) {
            try waitReadable(self.daemon[1].native.socket.handle);
            const count = try self.daemon[1].read(&buffer);
            if (count == 0) return error.UnexpectedEof;
            if (line.items.len + count > max_frame_bytes) return error.ConfigurationTooLarge;
            try line.appendSlice(std.testing.allocator, buffer[0..count]);
            if (std.mem.findScalar(u8, buffer[0..count], '\n')) |newline| {
                try std.testing.expectEqual(count - 1, newline);
                return std.json.parseFromSlice(std.json.Value, std.testing.allocator, line.items, .{ .allocate = .alloc_always });
            }
        }
    }

    fn endInput(self: *BridgeFixture) !void {
        try self.input[1].native.shutdown(io_mod.getIo(), .send);
    }

    fn endDaemon(self: *BridgeFixture) !void {
        try self.daemon[1].native.shutdown(io_mod.getIo(), .send);
    }

    fn expectInput(self: *BridgeFixture, expected: []const u8) !void {
        const file: std.Io.File = .{ .handle = self.daemon[1].native.socket.handle, .flags = .{ .nonblocking = false } };
        try expectBytes(file, expected);
    }

    fn expectBytes(file: std.Io.File, expected: []const u8) !void {
        var buffer: [4096]u8 = undefined;
        var offset: usize = 0;
        while (offset < expected.len) {
            try waitReadable(file.handle);
            const count = try file.readStreaming(io_mod.getIo(), &.{buffer[0..@min(buffer.len, expected.len - offset)]});
            if (count == 0) return error.UnexpectedEof;
            try std.testing.expectEqualSlices(u8, expected[offset..][0..count], buffer[0..count]);
            offset += count;
        }
    }

    fn fillOutput(self: *BridgeFixture) !usize {
        const handle = self.output[1].handle;
        const nonblocking: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
        if (std.c.fcntl(handle, std.c.F.SETFL, nonblocking) < 0) return error.FcntlFailed;
        defer _ = std.c.fcntl(handle, std.c.F.SETFL, @as(c_int, 0));
        const bytes: [4096]u8 = @splat('p');
        var count: usize = 0;
        while (true) {
            const written = std.c.write(handle, &bytes, bytes.len);
            if (written > 0) {
                count += @intCast(written);
                continue;
            }
            switch (std.c.errno(written)) {
                .INTR => continue,
                .AGAIN => return count,
                else => return error.WriteFailed,
            }
        }
    }

    fn waitReadable(handle: std.c.fd_t) !void {
        var descriptors = [_]std.posix.pollfd{.{ .fd = handle, .events = std.posix.POLL.IN, .revents = 0 }};
        while (true) {
            const count = std.c.poll(&descriptors, descriptors.len, 5_000);
            if (count > 0) return;
            if (count == 0) return error.TestReadTimeout;
            if (std.c.errno(count) != .INTR) return error.PollFailed;
        }
    }

    fn socketPair() ![2]endpoint.Stream {
        var handles: [2]std.c.fd_t = undefined;
        if (std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &handles) != 0) return error.SocketPairFailed;
        return .{
            .{ .native = .{ .socket = .{ .handle = handles[0], .address = .{ .ip4 = .loopback(0) } } } },
            .{ .native = .{ .socket = .{ .handle = handles[1], .address = .{ .ip4 = .loopback(0) } } } },
        };
    }

    fn pipe() ![2]std.Io.File {
        var handles: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&handles) != 0) return error.PipeFailed;
        return .{
            .{ .handle = handles[0], .flags = .{ .nonblocking = false } },
            .{ .handle = handles[1], .flags = .{ .nonblocking = false } },
        };
    }

    fn testConfig() Config {
        return .{
            .default_model = "",
            .default_agent_step_limit = 0,
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .gateway_models_path = "",
            .provider_set = .{},
            .prompt_policy = .{ .system_prompt = "" },
            .ignored_list_entries = &.{},
            .max_list_entries = 0,
            .max_read_file_bytes = 0,
            .max_read_file_lines = 0,
            .max_read_file_line_len = 0,
            .max_command_output_bytes = 0,
            .max_tool_result_bytes = 0,
            .context_registry = .{ .default_provider = @import("../workspace/context_contract.zig").empty_provider },
            .mode_registry = .{ .default_mode_id = "" },
        };
    }
};

test "ACP bridge preserves startup options and duplex replies under stdout backpressure" {
    try test_tier.requireSlow();
    if (comptime @import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos)
        return test_tier.skip(.platform_unsupported, "requires POSIX socket pairs and pipes");
    const alloc = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("ACP_BRIDGE_TEST", "quoted \"value\"\nline");
    try environment.put("PWD", "stale-inherited-workspace");
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const log_path = try std.fs.path.join(alloc, &.{ workspace, "trace.jsonl" });
    defer alloc.free(log_path);
    const directory = try std.fs.path.join(alloc, &.{ workspace, "extra" });
    defer alloc.free(directory);
    var fixture = try BridgeFixture.init();
    defer fixture.deinit();
    fixture.cfg.workspace_root_override = workspace;
    fixture.cfg.model_override = "local:bridge-model";
    fixture.cfg.launch.permission_mode = .auto;
    fixture.cfg.log_file = "trace.jsonl";
    fixture.cfg.locale = "ja";
    fixture.cfg.additional_directories = &.{"extra"};
    fixture.cfg.saved_directories_suppressed = true;
    fixture.cfg.context_limit_overrides = &.{
        .{ .name = .skill_file_bytes, .value = .{ .bytes = 1 } },
        .{ .name = .skill_file_bytes, .value = .{ .bytes = 4096 } },
        .{ .name = .mcp_description_bytes, .value = .off },
    };
    try fixture.start();
    const initialize = " {\"jsonrpc\": \"2.0\", \"id\":\"client-id\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"unknown\":true}}\r\n";
    try fixture.input[1].writeAll(initialize);
    var configured = try fixture.readConfiguration();
    defer configured.deinit();
    try std.testing.expectEqualStrings("_reirin/connection/configure", configured.value.object.get("method").?.string);
    const params = configured.value.object.get("params").?.object;
    try std.testing.expectEqualStrings("quoted \"value\"\nline", params.get("environment").?.object.get("ACP_BRIDGE_TEST").?.string);
    try std.testing.expectEqualStrings(workspace, params.get("environment").?.object.get("PWD").?.string);
    try std.testing.expectEqual(@as(usize, 2), params.get("environment").?.object.count());
    try std.testing.expectEqualStrings("stale-inherited-workspace", environment.get("PWD").?);
    try std.testing.expectEqualStrings("local:bridge-model", params.get("model").?.string);
    try std.testing.expectEqualStrings("auto", params.get("permission_mode").?.string);
    try std.testing.expectEqualStrings(log_path, params.get("log_file").?.string);
    try std.testing.expectEqualStrings(directory, params.get("additional_workspace_dirs").?.array.items[0].string);
    try std.testing.expect(params.get("no_additional_dirs").?.bool);
    try std.testing.expectEqualStrings("ja", params.get("locale").?.string);
    try std.testing.expectEqual(@as(i64, 4096), params.get("context_limits").?.object.get("skill_file_bytes").?.integer);
    try std.testing.expectEqualStrings("off", params.get("context_limits").?.object.get("mcp_description_bytes").?.string);

    const outbound = "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"session/request_permission\",\"params\":{}}\r\n";
    try fixture.daemon[1].writeAll(configure_success ++ outbound);
    try fixture.expectInput(initialize);
    try BridgeFixture.expectBytes(fixture.output[0], outbound);
    const filled = try fixture.fillOutput();
    const payload: [4 * buffer_bytes + 1]u8 = @splat('x');
    const Producer = struct {
        stream: *endpoint.Stream,
        bytes: []const u8,
        started: std.Io.Event = .unset,
        failure: ?anyerror = null,

        fn send(self: *@This()) void {
            self.started.set(io_mod.getIo());
            self.stream.writeAll(self.bytes) catch |err| {
                self.failure = err;
            };
        }
    };
    var producer: Producer = .{ .stream = &fixture.daemon[1], .bytes = &payload };
    const producer_thread = try io_mod.spawnThread(.{}, Producer.send, .{&producer});
    var producer_joined = false;
    defer if (!producer_joined) {
        fixture.daemon[1].interrupt();
        producer_thread.join();
    };
    try producer.started.wait(io_mod.getIo());
    const client_reply = "{\"jsonrpc\":\"2.0\",\"id\":\"" ++ configure_id ++ "\",\"result\":null}\n{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{}}\n";
    try fixture.input[1].writeAll(client_reply);
    // Reaching the daemon before stdout is drained proves cancellation and
    // outbound-request replies do not queue behind the blocked output pump.
    try fixture.expectInput(client_reply);
    const padding: [4096]u8 = @splat('p');
    var remaining = filled;
    while (remaining != 0) {
        const count = @min(remaining, padding.len);
        try BridgeFixture.expectBytes(fixture.output[0], padding[0..count]);
        remaining -= count;
    }
    try BridgeFixture.expectBytes(fixture.output[0], &payload);
    producer_thread.join();
    producer_joined = true;
    if (producer.failure) |err| return err;
    try fixture.endInput();
    try fixture.expectInput(eof_notification);
    const final_response = "{\"jsonrpc\":\"2.0\",\"id\":\"client-id\",\"result\":{\"protocolVersion\":1}}\n";
    try fixture.daemon[1].writeAll(final_response);
    try fixture.endDaemon();
    try BridgeFixture.expectBytes(fixture.output[0], final_response);
    try fixture.finish();
}

test "ACP bridge drains an initialize response after piped stdin EOF" {
    try test_tier.requireSlow();
    if (comptime @import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos)
        return test_tier.skip(.platform_unsupported, "requires POSIX socket pairs and pipes");
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    try environment.put("PWD", "stale-inherited-workspace");
    const workspace = try io_mod.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(workspace);
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    for ([_]bool{ true, false }) |trailing_newline| {
        var fixture = try BridgeFixture.init();
        defer fixture.deinit();
        try fixture.start();
        const initialize = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}\n";
        const wire = if (trailing_newline) initialize else initialize[0 .. initialize.len - 1];
        try fixture.input[1].writeAll(wire[0..17]);
        try fixture.input[1].writeAll(wire[17..]);
        try fixture.endInput();
        var configured = try fixture.readConfiguration();
        defer configured.deinit();
        const params = configured.value.object.get("params").?.object;
        try std.testing.expectEqualStrings(workspace, params.get("environment").?.object.get("PWD").?.string);
        try std.testing.expect(!params.contains("model"));
        try std.testing.expect(!params.contains("context_limits"));
        try std.testing.expect(!params.contains("additional_workspace_dirs"));
        try std.testing.expect(!params.contains("no_additional_dirs"));
        try fixture.daemon[1].writeAll(configure_success);
        try fixture.expectInput(initialize ++ eof_notification);
        const response = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1}}\n";
        try fixture.daemon[1].writeAll(response);
        try fixture.endDaemon();
        try BridgeFixture.expectBytes(fixture.output[0], response);
        try fixture.finish();
    }
}

test "ACP bridge daemon EOF and stdout failure release a blocked stdin reader" {
    try test_tier.requireSlow();
    if (comptime @import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos)
        return test_tier.skip(.platform_unsupported, "requires POSIX socket pairs and pipes");
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    for ([_]bool{ false, true }) |fail_stdout| {
        var fixture = try BridgeFixture.init();
        defer fixture.deinit();
        if (fail_stdout) fixture.output_override = fixture.output[0];
        try fixture.start();
        var configured = try fixture.readConfiguration();
        defer configured.deinit();
        try fixture.daemon[1].writeAll(configure_success ++ "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":null}\n");
        if (fail_stdout) {
            try std.testing.expectError(error.NotOpenForWriting, fixture.finish());
        } else {
            try fixture.endDaemon();
            try BridgeFixture.expectBytes(fixture.output[0], "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":null}\n");
            try fixture.finish();
        }
    }
}

test "ACP bridge configuration failures stay off stdout and never forward client input" {
    try test_tier.requireSlow();
    if (comptime @import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos)
        return test_tier.skip(.platform_unsupported, "requires POSIX socket pairs and pipes");
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    const cases = .{
        .{ "{\"jsonrpc\":\"2.0\",\"id\":\"" ++ configure_id ++ "\",\"error\":{\"code\":-32000,\"message\":\"設定が無効です\",\"data\":{\"code\":\"invalid_params\"}}}\n", error.FailureReported, "reirin acp: 設定が無効です\n" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":\"wrong-id\",\"result\":{}}\n", error.InvalidDaemonResponse, "" },
    };
    inline for (cases) |case| {
        var fixture = try BridgeFixture.init();
        defer fixture.deinit();
        try fixture.start();
        try fixture.input[1].writeAll("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}\n");
        var configured = try fixture.readConfiguration();
        defer configured.deinit();
        try fixture.daemon[1].writeAll(case[0]);
        try std.testing.expectError(case[1], fixture.finish());
        try BridgeFixture.expectBytes(fixture.diagnostics[0], case[2]);
        var buffer: [1]u8 = undefined;
        try std.testing.expectEqual(@as(usize, 0), try fixture.daemon[1].read(&buffer));
        var descriptors = [_]std.posix.pollfd{.{ .fd = fixture.output[0].handle, .events = std.posix.POLL.IN, .revents = 0 }};
        try std.testing.expectEqual(@as(c_int, 0), std.c.poll(&descriptors, descriptors.len, 0));
    }
}

test "ACP bridge reports an unsafe daemon directory as an actionable line, not an error name" {
    try test_tier.requireSlow();
    if (comptime @import("builtin").os.tag != .linux and @import("builtin").os.tag != .macos)
        return test_tier.skip(.platform_unsupported, "requires POSIX pipes");
    const alloc = std.testing.allocator;
    var environment: std.process.Environ.Map = .init(alloc);
    defer environment.deinit();
    try environment.put("HOME", "/home/alice");
    var scope = io_mod.bindEnvironment(&environment);
    defer scope.deinit();
    var pipe: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&pipe) != 0) return error.PipeFailed;
    const reader: std.Io.File = .{ .handle = pipe[0], .flags = .{ .nonblocking = false } };
    const writer: std.Io.File = .{ .handle = pipe[1], .flags = .{ .nonblocking = false } };
    defer reader.close(io_mod.getIo());
    var cfg = BridgeFixture.testConfig();
    cfg.locale = "en";
    try std.testing.expectEqual(error.FailureReported, reportStartupFailure(alloc, cfg, error.DaemonDirectoryUnsafe, writer));
    try std.testing.expectEqual(error.Unexpected, reportStartupFailure(alloc, cfg, error.Unexpected, writer));
    writer.close(io_mod.getIo());
    var buffer: [1024]u8 = undefined;
    var count: usize = 0;
    while (true) {
        const n = try std.posix.read(reader.handle, buffer[count..]);
        if (n == 0) break;
        count += n;
    }
    const text = buffer[0..count];
    const temporary_root = if (@import("builtin").os.tag == .macos) "/private/tmp" else "/tmp";
    try std.testing.expect(std.mem.startsWith(u8, text, "reirin acp: the daemon runtime directory " ++ temporary_root ++ "/reirin-daemon-"));
    try std.testing.expect(std.mem.endsWith(u8, text, "then retry\n"));
    try std.testing.expect(std.mem.find(u8, text, "DaemonDirectoryUnsafe") == null);
}
