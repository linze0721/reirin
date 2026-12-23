//! Configured-provider adapter for the public OpenAI Responses API
//! (`{base_url}/responses`, SSE). The wire codec is shared with the other
//! Responses clients in `responses_protocol.zig`; transport, credentials, and
//! the metadata catalog come from `configured_http.zig`.
const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../core/shared/mem_utils.zig");
const http = @import("configured_http.zig");
const client_mod = @import("client.zig");
const responses_protocol = @import("responses_protocol.zig");
const sse = @import("sse.zig");
const definitions = @import("../core/config/configured_provider.zig");
const streams = @import("../core/agent/stream_provider.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const types = @import("../core/shared/types.zig");
const telemetry = @import("../core/telemetry/telemetry.zig");
const native_history = @import("../core/computer/native_history.zig");
const Allocator = std.mem.Allocator;

const max_model_bytes = 1024;
const max_sse_event_bytes: usize = 32 * 1024 * 1024;
const replay_limits: responses_protocol.ReplayLimits = .{
    .tool_calls = 128,
    .tool_identity_bytes = 1024,
    .tool_arguments_bytes = types.ToolCall.max_arguments_bytes,
    .provider_state_bytes = types.ProviderReplay.max_bytes,
};
const stream_limits: responses_protocol.StreamLimits = .{
    .aggregate_bytes = 64 * 1024 * 1024,
    .events = 100_000,
    .tool_calls = replay_limits.tool_calls,
    .tool_identity_bytes = replay_limits.tool_identity_bytes,
    .tool_arguments_bytes = replay_limits.tool_arguments_bytes,
    .provider_state_bytes = replay_limits.provider_state_bytes,
};

pub fn build(raw: ?*anyopaque, alloc: Allocator, raw_request: streams.RequestData) ![]u8 {
    const definition = http.definition_at(raw);
    var vision_slot: http.VisionSlot = undefined;
    var request = try http.projectVision(raw_request, &vision_slot);
    var native_arena = std.heap.ArenaAllocator.init(alloc);
    defer native_arena.deinit();
    request.messages = try native_history.project(native_arena.allocator(), request.messages, if (request.tools.computer == .openai_computer) .openai_computer else .none);
    try request.validatePrompt();
    if (request.json_object and request.response_format != null) return error.UnsupportedProviderOption;
    if (request.model.len == 0 or request.model.len > max_model_bytes) return error.InvalidModelId;
    for (request.model) |byte| if (byte <= 0x20 or byte == 0x7f) return error.InvalidModelId;
    const budget: image_attachments.CaptureBudget = if (request.budget) |value|
        .{ .deadline = value.deadline, .cancel_flag = value.cancel_flag }
    else
        .{};
    try budget.check();
    // Replay is only meaningful to the exact authority (endpoint, protocol,
    // credential slot) and model that produced it.
    const projected = try types.projectProviderReplay(alloc, request.messages, .{ .provider = http.bound_identity(definition), .model = request.model });
    defer if (projected) |messages| mem_utils.free(alloc, messages);
    if (projected != null) telemetry.log(.warn, "gateway", .{}, "provider_replay_omitted reason=source_mismatch", .{});

    var instructions: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&instructions);
    for (request.instructions) |instruction| {
        const text = instruction.content orelse continue;
        if (text.len == 0) continue;
        if (instructions.written().len > 0) try instructions.writer.writeAll("\n\n");
        try instructions.writer.writeAll(text);
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    const writer = &out.writer;
    try writer.writeAll("{\"model\":");
    try std.json.Stringify.value(request.model, .{}, writer);
    try writer.writeAll(",\"store\":false,\"stream\":true");
    if (instructions.written().len > 0) {
        try writer.writeAll(",\"instructions\":");
        try std.json.Stringify.value(instructions.written(), .{}, writer);
    }
    var cache_key_buffer: http.PromptCacheKey = undefined;
    if (http.promptCacheKey(&cache_key_buffer, definition, request.model, request.instructions)) |key| {
        try writer.writeAll(",\"prompt_cache_key\":");
        try std.json.Stringify.value(key, .{}, writer);
    }
    try writer.writeAll(",\"input\":[");
    // Scratch must be independent of the request-body writer's allocator.
    try responses_protocol.writeInput(writer, std.heap.c_allocator, projected orelse request.messages, request.verified_images, replay_limits, .{ .budget = budget, .image_detail = request.image_detail });
    try writer.writeByte(']');

    // Keep tool definitions in the cached prefix even when calls are disabled.
    if (try responses_protocol.writeTools(writer, alloc, request.tools) > 0) {
        if (request.tool_choice == .none or definition.tool_choice_mode == .send) {
            try writer.writeAll(",\"tool_choice\":");
            try std.json.Stringify.value(request.tool_choice.label(), .{}, writer);
        }
        try writer.writeAll(",\"parallel_tool_calls\":");
        try std.json.Stringify.value(request.provider_options.parallel_tool_calls orelse true, .{}, writer);
    }
    try writer.writeAll(",\"include\":[\"reasoning.encrypted_content\"]");
    if (request.provider_options.fast) try writer.writeAll(",\"service_tier\":\"priority\"");
    if (request.response_format) |format| {
        if (format.schema != .object) return error.InvalidStructuredResponseSchema;
        try writer.writeAll(",\"text\":{\"format\":{\"type\":\"json_schema\",\"name\":");
        try std.json.Stringify.value(format.name, .{}, writer);
        try writer.writeAll(",\"description\":");
        try std.json.Stringify.value(format.description, .{}, writer);
        try writer.writeAll(",\"schema\":");
        try std.json.Stringify.value(format.schema, .{}, writer);
        try writer.writeAll(",\"strict\":true}}");
    }
    if (request.json_object) try writer.writeAll(",\"text\":{\"format\":{\"type\":\"json_object\"}}");
    if (request.provider_options.reasoning) |effort| {
        try writer.writeAll(",\"reasoning\":{\"effort\":");
        try std.json.Stringify.value(effort.label(), .{}, writer);
        try writer.writeAll(",\"summary\":\"auto\"}");
    }
    try writer.writeByte('}');
    return out.toOwnedSlice();
}

const Shared = http.Adapter(.{ .build = build, .consume = consume, .select_replay = responses_protocol.selectReplayParts, .reasoning_dropped = "reasoning_absent" });
pub const bundle = Shared.bundle;
pub const project_replay = Shared.project_replay;

/// Context is the borrowed credential, masked out of in-stream error details.
pub fn consume(raw: *anyopaque, alloc: Allocator, reader: *std.Io.Reader, request: streams.ModelRequest) anyerror!streams.Result {
    const token: *const ?[]const u8 = @ptrCast(@alignCast(raw));
    var events = request.events;
    var reducer = responses_protocol.Reducer.init(alloc);
    defer reducer.deinit(alloc);
    reducer.credential = token.*;
    reducer.telemetry_evidence = request.attempt_evidence;
    var framing: sse.Reader = .{ .max_event_bytes = max_sse_event_bytes, .first_event_ms = &request.attempt_evidence.first_event_ms };
    defer framing.deinit(alloc);
    const callbacks: responses_protocol.StreamCallbacks = .{
        .context = &events,
        .on_content = client_mod.EventSinkBridge.content,
        .on_tool_start = client_mod.EventSinkBridge.toolStart,
        .on_reasoning = client_mod.EventSinkBridge.reasoning,
        .on_tool_input = client_mod.EventSinkBridge.toolInput,
    };
    while (try framing.next(alloc, reader, request.cancel_flag)) |json_text| {
        if (std.mem.eql(u8, json_text, "[DONE]")) break;
        if (try reducer.applyJson(alloc, json_text, callbacks, request.cancel_flag, request.content_capture_limit, stream_limits)) break;
    }
    const completion = try reducer.finish(alloc, request.cancel_flag, stream_limits);
    return .{ .completed = .{ .completion = completion, .usage = .{ .unavailable = .possibly_billed }, .ownership = .owned } };
}

// ---------------------------------------------------------------- tests

const test_providers =
    \\{"resp":{"protocol":"openai-responses","base_url":"http://127.0.0.1:1234/v1","auth":{"type":"bearer"},"tool_choice_mode":"send"}}
;

fn parseBody(alloc: Allocator, body: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, alloc, body, .{});
}

