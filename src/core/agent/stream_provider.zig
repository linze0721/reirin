const std = @import("std");
const mem_utils = @import("../shared/mem_utils.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const image_attachments = @import("../images/image_attachments.zig");
const telemetry = @import("../telemetry/telemetry.zig");
const types = @import("../shared/types.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const model_tool_schema = @import("../tooling/model_tool_schema.zig");
const model_provider = @import("../config/model_provider.zig");
const credential_authority = @import("../auth/credential_authority.zig");
const usage_report = @import("../session/usage_report.zig");

const Allocator = std.mem.Allocator;

/// Transport parser callback shapes. Provider boundaries expose `EventSink`;
/// concrete reducers may use these adapters internally.
pub const StreamCallback = *const fn (ctx: *anyopaque, chunk: []const u8) anyerror!void;
pub const ToolStartCallback = *const fn (
    ctx: *anyopaque,
    tool_id: []const u8,
    tool_name: []const u8,
    label_value: ?[]const u8,
    arguments_json: ?[]const u8,
) anyerror!void;

pub const Event = union(enum) {
    content_delta: []const u8,
    reasoning_delta: []const u8,
    tool_started: struct {
        id: []const u8,
        name: []const u8,
        label: ?[]const u8 = null,
        /// Complete arguments borrowed only for synchronous event delivery.
        arguments_json: ?[]const u8 = null,
    },
    tool_input_delta: []const u8,
};

pub const EventSink = struct {
    context: *anyopaque,
    emit_fn: *const fn (context: *anyopaque, event: Event) anyerror!void,

    pub fn emit(self: EventSink, event: Event) !void {
        try self.emit_fn(self.context, event);
    }
};

pub const Admission = struct {
    context: ?*anyopaque = null,
    admit_fn: ?*const fn (context: *anyopaque) anyerror!void = null,

    /// Providers call this exactly once after request serialization and
    /// validation succeed, immediately before delivery can become possible.
    pub fn admit(self: Admission) !void {
        const admit_fn = self.admit_fn orelse return error.ProviderAdmissionMissing;
        try admit_fn(self.context orelse return error.ProviderAdmissionMissing);
    }
};

/// Monotonic evidence for whether a request could have reached its provider.
/// Core uses it to distinguish safe retries from potentially billed delivery.
pub const DeliveryCertainty = struct {
    state: std.atomic.Value(State) = .init(.definitely_unsent),

    pub const State = enum(u8) {
        definitely_unsent,
        possibly_sent,
    };

    pub fn init() DeliveryCertainty {
        return .{};
    }

    pub fn markPossiblySent(self: *DeliveryCertainty) void {
        self.state.store(.possibly_sent, .seq_cst);
    }

    pub fn load(self: *const DeliveryCertainty) State {
        return self.state.load(.seq_cst);
    }
};

/// Selects the layer that owns retries for a provider request.
/// Agent-owned model attempts must not be retried again by the transport.
pub const ProviderAttemptOwner = enum {
    transport,
    agent,
};

pub const NetworkFailureCause = enum {
    transport_interrupted,
    system_resumed,
    /// The network path is provably down (refused, unreachable, DNS). Nothing
    /// was sent; probing it costs nothing and never consumes a provider
    /// attempt.
    connectivity_lost,
    /// The stream produced no bytes past the stall threshold. Positive
    /// evidence that this exchange is dead; restarting it is the recovery.
    stream_stalled,
};

/// Stable native transport evidence consumed by model recovery policy.
/// Providers that cannot distinguish failure stages leave this unset.
pub const NetworkFailureEvidence = struct {
    cause: NetworkFailureCause,
    delivery: DeliveryCertainty.State,
};

pub const AttemptEvidence = struct {
    provider_admitted: bool = false,
    network_failure: ?NetworkFailureEvidence = null,
    callback_error: ?anyerror = null,
    /// Transport measurements survive parser errors and incomplete streams.
    http_status: ?std.http.Status = null,
    first_event_ms: ?i64 = null,
    first_token_ms: ?i64 = null,
    response_model_buf: [1024]u8 = undefined,
    response_model_len: usize = 0,
    rejected_event: ?RejectedEvent = null,

    pub const RejectedEvent = struct {
        // Protocol-owned category, never arbitrary text from the provider.
        kind: []const u8,
        ordinal: usize,
        bytes: usize,
        excerpt: [200]u8 = undefined,
        excerpt_len: usize = 0,

        pub fn content(self: *const RejectedEvent) []const u8 {
            return self.excerpt[0..self.excerpt_len];
        }
    };

    pub fn responseModel(self: *const AttemptEvidence) ?[]const u8 {
        return if (self.response_model_len == 0) null else self.response_model_buf[0..self.response_model_len];
    }

    pub fn observeResponseModel(self: *AttemptEvidence, model: []const u8) void {
        if (model.len == 0 or model.len > self.response_model_buf.len) return;
        @memcpy(self.response_model_buf[0..model.len], model);
        self.response_model_len = model.len;
    }
    pub fn observeToken(self: *AttemptEvidence, text: []const u8) void {
        if (self.first_token_ms == null and text.len > 0)
            self.first_token_ms = @import("../shared/io.zig").milliTimestamp();
    }
};

/// Gives a cooperative single-threaded host a chance to publish UI and runtime
/// state while provider transport remains pending.
pub const CooperativePulse = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque) anyerror!void,

    pub fn pulse(self: CooperativePulse) anyerror!void {
        try self.run(self.ctx);
    }
};

