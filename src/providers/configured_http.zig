//! Transport, credential, and metadata-catalog plumbing shared by every
//! configured-provider protocol adapter. Adapters own only their wire codec.
const std = @import("std");
const builtin = @import("builtin");
const test_tier = @import("test_tier");
const http_proxy = @import("http_proxy");
const mem_utils = @import("../core/shared/mem_utils.zig");
const client_mod = @import("client.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const redaction = @import("chat_completions_protocol.zig");
const definitions = @import("../core/config/configured_provider.zig");
const test_config = @import("../core/config/test_config.zig");
const streams = @import("../core/agent/stream_provider.zig");
const catalog = @import("../core/providers/model_catalog.zig");
const gateway_provider = @import("../core/providers/gateway_provider.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const model_catalog_metadata = @import("../core/providers/model_catalog_metadata.zig");
const model_provider = @import("../core/config/model_provider.zig");
const io = @import("../core/shared/io.zig");
const secret = @import("../core/auth/secret.zig");
const collections = @import("../core/shared/collections.zig");
const sort_utils = @import("../core/shared/sort_utils.zig");
const models_dev = @import("../core/providers/models_dev.zig");
const provider_models_cache = @import("../core/providers/provider_models_cache.zig");
const types = @import("../core/shared/types.zig");
const telemetry = @import("../core/telemetry/telemetry.zig");
const provider_set = @import("../core/providers/provider_set.zig");
const classifier = @import("../core/permissions/auto_classifier.zig");
const gateway_step = @import("../core/agent/runtime/gateway_step.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const review_messages = @import("review_history.zig");
const Allocator = std.mem.Allocator;

const Definition = definitions.Definition;
const max_credential_bytes = 16 * 1024;

/// Decodes a 200 response body. Called at most once per `post`.
pub const Consume = struct {
    context: *anyopaque,
    consume_fn: *const fn (*anyopaque, Allocator, *std.Io.Reader, streams.ModelRequest) anyerror!streams.Result,
};

/// Callback contexts across all configured adapters are the borrowed definition.
pub fn definition_at(raw: ?*anyopaque) *const Definition {
    return @ptrCast(@alignCast(raw.?));
}

/// Retains the exact immutable configured route in an off-thread request arena.
pub fn snapshotDefinition(raw: ?*anyopaque, arena: Allocator) Allocator.Error!?*anyopaque {
    const source = definition_at(raw);
    const owned = try arena.create(Definition);
    owned.* = source.*;
    owned.id = try arena.dupe(u8, source.id);
    owned.base_url = try arena.dupe(u8, source.base_url);
    owned.reviewer_model = if (source.reviewer_model) |model| try arena.dupe(u8, model) else null;
    const metadata = try arena.dupe(definitions.ModelMetadata, source.model_metadata);
    for (metadata) |*model| {
        model.id = try arena.dupe(u8, model.id);
        if (model.reasoning_efforts) |efforts| {
            const copies = try arena.alloc([]const u8, efforts.len);
            for (efforts, copies) |effort, *copy| copy.* = try arena.dupe(u8, effort);
            model.reasoning_efforts = copies;
        }
    }
    owned.model_metadata = metadata;
    return owned;
}

pub fn bound_identity(definition: *const Definition) model_provider.ProviderId {
    var identity = model_provider.parse(definition.id).?;
    identity.configured.binding = definition.binding_identity();
    return identity;
}

/// Room for "reirin-" plus a base-36 u64 (at most 13 digits).
pub const PromptCacheKey = [32]u8;

/// Stable OpenAI `prompt_cache_key` bucket for a route, model, and system
/// prompt. Per-turn input is excluded on purpose: it would scatter requests
/// that share a cacheable prefix across shards. Null when the definition
/// opts out. The result borrows `buffer`.
pub fn promptCacheKey(buffer: *PromptCacheKey, definition: *const Definition, model: []const u8, instructions: []const types.ChatMessage) ?[]const u8 {
    if (!definition.prompt_cache_key) return null;
    var hash = std.hash.Fnv1a_64.init();
    hash.update(definition.id);
    hash.update("\x00");
    hash.update(model);
    for (instructions) |instruction| {
        hash.update("\x00");
        hash.update(instruction.content orelse "");
    }
    const prefix = "reirin-";
    @memcpy(buffer[0..prefix.len], prefix);
    const digits = std.fmt.printInt(buffer[prefix.len..], hash.final(), 36, .lower, .{});
    return buffer[0 .. prefix.len + digits];
}

/// Validates the leased credential against the definition's auth slot. The
/// returned token borrows from `request.credential`.
pub fn resolveToken(definition: *const Definition, request: streams.ModelRequest) !?[]const u8 {
    if (request.credential.credentialSource() != .configured) return error.ConfiguredProviderCredentialRequired;
    const token = request.credential.secret();
    if (token) |value| {
        if (value.len > max_credential_bytes) return error.InvalidConfiguredProviderCredential;
        for (value) |byte| if (byte <= 0x20 or byte >= 0x7f) return error.InvalidConfiguredProviderCredential;
    }
    switch (definition.auth) {
        .none => if (token != null) return error.UnexpectedConfiguredProviderCredential,
        .bearer, .x_api_key => if (token == null) return error.MissingConfiguredProviderCredential,
    }
    return token;
}

pub const VisionSlot = [1]model_tool_schema.FunctionSchema;

/// Lowers the runtime's vision routing onto ordinary function tools, since no
/// configured wire protocol has a native notion of it. `.optional` adds the
/// registered `look` function beside the advertised tools; `.required`
/// narrows the request to `look` alone with a forced choice. The result
/// always carries `.unavailable` and borrows from `request` and `vision_slot`,
/// which must outlive it.
pub fn projectVision(request: streams.RequestData, vision_slot: *VisionSlot) !streams.RequestData {
    var projected = request;
    projected.vision_mode = .unavailable;
    if (request.vision_mode == .unavailable) return projected;
    const look = request.tools.registry.lookup("look") orelse return error.LookToolNotRegistered;
    vision_slot[0] = look.model_schema;
    switch (request.vision_mode) {
        .unavailable => unreachable,
        .optional => {
            if (request.tools.advertisedFunction("look") != null) return projected;
            if (request.tools.additional_functions.len != 0) return error.UnsupportedVision;
            projected.tools.additional_functions = vision_slot;
        },
        .required => {
            projected.tools = .{ .registry = request.tools.registry, .additional_functions = vision_slot };
            projected.tool_choice = if (request.tool_choice == .none) .none else .required;
        },
    }
    return projected;
}

const Outcome = classifier.TransportOutcome;

/// Classifies a permission-review transport error so the classifier retries
/// only outages that another attempt can fix.
pub fn reviewErrorOutcome(err: anyerror, cancel: *const std.atomic.Value(bool)) error{OutOfMemory}!Outcome {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.Cancelled or cancel.load(.seq_cst)) return .cancelled;
    if (err == error.Timeout) return .timed_out;
    if (err == error.RequiredToolMissing) return .{ .completion = .{ .completion = .{} } };
    if (client_mod.isRetryableGatewayError(err) or client_mod.networkFailureEvidence(err, .possibly_sent) != null) return .transient_failure;
    return .permanent_failure;
}

/// Non-null when a finished review stream is itself a failure verdict:
/// HTTP 408/425/429/5xx and provider-reported errors are transient.
pub fn reviewResultFailure(result: streams.Result) ?Outcome {
    switch (result) {
        .failed => |failure| return switch (failure.kind) {
            .rate_limited, .server_error, .bad_gateway, .unavailable, .gateway_timeout => .transient_failure,
            else => .permanent_failure,
        },
        .completed => |completed| if (completed.completion.finish_reason) |reason| switch (reason) {
            .provider_error => return .transient_failure,
            .content_filter => return .permanent_failure,
            .stop, .length, .tool_calls, .other => {},
        },
    }
    return null;
}

test "review transport outcomes retry only transient provider failures" {
    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expect(try reviewErrorOutcome(error.Timeout, &cancel) == .timed_out);
    try std.testing.expect(try reviewErrorOutcome(error.ConnectionResetByPeer, &cancel) == .transient_failure);
    try std.testing.expect(try reviewErrorOutcome(error.TlsConnectionTruncated, &cancel) == .transient_failure);
    try std.testing.expect(try reviewErrorOutcome(error.TlsInitializationFailed, &cancel) == .permanent_failure);
    try std.testing.expect(try reviewErrorOutcome(error.InvalidToolSchema, &cancel) == .permanent_failure);
    try std.testing.expectError(error.OutOfMemory, reviewErrorOutcome(error.OutOfMemory, &cancel));
    cancel.store(true, .seq_cst);
    try std.testing.expect(try reviewErrorOutcome(error.ConnectionResetByPeer, &cancel) == .cancelled);

    for ([_]streams.FailureKind{ .rate_limited, .server_error, .bad_gateway, .unavailable, .gateway_timeout }) |kind| {
        try std.testing.expect(reviewResultFailure(.{ .failed = .{ .kind = kind } }).? == .transient_failure);
    }
    for ([_]streams.FailureKind{ .invalid_request, .unauthorized, .forbidden, .request_too_large }) |kind| {
        try std.testing.expect(reviewResultFailure(.{ .failed = .{ .kind = kind } }).? == .permanent_failure);
    }
    try std.testing.expect(reviewResultFailure(.{ .completed = .{ .completion = .{ .finish_reason = .provider_error } } }).? == .transient_failure);
    try std.testing.expect(reviewResultFailure(.{ .completed = .{ .completion = .{ .finish_reason = .content_filter } } }).? == .permanent_failure);
    try std.testing.expect(reviewResultFailure(.{ .completed = .{ .completion = .{ .finish_reason = .tool_calls } } }) == null);
}

/// Adds the look tool to `raw_request` as needed and logs once when replay
/// from another route or model is about to be dropped by the codec.
pub fn prepareRequest(raw_request: streams.RequestData, vision_slot: *VisionSlot, identity: model_provider.ProviderId) !streams.RequestData {
    const request = try projectVision(raw_request, vision_slot);
    for (request.messages) |message| if (message.provider_replay) |replay| {
        if (!replay.matches(.{ .provider = identity, .model = request.model })) {
            telemetry.log(.warn, "gateway", .{}, "provider_replay_omitted reason=source_mismatch", .{});
            break;
        }
    };
    return request;
}

/// Decodes a JSON-event SSE body with `codec` (Chat Completions or Messages).
/// `raw` is the borrowed credential, masked out of in-stream error details.
pub fn consumeCodecStream(comptime codec: type, raw: *anyopaque, alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest) anyerror!streams.Result {
    const token: *const ?[]const u8 = @ptrCast(@alignCast(raw));
    var limits: codec.Limits = .{};
    if (request.content_capture_limit) |limit| limits.content_bytes = @min(limit, limits.content_bytes);
    var vision_slot: VisionSlot = undefined;
    const projected = try projectVision(request.data(), &vision_slot);
    return codec.consume_stream(alloc, reader, projected, limits, request.events, request.cancel_flag, token.*);
}

/// Everything the configured adapters share: callback table, credential and
/// transport setup, and the permission-review transport. `spec` names the
/// protocol codec: `build` and `consume` callbacks, `select_replay` (the
/// codec's replay projector), `reasoning_dropped` (log reason when reasoning
/// replay is unusable), and optionally `headers` (per-request protocol headers).
pub fn Adapter(comptime spec: anytype) type {
    return struct {
        /// Every callback borrows the immutable definition from the owning profile runtime.
        pub fn bundle(definition: *const Definition) provider_set.Bundle {
            const context: *anyopaque = @ptrCast(@constCast(definition));
            return .{
                .agent_stream = agentStream(definition),
                .model_catalog = .{ .context = context, .fetch_fn = fetch_catalog, .lookup_cached_fn = lookup_cached_catalog, .lookup_capabilities_fn = lookup_capabilities, .provider_id = bound_identity(definition) },
                .cli_model_catalog = .{ .context = context, .fetch_fn = fetch_cli_catalog },
                .permission_reviewer = .{ .context = context, .review_fn = review },
            };
        }

        pub fn project_replay(alloc: Allocator, replay: ?types.ProviderReplay, calls: []const types.ToolCall, text: bool, reasoning: bool) !?types.ProviderReplay {
            const selected = try spec.select_replay(alloc, replay, calls, text, reasoning);
            if (replay != null and selected == null) telemetry.log(.warn, "gateway", .{}, "provider_replay_omitted reason={s}", .{if (reasoning) spec.reasoning_dropped else "reasoning_removed"});
            return selected;
        }

        fn agentStream(definition: *const Definition) streams.Provider {
            return .{
                .context = @ptrCast(@constCast(definition)),
                .name = definition.id,
                .provider_id = bound_identity(definition),
                .stream_fn = stream,
                .build_request_fn = spec.build,
                .project_replay_fn = project_replay,
                .snapshot_context_fn = snapshotDefinition,
            };
        }

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: streams.ModelRequest) !streams.Result {
            if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
            const definition = definition_at(raw);
            var token = try resolveToken(definition, request);
            const payload = request.prepared_request_body orelse try spec.build(raw, alloc, request.data());
            defer if (request.prepared_request_body == null) mem_utils.free(alloc, payload);
            const headers: []const std.http.Header = if (@hasField(@TypeOf(spec), "headers")) spec.headers(request) else &.{};
            return post(alloc, definition, request, token, payload, headers, .{ .context = @ptrCast(&token), .consume_fn = spec.consume });
        }

        fn review(raw: ?*anyopaque, alloc: Allocator, input: classifier.ProviderInput, request: classifier.ReviewRequest) !classifier.ParseOutcome {
            return reviewConfigured(agentStream(definition_at(raw)), alloc, input, request);
        }
    };
}

const Review = struct { provider: streams.Provider, input: classifier.ProviderInput };

/// Permission review over a configured route: the model sees the provider's own
/// serialization of the pending action and must answer through the review tool.
fn reviewConfigured(provider: streams.Provider, alloc: Allocator, input: classifier.ProviderInput, request: classifier.ReviewRequest) !classifier.ParseOutcome {
    var state: Review = .{ .provider = provider, .input = input };
    const reviewer_model = definition_at(provider.context).reviewer_model;
    return classifier.Reviewer.withTransportModel(.{ .context = &state, .build_fn = buildReview, .send_fn = sendReview }, input.cancel_flag, classifier.Reviewer.default_timeout_ms, input.reviewModel(reviewer_model, request.review_turn.model)).review(alloc, request);
}

fn buildReview(raw: *anyopaque, alloc: Allocator, model: []const u8, _: []const u8, instructions: []const types.ChatMessage, messages: []const types.ChatMessage, target_id: []const u8, deadline: std.Io.Clock.Timestamp, cancel: *std.atomic.Value(bool)) ![]u8 {
    const state: *Review = @ptrCast(@alignCast(raw));
    const expanded = try review_messages.expandPendingToolReviewMessages(alloc, messages, target_id, .{ .deadline = deadline, .cancel_flag = cancel });
    defer mem_utils.free(alloc, expanded);
    return state.provider.build_request_fn.?(state.provider.context, alloc, .{ .model = model, .instructions = instructions, .messages = expanded, .tools = .{ .additional_functions = &.{classifier.function_schema} }, .tool_choice = .required, .provider_options = .{} });
}

fn ignoreEvent(_: *anyopaque, _: streams.Event) !void {}

fn freeResult(raw: *anyopaque, alloc: Allocator) void {
    const result: *streams.Result = @ptrCast(@alignCast(raw));
    result.deinit(alloc);
    alloc.destroy(result);
}

fn sendReview(raw: *anyopaque, alloc: Allocator, model: []const u8, payload: []const u8, deadline: std.Io.Clock.Timestamp, cancel: *std.atomic.Value(bool), telemetry_ctx: telemetry.Context, retry_attempt: usize) !classifier.TransportOutcome {
    const state: *Review = @ptrCast(@alignCast(raw));
    var delivery: streams.DeliveryCertainty = .init();
    var evidence: streams.AttemptEvidence = .{};
    var event_context: u8 = 0;
    var result = gateway_step.streamModelCompletion(state.provider, alloc, .{
        .credential = .{ .direct = .{ .secret_bytes = state.input.credential, .source = state.input.credential_source } },
        .model = model,
        .retry_count = 1,
        .retry_attempt = retry_attempt,
        .messages = &.{},
        .tools = .{ .additional_functions = &.{classifier.function_schema} },
        .tool_choice = .required,
        .provider_options = .{},
        .prepared_request_body = payload,
        .trace_ctx = telemetry_ctx,
        .content_capture_limit = 16 * 1024,
        .deadline = deadline,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &event_context, .emit_fn = ignoreEvent },
        .cancel_flag = cancel,
        .cache_rate_eligible = false,
    }, state.input.usage, state.input.usage_allocator) catch |err| return reviewErrorOutcome(err, cancel);
    errdefer result.deinit(alloc);
    if (reviewResultFailure(result)) |outcome| {
        result.deinit(alloc);
        return outcome;
    }
    const owned = try alloc.create(streams.Result);
    owned.* = result;
    return .{ .completion = .{ .completion = owned.completed.completion, .context = owned, .deinit_fn = freeResult } };
}

