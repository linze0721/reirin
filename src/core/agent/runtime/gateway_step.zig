const std = @import("std");
const mem_utils = @import("../../shared/mem_utils.zig");
const model_provider = @import("../../config/model_provider.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const types = @import("../../shared/types.zig");
const session_usage = @import("../../session/session_usage.zig");
const models_dev = @import("../../providers/models_dev.zig");
const otel = @import("../../telemetry/telemetry.zig");
const io_mod = @import("../../shared/io.zig");
const model_tool_schema = @import("../../tooling/model_tool_schema.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");
const runtime_agent = @import("agent.zig");
const assembly_fingerprint = @import("assembly_fingerprint.zig");

const Allocator = std.mem.Allocator;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

pub const DeliveryCertainty = agent_stream_provider.DeliveryCertainty;
pub const AttemptEvidence = agent_stream_provider.AttemptEvidence;

pub const StreamResult = agent_stream_provider.Result;

const InvocationAdmission = struct {
    usage: ?*session_usage.Usage,
    usage_origin: session_usage.FeatureOrigin,
    cache_rate_eligible: bool,
    attempt_evidence: *AttemptEvidence,
    trace_ctx: otel.Context,
    model: []const u8,
    caller_admission: agent_stream_provider.Admission,
    observation: ?session_usage.InvocationObservation = null,

    fn admit(raw: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        errdefer |err| self.attempt_evidence.callback_error = self.attempt_evidence.callback_error orelse err;
        if (self.observation != null) return error.ProviderAdmissionRepeated;
        self.observation = try session_usage.InvocationObservation.begin(self.usage, self.usage_origin);
        self.observation.?.cache_rate_eligible = self.cache_rate_eligible;
        if (self.caller_admission.admit_fn != null) {
            try self.caller_admission.admit();
        }
        self.attempt_evidence.provider_admitted = true;
        otel.event(
            .info,
            "agent",
            "provider_admitted",
            self.trace_ctx,
            "model={s}",
            .{self.model},
        );
    }
};

/// Semantic deltas are distinct from the first wire event (which may only
/// announce a response or role). Empty deltas do not constitute a first token.
const FirstEventProbe = struct {
    inner: agent_stream_provider.EventSink,
    attempt_evidence: *AttemptEvidence,

    fn emit(raw: *anyopaque, event: agent_stream_provider.Event) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        errdefer |err| self.attempt_evidence.callback_error = self.attempt_evidence.callback_error orelse err;
        const substantive = switch (event) {
            .content_delta, .reasoning_delta, .tool_input_delta => |text| text.len > 0,
            .tool_started => |tool| if (tool.arguments_json) |arguments| arguments.len > 0 else false,
        };
        if (substantive and self.attempt_evidence.first_event_ms == null and self.attempt_evidence.first_token_ms == null)
            self.attempt_evidence.first_token_ms = io_mod.milliTimestamp();
        try self.inner.emit(event);
    }
};

/// Shared by ordinary model requests and native hosted-search requests. The
/// caller owns `span_name` until end, and passes context() to the transport.
pub fn startProviderSpan(span: *otel.Span, span_name: []const u8, request: agent_stream_provider.ModelRequest, provider_name: []const u8) void {
    span.* = otel.startSpan(span_name, request.trace_ctx, .client);
    span.attr("gen_ai.operation.name", "chat");
    span.attr("gen_ai.provider.name", provider_name);
    span.attr("gen_ai.request.model", request.model);
    span.attr("gen_ai.request.reasoning_effort", if (request.provider_options.reasoning) |*effort| effort.label() else @as(?[]const u8, null));
    span.attr("reirin.retry.attempt", request.retry_attempt);
    if (request.assembly_fingerprint) |*fp| {
        span.attr("reirin.assembly.fingerprint", @as([]const u8, fp));
    }
    if (otel.contentEnabled()) recordRequestContent(span, request) catch |err| {
        otel.log(.warn, "gateway", span.context(), "provider content encoding failed err={s}", .{@errorName(err)});
    };
}

fn jsonContent(span: *otel.Span, comptime key: []const u8, value: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer out.deinit();
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer);
    span.content(key, out.written());
}

fn recordRequestContent(span: *otel.Span, request: agent_stream_provider.ModelRequest) !void {
    // Prepared review bodies contain expanded history absent from ModelRequest.
    if (request.prepared_request_body) |body| {
        const parsed = try std.json.parseFromSlice(std.json.Value, std.heap.c_allocator, body, .{ .allocate = .alloc_if_needed });
        defer parsed.deinit();
        if (parsed.value == .object) {
            const root = parsed.value.object;
            const instructions = root.get("instructions") orelse root.get("system");
            const messages = root.get("messages") orelse root.get("input");
            if (instructions) |value| try jsonContent(span, "gen_ai.system_instructions", value);
            if (messages) |value| {
                if (instructions == null and value == .array) {
                    var system: std.ArrayList(std.json.Value) = .empty;
                    defer system.deinit(std.heap.c_allocator);
                    var conversation: std.ArrayList(std.json.Value) = .empty;
                    defer conversation.deinit(std.heap.c_allocator);
                    for (value.array.items) |message| {
                        const role = if (message == .object) message.object.get("role") else null;
                        if (role != null and role.? == .string and
                            (std.mem.eql(u8, role.?.string, "system") or std.mem.eql(u8, role.?.string, "developer")))
                        {
                            try system.append(std.heap.c_allocator, message);
                        } else try conversation.append(std.heap.c_allocator, message);
                    }
                    try jsonContent(span, "gen_ai.system_instructions", system.items);
                    try jsonContent(span, "gen_ai.input.messages", conversation.items);
                } else {
                    if (instructions == null) try jsonContent(span, "gen_ai.system_instructions", request.instructions);
                    try jsonContent(span, "gen_ai.input.messages", value);
                }
            } else {
                if (instructions == null) try jsonContent(span, "gen_ai.system_instructions", request.instructions);
                try jsonContent(span, "gen_ai.input.messages", request.messages);
            }
            if (root.get("tools")) |value| {
                try jsonContent(span, "gen_ai.tool.definitions", value);
            } else try jsonContent(span, "gen_ai.tool.definitions", @as([]const std.json.Value, &.{}));
            return;
        }
    }
    try jsonContent(span, "gen_ai.system_instructions", request.instructions);
    try jsonContent(span, "gen_ai.input.messages", request.messages);
    var tools: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer tools.deinit();
    try tools.writer.writeByte('[');
    var count: usize = 0;
    for ([_][]const model_tool_schema.FunctionSchema{ request.tools.advertised_functions, request.tools.additional_functions }) |functions| for (functions) |function| {
        if (count != 0) try tools.writer.writeByte(',');
        try model_tool_schema.writeBuiltinFunctionSchema(std.heap.c_allocator, &tools.writer, function);
        count += 1;
    };
    if (request.tools.advertised_functions.len == 0) for (request.tools.advertised_names) |name| {
        const tool = request.tools.registry.lookup(name) orelse continue;
        if (count != 0) try tools.writer.writeByte(',');
        try model_tool_schema.writeBuiltinFunctionSchema(std.heap.c_allocator, &tools.writer, tool.model_schema);
        count += 1;
    };
    for (request.tools.selected_dynamic) |function| {
        if (count != 0) try tools.writer.writeByte(',');
        try std.json.Stringify.value(function, .{}, &tools.writer);
        count += 1;
    }
    try tools.writer.writeByte(']');
    span.content("gen_ai.tool.definitions", tools.written());
}