/// Optional native-image fidelity hint. Null on a request preserves each
/// protocol's historical default. Unsupported protocols ignore the hint;
/// compatible endpoints may reject `original` when the selected model lacks it.
pub const ImageDetail = enum { auto, original };

/// Routing for the separate look tool, not native image attachment support.
pub const VisionMode = enum {
    unavailable,
    optional,
    required,
};

pub const BuildBudget = struct {
    deadline: ?std.Io.Clock.Timestamp = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
};

pub const StructuredResponseFormat = struct {
    name: []const u8,
    description: []const u8,
    schema: std.json.Value,
};

pub const DynamicFunctionTool = struct {
    name: []const u8,
    description: []const u8,
    input_schema: std.json.Value,
    mcp_binding: ?types.McpToolBinding = null,
    /// Still listed so the provider tools prefix never shrinks, but its MCP
    /// server no longer offers it; host admission rejects calls to it.
    unavailable: bool = false,
};

pub const ToolSelection = struct {
    registry: tool_dispatch.Registry = .{},
    advertised_names: []const []const u8 = &.{},
    advertised_functions: []const model_tool_schema.FunctionSchema = &.{},
    additional_functions: []const model_tool_schema.FunctionSchema = &.{},
    selected_dynamic: []const DynamicFunctionTool = &.{},
    computer: model_capabilities.Computer = .none,
    computer_display_width: u32 = 1024,
    computer_display_height: u32 = 768,

    pub fn advertisedFunction(self: ToolSelection, name: []const u8) ?model_tool_schema.FunctionSchema {
        for (self.advertised_functions) |function| {
            if (std.mem.eql(u8, function.name, name)) return function;
        }
        return null;
    }
};

pub const CredentialLease = types.CredentialLease;

/// Pure provider input used by request serializers and permission reviewers.
/// Every slice and JSON value is borrowed for the call.
pub const RequestData = struct {
    model: []const u8,
    instructions: []const types.ChatMessage = &.{},
    messages: []const types.ChatMessage,
    tools: ToolSelection = .{},
    tool_choice: types.ToolChoice,
    vision_mode: VisionMode = .unavailable,
    provider_options: model_capabilities.ResolvedProviderOptions,
    budget: ?BuildBudget = null,
    verified_images: ?[]const image_attachments.VerifiedSnapshot = null,
    response_format: ?StructuredResponseFormat = null,
    /// Native JSON-object mode; mutually exclusive with a JSON schema.
    json_object: bool = false,
    image_detail: ?ImageDetail = null,
    telemetry_evidence: ?*AttemptEvidence = null,

    pub fn validatePrompt(self: RequestData) error{InvalidProviderPrompt}!void {
        try validate_prompt_lanes(self.instructions, self.messages);
    }
};