/// POSTs `payload` to the definition's protocol endpoint as an SSE request.
/// `headers` are protocol extras (e.g. version pins); the credential header is
/// derived from `definition.auth`. Non-200 responses become `.failed` results
/// with mapped kind, retry-after, and credential-redacted detail. Transport
/// errors record network evidence and collapse to Cancelled/Timeout when the
/// caller's cancel flag or deadline explains them.
pub fn post(
    alloc: Allocator,
    definition: *const Definition,
    request: streams.ModelRequest,
    token: ?[]const u8,
    payload: []const u8,
    headers: []const std.http.Header,
    consume: Consume,
) !streams.Result {
    return postWithIdleLimit(alloc, definition, request, token, payload, headers, consume, stream_idle_limit_ms());
}

fn postWithIdleLimit(
    alloc: Allocator,
    definition: *const Definition,
    request: streams.ModelRequest,
    token: ?[]const u8,
    payload: []const u8,
    headers: []const std.http.Header,
    consume: Consume,
    idle_limit_ms: i64,
) !streams.Result {
    var idle = client_mod.StreamIdleWatch.init(idle_limit_ms);
    const idle_watch: ?*client_mod.StreamIdleWatch = if (request.provider_attempt_owner == .agent) &idle else null;
    return postUnmapped(alloc, definition, request, token, payload, headers, consume, idle_watch) catch |err| {
        if (request.attempt_evidence.callback_error) |callback_error| return callback_error;
        if (request.cancel_flag.load(.seq_cst)) {
            request.attempt_evidence.network_failure = client_mod.networkFailureEvidence(err, request.delivery.load());
            return error.Cancelled;
        }
        // A stalled stream dies as whatever read error the shutdown caused;
        // report the cause the watchdog proved instead.
        const cause = if (idle.didStall()) error.StreamStalled else err;
        request.attempt_evidence.network_failure = client_mod.networkFailureEvidence(cause, request.delivery.load());
        if (request.deadline) |deadline| if (expired(deadline)) return error.Timeout;
        return cause;
    };
}

/// Every provider exchange phase waits at most this long: connecting and
/// sending, waiting for the response head, reading an error body, and body
/// silence after a 200 head on an agent-owned model stream. Live providers
/// have been measured silent for up to 284 s before their first SSE event and
/// up to 111 s before the head on large contexts; 600 s keeps margin over both
/// while still ending exchanges that never resume.
const phase_limit_ms: i64 = 600_000;

/// The test override may shorten the bound but can never loosen it.
fn stream_idle_limit_ms() i64 {
    const override_ms = test_config.get().test_stream_idle_ms orelse return phase_limit_ms;
    return std.math.clamp(override_ms, 1, phase_limit_ms);
}

fn expired(deadline: std.Io.Clock.Timestamp) bool {
    return !std.Io.Clock.Timestamp.compare(std.Io.Clock.Timestamp.now(io.getIo(), .awake), .lt, deadline);
}

fn phase_deadline(milliseconds: i64, caller: ?std.Io.Clock.Timestamp) std.Io.Clock.Timestamp {
    const phase = std.Io.Clock.Timestamp.fromNow(io.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(milliseconds) });
    if (caller) |deadline| if (std.Io.Clock.Timestamp.compare(deadline, .lt, phase)) return deadline;
    return phase;
}

const shared_pool_allocator: Allocator = if (builtin.link_libc) std.heap.c_allocator else std.heap.smp_allocator;

const SharedTransport = struct {
    mutex: std.Io.Mutex = .init,
    client: ?http_proxy.Client = null,
    active_requests: usize = 0,
    idle_ttl_ns: ?i96 = 60 * std.time.ns_per_s,

    fn acquire(self: *SharedTransport) *http_proxy.Client {
        const zio = io.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.client == null) {
            self.client = .{
                .allocator = shared_pool_allocator,
                .io = zio,
                .connection_pool = .{ .idle_ttl_ns = self.idle_ttl_ns },
            };
        }
        self.active_requests += 1;
        return &self.client.?;
    }

    fn release(self: *SharedTransport) void {
        const zio = io.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        self.active_requests -= 1;
    }

    fn reset(self: *SharedTransport) void {
        const zio = io.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.client) |*client| {
            if (self.active_requests == 0) {
                client.deinit();
                self.client = null;
            } else {
                client.connection_pool.drainIdle(client.io);
            }
        }
    }

    fn idleCount(self: *SharedTransport) usize {
        const zio = io.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        if (self.client) |*client| {
            return client.connection_pool.idleCount(client.io);
        }
        return 0;
    }

    fn setIdleTtlNs(self: *SharedTransport, ttl_ns: ?i96) ?i96 {
        const zio = io.getIo();
        self.mutex.lockUncancelable(zio);
        defer self.mutex.unlock(zio);
        const previous = self.idle_ttl_ns;
        self.idle_ttl_ns = ttl_ns;
        if (self.client) |*client| {
            client.connection_pool.mutex.lockUncancelable(client.io);
            client.connection_pool.idle_ttl_ns = ttl_ns;
            client.connection_pool.mutex.unlock(client.io);
        }
        return previous;
    }
};

var shared_transport: SharedTransport = .{};

/// Closes all pooled provider connections and resets the shared transport.
/// Safe to call from process shutdown hooks and test teardown.
pub fn resetSharedTransport() void {
    shared_transport.reset();
}

fn isStaleKeepAliveHeadError(err: anyerror) bool {
    return err == error.WriteFailed or
        err == error.ReadFailed or
        err == error.HttpConnectionClosing or
        err == error.ConnectionResetByPeer or
        err == error.TlsConnectionTruncated;
}

