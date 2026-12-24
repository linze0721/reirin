const std = @import("std");
const builtin = @import("builtin");
const agent_stream_provider = @import("../../stream_provider.zig");
const code_action_runtime = @import("../code_action.zig");
const command_admission = @import("../../../permissions/command_admission.zig");
const permission_auto_classifier = @import("../../../permissions/auto_classifier.zig");
const types = @import("../../../shared/types.zig");
const permissions = @import("../../../permissions/permissions.zig");
const worker_runtime = @import("../../worker_runtime.zig");
const builtin_context = @import("../../../../builtins/context.zig");
const responses = @import("../../../../providers/responses_adapter.zig");
const anthropic = @import("../../../../providers/anthropic_adapter.zig");
const chat_completions = @import("../../../../providers/chat_completions.zig");
const configured_provider = @import("../../../config/configured_provider.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const session_runtime = @import("../../../session/session.zig");
const session_codec = @import("../../../session/session_codec.zig");
const session_usage = @import("../../../session/session_usage.zig");
const model_provider = @import("../../../config/model_provider.zig");
const command_replay_store = @import("../../../session/command_replay_store.zig");
const session_child_store = @import("../../../session/session_child_store.zig");
const lifecycle_hooks = @import("../../../hooks/hooks.zig");
const model_capabilities = @import("../../../config/model_capabilities.zig");
const provider_set = @import("../../../providers/provider_set.zig");
const file_mutation = @import("../../../tooling/file_mutation.zig");
const file_mutation_contract = @import("../../../tooling/file_mutation_contract.zig");
const context_contract = @import("../../../workspace/context_contract.zig");
const io_mod = @import("../../../shared/io.zig");
const otel = @import("../../../telemetry/telemetry.zig");
const pathing = @import("../../../workspace/pathing.zig");
const tool_dispatch = @import("../../../tooling/tool_dispatch.zig");
const tool_runtime = @import("../../../tooling/tool_runtime.zig");
const command_output_content = @import("../../../tooling/command_output_content.zig");
const testing_write_file = if (builtin.is_test)
    @import("../../../../tools/filesystem/write_file.zig")
else
    struct {};
const testing_edit_file = if (builtin.is_test)
    @import("../../../../tools/filesystem/edit_file.zig")
else
    struct {};

const runtime_config = @import("../config.zig");
const runtime_deps = @import("../deps.zig");
const runtime_lifecycle = @import("../lifecycle.zig");
const runtime_agent = @import("../agent.zig");
const model_response_recovery = @import("../model_response_recovery.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const runtime_tool_contracts = @import("../tool_contracts.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const ToolPermissionDecision = types.ToolPermissionDecision;
const QueuedPrompt = worker_runtime.QueuedPrompt;
const WorkerEvent = worker_runtime.WorkerEvent;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const Config = runtime_config.Config;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;
const ToolExecutionRequest = runtime_tool_contracts.ToolExecutionRequest;
const ToolCallValidationResult = runtime_tool_contracts.ToolCallValidationResult;
const DiffEntryPayload = runtime_tool_contracts.DiffEntryPayload;
const SecondaryPublicationReport = runtime_tool_contracts.SecondaryPublicationReport;

/// Captures synchronous metadata records without starting an exporter.
pub const TelemetryCapture = struct {
    consent: otel.ConsentOverride,
    debug: otel.DebugOverride,

    pub fn install(self: *TelemetryCapture, path: []const u8, scopes: []const u8) void {
        self.consent = otel.overrideConsentForTest(.{ .enabled = false });
        self.debug = otel.overrideDebugForTest(.{ .log_level = .debug, .log_scopes = scopes, .telemetry_log = path });
    }

    pub fn deinit(self: *TelemetryCapture) void {
        self.debug.restore();
        self.consent.restore();
    }
};

pub const vision_agent_test_tools = [_]tool_dispatch.Tool{builtin_tools.look};

/// Model the test `vision_model` route names; requests to it reach the same
/// fake stream the agent uses, so recorded models distinguish the two.
pub const test_vision_model = "vision-model";
const test_vision_definitions = [_]configured_provider.Definition{.{
    .id = "vision",
    .protocol = .@"openai-chat-completions",
    .base_url = "http://127.0.0.1:1/v1",
    .auth = .none,
}};

pub const VisionAgentToolRuntime = struct {
    alloc: Allocator,
    workspace_root: []const u8 = "/tmp/workspace",
    session_id: ?[]const u8 = null,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    result_allocator_override: ?Allocator = null,
    execution_count: usize = 0,
    result_count: usize = 0,
    worker: worker_runtime.WorkerRuntime = .{},
    session: session_runtime.SessionRuntime = .{},

    pub fn deinit(self: *VisionAgentToolRuntime) void {
        self.worker.deinit(self.alloc);
        self.session.deinit(self.alloc);
    }

    pub fn delegate(self: *VisionAgentToolRuntime) ExecuteDelegate {
        return .{
            .ctx = self,
            .run = execute,
            .set_agent_stream_provider = setAgentStreamProvider,
        };
    }

    fn setAgentStreamProvider(raw: *anyopaque, provider: agent_stream_provider.Provider) void {
        const self: *VisionAgentToolRuntime = @ptrCast(@alignCast(raw));
        self.agent_stream_provider = provider;
    }

    fn execute(raw: *anyopaque, request: ToolExecutionRequest) !ToolExecutionResult {
        const self: *VisionAgentToolRuntime = @ptrCast(@alignCast(raw));
        self.execution_count += 1;
        var effective_request = request;
        effective_request.result_allocator = self.result_allocator_override orelse
            request.result_allocator;
        const result = try tool_runtime.executeToolCallAuthorized(
            self.context(),
            effective_request,
        );
        self.result_count += 1;
        return result;
    }

    fn visionBundle(raw: *anyopaque, _: *const configured_provider.Definition) provider_set.Bundle {
        const self: *VisionAgentToolRuntime = @ptrCast(@alignCast(raw));
        return .{ .agent_stream = self.agent_stream_provider };
    }

    fn context(self: *VisionAgentToolRuntime) tool_runtime.Context {
        return .{
            .workspace_root = self.workspace_root,
            .ignored_list_entries = &.{},
            .max_list_entries = 100,
            .max_read_file_bytes = 64 * 1024,
            .max_read_file_lines = 400,
            .max_read_file_line_len = 2000,
            .max_command_output_bytes = 64 * 1024,
            .max_tool_result_bytes = 64 * 1024,
            .api_key = "key",
            .agent_stream_provider = self.agent_stream_provider,
            .model = "anthropic/claude-opus-4.6",
            .gateway_retry_count = 1,
            .gateway_chat_url = "https://example.invalid",
            .agent_step_limit = 8,
            .tool_registry = .{ .tools = vision_agent_test_tools[0..] },
            .permission_mode = .ask,
            .permission_grants = &.{},
            .permission_rules = .{},
            .worker = &self.worker,
            .session = &self.session,
            .session_allocator = self.alloc,
            .context_limits = .{ .image_adapter_output_bytes = .{
                .value = .{ .bytes = 64 * 1024 },
                .source = .command_line,
            } },
            .context_registry = .{ .default_provider = builtin_context.provider },
            .lifecycle_scope = .{
                .kind = .interactive,
                .workspace_root = self.workspace_root,
                .session_id = self.session_id,
            },
            .output_chunk_ctx = undefined,
            .provider_set = .{
                .definitions = &test_vision_definitions,
                .vision_model = .{ .provider_id = "vision", .model = test_vision_model },
                .host_configured = .{ .context = @ptrCast(self), .bundle_fn = visionBundle },
            },
            .on_output_chunk = discardLookToolOutput,
        };
    }
};

fn discardLookToolOutput(
    _: *anyopaque,
    _: ?types.ToolLifecycleId,
    _: command_output_content.Stream,
    _: []const u8,
) anyerror!void {}

const test_tools = [_]tool_dispatch.Tool{
    builtin_tools.glob_files,
    builtin_tools.grep_files,
    builtin_tools.read_file,
    builtin_tools.write_file,
    builtin_tools.edit_file,
    builtin_tools.web_fetch,
    builtin_tools.web_search,
    builtin_tools.shell,
    builtin_tools.find_tool,
    builtin_tools.skill,
    builtin_tools.install_skill,
    builtin_tools.subagent,
    builtin_tools.ask_user_question,
    builtin_tools.read_tool_result,
};
const test_tool_registry = tool_dispatch.Registry{ .tools = test_tools[0..] };

fn testExecutionAuthority(call: ToolCall) command_admission.ToolExecutionAuthority {
    if (!std.mem.eql(u8, call.name, "shell")) return .ordinary;
    if (std.mem.find(u8, call.arguments_json, "\"action\":\"run\"") == null) {
        return .ordinary;
    }
    return .{ .run_command = .{ .shell_allowed = .{
        .fingerprint = .{
            .command = call.arguments_json,
            .resolved_cwd = "",
            .target_os = builtin.os.tag,
        },
        .source = .interactive_once,
    } } };
}

pub const FakeCompletion = struct {
    status: std.http.Status = .ok,
    err_body: ?[]const u8 = null,
    request_path: ?[]const u8 = null,
    failure_schema: ?[]const u8 = null,
    failure_request_shape: ?[]const u8 = null,
    retry_after_seconds: ?u64 = null,
    pre_admission_error: ?anyerror = null,
    pre_send_error: ?anyerror = null,
    stream_error: ?anyerror = null,
    stream_error_after_chunks: ?anyerror = null,
    stream_error_after_tool_starts: ?anyerror = null,
    chunks: []const []const u8 = &.{},
    reasoning_chunks: []const []const u8 = &.{},
    content: ?[]const u8 = null,
    provider_state_json: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
    streamed_tool_starts: []const ToolCall = &.{},
    streamed_tool_input_chunks: []const []const u8 = &.{},
    provider_result_identity_failure: ?types.ProviderResultIdentityFailure = null,
    provider_failure_cause: ?types.ProviderFailureCause = null,
    provider_failure_detail: ?[]const u8 = null,
    finish_reason: ?types.ProviderFinishReason = null,
    omit_finish: bool = false,
    usage: types.Usage = .{},
    generation_id: ?[]const u8 = null,
    billing: ?types.ProviderBilling = null,
    exact_usage_provider: ?model_provider.ProviderId = null,
    delivery_ambiguous: bool = false,
    pause_before_output: bool = false,
    cancel_before_output: bool = false,
    cancel_after_chunks: bool = false,
    cancel_during_tool_stream: bool = false,
};

/// Fails a model request whose prompt ends on an assistant message, and one the
/// runtime had to continue unless the test expects that repair.
pub fn expectReplyablePromptTail(alloc: Allocator, payload: []const u8, allow_continuation: bool) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, payload, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const messages = parsed.value.object.get("messages") orelse return;
    if (messages != .array or messages.array.items.len == 0) return;
    const tail = messages.array.items[messages.array.items.len - 1];
    if (tail != .object) return;
    const role = tail.object.get("role") orelse return;
    if (role != .string) return;
    if (std.mem.eql(u8, role.string, "assistant")) return error.TestAssistantPrefillRequest;
    if (allow_continuation or !std.mem.eql(u8, role.string, "user")) return;
    const content = tail.object.get("content") orelse return;
    const text = switch (content) {
        .string => content,
        .array => |parts| if (parts.items.len == 1 and parts.items[0] == .object)
            parts.items[0].object.get("text") orelse return
        else
            return,
        else => return,
    };
    if (text == .string and std.mem.eql(u8, text.string, code_action_runtime.continuation_prompt)) {
        return error.TestAssistantTailContinued;
    }
}

fn containsOutputCap(payload: []const u8) bool {
    for ([_][]const u8{ "\"max_tokens\"", "\"max_completion_tokens\"", "\"max_output_tokens\"" }) |field| {
        if (std.mem.find(u8, payload, field) != null) return true;
    }
    return false;
}

/// Chat Completions definition backing the fake provider's request serializer.
/// `send` makes the forced/none tool choice observable in recorded bodies.
const fake_provider_definition = configured_provider.Definition{
    .id = "local",
    .protocol = .@"openai-chat-completions",
    .base_url = "http://127.0.0.1:1/v1",
    .auth = .none,
    .tool_choice_mode = .send,
};

pub fn fakeProviderStream() agent_stream_provider.Provider {
    return chat_completions.bundle(&fake_provider_definition).agent_stream.?;
}

/// The fake's bound identity. Replay stamped with any other binding is
/// stripped by the Chat Completions adapter, as in production.
pub fn fakeProviderId() model_provider.ProviderId {
    return chat_completions.bundle(&fake_provider_definition).model_catalog.?.provider_id;
}

/// Local endpoint definition for request-byte tests that run once per protocol.
pub fn definitionFor(comptime protocol: configured_provider.Protocol) configured_provider.Definition {
    return .{
        .id = "local",
        .protocol = protocol,
        .base_url = "http://127.0.0.1:1/v1",
        .auth = .none,
    };
}

/// The real request serializer for `definition`'s protocol.
pub fn serializerFor(definition: *const configured_provider.Definition) agent_stream_provider.Provider {
    return switch (definition.protocol) {
        .@"openai-responses" => responses.bundle(definition).agent_stream.?,
        .@"anthropic-messages" => anthropic.bundle(definition).agent_stream.?,
        .@"openai-chat-completions" => chat_completions.bundle(definition).agent_stream.?,
    };
}

pub fn sharedPrefix(a: []const u8, b: []const u8) usize {
    const limit = @min(a.len, b.len);
    var index: usize = 0;
    while (index < limit and a[index] == b[index]) index += 1;
    return index;
}

/// Fails unless `later` repeats `earlier` byte for byte through the end of
/// the last occurrence of `marker` in `earlier`.
pub fn expectPrefixThrough(protocol: configured_provider.Protocol, earlier: []const u8, later: []const u8, marker: []const u8) !void {
    const marker_end = (std.mem.lastIndexOf(u8, earlier, marker) orelse return error.TestUnexpectedResult) + marker.len;
    const shared = sharedPrefix(earlier, later);
    if (shared < marker_end) {
        std.debug.print("{s}: diverges at byte {d} (< {d})\n{s}\n----\n{s}\n", .{ @tagName(protocol), shared, marker_end, earlier, later });
        return error.TestUnexpectedResult;
    }
}

pub const FakeGateway = struct {
    alloc: Allocator,
    completions: []const FakeCompletion,
    index: usize = 0,
    request_bodies: std.ArrayList([]u8) = .empty,
    request_models: std.ArrayList([]u8) = .empty,
    request_session_ids: std.ArrayList(?[]u8) = .empty,
    /// Typed controls per request. Chat Completions cannot carry Fast or
    /// reasoning effort, so tests of the orchestrator's option resolution
    /// assert on these instead of wire bytes.
    request_controls: std.ArrayList(RecordedControls) = .empty,
    admitted_requests: usize = 0,
    recovery_pause_flag: ?*std.atomic.Value(bool) = null,
    observe_request: ?*const fn (agent_stream_provider.ModelRequest) anyerror!void = null,
    on_content_chunk_ctx: ?*anyopaque = null,
    on_content_chunk: ?*const fn (*anyopaque, agent_stream_provider.ModelRequest) anyerror!void = null,
    on_tool_input_chunk_ctx: ?*anyopaque = null,
    on_tool_input_chunk: ?*const fn (*anyopaque, usize) anyerror!void = null,
    /// A continued tail means history projection ended on an assistant
    /// message. Only tests of that repair may accept it.
    allow_assistant_tail_continuation: bool = false,
    /// Mimics compatible endpoints that answer 400 to any output-token cap.
    reject_output_cap: bool = false,
    /// Records bodies serialized by this real adapter instead of the fake's
    /// Chat Completions build, for byte-level prefix assertions per protocol.
    serializer: ?agent_stream_provider.Provider = null,

    pub fn init(alloc: Allocator, completions: []const FakeCompletion) FakeGateway {
        return .{ .alloc = alloc, .completions = completions };
    }

    pub fn deinit(self: *FakeGateway) void {
        for (self.request_bodies.items) |body| self.alloc.free(body);
        self.request_bodies.deinit(self.alloc);
        for (self.request_models.items) |model| self.alloc.free(model);
        self.request_models.deinit(self.alloc);
        for (self.request_session_ids.items) |session_id| {
            if (session_id) |id| self.alloc.free(id);
        }
        self.request_session_ids.deinit(self.alloc);
        self.request_controls.deinit(self.alloc);
    }

    pub fn provider(self: *FakeGateway) agent_stream_provider.Provider {
        var result = fakeProviderStream();
        result.stream_fn = fakeGatewayStream;
        result.build_request_fn = fakeGatewayBuild;
        result.context = self;
        result.snapshot_context_fn = snapshotContext;
        return result;
    }

    fn snapshotContext(raw: ?*anyopaque, _: Allocator) Allocator.Error!?*anyopaque {
        // The fixture is the transport boundary, retained by its test until
        // all agents and scope snapshots have been deinitialized.
        return raw;
    }

    fn stream(
        self: *FakeGateway,
        alloc: Allocator,
        request: agent_stream_provider.ModelRequest,
    ) !agent_stream_provider.Result {
        if (self.observe_request) |observe| try observe(request);
        const payload = if (self.serializer) |serializer|
            try serializer.build_request_fn.?(serializer.context, alloc, request.data())
        else
            request.prepared_request_body orelse try fakeGatewayBuild(null, alloc, request.data());
        defer if (self.serializer != null or request.prepared_request_body == null) alloc.free(payload);
        if (self.serializer == null) try expectReplyablePromptTail(alloc, payload, self.allow_assistant_tail_continuation);
        try self.request_bodies.append(self.alloc, try self.alloc.dupe(u8, payload));
        try self.request_models.append(self.alloc, try self.alloc.dupe(u8, request.model));
        {
            // The list owns the copy once appended; later errors must not free it.
            const session_id = if (request.session_id) |id| try self.alloc.dupe(u8, id) else null;
            errdefer if (session_id) |id| self.alloc.free(id);
            try self.request_session_ids.append(self.alloc, session_id);
        }
        try self.request_controls.append(self.alloc, .{
            .fast = request.provider_options.fast,
            .reasoning = request.provider_options.reasoning,
            .tool_choice = request.tool_choice,
            .vision_mode = request.vision_mode,
        });
        if (self.reject_output_cap and containsOutputCap(payload)) {
            try request.admission.admit();
            return .{ .failed = .{ .kind = .invalid_request } };
        }
        if (self.index >= self.completions.len) return error.TestUnexpectedGatewayRequest;
        const completion = self.completions[self.index];
        self.index += 1;
        if (completion.pre_admission_error) |err| return err;
        try request.admission.admit();
        self.admitted_requests += 1;

        if (completion.pre_send_error) |err| {
            recordNetworkFailureEvidence(request, err);
            return err;
        }
        request.delivery.markPossiblySent();

        if (completion.stream_error) |err| {
            recordNetworkFailureEvidence(request, err);
            return err;
        }

        if (completion.pause_before_output) {
            if (self.recovery_pause_flag) |flag| flag.store(true, .seq_cst);
            request.cancel_flag.store(true, .seq_cst);
            return error.Cancelled;
        }
        if (completion.cancel_before_output) {
            request.cancel_flag.store(true, .seq_cst);
            return .{ .completed = .{} };
        }

        for (completion.reasoning_chunks) |chunk| try request.events.emit(.{ .reasoning_delta = chunk });
        for (completion.chunks) |chunk| {
            try request.events.emit(.{ .content_delta = chunk });
            if (self.on_content_chunk) |on_chunk| try on_chunk(self.on_content_chunk_ctx.?, request);
        }
        if (completion.cancel_after_chunks) request.cancel_flag.store(true, .seq_cst);
        if (completion.stream_error_after_chunks) |err| {
            recordNetworkFailureEvidence(request, err);
            return err;
        }
        for (completion.streamed_tool_starts) |call| {
            try request.events.emit(.{ .tool_started = .{ .id = call.id, .name = call.name } });
        }
        for (completion.streamed_tool_input_chunks, 0..) |chunk, chunk_idx| {
            try request.events.emit(.{ .tool_input_delta = chunk });
            if (self.on_tool_input_chunk) |on_chunk| try on_chunk(self.on_tool_input_chunk_ctx.?, chunk_idx);
        }
        if (completion.stream_error_after_tool_starts) |err| {
            recordNetworkFailureEvidence(request, err);
            return err;
        }
        if (completion.cancel_during_tool_stream) {
            request.cancel_flag.store(true, .seq_cst);
            return error.Cancelled;
        }
        if (completion.status != .ok) {
            const err_body = if (completion.err_body) |body| try alloc.dupe(u8, body) else null;
            errdefer if (err_body) |value| alloc.free(value);
            const failure_schema = if (completion.failure_schema) |value| try alloc.dupe(u8, value) else null;
            errdefer if (failure_schema) |value| alloc.free(value);
            const failure_request_shape = if (completion.failure_request_shape) |value| try alloc.dupe(u8, value) else null;
            errdefer if (failure_request_shape) |value| alloc.free(value);
            const request_path = if (completion.request_path) |path| try alloc.dupe(u8, path) else null;
            return .{ .failed = .{
                .kind = agent_stream_provider.FailureKind.fromHttpStatus(completion.status),
                .http_status = completion.status,
                .detail = err_body,
                .request_path = request_path,
                .retry_after_seconds = completion.retry_after_seconds,
                .diagnostics = .{
                    .schema = failure_schema,
                    .request_shape = failure_request_shape,
                },
                .ownership = .owned,
            } };
        }

        return .{ .completed = .{
            .completion = .{
                .content = completion.content,
                .provider_state_json = completion.provider_state_json,
                .tool_calls = completion.tool_calls,
                .provider_result_identity_failure = completion.provider_result_identity_failure,
                .provider_failure_cause = completion.provider_failure_cause,
                .provider_failure_detail = completion.provider_failure_detail,
                .delivery_ambiguous = completion.delivery_ambiguous,
                .finish_reason = if (completion.omit_finish)
                    null
                else
                    completion.finish_reason orelse if (completion.tool_calls.len > 0) .tool_calls else .stop,
                .usage = completion.usage,
                .generation_id = completion.generation_id,
                .billing = completion.billing,
            },
            .usage = if (completion.exact_usage_provider) |provider_id|
                .{ .exact = provider_id }
            else
                .{ .unavailable = .possibly_billed },
        } };
    }

    fn recordNetworkFailureEvidence(
        request: agent_stream_provider.ModelRequest,
        err: anyerror,
    ) void {
        const cause: agent_stream_provider.NetworkFailureCause = if (err == error.SystemResumed)
            .system_resumed
        else if (err == error.ConnectionSetupTimedOut or
            err == error.UnknownHostName or
            err == error.NameServerFailure or
            err == error.NoAddressReturned or
            err == error.DetectingNetworkConfigurationFailed or
            err == error.AddressUnavailable or
            err == error.ConnectionPending or
            err == error.ConnectionRefused or
            err == error.HostUnreachable or
            err == error.NetworkUnreachable or
            err == error.NetworkDown or
            err == error.SocketUnconnected or
            err == error.TlsConnectionTruncated or
            err == error.WouldBlock or
            err == error.WriteFailed or
            err == error.ReadFailed or
            err == error.HttpConnectionClosing or
            err == error.ConnectionResetByPeer or
            err == error.ConnectionTimedOut or
            err == error.Timeout or
            err == error.ResponseHeadTimeout)
            .transport_interrupted
        else if (err == error.StreamStalled)
            .stream_stalled
        else
            return;
        request.attempt_evidence.network_failure = .{
            .cause = cause,
            .delivery = request.delivery.load(),
        };
    }
};

const RecordedControls = struct {
    fast: bool,
    reasoning: ?types.ReasoningEffort,
    tool_choice: types.ToolChoice,
    vision_mode: agent_stream_provider.VisionMode,
};

pub const ModelCapabilityOverride = struct {
    model: []const u8,
    capabilities: model_capabilities.Capabilities,
};

/// Records requests through the Chat Completions codec. That protocol has no
/// Fast tier or reasoning control, so the recorder drops only those hints;
/// the orchestrator enforces them itself.
fn fakeGatewayBuild(_: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.RequestData) ![]u8 {
    var projected = request;
    projected.provider_options.fast = false;
    projected.provider_options.reasoning = null;
    const serializer = fakeProviderStream();
    return serializer.build_request_fn.?(serializer.context, alloc, projected);
}

fn fakeGatewayStream(
    context: ?*anyopaque,
    alloc: Allocator,
    request: agent_stream_provider.ModelRequest,
) !agent_stream_provider.Result {
    const gateway: *FakeGateway = @ptrCast(@alignCast(context.?));
    return gateway.stream(alloc, request);
}

const FakeExecPlan = union(enum) {
    result: ToolExecutionResult,
    err: anyerror,
};

pub const ExecuteDelegate = struct {
    ctx: *anyopaque,
    run: *const fn (*anyopaque, ToolExecutionRequest) anyerror!ToolExecutionResult,
    set_agent_stream_provider: ?*const fn (*anyopaque, agent_stream_provider.Provider) void = null,
};

const PermissionRequestOverride = struct {
    context: *anyopaque,
    request_fn: *const fn (
        *anyopaque,
        Allocator,
        ToolCall,
        permission_auto_classifier.ReviewTurnContext,
        PermissionMode,
        []const PermissionGrant,
        ?runtime_tool_contracts.LiveToolAuthority,
        ?runtime_tool_contracts.LivePermissionRevalidation,
        []const []const u8,
    ) anyerror!command_admission.PermissionOutcome,
};

pub const ToolExecutionOverride = struct {
    context: *anyopaque,
    execute_fn: *const fn (
        *anyopaque,
        ToolExecutionRequest,
    ) anyerror!ToolExecutionResult,
};

fn captureReviewAuthority(
    alloc: Allocator,
    review_turn: permission_auto_classifier.ReviewTurnContext,
) ![]u8 {
    var captured: std.ArrayList(u8) = .empty;
    errdefer captured.deinit(alloc);
    if (review_turn.trusted_root_context.len > 0) {
        try captured.appendSlice(alloc, review_turn.trusted_root_context);
        if (!std.mem.endsWith(u8, review_turn.trusted_root_context, "\n")) {
            try captured.append(alloc, '\n');
        }
    }
    return captured.toOwnedSlice(alloc);
}

pub const FakeAgentRuntimeDeps = struct {
    alloc: Allocator,
    turn_capture: ?*@import("../turn_capture.zig").TurnCapture = null,
    agent_stream_provider: agent_stream_provider.Provider = agent_stream_provider.unavailable_provider,
    live_tool_authority: ?runtime_deps.LiveToolAuthorityProvider = null,
    tool_activity_recorder: ?runtime_deps.ToolActivityRecorder = null,
    tool_registry: tool_dispatch.Registry = test_tool_registry,
    context_registry: ?context_contract.Registry = null,
    context_enabled: bool = false,
    root_permission_mode: ?PermissionMode = null,
    execute_mutex: std.Io.Mutex = .init,
    log: std.ArrayList([]u8) = .empty,
    texts: std.ArrayList([]u8) = .empty,
    assistant_sources: std.ArrayList([]u8) = .empty,
    system_notices: std.ArrayList([]u8) = .empty,
    interactive_notices: std.ArrayList(types.SemanticNotice) = .empty,
    full_detail_records: std.ArrayList(types.SemanticNotice) = .empty,
    context_notices: std.ArrayList([]u8) = .empty,
    /// Optional non-authoritative tracker checklist returned at stop points.
    turn_checklist_snapshot: ?types.TurnChecklist = null,
    route_recovery_statuses: std.ArrayList(types.RouteRecoveryStatus) = .empty,
    permission_names: std.ArrayList([]u8) = .empty,
    permission_call_ids: std.ArrayList([]u8) = .empty,
    permission_user_intent_contexts: std.ArrayList([]u8) = .empty,
    permission_review_models: std.ArrayList([]u8) = .empty,
    permission_review_target_call_ids: std.ArrayList([]u8) = .empty,
    permission_review_origins: std.ArrayList(permission_auto_classifier.ReviewOrigin) = .empty,
    permission_review_root_authority_counts: std.ArrayList(usize) = .empty,
    permission_review_feedback_counts: std.ArrayList(usize) = .empty,
    permission_review_pending_call_counts: std.ArrayList(usize) = .empty,
    executed_names: std.ArrayList([]u8) = .empty,
    executed_call_ids: std.ArrayList([]u8) = .empty,
    rejected_names: std.ArrayList([]u8) = .empty,
    failed_names: std.ArrayList([]u8) = .empty,
    inner_usage_names: std.ArrayList([]u8) = .empty,
    inner_usages: std.ArrayList(types.ToolUsage) = .empty,
    validated_names: std.ArrayList([]u8) = .empty,
    availability_checked_names: std.ArrayList([]u8) = .empty,
    last_validated_arguments: ?[]u8 = null,
    last_permission_arguments: ?[]u8 = null,
    last_executed_arguments: ?[]u8 = null,
    last_execute_root_user_intent_context: ?[]u8 = null,
    last_execute_root_user_messages: std.ArrayList([]u8) = .empty,
    last_execute_root_user_evidence_complete: bool = false,
    last_execute_permission_mode: ?PermissionMode = null,
    /// Borrowed from the turn; compare only against a static fixture id.
    last_execute_telemetry_session_id: ?[]const u8 = null,
    propagated_grants: std.ArrayList(PermissionGrant) = .empty,
    event_grants: std.ArrayList(PermissionGrant) = .empty,
    last_execute_grants: std.ArrayList(PermissionGrant) = .empty,
    last_frozen_file_grants: std.ArrayList(PermissionGrant) = .empty,
    permission_decisions: []const ToolPermissionDecision = &.{},
    permission_auto_review_results: []const ?permission_auto_classifier.Result = &.{},
    permission_denial_reasons: []const types.ToolPermissionDenialReason = &.{},
    permission_feedback: []const []const u8 = &.{},
    permission_errors: []const ?anyerror = &.{},
    permission_human_approvals: []const command_admission.HumanApprovalProvenance = &.{},
    permission_request_override: ?PermissionRequestOverride = null,
    permission_wait_index: ?usize = null,
    permission_waiting: ?*std.Io.Event = null,
    permission_release: ?*std.Io.Event = null,
    tool_execution_override: ?ToolExecutionOverride = null,
    catalog_unavailable: bool = false,
    permission_failure_names: []const []const u8 = &.{},
    permission_index: usize = 0,
    exec_plans: []const FakeExecPlan = &.{},
    execute_delegate: ?ExecuteDelegate = null,
    exec_index: usize = 0,
    successful_effect_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    execute_timeout_started_ms: std.ArrayList(?i64) = .empty,
    permission_target: []const u8 = "/tmp/workspace/file.txt",
    resolve_permission_target: bool = false,
    swap_link_on_permission: ?[]const u8 = null,
    swap_link_target_on_permission: ?[]const u8 = null,
    swap_link_on_execute_name: ?[]const u8 = null,
    swap_link_on_execute: ?[]const u8 = null,
    swap_link_target_on_execute: ?[]const u8 = null,
    static_context_text: ?[]const u8 = null,
    parent_turn_context_text: ?[]const u8 = null,
    parent_turn_context_texts: []const []const u8 = &.{},
    parent_turn_context_index: usize = 0,
    parent_turn_context_after_execute: ?[]const u8 = null,
    parent_turn_context_sequence: ?u64 = null,
    parent_turn_prepare_count: usize = 0,
    parent_turn_ack_count: usize = 0,
    parent_turn_last_ack_sequence: u64 = 0,
    parent_turn_last_ack_prepare_count: usize = 0,
    parent_turn_ack_contract_valid: bool = true,
    runtime_context_text: ?[]const u8 = null,
    runtime_context_texts: []const []const u8 = &.{},
    runtime_context_index: usize = 0,
    runtime_context_error: ?anyerror = null,
    /// Returned by the `turn_runtime_context` callback; null means no turn context.
    turn_context_text: ?[]const u8 = null,
    last_execute_grant_count: usize = 0,
    command_complete_count: usize = 0,
    route_recovery_clear_count: usize = 0,
    finish_event_count: usize = 0,
    finish_event_attempt_count: usize = 0,
    finish_event_error: ?anyerror = null,
    finalization_count: usize = 0,
    finalized_turn_id: u64 = 0,
    finalized_outcome: ?types.TurnPresentationOutcome = null,
    finalized_disposition: ?types.ProviderCompletionDisposition = null,
    finalization_error: ?anyerror = null,
    terminal_lease_cleanup_ids: std.ArrayList([]u8) = .empty,
    terminal_lease_cleanup_errors: []const ?anyerror = &.{},
    terminal_lease_cleanup_index: usize = 0,
    finish_assistant_text: ?[]u8 = null,
    finish_presentation_text: ?[]u8 = null,
    finish_summary: ?types.TurnSummary = null,
    finish_projection: ?types.FinishedPromptProjection = null,
    finish_terminal_outcome: ?types.TurnPresentationOutcome = null,
    history_assistant_text: ?[]u8 = null,
    history_propagation_count: usize = 0,
    history_propagation_error: ?anyerror = null,
    history_turns: std.ArrayList(HistoryTurn) = .empty,
    compaction_prefixes: std.ArrayList(?HistoryTurn) = .empty,
    interrupted_history_count: usize = 0,
    interrupted_event_count: usize = 0,
    interrupted_tool_name: ?[]u8 = null,
    http_status: ?std.http.Status = null,
    http_detail: ?[]u8 = null,
    diff_count: usize = 0,
    token_updates: std.ArrayList(types.TurnTokenProgress) = .empty,
    lifecycle_events: std.ArrayList(types.ToolLifecycleEvent) = .empty,
    cancel_on_text: ?*std.atomic.Value(bool) = null,
    cancel_on_text_match: ?[]const u8 = null,
    cancel_on_auto_retry_status: ?*std.atomic.Value(bool) = null,
    cancel_on_auto_retry_attempt: ?usize = null,
    cancel_on_permission: ?*std.atomic.Value(bool) = null,
    cancel_on_permission_name: ?[]const u8 = null,
    cancel_on_execute: ?*std.atomic.Value(bool) = null,
    cancel_on_execute_name: ?[]const u8 = null,
    cancel_on_execute_index: ?usize = null,
    /// Order cancellation after peers have entered execution and the ordinary
    /// cancellation has been classified, without relying on scheduler timing.
    cancel_on_execute_after_started: usize = 0,
    execute_group_started: std.Io.Event = .unset,
    cancel_on_execute_after_ordinary_error: bool = false,
    ordinary_error_formatted: std.Io.Event = .unset,
    ordinary_cancel_on_execute_name: ?[]const u8 = null,
    usage: ?*session_usage.Usage = null,
    validation_failure_names: []const []const u8 = &.{},
    validation_results: []const ?[]const u8 = &.{},
    validation_result_index: usize = 0,
    validation_error: ?anyerror = null,
    workspace_root: []const u8 = "/tmp/workspace",
    committed_publication_report: SecondaryPublicationReport = .{
        .diff = .published,
        .tracker = .published,
    },
    fail_status_finished: bool = false,
    command_replay_output: ?[]const u8 = null,
    command_replay_capability: ?*session_child_store.SessionChildCapability = null,
    last_file_request_allocators_distinct: bool = false,
    route_recovery_decisions: []const runtime_deps.RouteRecoveryDecision = &.{},
    enable_route_recovery: bool = true,
    route_recovery_index: usize = 0,
    route_recovery_count: usize = 0,
    locale: @import("../../../i18n/i18n.zig").Locale = .en,
    last_route_recovery_replay_safe: bool = false,
    last_route_recovery_finish_reason: ?types.ProviderFinishReason = null,
    default_model_capabilities: model_capabilities.Capabilities = .{
        .image_input_support = .non_native,
        .context_window = 1_000_000,
    },
    capability_overrides: []const ModelCapabilityOverride = &.{},
    capability_sequence: []const model_capabilities.Capabilities = &.{},
    available_capability_overrides: []const ModelCapabilityOverride = &.{},
    capability_queries: std.ArrayList([]u8) = .empty,
    cancel_on_capability_resolution: ?*std.atomic.Value(bool) = null,
    cancel_after_capability_resolution: ?*std.atomic.Value(bool) = null,
    enable_interactive_notices: bool = false,
    enable_recovery_checkpoint: bool = false,
    recovery_checkpoints: std.ArrayList(session_codec.RecoveryCheckpoint) = .empty,
    recovery_checkpoint_error: ?anyerror = null,
    recovery_checkpoint_error_at: ?usize = null,
    recovery_checkpoint_calls: usize = 0,
    recovery_checkpoint_clears: usize = 0,
    cancel_on_recovery_reservation: ?*std.atomic.Value(bool) = null,
    pause_on_auto_retry_status: bool = false,
    pause_on_auto_retry_attempt: ?usize = null,
    recovery_pause_flag: ?*std.atomic.Value(bool) = null,
    route_recovery_status_error_attempt: ?usize = null,
    steering_messages: []const []const u8 = &.{},
    steering_take_at: usize = 1,
    steering_take_count: usize = 0,
    follow_up_messages: []const []const u8 = &.{},
    follow_up_take_count: usize = 0,
    steering_worker: ?*worker_runtime.WorkerRuntime = null,
    closeout_audit_verdict: ?@import("../closeout_gate.zig").Verdict = null,
    closeout_audit_calls: usize = 0,
    closeout_audit_changed_files: usize = 0,
    closeout_audit_original_prompts: usize = 0,

    pub fn init(alloc: Allocator) FakeAgentRuntimeDeps {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *FakeAgentRuntimeDeps) void {
        freeStringList(self.alloc, &self.log);
        freeStringList(self.alloc, &self.texts);
        freeStringList(self.alloc, &self.assistant_sources);
        freeStringList(self.alloc, &self.system_notices);
        for (self.interactive_notices.items) |notice| types.freeSemanticNotice(self.alloc, notice);
        self.interactive_notices.deinit(self.alloc);
        for (self.full_detail_records.items) |notice| types.freeSemanticNotice(self.alloc, notice);
        self.full_detail_records.deinit(self.alloc);
        freeStringList(self.alloc, &self.context_notices);
        self.route_recovery_statuses.deinit(self.alloc);
        freeStringList(self.alloc, &self.permission_names);
        freeStringList(self.alloc, &self.permission_call_ids);
        freeStringList(self.alloc, &self.permission_user_intent_contexts);
        freeStringList(self.alloc, &self.permission_review_models);
        freeStringList(self.alloc, &self.permission_review_target_call_ids);
        self.permission_review_origins.deinit(self.alloc);
        self.permission_review_root_authority_counts.deinit(self.alloc);
        self.permission_review_feedback_counts.deinit(self.alloc);
        self.permission_review_pending_call_counts.deinit(self.alloc);
        freeStringList(self.alloc, &self.executed_names);
        freeStringList(self.alloc, &self.executed_call_ids);
        freeStringList(self.alloc, &self.rejected_names);
        freeStringList(self.alloc, &self.failed_names);
        freeStringList(self.alloc, &self.inner_usage_names);
        self.inner_usages.deinit(self.alloc);
        freeStringList(self.alloc, &self.validated_names);
        freeStringList(self.alloc, &self.availability_checked_names);
        if (self.last_validated_arguments) |value| self.alloc.free(value);
        if (self.last_permission_arguments) |value| self.alloc.free(value);
        if (self.last_executed_arguments) |value| self.alloc.free(value);
        if (self.last_execute_root_user_intent_context) |value| self.alloc.free(value);
        freeStringList(self.alloc, &self.last_execute_root_user_messages);
        freeGrantList(self.alloc, &self.propagated_grants);
        freeGrantList(self.alloc, &self.event_grants);
        freeGrantList(self.alloc, &self.last_execute_grants);
        freeGrantList(self.alloc, &self.last_frozen_file_grants);
        self.execute_timeout_started_ms.deinit(self.alloc);
        if (self.finish_assistant_text) |value| self.alloc.free(value);
        if (self.finish_presentation_text) |value| self.alloc.free(value);
        freeStringList(self.alloc, &self.terminal_lease_cleanup_ids);
        if (self.history_assistant_text) |value| self.alloc.free(value);
        for (self.history_turns.items) |turn| types.freeHistoryTurn(self.alloc, turn);
        self.history_turns.deinit(self.alloc);
        for (self.compaction_prefixes.items) |prefix| if (prefix) |turn| types.freeHistoryTurn(self.alloc, turn);
        self.compaction_prefixes.deinit(self.alloc);
        if (self.interrupted_tool_name) |value| self.alloc.free(value);
        if (self.http_detail) |value| self.alloc.free(value);
        self.token_updates.deinit(self.alloc);
        for (self.lifecycle_events.items) |event| {
            worker_runtime.freeToolLifecycleEvent(self.alloc, event);
        }
        self.lifecycle_events.deinit(self.alloc);
        freeStringList(self.alloc, &self.capability_queries);
        for (self.recovery_checkpoints.items) |*checkpoint| checkpoint.deinit(self.alloc);
        self.recovery_checkpoints.deinit(self.alloc);
    }

    pub fn deps(self: *FakeAgentRuntimeDeps) AgentRuntimeDeps {
        return .{
            .ctx = self,
            .turn_capture = self.turn_capture,
            .locale = self.locale,
            .agent_stream_provider = self.agent_stream_provider,
            .tool_registry = self.tool_registry,
            .live_tool_authority = self.live_tool_authority,
            .tool_activity_recorder = self.tool_activity_recorder,
            .context_registry = self.context_registry,
            .context_enabled = self.context_enabled,
            .snapshot_root_permission_mode = if (self.root_permission_mode != null)
                snapshotRootPermissionMode
            else
                null,
            .finalize_turn = finalizeTurn,
            .release_agent_terminal_lease = releaseAgentTerminalLease,
            .prepare_parent_turn_context = prepareParentTurnContext,
            .acknowledge_parent_turn_context = acknowledgeParentTurnContext,
            .turn_checklist = if (self.turn_checklist_snapshot != null) turnChecklistSnapshot else null,
            .append_runtime_context = appendRuntimeContext,
            .turn_runtime_context = turnRuntimeContext,
            .append_static_context = appendStaticContext,
            .validate_tool_call = validateToolCall,
            .check_tool_availability = checkToolAvailability,
            .request_tool_permission = requestPermission,
            .describe_tool_action = describeAction,
            .describe_tool_action_completed = describeCompleted,
            .describe_tool_action_denied = describeDenied,
            .permission_target_for_call = permissionTarget,
            .execute_tool_call = execute,
            .publish_committed_file_handoff = publishCommittedFileHandoff,
            .propagate_history_turn = propagateHistory,
            .commit_context_compaction = .{ .commit = commitCompaction },
            .recovery_checkpoint = if (self.enable_recovery_checkpoint) .{
                .set = setRecoveryCheckpoint,
                .clear = clearRecoveryCheckpoint,
            } else null,
            .propagate_grant = @This().propagateGrant,
            .push_event = pushEvent,
            .push_text = pushText,
            .push_tool_lifecycle = pushToolLifecycle,
            .push_diff_block = pushDiff,
            .push_system_notice = systemNotice,
            .push_interactive_notice = if (self.enable_interactive_notices) interactiveNotice else null,
            .push_context_notice = contextNotice,
            .push_route_recovery_status = routeRecoveryStatus,
            .push_command_output_complete = commandOutputComplete,
            .push_http_error = httpError,
            .request_route_recovery = if (self.enable_route_recovery) requestRouteRecovery else null,
            .available_model_capabilities = availableModelCapabilities,
            .resolve_model_capabilities = resolveModelCapabilities,
            .run_closeout_audit = if (self.closeout_audit_verdict != null) runCloseoutAudit else null,
            .model_catalog_unavailable = catalogUnavailable,
            .take_steering_boundary = if (self.steering_messages.len > 0 or
                self.follow_up_messages.len > 0 or self.steering_worker != null)
                takeSteeringBoundary
            else
                null,
            .format_tool_execution_error = formatError,
            .record_tool_call_rejected = recordRejected,
            .record_tool_call_failed = recordFailed,
            .report_inner_tool_usage = reportCapturedInnerToolUsage,
            .usage = self.usage,
            .usage_allocator = self.alloc,
        };
    }

    fn runCloseoutAudit(raw: *anyopaque, _: Allocator, request: @import("../closeout_gate.zig").AuditRequest) !@import("../closeout_gate.zig").Verdict {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.closeout_audit_calls += 1;
        self.closeout_audit_changed_files = request.changed_files.len;
        self.closeout_audit_original_prompts = request.original_prompts.len;
        return self.closeout_audit_verdict orelse .pass;
    }

    fn turnChecklistSnapshot(raw: *anyopaque, arena: Allocator, _: u64) !?types.TurnChecklist {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const saved = self.turn_checklist_snapshot orelse return null;
        return try types.dupeTurnChecklist(arena, saved);
    }

    fn clearRecoveryCheckpoint(raw: *anyopaque) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.recovery_checkpoint_clears += 1;
    }

    fn setRecoveryCheckpoint(
        raw: *anyopaque,
        checkpoint: session_codec.RecoveryCheckpoint,
    ) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.recovery_checkpoint_calls += 1;
        if (self.recovery_checkpoint_error) |err| {
            if (self.recovery_checkpoint_error_at == null or
                self.recovery_checkpoint_error_at.? == self.recovery_checkpoint_calls)
            {
                return err;
            }
        }
        try self.recovery_checkpoints.append(
            self.alloc,
            try checkpoint.dupe(self.alloc),
        );
        if (checkpoint.outstanding_reservation) {
            if (self.cancel_on_recovery_reservation) |cancel_flag| {
                cancel_flag.store(true, .seq_cst);
            }
        }
    }

    fn snapshotRootPermissionMode(raw: *anyopaque) PermissionMode {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        return self.root_permission_mode.?;
    }

    fn catalogUnavailable(raw: *anyopaque) bool {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        return self.catalog_unavailable;
    }

    fn resolveModelCapabilities(raw: *anyopaque, _: Allocator, model: []const u8) !model_capabilities.Capabilities {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.capability_queries.append(self.alloc, try self.alloc.dupe(u8, model));
        if (self.cancel_on_capability_resolution) |cancel_flag| {
            cancel_flag.store(true, .seq_cst);
            return error.Cancelled;
        }
        const call_index = self.capability_queries.items.len - 1;
        const capabilities = if (call_index < self.capability_sequence.len)
            self.capability_sequence[call_index]
        else blk: {
            for (self.capability_overrides) |override| {
                if (std.mem.eql(u8, override.model, model)) break :blk override.capabilities;
            }
            break :blk self.default_model_capabilities;
        };
        if (self.cancel_after_capability_resolution) |cancel_flag| {
            cancel_flag.store(true, .seq_cst);
        }
        return capabilities;
    }

    fn availableModelCapabilities(raw: *anyopaque, model: []const u8) model_capabilities.Capabilities {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        for (self.available_capability_overrides) |override| {
            if (std.mem.eql(u8, override.model, model)) return override.capabilities;
        }
        return self.default_model_capabilities;
    }

    fn takeSteeringBoundary(
        raw: *anyopaque,
        arena: Allocator,
        turn_id: u64,
        kind: worker_runtime.SteeringBoundaryKind,
    ) !worker_runtime.SteeringBoundaryResult {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.steering_worker) |worker| return worker.takeSteeringBoundaryInto(self.alloc, arena, turn_id, kind);
        if (kind == .cancelled) return .interrupt;
        self.steering_take_count += 1;
        const is_steering = self.steering_take_count == self.steering_take_at and self.steering_messages.len > 0;
        const source = if (is_steering) self.steering_messages else blk: {
            if (kind != .finalizing) return .none;
            self.follow_up_take_count += 1;
            if (self.follow_up_take_count != 1) return .none;
            break :blk self.follow_up_messages;
        };
        if (source.len == 0) return .none;
        const messages = try arena.alloc(types.UserTurn, source.len);
        for (source, messages) |text, *copy| copy.* = try types.dupeUserTurn(arena, .{ .text = @constCast(text) });
        return if (is_steering) .{ .continue_turn = messages } else .{ .follow_up = messages };
    }

    fn requestRouteRecovery(raw: *anyopaque, _: Allocator, request: runtime_deps.RouteRecoveryRequest) !runtime_deps.RouteRecoveryDecision {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.route_recovery_count += 1;
        self.last_route_recovery_replay_safe = request.replay_safe;
        self.last_route_recovery_finish_reason = request.finish_reason;
        if (self.route_recovery_index < self.route_recovery_decisions.len) {
            const decision = self.route_recovery_decisions[self.route_recovery_index];
            self.route_recovery_index += 1;
            return decision;
        }
        return .cancel;
    }

    fn finalizeTurn(raw: *anyopaque, turn_id: u64, outcome: types.TurnPresentationOutcome, disposition: ?types.ProviderCompletionDisposition) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.finalization_count += 1;
        self.finalized_turn_id = turn_id;
        self.finalized_outcome = outcome;
        self.finalized_disposition = disposition;
        try self.record("event:turn_finished", .{});
        if (self.finalization_error) |err| return err;
    }

    fn releaseAgentTerminalLease(raw: *anyopaque, session_id: []const u8) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.terminal_lease_cleanup_ids.append(
            self.alloc,
            try self.alloc.dupe(u8, session_id),
        );
        const index = self.terminal_lease_cleanup_index;
        self.terminal_lease_cleanup_index += 1;
        if (index < self.terminal_lease_cleanup_errors.len) {
            if (self.terminal_lease_cleanup_errors[index]) |err| return err;
        }
    }

    fn appendStaticContext(raw: *anyopaque, arena: Allocator, project_context: ?[]const u8, messages: *std.ArrayList(ChatMessage)) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (project_context orelse self.static_context_text) |text| {
            try messages.append(arena, .{ .role = .system, .content = try arena.dupe(u8, text) });
        }
    }

    fn record(self: *FakeAgentRuntimeDeps, comptime fmt: []const u8, args: anytype) !void {
        try self.log.append(self.alloc, try std.fmt.allocPrint(self.alloc, fmt, args));
    }

    fn prepareParentTurnContext(raw: *anyopaque, arena: Allocator) !?runtime_deps.PreparedParentTurnContext {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.parent_turn_prepare_count += 1;
        const text = if (self.parent_turn_context_texts.len > 0) blk: {
            const index = @min(self.parent_turn_context_index, self.parent_turn_context_texts.len - 1);
            self.parent_turn_context_index += 1;
            break :blk self.parent_turn_context_texts[index];
        } else self.parent_turn_context_text orelse return null;
        const deliveries = try arena.alloc(runtime_deps.ParentTurnDelivery, 1);
        deliveries[0] = .{
            .id = try std.fmt.allocPrint(arena, "child_result:{s}", .{text}),
            .text = try arena.dupe(u8, text),
            .ack = .{
                .child_id = try arena.dupe(u8, "child"),
                .target_session_id = try arena.dupe(u8, "parent"),
                .through_sequence = self.parent_turn_context_sequence orelse
                    @as(u64, @intCast(self.parent_turn_prepare_count)),
                .delivery_id = try arena.dupe(u8, "delivery"),
                .start_offset = 0,
                .total_bytes = 0,
            },
        };
        return .{ .deliveries = deliveries };
    }

    fn acknowledgeParentTurnContext(
        raw: *anyopaque,
        _: Allocator,
        acknowledgements: []const runtime_deps.ParentTurnDeliveryAck,
    ) void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.parent_turn_ack_count += acknowledgements.len;
        self.parent_turn_ack_contract_valid = self.parent_turn_ack_contract_valid and
            self.parent_turn_prepare_count == self.parent_turn_last_ack_prepare_count + 1;
        self.parent_turn_last_ack_prepare_count = self.parent_turn_prepare_count;
        for (acknowledgements) |ack| {
            self.parent_turn_ack_contract_valid = self.parent_turn_ack_contract_valid and
                std.mem.eql(u8, ack.child_id, "child") and
                std.mem.eql(u8, ack.target_session_id, "parent") and
                std.mem.eql(u8, ack.delivery_id, "delivery");
        }
        if (acknowledgements.len != 0) {
            self.parent_turn_last_ack_sequence = acknowledgements[acknowledgements.len - 1].through_sequence;
        }
    }

    fn appendRuntimeContext(raw: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.runtime_context_error) |err| return err;
        if (self.runtime_context_texts.len > 0) {
            const index = @min(self.runtime_context_index, self.runtime_context_texts.len - 1);
            const text = self.runtime_context_texts[index];
            self.runtime_context_index += 1;
            try messages.append(arena, .{ .role = .system, .content = try arena.dupe(u8, text) });
        } else if (self.runtime_context_text) |text| {
            try messages.append(arena, .{ .role = .system, .content = try arena.dupe(u8, text) });
        }
    }

    fn turnRuntimeContext(raw: *anyopaque, arena: Allocator) !?[]const u8 {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const text = self.turn_context_text orelse return null;
        return try arena.dupe(u8, text);
    }

    fn validateToolCall(raw: *anyopaque, arena: Allocator, call: ToolCall) !ToolCallValidationResult {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.validated_names.append(self.alloc, try self.alloc.dupe(u8, call.name));
        if (self.validation_error) |err| return err;
        if (self.last_validated_arguments) |value| self.alloc.free(value);
        self.last_validated_arguments = try self.alloc.dupe(u8, call.arguments_json);
        try self.record("validate:{s}", .{call.name});
        if (self.validation_result_index < self.validation_results.len) {
            const result = self.validation_results[self.validation_result_index];
            self.validation_result_index += 1;
            if (result) |failure| {
                return .{ .failure = try arena.dupe(u8, failure) };
            }
        }
        for (self.validation_failure_names) |name| {
            if (std.mem.eql(u8, name, call.name)) {
                return .{ .failure = try std.fmt.allocPrint(arena, "{s} arguments failed registered-tool validation", .{call.name}) };
            }
        }
        return .{ .valid = .{} };
    }

    fn checkToolAvailability(raw: *anyopaque, _: Allocator, call: ToolCall) !?[]const u8 {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.availability_checked_names.append(self.alloc, try self.alloc.dupe(u8, call.name));
        try self.record("availability:{s}", .{call.name});
        return null;
    }

    fn scriptedAutoReview(
        arena: Allocator,
        results: []const ?permission_auto_classifier.Result,
        index: usize,
    ) !?permission_auto_classifier.Result {
        if (index >= results.len) return null;
        const result = results[index] orelse return null;
        return permission_auto_classifier.Result{
            .risk = result.risk,
            .decision = result.decision,
            .rationale = try arena.dupe(u8, result.rationale),
        };
    }

    fn requestPermission(
        raw: *anyopaque,
        arena: Allocator,
        call: ToolCall,
        review_turn: permission_auto_classifier.ReviewTurnContext,
        permission_mode: PermissionMode,
        local_grants: []const PermissionGrant,
        live_authority: ?runtime_tool_contracts.LiveToolAuthority,
        revalidation: ?runtime_tool_contracts.LivePermissionRevalidation,
        advertised_dynamic_tool_names: []const []const u8,
        _: ?[]const u8,
    ) !command_admission.PermissionOutcome {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.permission_request_override) |override| {
            return override.request_fn(
                override.context,
                arena,
                call,
                review_turn,
                permission_mode,
                local_grants,
                live_authority,
                revalidation,
                advertised_dynamic_tool_names,
            );
        }
        try self.permission_names.append(self.alloc, try self.alloc.dupe(u8, call.name));
        try self.permission_call_ids.append(self.alloc, try self.alloc.dupe(u8, call.id));
        try self.permission_user_intent_contexts.append(
            self.alloc,
            try captureReviewAuthority(self.alloc, review_turn),
        );
        try self.permission_review_models.append(
            self.alloc,
            try self.alloc.dupe(u8, review_turn.model),
        );
        try self.permission_review_target_call_ids.append(
            self.alloc,
            try self.alloc.dupe(u8, review_turn.target_call_id),
        );
        try self.permission_review_origins.append(self.alloc, review_turn.origin);
        try self.permission_review_root_authority_counts.append(
            self.alloc,
            @intFromBool(review_turn.trusted_root_context.len > 0),
        );
        try self.permission_review_feedback_counts.append(
            self.alloc,
            0,
        );
        try self.permission_review_pending_call_counts.append(
            self.alloc,
            review_turn.pending_assistant.tool_calls.len,
        );
        if (self.last_permission_arguments) |value| self.alloc.free(value);
        self.last_permission_arguments = try self.alloc.dupe(u8, call.arguments_json);
        try self.record("permission:{s}", .{call.name});
        for (self.permission_failure_names) |name| {
            if (std.mem.eql(u8, name, call.name)) {
                return .{ .tool_failure = try arena.dupe(
                    u8,
                    "permission preflight failed",
                ) };
            }
        }
        const permission_index = self.permission_index;
        const decision = if (permission_index < self.permission_decisions.len)
            self.permission_decisions[permission_index]
        else
            ToolPermissionDecision.once;
        const feedback = if (permission_index < self.permission_feedback.len)
            self.permission_feedback[permission_index]
        else
            "";
        const denial_reason = if (decision.isDenied() and permission_index < self.permission_denial_reasons.len)
            self.permission_denial_reasons[permission_index]
        else
            null;
        const auto_review_result = try scriptedAutoReview(
            arena,
            self.permission_auto_review_results,
            permission_index,
        );
        self.permission_index += 1;
        if (self.permission_wait_index == permission_index) {
            if (self.permission_waiting) |waiting| waiting.set(io_mod.getIo());
            const release = self.permission_release orelse
                return error.PermissionPromptUnavailable;
            try release.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .clock = .awake,
                .raw = .fromSeconds(5),
            } });
        }
        const execution_authority = if (decision.isDenied()) null else if (revalidation) |request| switch (request) {
            .action => |action| action.authority,
        } else if (file_mutation_contract.isToolName(call.name))
            command_admission.ToolExecutionAuthority{
                .file_mutation = try self.fileMutationAuthorization(
                    arena,
                    call,
                    permission_mode,
                    local_grants,
                ),
            }
        else if (try self.testLookPathAuthority(arena, call)) |authority|
            command_admission.ToolExecutionAuthority{ .look_paths = authority }
        else
            testExecutionAuthority(call);
        if (self.swap_link_on_permission) |link| {
            if (self.swap_link_target_on_permission) |target| {
                var cwd = std.Io.Dir.cwd();
                cwd.deleteFile(io_mod.getIo(), link) catch {};
                try cwd.symLink(io_mod.getIo(), target, link, .{ .is_directory = true });
                self.swap_link_on_permission = null;
                self.swap_link_target_on_permission = null;
            }
        }
        if (self.cancel_on_permission) |flag| {
            const should_cancel = if (self.cancel_on_permission_name) |name|
                std.mem.eql(u8, name, call.name)
            else
                true;
            if (should_cancel) flag.store(true, .seq_cst);
        }
        if (permission_index < self.permission_errors.len) {
            if (self.permission_errors[permission_index]) |err| return err;
        }
        return .{
            .decision = decision,
            .execution_authority = execution_authority,
            .human_approval = if (permission_index < self.permission_human_approvals.len)
                self.permission_human_approvals[permission_index]
            else if (decision == .once)
                .once
            else if (decision == .always)
                .always
            else
                .none,
            .denial_reason = denial_reason,
            .feedback = if (feedback.len == 0) null else try arena.dupe(u8, feedback),
            .auto_review_result = auto_review_result,
        };
    }

    fn testLookPathAuthority(
        self: *FakeAgentRuntimeDeps,
        arena: Allocator,
        call: ToolCall,
    ) !?command_admission.LookPathExecutionAuthority {
        if (!std.mem.eql(u8, call.name, "look")) return null;
        const request = runtime_tool_contracts.look.parse_look_request(
            arena,
            call.arguments_json,
        ) catch return null;
        defer request.deinit(arena);
        if (request.paths() == null) return null;

        var targets = try permissions.permissionTargetsForCall(
            arena,
            self.workspace_root,
            call,
            .none,
        );
        defer targets.deinit(arena);
        const execution_targets = try arena.alloc(
            command_admission.LookPathExecutionTarget,
            targets.items.len,
        );
        for (targets.items, execution_targets) |target, *execution_target| {
            if (!std.mem.eql(u8, target.role, "image")) {
                return error.InvalidToolArguments;
            }
            var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), target.path, .{
                .allow_directory = false,
                .follow_symlinks = false,
            });
            defer file.close(io_mod.getIo());
            const stat = try file.stat(io_mod.getIo());
            execution_target.* = .{
                .canonical_path = try arena.dupe(u8, target.path),
                .identity = pathing.fileIdentity(
                    try pathing.descriptorDevice(file.handle),
                    stat,
                ),
            };
        }
        return .{ .targets = execution_targets };
    }

    fn fileMutationAuthorization(
        self: *FakeAgentRuntimeDeps,
        arena: Allocator,
        call: ToolCall,
        permission_mode: PermissionMode,
        local_grants: []const PermissionGrant,
    ) !file_mutation_contract.FileExecutionAuthorization {
        const kind: file_mutation_contract.Kind =
            if (std.mem.eql(u8, call.name, "write_file"))
                .write
            else if (std.mem.eql(u8, call.name, "edit_file"))
                .edit
            else
                return error.InvalidToolArguments;
        const tool = switch (kind) {
            .write => &builtin_tools.write_file,
            .edit => &builtin_tools.edit_file,
        };
        const decoded = try tool.decode(
            .{ .allocator = arena },
            call.arguments_json,
        );
        const input: file_mutation_contract.FileMutationInput = switch (decoded) {
            .failure => return error.InvalidToolArguments,
            .input => |tool_input| blk: {
                break :blk switch (kind) {
                    .write => testing_write_file.takeFileMutationInput(
                        tool_input,
                        arena,
                    ),
                    .edit => testing_edit_file.takeFileMutationInput(
                        tool_input,
                        arena,
                    ),
                };
            },
        };
        const evaluated = try permissions.evaluateFileMutationTargets(
            arena,
            self.workspace_root,
            input,
            permission_mode,
            .{},
            &.{},
            local_grants,
        );
        const policy_targets = switch (evaluated) {
            .evaluated => |targets| targets,
            .policy_denied, .target_resolution_failure => try syntheticFileMutationTargets(
                arena,
                self.permission_target,
            ),
        };
        const authorization: file_mutation_contract.FileExecutionAuthorization = .{
            .input = input,
            .policy_targets = policy_targets,
            .grant_offer = try permissions.structuredFileGrantOffer(
                arena,
                self.workspace_root,
                call.name,
                policy_targets,
            ),
            .approval_intent = .mutation,
        };
        for (self.last_frozen_file_grants.items) |grant| {
            self.alloc.free(grant.tool_name);
            self.alloc.free(grant.target_path);
        }
        self.last_frozen_file_grants.clearRetainingCapacity();
        for (authorization.grant_offer.?.grants) |grant| {
            try appendGrant(
                self.alloc,
                &self.last_frozen_file_grants,
                grant,
            );
        }
        return authorization;
    }

    fn describeAction(_: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, _: []const []const u8) ![]const u8 {
        return if (display_target) |target|
            std.fmt.allocPrint(arena, "start {s} {s}", .{ call.name, target })
        else
            std.fmt.allocPrint(arena, "start {s}", .{call.name});
    }

    fn describeCompleted(_: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, _: []const []const u8) ![]const u8 {
        return if (display_target) |target|
            std.fmt.allocPrint(arena, "done {s} {s}", .{ call.name, target })
        else
            std.fmt.allocPrint(arena, "done {s}", .{call.name});
    }

    fn describeDenied(_: *anyopaque, arena: Allocator, call: ToolCall, _: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s} {s}", .{ label, call.name });
    }

    fn permissionTarget(raw: *anyopaque, arena: Allocator, call: ToolCall, _: []const []const u8) ![]const u8 {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.resolve_permission_target) {
            return permissions.permissionTargetForCall(
                arena,
                self.permission_target,
                call,
                .none,
            );
        }
        return arena.dupe(u8, self.permission_target);
    }

    fn execute(
        raw: *anyopaque,
        request: ToolExecutionRequest,
    ) !ToolExecutionResult {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (self.tool_execution_override) |override| {
            return override.execute_fn(override.context, request);
        }
        const execute_delegate = self.execute_delegate;
        const call = request.call;
        var plan: FakeExecPlan = undefined;
        var should_cancel = false;
        var should_return_ordinary_cancel = false;
        var swap_link: ?[]const u8 = null;
        var swap_target: ?[]const u8 = null;
        {
            self.execute_mutex.lockUncancelable(io_mod.getIo());
            defer self.execute_mutex.unlock(io_mod.getIo());

            try self.executed_names.append(self.alloc, try self.alloc.dupe(u8, call.name));
            try self.executed_call_ids.append(self.alloc, try self.alloc.dupe(u8, call.id));
            try self.execute_timeout_started_ms.append(
                self.alloc,
                request.command_timeout_started_ms,
            );
            if (self.last_executed_arguments) |value| self.alloc.free(value);
            self.last_executed_arguments = try self.alloc.dupe(u8, call.arguments_json);
            if (self.last_execute_root_user_intent_context) |value| self.alloc.free(value);
            self.last_execute_root_user_intent_context = try self.alloc.dupe(
                u8,
                request.root_user_intent_context,
            );
            freeStringList(self.alloc, &self.last_execute_root_user_messages);
            self.last_execute_root_user_messages = .empty;
            for (request.root_user_messages) |message| {
                try self.last_execute_root_user_messages.append(
                    self.alloc,
                    try self.alloc.dupe(u8, message),
                );
            }
            self.last_execute_root_user_evidence_complete =
                request.root_user_evidence_complete;
            self.last_execute_permission_mode = request.permission_mode;
            self.last_execute_telemetry_session_id = request.telemetry_ctx.session_id;
            try self.record("execute:{s}", .{call.name});
            self.last_execute_grant_count = request.session_grants.len;
            for (self.last_execute_grants.items) |grant| {
                self.alloc.free(grant.tool_name);
                self.alloc.free(grant.target_path);
            }
            self.last_execute_grants.clearRetainingCapacity();
            for (request.session_grants) |grant| {
                try self.last_execute_grants.append(self.alloc, .{
                    .tool_name = try self.alloc.dupe(u8, grant.tool_name),
                    .target_path = try self.alloc.dupe(u8, grant.target_path),
                });
            }
            const execution_index = self.exec_index;
            plan = if (execution_index < self.exec_plans.len)
                self.exec_plans[execution_index]
            else
                .{ .result = .{ .model_output = "ok" } };
            self.exec_index += 1;
            if (self.cancel_on_execute_after_started > 0 and
                self.exec_index >= self.cancel_on_execute_after_started)
                self.execute_group_started.set(io_mod.getIo());
            should_cancel = (self.cancel_on_execute_index == null or
                self.cancel_on_execute_index.? == execution_index) and if (self.cancel_on_execute != null)
                if (self.cancel_on_execute_name) |name|
                    std.mem.eql(u8, name, call.name)
                else
                    true
            else
                false;
            should_return_ordinary_cancel = if (self.ordinary_cancel_on_execute_name) |name|
                std.mem.eql(u8, name, call.name)
            else
                false;
            if (self.swap_link_on_execute_name) |name| {
                if (std.mem.eql(u8, name, call.name)) {
                    swap_link = self.swap_link_on_execute;
                    swap_target = self.swap_link_target_on_execute;
                    self.swap_link_on_execute_name = null;
                    self.swap_link_on_execute = null;
                    self.swap_link_target_on_execute = null;
                }
            }
            if (self.parent_turn_context_after_execute) |text| {
                self.parent_turn_context_text = text;
                self.parent_turn_context_texts = &.{};
                self.parent_turn_context_after_execute = null;
            }
        }

        if (swap_link) |link| {
            const target = swap_target orelse return error.InvalidToolArguments;
            var cwd = std.Io.Dir.cwd();
            cwd.deleteFile(io_mod.getIo(), link) catch {};
            try cwd.symLink(io_mod.getIo(), target, link, .{ .is_directory = true });
        }
        if (should_return_ordinary_cancel) return error.Cancelled;
        if (should_cancel) {
            if (self.cancel_on_execute_after_started > 0) {
                try self.execute_group_started.waitTimeout(io_mod.getIo(), .{ .duration = .{
                    .clock = .awake,
                    .raw = .fromSeconds(5),
                } });
            }
            if (self.cancel_on_execute_after_ordinary_error) {
                try self.ordinary_error_formatted.waitTimeout(io_mod.getIo(), .{ .duration = .{
                    .clock = .awake,
                    .raw = .fromSeconds(5),
                } });
            }
            self.cancel_on_execute.?.store(true, .seq_cst);
        }
        if (execute_delegate) |delegate| {
            return delegate.run(delegate.ctx, request);
        }
        var result = switch (plan) {
            .result => |result| result,
            .err => |err| return err,
        };
        if (self.command_replay_output) |output| {
            const capture = try command_replay_store.Capture.create(
                request.result_allocator,
                1,
                self.command_replay_capability,
            );
            capture.setPolicyBeforeCapture(.required);
            capture.appendAccepted(request.result_allocator, .stdout, output);
            capture.seal(request.result_allocator);
            result.command_replay_capture = capture;
        }
        if (result.committed_file_handoff != null) {
            self.last_file_request_allocators_distinct =
                request.call_allocator.ptr != request.result_allocator.ptr or
                request.call_allocator.vtable != request.result_allocator.vtable;
            result.model_output = try request.result_allocator.dupe(
                u8,
                result.model_output,
            );
            if (result.tool_result_memory) |*memory| {
                if (memory.output_handle) |handle| {
                    memory.output_handle = try request.result_allocator.dupe(
                        u8,
                        handle,
                    );
                }
                if (memory.preview) |preview| {
                    memory.preview = try request.result_allocator.dupe(
                        u8,
                        preview,
                    );
                }
            }
        }
        if (result.status == .success and !result.cancelled) {
            _ = self.successful_effect_count.fetchAdd(1, .seq_cst);
        }
        return result;
    }

    fn publishCommittedFileHandoff(
        raw: *anyopaque,
        _: file_mutation.CommittedFileHandoff,
    ) SecondaryPublicationReport {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.record("publish:committed_file", .{}) catch
            return .{ .diff = .failed, .tracker = .failed };
        return self.committed_publication_report;
    }

    fn reportCapturedInnerToolUsage(raw: *anyopaque, tool_name: []const u8, usage: types.ToolUsage) void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.inner_usage_names.append(self.alloc, self.alloc.dupe(u8, tool_name) catch return) catch return;
        self.inner_usages.append(self.alloc, usage) catch return;
    }

    fn recordRejected(raw: *anyopaque, _: Allocator, call: ToolCall, _: []const u8, _: ?[]const u8) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.rejected_names.append(self.alloc, try self.alloc.dupe(u8, call.name));
        try self.record("rejected:{s}", .{call.name});
    }

    fn recordFailed(raw: *anyopaque, _: Allocator, call: ToolCall, _: []const u8, _: ?[]const u8) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.failed_names.append(self.alloc, try self.alloc.dupe(u8, call.name));
        try self.record("failed:{s}", .{call.name});
    }

    fn commitCompaction(raw: *anyopaque, summary: types.CompactedSummaryHistoryTurn, active_prefix: ?types.AssistantHistoryTurn, _: ?types.ContextHistoryCut) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const owned = if (active_prefix) |prefix| try types.dupeHistoryTurn(self.alloc, .{ .assistant = prefix }) else null;
        errdefer if (owned) |turn| types.freeHistoryTurn(self.alloc, turn);
        try self.compaction_prefixes.ensureUnusedCapacity(self.alloc, 1);
        try propagateHistory(raw, .{ .compacted_summary = summary });
        self.compaction_prefixes.appendAssumeCapacity(owned);
    }

    fn propagateHistory(raw: *anyopaque, turn: HistoryTurn) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.history_propagation_count += 1;
        if (self.history_propagation_error) |err| return err;
        const copied_turn = try types.dupeHistoryTurn(self.alloc, turn);
        errdefer types.freeHistoryTurn(self.alloc, copied_turn);
        try self.history_turns.append(self.alloc, copied_turn);
        switch (turn) {
            .assistant => |entry| {
                if (self.history_assistant_text) |value| self.alloc.free(value);
                self.history_assistant_text = try self.alloc.dupe(u8, entry.assistant);
                try self.record("history:assistant", .{});
            },
            .interrupted => |entry| {
                self.interrupted_history_count += 1;
                if (entry.tool_call) |tool_call| {
                    if (self.interrupted_tool_name) |value| self.alloc.free(value);
                    self.interrupted_tool_name = try self.alloc.dupe(u8, tool_call.name);
                }
                try self.record("history:interrupted", .{});
            },
            .compacted_summary => {},
        }
    }

    fn propagateGrant(raw: *anyopaque, tool_name: []const u8, target_path: []const u8) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try appendGrant(self.alloc, &self.propagated_grants, .{
            .tool_name = @constCast(tool_name),
            .target_path = @constCast(target_path),
        });
        try self.record("propagate_grant:{s}:{s}", .{ tool_name, target_path });
    }

    fn pushEvent(raw: *anyopaque, event: WorkerEvent) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        switch (event) {
            .full_detail_record => |detail| {
                const notice = detail.notice;
                const body = try notice.body.render(self.alloc, self.locale);
                defer self.alloc.free(body);
                try self.record("full_detail_record:{s}:{s}", .{ notice.topic, body });
                const owned = try types.dupeSemanticNotice(self.alloc, notice);
                errdefer types.freeSemanticNotice(self.alloc, owned);
                try self.full_detail_records.append(self.alloc, owned);
            },
            .clear_route_recovery_status => {
                self.route_recovery_clear_count += 1;
                try self.record("event:clear_route_recovery_status", .{});
            },
            .finish_prompt => |finished| {
                self.finish_event_attempt_count += 1;
                if (self.finish_event_error) |err| return err;
                self.finish_event_count += 1;
                self.finish_summary = finished.summary;
                self.finish_projection = finished.terminal_projection;
                self.finish_terminal_outcome = finished.terminal_outcome;
                if (self.finish_presentation_text) |value| self.alloc.free(value);
                self.finish_presentation_text = null;
                if (finished.presentation_text) |value| {
                    self.finish_presentation_text = try self.alloc.dupe(u8, value);
                }
                switch (finished.turn) {
                    .assistant => |entry| {
                        if (self.finish_assistant_text) |value| self.alloc.free(value);
                        self.finish_assistant_text = try self.alloc.dupe(u8, entry.assistant);
                    },
                    .interrupted => self.interrupted_event_count += 1,
                    .compacted_summary => {},
                }
                try self.record("event:finish_prompt", .{});
            },
            .session_grant => |grant| {
                try appendGrant(self.alloc, &self.event_grants, grant);
                try self.record("event:session_grant:{s}:{s}", .{ grant.tool_name, grant.target_path });
            },
            .turn_token_update => |update| {
                try self.token_updates.append(self.alloc, update);
                try self.record(
                    "event:turn_tokens:{d}:{d}:{s}:{s}",
                    .{
                        update.input_tokens,
                        update.output_tokens,
                        if (update.input_exact) "exact" else "approx",
                        if (update.output_exact) "exact" else "approx",
                    },
                );
            },
            else => {},
        }
    }

    fn pushText(raw: *anyopaque, emission: runtime_deps.TextEmission) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const text = switch (emission) {
            .assistant_started => return,
            .assistant_source => |text| {
                try self.assistant_sources.append(self.alloc, try self.alloc.dupe(u8, text));
                return;
            },
            .assistant_rendered => |text| text,
            .assistant_restarted => |text| text,
            .operational => |text| text,
        };
        try self.texts.append(self.alloc, try self.alloc.dupe(u8, text));
        if (self.cancel_on_text) |flag| {
            const should_cancel = if (self.cancel_on_text_match) |expected|
                std.mem.eql(u8, expected, text)
            else
                true;
            if (should_cancel) flag.store(true, .seq_cst);
        }
        if (std.mem.eql(u8, text, "\n")) {
            try self.record("text:newline", .{});
        } else {
            try self.record("text:{s}", .{text});
        }
    }

    fn pushToolLifecycle(
        raw: *anyopaque,
        event: types.ToolLifecycleEvent,
    ) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        switch (event) {
            .provisional, .authoritative_started => try self.record("status:started", .{}),
            .terminal => |terminal| {
                try self.record("status:finished:{s}", .{terminal.outcome.summary});
                if (self.fail_status_finished) return error.TestStatusPublicationFailure;
            },
            .progress, .turn_finished => {},
        }
        const owned = try worker_runtime.dupeToolLifecycleEvent(self.alloc, event);
        errdefer worker_runtime.freeToolLifecycleEvent(self.alloc, owned);
        try self.lifecycle_events.append(self.alloc, owned);
    }

    fn pushDiff(raw: *anyopaque, _: DiffEntryPayload) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.diff_count += 1;
        try self.record("diff", .{});
    }

    fn systemNotice(raw: *anyopaque, text: []const u8) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.system_notices.append(self.alloc, try self.alloc.dupe(u8, text));
        try self.record("system_notice:{s}", .{text});
    }

    fn interactiveNotice(raw: *anyopaque, notice: types.SemanticNotice) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const owned = try types.dupeSemanticNotice(self.alloc, notice);
        errdefer types.freeSemanticNotice(self.alloc, owned);
        const body = try notice.body.render(self.alloc, self.locale);
        defer self.alloc.free(body);
        try self.record("interactive_notice:{s}:{s}", .{ notice.topic, body });
        try self.interactive_notices.append(self.alloc, owned);
    }

    fn contextNotice(raw: *anyopaque, text: []const u8) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        try self.context_notices.append(self.alloc, try self.alloc.dupe(u8, text));
        try self.record("context_notice:{s}", .{text});
    }

    fn routeRecoveryStatus(raw: *anyopaque, status: types.RouteRecoveryStatus) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        if (status.kind == .auto_retry and
            status.retry_deadline == null and
            self.route_recovery_status_error_attempt == status.failed_attempt)
        {
            return error.TestRouteRecoveryPublicationFailed;
        }
        try self.route_recovery_statuses.append(self.alloc, status);
        if (status.kind == .auto_retry and status.retry_deadline != null) {
            if (self.cancel_on_auto_retry_status) |flag| {
                if (self.cancel_on_auto_retry_attempt == null or
                    self.cancel_on_auto_retry_attempt.? == status.failed_attempt)
                {
                    flag.store(true, .seq_cst);
                }
            }
        }
        if (self.pause_on_auto_retry_status and
            status.kind == .auto_retry and
            status.retry_deadline != null and
            (self.pause_on_auto_retry_attempt == null or
                self.pause_on_auto_retry_attempt.? == status.failed_attempt))
        {
            if (self.recovery_pause_flag) |flag| flag.store(true, .seq_cst);
        }
        var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
        try self.record("route_recovery_status:{s}", .{status.label(&label_buf)});
    }

    fn commandOutputComplete(raw: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) !void {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.command_complete_count += 1;
        if (lifecycle_id) |id| {
            try self.record("command_output_complete:{d}:{s}", .{ id.turn_id, id.call_id });
        } else {
            try self.record("command_output_complete", .{});
        }
    }

    fn httpError(raw: *anyopaque, _: Allocator, status: std.http.Status, detail: []const u8, _: ?types.CredentialSource, _: ?[]const u8) !?@import("../../../i18n/localized_text.zig").LocalizedText {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        self.http_status = status;
        if (self.http_detail) |value| self.alloc.free(value);
        self.http_detail = try self.alloc.dupe(u8, detail);
        try self.record("http_error", .{});
        return null;
    }

    fn formatError(raw: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
        const self: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
        const output = try std.fmt.allocPrint(arena, "Tool {s} failed: {s}", .{ tool_name, @errorName(err) });
        if (err == error.Cancelled) {
            if (self.ordinary_cancel_on_execute_name) |name| {
                if (std.mem.eql(u8, tool_name, name)) self.ordinary_error_formatted.set(io_mod.getIo());
            }
        }
        return output;
    }
};