pub fn validate_prompt_lanes(
    instructions: []const types.ChatMessage,
    messages: []const types.ChatMessage,
) error{InvalidProviderPrompt}!void {
    for (instructions) |instruction| {
        if (instruction.role != .system or
            instruction.content == null or
            instruction.images.len != 0 or
            instruction.tool_call_id != null or
            instruction.tool_name != null or
            instruction.tool_calls.len != 0 or
            instruction.provider_replay != null or
            instruction.tool_result_status != null or
            instruction.tool_result_memory != null or
            instruction.permission_feedback)
        {
            return error.InvalidProviderPrompt;
        }
    }
    for (messages) |message| {
        if (message.role == .system) return error.InvalidProviderPrompt;
    }
}

/// Borrowed typed request. Providers own validation, wire serialization,
/// endpoint selection, headers, HTTP, and stream reduction.
pub const ModelRequest = struct {
    credential: types.CredentialLease,
    session_id: ?[]const u8 = null,
    model: []const u8,
    retry_count: usize,
    /// One-based attempt index, independent of the configured retry limit.
    retry_attempt: usize = 1,
    instructions: []const types.ChatMessage = &.{},
    messages: []const types.ChatMessage,
    tools: ToolSelection = .{},
    tool_choice: types.ToolChoice,
    vision_mode: VisionMode = .unavailable,
    provider_options: model_capabilities.ResolvedProviderOptions,
    budget: ?BuildBudget = null,
    verified_images: ?[]const image_attachments.VerifiedSnapshot = null,
    response_format: ?StructuredResponseFormat = null,
    json_object: bool = false,
    image_detail: ?ImageDetail = null,
    /// Exact provider body already built for capacity measurement. Borrowed
    /// for this call and valid until `stream` returns.
    prepared_request_body: ?[]const u8 = null,
    /// Deterministic 16-hex SHA-256 fingerprint over instructions + canonical
    /// ordered wire tools[] for runtime prefix-drift telemetry.
    assembly_fingerprint: ?[16]u8 = null,
    trace_ctx: telemetry.Context,
    content_capture_limit: ?usize,
    /// Optional absolute provider deadline. Transports that support bounded
    /// execution must stop in-flight I/O before returning `error.Timeout`.
    deadline: ?std.Io.Clock.Timestamp = null,
    cooperative_pulse: ?CooperativePulse = null,
    delivery: *DeliveryCertainty,
    attempt_evidence: *AttemptEvidence,
    events: EventSink,
    admission: Admission = .{},
    cancel_flag: *std.atomic.Value(bool),
    provider_attempt_owner: ProviderAttemptOwner = .transport,
    usage_origin: usage_report.FeatureOrigin = .general,
    /// Human-only context-reuse metric; never serialized or used for billing.
    /// Model-backed review requests retain general billing but opt out here.
    cache_rate_eligible: bool = true,

    pub fn data(self: ModelRequest) RequestData {
        return .{
            .model = self.model,
            .instructions = self.instructions,
            .messages = self.messages,
            .tools = self.tools,
            .tool_choice = self.tool_choice,
            .vision_mode = self.vision_mode,
            .provider_options = self.provider_options,
            .budget = self.budget,
            .verified_images = self.verified_images,
            .response_format = self.response_format,
            .json_object = self.json_object,
            .image_detail = self.image_detail,
            .telemetry_evidence = self.attempt_evidence,
        };
    }
};

pub const ResultOwnership = enum {
    borrowed,
    owned,
};

pub const FailureKind = enum {
    invalid_request,
    unauthorized,
    forbidden,
    request_too_large,
    rate_limited,
    server_error,
    bad_gateway,
    unavailable,
    gateway_timeout,
    provider_error,

    /// Unlisted 5xx statuses (reverse-proxy codes such as Cloudflare's
    /// 520-527) are server failures a retry can survive, not request errors.
    pub fn fromHttpStatus(status: std.http.Status) FailureKind {
        return switch (status) {
            .bad_request => .invalid_request,
            .unauthorized => .unauthorized,
            .forbidden => .forbidden,
            .payload_too_large => .request_too_large,
            .too_many_requests => .rate_limited,
            .internal_server_error => .server_error,
            .bad_gateway => .bad_gateway,
            .service_unavailable => .unavailable,
            .gateway_timeout => .gateway_timeout,
            else => if (status.class() == .server_error) .server_error else .provider_error,
        };
    }
};