fn postUnmapped(
    alloc: Allocator,
    definition: *const Definition,
    request: streams.ModelRequest,
    token: ?[]const u8,
    payload: []const u8,
    headers: []const std.http.Header,
    consume: Consume,
    idle_watch: ?*client_mod.StreamIdleWatch,
) !streams.Result {
    const url = try definition.endpoint_url(alloc);
    defer mem_utils.free(alloc, url);
    const authorization = switch (definition.auth) {
        .bearer => if (token) |value| try std.fmt.allocPrint(alloc, "Bearer {s}", .{value}) else null,
        .none, .x_api_key => null,
    };
    defer if (authorization) |value| secret.zeroAndFree(alloc, value);
    const extra_headers = try alloc.alloc(std.http.Header, headers.len + 5);
    // The provider span is the parent across a gateway-backed configured route.
    var traceparent_buf: [55]u8 = undefined;
    defer mem_utils.free(alloc, extra_headers);
    extra_headers[0] = .{ .name = "accept", .value = "text/event-stream" };
    var header_count: usize = 1;
    if (definition.auth == .x_api_key) if (token) |value| {
        extra_headers[header_count] = .{ .name = "x-api-key", .value = value };
        header_count += 1;
    };
    header_count += sessionAffinityHeaders(definition, request.session_id, extra_headers[header_count..][0..2]);
    @memcpy(extra_headers[header_count..][0..headers.len], headers);
    header_count += headers.len;
    if (@import("../core/telemetry/telemetry.zig").traceparent(request.trace_ctx, &traceparent_buf)) |value| {
        extra_headers[header_count] = .{ .name = "traceparent", .value = value };
        header_count += 1;
    }

    const client = shared_transport.acquire();
    defer shared_transport.release();
    var uri = try std.Uri.parse(url);
    uri.scheme = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) "https" else if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) "http" else return error.UnsupportedUriScheme;
    try request.admission.admit();

    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        var operation = client_mod.PostOperation{
            .client = client,
            .uri = uri,
            .authorization = authorization,
            .extra_headers = extra_headers[0..header_count],
            .reuse_connection = attempt == 0,
        };
        var opened = client_mod.openBoundedPost(alloc, request.cancel_flag, phase_deadline(phase_limit_ms, request.deadline), &operation) catch |err| {
            if (operation.last_tls_error) |detail| {
                var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
                const host_name = if (uri.getHost(&host_buf)) |h| h.bytes else |_| "unknown";
                telemetry.log(.warn, "provider", request.trace_ctx, "tls handshake failed host={s} err={s} detail={s}", .{ host_name, @errorName(err), detail });
            }
            return err;
        };
        defer opened.deinit(alloc);
        const http = &opened.request.?;
        const reused = if (http.connection) |connection| connection.reused else false;
        var exchange_completed = false;
        var watch: client_mod.CancelWatch = .{};
        defer {
            watch.stop();
            if (!exchange_completed or watch.didTrigger()) {
                if (http.connection) |connection| connection.closing = true;
            }
        }
        const head_deadline = phase_deadline(phase_limit_ms, request.deadline);
        if (http.connection) |connection| try watch.start(request.cancel_flag, head_deadline, connection.stream_writer.stream);
        http.transfer_encoding = .{ .content_length = payload.len };
        var buffer: [8192]u8 = undefined;
        if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;
        request.delivery.markPossiblySent();
        const response_or_err: anyerror!http_proxy.Client.Response = blk: {
            var body = http.sendBodyUnflushed(&buffer) catch |err| break :blk err;
            body.writer.writeAll(payload) catch |err| break :blk err;
            body.end() catch |err| break :blk err;
            if (http.connection) |connection| connection.flush() catch |err| break :blk err;
            break :blk http.receiveHead(&.{});
        };
        var response = response_or_err catch |err| {
            watch.stop();
            if (http.connection) |connection| connection.closing = true;
            if (reused and attempt == 0 and !watch.didTrigger() and !request.cancel_flag.load(.seq_cst) and !expired(head_deadline) and isStaleKeepAliveHeadError(err)) {
                continue;
            }
            // A sent request whose head never arrived is possibly billed; the
            // agent's transient-failure policy retries it.
            if (expired(head_deadline)) return error.ResponseHeadTimeout;
            return err;
        };
        watch.stop();
        if (watch.didTrigger()) {
            if (http.connection) |connection| connection.closing = true;
        }
        request.attempt_evidence.http_status = response.head.status;
        const not_event_stream = response.head.status == .ok and definition.protocol == .@"anthropic-messages" and
            if (response.head.content_type) |value| !std.ascii.eqlIgnoreCase(
                std.mem.trim(u8, value[0 .. std.mem.findScalar(u8, value, ';') orelse value.len], " \t"),
                "text/event-stream",
            ) else false;
        const streaming = response.head.status == .ok and !not_event_stream;
        // The idle bound arms only for a successful agent stream; error bodies
        // keep their own short read deadline below.
        if (streaming) if (idle_watch) |idle| {
            idle.markProgress();
            watch.idle = idle;
        };
        if (http.connection) |connection| try watch.start(request.cancel_flag, if (streaming) request.deadline else phase_deadline(phase_limit_ms, request.deadline), connection.stream_writer.stream);
        var retry_after: ?u64 = null;
        var response_headers = response.head.iterateHeaders();
        while (response_headers.next()) |header| if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) {
            retry_after = std.fmt.parseUnsigned(u64, std.mem.trim(u8, header.value, " \t"), 10) catch null;
            break;
        };
        var transfer: [64 * 1024]u8 = undefined;
        const reader = response.reader(&transfer);
        if (!streaming) {
            var detail = reader.allocRemaining(alloc, .limited(64 * 1024)) catch |err| switch (err) {
                error.StreamTooLong => try mem_utils.dupe(alloc, "Provider error response exceeded the local limit"),
                else => return err,
            };
            errdefer mem_utils.free(alloc, detail);
            if (token) |value| {
                const redacted = try redaction.redact_error_detail(alloc, detail, value);
                mem_utils.free(alloc, detail);
                detail = redacted;
            }
            if (not_event_stream) {
                const masked = try text_utils.maskSecrets(alloc, detail);
                defer if (masked.ptr != detail.ptr) mem_utils.free(alloc, masked);
                var excerpt = try text_utils.encodeTerminalSafeInline(alloc, masked, 200);
                defer excerpt.deinit(alloc);
                const notice = try std.fmt.allocPrint(alloc, "Expected an Anthropic Messages event stream. Check the configured provider endpoint. Response: {s}", .{excerpt.bytes});
                // `masked` may alias detail, so its deferred check must use the
                // original allocation even after we return the formatted notice.
                mem_utils.free(alloc, detail);
                exchange_completed = true;
                return .{ .failed = .{ .kind = .provider_error, .http_status = .ok, .detail = notice, .ownership = .owned } };
            }
            const request_path = if (response.head.status == .not_found) blk: {
                const path = try std.fmt.allocPrint(alloc, "{f}", .{http.uri.fmt(.{ .path = true })});
                if (token) |value| {
                    defer mem_utils.free(alloc, path);
                    break :blk try redaction.redact_error_detail(alloc, path, value);
                }
                break :blk path;
            } else null;
            exchange_completed = true;
            return .{ .failed = .{ .kind = .fromHttpStatus(response.head.status), .http_status = response.head.status, .detail = detail, .request_path = request_path, .retry_after_seconds = retry_after, .ownership = .owned } };
        }
        if (watch.idle) |idle| {
            var progress_buffer: [64 * 1024]u8 = undefined;
            var progress = client_mod.ProgressReader.init(reader, idle, &progress_buffer);
            var result = try consume.consume_fn(consume.context, alloc, &progress.interface, request);
            // A close-delimited body reads the watchdog's shutdown as a clean
            // end; the stall still decides the outcome.
            if (idle.didStall()) {
                result.deinit(alloc);
                return error.StreamStalled;
            }
            exchange_completed = true;
            return result;
        }
        const result = try consume.consume_fn(consume.context, alloc, reader, request);
        exchange_completed = true;
        return result;
    }
}

/// OpenAI-compatible backends shard their prompt cache per instance; the
/// `prompt_cache_key` body field alone does not pin a conversation to one
/// instance. `x-client-request-id` does, so every request of one reirin
/// session reuses the same warm prefix; OpenAI's Responses backends also read
/// `session_id`. That name has an underscore, which many proxies and
/// Chat Completions servers reject, so it is
/// sent only on Responses. Shares the `prompt_cache_key` opt-out for servers
/// that reject unknown fields. Returns the number of headers written.
fn sessionAffinityHeaders(definition: *const Definition, session_id: ?[]const u8, out: *[2]std.http.Header) usize {
    if (definition.protocol == .@"anthropic-messages" or !definition.prompt_cache_key) return 0;
    const id = session_id orelse return 0;
    if (id.len == 0) return 0;
    if (definition.protocol != .@"openai-responses") {
        out[0] = .{ .name = "x-client-request-id", .value = id };
        return 1;
    }
    out[0] = .{ .name = "session_id", .value = id };
    out[1] = .{ .name = "x-client-request-id", .value = id };
    return 2;
}

test "session affinity headers follow the prompt cache opt-out and protocol" {
    var out: [2]std.http.Header = undefined;
    var definition = Definition{ .id = "p", .protocol = .@"openai-responses", .base_url = "https://example.test/v1", .auth = .none };
    try std.testing.expectEqual(@as(usize, 2), sessionAffinityHeaders(&definition, "sess-1", &out));
    try std.testing.expectEqualStrings("session_id", out[0].name);
    try std.testing.expectEqualStrings("sess-1", out[0].value);
    try std.testing.expectEqualStrings("x-client-request-id", out[1].name);
    try std.testing.expectEqualStrings("sess-1", out[1].value);
    try std.testing.expectEqual(@as(usize, 0), sessionAffinityHeaders(&definition, null, &out));
    try std.testing.expectEqual(@as(usize, 0), sessionAffinityHeaders(&definition, "", &out));
    definition.prompt_cache_key = false;
    try std.testing.expectEqual(@as(usize, 0), sessionAffinityHeaders(&definition, "sess-1", &out));
    definition.prompt_cache_key = true;
    definition.protocol = .@"anthropic-messages";
    try std.testing.expectEqual(@as(usize, 0), sessionAffinityHeaders(&definition, "sess-1", &out));
    // Chat Completions never sends an underscored header name.
    definition.protocol = .@"openai-chat-completions";
    const count = sessionAffinityHeaders(&definition, "sess-1", &out);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("x-client-request-id", out[0].name);
    try std.testing.expectEqualStrings("sess-1", out[0].value);
    for (out[0..count]) |header| try std.testing.expect(std.mem.findScalar(u8, header.name, '_') == null);
    definition.prompt_cache_key = false;
    try std.testing.expectEqual(@as(usize, 0), sessionAffinityHeaders(&definition, "sess-1", &out));
}

/// Every configured protocol accepts these named efforts: Responses sends
/// `reasoning.effort`, Chat Completions `reasoning_effort`, and Anthropic maps
/// each to a thinking budget.
const default_reasoning_efforts = [_]types.ReasoningEffort{
    .literal("none"),
    .literal("minimal"),
    .literal("low"),
    .literal("medium"),
    .literal("high"),
    .literal("xhigh"),
    .literal("max"),
};

fn effort_options(labels: []const []const u8) model_capabilities.ReasoningEffortOptions {
    var options: model_capabilities.ReasoningEffortOptions = .{};
    for (labels) |label| {
        if (options.len == options.values.len) break;
        const effort = types.ReasoningEffort.parse(label) orelse continue;
        if (effort == .auto) continue;
        options.values[options.len] = effort;
        options.len += 1;
    }
    return options;
}

/// Precedence: declared metadata list (`[]` disables) → models.dev efforts
/// when it lists reasoning with efforts → models.dev `reasoning:false`
/// disables → protocol default set.
fn reasoning_efforts(metadata: ?*const definitions.ModelMetadata, known: ?models_dev.Meta) model_capabilities.ReasoningEffortOptions {
    if (metadata) |declared| if (declared.reasoning_efforts) |labels| return effort_options(labels);
    if (known) |meta| {
        if (!meta.reasoning) return .{};
        if (meta.efforts.len != 0) {
            const options = effort_options(meta.efforts);
            if (options.len != 0) return options;
        }
    }
    return .fromSlice(&default_reasoning_efforts);
}

/// One model's capabilities: each field takes the declared metadata, then
/// the models.dev entry (except the output limit), then stays unknown. Fast
/// requires an explicit declaration and a protocol that can send the control.
/// Unsupported protocols are known false; Responses stays unknown until declared.
/// The returned entry borrows strings; `fetch_catalog` makes owned copies.
fn merged_entry(protocol: definitions.Protocol, id: []const u8, metadata: ?*const definitions.ModelMetadata, known: ?models_dev.Meta) struct { entry: catalog.ModelCatalogEntry, efforts: model_capabilities.ReasoningEffortOptions } {
    const declared: definitions.ModelMetadata = if (metadata) |value| value.* else .{ .id = id };
    const vision: ?bool = declared.supports_vision orelse if (known) |meta| meta.vision else null;
    const efforts = reasoning_efforts(metadata, known);
    return .{
        .efforts = efforts,
        .entry = .{
            .id = @constCast(id),
            .model_type = @constCast("language"),
            .has_tool_use = declared.supports_tool_use orelse if (known) |meta| meta.tool_call else false,
            .has_reasoning = efforts.len != 0,
            .supports_fast_mode = protocol == .@"openai-responses" and (declared.supports_fast_mode orelse false),
            .fast_mode_known = protocol != .@"openai-responses" or declared.supports_fast_mode != null,
            // Every configured protocol sends images as inline base64 content
            // parts, so vision support implies file input through the same path.
            .has_vision = vision orelse false,
            .has_file_input = vision orelse false,
            .image_input_known = vision != null,
            .context_window = declared.context_window orelse if (known) |meta| meta.context else 0,
            // The output limit becomes a wire parameter on every request, so only
            // a declared value sets it; models.dev's limit is shown in listings.
            .max_tokens = declared.max_output_tokens orelse 0,
        },
    };
}