/// Finishes measurements before the result's request arena is released. HTTP
/// status comes only from transport evidence, never inferred from failure kind.
pub fn finishProviderSpan(span: *otel.Span, request: agent_stream_provider.ModelRequest, provider_name: []const u8, started_at_ms: i64, result: ?*const StreamResult, error_name: ?[]const u8) void {
    const ended_ms = io_mod.milliTimestamp();
    const evidence = request.attempt_evidence;
    const completion: types.ModelCompletion = if (result) |value| switch (value.*) {
        .completed => |completed| completed.completion,
        .failed => .{},
    } else .{};
    const failure: ?agent_stream_provider.Failure = if (result) |value| switch (value.*) {
        .completed => null,
        .failed => |failed| failed,
    } else null;
    const status = error_name orelse if (failure) |value| @tagName(value.kind) else if (completion.finish_reason == .provider_error) "provider_error" else if (completion.provider_result_identity_failure) |identity_failure| @tagName(identity_failure) else if (result != null and completion.finish_reason == null) "incomplete_stream" else "ok";
    if (!std.mem.eql(u8, status, "ok")) span.fail(status);
    span.attr("http.response.status_code", if (evidence.http_status orelse if (failure) |value| value.http_status else null) |http_status| @as(?u16, @intFromEnum(http_status)) else null);
    span.attr("gen_ai.response.model", evidence.responseModel() orelse if (completion.billing) |billing| @as(?[]const u8, billing.model) else null);
    span.attr("gen_ai.response.finish_reasons", if (completion.finish_reason) |reason| reason.label() else @as(?[]const u8, null));
    span.attr("gen_ai.usage.input_tokens", completion.usage.input_tokens);
    span.attr("gen_ai.usage.output_tokens", completion.usage.output_tokens);
    span.attr("gen_ai.usage.cache_read_input_tokens", completion.usage.cache_read_tokens);
    span.attr("gen_ai.usage.cache_creation_input_tokens", completion.usage.cache_write_tokens);
    span.attr("gen_ai.usage.reasoning_tokens", completion.usage.reasoning_tokens);
    span.attr("reirin.first_event_ms", if (evidence.first_event_ms) |first| @as(?i64, @max(0, first - started_at_ms)) else null);
    span.attr("reirin.ttft_ms", if (evidence.first_token_ms) |first| @as(?i64, @max(0, first - started_at_ms)) else null);
    span.attr("reirin.stream_ms", if (evidence.first_event_ms) |first| @as(?i64, @max(0, ended_ms - first)) else null);
    var response_bytes: usize = if (completion.content) |text| text.len else 0;
    for (completion.tool_calls) |call| response_bytes +|= call.arguments_json.len;
    span.attr("reirin.response_bytes", response_bytes);
    if (evidence.rejected_event) |*rejected| {
        span.attr("reirin.stream.rejected_event", rejected.kind);
        span.attr("reirin.stream.rejected_event_index", rejected.ordinal);
        span.attr("reirin.stream.rejected_event_bytes", rejected.bytes);
        if (rejected.excerpt_len != 0) span.content("reirin.stream.rejected_event_excerpt", rejected.content());
    }
    const exact_cost = if (completion.billing) |billing| billing.total_cost else null;
    const cost = exact_cost orelse if (catalogTokenPrice(request.model)) |price| session_usage.estimateCost(completion.usage, price) else null;
    span.attr("reirin.cost_usd", cost);
    span.attr("reirin.cost_estimated", if (exact_cost != null) completion.billing.?.estimated else cost != null);
    if (otel.contentEnabled() and (completion.content != null or completion.tool_calls.len != 0 or completion.provider_state_json != null)) {
        jsonContent(span, "gen_ai.output.messages", &.{.{ .role = "assistant", .content = completion.content, .tool_calls = completion.tool_calls, .provider_state_json = completion.provider_state_json }}) catch |err| {
            otel.log(.warn, "gateway", span.context(), "provider output encoding failed err={s}", .{@errorName(err)});
        };
    }
    otel.count("reirin.provider.requests", span.context(), 1, .{ .model = request.model, .provider = provider_name, .status = status });
    otel.observe("gen_ai.client.operation.duration", span.context(), @as(f64, @floatFromInt(@max(0, ended_ms - started_at_ms))) / 1000, "s", .{ .model = request.model });
    inline for (.{ "input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "reasoning_tokens" }, .{ "input", "output", "cache_read", "cache_creation", "reasoning" }) |field, token_type| {
        if (@field(completion.usage, field)) |tokens| otel.observe("gen_ai.client.token.usage", span.context(), @floatFromInt(tokens), "{token}", .{ .@"gen_ai.token.type" = token_type, .model = request.model });
    }
    if (cost) |usd| {
        const micros = @round(usd * 1e6);
        if (std.math.isFinite(micros) and micros >= 0 and micros < @as(f64, @floatFromInt(std.math.maxInt(u64))))
            otel.count("reirin.cost.micro_usd", span.context(), @intFromFloat(micros), .{ .model = request.model });
    }
}

pub fn streamModelCompletion(
    provider: agent_stream_provider.Provider,
    alloc: Allocator,
    request_value: agent_stream_provider.ModelRequest,
    usage: ?*session_usage.Usage,
    usage_allocator: Allocator,
) !StreamResult {
    if (request_value.cancel_flag.load(.seq_cst)) {
        return agent_stream_provider.failResult(error.Cancelled);
    }
    const started_at_ms = io_mod.milliTimestamp();
    var span_name_buf: [@import("../../config/settings_store.zig").max_model_bytes + 5]u8 = undefined;
    const span_name = try std.fmt.bufPrint(&span_name_buf, "chat {s}", .{request_value.model});
    var provider_span: otel.Span = undefined;
    startProviderSpan(&provider_span, span_name, request_value, provider.name);
    defer provider_span.end();
    var admission = InvocationAdmission{
        .usage = usage,
        .usage_origin = request_value.usage_origin,
        .cache_rate_eligible = request_value.cache_rate_eligible,
        .attempt_evidence = request_value.attempt_evidence,
        .trace_ctx = provider_span.context(),
        .model = request_value.model,
        .caller_admission = request_value.admission,
    };
    var request = request_value;
    request.trace_ctx = provider_span.context();
    request.admission = .{ .context = &admission, .admit_fn = InvocationAdmission.admit };
    var probe = FirstEventProbe{ .inner = request.events, .attempt_evidence = request.attempt_evidence };
    request.events = .{ .context = &probe, .emit_fn = FirstEventProbe.emit };
    // Only the owned result escapes. HTTP and parser scratch is released after
    // every attempt, including transport failure and cancellation.
    var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer mem_utils.deinit_arena(scratch);
    const request_alloc = scratch.allocator();
    var result = provider.stream(request_alloc, request) catch |err| {
        const failure = request.attempt_evidence.callback_error orelse err;
        finishProviderSpan(&provider_span, request, provider.name, started_at_ms, null, @errorName(failure));
        if (admission.observation) |observation| observation.fail(
            if (request.delivery.load() == .possibly_sent) .ambiguous_delivery else .unbilled,
        ) catch |observation_err| {
            const returned_error = request.attempt_evidence.callback_error orelse observation_err;
            provider_span.fail(@errorName(returned_error));
            return returned_error;
        };
        provider_span.fail(@errorName(failure));
        return failure;
    };
    defer result.deinit(request_alloc);
    const observation = admission.observation orelse
        return agent_stream_provider.failResult(error.ProviderAdmissionMissing);

    finishProviderSpan(&provider_span, request, provider.name, started_at_ms, &result, null);
    switch (result) {
        .failed => observation.fail(.unbilled) catch |err| {
            provider_span.fail(@errorName(err));
            return err;
        },
        .completed => |completed| {
            observation.complete(
                usage_allocator,
                request.model,
                completed.completion,
                completed.usage,
                catalogTokenPrice(request.model),
            ) catch |err| {
                provider_span.fail(@errorName(err));
                return err;
            };
            if (comptime @import("builtin").os.tag != .wasi) {
                if (std.meta.activeTag(completed.usage) == .deferred) if (usage) |ledger| {
                    if (request.credential.secret()) |credential| {
                        ledger.startDeferredReconciliation(
                            usage_allocator,
                            completed.usage.deferred,
                            credential,
                        );
                    } else if (request.credential.credentialSource() == .host_managed) {
                        ledger.startHostManagedDeferredReconciliation(
                            usage_allocator,
                            completed.usage.deferred,
                        );
                    }
                };
            }
        },
    }
    return switch (result) {
        .completed => |value| if (value.ownership == .borrowed) result else result.dupe(alloc) catch |err| {
            provider_span.fail(@errorName(err));
            return err;
        },
        .failed => |value| if (value.ownership == .borrowed) result else result.dupe(alloc) catch |err| {
            provider_span.fail(@errorName(err));
            return err;
        },
    };
}

/// Catalog price for `model`, used only when a provider reports tokens but no
/// billing. Reads the already loaded catalog; never blocks.
pub fn catalogTokenPrice(model: []const u8) ?session_usage.TokenPrice {
    const meta = models_dev.lookup(model) orelse return null;
    return .{
        .input = meta.input_cost,
        .output = meta.output_cost,
        .cache_read = meta.cache_read_cost,
        .cache_write = meta.cache_write_cost,
    };
}

test "gateway request scratch is released across success failure cancellation and retries" {
    const Fake = struct {
        mode: usize = 0,

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            const payload = try alloc.alloc(u8, 64 * 1024);
            defer alloc.free(payload);
            @memset(payload, 'x');
            const content = try alloc.dupe(u8, "owned response");
            if (self.mode == 1 or self.mode == 2) {
                defer alloc.free(content);
                return if (self.mode == 1) error.ConnectionResetByPeer else error.Cancelled;
            }
            if (self.mode == 3) return .{ .failed = .{ .kind = .server_error, .detail = content, .ownership = .owned } };
            return .{ .completed = .{ .completion = .{ .content = content }, .ownership = .owned } };
        }

        fn emit(_: *anyopaque, _: agent_stream_provider.Event) !void {}
    };
    var turn = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer turn.deinit();
    var fake: Fake = .{};
    var cancel: std.atomic.Value(bool) = .init(false);
    for (0..12) |attempt| {
        fake.mode = attempt % 4;
        var delivery = DeliveryCertainty.init();
        var evidence: AttemptEvidence = .{};
        const result = streamModelCompletion(.{ .context = &fake, .stream_fn = Fake.stream }, turn.allocator(), .{
            .credential = .{ .direct = .{ .secret_bytes = "fixture-key", .source = .configured } },
            .model = "fixture-model",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &fake, .emit_fn = Fake.emit },
            .cancel_flag = &cancel,
            .provider_attempt_owner = .agent,
        }, null, std.testing.allocator);
        if (fake.mode == 1) {
            try std.testing.expectError(error.ConnectionResetByPeer, result);
        } else if (fake.mode == 2) {
            try std.testing.expectError(error.Cancelled, result);
        } else {
            var owned = try result;
            defer owned.deinit(turn.allocator());
            const content = switch (owned) {
                .completed => |completed| completed.completion.content.?,
                .failed => |failure| failure.detail.?,
            };
            try std.testing.expectEqualStrings("owned response", content);
        }
        try std.testing.expect(turn.queryCapacity() < 128 * 1024);
    }
}