test "unlisted 5xx statuses are retryable server errors" {
    try std.testing.expectEqual(FailureKind.server_error, FailureKind.fromHttpStatus(@enumFromInt(524)));
    try std.testing.expectEqual(FailureKind.server_error, FailureKind.fromHttpStatus(@enumFromInt(520)));
    try std.testing.expectEqual(FailureKind.server_error, FailureKind.fromHttpStatus(.internal_server_error));
    try std.testing.expectEqual(FailureKind.invalid_request, FailureKind.fromHttpStatus(.bad_request));
    try std.testing.expectEqual(FailureKind.provider_error, FailureKind.fromHttpStatus(.not_found));
}

pub const FailureDiagnostics = struct {
    schema: ?[]u8 = null,
    request_shape: ?[]u8 = null,
};

pub const DeferredUsageReference = struct {
    provider: model_provider.ProviderId,
    generation_id: []const u8,
    scope: []const u8,
    tenant: ?[]const u8 = null,
    account_id: ?[]const u8 = null,
    credential_source: types.CredentialSource,
    credential_identity: ?credential_authority.Identity,
};

pub const UsageUnavailable = enum {
    unbilled,
    possibly_billed,
};

pub const UsageOutcome = union(enum) {
    exact: model_provider.ProviderId,
    deferred: DeferredUsageReference,
    unavailable: UsageUnavailable,
};

pub const Completed = struct {
    completion: types.ModelCompletion = .{},
    usage: UsageOutcome = .{ .unavailable = .unbilled },
    ownership: ResultOwnership = .borrowed,
    /// Native references normally borrow completion/credential fields. Copies
    /// escaping a request allocator own their reference strings separately.
    usage_ownership: ResultOwnership = .borrowed,
};

pub const Failure = struct {
    kind: FailureKind,
    detail: ?[]u8 = null,
    diagnostics: FailureDiagnostics = .{},
    retry_after_seconds: ?u64 = null,
    /// Exact response status when the provider saw one; `kind` alone folds
    /// several codes together.
    http_status: ?std.http.Status = null,
    /// Request path (no authority, query, or fragment) for a 404 diagnostic.
    request_path: ?[]const u8 = null,
    ownership: ResultOwnership = .borrowed,
};

pub const Result = union(enum) {
    completed: Completed,
    failed: Failure,

    /// Returns a fully owned copy, including deferred usage and diagnostics.
    /// The caller releases it with deinit using the same allocator.
    pub fn dupe(self: Result, alloc: Allocator) Allocator.Error!Result {
        switch (self) {
            .failed => |failure| {
                var copy = Result{ .failed = failure };
                copy.failed.ownership = .owned;
                copy.failed.detail = null;
                copy.failed.request_path = null;
                copy.failed.diagnostics = .{};
                errdefer copy.deinit(alloc);
                if (failure.detail) |value| copy.failed.detail = try mem_utils.dupe(alloc, value);
                if (failure.request_path) |value| copy.failed.request_path = try mem_utils.dupe(alloc, value);
                if (failure.diagnostics.schema) |value| copy.failed.diagnostics.schema = try mem_utils.dupe(alloc, value);
                if (failure.diagnostics.request_shape) |value| copy.failed.diagnostics.request_shape = try mem_utils.dupe(alloc, value);
                return copy;
            },
            .completed => |completed| {
                var copy = Result{ .completed = completed };
                copy.completed.ownership = .owned;
                copy.completed.usage = .{ .unavailable = .unbilled };
                copy.completed.usage_ownership = .owned;
                const dst = &copy.completed.completion;
                const src = completed.completion;
                const strings = .{ "content", "generation_id", "resolved_provider", "provider_failure_detail", "provider_state_json" };
                inline for (strings) |field| @field(dst, field) = null;
                dst.tool_calls = &.{};
                dst.billing = null;
                errdefer copy.deinit(alloc);
                inline for (strings) |field| {
                    if (@field(src, field)) |value| @field(dst, field) = try mem_utils.dupe(alloc, value);
                }
                dst.tool_calls = try types.dupeToolCallSlice(alloc, src.tool_calls);
                if (src.billing) |billing| {
                    var owned = billing;
                    owned.model = try mem_utils.dupe(alloc, billing.model);
                    dst.billing = owned;
                }
                // Publish the union only after its fallible payload is complete.
                const usage: UsageOutcome = switch (completed.usage) {
                    .deferred => |reference| .{ .deferred = try dupeUsageReference(alloc, reference) },
                    else => completed.usage,
                };
                copy.completed.usage = usage;
                return copy;
            },
        }
    }

    /// Providers mark allocated response fields as `owned`; test and embedded
    /// providers may return stable borrowed fields instead.
    pub fn deinit(self: *Result, alloc: Allocator) void {
        switch (self.*) {
            .completed => |completed| if (completed.ownership == .owned) {
                if (completed.completion.content) |content| mem_utils.free(alloc, @constCast(content));
                if (completed.completion.generation_id) |id| mem_utils.free(alloc, @constCast(id));
                if (completed.completion.resolved_provider) |provider| mem_utils.free(alloc, @constCast(provider));
                if (completed.completion.billing) |billing| mem_utils.free(alloc, @constCast(billing.model));
                types.freeToolCallSlice(alloc, @constCast(completed.completion.tool_calls));
                if (completed.completion.provider_failure_detail) |detail| mem_utils.free(alloc, @constCast(detail));
                if (completed.completion.provider_state_json) |state| mem_utils.free(alloc, @constCast(state));
                if (completed.usage_ownership == .owned) switch (completed.usage) {
                    .deferred => |reference| {
                        mem_utils.free(alloc, reference.generation_id);
                        mem_utils.free(alloc, reference.scope);
                        if (reference.tenant) |value| mem_utils.free(alloc, value);
                        if (reference.account_id) |value| mem_utils.free(alloc, value);
                    },
                    else => {},
                };
            },
            .failed => |failure| if (failure.ownership == .owned) {
                if (failure.detail) |detail| mem_utils.free(alloc, detail);
                if (failure.request_path) |path| mem_utils.free(alloc, path);
                if (failure.diagnostics.schema) |schema| mem_utils.free(alloc, schema);
                if (failure.diagnostics.request_shape) |shape| mem_utils.free(alloc, shape);
            },
        }
        self.* = undefined;
    }
};