pub const PromptFixture = struct {
    images: [0]types.ImageAttachment = .{},
    history: [0]HistoryTurn = .{},
    grants: [0]PermissionGrant = .{},
    cancel_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    workspace_root: []const u8 = "/tmp/workspace",

    pub fn job(self: *PromptFixture) QueuedPrompt {
        return .{
            .prompt = @constCast("user prompt"),
            .images = self.images[0..],
            .model = @constCast("anthropic/claude-opus-4.6"),
            .provider = fakeProviderId(),
            .api_key = @constCast("key"),
            .credential_source = .configured,
            .permission_mode = .ask,
            .history = self.history[0..],
            .grants = self.grants[0..],
        };
    }

    pub fn config(self: *PromptFixture) Config {
        return .{
            .system_prompt = "system",
            .gateway_retry_count = 1,
            .max_provider_attempts = model_response_recovery.default_max_provider_attempts,
            .gateway_chat_url = "https://example.invalid",
            .agent_step_limit = 8,
            .cancel_flag = &self.cancel_flag,
            .workspace_root = self.workspace_root,
        };
    }
};

pub const PreToolUseTestHandler = struct {
    pub const Action = union(enum) {
        continue_,
        rewrite: []const u8,
        block: []const u8,
        fail,
        cancel_error,
        cancel_continue,
    };

    alloc: Allocator,
    action: Action,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    calls: usize = 0,
    seen_arguments: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *PreToolUseTestHandler) void {
        freeStringList(self.alloc, &self.seen_arguments);
    }

    fn run(
        raw: *anyopaque,
        input: lifecycle_hooks.PreToolUseInput,
    ) lifecycle_hooks.HandlerError!lifecycle_hooks.PreToolUseAction {
        const self: *PreToolUseTestHandler = @ptrCast(@alignCast(raw));
        self.calls += 1;
        const arguments = self.alloc.dupe(u8, input.arguments_json) catch
            return error.Failed;
        self.seen_arguments.append(self.alloc, arguments) catch {
            self.alloc.free(arguments);
            return error.Failed;
        };

        return switch (self.action) {
            .continue_ => .continue_,
            .rewrite => |arguments_json| .{ .rewrite_arguments = arguments_json },
            .block => |reason| .{ .block = reason },
            .fail => error.Failed,
            .cancel_error => blk: {
                if (self.cancel_flag) |flag| flag.store(true, .seq_cst);
                break :blk error.Cancelled;
            },
            .cancel_continue => blk: {
                if (self.cancel_flag) |flag| flag.store(true, .seq_cst);
                break :blk .continue_;
            },
        };
    }
};

