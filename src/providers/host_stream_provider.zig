const std = @import("std");
const mem_utils = @import("../core/shared/mem_utils.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const provider_set = @import("../core/providers/provider_set.zig");
const Definition = @import("../core/config/configured_provider.zig").Definition;
const configured_http = @import("configured_http.zig");
const chat_completions = @import("chat_completions.zig");
const responses_adapter = @import("responses_adapter.zig");
const anthropic_adapter = @import("anthropic_adapter.zig");
const telemetry = @import("../core/telemetry/telemetry.zig");
const test_env = @import("../core/shared/test_env.zig");

const Allocator = std.mem.Allocator;
const cooperative_pulse_interval_ms = 50;

pub const Transport = struct {
    context: ?*anyopaque,
    open_fn: *const fn (?*anyopaque, []const u8, []const u8, []const u8, []const u8) anyerror!i32,
    status_fn: *const fn (?*anyopaque, i32, *u16) i32,
    next_fn: *const fn (?*anyopaque, i32, []u8) i32,
    close_fn: *const fn (?*anyopaque, i32) void,
    /// Shares the transport context so hosts and tests can supply its clock.
    now_fn: *const fn (?*anyopaque) std.Io.Clock.Timestamp = awakeNow,

    fn awakeNow(_: ?*anyopaque) std.Io.Clock.Timestamp {
        return std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    }

    fn now(self: Transport) std.Io.Clock.Timestamp {
        return self.now_fn(self.context);
    }

    fn open(self: Transport, method: []const u8, url: []const u8, headers: []const u8, body: []const u8) !i32 {
        return self.open_fn(self.context, method, url, headers, body);
    }

    fn status(self: Transport, handle: i32, status_out: *u16) i32 {
        return self.status_fn(self.context, handle, status_out);
    }

    fn next(self: Transport, handle: i32, out: []u8) i32 {
        return self.next_fn(self.context, handle, out);
    }

    fn close(self: Transport, handle: i32) void {
        self.close_fn(self.context, handle);
    }
};

/// Upper bound on distinct configured definitions one host serves; matches
/// the configured-provider registry limit.
const max_routes = 32;
const max_error_detail_bytes = 64 * 1024;

/// Host-managed transport for configured providers. The core serializes the
/// configured protocol's request (URL, protocol headers, body) and decodes the
/// SSE response with that protocol's reducer; the host performs the HTTP
/// exchange and attaches the credential named by `auth`. Secrets never enter
/// the core. Must not move after `factory()` is called.
pub const Host = struct {
    transport: Transport,
    mutex: std.Io.Mutex = .init,
    routes: [max_routes]Route = undefined,
    route_count: usize = 0,

    pub fn init(transport: Transport) Host {
        return .{ .transport = transport };
    }

    pub fn factory(self: *Host) provider_set.ConfiguredFactory {
        return .{ .context = self, .bundle_fn = bundleFor };
    }

    fn route(self: *Host, definition: *const Definition) ?*Route {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.routes[0..self.route_count]) |*existing| {
            if (existing.definition == definition) return existing;
        }
        if (self.route_count == max_routes) return null;
        self.routes[self.route_count] = .{ .host = self, .definition = definition };
        self.route_count += 1;
        return &self.routes[self.route_count - 1];
    }
};

const Route = struct {
    host: *Host,
    definition: *const Definition,
};

fn bundleFor(raw: *anyopaque, definition: *const Definition) provider_set.Bundle {
    const host: *Host = @ptrCast(@alignCast(raw));
    const route = host.route(definition) orelse return .{};
    const definition_context: *anyopaque = @ptrCast(@constCast(definition));
    return .{
        .agent_stream = .{
            .context = route,
            .stream_fn = stream,
            .name = definition.id,
            .provider_id = configured_http.bound_identity(definition),
            .build_request_fn = buildRequest,
            .project_replay_fn = switch (definition.protocol) {
                .@"openai-chat-completions" => chat_completions.project_replay,
                .@"openai-responses" => responses_adapter.project_replay,
                .@"anthropic-messages" => anthropic_adapter.project_replay,
            },
        },
        .model_catalog = .{
            .context = definition_context,
            .fetch_fn = configured_http.fetch_catalog,
            .lookup_cached_fn = configured_http.lookup_cached_catalog,
            .lookup_capabilities_fn = configured_http.lookup_capabilities,
            .provider_id = configured_http.bound_identity(definition),
        },
        .cli_model_catalog = .{ .context = definition_context, .fetch_fn = configured_http.fetch_cli_catalog },
    };
}