fn dupeUsageReference(alloc: Allocator, source: DeferredUsageReference) Allocator.Error!DeferredUsageReference {
    const generation_id = try mem_utils.dupe(alloc, source.generation_id);
    errdefer mem_utils.free(alloc, generation_id);
    const scope = try mem_utils.dupe(alloc, source.scope);
    errdefer mem_utils.free(alloc, scope);
    const tenant = if (source.tenant) |value| try mem_utils.dupe(alloc, value) else null;
    errdefer if (tenant) |value| mem_utils.free(alloc, value);
    const account_id = if (source.account_id) |value| try mem_utils.dupe(alloc, value) else null;
    return .{
        .provider = source.provider,
        .generation_id = generation_id,
        .scope = scope,
        .tenant = tenant,
        .account_id = account_id,
        .credential_source = source.credential_source,
        .credential_identity = source.credential_identity,
    };
}

test "owned stream result copies survive the source allocator and allocation failures" {
    const source = Result{ .completed = .{
        .completion = .{
            .content = "answer",
            .tool_calls = &.{.{
                .id = "call_1",
                .name = "read_file",
                .arguments_json = "{\"path\":\"file.txt\"}",
                .provisional_id = "pending_1",
                .provider_result = "provider output",
            }},
            .generation_id = "gen_1",
            .provider_failure_detail = "detail",
            .provider_state_json = "[]",
            .billing = .{
                .created_at_ms = 1,
                .model = "fixture-model",
                .total_cost = 0,
                .input_tokens = 3,
                .output_tokens = 1,
                .cache_read_tokens = 0,
                .cache_write_tokens = 0,
                .reasoning_tokens = null,
                .billable_web_search_calls = 0,
            },
            .finish_reason = .tool_calls,
        },
        .usage = .{ .deferred = .{
            .provider = model_provider.ProviderId.named("local"),
            .generation_id = "gen_1",
            .scope = "http://127.0.0.1",
            .tenant = "team",
            .account_id = "account",
            .credential_source = .configured,
            .credential_identity = null,
        } },
    } };
    const Copy = struct {
        fn check(alloc: Allocator, original: Result) !void {
            var copied = blk: {
                var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer scratch.deinit();
                const temporary = try original.dupe(scratch.allocator());
                break :blk try temporary.dupe(alloc);
            };
            defer copied.deinit(alloc);
            const completion = copied.completed.completion;
            try std.testing.expectEqualStrings("answer", completion.content.?);
            try std.testing.expectEqualStrings("gen_1", completion.generation_id.?);
            try std.testing.expectEqualStrings("detail", completion.provider_failure_detail.?);
            try std.testing.expectEqualStrings("[]", completion.provider_state_json.?);
            try std.testing.expectEqualStrings("fixture-model", completion.billing.?.model);
            try std.testing.expectEqualStrings("call_1", completion.tool_calls[0].id);
            try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);
            try std.testing.expectEqualStrings("{\"path\":\"file.txt\"}", completion.tool_calls[0].arguments_json);
            try std.testing.expectEqualStrings("pending_1", completion.tool_calls[0].provisional_id.?);
            try std.testing.expectEqualStrings("provider output", completion.tool_calls[0].provider_result.?);
            const reference = copied.completed.usage.deferred;
            try std.testing.expectEqualStrings("gen_1", reference.generation_id);
            try std.testing.expectEqualStrings("http://127.0.0.1", reference.scope);
            try std.testing.expectEqualStrings("team", reference.tenant.?);
            try std.testing.expectEqualStrings("account", reference.account_id.?);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Copy.check, .{source});
}