pub const StopTestHandler = struct {
    pub const Action = union(enum) {
        allow,
        continue_once: []const u8,
        fail,
        cancel_error,
        cancel_allow,
        cancel_continue: []const u8,
    };

    alloc: Allocator,
    action: Action,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    calls: usize = 0,
    seen_text: ?[]u8 = null,

    pub fn deinit(self: *StopTestHandler) void {
        if (self.seen_text) |text| self.alloc.free(text);
    }

    fn run(
        raw: *anyopaque,
        input: lifecycle_hooks.StopInput,
    ) lifecycle_hooks.HandlerError!lifecycle_hooks.StopAction {
        const self: *StopTestHandler = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (self.seen_text) |text| self.alloc.free(text);
        self.seen_text = self.alloc.dupe(u8, input.assistant_text) catch
            return error.Failed;

        return switch (self.action) {
            .allow => .allow,
            .continue_once => |context| .{ .continue_once = context },
            .fail => error.Failed,
            .cancel_error => error.Cancelled,
            .cancel_allow => blk: {
                if (self.cancel_flag) |flag| flag.store(true, .seq_cst);
                break :blk .allow;
            },
            .cancel_continue => |context| blk: {
                if (self.cancel_flag) |flag| flag.store(true, .seq_cst);
                break :blk .{ .continue_once = context };
            },
        };
    }
};