fn buildRequest(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.RequestData) anyerror![]u8 {
    const route: *Route = @ptrCast(@alignCast(raw.?));
    const context: ?*anyopaque = @ptrCast(@constCast(route.definition));
    return switch (route.definition.protocol) {
        .@"openai-chat-completions" => chat_completions.build(context, alloc, request),
        .@"openai-responses" => responses_adapter.build(context, alloc, request),
        .@"anthropic-messages" => anthropic_adapter.build(context, alloc, request),
    };
}

/// Headers handed to the host: protocol headers plus a non-secret description
/// of the authentication header the host must attach (`auth.type`).
fn writeHostHeaders(alloc: Allocator, definition: *const Definition, telemetry_ctx: telemetry.Context) ![]u8 {
    const Header = struct { name: []const u8, value: []const u8 };
    const Auth = struct { type: []const u8 };
    var headers: std.ArrayList(Header) = .empty;
    defer headers.deinit(alloc);
    try headers.appendSlice(alloc, &.{
        .{ .name = "content-type", .value = "application/json" },
        .{ .name = "accept", .value = "text/event-stream" },
    });
    if (definition.protocol == .@"anthropic-messages") {
        try headers.append(alloc, .{ .name = "anthropic-version", .value = anthropic_adapter.api_version });
    }
    var traceparent_buf: [55]u8 = undefined;
    if (telemetry.traceparent(telemetry_ctx, &traceparent_buf)) |value| {
        try headers.append(alloc, .{ .name = "traceparent", .value = value });
    }
    const auth: ?Auth = switch (definition.auth) {
        .none => null,
        .bearer => .{ .type = "bearer" },
        .x_api_key => .{ .type = "x-api-key" },
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    try std.json.Stringify.value(.{ .headers = headers.items, .auth = auth }, .{}, &out.writer);
    return out.toOwnedSlice();
}

fn stream(raw: ?*anyopaque, alloc: Allocator, request: stream_provider.ModelRequest) anyerror!stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
    const route: *Route = @ptrCast(@alignCast(raw.?));
    const transport = route.host.transport;
    if (deadlineExpired(transport, request.deadline)) return error.Timeout;
    const definition = route.definition;
    const payload = request.prepared_request_body orelse
        try buildRequest(raw, alloc, request.data());
    defer if (request.prepared_request_body == null) mem_utils.free(alloc, payload);
    const url = try definition.endpoint_url(alloc);
    defer mem_utils.free(alloc, url);
    const headers = try writeHostHeaders(alloc, definition, request.trace_ctx);
    defer mem_utils.free(alloc, headers);

    try request.admission.admit();
    request.delivery.markPossiblySent();
    const handle = try transport.open("POST", url, headers, payload);
    if (handle < 0) return error.HostStreamFailed;
    defer transport.close(handle);

    var status_code: u16 = 0;
    while (true) {
        if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (deadlineExpired(transport, request.deadline)) return error.Timeout;
        const status_result = transport.status(handle, &status_code);
        if (status_result == 1) break;
        if (status_result == -2) return error.Cancelled;
        if (status_result < 0) return error.HostStreamFailed;
        try pulse(request.cooperative_pulse);
    }

    const status: std.http.Status = @enumFromInt(status_code);
    request.attempt_evidence.http_status = status;
    if (status != .ok) {
        const detail = try readBody(alloc, transport, handle, request.cancel_flag, request.deadline, request.cooperative_pulse);
        errdefer mem_utils.free(alloc, detail);
        const request_path = if (status == .not_found) blk: {
            const uri = try std.Uri.parse(url);
            break :blk try std.fmt.allocPrint(alloc, "{f}", .{uri.fmt(.{ .path = true })});
        } else null;
        return .{ .failed = .{
            .kind = stream_provider.FailureKind.fromHttpStatus(status),
            .http_status = status,
            .detail = detail,
            .request_path = request_path,
            .ownership = .owned,
        } };
    }

    var reader: HostStreamReader = undefined;
    reader.init(
        transport,
        handle,
        request.cancel_flag,
        request.deadline,
        request.cooperative_pulse,
    );
    // The core holds no secret on host-managed routes, so nothing to redact.
    var no_credential: ?[]const u8 = null;
    const consume_context: *anyopaque = @ptrCast(&no_credential);
    const consumed = switch (definition.protocol) {
        .@"openai-chat-completions" => chat_completions.consume(consume_context, alloc, &reader.interface, request),
        .@"openai-responses" => responses_adapter.consume(consume_context, alloc, &reader.interface, request),
        .@"anthropic-messages" => anthropic_adapter.consume(consume_context, alloc, &reader.interface, request),
    };
    return consumed catch |err| {
        if (request.attempt_evidence.callback_error) |callback_error| return callback_error;
        return switch (err) {
            error.ReadFailed => if (reader.timed_out)
                error.Timeout
            else if (request.cancel_flag.load(.seq_cst) or reader.aborted)
                error.Cancelled
            else
                error.HostStreamFailed,
            else => err,
        };
    };
}