test "owned failure copies preserve diagnostics after source teardown and allocation failures" {
    const Copy = struct {
        fn check(alloc: Allocator) !void {
            var copied = blk: {
                var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer scratch.deinit();
                const source = Result{ .failed = .{
                    .kind = .rate_limited,
                    .detail = @constCast("retry later"),
                    .diagnostics = .{ .schema = @constCast("schema"), .request_shape = @constCast("shape") },
                    .retry_after_seconds = 3,
                } };
                const temporary = try source.dupe(scratch.allocator());
                break :blk try temporary.dupe(alloc);
            };
            defer copied.deinit(alloc);
            try std.testing.expectEqualStrings("retry later", copied.failed.detail.?);
            try std.testing.expectEqualStrings("schema", copied.failed.diagnostics.schema.?);
            try std.testing.expectEqualStrings("shape", copied.failed.diagnostics.request_shape.?);
            try std.testing.expectEqual(@as(?u64, 3), copied.failed.retry_after_seconds);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Copy.check, .{});
}

pub inline fn failResult(err: anytype) @TypeOf(err)!Result {
    return @errorCast(failResultDynamic(err));
}

noinline fn failResultDynamic(err: anyerror) anyerror!Result {
    return err;
}

pub const StreamFn = *const fn (
    context: ?*anyopaque,
    alloc: Allocator,
    request: ModelRequest,
) anyerror!Result;

pub const BuildRequestFn = *const fn (
    context: ?*anyopaque,
    alloc: Allocator,
    request: RequestData,
) anyerror![]u8;

pub const Provider = struct {
    /// When set, context must remain valid until every in-flight `stream` returns.
    context: ?*anyopaque = null,
    stream_fn: StreamFn,
    /// Configured connection identity, never an endpoint or credential.
    name: []const u8 = "unknown",
    /// Inline configured authority for replay produced by this provider.
    provider_id: ?model_provider.ProviderId = null,
    /// Optional exact provider serializer used for request-capacity decisions.
    build_request_fn: ?BuildRequestFn = null,
    /// Pure provider-owned slicing when one reply becomes separate history units.
    project_replay_fn: ?*const fn (Allocator, ?types.ProviderReplay, []const types.ToolCall, bool, bool) anyerror!?types.ProviderReplay = null,
    /// Copies an opaque binding into a caller-owned arena for an off-thread
    /// request that may outlive the profile or foreground execution.
    snapshot_context_fn: ?*const fn (?*anyopaque, Allocator) Allocator.Error!?*anyopaque = null,

    pub fn snapshot(self: Provider, arena: Allocator) !Provider {
        var owned = self;
        if (self.snapshot_context_fn) |copy| {
            owned.context = try copy(self.context, arena);
        } else if (self.context != null) {
            return error.ProviderSnapshotUnavailable;
        }
        owned.name = try arena.dupe(u8, self.name);
        return owned;
    }

    /// Borrows unchanged payloads; projected payloads live in the caller's arena.
    pub fn projectReplay(self: Provider, arena: Allocator, replay: ?types.ProviderReplay, calls: []const types.ToolCall, text: bool, reasoning: bool) !?types.ProviderReplay {
        if (replay == null) return null;
        const project = self.project_replay_fn orelse return error.ProviderReplayProjectionUnavailable;
        return project(arena, replay, calls, text, reasoning);
    }

    pub fn stream(self: Provider, alloc: Allocator, request: ModelRequest) !Result {
        try request.data().validatePrompt();
        return self.stream_fn(self.context, alloc, request);
    }

    /// Returns an owned provider request body when this provider exposes its
    /// serializer. The caller owns the returned allocation.
    pub fn buildRequest(
        self: Provider,
        alloc: Allocator,
        request: RequestData,
    ) !?[]u8 {
        try request.validatePrompt();
        const build = self.build_request_fn orelse return null;
        return try build(self.context, alloc, request);
    }
};

fn unavailableStream(_: ?*anyopaque, _: Allocator, _: ModelRequest) anyerror!Result {
    return failResult(error.AgentStreamProviderUnavailable);
}

pub const unavailable_provider = Provider{
    .stream_fn = unavailableStream,
};

test "stream provider rejects system messages in conversation before delegation" {
    const Fake = struct {
        calls: usize = 0,

        fn stream(raw: ?*anyopaque, _: Allocator, _: ModelRequest) anyerror!Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            return .{ .completed = .{} };
        }

        fn event(_: *anyopaque, _: Event) !void {}
    };

    var fake: Fake = .{};
    var delivery = DeliveryCertainty.init();
    var attempt_evidence: AttemptEvidence = .{};
    var cancelled = std.atomic.Value(bool).init(false);
    const messages = [_]types.ChatMessage{
        .{ .role = .system, .content = "rules" },
        .{ .role = .user, .content = "hello" },
    };

    try std.testing.expectError(error.InvalidProviderPrompt, (Provider{
        .context = &fake,
        .stream_fn = Fake.stream,
    }).stream(std.testing.allocator, .{
        .credential = .{ .direct = .{ .secret_bytes = "key" } },
        .model = "model",
        .retry_count = 1,
        .messages = &messages,
        .tool_choice = .auto,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &attempt_evidence,
        .events = .{ .context = &fake, .emit_fn = Fake.event },
        .cancel_flag = &cancelled,
    }));
    try std.testing.expectEqual(@as(usize, 0), fake.calls);
}