test "responses adapter JSON object output is opt in and does not alter prompts" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc, test_providers);
    defer registry.deinit(alloc);
    const adapter = bundle(registry.get("resp").?).agent_stream.?;
    var request: streams.RequestData = .{
        .model = "judge-model",
        .instructions = &.{.{ .role = .system, .content = "Return JSON." }},
        .messages = &.{.{ .role = .user, .content = "Judge this." }},
        .tool_choice = .none,
        .provider_options = .{},
    };
    for ([_]bool{ false, true }) |enabled| {
        request.json_object = enabled;
        const body = try adapter.build_request_fn.?(adapter.context, alloc, request);
        defer alloc.free(body);
        const parsed = try parseBody(alloc, body);
        defer parsed.deinit();
        const root = parsed.value.object;
        if (enabled) {
            const text = root.get("text").?.object;
            try std.testing.expectEqual(@as(usize, 1), text.count());
            const format = text.get("format").?.object;
            try std.testing.expectEqual(@as(usize, 1), format.count());
            try std.testing.expectEqualStrings("json_object", format.get("type").?.string);
        } else try std.testing.expect(root.get("text") == null);
        try std.testing.expectEqualStrings("Return JSON.", root.get("instructions").?.string);
        try std.testing.expect(root.get("response_format") == null);
    }
    const schema = try parseBody(alloc, "{\"type\":\"object\"}");
    defer schema.deinit();
    request.response_format = .{ .name = "answer", .description = "", .schema = schema.value };
    try std.testing.expectError(error.UnsupportedProviderOption, adapter.build_request_fn.?(adapter.context, alloc, request));
}

