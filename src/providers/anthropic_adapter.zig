//! Configured-provider adapter for the Anthropic Messages API
//! (`{base_url}/v1/messages`, SSE). The wire codec lives in
//! `anthropic_protocol.zig`; transport, credentials, and the metadata catalog
//! come from `configured_http.zig`.
const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../core/shared/mem_utils.zig");
const codec = @import("anthropic_protocol.zig");
const http = @import("configured_http.zig");
const definitions = @import("../core/config/configured_provider.zig");
const streams = @import("../core/agent/stream_provider.zig");
const models_dev = @import("../core/providers/models_dev.zig");
const client_mod = @import("client.zig");
const types = @import("../core/shared/types.zig");
const Allocator = std.mem.Allocator;

pub const api_version = "2023-06-01";
const protocol_headers = [_]std.http.Header{.{ .name = "anthropic-version", .value = api_version }};
const computer_beta_headers = protocol_headers ++ [_]std.http.Header{.{ .name = "anthropic-beta", .value = "computer-use-2025-11-24" }};

pub fn build(raw: ?*anyopaque, alloc: Allocator, raw_request: streams.RequestData) ![]u8 {
    const definition = http.definition_at(raw);
    var vision_slot: http.VisionSlot = undefined;
    const identity = http.bound_identity(definition);
    const request = try http.prepareRequest(raw_request, &vision_slot, identity);
    const default_max_tokens = maxTokens(definition.model(request.model), models_dev.lookup(request.model));
    return codec.build_request(alloc, request, .{ .tool_choice_mode = definition.tool_choice_mode, .provider = &identity, .default_max_tokens = default_max_tokens });
}

/// The Messages API requires max_tokens. Configured metadata wins, then the
/// models.dev catalog's real output limit; the small fallback applies only to
/// models neither knows, since a low cap truncates long thinking replies.
fn maxTokens(metadata: ?*const definitions.ModelMetadata, known: ?models_dev.Meta) u32 {
    if (metadata) |m| if (m.max_output_tokens) |limit| return limit;
    if (known) |meta| if (meta.max_output > 0) return meta.max_output;
    return codec.fallback_max_tokens;
}

fn headers(request: streams.ModelRequest) []const std.http.Header {
    return if (request.tools.computer == .anthropic_20251124) &computer_beta_headers else &protocol_headers;
}

/// Context is the borrowed credential, masked out of in-stream error details.
pub fn consume(raw: *anyopaque, alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest) anyerror!streams.Result {
    return http.consumeCodecStream(codec, raw, alloc, reader, request);
}

const Shared = http.Adapter(.{ .build = build, .consume = consume, .select_replay = codec.project_replay, .reasoning_dropped = "associated_calls_removed", .headers = headers });
pub const bundle = Shared.bundle;
pub const project_replay = Shared.project_replay;

const test_functions = [_]@import("../core/tooling/model_tool_schema.zig").FunctionSchema{
    .{ .name = "read_file", .description = "Read a file.", .input_schema = .{
        .properties = &.{.{ .name = "path", .json_type = .string }},
        .required = &.{"path"},
        .additional_properties = false,
    } },
    .{ .name = "shell", .description = "Run a command.", .input_schema = .{
        .properties = &.{.{ .name = "command", .json_type = .string }},
        .required = &.{"command"},
    } },
};

fn admitTest(_: *anyopaque) !void {}

const TestRequestState = struct {
    delivery: streams.DeliveryCertainty = .init(),
    evidence: streams.AttemptEvidence = .{},
    cancelled: std.atomic.Value(bool) = .init(false),
    events: codec.TestEvents = .{},
    computer: @import("../core/config/model_capabilities.zig").Computer = .none,

    fn request(self: *@This(), secret_bytes: []const u8) streams.ModelRequest {
        return .{
            .credential = .{ .direct = .{ .secret_bytes = secret_bytes, .source = .configured } },
            .model = "claude-sonnet-4-5",
            .retry_count = 1,
            .instructions = &.{.{ .role = .system, .content = "be brief" }},
            .messages = &.{.{ .role = .user, .content = "Hi" }},
            .tools = .{ .advertised_names = &.{ "read_file", "shell" }, .advertised_functions = &test_functions, .computer = self.computer },
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &self.delivery,
            .attempt_evidence = &self.evidence,
            .events = self.events.sink(),
            .admission = .{ .context = &self.events, .admit_fn = admitTest },
            .cancel_flag = &self.cancelled,
        };
    }
};