pub const LookToolMode = agent_stream_provider.VisionMode;

pub const ToolImageProjection = struct {
    messages: []const types.ChatMessage,
    /// True when at least one stored tool image was withheld from the request.
    stripped: bool,
};

/// Projects stored tool images into the request only when the model accepts
/// inline image input. Otherwise the images stay in the session image store
/// and the tool message explains exactly why they were withheld and what the
/// model can do instead, so the next step is never a dead end.
pub fn projectToolImageMessages(
    alloc: Allocator,
    messages: []const types.ChatMessage,
    image_input_support: model_capabilities.ImageInputSupport,
    vision_fallback_available: bool,
    text_limit: usize,
) !ToolImageProjection {
    if (image_input_support == .native) return .{ .messages = messages, .stripped = false };
    const has_images = for (messages) |message| {
        if (message.tool_result_memory) |memory| if (memory.tool_images.len > 0 or memory.tool_image_handle != null) break true;
    } else false;
    if (!has_images) return .{ .messages = messages, .stripped = false };
    const notice: []const u8 = switch (image_input_support) {
        .native => unreachable,
        .non_native => if (vision_fallback_available)
            "[Tool images were retained but not sent: this model receives image input through look, not inline. Call look with the image file's local path to inspect it.]\n"
        else
            "[Tool images were retained but not sent: this model does not accept inline images and no vision fallback is available. Ask the user to attach the image directly or switch to a vision-capable model.]\n",
        .unknown => "[Tool images were retained but not sent: reirin could not confirm image input support for this model (the model is not listed in the model catalog, or the catalog is unavailable). This can recover later in the session, so a retry may succeed; otherwise ask the user to attach the image directly.]\n",
    };
    const projected = try alloc.dupe(types.ChatMessage, messages);
    for (projected) |*message| {
        if (message.tool_result_memory) |*memory| {
            if (memory.tool_images.len == 0 and memory.tool_image_handle == null) continue;
            memory.tool_images = &.{};
            const content = message.content orelse "";
            const keep = @import("../../config/context_limits.zig").utf8PrefixLength(content, text_limit -| notice.len);
            memory.truncated = memory.truncated or keep < content.len;
            message.content = try std.mem.concat(alloc, u8, &.{ notice[0..@min(notice.len, text_limit)], content[0..keep] });
        }
    }
    return .{ .messages = projected, .stripped = true };
}

/// Returns the dynamic tools for the next request: every tool selected so
/// far, in first-selected order. Once sent, a definition is never removed
/// or reordered, so the provider tools prefix only grows. A tool its MCP
/// server no longer offers stays listed with `unavailable` set; callers keep
/// it out of the callable names so admission rejects calls to it.
/// Appends `read_tool_result` to the append-only dynamic tool list in non-shell
/// sessions once any history or current-turn message references a truncated
/// output or replay handle. Sessions with `shell` keep `tools[]` immutable
/// across the whole session (RS = 0) so prompt KV caches are never invalidated
/// mid-session, and `tool_image_handle` never triggers dynamic tool injection.
pub fn ensureReadToolResultAdvertisedIfNeeded(
    scratch: Allocator,
    alloc: Allocator,
    registry: tool_dispatch.Registry,
    advertised_tool_names: []const []const u8,
    history_messages: []const types.ChatMessage,
    within_turn_suffix: []const types.ChatMessage,
    selected: *std.ArrayList(agent_stream_provider.DynamicFunctionTool),
    reminders: ?*runtime_agent.Agent,
) !void {
    const tool = registry.lookup("read_tool_result") orelse return;
    for (advertised_tool_names) |name| {
        if (std.mem.eql(u8, name, "read_tool_result")) return;
        if (std.mem.eql(u8, name, "shell")) return;
    }
    for (selected.items) |existing| {
        if (std.mem.eql(u8, existing.name, "read_tool_result")) return;
    }
    if (!messagesHaveRetainedHandle(history_messages) and !messagesHaveRetainedHandle(within_turn_suffix)) return;

    var schema_out: std.Io.Writer.Allocating = .init(scratch);
    defer mem_utils.deinitWriter(&schema_out);
    try schema_out.writer.writeAll("{\"name\":");
    try std.json.Stringify.value(tool.model_schema.name, .{}, &schema_out.writer);
    try schema_out.writer.writeAll(",\"description\":");
    try std.json.Stringify.value(tool.model_schema.description, .{}, &schema_out.writer);
    try schema_out.writer.writeAll(",\"inputSchema\":");
    try model_tool_schema.writeObjectSchema(scratch, &schema_out.writer, tool.model_schema.input_schema);
    try schema_out.writer.writeByte('}');

    try recordSelectedDynamicTool(scratch, alloc, selected, .{
        .name = tool.model_schema.name,
        .schema_json = schema_out.written(),
        .mcp_binding = null,
    }, reminders);
}

