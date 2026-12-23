//! `web_search` backed by the configured `search_model`: one private request
//! to that model's provider offering only its hosted search tool, reduced to
//! ordered results, sources, and citations. Chat Completions has no hosted
//! search tool, so such routes are unavailable.
const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../core/shared/mem_utils.zig");
const http = @import("configured_http.zig");
const sse = @import("sse.zig");
const responses_protocol = @import("responses_protocol.zig");
const anthropic_protocol = @import("anthropic_protocol.zig");
const anthropic_adapter = @import("anthropic_adapter.zig");
const definitions = @import("../core/config/configured_provider.zig");
const credentials = @import("../core/auth/credentials.zig");
const streams = @import("../core/agent/stream_provider.zig");
const session_usage = @import("../core/session/session_usage.zig");
const gateway_step = @import("../core/agent/runtime/gateway_step.zig");
const contract = @import("../core/tooling/web_search_contract.zig");
const policy_mod = @import("../core/tooling/web_search_policy.zig");
const web_search_provider = @import("../core/tooling/web_search_provider.zig");
const types = @import("../core/shared/types.zig");
const io = @import("../core/shared/io.zig");
const telemetry = @import("../core/telemetry/telemetry.zig");
const Allocator = std.mem.Allocator;

const system_prompt = "Research the user's query with the web search tool. Preserve every source you rely on: cite URLs for each claim and keep titles intact. Report findings concisely; do not invent sources.";
const max_sse_event_bytes: usize = 16 * 1024 * 1024;

const responses_backend = contract.SearchBackendId{ .value = "openai_responses_web_search" };
const anthropic_backend = contract.SearchBackendId{ .value = "anthropic_web_search_20250305" };
const responses_only = [_]contract.SearchBackendId{responses_backend};
const anthropic_only = [_]contract.SearchBackendId{anthropic_backend};

const hosted_features: contract.BackendCapabilities = .{
    .max_uses = .best_effort,
    .allowed_domains = .pass_through,
    .blocked_domains = .pass_through,
    .ordered_sources = true,
    .usage = true,
    .terminal_incomplete = true,
    .timeout = true,
    .cancellation = true,
    .result_bounds = .post_filter,
};
const backend_policies = [_]policy_mod.BackendPolicy{
    // The Responses web_search tool filters by allow list only.
    .{ .id = responses_backend, .features = blk: {
        var features = hosted_features;
        features.blocked_domains = .unsupported;
        break :blk features;
    } },
    .{ .id = anthropic_backend, .features = hosted_features },
};

pub const provider = web_search_provider.Provider{
    .policy = .{
        .preferred_backends = &.{},
        .backend_policies = &backend_policies,
    },
    .input_overhead_bytes = system_prompt.len,
    .preferred_backends_fn = preferredBackends,
    .execute_fn = execute,
};

fn preferredBackends(_: ?*anyopaque, inputs: web_search_provider.Inputs) !?[]const contract.SearchBackendId {
    const definition = inputs.definition orelse return error.SearchProviderUnavailable;
    return switch (definition.protocol) {
        .@"openai-chat-completions" => error.SearchProviderUnavailable,
        .@"openai-responses" => &responses_only,
        .@"anthropic-messages" => &anthropic_only,
    };
}

const Consumer = struct {
    protocol: definitions.Protocol,
    max_results: usize,
    response: ?contract.ProviderResponse = null,
    usage: types.Usage = .{},

    fn consume(raw: *anyopaque, alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest) anyerror!streams.Result {
        const self: *Consumer = @ptrCast(@alignCast(raw));
        var framing: sse.Reader = .{ .max_event_bytes = max_sse_event_bytes, .first_event_ms = &request.attempt_evidence.first_event_ms };
        defer framing.deinit(alloc);
        switch (self.protocol) {
            .@"openai-chat-completions" => unreachable,
            .@"openai-responses" => {
                var reducer: responses_protocol.HostedSearchReducer = .{};
                defer reducer.deinit(alloc);
                while (try framing.next(alloc, reader, request.cancel_flag)) |data| {
                    try observeSearchEvent(alloc, request.attempt_evidence, data);
                    if (std.mem.eql(u8, data, "[DONE]")) break;
                    if (try reducer.accept(alloc, data)) break;
                }
                if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
                self.response = try reducer.finish(alloc, self.max_results);
            },
            .@"anthropic-messages" => {
                var reducer: anthropic_protocol.HostedSearchReducer = .{};
                defer reducer.deinit(alloc);
                while (try framing.next(alloc, reader, request.cancel_flag)) |data| {
                    try observeSearchEvent(alloc, request.attempt_evidence, data);
                    if (try reducer.accept(alloc, data)) break;
                }
                if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
                self.response = try reducer.finish(alloc, self.max_results);
            },
        }
        const usage = self.response.?.usage orelse types.ToolUsage{};
        self.usage = .{ .input_tokens = usage.input_tokens, .output_tokens = usage.output_tokens };
        return .{ .completed = .{ .completion = .{ .usage = self.usage, .finish_reason = .stop }, .usage = .{ .unavailable = .possibly_billed } } };
    }
};