test "stream provider rejects misplaced trust roles before serialization" {
    const Builder = struct {
        calls: usize = 0,

        fn build(
            raw: ?*anyopaque,
            alloc: Allocator,
            _: RequestData,
        ) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            return alloc.dupe(u8, "unexpected");
        }

        fn stream(_: ?*anyopaque, _: Allocator, _: ModelRequest) anyerror!Result {
            return error.TestUnexpectedStream;
        }
    };

    var builder: Builder = .{};
    const cases = [_]struct {
        instructions: []const types.ChatMessage = &.{},
        messages: []const types.ChatMessage = &.{.{ .role = .user, .content = "hello" }},
    }{
        .{ .messages = &.{ .{ .role = .system, .content = "rules" }, .{ .role = .user, .content = "hello" } } },
        .{ .instructions = &.{.{ .role = .user, .content = "not trusted" }} },
        .{ .instructions = &.{.{ .role = .assistant, .content = "not trusted" }} },
        .{ .instructions = &.{.{ .role = .tool, .content = "not trusted" }} },
    };
    for (cases) |case| {
        const result = (Provider{
            .context = &builder,
            .stream_fn = Builder.stream,
            .build_request_fn = Builder.build,
        }).buildRequest(std.testing.allocator, .{
            .model = "test/model",
            .instructions = case.instructions,
            .messages = case.messages,
            .tool_choice = .auto,
            .provider_options = .{},
        });
        if (result) |body| {
            if (body) |owned| std.testing.allocator.free(owned);
            return error.TestExpectedInvalidProviderPrompt;
        } else |err| {
            try std.testing.expectEqual(error.InvalidProviderPrompt, err);
        }
        try std.testing.expectEqual(@as(usize, 0), builder.calls);
    }
}