fn shellHeaderHasFullOutputHandle(content: ?[]const u8) bool {
    const text = content orelse return false;
    if (!std.mem.startsWith(u8, text, "<shell ")) return false;
    const gt = std.mem.findScalar(u8, text, '>') orelse return false;
    const hdr = text[0..gt];
    return std.mem.find(u8, hdr, "full_output_handle=\"") != null or
        std.mem.find(u8, hdr, " id=\"") != null;
}

fn messagesHaveRetainedHandle(messages: []const types.ChatMessage) bool {
    for (messages) |message| {
        if (message.tool_result_memory) |memory| {
            // Only dynamically advertise read_tool_result when an output_handle
            // was actually truncated (never for untruncated externally-backed
            // inline results <= 24 KiB or tool_image_handle) or when a
            // replay-backed shell result was truncated/folded.
            if (memory.truncated and memory.output_handle != null) return true;
            if (memory.command_output_replay) |replay| {
                if (replay == .available and (memory.truncated or shellHeaderHasFullOutputHandle(message.content))) {
                    return true;
                }
            }
        }
        if (message.context_origin == .handoff) {
            if (message.content) |content| {
                if (std.mem.find(u8, content, "Original result handle:") != null or
                    std.mem.find(u8, content, "reirin-compaction-state-v1 ") != null)
                {
                    return true;
                }
            }
        }
    }
    return false;
}

pub fn snapshotDynamicTools(
    scratch: Allocator,
    alloc: Allocator,
    deps: *const @import("deps.zig").AgentRuntimeDeps,
    selected: *std.ArrayList(agent_stream_provider.DynamicFunctionTool),
    reminders: ?*runtime_agent.Agent,
) ![]const agent_stream_provider.DynamicFunctionTool {
    for (selected.items) |*tool| {
        const binding = tool.mcp_binding orelse continue;
        const snapshot = deps.snapshot_mcp_definition orelse {
            tool.unavailable = true;
            continue;
        };
        switch (try snapshot(deps.ctx, scratch, tool.name, binding)) {
            .current => tool.unavailable = false,
            .unavailable => tool.unavailable = true,
            .updated => |definition| {
                if (!std.mem.eql(u8, definition.name, tool.name) or definition.mcp_binding == null) return error.InvalidToolSchema;
                if (reminders) |agent| {
                    if (agent.isToolWindowFrozen()) {
                        try freezeUpdatedMcpTool(scratch, tool, definition, agent);
                        continue;
                    }
                }
                try recordSelectedDynamicTool(scratch, alloc, selected, definition, reminders);
            },
        }
    }
    return alloc.dupe(agent_stream_provider.DynamicFunctionTool, selected.items);
}

/// Names of the listed dynamic tools that may be called this step.
pub fn callableDynamicToolNames(alloc: Allocator, tools: []const agent_stream_provider.DynamicFunctionTool) ![][]const u8 {
    var names: std.ArrayList([]const u8) = try .initCapacity(alloc, tools.len);
    for (tools) |tool| {
        if (!tool.unavailable) names.appendAssumeCapacity(tool.name);
    }
    return names.items;
}

pub const unavailable_dynamic_tool_message = "This MCP tool is currently unavailable: its server no longer offers it (disconnected, reloaded, or access changed). It stays listed but cannot be called now.";

/// True when `name` is a listed dynamic tool whose server no longer offers
/// it; admission rejects such calls before any execution.
pub fn isUnavailableDynamicTool(tools: []const agent_stream_provider.DynamicFunctionTool, name: []const u8) bool {
    for (tools) |tool| {
        if (tool.unavailable and std.mem.eql(u8, tool.name, name)) return true;
    }
    return false;
}

pub fn recordSelectedDynamicTools(
    scratch: Allocator,
    alloc: Allocator,
    tools: *std.ArrayList(agent_stream_provider.DynamicFunctionTool),
    execution: ToolExecutionResult,
    reminders: ?*runtime_agent.Agent,
) !void {
    // Retired tools stay listed so the sent tools prefix never shrinks.
    for (execution.retired_dynamic_tool_names) |name| {
        for (tools.items) |*tool| {
            if (std.mem.eql(u8, name, tool.name)) tool.unavailable = true;
        }
    }
    for (execution.selected_dynamic_tools) |selected| try recordSelectedDynamicTool(scratch, alloc, tools, selected, reminders);
}

fn recordSelectedDynamicTool(
    scratch: Allocator,
    alloc: Allocator,
    tools: *std.ArrayList(agent_stream_provider.DynamicFunctionTool),
    selected: @import("../../tooling/tool_mcp_runtime.zig").SelectedTool,
    reminders: ?*runtime_agent.Agent,
) !void {
    const name = selected.name;
    const schema_json = selected.schema_json;
    const existing_tool: ?*agent_stream_provider.DynamicFunctionTool = for (tools.items) |*tool| {
        if (std.mem.eql(u8, tool.name, name)) break tool;
    } else null;
    // A new definition is retained directly. Reselection only promotes data
    // after comparison proves the sent definition actually needs to change.
    const schema = try std.json.parseFromSliceLeaky(
        std.json.Value,
        if (existing_tool == null) alloc else scratch,
        schema_json,
        .{ .allocate = if (existing_tool == null) .alloc_always else .alloc_if_needed },
    );
    if (schema != .object) return error.InvalidToolSchema;
    const schema_name = schema.object.get("name") orelse return error.InvalidToolSchema;
    const description = schema.object.get("description") orelse return error.InvalidToolSchema;
    const input_schema = schema.object.get("inputSchema") orelse return error.InvalidToolSchema;
    if (schema_name != .string or description != .string or input_schema != .object or
        !std.mem.eql(u8, schema_name.string, name))
    {
        return error.InvalidToolSchema;
    }
    if (existing_tool) |existing| {
        if (reminders) |agent| {
            if (agent.isToolWindowFrozen()) {
                try applyFrozenMcpUpdate(scratch, existing, description.string, input_schema, selected.mcp_binding, agent);
                return;
            }
        }
        existing.mcp_binding = selected.mcp_binding;
        existing.unavailable = false;
        if (!try sameJson(scratch, existing.input_schema, input_schema)) {
            // A changed input schema edits the sent definition in place;
            // correctness wins over keeping the cached provider prefix.
            const retained = try std.json.parseFromSliceLeaky(std.json.Value, alloc, schema_json, .{ .allocate = .alloc_always });
            existing.description = retained.object.get("description").?.string;
            existing.input_schema = retained.object.get("inputSchema").?;
            return;
        }
        if (std.mem.eql(u8, existing.description, description.string)) return;
        // Description-only changes keep sent bytes and announce the current
        // description at the conversation tail instead.
        const agent = reminders orelse {
            existing.description = try mem_utils.dupe(alloc, description.string);
            return;
        };
        const text = try std.fmt.allocPrint(scratch, "The MCP tool {s} changed its description (tool text or server instructions). This current description supersedes the one in the tool list:\n\n{s}", .{ name, description.string });
        const id = try std.fmt.allocPrint(scratch, "mcp_tool:{s}:{x}", .{ name, std.hash.Wyhash.hash(0, description.string) });
        _ = try agent.recordHostReminder(.mcp, text, id);
        return;
    }
    try tools.append(alloc, .{ .name = schema_name.string, .description = description.string, .input_schema = input_schema, .mcp_binding = selected.mcp_binding });
}