fn admitAlways(_: *anyopaque) anyerror!void {}
fn ignoreEvent(_: *anyopaque, _: streams.Event) !void {}

/// Hosted reducers do not forward model deltas to tool-progress callbacks.
/// Observe only until both measurements are known; payload bytes never log.
fn observeSearchEvent(alloc: Allocator, evidence: *streams.AttemptEvidence, data: []const u8) !void {
    if (evidence.first_token_ms != null and evidence.responseModel() != null) return;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, data, .{ .allocate = .alloc_if_needed }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return; // The protocol reducer owns malformed-event errors.
    };
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const root = parsed.value.object;
    if (root.get("response") orelse root.get("message")) |message| if (message == .object) {
        if (message.object.get("model")) |model| if (model == .string) evidence.observeResponseModel(model.string);
    };
    const delta = root.get("delta") orelse return;
    const has_token = switch (delta) {
        .string => |text| text.len != 0,
        .object => |fields| blk: {
            inline for (.{ "text", "thinking", "partial_json" }) |key| {
                if (fields.get(key)) |value| if (value == .string and value.string.len != 0) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
    if (has_token and evidence.first_token_ms == null) evidence.first_token_ms = io.milliTimestamp();
}
fn execute(
    _: ?*anyopaque,
    alloc: Allocator,
    inputs: web_search_provider.Inputs,
    request: contract.ProviderRequest,
    on_progress: ?contract.ProgressFn,
    progress_ctx: ?*anyopaque,
) anyerror!contract.ProviderResponse {
    const definition = inputs.definition orelse return error.SearchProviderUnavailable;
    if (definition.protocol == .@"openai-chat-completions") return error.SearchProviderUnavailable;
    if (inputs.model.len == 0) return error.SearchProviderUnavailable;
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    var loaded: ?credentials.Credential = null;
    defer if (loaded) |*credential| credential.deinit(alloc);
    const token: []const u8 = inputs.credential orelse blk: {
        loaded = try credentials.loadDefinitionCredential(alloc, definition.*) orelse return error.MissingConfiguredProviderCredential;
        break :blk loaded.?.token;
    };

    var body: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&body);
    const hosted: contract.HostedSearchRequest = .{
        .model = inputs.model,
        .instructions = system_prompt,
        .query = request.query,
        .allowed_domains = request.allowed_domains,
        .blocked_domains = request.blocked_domains,
        .max_uses = request.max_uses,
        .max_output_tokens = request.max_output_tokens,
    };
    const headers: []const std.http.Header = switch (definition.protocol) {
        .@"openai-chat-completions" => unreachable,
        .@"openai-responses" => blk: {
            try responses_protocol.writeHostedSearchRequest(&body.writer, hosted);
            break :blk &.{};
        },
        .@"anthropic-messages" => blk: {
            try anthropic_protocol.write_hosted_search_request(&body.writer, hosted);
            break :blk &.{.{ .name = "anthropic-version", .value = anthropic_adapter.api_version }};
        },
    };

    if (on_progress) |progress| try progress(progress_ctx orelse return error.MissingProgressContext, .{ .query_update = request.query });

    var delivery: streams.DeliveryCertainty = .init();
    var evidence: streams.AttemptEvidence = .{};
    var event_context: u8 = 0;
    var admission_context: u8 = 0;
    var consumer: Consumer = .{ .protocol = definition.protocol, .max_results = request.max_results };
    errdefer if (consumer.response) |*response| response.deinit(alloc);
    var model_request: streams.ModelRequest = .{
        .credential = .{ .direct = .{ .secret_bytes = token, .source = .configured } },
        .model = inputs.model,
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .none,
        .provider_options = .{},
        .prepared_request_body = body.written(),
        .trace_ctx = request.telemetry_ctx,
        .content_capture_limit = request.max_output_chars,
        .deadline = io.awakeDeadlineAfterMs(request.timeout_ms),
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &event_context, .emit_fn = ignoreEvent },
        .admission = .{ .context = &admission_context, .admit_fn = admitAlways },
        .cancel_flag = @constCast(request.cancel_flag),
    };
    const resolved_token = try http.resolveToken(definition, model_request);
    var span_name_buf: [definitions.max_model_bytes + 5]u8 = undefined;
    const span_name = try std.fmt.bufPrint(&span_name_buf, "chat {s}", .{inputs.model});
    var provider_span: telemetry.Span = undefined;
    gateway_step.startProviderSpan(&provider_span, span_name, model_request, definition.id);
    provider_span.attr("reirin.is_web_search", true);
    defer provider_span.end();
    model_request.trace_ctx = provider_span.context();
    const started_at_ms = io.milliTimestamp();

    const observation = session_usage.InvocationObservation.begin(inputs.usage, .general) catch |err| {
        provider_span.fail(@errorName(err));
        return err;
    };
    var result = http.post(alloc, definition, model_request, resolved_token, body.written(), headers, .{ .context = &consumer, .consume_fn = Consumer.consume }) catch |err| {
        gateway_step.finishProviderSpan(&provider_span, model_request, definition.id, started_at_ms, null, @errorName(err));
        observation.fail(if (delivery.load() == .possibly_sent) .ambiguous_delivery else .unbilled) catch |observation_err| {
            provider_span.fail(@errorName(observation_err));
            return observation_err;
        };
        provider_span.fail(@errorName(err));
        return err;
    };
    defer result.deinit(alloc);
    gateway_step.finishProviderSpan(&provider_span, model_request, definition.id, started_at_ms, &result, null);
    switch (result) {
        .failed => |failure| {
            observation.fail(.unbilled) catch |err| {
                provider_span.fail(@errorName(err));
                return err;
            };
            telemetry.log(.err, "web_search", provider_span.context(), "hosted_search_failed kind={s} detail_bytes={d}", .{ @tagName(failure.kind), if (failure.detail) |detail| detail.len else @as(usize, 0) });
            const err = switch (failure.kind) {
                .unauthorized, .forbidden => error.SearchProviderUnauthorized,
                .rate_limited => error.SearchProviderRateLimited,
                .invalid_request, .request_too_large => error.SearchProviderRejectedRequest,
                else => error.SearchProviderFailed,
            };
            provider_span.fail(@errorName(err));
            return err;
        },
        .completed => |completed| observation.complete(inputs.usage_allocator, inputs.model, completed.completion, completed.usage, gateway_step.catalogTokenPrice(inputs.model)) catch |err| {
            provider_span.fail(@errorName(err));
            return err;
        },
    }
    const response = consumer.response.?;
    provider_span.attr("reirin.web_search_requests", if (response.usage) |usage| usage.web_search_requests else @as(u32, 0));
    if (telemetry.contentEnabled()) {
        var output: std.Io.Writer.Allocating = .init(alloc);
        defer output.deinit();
        std.json.Stringify.value(response.content, .{}, &output.writer) catch |err| {
            telemetry.log(.warn, "web_search", provider_span.context(), "search content encoding failed err={s}", .{@errorName(err)});
        };
        provider_span.content("gen_ai.output.messages", output.written());
    }
    if (on_progress) |progress| progress(progress_ctx.?, .{ .results_received = .{ .query = request.query, .result_count = countSources(response.content) } }) catch |err| {
        provider_span.fail(@errorName(err));
        return err;
    };
    consumer.response = null;
    return response;
}