pub fn registerPreToolUseTestHandler(
    runtime: *lifecycle_hooks.Runtime,
    handler: *PreToolUseTestHandler,
) !lifecycle_hooks.RuntimeView {
    try runtime.registerPreToolUse(.{
        .name = "test-pre-tool-use",
        .ctx = handler,
        .run = PreToolUseTestHandler.run,
    });
    return runtime.freeze();
}

pub fn registerStopTestHandler(
    runtime: *lifecycle_hooks.Runtime,
    handler: *StopTestHandler,
) !lifecycle_hooks.RuntimeView {
    try runtime.registerStop(.{
        .name = "test-stop",
        .ctx = handler,
        .run = StopTestHandler.run,
    });
    return runtime.freeze();
}

pub fn testLifecycleContext(
    view: lifecycle_hooks.RuntimeView,
    alloc: Allocator,
    workspace_root: []const u8,
) runtime_lifecycle.LifecycleContext {
    return .{
        .view = view,
        .scope = .{
            .kind = .interactive,
            .workspace_root = workspace_root,
        },
        .outcome_allocator = alloc,
    };
}

pub fn runFakePrompt(gateway: *FakeGateway, hooks: *FakeAgentRuntimeDeps, config: Config, job: QueuedPrompt) !void {
    return runFakePromptWithLifecycle(
        gateway,
        hooks,
        config,
        job,
        testLifecycleContext(
            lifecycle_hooks.RuntimeView.empty(),
            hooks.alloc,
            config.workspace_root,
        ),
    );
}