fn sameJson(alloc: Allocator, a: std.json.Value, b: std.json.Value) !bool {
    const left = try std.json.Stringify.valueAlloc(alloc, a, .{});
    defer mem_utils.free(alloc, left);
    const right = try std.json.Stringify.valueAlloc(alloc, b, .{});
    defer mem_utils.free(alloc, right);
    return std.mem.eql(u8, left, right);
}

/// Keeps an already-frozen MCP tool's wire description and input schema
/// byte-identical for the rest of the compaction window (`RS = 0`) without
/// injecting synthetic `.role = .user` messages mid-tool-loop.
fn freezeUpdatedMcpTool(
    scratch: Allocator,
    tool: *agent_stream_provider.DynamicFunctionTool,
    definition: @import("../../tooling/tool_mcp_runtime.zig").SelectedTool,
    agent: *runtime_agent.Agent,
) !void {
    const schema = try std.json.parseFromSliceLeaky(
        std.json.Value,
        scratch,
        definition.schema_json,
        .{ .allocate = .alloc_if_needed },
    );
    if (schema != .object) return error.InvalidToolSchema;
    const schema_name = schema.object.get("name") orelse return error.InvalidToolSchema;
    const description = schema.object.get("description") orelse return error.InvalidToolSchema;
    const input_schema = schema.object.get("inputSchema") orelse return error.InvalidToolSchema;
    if (schema_name != .string or description != .string or input_schema != .object or
        !std.mem.eql(u8, schema_name.string, definition.name))
    {
        return error.InvalidToolSchema;
    }
    try applyFrozenMcpUpdate(scratch, tool, description.string, input_schema, definition.mcp_binding, agent);
}

fn applyFrozenMcpUpdate(
    scratch: Allocator,
    tool: *agent_stream_provider.DynamicFunctionTool,
    new_description: []const u8,
    new_input_schema: std.json.Value,
    new_binding: ?types.McpToolBinding,
    agent: *runtime_agent.Agent,
) !void {
    const desc_changed = !std.mem.eql(u8, tool.description, new_description);
    const schema_changed = !try assembly_fingerprint.canonicalJsonEql(scratch, tool.input_schema, new_input_schema);
    tool.mcp_binding = new_binding;
    tool.unavailable = false;
    if (desc_changed or schema_changed) {
        agent.noteFrozenMutationSuppressed();
        otel.event(
            .warn,
            "agent",
            "prefix_freeze_mcp_update_deferred",
            .{},
            "tool={s} description_changed={} schema_changed={}",
            .{ tool.name, desc_changed, schema_changed },
        );
    }
}

pub fn gatewayHttpErrorDetail(
    alloc: Allocator,
    status: std.http.Status,
    detail: []const u8,
    model: []const u8,
    capabilities: model_capabilities.Capabilities,
) ![]const u8 {
    if (@intFromEnum(status) != 413) return detail;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    if (detail.len > 0) try out.writer.print("{s}\n\n", .{detail});
    try out.writer.print("prompt_too_long=true\nmodel={s}\n", .{model});
    if (capabilities.context_window) |context_window| {
        try out.writer.print("context_window_tokens={d}\n", .{context_window});
    }
    if (capabilities.max_output_tokens) |max_output_tokens| {
        try out.writer.print("max_output_tokens={d}\n", .{max_output_tokens});
    }
    try out.writer.writeAll("Provider rejected the prompt as too large. Latest local tool evidence remains in session history/result handles; no local tool actions were replayed.");
    return out.toOwnedSlice();
}

test "failed provider attempts settle usage with billing completeness matching delivery certainty" {
    const Gateway = struct {
        fn possiblySent(
            _: ?*anyopaque,
            _: Allocator,
            request: agent_stream_provider.ModelRequest,
        ) anyerror!agent_stream_provider.Result {
            try request.admission.admit();
            request.delivery.markPossiblySent();
            return error.ConnectionResetByPeer;
        }
        fn event(_: *anyopaque, _: agent_stream_provider.Event) !void {}
    };
    const cases = [_]struct {
        provider: agent_stream_provider.Provider,
        billing: session_usage.Availability,
        settled_through_sequence: u64,
    }{
        // A preflight failure never reaches the wire, so nothing is reserved.
        .{ .provider = agent_stream_provider.unavailable_provider, .billing = .complete, .settled_through_sequence = 0 },
        .{ .provider = .{ .stream_fn = Gateway.possiblySent }, .billing = .incomplete, .settled_through_sequence = 1 },
    };

    const alloc = std.testing.allocator;
    for (cases) |case| {
        var usage = session_usage.Usage.initFresh();
        defer usage.deinit(alloc);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var delivery = DeliveryCertainty.init();
        var attempt_evidence: agent_stream_provider.AttemptEvidence = .{};
        var callback_ctx: u8 = 0;
        const result = streamModelCompletion(
            case.provider,
            alloc,
            .{
                .credential = .{ .direct = .{ .secret_bytes = "test-key" } },
                .model = "test/model",
                .retry_count = 1,
                .messages = &.{},
                .tool_choice = .auto,
                .provider_options = .{},
                .trace_ctx = .{},
                .content_capture_limit = null,
                .delivery = &delivery,
                .attempt_evidence = &attempt_evidence,
                .events = .{ .context = &callback_ctx, .emit_fn = Gateway.event },
                .cancel_flag = &cancel_flag,
            },
            &usage,
            alloc,
        );
        if (result) |_| return error.TestExpectedGatewayFailure else |_| {}

        var snapshot = try usage.snapshot(alloc);
        defer snapshot.deinit(alloc);
        try std.testing.expectEqual(case.billing, snapshot.billing);
        try std.testing.expect(snapshot.api_duration_complete);
        try std.testing.expectEqual(case.settled_through_sequence, snapshot.settled_through_sequence);
    }
}