fn pulse(value: ?stream_provider.CooperativePulse) !void {
    if (value) |callback| try callback.pulse();
}

fn deadlineExpired(transport: Transport, deadline: ?std.Io.Clock.Timestamp) bool {
    const value = deadline orelse return false;
    const now = transport.now();
    return !std.Io.Clock.Timestamp.compare(now, .lt, value);
}

fn readBody(
    alloc: Allocator,
    transport: Transport,
    handle: i32,
    cancel_flag: *std.atomic.Value(bool),
    deadline: ?std.Io.Clock.Timestamp,
    cooperative_pulse: ?stream_provider.CooperativePulse,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var chunk: [4096]u8 = undefined;
    while (true) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (deadlineExpired(transport, deadline)) return error.Timeout;
        const count = transport.next(handle, &chunk);
        if (count == -3) {
            try pulse(cooperative_pulse);
            continue;
        }
        if (count == -2) return error.Cancelled;
        if (count < 0) return error.HostStreamFailed;
        if (count == 0) break;
        const len: usize = @intCast(count);
        if (len > max_error_detail_bytes - out.items.len) return error.HostStreamFailed;
        try out.appendSlice(alloc, chunk[0..len]);
    }
    return out.toOwnedSlice(alloc);
}

const HostStreamReader = struct {
    transport: Transport = undefined,
    handle: i32 = -1,
    cancel_flag: *std.atomic.Value(bool) = undefined,
    deadline: ?std.Io.Clock.Timestamp = null,
    cooperative_pulse: ?stream_provider.CooperativePulse = null,
    last_cooperative_pulse: ?std.Io.Clock.Timestamp = null,
    aborted: bool = false,
    timed_out: bool = false,
    buffer: [16 * 1024]u8 = undefined,
    interface: std.Io.Reader = undefined,

    fn init(
        self: *@This(),
        transport: Transport,
        handle: i32,
        cancel_flag: *std.atomic.Value(bool),
        deadline: ?std.Io.Clock.Timestamp,
        cooperative_pulse: ?stream_provider.CooperativePulse,
    ) void {
        self.* = .{
            .transport = transport,
            .handle = handle,
            .cancel_flag = cancel_flag,
            .deadline = deadline,
            .cooperative_pulse = cooperative_pulse,
            .last_cooperative_pulse = if (cooperative_pulse != null)
                transport.now()
            else
                null,
        };
        self.interface = .{ .vtable = &.{ .stream = streamReader, .readVec = readVec }, .buffer = &self.buffer, .seek = 0, .end = 0 };
    }

    fn readVec(reader: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *@This() = @alignCast(@fieldParentPtr("interface", reader));
        if (self.cancel_flag.load(.seq_cst)) return self.abortRead();
        for (data) |dest| if (dest.len > 0) return self.readHost(dest);
        const dest = reader.buffer[reader.end..];
        if (dest.len == 0) return 0;
        const count = try self.readHost(dest);
        reader.end += count;
        return 0;
    }

    fn abortRead(self: *@This()) std.Io.Reader.Error {
        self.aborted = true;
        return error.ReadFailed;
    }

    fn abortDeadline(self: *@This()) std.Io.Reader.Error {
        self.timed_out = true;
        return error.ReadFailed;
    }

    fn pulseAt(self: *@This(), now: std.Io.Clock.Timestamp) !void {
        self.last_cooperative_pulse = now;
        try pulse(self.cooperative_pulse);
    }

    fn pulseIfDueAt(self: *@This(), now: std.Io.Clock.Timestamp) !void {
        const last_pulse = self.last_cooperative_pulse.?;
        const elapsed_ms = last_pulse.durationTo(now).raw.toMilliseconds();
        if (elapsed_ms < cooperative_pulse_interval_ms) return;
        try self.pulseAt(now);
    }

    fn readHost(self: *@This(), dest: []u8) std.Io.Reader.Error!usize {
        while (true) {
            if (self.cancel_flag.load(.seq_cst)) return self.abortRead();
            if (deadlineExpired(self.transport, self.deadline)) return self.abortDeadline();
            if (self.cooperative_pulse != null) {
                self.pulseIfDueAt(self.transport.now()) catch |err| {
                    @import("../core/telemetry/telemetry.zig").log(.err, "stream", .{}, "host cooperative pulse failed err={s}", .{@errorName(err)});
                    return error.ReadFailed;
                };
            }
            if (self.cancel_flag.load(.seq_cst)) return self.abortRead();
            const count = self.transport.next(self.handle, dest);
            if (count == -3) {
                if (self.cooperative_pulse != null) {
                    self.pulseAt(self.transport.now()) catch |err| {
                        @import("../core/telemetry/telemetry.zig").log(.err, "stream", .{}, "host cooperative pulse failed err={s}", .{@errorName(err)});
                        return error.ReadFailed;
                    };
                }
                continue;
            }
            if (count == -2) return self.abortRead();
            if (count < 0) return error.ReadFailed;
            if (count == 0) return error.EndOfStream;
            return @intCast(count);
        }
    }

    fn streamReader(reader: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const dest = limit.slice(try writer.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const count = try readVec(reader, &data);
        writer.advance(count);
        return count;
    }
};

const HostTestTransport = struct {
    const completion = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"hi\"},\"finish_reason\":null}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";

    definition: Definition = .{ .id = "local", .protocol = .@"openai-chat-completions", .base_url = "https://example.test/v1", .auth = .none },
    url: []u8 = &.{},
    headers: []u8 = &.{},
    body: []u8 = &.{},
    response: []const u8 = completion,
    status_code: u16 = 200,
    offset: usize = 0,
    now_ms: i64 = 0,
    status_wait_until: ?i64 = null,
    body_wait_until: ?i64 = null,
    chunk_times: []const i64 = &.{},
    opens: usize = 0,
    closes: usize = 0,
    pulse_times: [4]i64 = undefined,
    pulse_count: usize = 0,

    fn deinit(self: *HostTestTransport) void {
        std.testing.allocator.free(self.url);
        std.testing.allocator.free(self.headers);
        std.testing.allocator.free(self.body);
    }

    fn from(raw: ?*anyopaque) *HostTestTransport {
        return @ptrCast(@alignCast(raw.?));
    }

    fn open(raw: ?*anyopaque, _: []const u8, url: []const u8, headers: []const u8, body: []const u8) anyerror!i32 {
        const self = from(raw);
        const captured_url = try std.testing.allocator.dupe(u8, url);
        errdefer std.testing.allocator.free(captured_url);
        const captured_headers = try std.testing.allocator.dupe(u8, headers);
        errdefer std.testing.allocator.free(captured_headers);
        const captured_body = try std.testing.allocator.dupe(u8, body);
        self.deinit();
        self.url = captured_url;
        self.headers = captured_headers;
        self.body = captured_body;
        self.opens += 1;
        return 1;
    }

    fn status(raw: ?*anyopaque, _: i32, status_out: *u16) i32 {
        const self = from(raw);
        if (self.status_wait_until) |milliseconds| {
            self.now_ms = milliseconds;
            self.status_wait_until = null;
            return 0;
        }
        status_out.* = self.status_code;
        return 1;
    }

    fn next(raw: ?*anyopaque, _: i32, out: []u8) i32 {
        const self = from(raw);
        if (self.body_wait_until) |milliseconds| {
            self.now_ms = milliseconds;
            self.body_wait_until = null;
            return -3;
        }
        var len = @min(out.len, self.response.len - self.offset);
        if (self.offset < self.chunk_times.len) {
            self.now_ms = self.chunk_times[self.offset];
            len = @min(len, 1);
        }
        @memcpy(out[0..len], self.response[self.offset..][0..len]);
        self.offset += len;
        return @intCast(len);
    }

    fn close(raw: ?*anyopaque, _: i32) void {
        from(raw).closes += 1;
    }

    fn now(raw: ?*anyopaque) std.Io.Clock.Timestamp {
        return test_env.awakeTimestamp(from(raw).now_ms);
    }

    fn cooperativePulse(raw: *anyopaque) !void {
        const self = from(raw);
        if (self.pulse_count == self.pulse_times.len) return error.TooManyPulses;
        self.pulse_times[self.pulse_count] = self.now_ms;
        self.pulse_count += 1;
    }

    fn ignore(_: *anyopaque, _: stream_provider.Event) !void {}
    fn admit(_: *anyopaque) !void {}

    fn exchange(self: *HostTestTransport, deadline: ?std.Io.Clock.Timestamp, cooperative_pulse: ?stream_provider.CooperativePulse) !stream_provider.Result {
        var host = Host.init(.{ .context = self, .open_fn = open, .status_fn = status, .next_fn = next, .close_fn = close, .now_fn = now });
        const factory = host.factory();
        const adapter = factory.bundle_fn(factory.context, &self.definition).agent_stream.?;
        var delivery: stream_provider.DeliveryCertainty = .init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var cancelled = std.atomic.Value(bool).init(false);
        return adapter.stream(std.testing.allocator, .{
            .credential = .host_managed,
            .model = "local-model",
            .retry_count = 1,
            .messages = &.{.{ .role = .user, .content = "Hi" }},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = self, .emit_fn = ignore },
            .admission = .{ .context = self, .admit_fn = admit },
            .cancel_flag = &cancelled,
            .deadline = deadline,
            .cooperative_pulse = cooperative_pulse,
        });
    }
};