/// Reads only the settings metadata and the in-memory models.dev snapshot.
pub fn lookup_capabilities(raw: ?*anyopaque, model: []const u8) model_capabilities.Capabilities {
    const definition = definition_at(raw);
    const metadata = definition.model(model);
    const known = models_dev.lookup(model);
    const native_json_object = definition.protocol.supportsJsonObject();
    const computer_override = if (metadata) |declared| declared.computer else null;
    const computer = model_capabilities.resolveComputer(definition.protocol, model, computer_override, .on);
    const merged = merged_entry(definition.protocol, model, metadata, known);
    var gateway = model_catalog_metadata.fromCatalogEntry(merged.entry);
    gateway.reasoning_efforts = merged.efforts;
    return model_capabilities.mergeCapabilities(.{ .supports_json_object = native_json_object, .computer = computer, .computer_override = computer_override }, gateway);
}

const max_model_list_bytes = 8 * 1024 * 1024;
const model_list_timeout_ms = 30_000;
const picker_model_list_timeout_ms = 10_000;
const picker_metadata_wait_ms = 150;
const full_metadata_wait_ms = 2_000;
const default_model_metadata_wait_ms = 10_000;

fn cache_key_for(alloc: Allocator, definition: *const Definition, token: ?[]const u8) !provider_models_cache.Key {
    const url = try definition.models_url(alloc);
    defer mem_utils.free(alloc, url);
    return provider_models_cache.makeKey(@tagName(definition.protocol), url, @tagName(definition.auth), token);
}

/// GETs the protocol's model listing in endpoint order. Caller frees the
/// returned IDs with `collections.freeStringList`.
fn fetch_endpoint_ids(alloc: Allocator, definition: *const Definition, token: ?[]const u8, cancel_flag: ?*std.atomic.Value(bool), timeout_ms: i64) !std.ArrayList([]u8) {
    var never = std.atomic.Value(bool).init(false);
    const cancel = cancel_flag orelse &never;
    const url = try definition.models_url(alloc);
    defer mem_utils.free(alloc, url);
    const authorization = switch (definition.auth) {
        .bearer => if (token) |value| try std.fmt.allocPrint(alloc, "Bearer {s}", .{value}) else null,
        .none, .x_api_key => null,
    };
    defer if (authorization) |value| secret.zeroAndFree(alloc, value);
    var headers: [3]std.http.Header = undefined;
    var count: usize = 0;
    headers[count] = .{ .name = "accept", .value = "application/json" };
    count += 1;
    if (definition.protocol == .@"anthropic-messages") {
        headers[count] = .{ .name = "anthropic-version", .value = "2023-06-01" };
        count += 1;
    }
    if (definition.auth == .x_api_key) if (token) |value| {
        headers[count] = .{ .name = "x-api-key", .value = value };
        count += 1;
    };
    const response = models_dev.getBounded(alloc, url, authorization, headers[0..count], cancel, timeout_ms, max_model_list_bytes, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ModelDiscoveryUnavailable,
    };
    defer mem_utils.free(alloc, response.body);
    if (response.status == .unauthorized or response.status == .forbidden) return error.ModelDiscoveryUnauthorized;
    if (response.status.class() != .success) return error.ModelDiscoveryUnavailable;
    return (try parse_model_ids(alloc, response.body)) orelse error.ModelDiscoveryInvalidResponse;
}

/// Strict discovery for provider addition and first selection. Unlike a
/// picker refresh, failed verification cannot fall back to declared metadata.
/// The caller owns the returned model ID.
pub fn discover_default_model(alloc: Allocator, definition: *const Definition, access: credentials.CatalogAccess) ![]u8 {
    const token = endpoint_token(definition, access) orelse return error.MissingApiKey;
    var ids = try fetch_endpoint_ids(alloc, definition, token.value, null, model_list_timeout_ms);
    defer collections.freeStringList(alloc, &ids);
    if (ids.items.len == 0) return error.ModelDiscoveryEmpty;
    if (cache_key_for(alloc, definition, token.value)) |key| {
        provider_models_cache.store(&key, ids.items);
    } else |_| {}
    // Setup is explicit: let slow metadata settle before deciding which
    // model to persist, without making the provider depend on models.dev.
    try models_dev.awaitLoaded(default_model_metadata_wait_ms);
    const model = models_dev.preferredModel(definition.protocol, ids.items) orelse return error.ModelDiscoveryEmpty;
    return mem_utils.dupe(alloc, model);
}

/// Decodes `{"data":[{"id":...}]}`, ignoring other fields and invalid ids.
fn parse_model_ids(alloc: Allocator, body: []const u8) Allocator.Error!?std.ArrayList([]u8) {
    const Listing = struct { data: []const struct { id: ?[]const u8 = null } };
    const parsed = std.json.parseFromSlice(Listing, alloc, body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    var ids: std.ArrayList([]u8) = .empty;
    errdefer collections.freeStringList(alloc, &ids);
    try ids.ensureTotalCapacity(alloc, parsed.value.data.len);
    for (parsed.value.data) |item| {
        const id = item.id orelse continue;
        definitions.validate_model_id(id) catch continue;
        ids.appendAssumeCapacity(try mem_utils.dupe(alloc, id));
    }
    return ids;
}

fn lessThanId(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn build_catalog_entries(alloc: Allocator, definition: *const Definition, listed: ?[]const []u8) Allocator.Error!std.ArrayList(catalog.ModelCatalogEntry) {
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    try ids.ensureTotalCapacity(alloc, definition.model_metadata.len + if (listed) |value| value.len else 0);
    for (definition.model_metadata) |metadata| ids.appendAssumeCapacity(metadata.id);
    if (listed) |value| for (value) |id| ids.appendAssumeCapacity(id);
    sort_utils.sort([]const u8, ids.items, {}, lessThanId);

    var entries: std.ArrayList(catalog.ModelCatalogEntry) = .empty;
    errdefer catalog.freeModelCatalog(alloc, &entries);
    try entries.ensureTotalCapacity(alloc, ids.items.len);
    for (ids.items, 0..) |id, index| {
        if (index > 0 and std.mem.eql(u8, ids.items[index - 1], id)) continue;
        const merged = merged_entry(definition.protocol, id, definition.model(id), models_dev.lookup(id));
        var entry = merged.entry;
        entry.id = try mem_utils.dupe(alloc, id);
        errdefer mem_utils.free(alloc, entry.id);
        entry.model_type = try mem_utils.dupe(alloc, entry.model_type);
        errdefer mem_utils.free(alloc, entry.model_type);
        try entry.reasoning_efforts.appendSlice(alloc, merged.efforts.slice());
        entries.appendAssumeCapacity(entry);
    }
    return entries;
}

/// Non-blocking lookup in the shared provider model-ID cache (in-memory and
/// `~/.reirin/cache/provider-models.json`). Never performs network I/O.
pub fn lookup_cached_catalog(raw: ?*anyopaque, alloc: Allocator, input: catalog.FetchInput) Allocator.Error!?catalog.CachedLookup {
    if (input.view != .picker) return null;
    const definition = definition_at(raw);
    const token = endpoint_token(definition, input.access) orelse return null;
    const key = try cache_key_for(alloc, definition, token.value);
    var cached = (try provider_models_cache.lookup(alloc, &key)) orelse return null;
    defer collections.freeStringList(alloc, &cached.ids);
    models_dev.ensureLoadedAsync();
    const entries = try build_catalog_entries(alloc, definition, cached.ids.items);
    return .{ .catalog = entries, .fresh = cached.fresh };
}

/// The model picker lists the provider endpoint; capability resolution on
/// the turn path (`.full`) reads settings metadata and models.dev only, so a
/// turn never waits on a listing request. Both views give an in-flight
/// models.dev load a bounded, cancel-aware chance to settle.
pub fn fetch_catalog(raw: ?*anyopaque, alloc: Allocator, input: catalog.FetchInput) Allocator.Error!catalog.ProviderResult {
    if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };
    const wait_ms: u32 = if (input.view == .picker) picker_metadata_wait_ms else full_metadata_wait_ms;
    models_dev.awaitLoadedCancelable(wait_ms, input.cancel_flag) catch return .{ .failure = .{ .category = .cancellation } };
    return catalog_entries(raw, alloc, input, input.view == .picker, picker_model_list_timeout_ms);
}

/// Settings metadata ids, plus endpoint model ids when `list_endpoint`,
/// sorted and deduped, each enriched by the capability merge. Endpoint
/// failures degrade to a cached listing when available, else the metadata list;
/// the caller's credential is sent only to this provider.
fn catalog_entries(raw: ?*anyopaque, alloc: Allocator, input: catalog.FetchInput, list_endpoint: bool, timeout_ms: i64) Allocator.Error!catalog.ProviderResult {
    if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };
    const definition = definition_at(raw);

    var listed: ?std.ArrayList([]u8) = null;
    defer if (listed) |*value| collections.freeStringList(alloc, value);
    if (list_endpoint) if (endpoint_token(definition, input.access)) |token| {
        const key: provider_models_cache.Key = try cache_key_for(alloc, definition, token.value);
        var stale_ids: ?std.ArrayList([]u8) = null;
        defer if (stale_ids) |*value| collections.freeStringList(alloc, value);
        var used_fresh_cache = false;
        if (try provider_models_cache.lookup(alloc, &key)) |cached| {
            if (cached.fresh) {
                listed = cached.ids;
                used_fresh_cache = true;
            } else {
                stale_ids = cached.ids;
            }
        }
        if (!used_fresh_cache) {
            listed = fetch_endpoint_ids(alloc, definition, token.value, input.cancel_flag, timeout_ms) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (listed) |value| {
                if (value.items.len > 0) {
                    provider_models_cache.store(&key, value.items);
                } else if (stale_ids) |*fallback| {
                    collections.freeStringList(alloc, &listed.?);
                    listed = fallback.*;
                    stale_ids = null;
                }
            } else if (stale_ids) |*fallback| {
                listed = fallback.*;
                stale_ids = null;
            }
        }
    };
    if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) return .{ .failure = .{ .category = .cancellation } };

    const entries = try build_catalog_entries(alloc, definition, if (listed) |value| value.items else null);
    return .{ .catalog = entries };
}

const EndpointToken = struct { value: ?[]const u8 };

/// The credential allowed for this provider's listing: none for `auth:none`,
/// the authenticated catalog credential otherwise. Null skips the request.
fn endpoint_token(definition: *const Definition, access: @import("../core/auth/credentials.zig").CatalogAccess) ?EndpointToken {
    switch (definition.auth) {
        .none => return .{ .value = null },
        .bearer, .x_api_key => {
            const token = access.authorizationCredential() orelse return null;
            if (token.len == 0 or token.len > max_credential_bytes) return null;
            for (token) |byte| if (byte <= 0x20 or byte >= 0x7f) return null;
            return .{ .value = token };
        },
    }
}

pub fn fetch_cli_catalog(raw: ?*anyopaque, alloc: Allocator, input: gateway_provider.CliModelCatalogInput) gateway_provider.CliModelCatalogResult {
    const provenance = catalog.Provenance{ .access = catalog.AccessMetadata.init(input.access) };
    // `reirin models` is not a turn, so it gives a fresh cache or a quick
    // models.dev fetch a bounded chance to enrich the listing.
    models_dev.awaitLoaded(model_list_timeout_ms) catch |err| {
        telemetry.log(.warn, "catalog", .{}, "model catalog wait failed err={s}", .{@errorName(err)});
        return .{ .failure = .{ .access = provenance.access, .anonymous_fallback_used = false, .failure = .{ .category = .cancellation } } };
    };
    const result = catalog_entries(raw, alloc, .{ .access = input.access, .endpoint = input.endpoint, .cancel_flag = input.cancel_flag }, true, model_list_timeout_ms) catch |err| {
        telemetry.log(.err, "catalog", .{}, "model catalog listing failed err={s}", .{@errorName(err)});
        return .{ .failure = .{ .access = provenance.access, .anonymous_fallback_used = false, .failure = .{ .category = .resource_exhausted } } };
    };
    switch (result) {
        .failure => |failure| return .{ .failure = .{ .access = provenance.access, .anonymous_fallback_used = false, .failure = failure } },
        .catalog => |value| {
            var entries = value;
            const ids = catalog.projectModelIds(alloc, entries.items) catch |err| {
                telemetry.log(.err, "catalog", .{}, "model catalog projection failed err={s}", .{@errorName(err)});
                catalog.freeModelCatalog(alloc, &entries);
                return .{ .failure = .{ .access = provenance.access, .anonymous_fallback_used = false, .failure = .{ .category = .resource_exhausted } } };
            };
            // Listing details show models.dev's output limit where settings
            // declare none; these entries never feed request capabilities.
            for (entries.items) |*entry| if (entry.max_tokens == 0) if (models_dev.lookup(entry.id)) |meta| {
                entry.max_tokens = meta.max_output;
            };
            return .{ .loaded = .{ .ids = ids, .provenance = provenance, .details = entries } };
        },
    }
}