test "anthropic adapter binds replay to endpoint authority and uses metadata max_tokens" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"claude":{"protocol":"anthropic-messages","base_url":"https://api.anthropic.com","auth":{"type":"x-api-key"},"model_metadata":{"claude-sonnet-4-5":{"context_window":200000,"max_output_tokens":64000}}}}
    );
    defer registry.deinit(alloc);
    var changed_registry = try definitions.Registry.parse_json(alloc,
        \\{"claude":{"protocol":"anthropic-messages","base_url":"https://proxy.example","auth":{"type":"x-api-key"}}}
    );
    defer changed_registry.deinit(alloc);
    const definition = registry.get("claude").?;
    const adapter = bundle(definition).agent_stream.?;
    const calls = [_]types.ToolCall{.{ .id = "toolu_1", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" }};
    const replay: types.ProviderReplay = .{
        .source = .{ .provider = bundle(definition).model_catalog.?.provider_id, .model = "claude-sonnet-4-5" },
        .parts_json = "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"t\",\"signature\":\"signed\"}],\"_tool_call_ids\":[\"toolu_1\"]}",
    };
    try std.testing.expect((try adapter.projectReplay(alloc, replay, &calls, false, true)).?.parts_json.ptr == replay.parts_json.ptr);
    try std.testing.expect(try adapter.projectReplay(alloc, replay, &.{}, false, true) == null);
    var state: TestRequestState = .{};
    defer state.events.deinit();
    var request = state.request("unused").data();
    request.messages = &.{
        .{ .role = .user, .content = "Hi" },
        .{ .role = .assistant, .tool_calls = &calls, .provider_replay = replay },
        .{ .role = .tool, .content = "ok", .tool_call_id = "toolu_1" },
    };
    const matching = try adapter.build_request_fn.?(adapter.context, alloc, request);
    defer alloc.free(matching);
    try std.testing.expect(std.mem.find(u8, matching, "\"signature\":\"signed\"") != null);
    try std.testing.expect(std.mem.startsWith(u8, matching, "{\"model\":\"claude-sonnet-4-5\",\"max_tokens\":64000,"));
    const other = bundle(changed_registry.get("claude").?).agent_stream.?;
    const stripped = try other.build_request_fn.?(other.context, alloc, request);
    defer alloc.free(stripped);
    try std.testing.expect(std.mem.find(u8, stripped, "signed") == null);
    try std.testing.expect(std.mem.startsWith(u8, stripped, "{\"model\":\"claude-sonnet-4-5\",\"max_tokens\":8192,"));
}

/// One-connection loopback HTTP server that records the request and replies
/// with fixed bytes.
const TestServer = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server,
    response: []const u8,
    request_bytes: [64 * 1024]u8 = undefined,
    request_len: usize = 0,
    thread: ?std.Thread = null,
    failure: ?anyerror = null,

    fn init(self: *@This(), response: []const u8) !void {
        self.* = .{ .server = undefined, .response = response };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(self.io_backend.io(), .{ .reuse_address = true });
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn deinit(self: *@This()) void {
        if (self.thread) |thread| thread.join();
        self.server.deinit(self.io_backend.io());
    }

    fn join(self: *@This()) !void {
        self.thread.?.join();
        self.thread = null;
        if (self.failure) |err| return err;
    }

    fn request(self: *@This()) []const u8 {
        return self.request_bytes[0..self.request_len];
    }

    fn run(self: *@This()) void {
        self.serve() catch |err| {
            self.failure = err;
        };
    }

    fn serve(self: *@This()) !void {
        const zio = self.io_backend.io();
        var connection = try self.server.accept(zio);
        defer connection.close(zio);
        var socket_buffer: [4096]u8 = undefined;
        var reader = connection.reader(zio, &socket_buffer);
        while (!std.mem.endsWith(u8, self.request(), "\r\n\r\n")) {
            if (self.request_len == self.request_bytes.len) return error.TestRequestTooLarge;
            self.request_bytes[self.request_len] = try reader.interface.takeByte();
            self.request_len += 1;
        }
        var lines = std.mem.splitSequence(u8, self.request(), "\r\n");
        var body_len: usize = 0;
        while (lines.next()) |line| {
            const prefix = "content-length:";
            if (line.len >= prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix))
                body_len = try std.fmt.parseInt(usize, std.mem.trim(u8, line[prefix.len..], " \t"), 10);
        }
        if (body_len > self.request_bytes.len - self.request_len) return error.TestRequestTooLarge;
        try reader.interface.readSliceAll(self.request_bytes[self.request_len..][0..body_len]);
        self.request_len += body_len;
        try client_mod.writeLoopbackGatewayBytes(zio, connection, self.response);
    }
};