test "responses adapter request body carries the public Responses fields" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc, test_providers);
    defer registry.deinit(alloc);
    const adapter = bundle(registry.get("resp").?).agent_stream.?;
    const tool = @import("../core/tooling/model_tool_schema.zig").FunctionSchema{ .name = "read_file", .description = "Read" };
    var schema = try parseBody(alloc, "{\"type\":\"object\",\"properties\":{\"ok\":{\"type\":\"boolean\"}}}");
    defer schema.deinit();
    const body = try adapter.build_request_fn.?(adapter.context, alloc, .{
        .model = "gpt-5.6",
        .instructions = &.{ .{ .role = .system, .content = "First." }, .{ .role = .system, .content = "" }, .{ .role = .system, .content = "Second." } },
        .messages = &.{.{ .role = .user, .content = "Hi" }},
        .tools = .{ .additional_functions = &.{tool} },
        .tool_choice = .required,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high"), .fast = true },
        .response_format = .{ .name = "verdict", .description = "Verdict", .schema = schema.value },
    });
    defer alloc.free(body);
    var parsed = try parseBody(alloc, body);
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("gpt-5.6", root.get("model").?.string);
    try std.testing.expectEqual(false, root.get("store").?.bool);
    try std.testing.expectEqual(true, root.get("stream").?.bool);
    try std.testing.expectEqualStrings("First.\n\nSecond.", root.get("instructions").?.string);
    try std.testing.expectEqualStrings("user", root.get("input").?.array.items[0].object.get("role").?.string);
    const tools = root.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    try std.testing.expectEqualStrings("function", tools[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("read_file", tools[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("required", root.get("tool_choice").?.string);
    try std.testing.expectEqual(true, root.get("parallel_tool_calls").?.bool);
    try std.testing.expectEqualStrings("reasoning.encrypted_content", root.get("include").?.array.items[0].string);
    try std.testing.expectEqualStrings("priority", root.get("service_tier").?.string);
    try std.testing.expectEqualStrings("high", root.get("reasoning").?.object.get("effort").?.string);
    try std.testing.expect(root.get("max_output_tokens") == null);
    const format = root.get("text").?.object.get("format").?.object;
    try std.testing.expectEqualStrings("json_schema", format.get("type").?.string);
    try std.testing.expectEqualStrings("verdict", format.get("name").?.string);
    try std.testing.expectEqual(true, format.get("strict").?.bool);
    try std.testing.expectEqualStrings("boolean", format.get("schema").?.object.get("properties").?.object.get("ok").?.object.get("type").?.string);

    // Absent options stay absent; `none` retains tools and explicitly disables calls.
    const plain = try adapter.build_request_fn.?(adapter.context, alloc, .{
        .model = "gpt-5.6",
        .messages = &.{.{ .role = .user, .content = "Hi" }},
        .tools = .{ .additional_functions = &.{tool} },
        .tool_choice = .none,
        .provider_options = .{},
    });
    defer alloc.free(plain);
    var plain_parsed = try parseBody(alloc, plain);
    defer plain_parsed.deinit();
    const expected_tools = try std.json.Stringify.valueAlloc(alloc, root.get("tools").?, .{});
    defer alloc.free(expected_tools);
    const plain_tools = try std.json.Stringify.valueAlloc(alloc, plain_parsed.value.object.get("tools").?, .{});
    defer alloc.free(plain_tools);
    try std.testing.expectEqualStrings(expected_tools, plain_tools);
    try std.testing.expectEqualStrings("none", plain_parsed.value.object.get("tool_choice").?.string);
    try std.testing.expectEqual(true, plain_parsed.value.object.get("parallel_tool_calls").?.bool);
    for ([_][]const u8{ "instructions", "service_tier", "reasoning", "max_output_tokens", "text" }) |field| {
        try std.testing.expect(plain_parsed.value.object.get(field) == null);
    }
}

fn promptCacheKeyOf(alloc: Allocator, adapter: streams.Provider, model: []const u8, instructions: []const types.ChatMessage, user_text: []const u8) !?[]u8 {
    const body = try adapter.build_request_fn.?(adapter.context, alloc, .{
        .model = model,
        .instructions = instructions,
        .messages = &.{.{ .role = .user, .content = user_text }},
        .tools = .{},
        .tool_choice = .auto,
        .provider_options = .{},
    });
    defer mem_utils.free(alloc, body);
    var parsed = try parseBody(alloc, body);
    defer parsed.deinit();
    const key = parsed.value.object.get("prompt_cache_key") orelse return null;
    return try mem_utils.dupe(alloc, key.string);
}

test "responses adapter prompt_cache_key follows model and instructions, not turns" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"resp":{"protocol":"openai-responses","base_url":"http://127.0.0.1:1234/v1","auth":{"type":"none"}},
        \\"off":{"protocol":"openai-responses","base_url":"http://127.0.0.1:1234/v1","auth":{"type":"none"},"prompt_cache_key":false}}
    );
    defer registry.deinit(alloc);
    const adapter = bundle(registry.get("resp").?).agent_stream.?;
    const system: []const types.ChatMessage = &.{ .{ .role = .system, .content = "Base." }, .{ .role = .system, .content = "Project." } };

    const first = (try promptCacheKeyOf(alloc, adapter, "gpt-5.6", system, "first turn")).?;
    defer alloc.free(first);
    try std.testing.expect(std.mem.startsWith(u8, first, "reirin-"));
    try std.testing.expect(first.len < 64);
    const later = (try promptCacheKeyOf(alloc, adapter, "gpt-5.6", system, "a much later turn")).?;
    defer alloc.free(later);
    try std.testing.expectEqualStrings(first, later);

    const other_model = (try promptCacheKeyOf(alloc, adapter, "gpt-5.6-mini", system, "first turn")).?;
    defer alloc.free(other_model);
    try std.testing.expect(!std.mem.eql(u8, first, other_model));
    // Segment boundaries are part of the identity, not just the concatenated text.
    const regrouped = (try promptCacheKeyOf(alloc, adapter, "gpt-5.6", &.{.{ .role = .system, .content = "Base.Project." }}, "first turn")).?;
    defer alloc.free(regrouped);
    try std.testing.expect(!std.mem.eql(u8, first, regrouped));

    const disabled = bundle(registry.get("off").?).agent_stream.?;
    try std.testing.expect(try promptCacheKeyOf(alloc, disabled, "gpt-5.6", system, "first turn") == null);
}