// ---------------------------------------------------------------------------
// Catalog tests

const credentials = @import("../core/auth/credentials.zig");

const catalog_fixture =
    \\{"a":{"models":{
    \\  "listed-reasoner":{"name":"Listed","reasoning":true,"tool_call":true,
    \\    "reasoning_options":[{"type":"effort","values":["high","low"]}],
    \\    "modalities":{"input":["text","image"]},"limit":{"context":400000,"output":128000}},
    \\  "flat":{"reasoning":false,"limit":{"context":8192,"output":1024}},
    \\  "bare-suffix":{"reasoning":true,"limit":{"context":1000,"output":10}}
    \\}}}
;

const InstalledCatalog = struct {
    previous: ?*models_dev.Catalog,

    fn install() !InstalledCatalog {
        const fixture = try models_dev.decodeForTesting(std.testing.allocator, catalog_fixture);
        return .{ .previous = models_dev.swapForTesting(fixture) };
    }

    fn restore(self: InstalledCatalog) void {
        if (models_dev.swapForTesting(self.previous)) |fixture| fixture.destroy();
    }
};

fn effort_labels(options: model_capabilities.ReasoningEffortOptions, buffer: *[16][]const u8) []const []const u8 {
    for (options.slice(), 0..) |*effort, index| buffer[index] = effort.label();
    return buffer[0..options.len];
}

fn expectLabels(expected: []const []const u8, options: model_capabilities.ReasoningEffortOptions) !void {
    var buffer: [16][]const u8 = undefined;
    const actual = effort_labels(options, &buffer);
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try std.testing.expectEqualStrings(e, a);
}

test "capability merge: metadata overrides models.dev, which overrides defaults" {
    const alloc = std.testing.allocator;
    const installed = try InstalledCatalog.install();
    defer installed.restore();
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"p":{"protocol":"openai-responses","base_url":"http://127.0.0.1:9/v1","auth":{"type":"none"},"model_metadata":{
        \\  "listed-reasoner":{"context_window":1000,"supports_vision":false},
        \\  "flat":{"reasoning_efforts":["max"]},
        \\  "disabled":{"reasoning_efforts":[]}
        \\}}}
    );
    defer registry.deinit(alloc);
    const raw: ?*anyopaque = @ptrCast(@constCast(registry.get("p").?));

    const overridden = lookup_capabilities(raw, "listed-reasoner");
    try std.testing.expectEqual(@as(?u32, 1000), overridden.context_window);
    // Catalog output limits never become request caps.
    try std.testing.expect(overridden.max_output_tokens == null);
    try std.testing.expect(!overridden.supports_vision);
    try std.testing.expect(overridden.supports_tool_use);
    try expectLabels(&.{ "low", "high" }, overridden.reasoning_efforts);

    // Declared efforts beat catalog reasoning:false; catalog limits still fill in.
    const flat = lookup_capabilities(raw, "flat");
    try expectLabels(&.{"max"}, flat.reasoning_efforts);
    try std.testing.expectEqual(@as(?u32, 8192), flat.context_window);

    // Catalog-only model; lookup falls back to the id after the last '/'.
    const vendored = lookup_capabilities(raw, "vendor/flat");
    try std.testing.expect(!vendored.supports_reasoning);
    try std.testing.expectEqual(@as(usize, 0), vendored.reasoning_efforts.len);
    try std.testing.expectEqual(@as(?u32, 8192), vendored.context_window);
    try std.testing.expect(vendored.max_output_tokens == null);

    const vision = lookup_capabilities(raw, "openai/listed-reasoner");
    try std.testing.expect(vision.supports_vision and vision.supports_file_input);
    try std.testing.expectEqual(model_capabilities.ImageInputSupport.native, vision.image_input_support);

    // Catalog says reasoning but lists no efforts → protocol default set.
    try expectLabels(&.{ "none", "minimal", "low", "medium", "high", "xhigh", "max" }, lookup_capabilities(raw, "bare-suffix").reasoning_efforts);
    // `[]` disables even without a catalog entry; unknown ids get defaults.
    try std.testing.expectEqual(@as(usize, 0), lookup_capabilities(raw, "disabled").reasoning_efforts.len);
    const unknown = lookup_capabilities(raw, "never-heard-of");
    try std.testing.expectEqual(@as(usize, 7), unknown.reasoning_efforts.len);
    try std.testing.expect(unknown.context_window == null and unknown.max_output_tokens == null);
}

test "uncatalogued configured models resolve image support independently of request controls" {
    const alloc = std.testing.allocator;
    const installed = try InstalledCatalog.install();
    defer installed.restore();
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"p":{"protocol":"openai-chat-completions","base_url":"https://example.test/v1","auth":{"type":"none"},"model_metadata":{
        \\  "sampling-only":{"temperature":0.5,"top_p":0.8,"max_tokens":128},
        \\  "limits-only":{"max_output_tokens":128,"context_window":1024},
        \\  "text-only":{"supports_vision":false,"temperature":0.5},
        \\  "with-vision":{"supports_vision":true,"temperature":0.5}
        \\}}}
    );
    defer registry.deinit(alloc);
    const raw: ?*anyopaque = @ptrCast(@constCast(registry.get("p").?));
    var result = try fetch_catalog(raw, alloc, .{ .endpoint = "unused" });
    defer catalog.freeModelCatalog(alloc, &result.catalog);
    var resolver: gateway_provider.CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    resolver.adoptOwnedCatalog(alloc, .{ .context = raw, .fetch_fn = fetch_catalog }, .{ .public_only = .no_credential }, &result.catalog);

    const cases = [_]struct { model: []const u8, support: model_capabilities.ImageInputSupport }{
        .{ .model = "sampling-only", .support = .unknown },
        .{ .model = "limits-only", .support = .unknown },
        .{ .model = "text-only", .support = .non_native },
        .{ .model = "with-vision", .support = .native },
    };
    for (cases) |case| {
        const direct = lookup_capabilities(raw, case.model);
        const cached = resolver.available(case.model, .{});
        for ([_]model_capabilities.Capabilities{ direct, cached }) |capabilities| {
            try std.testing.expectEqual(case.support, capabilities.image_input_support);
            try std.testing.expectEqual(case.support == .native, capabilities.supports_vision);
            try std.testing.expectEqual(case.support == .native, capabilities.supports_file_input);
        }
    }
    const limits = resolver.available("limits-only", lookup_capabilities(raw, "limits-only"));
    try std.testing.expectEqual(@as(?u32, 128), limits.max_output_tokens);
    try std.testing.expectEqual(@as(?u32, 1024), limits.context_window);
}

test "configured capability resolution picks up models.dev vision after initial unknown" {
    const alloc = std.testing.allocator;
    const previous = models_dev.swapForTesting(null);
    defer _ = models_dev.swapForTesting(previous);

    var registry = try definitions.Registry.parse_json(alloc,
        \\{"p":{"protocol":"openai-chat-completions","base_url":"https://example.test/v1","auth":{"type":"none"},"model_metadata":{
        \\  "listed-reasoner":{"context_window":1000}
        \\}}}
    );
    defer registry.deinit(alloc);
    const raw: ?*anyopaque = @ptrCast(@constCast(registry.get("p").?));
    const provider: catalog.Provider = .{
        .context = raw,
        .fetch_fn = fetch_catalog,
        .lookup_capabilities_fn = lookup_capabilities,
    };

    // First resolution before models.dev finishes loading: stays .unknown.
    var resolver: gateway_provider.CapabilityResolver = .{};
    defer resolver.deinit(alloc);
    const before = try resolver.resolve(
        alloc,
        provider,
        .{ .endpoint = "unused" },
        "listed-reasoner",
        lookup_capabilities(raw, "listed-reasoner"),
    );
    try std.testing.expectEqual(model_capabilities.ImageInputSupport.unknown, before.image_input_support);
    try std.testing.expect(!before.supports_vision);

    // Later, models.dev finishes loading in the background.
    const installed = try InstalledCatalog.install();
    defer installed.restore();

    // Subsequent on-demand resolution picks up native vision AND non-vision
    // models.dev fields (tool_use, reasoning_efforts) without stale catalog clobber.
    const after = try resolver.resolve(
        alloc,
        provider,
        .{ .endpoint = "unused" },
        "listed-reasoner",
        lookup_capabilities(raw, "listed-reasoner"),
    );
    try std.testing.expectEqual(model_capabilities.ImageInputSupport.native, after.image_input_support);
    try std.testing.expect(after.supports_vision and after.supports_file_input);
    try std.testing.expect(after.supports_tool_use);
    try std.testing.expectEqual(@as(?u32, 1000), after.context_window);
    try expectLabels(&.{ "low", "high" }, after.reasoning_efforts);

    // An undeclared model also resolves via live lookup on the SAME already-ready
    // resolver even when the caller supplies an .unknown fallback.
    const undeclared_ready = try resolver.resolve(
        alloc,
        provider,
        .{ .endpoint = "unused" },
        "openai/listed-reasoner",
        .{ .image_input_support = .unknown },
    );
    try std.testing.expectEqual(model_capabilities.ImageInputSupport.native, undeclared_ready.image_input_support);
    try std.testing.expect(undeclared_ready.supports_vision and undeclared_ready.supports_file_input);
    try std.testing.expect(undeclared_ready.supports_tool_use);

    // A fresh idle resolver also picks up models.dev capabilities on first resolve.
    var fresh_resolver: gateway_provider.CapabilityResolver = .{};
    defer fresh_resolver.deinit(alloc);
    const undeclared = try fresh_resolver.resolve(
        alloc,
        provider,
        .{ .endpoint = "unused" },
        "openai/listed-reasoner",
        .{ .image_input_support = .unknown },
    );
    try std.testing.expectEqual(model_capabilities.ImageInputSupport.native, undeclared.image_input_support);
    try std.testing.expect(undeclared.supports_vision and undeclared.supports_file_input);
}

test "configured JSON object capability follows transport not tool metadata or model identity" {
    const alloc = std.testing.allocator;
    for ([_]definitions.Protocol{ .@"openai-chat-completions", .@"openai-responses", .@"anthropic-messages" }) |protocol| {
        const json = try std.fmt.allocPrint(alloc,
            \\{{"p":{{"protocol":"{s}","base_url":"https://example.test/v1","auth":{{"type":"none"}},"model_metadata":{{"tools":{{"supports_tool_use":true}},"no-tools":{{"supports_tool_use":false}}}}}}}}
        , .{@tagName(protocol)});
        defer alloc.free(json);
        var registry = try definitions.Registry.parse_json(alloc, json);
        defer registry.deinit(alloc);
        const raw: ?*anyopaque = @ptrCast(@constCast(registry.get("p").?));
        const expected = protocol != .@"anthropic-messages";
        for ([_][]const u8{ "tools", "no-tools", "unknown-judge" }) |model| {
            const capabilities = lookup_capabilities(raw, model);
            try std.testing.expectEqual(expected, capabilities.supports_json_object);
            const merged = model_capabilities.mergeCapabilities(capabilities, .{ .supports_tool_use = !capabilities.supports_tool_use });
            try std.testing.expectEqual(expected, merged.supports_json_object);
        }
        try std.testing.expect(lookup_capabilities(raw, "tools").supports_tool_use);
        try std.testing.expect(!lookup_capabilities(raw, "no-tools").supports_tool_use);
    }
}