test "error response bodies are bounded" {
    const alloc = std.testing.allocator;
    const body = try alloc.alloc(u8, max_error_detail_bytes + 1);
    defer alloc.free(body);
    @memset(body, 'x');
    for ([_]usize{ 0, max_error_detail_bytes, max_error_detail_bytes + 1 }) |len| {
        var fake: HostTestTransport = .{ .response = body[0..len], .status_code = 500 };
        defer fake.deinit();
        if (len > max_error_detail_bytes) {
            try std.testing.expectError(error.HostStreamFailed, fake.exchange(null, null));
        } else {
            var result = try fake.exchange(null, null);
            defer result.deinit(alloc);
            try std.testing.expectEqual(stream_provider.FailureKind.server_error, result.failed.kind);
            try std.testing.expectEqual(std.http.Status.internal_server_error, result.failed.http_status.?);
            try std.testing.expectEqualStrings(body[0..len], result.failed.detail.?);
        }
        try std.testing.expectEqual(@as(usize, 1), fake.closes);
    }
}

test "host stream reader stops at its provider deadline" {
    const cases = [_]struct {
        now_ms: i64 = 99,
        status_wait_until: ?i64 = null,
        body_wait_until: ?i64 = null,
        status_code: u16 = 200,
        timed_out: bool = true,
        opens: usize = 1,
    }{
        .{ .timed_out = false },
        .{ .now_ms = 100, .opens = 0 },
        .{ .now_ms = 101, .opens = 0 },
        .{ .status_wait_until = 100 },
        .{ .body_wait_until = 100 },
        .{ .body_wait_until = 100, .status_code = 500 },
    };
    for (cases) |case| {
        var fake: HostTestTransport = .{
            .now_ms = case.now_ms,
            .status_wait_until = case.status_wait_until,
            .body_wait_until = case.body_wait_until,
            .status_code = case.status_code,
        };
        defer fake.deinit();
        const deadline = test_env.awakeTimestamp(100);
        if (case.timed_out) {
            try std.testing.expectError(error.Timeout, fake.exchange(deadline, null));
        } else {
            var result = try fake.exchange(deadline, null);
            defer result.deinit(std.testing.allocator);
            try std.testing.expectEqualStrings("hi", result.completed.completion.content.?);
        }
        try std.testing.expectEqual(case.opens, fake.opens);
        try std.testing.expectEqual(case.opens, fake.closes);
    }
}