test "responses adapter omits automatic tool_choice unless the definition opts in" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc,
        \\{"resp":{"protocol":"openai-responses","base_url":"http://127.0.0.1:1234/v1","auth":{"type":"none"}}}
    );
    defer registry.deinit(alloc);
    const adapter = bundle(registry.get("resp").?).agent_stream.?;
    const body = try adapter.build_request_fn.?(adapter.context, alloc, .{
        .model = "m",
        .messages = &.{.{ .role = .user, .content = "Hi" }},
        .tools = .{ .additional_functions = &.{.{ .name = "read_file", .description = "Read" }} },
        .tool_choice = .auto,
        .provider_options = .{ .parallel_tool_calls = false },
    });
    defer alloc.free(body);
    var parsed = try parseBody(alloc, body);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.get("tools") != null);
    try std.testing.expect(parsed.value.object.get("tool_choice") == null);
    try std.testing.expectEqual(false, parsed.value.object.get("parallel_tool_calls").?.bool);
}

test "responses adapter binds replay to endpoint authority and wires projection" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc, test_providers);
    defer registry.deinit(alloc);
    var changed_registry = try definitions.Registry.parse_json(alloc,
        \\{"resp":{"protocol":"openai-responses","base_url":"http://127.0.0.1:5678/v1","auth":{"type":"bearer"},"tool_choice_mode":"send"}}
    );
    defer changed_registry.deinit(alloc);
    const definition = registry.get("resp").?;
    const adapter = bundle(definition).agent_stream.?;
    const replay: types.ProviderReplay = .{
        .source = .{ .provider = bundle(definition).model_catalog.?.provider_id, .model = "gpt-5.6" },
        .parts_json = "[{\"type\":\"reasoning\",\"encrypted_content\":\"opaque\"}]",
    };
    const kept = (try adapter.projectReplay(alloc, replay, &.{}, false, true)).?;
    try std.testing.expect(kept.parts_json.ptr == replay.parts_json.ptr);
    try std.testing.expect(try adapter.projectReplay(alloc, replay, &.{}, true, false) == null);
    const request: streams.RequestData = .{
        .model = "gpt-5.6",
        .messages = &.{ .{ .role = .user, .content = "Hi" }, .{ .role = .assistant, .content = "answer", .provider_replay = replay }, .{ .role = .user, .content = "Again" } },
        .tool_choice = .auto,
        .provider_options = .{},
    };
    const matching = try adapter.build_request_fn.?(adapter.context, alloc, request);
    defer alloc.free(matching);
    try std.testing.expect(std.mem.find(u8, matching, "\"encrypted_content\":\"opaque\"") != null);
    const other = bundle(changed_registry.get("resp").?).agent_stream.?;
    const stripped = try other.build_request_fn.?(other.context, alloc, request);
    defer alloc.free(stripped);
    try std.testing.expect(std.mem.find(u8, stripped, "encrypted_content\":\"opaque") == null);
    try std.testing.expect(std.mem.find(u8, stripped, "answer") != null);
    var other_model = request;
    other_model.model = "gpt-5.7";
    const model_stripped = try adapter.build_request_fn.?(adapter.context, alloc, other_model);
    defer alloc.free(model_stripped);
    try std.testing.expect(std.mem.find(u8, model_stripped, "encrypted_content\":\"opaque") == null);
    try std.testing.expect(request.messages[1].provider_replay.?.parts_json.ptr == replay.parts_json.ptr);
}