test "configured computer capability resolves model defaults and per model overrides" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        protocol: definitions.Protocol,
        anthropic_default: model_capabilities.Computer,
        openai_default: model_capabilities.Computer,
        toolset_override: model_capabilities.Computer,
        legacy_override: model_capabilities.Computer,
        openai_override: model_capabilities.Computer,
    }{
        .{ .protocol = .@"openai-chat-completions", .anthropic_default = .none, .openai_default = .none, .toolset_override = .none, .legacy_override = .none, .openai_override = .none },
        .{ .protocol = .@"openai-responses", .anthropic_default = .none, .openai_default = .openai_computer, .toolset_override = .none, .legacy_override = .none, .openai_override = .openai_computer },
        .{ .protocol = .@"anthropic-messages", .anthropic_default = .anthropic_toolset, .openai_default = .none, .toolset_override = .anthropic_toolset, .legacy_override = .anthropic_20251124, .openai_override = .none },
    };
    for (cases) |case| {
        const json = try std.fmt.allocPrint(alloc,
            \\{{"p":{{"protocol":"{s}","base_url":"https://example.test/v1","auth":{{"type":"none"}},"model_metadata":{{"toolset":{{"computer":"anthropic_toolset"}},"legacy":{{"computer":"anthropic_20251124"}},"responses":{{"computer":"openai_computer"}},"claude-opus-5-5":{{"computer":"none"}},"gpt-5.4":{{"computer":"none"}},"claude-opus-4-8":{{}}}}}}}}
        , .{@tagName(case.protocol)});
        defer alloc.free(json);
        var registry = try definitions.Registry.parse_json(alloc, json);
        defer registry.deinit(alloc);
        const raw: ?*anyopaque = @ptrCast(@constCast(registry.get("p").?));
        const models = [_]struct { id: []const u8, expected: model_capabilities.Computer, override: ?model_capabilities.Computer = null }{
            .{ .id = "toolset", .expected = case.toolset_override, .override = .anthropic_toolset },
            .{ .id = "legacy", .expected = case.legacy_override, .override = .anthropic_20251124 },
            .{ .id = "responses", .expected = case.openai_override, .override = .openai_computer },
            .{ .id = "claude-opus-5-5", .expected = .none, .override = .none },
            .{ .id = "gpt-5.4", .expected = .none, .override = .none },
            .{ .id = "claude-opus-4-8", .expected = case.anthropic_default },
            .{ .id = "claude-fable-5-1", .expected = case.anthropic_default },
            .{ .id = "unrecognized", .expected = .none },
        };
        for (models) |model| {
            const actual = lookup_capabilities(raw, model.id);
            try std.testing.expectEqual(model.expected, actual.computer);
            try std.testing.expectEqual(model.override, actual.computer_override);
            const cached = model_capabilities.mergeCapabilities(actual, .{ .supports_tool_use = true });
            try std.testing.expectEqual(model.expected, cached.computer);
            try std.testing.expectEqual(model.override, cached.computer_override);
        }
        var unconfigured = registry.get("p").?.*;
        unconfigured.model_metadata = &.{};
        try std.testing.expectEqual(case.openai_default, lookup_capabilities(@ptrCast(&unconfigured), "gpt-5.4").computer);
    }
}

test "configured Fast mode requires a declaration and Responses in lookup and catalog" {
    const alloc = std.testing.allocator;
    const models = [_]struct { id: []const u8, declared: ?bool }{
        .{ .id = "disabled", .declared = false },
        .{ .id = "enabled", .declared = true },
        .{ .id = "unspecified-fast", .declared = null },
    };
    for ([_]definitions.Protocol{ .@"openai-chat-completions", .@"openai-responses", .@"anthropic-messages" }) |protocol| {
        const json = try std.fmt.allocPrint(alloc,
            \\{{"p":{{"protocol":"{s}","base_url":"https://example.test/v1","auth":{{"type":"none"}},"model_metadata":{{"enabled":{{"supports_fast_mode":true}},"disabled":{{"supports_fast_mode":false}},"unspecified-fast":{{}}}}}}}}
        , .{@tagName(protocol)});
        defer alloc.free(json);
        var registry = try definitions.Registry.parse_json(alloc, json);
        defer registry.deinit(alloc);
        const raw: ?*anyopaque = @ptrCast(@constCast(registry.get("p").?));
        var result = try fetch_catalog(raw, alloc, .{ .endpoint = "unused" });
        defer catalog.freeModelCatalog(alloc, &result.catalog);
        var resolver: gateway_provider.CapabilityResolver = .{};
        defer resolver.deinit(alloc);
        resolver.adoptOwnedCatalog(alloc, .{ .context = raw, .fetch_fn = fetch_catalog }, .{ .public_only = .no_credential }, &result.catalog);
        const entries = resolver.catalogEntries().?;
        try std.testing.expectEqual(@as(usize, 0), result.catalog.items.len);
        try std.testing.expectEqual(models.len, entries.len);
        for (models, entries) |model, entry| {
            const expected = (model.declared orelse false) and protocol == .@"openai-responses";
            const expected_known = protocol != .@"openai-responses" or model.declared != null;
            try std.testing.expectEqualStrings(model.id, entry.id);
            try std.testing.expectEqual(model.declared, registry.get("p").?.model(model.id).?.supports_fast_mode);
            const direct = lookup_capabilities(raw, model.id);
            const cached = resolver.available(model.id, .{});
            try std.testing.expectEqual(expected, direct.supports_fast_mode);
            try std.testing.expectEqual(expected, entry.supports_fast_mode);
            try std.testing.expectEqual(expected_known, entry.fast_mode_known);
            try std.testing.expectEqual(expected, cached.supports_fast_mode);
            // A declaration exposes the control; only the preference enables it.
            for ([_]model_capabilities.Capabilities{ direct, cached }) |capabilities| {
                try std.testing.expect(!model_capabilities.resolveProviderOptionsForCapabilities(capabilities, .auto, false).fast);
                try std.testing.expectEqual(expected, model_capabilities.resolveProviderOptionsForCapabilities(capabilities, .auto, true).fast);
            }
        }
        try std.testing.expect(!lookup_capabilities(raw, "unknown-fast").supports_fast_mode);
    }
}

/// Loopback HTTP server answering one scripted reply and recording the
/// request head.
const ListingServer = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server = undefined,
    reply: []const u8 = "",
    head: [8192]u8 = undefined,
    head_len: usize = 0,
    thread: ?std.Thread = null,

    fn start(self: *ListingServer, reply: []const u8) !void {
        self.* = .{ .reply = reply };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(self.io_backend.io(), .{ .reuse_address = true });
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *ListingServer) void {
        const zio = self.io_backend.io();
        var connection = self.server.accept(zio) catch return;
        defer connection.close(zio);
        var buffer: [4096]u8 = undefined;
        var reader = connection.reader(zio, &buffer);
        while (!std.mem.endsWith(u8, self.head[0..self.head_len], "\r\n\r\n") and self.head_len < self.head.len) {
            self.head[self.head_len] = reader.interface.takeByte() catch return;
            self.head_len += 1;
        }
        client_mod.writeLoopbackGatewayBytes(zio, connection, self.reply) catch return;
    }

    fn finish(self: *ListingServer) []const u8 {
        if (self.thread) |thread| thread.join();
        self.thread = null;
        return self.head[0..self.head_len];
    }

    fn deinit(self: *ListingServer) void {
        _ = self.finish();
        self.server.deinit(self.io_backend.io());
    }

    fn port(self: *ListingServer) u16 {
        return self.server.socket.address.getPort();
    }
};

fn listingReply(comptime status: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, body.len }) ++ body;
}

fn hasHeader(head: []const u8, line: []const u8) bool {
    return std.ascii.findIgnoreCase(head, line) != null;
}

fn fetchIds(alloc: Allocator, providers_json: []const u8, access: credentials.CatalogAccess) !std.ArrayList(catalog.ModelCatalogEntry) {
    var registry = try definitions.Registry.parse_json(alloc, providers_json);
    defer registry.deinit(alloc);
    const raw: ?*anyopaque = @ptrCast(@constCast(&registry.definitions[0]));
    return switch (try fetch_catalog(raw, alloc, .{ .endpoint = "unused", .access = access, .view = .picker })) {
        .catalog => |entries| entries,
        .failure => error.TestUnexpectedResult,
    };
}

fn expectIds(expected: []const []const u8, entries: []const catalog.ModelCatalogEntry) !void {
    try std.testing.expectEqual(expected.len, entries.len);
    for (expected, entries) |id, entry| try std.testing.expectEqualStrings(id, entry.id);
}

test "configured listings scope credentials and merge endpoint ids with metadata" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const installed = try InstalledCatalog.install();
    defer installed.restore();
    const cases = [_]struct {
        protocol: definitions.Protocol,
        base_path: []const u8,
        auth: []const u8,
        access: credentials.CatalogAccess,
        reply: []const u8,
        metadata: []const u8,
        ids: []const []const u8,
        authorization: bool = false,
        api_key: bool = false,
    }{
        .{
            .protocol = .@"openai-chat-completions",
            .base_path = "/v1",
            .auth = "{\"type\":\"bearer\"}",
            .access = credentials.catalogAccessForCredential(.configured, "sk-test"),
            .reply = listingReply("200 OK",
                \\{"object":"list","data":[{"id":"zeta","owned_by":"x"},{"id":"listed-reasoner"},{"id":"alpha"},{"id":"zeta"},{"id":""},{"nope":1}]}
            ),
            .metadata = "{\"alpha\":{\"context_window\":77},\"meta-only\":{}}",
            .ids = &.{ "alpha", "listed-reasoner", "meta-only", "zeta" },
            .authorization = true,
        },
        .{
            .protocol = .@"anthropic-messages",
            .base_path = "",
            .auth = "{\"type\":\"x-api-key\"}",
            .access = credentials.catalogAccessForCredential(.configured, "ant-key"),
            .reply = listingReply("200 OK",
                \\{"data":[{"id":"claude-b","type":"model"},{"id":"claude-a"}],"has_more":false}
            ),
            .metadata = "{}",
            .ids = &.{ "claude-a", "claude-b" },
            .api_key = true,
        },
        .{
            .protocol = .@"openai-responses",
            .base_path = "/v1",
            .auth = "{\"type\":\"none\"}",
            .access = .{ .public_only = .no_credential },
            .reply = listingReply("200 OK",
                \\{"data":[{"id":"llama3","supports_fast_mode":false},{"id":"remote-only-fast","supports_fast_mode":true},{"id":"disabled","supports_fast_mode":true}]}
            ),
            .metadata = "{\"llama3\":{\"supports_fast_mode\":true},\"disabled\":{\"supports_fast_mode\":false}}",
            .ids = &.{ "disabled", "llama3", "remote-only-fast" },
        },
    };
    for (cases) |case| {
        var server: ListingServer = undefined;
        try server.start(case.reply);
        defer server.deinit();
        const json = try std.fmt.allocPrint(alloc,
            \\{{"p":{{"protocol":"{s}","base_url":"http://127.0.0.1:{d}{s}","auth":{s},"model_metadata":{s}}}}}
        , .{ @tagName(case.protocol), server.port(), case.base_path, case.auth, case.metadata });
        defer alloc.free(json);
        var entries = try fetchIds(alloc, json, case.access);
        defer catalog.freeModelCatalog(alloc, &entries);
        const head = server.finish();
        try std.testing.expect(std.mem.startsWith(u8, head, "GET /v1/models HTTP/1.1\r\n"));
        try std.testing.expectEqual(case.authorization, hasHeader(head, "authorization:"));
        try std.testing.expectEqual(case.api_key, hasHeader(head, "x-api-key:"));
        try std.testing.expectEqual(case.protocol == .@"anthropic-messages", hasHeader(head, "anthropic-version:"));
        try expectIds(case.ids, entries.items);
        switch (case.protocol) {
            .@"openai-chat-completions" => {
                try std.testing.expect(hasHeader(head, "authorization: Bearer sk-test\r\n"));
                try std.testing.expectEqual(@as(u32, 77), entries.items[0].context_window);
                try std.testing.expectEqual(@as(u32, 400000), entries.items[1].context_window);
                try std.testing.expectEqual(@as(u32, 0), entries.items[1].max_tokens);
                try std.testing.expectEqual(@as(usize, 2), entries.items[1].reasoning_efforts.items.len);
                try std.testing.expect(entries.items[1].has_vision);
            },
            .@"anthropic-messages" => {
                try std.testing.expect(hasHeader(head, "x-api-key: ant-key\r\n"));
                try std.testing.expect(hasHeader(head, "anthropic-version: 2023-06-01\r\n"));
            },
            .@"openai-responses" => {
                // Endpoint hints never override explicit settings metadata.
                try std.testing.expect(!entries.items[0].supports_fast_mode);
                try std.testing.expect(entries.items[0].fast_mode_known);
                try std.testing.expect(entries.items[1].supports_fast_mode);
                try std.testing.expect(entries.items[1].fast_mode_known);
                try std.testing.expect(!entries.items[2].supports_fast_mode);
                try std.testing.expect(!entries.items[2].fast_mode_known);
            },
        }
    }
}