pub fn runFakePromptWithLifecycle(
    gateway: *FakeGateway,
    hooks: *FakeAgentRuntimeDeps,
    config: Config,
    job: QueuedPrompt,
    lifecycle: runtime_lifecycle.LifecycleContext,
) !void {
    hooks.workspace_root = config.workspace_root;
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    if (hooks.execute_delegate) |delegate| {
        if (delegate.set_agent_stream_provider) |set_provider| {
            set_provider(delegate.ctx, deps.agent_stream_provider);
        }
    }
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(hooks.alloc);
    try agent.restoreHistory(hooks.alloc, job.history);
    try runtime_orchestrator.processAgentPrompt(
        &agent,
        &deps,
        null,
        lifecycle,
        config,
        job,
    );
}

fn syntheticFileMutationTargets(
    arena: Allocator,
    target_path: []const u8,
) !file_mutation_contract.PolicyEvaluatedFileTargets {
    const canonical_target_path = try arena.dupe(u8, target_path);
    const items = try arena.alloc(file_mutation_contract.EvaluatedPermissionTarget, 1);
    items[0] = .{
        .kind = .target,
        .disposition = .target_entry,
        .path_end = canonical_target_path.len,
        .expected_identity = null,
        .rule = .ask,
        .session_grant_allowed = true,
    };
    return .{
        .canonical_target_path = canonical_target_path,
        .anchor = .{
            .scope = .workspace,
            .path_end = canonical_target_path.len,
            .identity = .{
                .device = 0,
                .inode = 0,
                .kind = .directory,
            },
            .relative_components = &.{},
        },
        .traversal_directories = &.{},
        .items = items,
        .prompt_required = true,
    };
}