const canned_sse =
    "event: response.created\n" ++
    "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\",\"status\":\"in_progress\"}}\n\n" ++
    "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"reasoning\"}}\n\n" ++
    "data: {\"type\":\"response.reasoning_summary_text.delta\",\"output_index\":0,\"delta\":\"thinking\"}\n\n" ++
    "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":\"opaque\"}}\n\n" ++
    "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"message\"}}\n\n" ++
    "data: {\"type\":\"response.output_text.delta\",\"output_index\":1,\"delta\":\"hel\"}\n\n" ++
    "data: {\"type\":\"response.output_text.delta\",\"output_index\":1,\"delta\":\"lo\"}\n\n" ++
    "data: {\"type\":\"response.output_item.added\",\"output_index\":2,\"item\":{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"read_file\"}}\n\n" ++
    "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":2,\"delta\":\"{\\\"path\\\":\\\"README.md\\\"}\"}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}}\n\n";

const TestCapture = struct {
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    tool_started: bool = false,

    fn emit(raw: *anyopaque, event: streams.Event) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        switch (event) {
            .content_delta => |chunk| self.content.appendSlice(std.testing.allocator, chunk) catch unreachable,
            .reasoning_delta => |chunk| self.reasoning.appendSlice(std.testing.allocator, chunk) catch unreachable,
            .tool_started => |tool| self.tool_started = std.mem.eql(u8, tool.name, "read_file"),
            .tool_input_delta => {},
        }
    }
    fn deinit(self: *@This()) void {
        self.content.deinit(std.testing.allocator);
        self.reasoning.deinit(std.testing.allocator);
    }
};