test "endpoint failures degrade to the metadata list without an error" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var server: ListingServer = undefined;
    try server.start(listingReply("401 Unauthorized", "{\"error\":\"bad key\"}"));
    defer server.deinit();
    var providers: [512]u8 = undefined;
    const rejected = try std.fmt.bufPrint(&providers,
        \\{{"p":{{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:{d}/v1","auth":{{"type":"bearer"}},"model_metadata":{{"b":{{}},"a":{{}}}}}}}}
    , .{server.port()});
    var after_401 = try fetchIds(alloc, rejected, credentials.catalogAccessForCredential(.configured, "k"));
    defer catalog.freeModelCatalog(alloc, &after_401);
    try expectIds(&.{ "a", "b" }, after_401.items);

    var offline_registry = try definitions.Registry.parse_json(alloc, rejected);
    defer offline_registry.deinit(alloc);
    var offline_definition = offline_registry.definitions[0];
    var offline_url: [128]u8 = undefined;
    // Reserve an ephemeral port without listening: connection refusal does
    // not depend on another service staying absent from a fixed port.
    const reserved = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    const socket = try reserved.bind(std.testing.io, .{ .mode = .stream, .protocol = .tcp });
    defer socket.close(std.testing.io);
    offline_definition.base_url = try std.fmt.bufPrint(&offline_url, "http://127.0.0.1:{d}/v1", .{socket.address.getPort()});
    var offline_result = try fetch_catalog(@ptrCast(&offline_definition), alloc, .{ .endpoint = "unused", .access = credentials.catalogAccessForCredential(.configured, "k"), .view = .picker });
    defer catalog.freeModelCatalog(alloc, &offline_result.catalog);
    try expectIds(&.{ "a", "b" }, offline_result.catalog.items);

    // A credentialed provider without a credential skips the request entirely.
    var no_key = try fetchIds(alloc, rejected, .{ .public_only = .no_credential });
    defer catalog.freeModelCatalog(alloc, &no_key);
    try expectIds(&.{ "a", "b" }, no_key.items);
}

test "model listing decode ignores malformed bodies" {
    const alloc = std.testing.allocator;
    try std.testing.expect(try parse_model_ids(alloc, "not json") == null);
    try std.testing.expect(try parse_model_ids(alloc, "{\"models\":[]}") == null);
    var ids = (try parse_model_ids(alloc, "{\"data\":[{\"id\":\" padded\"},{\"id\":\"ok\"}]}")).?;
    defer collections.freeStringList(alloc, &ids);
    try std.testing.expectEqual(@as(usize, 1), ids.items.len);
    try std.testing.expectEqualStrings("ok", ids.items[0]);
}

test "CLI listing details show the models.dev output limit without declaring it" {
    const alloc = std.testing.allocator;
    const installed = try InstalledCatalog.install();
    defer installed.restore();
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"p":{"protocol":"openai-responses","base_url":"https://example.test/v1","auth":{"type":"bearer"},"model_metadata":{"listed-reasoner":{},"flat":{"max_output_tokens":55}}}}
    );
    defer registry.deinit(alloc);
    const raw: ?*anyopaque = @ptrCast(@constCast(&registry.definitions[0]));
    // No listing credential is supplied; only the installed catalog and
    // declared metadata participate in this output-limit projection.
    var result = fetch_cli_catalog(raw, alloc, .{ .endpoint = "unused" });
    var loaded = &result.loaded;
    defer {
        collections.freeStringList(alloc, &loaded.ids);
        catalog.freeModelCatalog(alloc, &loaded.details);
    }
    try expectIds(&.{ "flat", "listed-reasoner" }, loaded.details.items);
    try std.testing.expectEqual(@as(u32, 55), loaded.details.items[0].max_tokens);
    try std.testing.expectEqual(@as(u32, 128000), loaded.details.items[1].max_tokens);
    try std.testing.expectEqual(@as(u32, 400000), loaded.details.items[1].context_window);
}

/// Loopback SSE endpoint: reads one request, sends `head`, waits `delay_ms`,
/// sends `tail`, then holds the socket open until `release` so only the
/// client can end the exchange early. The delay is the silence under test,
/// not a synchronization mechanism.
const SilentStreamServer = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server = undefined,
    head: []const u8 = "",
    delay_ms: u64 = 0,
    tail: []const u8 = "",
    release: std.Io.Event = .unset,
    thread: ?std.Thread = null,

    fn start(self: *SilentStreamServer, head: []const u8, delay_ms: u64, tail: []const u8) !void {
        self.* = .{ .head = head, .delay_ms = delay_ms, .tail = tail };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(self.io_backend.io(), .{ .reuse_address = true });
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *SilentStreamServer) void {
        const zio = self.io_backend.io();
        var connection = self.server.accept(zio) catch return;
        defer connection.close(zio);
        var buffer: [4096]u8 = undefined;
        var reader = connection.reader(zio, &buffer);
        var tail: [4]u8 = .{ 0, 0, 0, 0 };
        while (!std.mem.eql(u8, &tail, "\r\n\r\n")) {
            std.mem.copyForwards(u8, tail[0..3], tail[1..4]);
            tail[3] = reader.interface.takeByte() catch return;
        }
        // The body is never inspected; draining it is not needed for the head.
        client_mod.writeLoopbackGatewayBytes(zio, connection, self.head) catch return;
        if (self.delay_ms > 0) io.sleep(self.delay_ms * std.time.ns_per_ms) catch |err| @panic(@errorName(err));
        if (self.tail.len > 0) client_mod.writeLoopbackGatewayBytes(zio, connection, self.tail) catch return;
        self.release.waitUncancelable(io.getIo());
    }

    fn deinit(self: *SilentStreamServer) void {
        self.release.set(io.getIo());
        if (self.thread) |thread| thread.join();
        self.server.deinit(self.io_backend.io());
    }
};

const IdleProbe = struct {
    delivery: streams.DeliveryCertainty = .init(),
    evidence: streams.AttemptEvidence = .{},
    cancel: std.atomic.Value(bool) = .init(false),
    body_started: std.Io.Event = .unset,

    fn ignore(_: *anyopaque, _: streams.Event) !void {}
    fn admit(_: *anyopaque) !void {}

    /// Consumes the whole body as raw bytes; completes on EOF. Like the real
    /// SSE framing, a cancelled request ends as `Cancelled`.
    fn drain(raw: *anyopaque, alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest) anyerror!streams.Result {
        const self: *IdleProbe = @ptrCast(@alignCast(raw));
        self.body_started.set(io.getIo());
        const body = try reader.allocRemaining(alloc, .unlimited);
        if (request.cancel_flag.load(.seq_cst)) {
            mem_utils.free(alloc, body);
            return error.Cancelled;
        }
        return .{ .completed = .{ .completion = .{ .content = body }, .ownership = .owned } };
    }

    fn post(self: *IdleProbe, alloc: Allocator, port: u16, owner: streams.ProviderAttemptOwner, idle_limit_ms: i64) !streams.Result {
        var json: [256]u8 = undefined;
        var registry = try definitions.Registry.parse_json(alloc, try std.fmt.bufPrint(&json,
            \\{{"p":{{"protocol":"openai-responses","base_url":"http://127.0.0.1:{d}/v1","auth":{{"type":"none"}}}}}}
        , .{port}));
        defer registry.deinit(alloc);
        var context: u8 = 0;
        const request: streams.ModelRequest = .{
            .credential = .{ .direct = .{ .secret_bytes = "", .source = .configured } },
            .model = "m",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &self.delivery,
            .attempt_evidence = &self.evidence,
            .events = .{ .context = &context, .emit_fn = ignore },
            .admission = .{ .context = &context, .admit_fn = admit },
            .cancel_flag = &self.cancel,
            .provider_attempt_owner = owner,
        };
        return postWithIdleLimit(alloc, registry.get("p").?, request, null, "{}", &.{}, .{ .context = self, .consume_fn = drain }, idle_limit_ms);
    }
};

const sse_head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";

test "agent stream silent after the head past the idle bound ends as a possibly-sent stall" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var server: SilentStreamServer = undefined;
    try server.start(sse_head, 0, "");
    defer server.deinit();
    var probe: IdleProbe = .{};
    try std.testing.expectError(error.StreamStalled, probe.post(alloc, server.server.socket.address.getPort(), .agent, 100));
    const evidence = probe.evidence.network_failure.?;
    try std.testing.expectEqual(streams.NetworkFailureCause.stream_stalled, evidence.cause);
    try std.testing.expectEqual(streams.DeliveryCertainty.State.possibly_sent, evidence.delivery);
}

test "stream idle bounds apply only to agent-owned exchanges" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const cases = [_]struct { owner: streams.ProviderAttemptOwner, idle_ms: i64, silent_ms: u64 }{
        .{ .owner = .agent, .idle_ms = 600, .silent_ms = 300 },
        .{ .owner = .transport, .idle_ms = 20, .silent_ms = 200 },
    };
    for (cases) |case| {
        var server: SilentStreamServer = undefined;
        try server.start(sse_head, case.silent_ms, "data: {}\n\n");
        server.release.set(io.getIo());
        defer server.deinit();
        var probe: IdleProbe = .{};
        var result = try probe.post(alloc, server.server.socket.address.getPort(), case.owner, case.idle_ms);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings("data: {}\n\n", result.completed.completion.content.?);
        try std.testing.expect(probe.evidence.network_failure == null);
    }
}

test "cancellation wins over an armed stream idle bound" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var server: SilentStreamServer = undefined;
    try server.start(sse_head, 0, "");
    defer server.deinit();
    var probe: IdleProbe = .{};
    const Canceller = struct {
        fn run(state: *IdleProbe) void {
            // `drain` is entered only after the response head armed the watch.
            state.body_started.waitUncancelable(io.getIo());
            state.cancel.store(true, .seq_cst);
        }
    };
    const canceller = try std.Thread.spawn(.{}, Canceller.run, .{&probe});
    defer {
        probe.body_started.set(io.getIo());
        canceller.join();
    }
    try std.testing.expectError(error.Cancelled, probe.post(alloc, server.server.socket.address.getPort(), .agent, 10_000));
}

test "PostOperation defaults keep_alive and reuse_connection to true" {
    var dummy_client: http_proxy.Client = .{ .allocator = std.testing.allocator, .io = io.getIo() };
    defer dummy_client.deinit();
    const op = client_mod.PostOperation{
        .client = &dummy_client,
        .uri = try std.Uri.parse("http://127.0.0.1:8080/v1/responses"),
        .authorization = null,
    };
    try std.testing.expect(op.keep_alive);
    try std.testing.expect(op.reuse_connection);
}

const KeepAlivePoolServer = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server = undefined,
    body: []const u8 = "data: ok\n\n",
    close_after_first_on_conn: usize = 0,
    first_conn_closed: std.Io.Event = .unset,
    accept_count: std.atomic.Value(usize) = .init(0),
    request_count: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    worker_threads: [16]?std.Thread = .{null} ** 16,
    worker_count: usize = 0,

    fn start(self: *KeepAlivePoolServer, body: []const u8, close_after_first_on_conn: usize) !void {
        self.* = .{ .body = body, .close_after_first_on_conn = close_after_first_on_conn };
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(self.io_backend.io(), .{ .reuse_address = true });
        self.thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    fn acceptLoop(self: *KeepAlivePoolServer) void {
        const sio = self.io_backend.io();
        while (!self.stop.load(.seq_cst)) {
            const conn = self.server.accept(sio) catch return;
            if (self.stop.load(.seq_cst)) {
                conn.close(sio);
                return;
            }
            const conn_index = self.accept_count.fetchAdd(1, .seq_cst) + 1;
            if (self.worker_count < self.worker_threads.len) {
                const idx = self.worker_count;
                self.worker_count += 1;
                self.worker_threads[idx] = std.Thread.spawn(.{}, handleConn, .{ self, conn, conn_index }) catch {
                    conn.close(sio);
                    return;
                };
            } else {
                handleConn(self, conn, conn_index);
            }
        }
    }

    fn handleConn(self: *KeepAlivePoolServer, conn: std.Io.net.Stream, conn_index: usize) void {
        const sio = self.io_backend.io();
        defer {
            conn.close(sio);
            if (self.close_after_first_on_conn != 0 and conn_index == self.close_after_first_on_conn) {
                self.first_conn_closed.set(io.getIo());
            }
        }
        var rbuf: [4096]u8 = undefined;
        var reader = conn.reader(sio, &rbuf);
        var served_on_conn: usize = 0;
        while (!self.stop.load(.seq_cst)) {
            var head_buf: [4096]u8 = undefined;
            var head_len: usize = 0;
            while (head_len < head_buf.len) {
                head_buf[head_len] = reader.interface.takeByte() catch return;
                head_len += 1;
                if (std.mem.endsWith(u8, head_buf[0..head_len], "\r\n\r\n")) break;
            }
            if (!std.mem.endsWith(u8, head_buf[0..head_len], "\r\n\r\n")) return;
            const head = head_buf[0..head_len];
            var content_len: usize = 0;
            var lines = std.mem.splitSequence(u8, head, "\r\n");
            while (lines.next()) |line| {
                const prefix = "content-length:";
                if (line.len >= prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) {
                    content_len = std.fmt.parseUnsigned(usize, std.mem.trim(u8, line[prefix.len..], " \t"), 10) catch 0;
                }
            }
            if (content_len > 0) reader.interface.discardAll(content_len) catch return;
            _ = self.request_count.fetchAdd(1, .seq_cst);
            served_on_conn += 1;

            var reply_buf: [512]u8 = undefined;
            const reply = std.fmt.bufPrint(
                &reply_buf,
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: keep-alive\r\n\r\n{s}",
                .{ self.body.len, self.body },
            ) catch return;
            client_mod.writeLoopbackGatewayBytes(sio, conn, reply) catch return;
            // Optionally close the socket right after sending a keep-alive reply
            // to simulate a server-side idle drop before the next turn.
            if (self.close_after_first_on_conn != 0 and conn_index == self.close_after_first_on_conn and served_on_conn == 1) {
                return;
            }
        }
    }

    fn port(self: *const KeepAlivePoolServer) u16 {
        return self.server.socket.address.getPort();
    }

    fn deinit(self: *KeepAlivePoolServer) void {
        const sio = self.io_backend.io();
        self.stop.store(true, .seq_cst);
        if (self.server.socket.address.connect(sio, .{ .mode = .stream })) |wake| wake.close(sio) else |_| {}
        if (self.thread) |thread| thread.join();
        for (self.worker_threads[0..self.worker_count]) |maybe_thread| {
            if (maybe_thread) |thread| thread.join();
        }
        self.server.deinit(sio);
    }
};