fn freeStringList(alloc: Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |item| alloc.free(item);
    list.deinit(alloc);
}

fn appendGrant(alloc: Allocator, list: *std.ArrayList(PermissionGrant), grant: PermissionGrant) !void {
    try list.append(alloc, .{
        .tool_name = try alloc.dupe(u8, grant.tool_name),
        .target_path = try alloc.dupe(u8, grant.target_path),
    });
}

fn freeGrantList(alloc: Allocator, list: *std.ArrayList(PermissionGrant)) void {
    for (list.items) |grant| {
        alloc.free(grant.tool_name);
        alloc.free(grant.target_path);
    }
    list.deinit(alloc);
}

pub fn expectBodyContains(gateway: *const FakeGateway, index: usize, needle: []const u8) !void {
    try std.testing.expect(index < gateway.request_bodies.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[index], needle) != null);
}

pub fn expectBodyNotContains(gateway: *const FakeGateway, index: usize, needle: []const u8) !void {
    try std.testing.expect(index < gateway.request_bodies.items.len);
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[index], needle) == null);
}
pub fn expectBodyContainsInOrder(gateway: *const FakeGateway, index: usize, needles: []const []const u8) !void {
    try std.testing.expect(index < gateway.request_bodies.items.len);
    const body = gateway.request_bodies.items[index];
    var cursor: usize = 0;
    for (needles) |needle| {
        const found = std.mem.indexOfPos(u8, body, cursor, needle);
        try std.testing.expect(found != null);
        cursor = found.? + needle.len;
    }
}