test "host stream reader throttles cooperative pulses" {
    var fake: HostTestTransport = .{ .now_ms = 100, .chunk_times = &.{ 149, 150, 199, 200 } };
    defer fake.deinit();
    var result = try fake.exchange(null, .{ .ctx = &fake, .run = HostTestTransport.cooperativePulse });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("hi", result.completed.completion.content.?);
    try std.testing.expectEqualSlices(i64, &.{ 150, 200 }, fake.pulse_times[0..fake.pulse_count]);
}

test "host transport carries configured request and decodes it with the protocol reducer" {
    const alloc = std.testing.allocator;
    var registry = try @import("../core/config/configured_provider.zig").Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:9/v1","auth":{"type":"bearer"}}}
    );
    defer registry.deinit(alloc);
    var fake: HostTestTransport = .{ .definition = registry.get("local").?.* };
    defer fake.deinit();
    var result = try fake.exchange(null, null);
    defer result.deinit(alloc);

    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", fake.url);
    try std.testing.expect(std.mem.find(u8, fake.headers, "\"auth\":{\"type\":\"bearer\"}") != null);
    try std.testing.expect(std.mem.find(u8, fake.headers, "text/event-stream") != null);
    try std.testing.expect(std.mem.find(u8, fake.headers, "{\"name\":\"accept\",\"value\":\"text/event-stream\"}") != null);
    try std.testing.expect(std.mem.find(u8, fake.body, "\"model\":\"local-model\"") != null);
    try std.testing.expectEqualStrings("hi", result.completed.completion.content.?);
}