test "caller admission publishes before the provider attempt and its failure settles usage without opening the request" {
    const CallerAdmission = struct {
        calls: usize = 0,
        fail: bool,
        attempt_evidence: *AttemptEvidence,

        fn admit(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(!self.attempt_evidence.provider_admitted);
            self.calls += 1;
            if (self.fail) return error.InFlightPublicationFailed;
        }
    };
    const Provider = struct {
        opens: usize = 0,

        fn stream(
            raw: ?*anyopaque,
            _: Allocator,
            request: agent_stream_provider.ModelRequest,
        ) anyerror!agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.opens += 1;
            return .{ .completed = .{ .completion = .{ .finish_reason = .stop } } };
        }
    };
    const Callbacks = struct {
        fn event(_: *anyopaque, _: agent_stream_provider.Event) !void {}
    };

    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |fail| {
        var usage = session_usage.Usage.initFresh();
        defer usage.deinit(alloc);
        var cancel_flag = std.atomic.Value(bool).init(false);
        var delivery = DeliveryCertainty.init();
        var attempt_evidence: AttemptEvidence = .{};
        var caller_admission = CallerAdmission{ .fail = fail, .attempt_evidence = &attempt_evidence };
        var provider: Provider = .{};
        var callback_ctx: u8 = 0;

        const outcome = streamModelCompletion(
            .{ .context = &provider, .stream_fn = Provider.stream },
            alloc,
            .{
                .credential = .{ .direct = .{ .secret_bytes = "test-key" } },
                .model = "test/model",
                .retry_count = 1,
                .messages = &.{},
                .tool_choice = .auto,
                .provider_options = .{},
                .trace_ctx = .{},
                .content_capture_limit = null,
                .delivery = &delivery,
                .attempt_evidence = &attempt_evidence,
                .events = .{ .context = &callback_ctx, .emit_fn = Callbacks.event },
                .admission = .{ .context = &caller_admission, .admit_fn = CallerAdmission.admit },
                .cancel_flag = &cancel_flag,
            },
            &usage,
            alloc,
        );
        if (fail) {
            try std.testing.expectError(error.InFlightPublicationFailed, outcome);
        } else {
            var result = try outcome;
            result.deinit(alloc);
        }

        try std.testing.expectEqual(@as(usize, 1), caller_admission.calls);
        try std.testing.expectEqual(@as(usize, if (fail) 0 else 1), provider.opens);
        try std.testing.expectEqual(!fail, attempt_evidence.provider_admitted);
        if (fail) {
            var snapshot = try usage.snapshot(alloc);
            defer snapshot.deinit(alloc);
            try std.testing.expectEqual(session_usage.Availability.complete, snapshot.billing);
            try std.testing.expect(snapshot.api_duration_complete);
            try std.testing.expectEqual(@as(u64, 1), snapshot.settled_through_sequence);
        }
    }
}

test "provider-local exact usage reaches session accounting" {
    const LocalProvider = struct {
        calls: usize = 0,

        fn stream(
            raw: ?*anyopaque,
            _: Allocator,
            request: agent_stream_provider.ModelRequest,
        ) anyerror!agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            try request.admission.admit();
            request.delivery.markPossiblySent();
            return .{ .completed = .{
                .completion = .{
                    .generation_id = "resp_provider_local",
                    .billing = .{
                        .created_at_ms = 1,
                        .model = "codex/gpt-test",
                        .total_cost = 0,
                        .input_tokens = 3,
                        .output_tokens = 1,
                        .cache_read_tokens = 0,
                        .cache_write_tokens = 0,
                        .reasoning_tokens = null,
                        .billable_web_search_calls = 0,
                    },
                    .finish_reason = .stop,
                    .usage = .{ .input_tokens = 3, .output_tokens = 1 },
                },
                .usage = .{ .exact = model_provider.ProviderId.named("remote") },
            } };
        }
    };
    const Callbacks = struct {
        fn event(_: *anyopaque, _: agent_stream_provider.Event) !void {}
    };

    const alloc = std.testing.allocator;
    var local_provider: LocalProvider = .{};
    const provider = agent_stream_provider.Provider{
        .context = &local_provider,
        .stream_fn = LocalProvider.stream,
    };
    var usage = session_usage.Usage.initFresh();
    defer usage.deinit(alloc);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var callback_ctx: u8 = 0;

    var delivery = DeliveryCertainty.init();
    var attempt_evidence: AttemptEvidence = .{};
    var result = try streamModelCompletion(
        provider,
        alloc,
        .{
            .credential = .{ .direct = .{
                .secret_bytes = "subscription-token",
                .source = .configured,
                .account_id = "acct_test",
            } },
            .session_id = "session-test",
            .model = "gpt-test",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &attempt_evidence,
            .events = .{ .context = &callback_ctx, .emit_fn = Callbacks.event },
            .cancel_flag = &cancel_flag,
            .provider_attempt_owner = .agent,
        },
        &usage,
        alloc,
    );
    defer result.deinit(alloc);
    try std.testing.expect(std.meta.activeTag(result) == .completed);

    try std.testing.expectEqual(@as(usize, 1), local_provider.calls);
    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(session_usage.Availability.complete, snapshot.billing);
    try std.testing.expect(snapshot.api_duration_complete);
    try std.testing.expectEqual(@as(u64, 2), snapshot.next_sequence);
    try std.testing.expectEqual(@as(u64, 1), snapshot.settled_through_sequence);
    try std.testing.expectEqual(@as(u64, 3), snapshot.input_tokens);
    try std.testing.expectEqual(@as(u64, 1), snapshot.output_tokens);
    try std.testing.expectEqual(@as(?u64, 1), snapshot.request_count);
    try std.testing.expectEqual(@as(usize, 1), snapshot.models.len);
    try std.testing.expectEqualStrings("codex/gpt-test", snapshot.models[0].model);
    try std.testing.expectEqual(@as(usize, 0), snapshot.pending.len);
    try std.testing.expectEqual(@as(usize, 0), snapshot.publication_backlog.len);
}

test "selected MCP schema strings survive tool scratch teardown" {
    var retained_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer retained_state.deinit();
    const retained = retained_state.allocator();
    var tools: std.ArrayList(agent_stream_provider.DynamicFunctionTool) = .empty;
    for ([_][]const u8{ "Initial", "Updated", "Updated", "Retitled" }) |description| {
        const property = if (std.mem.eql(u8, description, "Initial")) "Initial" else "Updated";
        {
            var scratch_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer scratch_state.deinit();
            const scratch = scratch_state.allocator();
            const name = try scratch.dupe(u8, "mcp_scratch");
            const schema_json = try std.fmt.allocPrint(
                scratch,
                "{{\"name\":\"mcp_scratch\",\"description\":\"{s}\",\"inputSchema\":{{\"type\":\"object\",\"properties\":{{\"{s}\":{{\"type\":\"string\"}}}}}}}}",
                .{ description, property },
            );
            try recordSelectedDynamicTools(scratch, retained, &tools, .{
                .model_output = "selected",
                .selected_dynamic_tools = &.{.{ .name = name, .schema_json = schema_json }},
            }, null);
            @memset(name, 'x');
            @memset(schema_json, 'y');
        }
        try std.testing.expectEqual(@as(usize, 1), tools.items.len);
        try std.testing.expectEqualStrings("mcp_scratch", tools.items[0].name);
        try std.testing.expectEqualStrings(description, tools.items[0].description);
        try std.testing.expect(tools.items[0].input_schema.object.get("properties").?.object.contains(property));
    }
}