fn admitTest(_: *anyopaque) !void {}

const TestRequestState = struct {
    delivery: streams.DeliveryCertainty = .init(),
    evidence: streams.AttemptEvidence = .{},
    cancelled: std.atomic.Value(bool) = .init(false),
    capture: TestCapture = .{},

    fn request(self: *@This(), secret_bytes: []const u8) streams.ModelRequest {
        return .{
            .credential = .{ .direct = .{ .secret_bytes = secret_bytes, .source = .configured } },
            .model = "gpt-5.6",
            .retry_count = 1,
            .messages = &.{.{ .role = .user, .content = "Hi" }},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &self.delivery,
            .attempt_evidence = &self.evidence,
            .events = .{ .context = &self.capture, .emit_fn = TestCapture.emit },
            .admission = .{ .context = &self.capture, .admit_fn = admitTest },
            .cancel_flag = &self.cancelled,
        };
    }
};

fn expectCannedCompletion(state: *TestRequestState, result: streams.Result) !void {
    const completed = result.completed;
    try std.testing.expectEqualStrings("hello", completed.completion.content.?);
    try std.testing.expectEqualStrings("hello", state.capture.content.items);
    try std.testing.expectEqualStrings("thinking", state.capture.reasoning.items);
    try std.testing.expect(state.capture.tool_started);
    try std.testing.expectEqual(@as(usize, 1), completed.completion.tool_calls.len);
    try std.testing.expectEqualStrings("call_1", completed.completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("read_file", completed.completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", completed.completion.tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ProviderFinishReason.tool_calls, completed.completion.finish_reason.?);
    try std.testing.expectEqual(@as(?u64, 10), completed.completion.usage.input_tokens);
    try std.testing.expect(std.mem.find(u8, completed.completion.provider_state_json.?, "\"encrypted_content\":\"opaque\"") != null);
}

test "responses adapter reduces a canned SSE transcript into a completed result" {
    var state: TestRequestState = .{};
    defer state.capture.deinit();
    var reader: std.Io.Reader = .fixed(canned_sse);
    var unused: ?[]const u8 = "sk-test";
    var result = try consume(&unused, std.testing.allocator, &reader, state.request("sk-test"));
    defer result.deinit(std.testing.allocator);
    try expectCannedCompletion(&state, result);

    // A stream cut before its terminal event settles as an interruption.
    var truncated: std.Io.Reader = .fixed(canned_sse[0 .. canned_sse.len - 150]);
    var interrupted = try consume(&unused, std.testing.allocator, &truncated, state.request("sk-test"));
    defer interrupted.deinit(std.testing.allocator);
    try std.testing.expect(interrupted.completed.completion.finish_reason == null);
    try std.testing.expectEqualStrings("hello", interrupted.completed.completion.content.?);
    try std.testing.expect(interrupted.completed.completion.provider_state_json == null);
    try std.testing.expectEqual(types.ProviderCompletionDisposition.interrupted, types.classifyProviderCompletion(interrupted.completed.completion));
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

    fn port(self: *@This()) u16 {
        return self.server.socket.address.getPort();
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

fn runLoopback(alloc: Allocator, server: *TestServer, state: *TestRequestState, auth: []const u8, secret_bytes: []const u8) !streams.Result {
    const providers = try std.fmt.allocPrint(alloc,
        \\{{"resp":{{"protocol":"openai-responses","base_url":"http://127.0.0.1:{d}/v1","auth":{s}}}}}
    , .{ server.port(), auth });
    defer mem_utils.free(alloc, providers);
    var registry = try definitions.Registry.parse_json(alloc, providers);
    defer registry.deinit(alloc);
    const adapter = bundle(registry.get("resp").?).agent_stream.?;
    return adapter.stream(alloc, state.request(secret_bytes));
}

test "responses adapter streams end-to-end against a loopback Responses endpoint" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var server: TestServer = undefined;
    try server.init("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" ++ canned_sse);
    defer server.deinit();
    var state: TestRequestState = .{};
    defer state.capture.deinit();
    var result = try runLoopback(alloc, &server, &state, "{\"type\":\"bearer\"}", "sk-live");
    defer result.deinit(alloc);
    server.thread.?.join();
    server.thread = null;
    if (server.failure) |err| return err;
    try expectCannedCompletion(&state, result);
    const sent = server.request();
    try std.testing.expect(std.mem.startsWith(u8, sent, "POST /v1/responses HTTP/1.1\r\n"));
    try std.testing.expect(std.ascii.findIgnoreCase(sent, "authorization: Bearer sk-live\r\n") != null);
    try std.testing.expect(std.ascii.findIgnoreCase(sent, "accept: text/event-stream\r\n") != null);
    try std.testing.expect(std.mem.find(u8, sent, "\"model\":\"gpt-5.6\",\"store\":false,\"stream\":true") != null);
}

test "responses adapter maps non-200 through configured transport with redaction" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const body = "{\"error\":{\"message\":\"slow down sk-secret\"}}";
    var server: TestServer = undefined;
    try server.init(std.fmt.comptimePrint("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 7\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) ++ body);
    defer server.deinit();
    var state: TestRequestState = .{};
    defer state.capture.deinit();
    var result = try runLoopback(alloc, &server, &state, "{\"type\":\"bearer\"}", "sk-secret");
    defer result.deinit(alloc);
    const failed = result.failed;
    try std.testing.expectEqual(streams.FailureKind.rate_limited, failed.kind);
    try std.testing.expectEqual(@as(?u64, 7), failed.retry_after_seconds);
    try std.testing.expect(std.mem.find(u8, failed.detail.?, "sk-secret") == null);
    try std.testing.expect(std.mem.find(u8, failed.detail.?, "slow down") != null);
}

test "responses adapter native computer advertisement matches official SDK golden" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc, test_providers);
    defer registry.deinit(alloc);
    const adapter = bundle(registry.get("resp").?).agent_stream.?;
    for ([_]@import("../core/config/model_capabilities.zig").Computer{ .none, .openai_computer, .anthropic_toolset, .anthropic_20251124 }) |computer| {
        const body = try adapter.build_request_fn.?(adapter.context, alloc, .{
            .model = "computer-model",
            .messages = &.{.{ .role = .user, .content = "Observe the desktop." }},
            .tools = .{ .computer = computer, .computer_display_width = 1920, .computer_display_height = 1080 },
            .tool_choice = .auto,
            .provider_options = .{},
        });
        defer alloc.free(body);
        const parsed = try parseBody(alloc, body);
        defer parsed.deinit();
        if (computer == .openai_computer) {
            const tools = parsed.value.object.get("tools").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), tools.len);
            try std.testing.expectEqual(@as(usize, 1), tools[0].object.count());
            try std.testing.expectEqualStrings("computer", tools[0].object.get("type").?.string);
            try std.testing.expect(std.mem.find(u8, body, "\"tools\":[{\"type\":\"computer\"}]") != null);
        } else try std.testing.expect(parsed.value.object.get("tools") == null);
    }
}