/// Requests withholding all functions still explicitly disable tool calls.
pub fn expectToolsWithheld(gateway: *const FakeGateway, index: usize) !void {
    try expectBodyNotContains(gateway, index, "\"tools\":");
    try expectBodyContains(gateway, index, "\"tool_choice\":\"none\"");
}

/// Asserts the Chat Completions prompt carries an assistant `tool_calls`
/// entry for `call_id`/`tool_name` answered by a later `tool` message.
pub fn expectChatToolExchange(gateway: *const FakeGateway, index: usize, call_id: []const u8, tool_name: []const u8) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();
    var called = false;
    for (parsed.value.object.get("messages").?.array.items) |entry| {
        const role = entry.object.get("role").?.string;
        if (std.mem.eql(u8, role, "assistant")) {
            const calls = entry.object.get("tool_calls") orelse continue;
            for (calls.array.items) |call| {
                if (std.mem.eql(u8, call.object.get("id").?.string, call_id) and
                    std.mem.eql(u8, call.object.get("function").?.object.get("name").?.string, tool_name)) called = true;
            }
        } else if (called and std.mem.eql(u8, role, "tool")) {
            if (std.mem.eql(u8, entry.object.get("tool_call_id").?.string, call_id)) return;
        }
    }
    return error.TestExpectedToolExchangeMissing;
}