test "selected MCP tools stay listed and only append; description-only changes become reminders" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(std.testing.allocator);
    var tools: std.ArrayList(agent_stream_provider.DynamicFunctionTool) = .empty;
    try recordSelectedDynamicTools(alloc, alloc, &tools, .{
        .model_output = "selected",
        .selected_dynamic_tools = &.{.{ .name = "mcp_a", .schema_json =
        \\{"name":"mcp_a","description":"A","inputSchema":{"type":"object"}}
        }},
    }, &agent);
    // Retirement keeps the definition, marked unavailable and not callable.
    try recordSelectedDynamicTools(alloc, alloc, &tools, .{ .model_output = "gone", .retired_dynamic_tool_names = &.{"mcp_a"} }, &agent);
    try std.testing.expectEqual(@as(usize, 1), tools.items.len);
    try std.testing.expect(isUnavailableDynamicTool(tools.items, "mcp_a"));
    try std.testing.expectEqual(@as(usize, 0), (try callableDynamicToolNames(alloc, tools.items)).len);
    // A later selection appends at the end.
    try recordSelectedDynamicTools(alloc, alloc, &tools, .{
        .model_output = "selected",
        .selected_dynamic_tools = &.{.{ .name = "mcp_b", .schema_json =
        \\{"name":"mcp_b","description":"B","inputSchema":{"type":"object"}}
        }},
    }, &agent);
    try std.testing.expectEqualStrings("mcp_a", tools.items[0].name);
    try std.testing.expectEqualStrings("mcp_b", tools.items[1].name);
    // Reselecting with new server instructions keeps the sent description,
    // makes the tool callable again, and records an `mcp` reminder.
    try recordSelectedDynamicTools(alloc, alloc, &tools, .{
        .model_output = "selected",
        .selected_dynamic_tools = &.{.{ .name = "mcp_a", .schema_json =
        \\{"name":"mcp_a","description":"A\n\nServer instructions: be terse","inputSchema":{"type":"object"}}
        }},
    }, &agent);
    try std.testing.expectEqualStrings("A", tools.items[0].description);
    try std.testing.expect(!isUnavailableDynamicTool(tools.items, "mcp_a"));
    var drained: std.ArrayList(types.ChatMessage) = .empty;
    try std.testing.expectEqual(@as(usize, 1), try agent.drainHostReminders(alloc, &drained));
    try std.testing.expectEqual(types.HostReminderKind.mcp, drained.items[0].host_reminder.?.kind);
    try std.testing.expect(std.mem.find(u8, drained.items[0].content.?, "be terse") != null);
}

test "invalid writer at provider completion prevents delivery of executable tool calls" {
    const Sink = struct {
        calls: usize = 0,
        fn persist(raw: *anyopaque, _: session_usage.Snapshot) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            if (self.calls == 2) return error.SessionPersistenceUncertain;
        }
    };
    const Provider = struct {
        fn stream(_: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !agent_stream_provider.Result {
            try request.admission.admit();
            return .{ .completed = .{
                .completion = .{ .tool_calls = try types.dupeToolCallSlice(alloc, &.{.{
                    .id = "unsaved-tool",
                    .name = "read_file",
                    .arguments_json = "{}",
                }}), .finish_reason = .tool_calls },
                .ownership = .owned,
            } };
        }
        fn event(_: *anyopaque, _: agent_stream_provider.Event) !void {}
    };
    const alloc = std.testing.allocator;
    var sink = Sink{};
    var usage = session_usage.Usage.initFresh();
    defer usage.deinit(alloc);
    usage.configureCheckpointSink(.{ .context = &sink, .allocator = alloc, .persist = Sink.persist });
    var cancel = std.atomic.Value(bool).init(false);
    var delivery = DeliveryCertainty.init();
    var evidence: AttemptEvidence = .{};
    var callback_ctx: u8 = 0;
    try std.testing.expectError(error.SessionPersistenceUncertain, streamModelCompletion(
        .{ .stream_fn = Provider.stream },
        alloc,
        .{
            .credential = .{ .direct = .{ .secret_bytes = "test-key" } },
            .model = "test/model",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &callback_ctx, .emit_fn = Provider.event },
            .cancel_flag = &cancel,
        },
        &usage,
        alloc,
    ));
    try std.testing.expectEqual(@as(usize, 2), sink.calls);
    try std.testing.expect(evidence.provider_admitted);
    try std.testing.expect(usage.checkpoint_mutex.tryLock());
    usage.checkpoint_mutex.unlock(io_mod.getIo());
}

test "forecast general review requests keep billing but do not affect cache rate" {
    const FakeProvider = struct {
        fn stream(_: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) !agent_stream_provider.Result {
            try request.admission.admit();
            try std.testing.expectEqual(session_usage.FeatureOrigin.general, request.usage_origin);
            return .{ .completed = .{
                .completion = .{
                    .content = "fixture",
                    .finish_reason = .stop,
                    .usage = if (request.cache_rate_eligible)
                        .{ .input_tokens = 100, .output_tokens = 1, .cache_read_tokens = 50 }
                    else
                        .{ .input_tokens = 1000, .output_tokens = 1, .cache_read_tokens = 1000 },
                },
                .usage = .{ .unavailable = .possibly_billed },
            } };
        }
        fn event(_: *anyopaque, _: agent_stream_provider.Event) !void {}
    };
    const alloc = std.testing.allocator;
    var usage = session_usage.Usage.initFresh();
    defer usage.deinit(alloc);
    usage.beginCacheTurn(7);
    var cancel = std.atomic.Value(bool).init(false);
    var event_context: u8 = 0;
    for ([_]bool{ true, false }) |eligible| {
        var delivery: DeliveryCertainty = .init();
        var evidence: AttemptEvidence = .{};
        var result = try streamModelCompletion(.{ .stream_fn = FakeProvider.stream }, alloc, .{
            .credential = .{ .direct = .{ .secret_bytes = "test-key" } },
            .model = "fixture-model",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &event_context, .emit_fn = FakeProvider.event },
            .cancel_flag = &cancel,
            .cache_rate_eligible = eligible,
        }, &usage, alloc);
        defer result.deinit(alloc);
        try std.testing.expect(result == .completed);
    }
    try std.testing.expectEqual(@as(?u16, 5000), usage.cacheRateSnapshot(7).turn_bp);
    try std.testing.expectEqual(@as(?u16, 5000), usage.cacheRateSnapshot(7).session_bp);
    var saved = try usage.snapshot(alloc);
    defer saved.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 1), saved.cache_coverage.requests);
    try std.testing.expectEqual(@as(u64, 100), saved.cache_coverage.input_tokens);
    try std.testing.expectEqual(@as(u64, 1100), saved.input_tokens);
    try std.testing.expectEqual(@as(u64, 1050), saved.cache_read_tokens);
    try std.testing.expectEqual(@as(u64, 1100), saved.origins.get(.general).settled.input_tokens);
}