test "responses adapter native computer direct history projects incompatible and image-pruned exchanges" {
    const alloc = std.testing.allocator;
    var registry = try definitions.Registry.parse_json(alloc, test_providers);
    defer registry.deinit(alloc);
    const adapter = bundle(registry.get("resp").?).agent_stream.?;
    const raw_call = "{\"type\":\"computer_call\",\"id\":\"cu_direct\",\"call_id\":\"call_direct\",\"action\":{\"type\":\"screenshot\"},\"pending_safety_checks\":[],\"status\":\"completed\"}";
    const call: types.ToolCall = .{ .id = "call_direct", .name = "computer", .arguments_json = raw_call, .native = .{ .kind = .openai_computer, .raw_json = raw_call } };
    const images = [_]types.ToolImage{.{ .data = @constCast("cG5n"), .mime_type = @constCast("image/png") }};
    for ([_]bool{ false, true }) |compatible| {
        for ([_]bool{ false, true }) |with_image| {
            const history = [_]types.ChatMessage{
                .{ .role = .assistant, .tool_calls = &.{call} },
                .{ .role = .tool, .tool_call_id = call.id, .tool_name = "computer", .content = "Retained observation", .tool_result_memory = .{ .tool_images = if (with_image) &images else &.{}, .native = .{ .kind = .openai_computer } } },
            };
            const body = try adapter.build_request_fn.?(adapter.context, alloc, .{
                .model = "computer-model",
                .messages = &history,
                .tools = .{ .computer = if (compatible) .openai_computer else .none },
                .tool_choice = .auto,
                .provider_options = .{},
            });
            defer alloc.free(body);
            const parsed = try parseBody(alloc, body);
            defer parsed.deinit();
            const items = parsed.value.object.get("input").?.array.items;
            try std.testing.expectEqual(@as(usize, 2), items.len);
            if (compatible and with_image) {
                try std.testing.expectEqualStrings("computer_call", items[0].object.get("type").?.string);
                try std.testing.expectEqualStrings("computer_call_output", items[1].object.get("type").?.string);
            } else {
                try std.testing.expectEqualStrings("assistant", items[0].object.get("role").?.string);
                try std.testing.expectEqualStrings("user", items[1].object.get("role").?.string);
                for (items) |item| {
                    try std.testing.expect(item.object.get("call_id") == null);
                    try std.testing.expect(item.object.get("name") == null);
                }
                const parts = items[1].object.get("content").?.array.items;
                try std.testing.expectEqual(@as(usize, if (with_image) 2 else 1), parts.len);
                try std.testing.expect(std.mem.find(u8, parts[0].object.get("text").?.string, "Retained observation") != null);
                if (with_image) try std.testing.expectEqualStrings("data:image/png;base64,cG5n", parts[1].object.get("image_url").?.string);
            }
            try std.testing.expect(history[0].tool_calls[0].native != null);
            try std.testing.expect(history[1].tool_result_memory.?.native != null);
        }
    }
}