test "configured_http.post reuses a single pooled TCP connection across sequential keep-alive turns" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    resetSharedTransport();

    var server: KeepAlivePoolServer = undefined;
    try server.start("data: reused\n\n", 0);
    defer server.deinit();
    defer resetSharedTransport();

    var i: usize = 0;
    while (i < 3) : (i += 1) {
        var probe: IdleProbe = .{};
        var result = try probe.post(alloc, server.port(), .agent, 5_000);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings("data: reused\n\n", result.completed.completion.content.?);
    }

    try std.testing.expectEqual(@as(usize, 3), server.request_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), server.accept_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), shared_transport.idleCount());

    resetSharedTransport();
    try std.testing.expectEqual(@as(usize, 0), shared_transport.idleCount());
}

test "configured_http.post handles concurrent requests on the shared pool safely" {
    try test_tier.requireSlow();
    resetSharedTransport();

    var server: KeepAlivePoolServer = undefined;
    try server.start("data: parallel\n\n", 0);
    defer server.deinit();
    defer resetSharedTransport();

    const Worker = struct {
        port: u16,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            var turn: usize = 0;
            while (turn < 2) : (turn += 1) {
                var probe: IdleProbe = .{};
                var result = probe.post(std.testing.allocator, self.port, .agent, 5_000) catch {
                    self.failed.store(true, .seq_cst);
                    return;
                };
                defer result.deinit(std.testing.allocator);
                const content = result.completed.completion.content orelse {
                    self.failed.store(true, .seq_cst);
                    return;
                };
                if (!std.mem.eql(u8, content, "data: parallel\n\n")) {
                    self.failed.store(true, .seq_cst);
                    return;
                }
            }
        }
    };

    var workers: [6]Worker = undefined;
    var threads: [6]std.Thread = undefined;
    for (0..workers.len) |idx| {
        workers[idx] = .{ .port = server.port() };
        threads[idx] = try std.Thread.spawn(.{}, Worker.run, .{&workers[idx]});
    }
    for (threads) |thread| thread.join();
    for (&workers) |*worker| try std.testing.expect(!worker.failed.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 12), server.request_count.load(.seq_cst));

    resetSharedTransport();
    try std.testing.expectEqual(@as(usize, 0), shared_transport.idleCount());
}

const ProxyHopServer = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server = undefined,
    body: []const u8 = "",
    accept_count: std.atomic.Value(usize) = .init(0),
    request_count: std.atomic.Value(usize) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(self: *ProxyHopServer, body: []const u8) !void {
        self.* = .{ .body = body };
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.server = try address.listen(self.io_backend.io(), .{ .reuse_address = true });
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *ProxyHopServer) void {
        const sio = self.io_backend.io();
        while (!self.stop.load(.seq_cst)) {
            const conn = self.server.accept(sio) catch return;
            defer conn.close(sio);
            if (self.stop.load(.seq_cst)) return;
            _ = self.accept_count.fetchAdd(1, .seq_cst);

            var rbuf: [4096]u8 = undefined;
            var reader = conn.reader(sio, &rbuf);
            // Consume CONNECT head and establish the tunnel.
            var tail: [4]u8 = .{ 0, 0, 0, 0 };
            while (!std.mem.eql(u8, &tail, "\r\n\r\n")) {
                std.mem.copyForwards(u8, tail[0..3], tail[1..4]);
                tail[3] = reader.interface.takeByte() catch return;
            }
            client_mod.writeLoopbackGatewayBytes(sio, conn, "HTTP/1.1 200 Connection Established\r\n\r\n") catch return;

            // Serve keep-alive HTTP/1.1 POST requests over the established tunnel.
            while (!self.stop.load(.seq_cst)) {
                var head_buf: [4096]u8 = undefined;
                var head_len: usize = 0;
                while (head_len < head_buf.len) {
                    head_buf[head_len] = reader.interface.takeByte() catch break;
                    head_len += 1;
                    if (std.mem.endsWith(u8, head_buf[0..head_len], "\r\n\r\n")) break;
                }
                if (!std.mem.endsWith(u8, head_buf[0..head_len], "\r\n\r\n")) break;
                var content_len: usize = 0;
                var lines = std.mem.splitSequence(u8, head_buf[0..head_len], "\r\n");
                while (lines.next()) |line| {
                    const prefix = "content-length:";
                    if (line.len >= prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) {
                        content_len = std.fmt.parseUnsigned(usize, std.mem.trim(u8, line[prefix.len..], " \t"), 10) catch 0;
                    }
                }
                if (content_len > 0) reader.interface.discardAll(content_len) catch break;
                _ = self.request_count.fetchAdd(1, .seq_cst);
                var reply_buf: [512]u8 = undefined;
                const reply = std.fmt.bufPrint(
                    &reply_buf,
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: keep-alive\r\n\r\n{s}",
                    .{ self.body.len, self.body },
                ) catch break;
                client_mod.writeLoopbackGatewayBytes(sio, conn, reply) catch break;
            }
        }
    }

    fn port(self: *const ProxyHopServer) u16 {
        return self.server.socket.address.getPort();
    }

    fn deinit(self: *ProxyHopServer) void {
        const sio = self.io_backend.io();
        self.stop.store(true, .seq_cst);
        if (self.server.socket.address.connect(sio, .{ .mode = .stream })) |wake| wake.close(sio) else |_| {}
        if (self.thread) |thread| thread.join();
        self.server.deinit(sio);
    }
};

test "configured_http.post isolates pooled connections across proxy environments" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    resetSharedTransport();

    const previous_getenv = http_proxy.getenv;
    http_proxy.getenv = io.getenv;
    defer http_proxy.getenv = previous_getenv;

    var proxy_a: ProxyHopServer = undefined;
    try proxy_a.start("proxy-a");
    defer proxy_a.deinit();

    var proxy_b: ProxyHopServer = undefined;
    try proxy_b.start("proxy-b");
    defer proxy_b.deinit();
    defer resetSharedTransport();

    var env_a = std.process.Environ.Map.init(alloc);
    defer env_a.deinit();
    var proxy_a_url_buf: [64]u8 = undefined;
    try env_a.put("http_proxy", try std.fmt.bufPrint(&proxy_a_url_buf, "http://127.0.0.1:{d}", .{proxy_a.port()}));

    var env_b = std.process.Environ.Map.init(alloc);
    defer env_b.deinit();
    var proxy_b_url_buf: [64]u8 = undefined;
    try env_b.put("http_proxy", try std.fmt.bufPrint(&proxy_b_url_buf, "http://127.0.0.1:{d}", .{proxy_b.port()}));

    // Both sessions target the exact same origin host and port.
    const origin_port: u16 = 18080;
    {
        var scope_a = io.bindEnvironment(&env_a);
        defer scope_a.deinit();
        var probe: IdleProbe = .{};
        var r1 = try probe.post(alloc, origin_port, .agent, 5_000);
        defer r1.deinit(alloc);
        try std.testing.expectEqualStrings("proxy-a", r1.completed.completion.content.?);
    }
    {
        var scope_b = io.bindEnvironment(&env_b);
        defer scope_b.deinit();
        var probe: IdleProbe = .{};
        var r2 = try probe.post(alloc, origin_port, .agent, 5_000);
        defer r2.deinit(alloc);
        try std.testing.expectEqualStrings("proxy-b", r2.completed.completion.content.?);
    }
    {
        var scope_a = io.bindEnvironment(&env_a);
        defer scope_a.deinit();
        var probe: IdleProbe = .{};
        var r3 = try probe.post(alloc, origin_port, .agent, 5_000);
        defer r3.deinit(alloc);
        try std.testing.expectEqualStrings("proxy-a", r3.completed.completion.content.?);
    }

    try std.testing.expectEqual(@as(usize, 1), proxy_a.accept_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), proxy_a.request_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), proxy_b.accept_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), proxy_b.request_count.load(.seq_cst));
}

test "cancelled and stalled keep-alive streams close sockets instead of pooling them" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    resetSharedTransport();
    defer resetSharedTransport();

    const keep_alive_head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: keep-alive\r\n\r\n";

    // Idle stall on a keep-alive response must close and destroy the socket.
    {
        var server: SilentStreamServer = undefined;
        try server.start(keep_alive_head, 0, "");
        defer server.deinit();
        var probe: IdleProbe = .{};
        try std.testing.expectError(error.StreamStalled, probe.post(alloc, server.server.socket.address.getPort(), .agent, 80));
        try std.testing.expectEqual(@as(usize, 0), shared_transport.idleCount());
    }

    // Cancellation on a keep-alive response must close and destroy the socket.
    {
        var server: SilentStreamServer = undefined;
        try server.start(keep_alive_head, 0, "");
        defer server.deinit();
        var probe: IdleProbe = .{};
        const Canceller = struct {
            fn run(state: *IdleProbe) void {
                state.body_started.waitUncancelable(io.getIo());
                state.cancel.store(true, .seq_cst);
            }
        };
        const canceller = try std.Thread.spawn(.{}, Canceller.run, .{&probe});
        defer {
            probe.body_started.set(io.getIo());
            canceller.join();
        }
        try std.testing.expectError(error.Cancelled, probe.post(alloc, server.server.socket.address.getPort(), .agent, 10_000));
        try std.testing.expectEqual(@as(usize, 0), shared_transport.idleCount());
    }
}

test "configured_http.post recovers transparently from a server-closed stale keep-alive socket" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    resetSharedTransport();

    // Server closes connection #1 immediately after replying with Connection: keep-alive.
    var server: KeepAlivePoolServer = undefined;
    try server.start("data: fresh\n\n", 1);
    defer server.deinit();
    defer resetSharedTransport();

    {
        var probe: IdleProbe = .{};
        var first = try probe.post(alloc, server.port(), .agent, 5_000);
        defer first.deinit(alloc);
        try std.testing.expectEqualStrings("data: fresh\n\n", first.completed.completion.content.?);
    }
    try std.testing.expectEqual(@as(usize, 1), server.accept_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), shared_transport.idleCount());

    // Wait deterministically until the server has closed connection #1.
    server.first_conn_closed.waitUncancelable(io.getIo());

    {
        var probe: IdleProbe = .{};
        var second = try probe.post(alloc, server.port(), .agent, 5_000);
        defer second.deinit(alloc);
        try std.testing.expectEqualStrings("data: fresh\n\n", second.completed.completion.content.?);
        try std.testing.expect(probe.evidence.network_failure == null);
    }
    try std.testing.expectEqual(@as(usize, 2), server.accept_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), server.request_count.load(.seq_cst));
}