test "provider request telemetry preserves parent actual status tokens and opt-in JSON" {
    const alloc = std.testing.allocator;
    const test_env = @import("../../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const consent = otel.overrideConsentForTest(.{ .enabled = false, .content = true });
    defer consent.restore();
    const path = try std.fs.path.join(alloc, &.{ home.home, "provider-telemetry.jsonl" });
    defer alloc.free(path);
    const debug = otel.overrideDebugForTest(.{ .telemetry_log = path });
    defer debug.restore();
    const parent = otel.rootContext(17);
    const Fake = struct {
        expected_parent: otel.Context,
        fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) !StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try std.testing.expectEqual(self.expected_parent.trace_id, request.trace_ctx.trace_id);
            try std.testing.expect(!std.mem.eql(u8, &self.expected_parent.span_id, &request.trace_ctx.span_id));
            try request.admission.admit();
            request.attempt_evidence.http_status = .accepted;
            request.attempt_evidence.first_event_ms = 1000;
            request.attempt_evidence.observeResponseModel("served-model");
            request.attempt_evidence.observeToken("response");
            try request.events.emit(.{ .content_delta = "response" });
            return .{ .completed = .{ .completion = .{
                .content = "response",
                .finish_reason = .stop,
                .usage = .{ .input_tokens = 21, .output_tokens = 8, .cache_read_tokens = 3, .cache_write_tokens = 2, .reasoning_tokens = 1 },
                .billing = .{ .created_at_ms = 1, .model = "served-model", .total_cost = 0.0025, .input_tokens = 21, .output_tokens = 8, .cache_read_tokens = 3, .cache_write_tokens = 2, .reasoning_tokens = 1, .billable_web_search_calls = 0 },
            } } };
        }
        fn event(_: *anyopaque, _: agent_stream_provider.Event) !void {}
    };
    var fake = Fake{ .expected_parent = parent };
    var delivery = DeliveryCertainty.init();
    var evidence: AttemptEvidence = .{};
    var cancelled: std.atomic.Value(bool) = .init(false);
    var event_context: u8 = 0;
    var result = try streamModelCompletion(.{ .name = "fixture-provider", .context = &fake, .stream_fn = Fake.stream }, alloc, .{
        .credential = .{ .direct = .{ .secret_bytes = "credential-never-recorded", .source = .configured } },
        .model = "fixture-model",
        .retry_count = 3,
        .retry_attempt = 2,
        .instructions = &.{.{ .role = .system, .content = "system instruction" }},
        .messages = &.{.{ .role = .user, .content = "input message" }},
        .tool_choice = .none,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high") },
        .trace_ctx = parent,
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &event_context, .emit_fn = Fake.event },
        .cancel_flag = &cancelled,
    }, null, alloc);
    defer result.deinit(alloc);
    otel.flush();
    const bytes = try test_env.readAbsoluteFile(alloc, path, 64 * 1024);
    defer alloc.free(bytes);
    try std.testing.expect(std.mem.find(u8, bytes, "credential-never-recorded") == null);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var found = false;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const root = parsed.value.object;
        if (!std.mem.eql(u8, root.get("type").?.string, "span")) continue;
        try std.testing.expectEqualStrings("chat fixture-model", root.get("name").?.string);
        try std.testing.expectEqualStrings("ok", root.get("status").?.string);
        const attrs = root.get("attrs").?.object;
        try std.testing.expectEqual(@as(i64, 202), attrs.get("http.response.status_code").?.integer);
        try std.testing.expectEqual(@as(i64, 2), attrs.get("reirin.retry.attempt").?.integer);
        try std.testing.expectEqualStrings("served-model", attrs.get("gen_ai.response.model").?.string);
        try std.testing.expectEqualStrings("fixture-provider", attrs.get("gen_ai.provider.name").?.string);
        try std.testing.expectEqual(@as(i64, 2), attrs.get("gen_ai.usage.cache_creation_input_tokens").?.integer);
        try std.testing.expectEqual(@as(i64, 1), attrs.get("gen_ai.usage.reasoning_tokens").?.integer);
        try std.testing.expectApproxEqAbs(@as(f64, 0.0025), attrs.get("reirin.cost_usd").?.float, 0.000001);
        try std.testing.expect(!attrs.get("reirin.cost_estimated").?.bool);
        inline for (.{ "gen_ai.system_instructions", "gen_ai.input.messages", "gen_ai.output.messages", "gen_ai.tool.definitions" }) |key| {
            const content = try std.json.parseFromSlice(std.json.Value, alloc, attrs.get(key).?.string, .{});
            defer content.deinit();
            try std.testing.expect(content.value == .array);
        }
        try std.testing.expect(attrs.get("reirin.first_event_ms") != null);
        try std.testing.expect(attrs.get("reirin.ttft_ms") != null);
        try std.testing.expect(attrs.get("reirin.stream_ms") != null);
        found = true;
    }
    try std.testing.expect(found);
}

test "messagesHaveRetainedHandle ignores untruncated handles and triggers on stored truncated or header-referenced results" {
    const short_backed_inline = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_call_id = "c1",
        .tool_name = "shell",
        .content = "<shell exit_code=\"0\">\nOK\n</shell>",
        .tool_result_memory = .{
            .truncated = false,
            .output_handle = "result-short-inline.txt",
            .command_output_replay = .{ .available = .{ .handle = "cmd-01", .framed_bytes = 2 } },
        },
    }};
    try std.testing.expect(!messagesHaveRetainedHandle(&short_backed_inline));

    const body_spoof_shell = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_call_id = "c1b",
        .tool_name = "shell",
        .content = "<shell exit_code=\"0\">\nfull_output_handle=\"fake\"\n</shell>",
        .tool_result_memory = .{
            .truncated = false,
            .command_output_replay = .{ .available = .{ .handle = "cmd-01b", .framed_bytes = 25 } },
        },
    }};
    try std.testing.expect(!messagesHaveRetainedHandle(&body_spoof_shell));

    const header_truncated_shell = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_call_id = "c2",
        .tool_name = "shell",
        .content = "<shell exit_code=\"0\" truncated=\"true\" full_output_handle=\"cmd-02\">\n...\n</shell>",
        .tool_result_memory = .{
            .truncated = false,
            .command_output_replay = .{ .available = .{ .handle = "cmd-02", .framed_bytes = 20_000 } },
        },
    }};
    try std.testing.expect(messagesHaveRetainedHandle(&header_truncated_shell));

    const stored_read = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_call_id = "c3",
        .tool_name = "read_file",
        .content = "preview",
        .tool_result_memory = .{
            .truncated = true,
            .output_handle = "res-01",
        },
    }};
    try std.testing.expect(messagesHaveRetainedHandle(&stored_read));

    const stored_image = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_call_id = "c4",
        .tool_name = "read_file",
        .content = "<path>img.jpg</path>\n<content>image attached (image/jpeg, 1024 bytes)</content>",
        .tool_result_memory = .{
            .truncated = false,
            .tool_image_handle = "img-01",
        },
    }};
    try std.testing.expect(!messagesHaveRetainedHandle(&stored_image));
}

test "ensureReadToolResultAdvertisedIfNeeded keeps tools immutable when shell is available" {
    const builtin_tools = @import("../../../builtins/tools.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const tools = [_]tool_dispatch.Tool{
        builtin_tools.shell,
        builtin_tools.read_file,
        builtin_tools.read_tool_result,
    };
    const registry = tool_dispatch.Registry{ .tools = &tools };

    const truncated_shell = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_call_id = "c1",
        .tool_name = "shell",
        .content = "<shell exit_code=\"0\" id=\"c1\">\n...\n</shell>",
        .tool_result_memory = .{
            .truncated = true,
            .output_handle = "res-01",
            .command_output_replay = .{ .available = .{ .handle = "cmd-01", .framed_bytes = 20_000 } },
        },
    }};
    const image_read = [_]types.ChatMessage{.{
        .role = .tool,
        .tool_call_id = "c2",
        .tool_name = "read_file",
        .content = "image",
        .tool_result_memory = .{
            .truncated = false,
            .tool_image_handle = "img-01",
        },
    }};

    // Shell-capable session: never mutate tools[] mid-session (RS = 0).
    var selected_with_shell: std.ArrayList(agent_stream_provider.DynamicFunctionTool) = .empty;
    try ensureReadToolResultAdvertisedIfNeeded(
        alloc,
        alloc,
        registry,
        &.{ "shell", "read_file" },
        &truncated_shell,
        &image_read,
        &selected_with_shell,
        null,
    );
    try std.testing.expectEqual(@as(usize, 0), selected_with_shell.items.len);

    // Non-shell session: image handles alone do not mutate tools[].
    var selected_image_only: std.ArrayList(agent_stream_provider.DynamicFunctionTool) = .empty;
    try ensureReadToolResultAdvertisedIfNeeded(
        alloc,
        alloc,
        registry,
        &.{"read_file"},
        &image_read,
        &.{},
        &selected_image_only,
        null,
    );
    try std.testing.expectEqual(@as(usize, 0), selected_image_only.items.len);

    // Non-shell session: truncated stored output still advertises read_tool_result.
    var selected_non_shell: std.ArrayList(agent_stream_provider.DynamicFunctionTool) = .empty;
    try ensureReadToolResultAdvertisedIfNeeded(
        alloc,
        alloc,
        registry,
        &.{"read_file"},
        &truncated_shell,
        &.{},
        &selected_non_shell,
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), selected_non_shell.items.len);
    try std.testing.expectEqualStrings("read_tool_result", selected_non_shell.items[0].name);
}