fn runLoopback(alloc: Allocator, port: u16, state: *TestRequestState, auth: []const u8, secret_bytes: []const u8) !streams.Result {
    const providers = try std.fmt.allocPrint(alloc,
        \\{{"claude":{{"protocol":"anthropic-messages","base_url":"http://127.0.0.1:{d}","auth":{s}}}}}
    , .{ port, auth });
    defer mem_utils.free(alloc, providers);
    var registry = try definitions.Registry.parse_json(alloc, providers);
    defer registry.deinit(alloc);
    const adapter = bundle(registry.get("claude").?).agent_stream.?;
    return adapter.stream(alloc, state.request(secret_bytes));
}

const x_api_key_auth = "{\"type\":\"x-api-key\"}";

test "anthropic adapter streams end-to-end against a loopback Messages endpoint" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var server: TestServer = undefined;
    try server.init("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++ codec.test_sse_transcript);
    defer server.deinit();
    var state: TestRequestState = .{};
    defer state.events.deinit();
    var result = try runLoopback(alloc, server.server.socket.address.getPort(), &state, x_api_key_auth, "sk-ant-live");
    defer result.deinit(alloc);
    try server.join();
    const completion = result.completed.completion;
    try std.testing.expectEqualStrings("Checking", completion.content.?);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqualStrings(codec.test_transcript_replay, completion.provider_state_json.?);
    try std.testing.expectEqualStrings(codec.test_transcript_events, state.events.log.items);
    const sent = server.request();
    try std.testing.expect(std.mem.startsWith(u8, sent, "POST /v1/messages HTTP/1.1\r\n"));
    try std.testing.expect(std.ascii.findIgnoreCase(sent, "x-api-key: sk-ant-live\r\n") != null);
    try std.testing.expect(std.ascii.findIgnoreCase(sent, "anthropic-version: 2023-06-01\r\n") != null);
    try std.testing.expect(std.ascii.findIgnoreCase(sent, "accept: text/event-stream\r\n") != null);
    try std.testing.expect(std.ascii.findIgnoreCase(sent, "content-type: application/json\r\n") != null);
    try std.testing.expect(std.ascii.findIgnoreCase(sent, "authorization:") == null);
    try std.testing.expect(std.mem.find(u8, sent, "\r\n\r\n{\"model\":\"claude-sonnet-4-5\",\"max_tokens\":8192,\"stream\":true,\"system\":[{\"type\":\"text\",\"text\":\"be brief\",\"cache_control\":{\"type\":\"ephemeral\"}}]") != null);
}