fn countSources(items: []const contract.ResultItem) usize {
    var total: usize = 0;
    for (items) |item| switch (item) {
        .search => |search| total += search.content.len,
        else => {},
    };
    return total;
}

// ---------------------------------------------------------------- tests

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
        try @import("client.zig").writeLoopbackGatewayBytes(zio, connection, self.response);
    }
};

fn sseBody(comptime events: []const []const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (events) |event| out = out ++ "data: " ++ event ++ "\n\n";
    return out;
}

const Progress = struct {
    queries: usize = 0,
    results: usize = 0,
    fn record(raw: *anyopaque, progress: contract.Progress) !void {
        const self: *Progress = @ptrCast(@alignCast(raw));
        switch (progress) {
            .query_update => self.queries += 1,
            .results_received => |entry| self.results = entry.result_count,
        }
    }
};

fn runLoopback(alloc: Allocator, protocol: []const u8, response_events: []const u8, auth: []const u8, credential: ?[]const u8) !struct { response: contract.ProviderResponse, request: []u8 } {
    var server: TestServer = undefined;
    const reply = try std.fmt.allocPrint(alloc, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n{s}", .{response_events});
    defer mem_utils.free(alloc, reply);
    try server.init(reply);
    defer server.deinit();
    const providers = try std.fmt.allocPrint(alloc,
        \\{{"search":{{"protocol":"{s}","base_url":"http://127.0.0.1:{d}{s}","auth":{s}}}}}
    , .{ protocol, server.server.socket.address.getPort(), if (std.mem.eql(u8, protocol, "openai-responses")) "/v1" else "", auth });
    defer mem_utils.free(alloc, providers);
    var registry = try definitions.Registry.parse_json(alloc, providers);
    defer registry.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    var progress: Progress = .{};
    const blocked = [_][]const u8{"example.com"};
    const response = try provider.execute(alloc, .{ .definition = registry.get("search").?, .model = "search-model", .credential = credential }, .{
        .backend = if (std.mem.eql(u8, protocol, "openai-responses")) responses_backend else anthropic_backend,
        .query = "latest zig release",
        .blocked_domains = if (std.mem.eql(u8, protocol, "anthropic-messages")) &blocked else null,
        .cancel_flag = &cancel,
    }, Progress.record, &progress);
    try server.join();
    try std.testing.expectEqual(@as(usize, 1), progress.queries);
    return .{ .response = response, .request = try mem_utils.dupe(alloc, server.request()) };
}

test "configured search issues one private Responses web_search request and returns citations" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var run = try runLoopback(alloc, "openai-responses", comptime sseBody(&responses_protocol.test_hosted_search_events), "{\"type\":\"bearer\"}", "sk-search");
    defer run.response.deinit(alloc);
    defer alloc.free(run.request);
    try std.testing.expect(std.mem.startsWith(u8, run.request, "POST /v1/responses HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.find(u8, run.request, "Bearer sk-search") != null);
    try std.testing.expect(std.mem.find(u8, run.request, "\"tools\":[{\"type\":\"web_search\"}]") != null);
    try std.testing.expect(std.mem.find(u8, run.request, "\"model\":\"search-model\"") != null);
    try std.testing.expectEqualStrings("https://ziglang.org/download/", run.response.content[0].search.content[0].url);
    try std.testing.expectEqualStrings("https://ziglang.org/news/", run.response.content[2].search.content[0].url);
    try std.testing.expectEqual(@as(u32, 1), run.response.usage.?.web_search_requests);
}

test "configured search issues one private Anthropic server-tool request" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var run = try runLoopback(alloc, "anthropic-messages", comptime sseBody(&anthropic_protocol.test_hosted_search_events), "{\"type\":\"x-api-key\"}", "sk-ant");
    defer run.response.deinit(alloc);
    defer alloc.free(run.request);
    try std.testing.expect(std.mem.startsWith(u8, run.request, "POST /v1/messages HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.find(u8, run.request, "x-api-key: sk-ant") != null);
    try std.testing.expect(std.mem.find(u8, run.request, "anthropic-version: ") != null);
    try std.testing.expect(std.mem.find(u8, run.request, "\"type\":\"web_search_20250305\",\"name\":\"web_search\",\"max_uses\":8,\"blocked_domains\":[\"example.com\"]") != null);
    try std.testing.expectEqualStrings("Download", run.response.content[0].search.content[0].title);
    try std.testing.expectEqualStrings("Zig 0.16 released", run.response.content[2].search.content[0].snippet.?);
}

test "configured search is unavailable for chat completions and unset routes" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"chat":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:1/v1","auth":{"type":"none"}}}
    );
    defer registry.deinit(alloc);
    var cancel = std.atomic.Value(bool).init(false);
    const request: contract.ProviderRequest = .{ .backend = responses_backend, .query = "zig", .cancel_flag = &cancel };
    try std.testing.expectError(error.SearchProviderUnavailable, provider.execute(alloc, .{ .definition = registry.get("chat").?, .model = "m" }, request, null, null));
    try std.testing.expectError(error.SearchProviderUnavailable, provider.execute(alloc, .{}, request, null, null));
    try std.testing.expectError(error.SearchProviderUnavailable, provider.preferredBackends(.{ .definition = registry.get("chat").? }));
}

test "configured search policy withholds blocked-domain filters from Responses" {
    var registry = try definitions.Registry.parse_json(std.testing.allocator,
        \\{"resp":{"protocol":"openai-responses","base_url":"http://127.0.0.1:1/v1","auth":{"type":"none"}}}
    );
    defer registry.deinit(std.testing.allocator);
    var policy = provider.policy;
    policy.preferred_backends = (try provider.preferredBackends(.{ .definition = registry.get("resp").? })).?;
    try std.testing.expect(policy_mod.selectBackend(policy, .{ .has_allowed_domains = true }) != null);
    try std.testing.expect(policy_mod.selectBackend(policy, .{ .has_blocked_domains = true }) == null);
}