fn countPromptContentText(value: std.json.Value, needle: []const u8) usize {
    return switch (value) {
        .string => |text| std.mem.count(u8, text, needle),
        .array => |array| count: {
            var total: usize = 0;
            for (array.items) |part| {
                if (part != .object) continue;
                if (part.object.get("text")) |text| {
                    if (text == .string) total += std.mem.count(u8, text.string, needle);
                }
                if (part.object.get("output")) |output| {
                    if (output == .object) {
                        if (output.object.get("value")) |value_text| {
                            if (value_text == .string) total += std.mem.count(u8, value_text.string, needle);
                        }
                    }
                }
            }
            break :count total;
        },
        else => 0,
    };
}

pub fn countPromptEntryText(entry: std.json.Value, needle: []const u8) usize {
    if (entry != .object) return 0;
    const content = entry.object.get("content") orelse return 0;
    return countPromptContentText(content, needle);
}

/// Asserts how many times `needle` appears across every prompt message of
/// request `index`.
pub fn expectGatewayPromptTextCount(gateway: *const FakeGateway, index: usize, needle: []const u8, expected: usize) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();
    var total: usize = 0;
    for (parsed.value.object.get("messages").?.array.items) |entry| total += countPromptEntryText(entry, needle);
    try std.testing.expectEqual(expected, total);
}

pub fn expectGatewayPromptFinalUserText(gateway: *const FakeGateway, index: usize, expected_text: []const u8) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();

    const prompt = parsed.value.object.get("messages").?.array.items;
    try std.testing.expect(prompt.len > 0);
    var i = prompt.len;
    while (i > 0) {
        i -= 1;
        const entry = prompt[i];
        if (entry != .object) continue;
        const role = entry.object.get("role") orelse continue;
        if (role != .string or !std.mem.eql(u8, role.string, @tagName(types.ChatRole.user))) continue;
        try std.testing.expectEqual(@as(usize, 1), countPromptEntryText(entry, expected_text));
        return;
    }
    return error.TestExpectedPromptMessageMissing;
}

pub fn countText(hooks: *const FakeAgentRuntimeDeps, needle: []const u8) usize {
    var count: usize = 0;
    for (hooks.texts.items) |text| {
        if (std.mem.eql(u8, text, needle)) count += 1;
    }
    return count;
}

pub fn countNeedle(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, pos, needle)) |found| {
        count += 1;
        pos = found + needle.len;
    }
    return count;
}

pub fn readTraceFile(alloc: Allocator, trace_path: []const u8, max_bytes: usize) ![]u8 {
    otel.flush();
    var trace_file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer trace_file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &trace_file, max_bytes);
}

/// Searches the text the user sees, in order. Streamed prose may arrive in
/// several emissions (finished words before their newline), so a phrase can
/// span emission boundaries.
pub fn textContains(hooks: *const FakeAgentRuntimeDeps, needle: []const u8) bool {
    return visibleTextCount(hooks, needle) > 0;
}

pub fn visibleTextCount(hooks: *const FakeAgentRuntimeDeps, needle: []const u8) usize {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(hooks.alloc);
    for (hooks.texts.items) |text| joined.appendSlice(hooks.alloc, text) catch @panic("test text join out of memory");
    return countNeedle(joined.items, needle);
}

pub fn logIndex(hooks: *const FakeAgentRuntimeDeps, needle: []const u8) ?usize {
    for (hooks.log.items, 0..) |entry, i| {
        if (std.mem.eql(u8, entry, needle)) return i;
    }
    return null;
}

pub fn lifecycleCallId(event: types.ToolLifecycleEvent) ?[]const u8 {
    return switch (event) {
        .provisional => |value| value.id.call_id,
        .authoritative_started => |value| value.id.call_id,
        .progress => |value| value.id.call_id,
        .terminal => |value| value.id.call_id,
        .turn_finished => null,
    };
}

pub fn toolCall(id: []const u8, name: []const u8, args: []const u8) ToolCall {
    return .{ .id = id, .name = name, .arguments_json = args };
}