test "anthropic adapter maps non-200 and in-stream errors with redaction" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    {
        const body = "{\"type\":\"error\",\"error\":{\"type\":\"rate_limit_error\",\"message\":\"slow down sk-ant-secret\"}}";
        var server: TestServer = undefined;
        try server.init(std.fmt.comptimePrint("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 7\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) ++ body);
        defer server.deinit();
        var state: TestRequestState = .{};
        defer state.events.deinit();
        var result = try runLoopback(alloc, server.server.socket.address.getPort(), &state, x_api_key_auth, "sk-ant-secret");
        defer result.deinit(alloc);
        try server.join();
        try std.testing.expectEqual(streams.FailureKind.rate_limited, result.failed.kind);
        try std.testing.expectEqual(@as(?u64, 7), result.failed.retry_after_seconds);
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "sk-ant-secret") == null);
        try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "slow down") != null);
    }
    {
        var server: TestServer = undefined;
        try server.init("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++
            "event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded sk-ant-secret\"}}\n\n");
        defer server.deinit();
        var state: TestRequestState = .{};
        defer state.events.deinit();
        var result = try runLoopback(alloc, server.server.socket.address.getPort(), &state, "{\"type\":\"bearer\"}", "sk-ant-secret");
        defer result.deinit(alloc);
        try server.join();
        const completion = result.completed.completion;
        try std.testing.expectEqual(types.ProviderFinishReason.provider_error, completion.finish_reason.?);
        try std.testing.expect(completion.provider_failure_cause == null);
        try std.testing.expect(std.mem.find(u8, completion.provider_failure_detail.?, "sk-ant-secret") == null);
        try std.testing.expect(std.mem.find(u8, completion.provider_failure_detail.?, "Overloaded") != null);
        const sent = server.request();
        try std.testing.expect(std.ascii.findIgnoreCase(sent, "authorization: Bearer sk-ant-secret\r\n") != null);
        try std.testing.expect(std.ascii.findIgnoreCase(sent, "x-api-key:") == null);
    }
}

test "anthropic adapter reports HTTP 200 proxy JSON instead of an unfinished stream" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const body = "{\"error\":{\"message\":\"unsupported thinking signature fixture-token\"}}";
    var server: TestServer = undefined;
    try server.init("HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nConnection: close\r\n\r\n" ++ body);
    defer server.deinit();
    var state: TestRequestState = .{};
    defer state.events.deinit();
    var result = try runLoopback(alloc, server.server.socket.address.getPort(), &state, x_api_key_auth, "fixture-token");
    defer result.deinit(alloc);
    try server.join();
    try std.testing.expectEqual(std.meta.Tag(streams.Result).failed, std.meta.activeTag(result));
    try std.testing.expectEqual(@as(?std.http.Status, .ok), result.failed.http_status);
    try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "unsupported thinking signature") != null);
    try std.testing.expect(std.mem.find(u8, result.failed.detail.?, "fixture-token") == null);
    try std.testing.expectEqualStrings("", state.events.log.items);
}

test "anthropic adapter sends computer beta only for the legacy computer version" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]@import("../core/config/model_capabilities.zig").Computer{ .none, .anthropic_toolset, .anthropic_20251124 }) |computer| {
        var server: TestServer = undefined;
        try server.init("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++ codec.test_sse_transcript);
        defer server.deinit();
        var state: TestRequestState = .{ .computer = computer };
        defer state.events.deinit();
        var result = try runLoopback(alloc, server.server.socket.address.getPort(), &state, x_api_key_auth, "sk-ant-native");
        defer result.deinit(alloc);
        try server.join();
        const sent = server.request();
        try std.testing.expect(std.ascii.findIgnoreCase(sent, "anthropic-version: 2023-06-01\r\n") != null);
        if (computer == .anthropic_20251124) {
            try std.testing.expect(std.ascii.findIgnoreCase(sent, "anthropic-beta: computer-use-2025-11-24\r\n") != null);
            try std.testing.expect(std.mem.find(u8, sent, "\"type\":\"computer_20251124\",\"name\":\"computer\",\"display_width_px\":1024,\"display_height_px\":768") != null);
        } else {
            try std.testing.expect(std.ascii.findIgnoreCase(sent, "anthropic-beta:") == null);
            if (computer == .anthropic_toolset) try std.testing.expect(std.mem.find(u8, sent, "{\"type\":\"computer_toolset_20260801\"},") != null);
        }
    }
}
