const std = @import("std");
const test_tier = @import("test_tier");
const agent_stream_provider = @import("../../stream_provider.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const types = @import("../../../shared/types.zig");
const token_estimate = @import("../../../shared/token_estimate.zig");
const session_runtime = @import("../../../session/session.zig");
const session_codec = @import("../../../session/session_codec.zig");
const session_usage = @import("../../../session/session_usage.zig");
const model_capabilities = @import("../../../config/model_capabilities.zig");
const model_provider = @import("../../../config/model_provider.zig");
const image_attachments = @import("../../../images/image_attachments.zig");
const io_mod = @import("../../../shared/io.zig");
const runtime_deps = @import("../deps.zig");
const runtime_tool_contracts = @import("../tool_contracts.zig");
const look_executor = @import("../look_executor.zig");
const lifecycle_hooks = @import("../../../hooks/hooks.zig");
const tool_dispatch = @import("../../../tooling/tool_dispatch.zig");
const model_tool_schema = @import("../../../tooling/model_tool_schema.zig");
const tool_result_errors = @import("../../../tooling/tool_result_errors.zig");
const prompt_context = @import("../prompt_context.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const runtime_agent = @import("../agent.zig");
const chat_completions = @import("../../../../providers/chat_completions.zig");
const otel = @import("../../../telemetry/telemetry.zig");
const i18n = @import("../../../i18n/i18n.zig");

const test_support = @import("support.zig");
const test_env = @import("../../../shared/test_env.zig");

const Allocator = std.mem.Allocator;
const HistoryTurn = types.HistoryTurn;
const ToolCall = types.ToolCall;

const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const ModelCapabilityOverride = test_support.ModelCapabilityOverride;
const PromptFixture = test_support.PromptFixture;
const ToolExecutionOverride = test_support.ToolExecutionOverride;
const VisionAgentToolRuntime = test_support.VisionAgentToolRuntime;
const ExecuteDelegate = test_support.ExecuteDelegate;
const ToolExecutionRequest = runtime_tool_contracts.ToolExecutionRequest;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

const runFakePrompt = test_support.runFakePrompt;
const expectBodyContains = test_support.expectBodyContains;
const expectBodyNotContains = test_support.expectBodyNotContains;
const expectToolsWithheld = test_support.expectToolsWithheld;
const expectChatToolExchange = test_support.expectChatToolExchange;
const expectBodyContainsInOrder = test_support.expectBodyContainsInOrder;
const expectGatewayPromptFinalUserText = test_support.expectGatewayPromptFinalUserText;
const countPromptEntryText = test_support.countPromptEntryText;
const countText = test_support.countText;
const countNeedle = test_support.countNeedle;
const visibleTextCount = test_support.visibleTextCount;
const readTraceFile = test_support.readTraceFile;
const logIndex = test_support.logIndex;
const toolCall = test_support.toolCall;

const vision_and_read_file_tools = [_]tool_dispatch.Tool{
    builtin_tools.look,
    builtin_tools.read_file,
};
const vision_read_and_terminal_tools = [_]tool_dispatch.Tool{
    builtin_tools.look,
    builtin_tools.read_file,
    builtin_tools.shell,
};
const terminal_advertised_names = [_][]const u8{"shell"};
const terminal_advertised_functions = [_]model_tool_schema.FunctionSchema{builtin_tools.shell.model_schema};

test "network detail records retain semantic labels and provider usage across viewer locales" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{
        .content = "Final answer",
        .generation_id = "external-generation-id",
        .usage = .{ .input_tokens = 7, .output_tokens = 0, .cache_read_tokens = 2, .cache_write_tokens = 0, .reasoning_tokens = 3 },
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.locale = .zh;
    var fixture = PromptFixture{};
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 1), hooks.full_detail_records.items.len);
    const notice = hooks.full_detail_records.items[0];
    try std.testing.expectEqualStrings("network", notice.topic);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, notice.visibility);
    for ([_]i18n.Locale{ .en, .zh, .ja }) |locale| {
        const body = try notice.body.render(alloc, locale);
        defer alloc.free(body);
        try std.testing.expect(std.mem.find(u8, body, "external-generation-id") != null);
        inline for (.{
            .{ .tokens_in, 7 },
            .{ .tokens_out, 0 },
            .{ .tokens_cache_read, 2 },
            .{ .tokens_cache_write, 0 },
            .{ .tokens_reasoning, 3 },
        }) |field| {
            const token_usage = try i18n.output.allocPrint(alloc, locale, field[0], .{field[1]});
            defer alloc.free(token_usage);
            try std.testing.expect(std.mem.find(u8, body, token_usage) != null);
        }
    }
}

const VisionAndReadExecutor = struct {
    vision: ExecuteDelegate,

    fn delegate(self: *@This()) ExecuteDelegate {
        return .{
            .ctx = self,
            .run = execute,
            .set_agent_stream_provider = setAgentStreamProvider,
        };
    }

    fn setAgentStreamProvider(raw: *anyopaque, provider: agent_stream_provider.Provider) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.vision.set_agent_stream_provider) |set_provider| {
            set_provider(self.vision.ctx, provider);
        }
    }

    fn execute(raw: *anyopaque, request: ToolExecutionRequest) !ToolExecutionResult {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (std.mem.eql(u8, request.call.name, "look")) {
            return self.vision.run(self.vision.ctx, request);
        }
        if (std.mem.eql(u8, request.call.name, "read_file")) {
            return .{ .model_output = "ordinary read contents" };
        }
        return error.TestUnexpectedTool;
    }
};

fn expectNoLifecycleForCall(events: []const types.ToolLifecycleEvent, call_id: []const u8) !void {
    for (events) |event| {
        const event_call_id = test_support.lifecycleCallId(event) orelse continue;
        try std.testing.expect(!std.mem.eql(u8, event_call_id, call_id));
    }
}

fn expectFailedLifecycleContains(
    events: []const types.ToolLifecycleEvent,
    call_id: []const u8,
    needle: []const u8,
) !void {
    for (events) |event| {
        if (event != .terminal) continue;
        const terminal = event.terminal;
        if (!std.mem.eql(u8, terminal.id.call_id, call_id)) continue;
        try std.testing.expectEqual(types.ToolOutcomeKind.failed, terminal.outcome.kind);
        try std.testing.expect(std.mem.find(u8, terminal.outcome.summary, needle) != null);
        return;
    }
    return error.TestExpectedEqual;
}

fn expectRouteStatus(
    hooks: *const FakeAgentRuntimeDeps,
    index: usize,
    kind: types.RouteRecoveryStatus.Kind,
) !void {
    try std.testing.expect(index < hooks.route_recovery_statuses.items.len);
    const status = hooks.route_recovery_statuses.items[index];
    try std.testing.expectEqual(kind, status.kind);
}

test "processQueuedPrompt accounts exact direct-provider usage without deferred capability" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{
        .content = "ok",
        .generation_id = "response-codex-1",
        .billing = .{
            .created_at_ms = 1,
            .model = "codex/gpt-test",
            .total_cost = 0,
            .input_tokens = 17,
            .output_tokens = 7,
            .cache_read_tokens = 0,
            .cache_write_tokens = 0,
            .reasoning_tokens = null,
            .billable_web_search_calls = 0,
        },
        .exact_usage_provider = test_support.fakeProviderId(),
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var usage = session_usage.Usage.initFresh();
    defer usage.deinit(alloc);
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.usage = &usage;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.provider_capabilities = .{};
    var job = fixture.job();
    job.provider = test_support.fakeProviderId();

    try runFakePrompt(&gateway, &hooks, config, job);

    var snapshot = try usage.snapshot(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 17), snapshot.input_tokens);
    try std.testing.expectEqual(@as(u64, 7), snapshot.output_tokens);
    try std.testing.expectEqual(@as(?u64, 1), snapshot.request_count);
}

test "terminal assistant completion continues with steering admitted during the response" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .content = "Original answer" },
        .{ .content = "Updated answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const steering = [_][]const u8{"change direction"};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.steering_messages = &steering;
    hooks.steering_take_at = 2;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{
        "Original answer",
        "user_steering",
        "change direction",
    });
    try std.testing.expectEqualStrings("Updated answer", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
    try std.testing.expectEqualStrings("change direction", execution.steering[0].text);

    const resumed_completions = [_]FakeCompletion{.{ .content = "Follow-up answer" }};
    var resumed_gateway = FakeGateway.init(alloc, &resumed_completions);
    defer resumed_gateway.deinit();
    var resumed_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer resumed_hooks.deinit();
    var resumed_fixture = PromptFixture{};
    var resumed_job = resumed_fixture.job();
    resumed_job.prompt = @constCast("follow up");
    resumed_job.history = hooks.history_turns.items;

    try runFakePrompt(
        &resumed_gateway,
        &resumed_hooks,
        resumed_fixture.config(),
        resumed_job,
    );

    try expectBodyContainsInOrder(&resumed_gateway, 0, &.{
        "user prompt",
        "Original answer",
        "change direction",
        "Updated answer",
        "follow up",
    });
}

fn expectPromptEntryRole(entry: std.json.Value, expected_role: types.ChatRole) !void {
    try std.testing.expect(entry == .object);
    const role = entry.object.get("role") orelse return error.TestExpectedPromptRoleMissing;
    try std.testing.expect(role == .string);
    try std.testing.expectEqualStrings(@tagName(expected_role), role.string);
}

fn expectGatewayPromptRoles(gateway: *const FakeGateway, index: usize, expected_roles: []const types.ChatRole) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();

    const prompt = parsed.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(expected_roles.len, prompt.len);
    for (expected_roles, 0..) |expected_role, i| {
        try expectPromptEntryRole(prompt[i], expected_role);
    }
}

fn expectGatewayPromptTailText(
    gateway: *const FakeGateway,
    index: usize,
    expected_role: types.ChatRole,
    expected_text: []const u8,
) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        gateway.request_bodies.items[index],
        .{},
    );
    defer parsed.deinit();

    const prompt = parsed.value.object.get("messages").?.array.items;
    try std.testing.expect(prompt.len > 0);
    const tail = prompt[prompt.len - 1];
    try expectPromptEntryRole(tail, expected_role);
    try std.testing.expectEqual(
        @as(usize, 1),
        countPromptEntryText(tail, expected_text),
    );
}

/// Fast is a resolved provider option; the Chat Completions wire has no tier
/// field, so assert the typed control the orchestrator handed the provider.
fn expectRecordedFast(gateway: *const FakeGateway, index: usize, expected: bool) !void {
    try std.testing.expect(index < gateway.request_controls.items.len);
    try std.testing.expectEqual(expected, gateway.request_controls.items[index].fast);
}

fn expectGatewayToolResultOutput(
    gateway: *const FakeGateway,
    index: usize,
    tool_call_id: []const u8,
    expected: []const u8,
) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();

    const messages = parsed.value.object.get("messages").?.array.items;
    for (messages) |entry| {
        if (entry != .object) continue;
        const call_id = entry.object.get("tool_call_id") orelse continue;
        if (call_id != .string or !std.mem.eql(u8, call_id.string, tool_call_id)) continue;
        const content = entry.object.get("content") orelse continue;
        if (content != .string) continue;
        try std.testing.expectEqualStrings(expected, content.string);
        return;
    }
    return error.TestExpectedPromptMessageMissing;
}

fn expectGatewayPromptTextCount(gateway: *const FakeGateway, index: usize, needle: []const u8, expected_count: usize) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();

    const prompt = parsed.value.object.get("messages").?.array.items;
    var count: usize = 0;
    for (prompt) |entry| count += countPromptEntryText(entry, needle);
    try std.testing.expectEqual(expected_count, count);
}

fn writeTestImagePath(alloc: Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    {
        var file = try tmp.dir.createFile(std.testing.io, "fixture-image.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nfixture image bytes");
    }
    return io_mod.dirRealpathAlloc(alloc, tmp.dir, "fixture-image.png");
}

fn testCapturedImage(
    alloc: Allocator,
    tmp: *std.testing.TmpDir,
    image_path: []const u8,
    id: usize,
) !types.ImageAttachment {
    const source = [_]types.ImageAttachment{.{
        .id = id,
        .path = @constCast(image_path),
        .media_type = @constCast("image/png"),
    }};
    const owned = try types.dupeImageAttachmentSlice(alloc, &source);
    defer alloc.free(owned);

    var image = owned[0];
    errdefer types.freeImageAttachment(alloc, image);
    const snapshot_dir = try test_env.dirJoinPath(alloc, tmp.dir, "snapshots");
    defer alloc.free(snapshot_dir);
    try image_attachments.captureImageSnapshot(alloc, &image, snapshot_dir);
    return image;
}

fn freeImageSlice(alloc: Allocator, images: []types.ImageAttachment) void {
    for (images) |image| types.freeImageAttachment(alloc, image);
}

fn visionArgumentsForIds(alloc: Allocator, image_ids: []const usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"image_ids\":[");
    for (image_ids, 0..) |image_id, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print("{d}", .{image_id});
    }
    try out.writer.writeAll("],\"focus\":\"inspect all images\"}");
    return out.toOwnedSlice();
}

fn visionProviderResultForIds(alloc: Allocator, image_ids: []const usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("{\"images\":[");
    for (image_ids, 0..) |image_id, index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print(
            "{{\"image_id\":{d},\"status\":\"ok\",\"summary\":\"image {d}\",\"visible_text\":[],\"details\":[]}}",
            .{ image_id, image_id },
        );
    }
    try out.writer.writeAll("]}");
    return out.toOwnedSlice();
}

fn denseLookProviderResult(alloc: Allocator) ![]u8 {
    const long_summary = try alloc.alloc(u8, 5000);
    defer alloc.free(long_summary);
    @memset(long_summary, 'x');

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll(
        "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"dense evidence\",\"visible_text\":[",
    );
    for (0..40) |index| {
        if (index > 0) try out.writer.writeByte(',');
        try out.writer.print("\"visible item {d}\"", .{index});
    }
    try out.writer.writeAll("],\"details\":[]},{\"image_id\":2,\"status\":\"ok\",\"summary\":");
    try std.json.Stringify.value(long_summary, .{}, &out.writer);
    try out.writer.writeAll(",\"visible_text\":[],\"details\":[]}]}");
    return out.toOwnedSlice();
}

fn countLookProviderCalls(gateway: *const FakeGateway) usize {
    var count: usize = 0;
    for (gateway.request_models.items) |request_model| {
        if (std.mem.eql(u8, request_model, "vision-model")) count += 1;
    }
    return count;
}

fn oversizedLookProviderResult(alloc: Allocator, summary_bytes: usize) ![]u8 {
    const summary = try alloc.alloc(u8, summary_bytes);
    defer alloc.free(summary);
    @memset(summary, 'a');
    return std.fmt.allocPrint(
        alloc,
        "{{\"images\":[{{\"image_id\":1,\"status\":\"ok\",\"summary\":\"{s}\",\"visible_text\":[],\"details\":[]}}]}}",
        .{summary},
    );
}

/// Drives `look_executor.execute` against a scripted provider so a single batch's
/// retry classification can be observed without the surrounding prompt pipeline.
const LookProviderScript = struct {
    responses: []const Response,
    calls: usize = 0,

    const Response = union(enum) {
        content: []const u8,
        http_status: std.http.Status,
        cancel,
    };

    fn stream(
        context: ?*anyopaque,
        _: Allocator,
        request: agent_stream_provider.ModelRequest,
    ) anyerror!agent_stream_provider.Result {
        const self: *LookProviderScript = @ptrCast(@alignCast(context.?));
        if (self.calls >= self.responses.len) return error.TestVisionScriptExhausted;
        const response = self.responses[self.calls];
        self.calls += 1;
        try request.admission.admit();
        return switch (response) {
            .content => |text| .{ .completed = .{ .completion = .{ .content = text } } },
            .http_status => |status| .{ .failed = .{ .kind = switch (status) {
                .unauthorized => .unauthorized,
                .too_many_requests => .rate_limited,
                .service_unavailable => .unavailable,
                else => .provider_error,
            } } },
            .cancel => blk: {
                request.cancel_flag.store(true, .seq_cst);
                break :blk .{ .completed = .{} };
            },
        };
    }
};

fn runScriptedVision(
    alloc: Allocator,
    script: *LookProviderScript,
    catalog: []const types.ImageAttachment,
    args_json: []const u8,
    output_limit_bytes: usize,
) !runtime_tool_contracts.ToolExecutionResult {
    var provider = test_support.fakeProviderStream();
    provider.context = script;
    provider.stream_fn = LookProviderScript.stream;
    return look_executor.execute(alloc, args_json, catalog, .{
        .stream_provider = provider,
        .model = "vision/model",
        .credential = .{ .direct = .{ .secret_bytes = "key", .source = .configured } },
        .retry_count = 1,
        .cancel_flag = null,
        .usage = null,
        .usage_allocator = alloc,
        .trace_ctx = .{},
        .output_limit = .{
            .value = .{ .bytes = output_limit_bytes },
            .source = .command_line,
        },
    });
}

test "processQueuedPrompt gates text-only images through the real look runtime" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall(
        "call_vision",
        "look",
        "{\"image_ids\":[1],\"focus\":\"describe the image\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"REIRIN logo\",\"visible_text\":[\"REIRIN LOGO\"],\"details\":[\"square mark\"]}]}" },
        .{ .content = "Final selected-model answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.fast_mode = true;
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", hooks.capability_queries.items[0]);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("vision-model", gateway.request_models.items[1]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[2]);
    try expectBodyContains(&gateway, 0, "\"tool_choice\":\"required\"");
    try expectBodyContains(&gateway, 0, "\"name\":\"look\"");
    try expectBodyContains(&gateway, 0, "[Image #1]");
    try expectBodyNotContains(&gateway, 0, "\"type\":\"image_url\"");
    try expectBodyNotContains(&gateway, 0, image_path);
    try expectBodyContains(&gateway, 1, "\"type\":\"image_url\"");
    try expectBodyNotContains(&gateway, 1, image_path);
    try expectBodyContains(&gateway, 2, "REIRIN logo");
    try expectBodyContains(&gateway, 2, "REIRIN LOGO");
    try expectBodyNotContains(&gateway, 2, image_path);
    try std.testing.expectEqualStrings("Final selected-model answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt executes configured look when main image support stays unknown" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};
    const calls = [_]ToolCall{toolCall("cold_vision", "look", "{\"image_ids\":[1],\"focus\":\"inspect\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"cold catalog evidence\",\"visible_text\":[],\"details\":[]}]}" },
        .{ .content = "Inspected through the configured route." },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    hooks.default_model_capabilities = .{ .context_window = 262_144, .image_input_support = .unknown };
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("endpoint-only-model");
    job.images = &images;
    job.authorized_image_catalog = &images;
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqual(agent_stream_provider.VisionMode.required, gateway.request_controls.items[0].vision_mode);
    try std.testing.expectEqualStrings(test_support.test_vision_model, gateway.request_models.items[1]);
    try std.testing.expectEqual(agent_stream_provider.VisionMode.optional, gateway.request_controls.items[2].vision_mode);
    try std.testing.expectEqual(@as(usize, 1), vision_runtime.execution_count);
    try expectBodyContains(&gateway, 0, "\"tool_choice\":\"required\"");
    try expectBodyContains(&gateway, 0, "[Image #1]");
    try expectBodyNotContains(&gateway, 0, "\"type\":\"image_url\"");
    try expectBodyContains(&gateway, 1, "\"type\":\"image_url\"");
    try expectBodyContains(&gateway, 2, "cold catalog evidence");
    try std.testing.expectEqualStrings("Inspected through the configured route.", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt recovers when a model rejects post-look assistant prefill" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall(
        "call_vision_prefill_recovery",
        "look",
        "{\"image_ids\":[1],\"focus\":\"describe the image\"}",
    )};
    const prefill_rejection =
        "{\"error\":{\"message\":\"AI_APICallError: This model does not support " ++
        "assistant message prefill. The conversation must end with a user message.\"}}";
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"REIRIN logo\",\"visible_text\":[],\"details\":[]}] }" },
        .{ .status = .bad_request, .err_body = prefill_rejection },
        .{ .content = "Recovered final answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("anthropic/claude-fable-5");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectGatewayPromptTextCount(&gateway, 2, "REIRIN logo", 1);
    try expectGatewayPromptTailText(&gateway, 2, .tool, "REIRIN logo");
    try expectGatewayPromptTailText(
        &gateway,
        3,
        .user,
        "Continue from the preceding tool result.",
    );
    try std.testing.expectEqual(@as(?std.http.Status, null), hooks.http_status);
    try std.testing.expectEqualStrings("Recovered final answer", hooks.finish_assistant_text.?);
}

fn expectMalformedArgumentFeedback(
    gateway: *const FakeGateway,
    index: usize,
    failure: []const u8,
    received_bytes: usize,
) !void {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();
    const prompt = parsed.value.object.get("messages").?.array.items;
    const tail = prompt[prompt.len - 1].object;
    try std.testing.expectEqualStrings("tool", tail.get("role").?.string);
    const content = tail.get("content").?.string;
    try std.testing.expect(try tool_result_errors.isToolExecutionFailedOutput(content));
    try std.testing.expect(std.mem.startsWith(u8, content, "<tool_error type=\"tool_execution_failed\" tool=\"read_file\">\n"));
    try std.testing.expect(std.mem.endsWith(u8, content, "\n</tool_error>"));
    var failure_buf: [64]u8 = undefined;
    const expected_failure = try std.fmt.bufPrint(&failure_buf, "\nfailure: {s}\n", .{failure});
    try std.testing.expect(std.mem.find(u8, content, expected_failure) != null);
    var bytes_buf: [64]u8 = undefined;
    const expected_bytes = try std.fmt.bufPrint(&bytes_buf, "\nreceived_bytes: {d}\n", .{received_bytes});
    try std.testing.expect(std.mem.find(u8, content, expected_bytes) != null);
    try std.testing.expect(std.mem.find(u8, content, "\nsuggestion: ") != null);
}

test "processQueuedPrompt returns diagnosed feedback so the model can correct malformed arguments" {
    const alloc = std.testing.allocator;
    const malformed = [_]ToolCall{toolCall("call_cut", "read_file", "{\"path\":\"a")};
    const corrected = [_]ToolCall{toolCall("call_fixed", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &malformed },
        .{ .tool_calls = &corrected },
        .{ .content = "Read after correcting the call" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectMalformedArgumentFeedback(&gateway, 1, "truncated", malformed[0].arguments_json.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
    try std.testing.expectEqualStrings("Read after correcting the call", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt recovers when a model rejects assistant prefill after a malformed tool call" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_bad_prefill", "read_file", "{\"path\":\"a\",}")};
    const prefill_rejection =
        "{\"error\":{\"message\":\"AI_APICallError: This model does not support " ++
        "assistant message prefill. The conversation must end with a user message.\"}}";
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .status = .bad_request, .err_body = prefill_rejection },
        .{ .content = "Recovered after malformed call" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try expectMalformedArgumentFeedback(&gateway, 1, "syntax_error", calls[0].arguments_json.len);
    try expectGatewayPromptTailText(
        &gateway,
        2,
        .user,
        "Continue from the preceding tool result.",
    );
    try std.testing.expectEqual(@as(?std.http.Status, null), hooks.http_status);
    try std.testing.expectEqualStrings("Recovered after malformed call", hooks.finish_assistant_text.?);
}

test "text-only look keeps later permission restriction trusted across model steps" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const vision_calls = [_]ToolCall{toolCall(
        "call_vision",
        "look",
        "{\"image_ids\":[1],\"focus\":\"describe the image\"}",
    )};
    const restricted_calls = [_]ToolCall{toolCall(
        "call_restricted_write",
        "write_file",
        "{\"path\":\"blocked.txt\",\"content\":\"must not execute\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &vision_calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"REIRIN logo\",\"visible_text\":[],\"details\":[]}]}" },
        .{ .tool_calls = &restricted_calls },
        .{ .content = "Final without mutation" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = &.{ builtin_tools.look, builtin_tools.write_file } };
    hooks.permission_decisions = &.{ .once, .permission_required };
    hooks.permission_feedback = &.{ "Do not modify any more files.", "" };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Make the requested changes.");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("look", hooks.executed_names.items[0]);
    try std.testing.expectEqual(@as(usize, 0), hooks.permission_review_feedback_counts.items[1]);
    try std.testing.expect(std.mem.find(
        u8,
        hooks.permission_user_intent_contexts.items[1],
        "Do not modify any more files.",
    ) == null);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(
        gateway.request_bodies.items[0],
        "<available_images>",
    ));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(
        gateway.request_bodies.items[2],
        "<available_images>",
    ));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(
        gateway.request_bodies.items[3],
        "<available_images>",
    ));
    try std.testing.expectEqual(@as(usize, 0), countNeedle(
        gateway.request_bodies.items[1],
        "<available_images>",
    ));
    const persisted = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqual(@as(usize, 1), persisted.permission_feedback.len);
    try std.testing.expectEqualStrings(
        "Do not modify any more files.",
        persisted.permission_feedback[0],
    );
}

test "processQueuedPrompt settles mixed local results and recovers after one look attempt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images = [_]types.ImageAttachment{
        try testCapturedImage(alloc, &tmp, image_path, 1),
        try testCapturedImage(alloc, &tmp, image_path, 2),
    };
    defer freeImageSlice(alloc, &images);
    {
        var corrupt = try std.Io.Dir.createFileAbsolute(
            std.testing.io,
            images[0].snapshot_path.?,
            .{ .truncate = true },
        );
        defer corrupt.close(std.testing.io);
        try corrupt.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\ncorrupt");
    }

    const calls = [_]ToolCall{toolCall(
        "call_vision_partial_local",
        "look",
        "{\"image_ids\":[1,2],\"focus\":\"inspect both\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "{\"images\":[{\"image_id\":2,\"status\":\"ok\",\"summary\":\"healthy sibling\",\"visible_text\":[],\"details\":[]}]}" },
        .{ .content = "Final partial answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(gateway.request_bodies.items[1], "\"type\":\"image_url\""));
    try expectBodyContainsInOrder(
        &gateway,
        2,
        &.{ "image_id", "image_unavailable", "image_id", "healthy sibling" },
    );
    try expectBodyNotContains(&gateway, 2, "\"tool_choice\":\"required\"");
    try std.testing.expectEqualStrings("Final partial answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt delivers dense under-budget look evidence unchanged" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images = [_]types.ImageAttachment{
        try testCapturedImage(alloc, &tmp, image_path, 1),
        try testCapturedImage(alloc, &tmp, image_path, 2),
    };
    defer freeImageSlice(alloc, &images);

    const calls = [_]ToolCall{toolCall(
        "call_vision_dense_evidence",
        "look",
        "{\"image_ids\":[1,2],\"focus\":\"inspect dense evidence\"}",
    )};
    const provider_result = try denseLookProviderResult(alloc);
    defer alloc.free(provider_result);
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = provider_result },
        .{ .content = "Final dense-evidence answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), countLookProviderCalls(&gateway));
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const persisted = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqual(types.PersistedToolStatus.success, persisted.status);
    try std.testing.expectEqual(@as(usize, 40), std.mem.count(u8, persisted.output, "visible item "));
    try std.testing.expect(std.mem.find(u8, persisted.output, "x" ** 5000) != null);
    try expectGatewayToolResultOutput(&gateway, 2, "call_vision_dense_evidence", persisted.output);
    try expectBodyNotContains(&gateway, 2, image_path);
}

test "processQueuedPrompt preserves a provider omission as mixed success" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    // Omission handling depends on distinct IDs, not distinct snapshot files.
    var images = [_]types.ImageAttachment{ image, image };
    images[1].id = 2;

    const calls = [_]ToolCall{toolCall(
        "call_look_provider_omission",
        "look",
        "{\"image_ids\":[1,2],\"focus\":\"inspect both\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"retained evidence\",\"visible_text\":[],\"details\":[]}] }" },
        .{ .content = "Final omission answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 1), countLookProviderCalls(&gateway));
    const persisted = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqual(types.PersistedToolStatus.success, persisted.status);
    try std.testing.expect(std.mem.find(u8, persisted.output, "retained evidence") != null);
    try std.testing.expect(std.mem.find(u8, persisted.output, "missing_provider_record") != null);
    try expectGatewayToolResultOutput(&gateway, 2, "call_look_provider_omission", persisted.output);
    try expectBodyNotContains(&gateway, 2, "\"tool_choice\":\"required\"");
}

test "required look rejects non-look before effects and stays required until look settles" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const wrapped_terminal_arguments =
        "{\"request\":{\"action\":\"run\",\"command\":\"printf must-not-run\"}}";
    const blocked_calls = [_]ToolCall{toolCall(
        "call_terminal_while_look_required",
        "shell",
        wrapped_terminal_arguments,
    )};
    const vision_calls = [_]ToolCall{toolCall(
        "call_required_look",
        "look",
        "{\"image_ids\":[1],\"focus\":\"inspect\"}",
    )};
    const ordinary_calls = [_]ToolCall{toolCall(
        "call_read_after_vision",
        "read_file",
        "{\"path\":\"after-vision.txt\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &blocked_calls, .streamed_tool_starts = &blocked_calls },
        .{ .tool_calls = &vision_calls },
        .{
            .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"required evidence\",\"visible_text\":[],\"details\":[]}]}",
        },
        .{ .tool_calls = &ordinary_calls },
        .{ .content = "Final after ordinary read" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = vision_read_and_terminal_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{
        .alloc = alloc,
        .session_id = "session-vision-123",
    };
    defer vision_runtime.deinit();
    var executor = VisionAndReadExecutor{ .vision = vision_runtime.delegate() };
    hooks.execute_delegate = executor.delegate();
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var pre_tool = test_support.PreToolUseTestHandler{
        .alloc = alloc,
        .action = .continue_,
    };
    defer pre_tool.deinit();
    const lifecycle_view = try test_support.registerPreToolUseTestHandler(
        &lifecycle_runtime,
        &pre_tool,
    );
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.permission_mode = .ask;

    var config = fixture.config();
    config.advertised_tool_names = &terminal_advertised_names;
    config.advertised_functions = &terminal_advertised_functions;
    var lifecycle = test_support.testLifecycleContext(
        lifecycle_view,
        alloc,
        config.workspace_root,
    );
    lifecycle.scope.session_id = "session-vision-123";
    try test_support.runFakePromptWithLifecycle(
        &gateway,
        &hooks,
        config,
        job,
        lifecycle,
    );

    try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 5), gateway.request_session_ids.items.len);
    for (gateway.request_session_ids.items) |session_id| {
        try std.testing.expectEqualStrings("session-vision-123", session_id.?);
    }
    try expectBodyContains(&gateway, 0, "\"tool_choice\":\"required\"");
    try expectBodyContains(&gateway, 1, "\"tool_choice\":\"required\"");
    try expectBodyContains(&gateway, 1, "call_terminal_while_look_required");
    try expectBodyContains(&gateway, 1, "Only look can be called while attached images are pending.");
    try expectBodyNotContains(&gateway, 3, "\"tool_choice\":\"required\"");
    try expectBodyContains(&gateway, 2, "\"type\":\"image_url\"");
    try expectBodyContains(&gateway, 4, "ordinary read contents");

    try std.testing.expectEqual(@as(usize, 2), pre_tool.calls);
    try std.testing.expectEqualStrings(
        "{\"image_ids\":[1],\"focus\":\"inspect\"}",
        pre_tool.seen_arguments.items[0],
    );
    try std.testing.expectEqualStrings(
        "{\"path\":\"after-vision.txt\"}",
        pre_tool.seen_arguments.items[1],
    );
    try std.testing.expectEqual(@as(usize, 2), hooks.permission_names.items.len);
    try std.testing.expectEqualStrings("look", hooks.permission_names.items[0]);
    try std.testing.expectEqualStrings("read_file", hooks.permission_names.items[1]);
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_call_ids.items.len);
    try std.testing.expectEqualStrings("call_required_look", hooks.executed_call_ids.items[0]);
    try std.testing.expectEqualStrings("call_read_after_vision", hooks.executed_call_ids.items[1]);
    try expectNoLifecycleForCall(
        hooks.lifecycle_events.items,
        "call_terminal_while_look_required",
    );
    try std.testing.expectEqual(@as(usize, 1), hooks.rejected_names.items.len);
    try std.testing.expectEqualStrings("shell", hooks.rejected_names.items[0]);
    try std.testing.expectEqual(@as(usize, 1), vision_runtime.execution_count);
    var persisted_arguments: ?[]const u8 = null;
    for (hooks.history_turns.items) |turn| {
        const assistant = switch (turn) {
            .assistant => |value| value,
            else => continue,
        };
        for (assistant.execution.tool_steps) |step| {
            for (step.tool_calls) |call| {
                if (std.mem.eql(u8, call.id, "call_terminal_while_look_required")) {
                    persisted_arguments = call.arguments_json;
                }
            }
        }
    }
    try std.testing.expectEqualStrings(
        wrapped_terminal_arguments,
        persisted_arguments orelse return error.TestExpectedEqual,
    );
    try std.testing.expectEqualStrings("Final after ordinary read", hooks.finish_assistant_text.?);
}

test "required look mixed response executes look and rejects non-look sibling" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const mixed_calls = [_]ToolCall{
        toolCall(
            "call_mixed_vision",
            "look",
            "{\"image_ids\":[1],\"focus\":\"inspect\"}",
        ),
        toolCall(
            "call_mixed_read_blocked",
            "read_file",
            "{\"path\":\"must-not-read-mixed.txt\"}",
        ),
    };
    const ordinary_calls = [_]ToolCall{toolCall(
        "call_mixed_read_after",
        "read_file",
        "{\"path\":\"after-mixed-vision.txt\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &mixed_calls, .streamed_tool_starts = &mixed_calls },
        .{
            .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"mixed evidence\",\"visible_text\":[],\"details\":[]}]}",
        },
        .{ .tool_calls = &ordinary_calls },
        .{ .content = "Final mixed answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = vision_and_read_file_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    var executor = VisionAndReadExecutor{ .vision = vision_runtime.delegate() };
    hooks.execute_delegate = executor.delegate();
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var pre_tool = test_support.PreToolUseTestHandler{
        .alloc = alloc,
        .action = .continue_,
    };
    defer pre_tool.deinit();
    const lifecycle_view = try test_support.registerPreToolUseTestHandler(
        &lifecycle_runtime,
        &pre_tool,
    );
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.permission_mode = .auto;

    const config = fixture.config();
    try test_support.runFakePromptWithLifecycle(
        &gateway,
        &hooks,
        config,
        job,
        test_support.testLifecycleContext(lifecycle_view, alloc, config.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"tool_choice\":\"required\"");
    try expectBodyContains(&gateway, 2, "mixed evidence");
    try expectBodyContains(&gateway, 2, "Only look can be called while attached images are pending.");
    try expectBodyNotContains(&gateway, 2, "\"tool_choice\":\"required\"");
    try expectBodyContains(&gateway, 3, "ordinary read contents");
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_call_ids.items.len);
    try std.testing.expectEqualStrings("call_mixed_vision", hooks.executed_call_ids.items[0]);
    try std.testing.expectEqualStrings("call_mixed_read_after", hooks.executed_call_ids.items[1]);
    try expectNoLifecycleForCall(hooks.lifecycle_events.items, "call_mixed_read_blocked");
    try std.testing.expectEqual(@as(usize, 2), pre_tool.calls);
    try std.testing.expectEqual(@as(usize, 1), hooks.rejected_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.rejected_names.items[0]);
    try std.testing.expectEqual(@as(usize, 1), vision_runtime.execution_count);
    try std.testing.expectEqualStrings("Final mixed answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt batches twenty text-only images through look as 8 8 4" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images: [20]types.ImageAttachment = undefined;
    var initialized_images: usize = 0;
    defer freeImageSlice(alloc, images[0..initialized_images]);
    var image_ids: [20]usize = undefined;
    for (&images, &image_ids, 0..) |*image, *image_id, index| {
        const id = index + 1;
        image.* = try testCapturedImage(alloc, &tmp, image_path, id);
        initialized_images += 1;
        image_id.* = id;
    }
    const arguments = try visionArgumentsForIds(alloc, &image_ids);
    defer alloc.free(arguments);
    const first_batch = try visionProviderResultForIds(alloc, image_ids[0..8]);
    defer alloc.free(first_batch);
    const second_batch = try visionProviderResultForIds(alloc, image_ids[8..16]);
    defer alloc.free(second_batch);
    const third_batch = try visionProviderResultForIds(alloc, image_ids[16..20]);
    defer alloc.free(third_batch);
    const calls = [_]ToolCall{toolCall("call_vision_twenty", "look", arguments)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = first_batch },
        .{ .content = second_batch },
        .{ .content = third_batch },
        .{ .content = "Final twenty-image answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Inspect all attached images.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 8), countNeedle(gateway.request_bodies.items[1], "\"type\":\"image_url\""));
    try std.testing.expectEqual(@as(usize, 8), countNeedle(gateway.request_bodies.items[2], "\"type\":\"image_url\""));
    try std.testing.expectEqual(@as(usize, 4), countNeedle(gateway.request_bodies.items[3], "\"type\":\"image_url\""));
    try expectBodyContains(&gateway, 0, "[Image #1]");
    try expectBodyContains(&gateway, 0, "[Image #20]");
    try expectBodyNotContains(&gateway, 0, image_path);
    try expectBodyContains(&gateway, 4, "image 20");
    try expectBodyNotContains(&gateway, 4, image_path);
}

test "processQueuedPrompt keeps corrupt twenty-image members inside their original batches" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const corrupt_indexes = [_]usize{ 0, 8, 16 };
    const expected_counts = [_][3]usize{
        .{ 7, 8, 4 },
        .{ 8, 7, 4 },
        .{ 8, 8, 3 },
    };

    for (corrupt_indexes, expected_counts) |corrupt_index, expected| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const image_path = try writeTestImagePath(alloc, &tmp);
        defer alloc.free(image_path);
        var images: [20]types.ImageAttachment = undefined;
        var initialized_images: usize = 0;
        defer freeImageSlice(alloc, images[0..initialized_images]);
        var image_ids: [20]usize = undefined;
        for (&images, &image_ids, 0..) |*image, *image_id, index| {
            const id = index + 1;
            image.* = try testCapturedImage(alloc, &tmp, image_path, id);
            initialized_images += 1;
            image_id.* = id;
        }
        {
            var corrupt = try std.Io.Dir.createFileAbsolute(
                std.testing.io,
                images[corrupt_index].snapshot_path.?,
                .{ .truncate = true },
            );
            defer corrupt.close(std.testing.io);
            try corrupt.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\ncorrupt");
        }

        const arguments = try visionArgumentsForIds(alloc, &image_ids);
        defer alloc.free(arguments);
        var first_ids: [8]usize = undefined;
        var first_len: usize = 0;
        var second_ids: [8]usize = undefined;
        var second_len: usize = 0;
        var third_ids: [4]usize = undefined;
        var third_len: usize = 0;
        for (image_ids, 0..) |image_id, index| {
            if (index == corrupt_index) continue;
            if (index < 8) {
                first_ids[first_len] = image_id;
                first_len += 1;
            } else if (index < 16) {
                second_ids[second_len] = image_id;
                second_len += 1;
            } else {
                third_ids[third_len] = image_id;
                third_len += 1;
            }
        }
        const first_batch = try visionProviderResultForIds(alloc, first_ids[0..first_len]);
        defer alloc.free(first_batch);
        const second_batch = try visionProviderResultForIds(alloc, second_ids[0..second_len]);
        defer alloc.free(second_batch);
        const third_batch = try visionProviderResultForIds(alloc, third_ids[0..third_len]);
        defer alloc.free(third_batch);
        const calls = [_]ToolCall{toolCall("call_vision_twenty_partial", "look", arguments)};
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &calls },
            .{ .content = first_batch },
            .{ .content = second_batch },
            .{ .content = third_batch },
            .{ .content = "Final partial twenty-image answer" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
        defer hooks.deinit();
        var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
        defer vision_runtime.deinit();
        hooks.execute_delegate = vision_runtime.delegate();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast("zai/glm-5.2");
        job.images = &images;
        job.authorized_image_catalog = &images;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
        try std.testing.expectEqual(expected[0], countNeedle(gateway.request_bodies.items[1], "\"type\":\"image_url\""));
        try std.testing.expectEqual(expected[1], countNeedle(gateway.request_bodies.items[2], "\"type\":\"image_url\""));
        try std.testing.expectEqual(expected[2], countNeedle(gateway.request_bodies.items[3], "\"type\":\"image_url\""));
        var invalid_marker: [32]u8 = undefined;
        const marker = try std.fmt.bufPrint(
            &invalid_marker,
            "image_id={d}",
            .{corrupt_index + 1},
        );
        try expectBodyNotContains(&gateway, 1 + corrupt_index / 8, marker);
        try expectBodyContainsInOrder(
            &gateway,
            4,
            &.{ "image_id", "image_unavailable", "image 20" },
        );
        try expectBodyNotContains(&gateway, 4, "\"tool_choice\":\"required\"");
        try std.testing.expectEqualStrings(
            "Final partial twenty-image answer",
            hooks.finish_assistant_text.?,
        );
    }
}

test "processQueuedPrompt filters a missing image without discarding its healthy sibling" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images: [2]types.ImageAttachment = undefined;
    var initialized_images: usize = 0;
    defer freeImageSlice(alloc, images[0..initialized_images]);
    var image_ids: [2]usize = undefined;
    for (&images, &image_ids, 0..) |*image, *image_id, index| {
        image.* = try testCapturedImage(alloc, &tmp, image_path, index + 1);
        initialized_images += 1;
        image_id.* = index + 1;
    }
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, images[0].snapshot_path.?);
    const arguments = try visionArgumentsForIds(alloc, &image_ids);
    defer alloc.free(arguments);
    const provider = try visionProviderResultForIds(alloc, image_ids[1..]);
    defer alloc.free(provider);
    const calls = [_]ToolCall{toolCall("call_vision_missing", "look", arguments)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = provider },
        .{ .content = "Final missing-image answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(gateway.request_bodies.items[1], "\"type\":\"image_url\""));
    try expectBodyContainsInOrder(
        &gateway,
        2,
        &.{ "image_id", "image_unavailable", "image 2" },
    );
    try expectBodyNotContains(&gateway, 2, "\"tool_choice\":\"required\"");
    try std.testing.expectEqualStrings("Final missing-image answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt skips an entirely invalid local look batch" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images: [2]types.ImageAttachment = undefined;
    var initialized_images: usize = 0;
    defer freeImageSlice(alloc, images[0..initialized_images]);
    var image_ids: [2]usize = undefined;
    for (&images, &image_ids, 0..) |*image, *image_id, index| {
        image.* = try testCapturedImage(alloc, &tmp, image_path, index + 1);
        initialized_images += 1;
        image_id.* = index + 1;
        try std.Io.Dir.deleteFileAbsolute(std.testing.io, image.snapshot_path.?);
    }
    const arguments = try visionArgumentsForIds(alloc, &image_ids);
    defer alloc.free(arguments);
    const calls = [_]ToolCall{toolCall("call_vision_invalid_batch", "look", arguments)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Final invalid-batch answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[1]);
    try std.testing.expectEqual(@as(usize, 2), countNeedle(gateway.request_bodies.items[1], "image_unavailable"));
    try expectBodyNotContains(&gateway, 1, "\"tool_choice\":\"required\"");
    try std.testing.expectEqualStrings("Final invalid-batch answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt preserves local failures when the filtered provider batch fails" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images = [_]types.ImageAttachment{
        try testCapturedImage(alloc, &tmp, image_path, 1),
        try testCapturedImage(alloc, &tmp, image_path, 2),
    };
    defer freeImageSlice(alloc, &images);
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, images[0].snapshot_path.?);
    const calls = [_]ToolCall{toolCall(
        "call_vision_filtered_outage",
        "look",
        "{\"image_ids\":[1,2],\"focus\":\"inspect\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .status = .service_unavailable },
        .{ .content = "Final filtered-outage answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    hooks.enable_interactive_notices = true;
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 1), countNeedle(gateway.request_bodies.items[1], "\"type\":\"image_url\""));
    try expectBodyContainsInOrder(
        &gateway,
        2,
        &.{ "image_unavailable", "look_unavailable" },
    );
    try std.testing.expectEqual(@as(usize, 0), hooks.interactive_notices.items.len);
    try expectBodyNotContains(&gateway, 2, "\"tool_choice\":\"required\"");
    try std.testing.expectEqualStrings("Final filtered-outage answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt advertises historical look access without requiring it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 7);
    defer types.freeImageAttachment(alloc, image);
    var catalog = [_]types.ImageAttachment{image};
    const completions = [_]FakeCompletion{.{ .content = "Historical answer" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Use prior image context if useful.");
    job.authorized_image_catalog = &catalog;

    try runFakePrompt(&gateway, &hooks, config, job);

    // Historical images do not require a Vision call.
    try expectBodyContains(&gateway, 0, "\"tools\":");
    try expectBodyNotContains(&gateway, 0, "\"tool_choice\":\"none\"");
    try std.testing.expectEqual(types.ToolChoice.auto, gateway.request_controls.items[0].tool_choice);
    try expectBodyContains(&gateway, 0, "[Image #7]");
    try expectBodyNotContains(&gateway, 0, "\"type\":\"image_url\"");
    try expectBodyNotContains(&gateway, 0, image_path);
}

test "processQueuedPrompt restores default tool choice after the look gate" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall("call_vision", "look", "{\"image_ids\":[1],\"focus\":\"inspect\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{
            .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"REIRIN logo\",\"visible_text\":[],\"details\":[]}]}",
        },
        .{ .content = "Final selected-model answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.fast_mode = true;
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("vision-model", gateway.request_models.items[1]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[2]);
    try expectBodyContains(&gateway, 0, "\"tool_choice\":\"required\"");
    try expectBodyContains(&gateway, 2, "\"tools\":");
    try expectBodyNotContains(&gateway, 2, "\"tool_choice\":\"none\"");
    try expectBodyContains(&gateway, 2, "REIRIN logo");
    try expectBodyNotContains(&gateway, 0, image_path);
    try expectBodyNotContains(&gateway, 2, image_path);
    try std.testing.expectEqualStrings("Final selected-model answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt keeps unauthorized look calls gated" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};
    const unauthorized_calls = [_]ToolCall{toolCall(
        "call_vision_unauthorized",
        "look",
        "{\"image_ids\":[2],\"focus\":\"inspect\"}",
    )};
    const valid_calls = [_]ToolCall{toolCall(
        "call_vision_valid",
        "look",
        "{\"image_ids\":[1],\"focus\":\"inspect\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &unauthorized_calls },
        .{ .tool_calls = &valid_calls },
        .{
            .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"valid\",\"visible_text\":[],\"details\":[]}]}",
        },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"tool_choice\":\"required\"");
    try expectBodyContains(&gateway, 1, "\"tool_choice\":\"required\"");
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[1]);
    try std.testing.expectEqualStrings("vision-model", gateway.request_models.items[2]);
    try expectBodyContains(&gateway, 3, "valid");
}

test "processQueuedPrompt rereads historical authorized image through optional look" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const history_image = try testCapturedImage(alloc, &tmp, image_path, 7);
    defer types.freeImageAttachment(alloc, history_image);
    var history_images = [_]types.ImageAttachment{history_image};
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{
            .text = @constCast("Previous image prompt."),
            .images = &history_images,
        },
        .assistant = @constCast("Previous answer."),
    } }};

    const calls = [_]ToolCall{toolCall("call_vision_history", "look", "{\"image_ids\":[7],\"focus\":\"reread historical text\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{
            .content = "{\"images\":[{\"image_id\":7,\"status\":\"ok\",\"summary\":\"historical REIRIN logo\",\"visible_text\":[\"HISTORICAL REIRIN LOGO\"],\"details\":[]}]}",
        },
        .{ .content = "Final selected-model answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.fast_mode = true;
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Use the prior image and read a file.");
    job.history = history[0..];
    job.authorized_image_catalog = &history_images;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("vision-model", gateway.request_models.items[1]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[2]);
    try expectBodyContains(&gateway, 0, "\"name\":\"look\"");
    try expectBodyContains(&gateway, 0, "[Image #7]");
    try expectBodyContains(&gateway, 2, "HISTORICAL REIRIN LOGO");
    try expectBodyNotContains(&gateway, 0, "\"type\":\"image_url\"");
    try expectBodyNotContains(&gateway, 0, image_path);
    try expectBodyNotContains(&gateway, 2, image_path);
    try std.testing.expectEqualStrings("Final selected-model answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt keeps required look gate cancellation neutral" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const completions = [_]FakeCompletion{.{
        .cancel_before_output = true,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.fast_mode = true;
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try expectBodyContains(&gateway, 0, "\"tool_choice\":\"required\"");
    try expectBodyNotContains(&gateway, 0, image_path);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt reports exact look outage tip and permits normal recovery" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall("call_vision_outage", "look", "{\"image_ids\":[1],\"focus\":\"inspect\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .status = .bad_gateway, .err_body = "vision unavailable" },
        .{ .content = "I could not inspect the image." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    hooks.enable_interactive_notices = true;
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.fast_mode = true;
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", hooks.capability_queries.items[0]);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("vision-model", gateway.request_models.items[1]);
    try std.testing.expectEqual(@as(usize, 1), hooks.interactive_notices.items.len);
    const outage_body = try hooks.interactive_notices.items[0].body.render(alloc, hooks.locale);
    defer alloc.free(outage_body);
    try std.testing.expectEqualStrings(
        "Tip: This model doesn’t support OCR, and the image tool is unavailable right now. Try switching to a vision-capable model.",
        outage_body,
    );
    try expectBodyContains(&gateway, 2, "None of the requested images were read");
    try expectBodyNotContains(&gateway, 2, image_path);
    try expectBodyNotContains(&gateway, 2, "\"tool_choice\":\"required\"");
    try std.testing.expectEqualStrings(
        "I could not inspect the image.",
        hooks.finish_assistant_text.?,
    );
}

test "processQueuedPrompt classifies empty successful look provider response as invalid" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall("call_vision_empty", "look", "{\"image_ids\":[1],\"focus\":\"inspect\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "{\"images\":[]}" },
        .{ .content = "{\"images\":[]}" },
        .{ .content = "I handled the invalid look result." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    hooks.enable_interactive_notices = true;
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.fast_mode = true;
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 4), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 2), countLookProviderCalls(&gateway));
    try std.testing.expectEqual(@as(usize, 0), hooks.interactive_notices.items.len);
    try expectBodyContains(&gateway, 3, "provider_response_invalid");
    try expectBodyNotContains(&gateway, 3, "look is unavailable right now");
    try expectBodyNotContains(&gateway, 3, "None of the requested images were read");
    try expectBodyNotContains(&gateway, 3, image_path);
    try expectBodyNotContains(&gateway, 3, "\"tool_choice\":\"required\"");
    try std.testing.expectEqualStrings(
        "I handled the invalid look result.",
        hooks.finish_assistant_text.?,
    );
}

test "processQueuedPrompt recovers from look capacity failure with a narrower request" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images = [_]types.ImageAttachment{
        try testCapturedImage(alloc, &tmp, image_path, 1),
        try testCapturedImage(alloc, &tmp, image_path, 2),
    };
    defer freeImageSlice(alloc, &images);

    const broad_calls = [_]ToolCall{toolCall(
        "call_vision_broad",
        "look",
        "{\"image_ids\":[1,2],\"focus\":\"inspect the broad scene\"}",
    )};
    const narrow_calls = [_]ToolCall{toolCall(
        "call_vision_narrow",
        "look",
        "{\"image_ids\":[1],\"focus\":\"read only the status label\"}",
    )};
    const oversized = try oversizedLookProviderResult(alloc, 70 * 1024);
    defer alloc.free(oversized);
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &broad_calls },
        .{ .content = oversized },
        .{ .tool_calls = &narrow_calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"narrow validated evidence\",\"visible_text\":[\"READY\"],\"details\":[]}] }" },
        .{ .content = "The later validated evidence shows READY." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 5), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 2), countLookProviderCalls(&gateway));
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("vision-model", gateway.request_models.items[1]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[2]);
    try std.testing.expectEqualStrings("vision-model", gateway.request_models.items[3]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[4]);
    try std.testing.expectEqual(@as(usize, 2), countNeedle(gateway.request_bodies.items[1], "\"type\":\"image_url\""));
    try std.testing.expectEqual(@as(usize, 1), countNeedle(gateway.request_bodies.items[3], "\"type\":\"image_url\""));
    try expectBodyContains(&gateway, 2, "output_limit_exceeded");
    try expectBodyContains(&gateway, 2, "narrower focus or fewer images");
    try expectBodyNotContains(&gateway, 2, "a" ** 1024);
    try expectBodyContains(&gateway, 4, "narrow validated evidence");
    try expectBodyContains(&gateway, 4, "READY");
    try expectBodyNotContains(&gateway, 4, "a" ** 1024);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, execution.tool_steps[0].tool_results[0].status);
    try std.testing.expect(std.mem.find(u8, execution.tool_steps[0].tool_results[0].output, "output_limit_exceeded") != null);
    try std.testing.expectEqual(types.PersistedToolStatus.success, execution.tool_steps[1].tool_results[0].status);
    try std.testing.expect(std.mem.find(u8, execution.tool_steps[1].tool_results[0].output, "narrow validated evidence") != null);
    try std.testing.expectEqualStrings("The later validated evidence shows READY.", hooks.finish_assistant_text.?);
}

test "vision rejects an unauthorized later batch before sending any authorized images" {
    const alloc = std.testing.allocator;
    // Valid metadata with no snapshot deliberately proves authorization precedes
    // both snapshot reads and the first provider batch.
    var catalog: [8]types.ImageAttachment = undefined;
    for (&catalog, 0..) |*image, index| {
        image.* = .{
            .id = index + 1,
            .path = @constCast("private.png"),
            .media_type = @constCast("image/png"),
        };
    }
    var script = LookProviderScript{ .responses = &.{} };
    const result = try runScriptedVision(
        alloc,
        &script,
        &catalog,
        "{\"image_ids\":[1,2,3,4,5,6,7,8,9],\"focus\":\"inspect\"}",
        64 * 1024,
    );
    defer alloc.free(result.model_output);
    try std.testing.expectEqual(@as(usize, 0), script.calls);
    try std.testing.expectEqual(runtime_tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expect(std.mem.find(u8, result.model_output, "UnauthorizedImageId") != null);
    try std.testing.expect(std.mem.find(u8, result.model_output, "private.png") == null);
}

const scripted_vision_args = "{\"image_ids\":[1],\"focus\":\"inspect\"}";
const scripted_vision_ok =
    "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"retried evidence\"," ++
    "\"visible_text\":[],\"details\":[]}]}";

fn scriptedVisionCatalog(
    alloc: Allocator,
    tmp: *std.testing.TmpDir,
    image_path: []const u8,
) !types.ImageAttachment {
    return testCapturedImage(alloc, tmp, image_path, 1);
}

test "vision retries invalid evidence once without retrying valid evidence" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};
    const cases = [_]struct { first: []const u8, calls: usize }{
        .{ .first = scripted_vision_ok, .calls = 1 },
        .{ .first = "not json at all", .calls = 2 },
        .{
            .first = "{\"images\":[{\"image_id\":2,\"status\":\"ok\",\"summary\":\"other image\",\"visible_text\":[],\"details\":[]}]}",
            .calls = 2,
        },
    };
    for (cases) |case| {
        const responses = [_]LookProviderScript.Response{
            .{ .content = case.first },
            .{ .content = scripted_vision_ok },
        };
        var script = LookProviderScript{ .responses = &responses };
        const result = try runScriptedVision(alloc, &script, &catalog, scripted_vision_args, 64 * 1024);
        defer alloc.free(result.model_output);

        try std.testing.expectEqual(case.calls, script.calls);
        try std.testing.expectEqual(runtime_tool_contracts.ToolExecutionStatus.success, result.status);
        try std.testing.expect(std.mem.find(u8, result.model_output, "retried evidence") != null);
        try std.testing.expect(std.mem.find(u8, result.model_output, "provider_response_invalid") == null);
        try std.testing.expect(std.mem.find(u8, result.model_output, "other image") == null);
        try std.testing.expect(result.status_detail == null);
        try std.testing.expect(result.system_notice == null);
        try std.testing.expect(result.interactive_notice == null);
    }
}

test "vision retries a malformed provider response at most once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};

    const responses = [_]LookProviderScript.Response{
        .{ .content = "not json at all" },
        .{ .content = "still not json" },
    };
    var script = LookProviderScript{ .responses = &responses };
    const result = try runScriptedVision(alloc, &script, &catalog, scripted_vision_args, 64 * 1024);
    defer alloc.free(result.model_output);

    try std.testing.expectEqual(@as(usize, 2), script.calls);
    try std.testing.expectEqual(runtime_tool_contracts.ToolExecutionStatus.failure, result.status);
    try std.testing.expect(std.mem.find(u8, result.model_output, "provider_response_invalid") != null);
    try std.testing.expect(std.mem.find(u8, result.model_output, "Try a later explicit look call") != null);
    try std.testing.expectEqualStrings("provider response stayed invalid after one retry", result.status_detail.?);
    try std.testing.expect(result.system_notice == null);
    try std.testing.expect(result.interactive_notice == null);
}

test "vision does not retry a per-image failure, a provider outage, or an over-limit response" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};

    const oversized = try oversizedLookProviderResult(alloc, 4096);
    defer alloc.free(oversized);
    const Kind = enum { per_image_failure, outage, over_limit };
    const cases = [_]struct { kind: Kind, first: LookProviderScript.Response, budget: usize }{
        .{
            .kind = .per_image_failure,
            .first = .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"failed\",\"error\":\"look_unavailable\"}]}" },
            .budget = 64 * 1024,
        },
        .{ .kind = .outage, .first = .{ .http_status = .bad_gateway }, .budget = 64 * 1024 },
        .{ .kind = .over_limit, .first = .{ .content = oversized }, .budget = 1024 },
    };
    for (cases) |case| {
        const responses = [_]LookProviderScript.Response{
            case.first,
            .{ .content = scripted_vision_ok },
        };
        var script = LookProviderScript{ .responses = &responses };
        const result = try runScriptedVision(alloc, &script, &catalog, scripted_vision_args, case.budget);
        defer alloc.free(result.model_output);

        try std.testing.expectEqual(@as(usize, 1), script.calls);
        try std.testing.expect(std.mem.find(u8, result.model_output, "retried evidence") == null);
        try std.testing.expectEqual(runtime_tool_contracts.ToolExecutionStatus.failure, result.status);
        const code = switch (case.kind) {
            .per_image_failure, .outage => "look_unavailable",
            .over_limit => "output_limit_exceeded",
        };
        try std.testing.expect(std.mem.find(u8, result.model_output, code) != null);
        if (case.kind == .outage) try std.testing.expect(result.system_notice != null);
    }
}

test "vision propagates cancellation raised on either provider attempt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};

    const first_attempt = [_]LookProviderScript.Response{
        .cancel,
        .{ .content = scripted_vision_ok },
    };
    var first_script = LookProviderScript{ .responses = &first_attempt };
    try std.testing.expectError(error.Cancelled, runScriptedVision(
        alloc,
        &first_script,
        &catalog,
        scripted_vision_args,
        64 * 1024,
    ));
    try std.testing.expectEqual(@as(usize, 1), first_script.calls);

    const retry_attempt = [_]LookProviderScript.Response{
        .{ .content = "not json at all" },
        .cancel,
    };
    var retry_script = LookProviderScript{ .responses = &retry_attempt };
    try std.testing.expectError(error.Cancelled, runScriptedVision(
        alloc,
        &retry_script,
        &catalog,
        scripted_vision_args,
        64 * 1024,
    ));
    try std.testing.expectEqual(@as(usize, 2), retry_script.calls);
}

test "vision surfaces allocation failure on either provider attempt" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try scriptedVisionCatalog(alloc, &tmp, image_path);
    defer types.freeImageAttachment(alloc, image);
    const catalog = [_]types.ImageAttachment{image};
    const responses = [_]LookProviderScript.Response{
        .{ .content = "not json at all" },
        .{ .content = scripted_vision_ok },
    };

    var counting = std.testing.FailingAllocator.init(alloc, .{});
    {
        var script = LookProviderScript{ .responses = &responses };
        const result = try runScriptedVision(
            counting.allocator(),
            &script,
            &catalog,
            scripted_vision_args,
            64 * 1024,
        );
        counting.allocator().free(result.model_output);
        try std.testing.expectEqual(@as(usize, 2), script.calls);
    }

    var fail_index: usize = 0;
    while (fail_index < counting.alloc_index) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = fail_index });
        var script = LookProviderScript{ .responses = &responses };
        if (runScriptedVision(
            failing.allocator(),
            &script,
            &catalog,
            scripted_vision_args,
            64 * 1024,
        )) |result| {
            failing.allocator().free(result.model_output);
            return error.TestExpectedAllocationFailureToPropagate;
        } else |_| {}
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "processQueuedPrompt keeps one look permission decision across an internal retry" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall("call_vision_retry", "look", scripted_vision_args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "not json at all" },
        .{ .content = scripted_vision_ok },
        .{ .content = "The image shows retried evidence." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    hooks.enable_interactive_notices = true;
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.fast_mode = true;
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.permission_mode = .ask;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), countLookProviderCalls(&gateway));
    try std.testing.expectEqual(@as(usize, 1), hooks.permission_index);
    try std.testing.expectEqual(@as(usize, 1), vision_runtime.execution_count);
    try std.testing.expectEqual(@as(usize, 1), vision_runtime.result_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.interactive_notices.items.len);
    try expectBodyContains(&gateway, 3, "retried evidence");
    try expectBodyNotContains(&gateway, 3, "provider_response_invalid");
    try expectBodyNotContains(&gateway, 3, image_path);
    try std.testing.expectEqualStrings(
        "The image shows retried evidence.",
        hooks.finish_assistant_text.?,
    );
}

test "processQueuedPrompt retries only the invalid batch of twenty images" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    var images: [20]types.ImageAttachment = undefined;
    var initialized_images: usize = 0;
    defer freeImageSlice(alloc, images[0..initialized_images]);
    var image_ids: [20]usize = undefined;
    for (&images, &image_ids, 0..) |*image, *image_id, index| {
        const id = index + 1;
        image.* = try testCapturedImage(alloc, &tmp, image_path, id);
        initialized_images += 1;
        image_id.* = id;
    }
    const arguments = try visionArgumentsForIds(alloc, &image_ids);
    defer alloc.free(arguments);
    const first_batch = try visionProviderResultForIds(alloc, image_ids[0..8]);
    defer alloc.free(first_batch);
    const second_batch = try visionProviderResultForIds(alloc, image_ids[8..16]);
    defer alloc.free(second_batch);
    const third_batch = try visionProviderResultForIds(alloc, image_ids[16..20]);
    defer alloc.free(third_batch);
    const calls = [_]ToolCall{toolCall("call_vision_batch_retry", "look", arguments)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = first_batch },
        .{ .content = "not json at all" },
        .{ .content = second_batch },
        .{ .content = third_batch },
        .{ .content = "Final twenty-image answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Inspect all attached images.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 6), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 4), countLookProviderCalls(&gateway));
    try std.testing.expectEqual(@as(usize, 8), countNeedle(gateway.request_bodies.items[1], "\"type\":\"image_url\""));
    try std.testing.expectEqual(@as(usize, 8), countNeedle(gateway.request_bodies.items[2], "\"type\":\"image_url\""));
    try std.testing.expectEqual(@as(usize, 8), countNeedle(gateway.request_bodies.items[3], "\"type\":\"image_url\""));
    try std.testing.expectEqual(@as(usize, 4), countNeedle(gateway.request_bodies.items[4], "\"type\":\"image_url\""));
    try std.testing.expectEqual(
        @as(usize, 20),
        countNeedle(gateway.request_bodies.items[5], "\\\"image_id\\\""),
    );
    try expectBodyContainsInOrder(&gateway, 5, &.{ "image 1", "image 9", "image 20" });
    try expectBodyNotContains(&gateway, 5, "provider_response_invalid");
    try expectBodyNotContains(&gateway, 5, image_path);
}

test "processQueuedPrompt rejects images for a non-native model without a vision fallback" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "gpt-5.6-sol",
        .capabilities = .{ .image_input_support = .non_native },
    }};
    var gateway = FakeGateway.init(alloc, &.{});
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.provider = test_support.fakeProviderId();
    job.model = @constCast("gpt-5.6-sol");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;

    var config = fixture.config();
    config.provider_capabilities = .{};
    try std.testing.expectError(
        error.SubscriptionNativeImageUnavailable,
        runFakePrompt(&gateway, &hooks, config, job),
    );
    try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
}

test "processQueuedPrompt routes images natively only when vision and file input are both supported" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        label: []const u8,
        supports_vision: bool,
        supports_file_input: bool,
        expect_native: bool,
    }{
        .{ .label = "vision-file", .supports_vision = true, .supports_file_input = true, .expect_native = true },
        .{ .label = "vision-no-file", .supports_vision = true, .supports_file_input = false, .expect_native = false },
        .{ .label = "file-no-vision", .supports_vision = false, .supports_file_input = true, .expect_native = false },
        .{ .label = "neither", .supports_vision = false, .supports_file_input = false, .expect_native = false },
    };

    for (cases) |entry| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const image_path = try writeTestImagePath(alloc, &tmp);
        defer alloc.free(image_path);
        const image = try testCapturedImage(alloc, &tmp, image_path, 1);
        defer types.freeImageAttachment(alloc, image);
        var images = [_]types.ImageAttachment{image};
        const model = try std.fmt.allocPrint(alloc, "test/{s}", .{entry.label});
        defer alloc.free(model);
        const capability_overrides = [_]ModelCapabilityOverride{.{
            .model = model,
            .capabilities = .{
                .image_input_support = if (entry.expect_native) .native else .non_native,
                .supports_vision = entry.supports_vision,
                .supports_file_input = entry.supports_file_input,
            },
        }};
        const vision_calls = [_]ToolCall{toolCall(
            "call_route_vision",
            "look",
            "{\"image_ids\":[1],\"focus\":\"inspect\"}",
        )};
        const native_completions = [_]FakeCompletion{.{ .content = "Native route answer" }};
        const text_completions = [_]FakeCompletion{
            .{ .tool_calls = &vision_calls },
            .{
                .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"text route evidence\",\"visible_text\":[],\"details\":[]}]}",
            },
            .{ .content = "Text route answer" },
        };
        const completions = if (entry.expect_native)
            native_completions[0..]
        else
            text_completions[0..];
        var gateway = FakeGateway.init(alloc, completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.capability_overrides = &capability_overrides;
        hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
        defer hooks.deinit();
        var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
        defer vision_runtime.deinit();
        hooks.execute_delegate = vision_runtime.delegate();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = model;
        job.prompt = @constCast("Describe the attached image.");
        job.images = &images;
        job.authorized_image_catalog = &images;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
        try std.testing.expectEqualStrings(model, hooks.capability_queries.items[0]);
        if (entry.expect_native) {
            try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
            try expectBodyContains(&gateway, 0, "\"type\":\"image_url\"");
            try expectBodyContains(&gateway, 0, "iVBORw0KGgpmaXh0dXJlIGltYWdlIGJ5dGVz");
            try expectBodyNotContains(&gateway, 0, "\"name\":\"look\"");
            try std.testing.expectEqualStrings("Native route answer", hooks.finish_assistant_text.?);
        } else {
            try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
            try expectBodyContains(&gateway, 0, "\"name\":\"look\"");
            try expectBodyNotContains(&gateway, 0, "\"type\":\"image_url\"");
            try expectBodyContains(&gateway, 0, "[Image #1]");
            try expectBodyContains(&gateway, 1, "\"type\":\"image_url\"");
            try expectBodyContains(&gateway, 1, "iVBORw0KGgpmaXh0dXJlIGltYWdlIGJ5dGVz");
            try expectBodyContains(&gateway, 2, "text route evidence");
            try std.testing.expectEqualStrings(model, gateway.request_models.items[0]);
            try std.testing.expectEqualStrings("vision-model", gateway.request_models.items[1]);
            try std.testing.expectEqualStrings(model, gateway.request_models.items[2]);
            try std.testing.expectEqualStrings("Text route answer", hooks.finish_assistant_text.?);
        }
        for (gateway.request_bodies.items) |body| {
            try std.testing.expect(std.mem.find(u8, body, image_path) == null);
        }
    }
}

test "processQueuedPrompt rejects unadvertised native-route look calls before permission or execution" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const image_path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(image_path);
    const image = try testCapturedImage(alloc, &tmp, image_path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};

    const calls = [_]ToolCall{toolCall(
        "call_native_vision",
        "look",
        "{\"image_ids\":[1],\"focus\":\"inspect\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Recovered after unavailable look" },
        .{ .content = "Pre-fix provider continuation" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "native/test-vision",
        .capabilities = .{
            .image_input_support = .native,
            .supports_vision = true,
            .supports_file_input = true,
        },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("native/test-vision");
    job.prompt = @constCast("Describe the attached image.");
    job.images = &images;
    job.authorized_image_catalog = &images;
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("native/test-vision", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("native/test-vision", gateway.request_models.items[1]);
    try expectBodyContains(&gateway, 0, "\"type\":\"image_url\"");
    try expectBodyNotContains(&gateway, 0, "\"name\":\"look\"");
    try expectBodyNotContains(&gateway, 1, image_path);
    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.lifecycle_events.items.len);
    try std.testing.expectEqual(@as(usize, 0), vision_runtime.execution_count);
    try std.testing.expectEqual(@as(usize, 0), vision_runtime.result_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.rejected_names.items.len);
    try std.testing.expectEqualStrings("look", hooks.rejected_names.items[0]);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.interactive_notices.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const results = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, results[0].status);
    try std.testing.expectEqualStrings("look", results[0].tool_name);
    try std.testing.expect(std.mem.find(u8, results[0].output, "look is unavailable for this request.") != null);
    try expectBodyContains(&gateway, 1, "look is unavailable for this request.");
    try std.testing.expectEqualStrings("Recovered after unavailable look", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt routes a user-supplied image path through look" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "photo.png",
        .data = "\x89PNG\r\n\x1a\nimage bytes",
    });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "photo.png");
    defer alloc.free(source_path);

    const calls = [_]ToolCall{toolCall(
        "call_path_vision",
        "look",
        "{\"paths\":[\"photo.png\"],\"focus\":\"read the image\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{
            .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"path evidence\",\"visible_text\":[],\"details\":[]}]}",
        },
        .{ .content = "Final path answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{
        .alloc = alloc,
        .workspace_root = workspace,
    };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Inspect photo.png.");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"name\":\"look\"");
    try expectBodyContains(&gateway, 0, "\"paths\":{\"type\":\"array\"");
    try expectBodyNotContains(&gateway, 0, "\"type\":\"image_url\"");
    try expectBodyContains(&gateway, 1, "\"type\":\"image_url\"");
    try expectBodyNotContains(&gateway, 1, source_path);
    try expectBodyContains(&gateway, 2, "path evidence");
    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqualStrings("look", hooks.permission_names.items[0]);
    try std.testing.expectEqual(@as(usize, 1), vision_runtime.execution_count);
    try std.testing.expectEqualStrings("Final path answer", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt traces selected live controls without request payloads" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.fs.path.join(alloc, &.{ root, "provider-options-telemetry.jsonl" });
    defer alloc.free(trace_path);

    var telemetry_capture: test_support.TelemetryCapture = undefined;
    telemetry_capture.install(trace_path, "gateway");
    defer telemetry_capture.deinit();

    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("max")};
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "openai/gpt-5.6-sol",
        .capabilities = model_capabilities.resolveCapabilities("openai/gpt-5.6-sol", .{
            .reasoning_efforts = .fromSlice(&efforts),
            .supports_fast_mode = true,
        }),
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.fast_mode = true;
    config.effort = types.ReasoningEffort.literal("max");
    var job = fixture.job();
    job.model = @constCast("openai/gpt-5.6-sol");

    try runFakePrompt(&gateway, &hooks, config, job);

    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "\"event\":\"provider_options\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, "model=openai/gpt-5.6-sol") != null);
    try std.testing.expect(std.mem.find(u8, trace, "fast_mode=true") != null);
    try std.testing.expect(std.mem.find(u8, trace, "effort=max") != null);
    try std.testing.expect(std.mem.find(u8, trace, "reasoning=selected") != null);
    try std.testing.expect(std.mem.find(u8, trace, "fast=selected") != null);
    try std.testing.expect(std.mem.find(u8, trace, "\"reasoning\"") == null);
    try std.testing.expect(std.mem.find(u8, trace, "api-key") == null);
    try std.testing.expect(std.mem.find(u8, trace, "user prompt") == null);
}

test "processQueuedPrompt parents root and child provider requests through turn and step spans" {
    const Observer = struct {
        var context: ?otel.Context = null;

        fn observe(request: agent_stream_provider.ModelRequest) !void {
            try std.testing.expect(context == null);
            try std.testing.expect(!std.mem.allEqual(u8, &request.trace_ctx.trace_id, 0));
            try std.testing.expect(!std.mem.allEqual(u8, &request.trace_ctx.span_id, 0));
            try std.testing.expect(request.trace_ctx.turn_id != 0);
            try std.testing.expect(request.trace_ctx.step_id != 0);
            context = request.trace_ctx;
        }
    };
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |child| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try test_env.dirJoinPath(alloc, tmp.dir, "parenting-telemetry.jsonl");
        defer alloc.free(path);
        var telemetry_capture: test_support.TelemetryCapture = undefined;
        telemetry_capture.install(path, "agent,gateway");
        defer telemetry_capture.deinit();

        var invocation: ?otel.Span = if (child)
            otel.startSpan("invoke_agent child", otel.rootContext(31), .internal)
        else
            null;
        defer if (invocation) |*span| span.end();
        const parent = if (invocation) |*span| span.context() else otel.Context{};
        Observer.context = null;
        const completions = [_]FakeCompletion{.{ .content = "Done" }};
        var gateway = FakeGateway.init(alloc, &completions);
        gateway.observe_request = Observer.observe;
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.origin = if (child) .subagent else .root;
        config.subagent_id = if (child) 17 else 0;
        config.telemetry_ctx = parent;
        var job = fixture.job();
        job.turn_id = if (child) 42 else 41;
        try runFakePrompt(&gateway, &hooks, config, job);
        const observed = Observer.context orelse return error.TestExpectedProviderRequest;
        try std.testing.expectEqual(job.turn_id, observed.turn_id);
        if (child) try std.testing.expectEqual(parent.trace_id, observed.trace_id);

        const records = try readTraceFile(alloc, path, 65536);
        defer alloc.free(records);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var turn: ?std.json.ObjectMap = null;
        var step: ?std.json.ObjectMap = null;
        var chat: ?std.json.ObjectMap = null;
        var lines = std.mem.splitScalar(u8, records, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), line, .{});
            const record = value.object;
            if (!std.mem.eql(u8, record.get("type").?.string, "span")) continue;
            const name = record.get("name").?.string;
            const slot = if (std.mem.eql(u8, name, "reirin.turn")) &turn else if (std.mem.eql(u8, name, "reirin.step")) &step else if (std.mem.startsWith(u8, name, "chat ")) &chat else continue;
            try std.testing.expect(slot.* == null);
            slot.* = record;
        }
        const turn_record = turn orelse return error.TestExpectedTurnSpan;
        const step_record = step orelse return error.TestExpectedStepSpan;
        const chat_record = chat orelse return error.TestExpectedChatSpan;
        const observed_trace = std.fmt.bytesToHex(observed.trace_id, .lower);
        const observed_span = std.fmt.bytesToHex(observed.span_id, .lower);
        try std.testing.expectEqualStrings(&observed_trace, turn_record.get("trace_id").?.string);
        try std.testing.expectEqualStrings(&observed_trace, step_record.get("trace_id").?.string);
        try std.testing.expectEqualStrings(&observed_trace, chat_record.get("trace_id").?.string);
        try std.testing.expectEqualStrings(&observed_span, chat_record.get("span_id").?.string);
        try std.testing.expectEqualStrings(turn_record.get("span_id").?.string, step_record.get("parent_span_id").?.string);
        try std.testing.expectEqualStrings(step_record.get("span_id").?.string, chat_record.get("parent_span_id").?.string);
        if (child) {
            const parent_span = std.fmt.bytesToHex(parent.span_id, .lower);
            try std.testing.expectEqualStrings(&parent_span, turn_record.get("parent_span_id").?.string);
        } else {
            try std.testing.expect(turn_record.get("parent_span_id").? == .null);
        }
        const attrs = turn_record.get("attrs").?.object;
        try std.testing.expectEqualStrings(if (child) "subagent" else "root", attrs.get("reirin.turn.kind").?.string);
        try std.testing.expectEqual(@as(i64, 1), attrs.get("reirin.steps").?.integer);
    }
}

test "processQueuedPrompt uses one available capability snapshot for compaction and output" {
    const alloc = std.testing.allocator;
    const old_marker = "OLD_HISTORY_MUST_BE_PROJECTED_OUT";
    const old_user = try alloc.alloc(u8, 48_000);
    defer alloc.free(old_user);
    @memset(old_user, 'u');
    @memcpy(old_user[0..old_marker.len], old_marker);
    const old_assistant = try alloc.alloc(u8, 48_000);
    defer alloc.free(old_assistant);
    @memset(old_assistant, 'a');
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = old_user },
            .assistant = old_assistant,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("NEW_HISTORY_USER") },
            .assistant = @constCast("NEW_HISTORY_ASSISTANT"),
        } },
    };
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = "anthropic/claude-opus-4.6",
        .capabilities = model_capabilities.resolveCapabilities(
            "anthropic/claude-opus-4.6",
            .{ .context_window = 32_000, .max_output_tokens = 16_000 },
        ),
    }};
    const completions = [_]FakeCompletion{
        .{ .content = "Continue from the compacted history. NEW_HISTORY_USER received NEW_HISTORY_ASSISTANT." },
        .{ .content = "The earlier assistant work is summarized." },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &available_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 0), hooks.capability_queries.items.len);
    // The two older messages exceed the model's normal 16k input allowance.
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, old_marker);
    for (0..2) |index| {
        try expectBodyNotContains(&gateway, index, "NEW_HISTORY_USER");
        try expectBodyNotContains(&gateway, index, "NEW_HISTORY_ASSISTANT");
        try expectBodyNotContains(&gateway, index, "\"max_tokens\"");
    }
    try expectBodyContains(&gateway, 2, "context_handoff");
    try expectBodyNotContains(&gateway, 2, old_marker);
    try expectBodyContains(&gateway, 2, "NEW_HISTORY_USER");
    try expectBodyContains(&gateway, 2, "NEW_HISTORY_ASSISTANT");
    try expectBodyNotContains(&gateway, 2, "\"max_tokens\"");
}

test "processQueuedPrompt compacts with the selected working model" {
    const alloc = std.testing.allocator;
    const old_user = try alloc.alloc(u8, 48_000);
    defer alloc.free(old_user);
    @memset(old_user, 'u');
    const old_assistant = try alloc.alloc(u8, 48_000);
    defer alloc.free(old_assistant);
    @memset(old_assistant, 'a');
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = old_user },
            .assistant = old_assistant,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("recent user") },
            .assistant = @constCast("recent assistant"),
        } },
    };
    const cases = [_]struct {
        provider: model_provider.ProviderId,
        credential_source: types.CredentialSource,
        working_model: []const u8,
    }{
        .{
            .provider = model_provider.ProviderId.boundForTest("remote"),
            .credential_source = .configured,
            .working_model = "gpt-5.6-sol",
        },
        .{
            .provider = model_provider.ProviderId.boundForTest("other"),
            .credential_source = .configured,
            .working_model = "grok-4.6",
        },
        .{
            .provider = test_support.fakeProviderId(),
            .credential_source = .configured,
            .working_model = "zai/glm-5.2",
        },
        .{
            .provider = test_support.fakeProviderId(),
            .credential_source = .configured,
            .working_model = "moonshotai/kimi-k3",
        },
    };
    for (cases) |case| {
        const available_overrides = [_]ModelCapabilityOverride{.{
            .model = case.working_model,
            .capabilities = .{ .context_window = 32_000, .max_output_tokens = 16_000 },
        }};
        const completions = [_]FakeCompletion{
            .{ .content = "The earlier user request is preserved." },
            .{ .content = "The earlier assistant work is summarized." },
            .{ .content = "Done" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.available_capability_overrides = &available_overrides;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.provider = case.provider;
        job.credential_source = case.credential_source;
        job.model = @constCast(case.working_model);
        job.history = &history;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
        for (gateway.request_models.items) |model| try std.testing.expectEqualStrings(case.working_model, model);
        try std.testing.expectEqualStrings("Done", hooks.finish_assistant_text.?);
    }
}

test "turns and compaction succeed on endpoints that reject output token caps" {
    const alloc = std.testing.allocator;
    const old_user = try alloc.alloc(u8, 48_000);
    defer alloc.free(old_user);
    @memset(old_user, 'u');
    const old_assistant = try alloc.alloc(u8, 48_000);
    defer alloc.free(old_assistant);
    @memset(old_assistant, 'a');
    var history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = old_user }, .assistant = old_assistant } },
        .{ .assistant = .{ .user = .{ .text = @constCast("recent user") }, .assistant = @constCast("recent assistant") } },
    };
    // A declared output limit used to become a request cap on every call.
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = "provider/model",
        .capabilities = .{ .context_window = 32_000, .max_output_tokens = 16_000 },
    }};
    const completions = [_]FakeCompletion{
        .{ .content = "The earlier user request is preserved." },
        .{ .content = "The earlier assistant work is summarized." },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    gateway.reject_output_cap = true;
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &available_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast("provider/model");
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    // Two compaction summaries, then the main turn on the compacted history.
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 2, "context_handoff");
    try std.testing.expectEqualStrings("Done", hooks.finish_assistant_text.?);
}

test "processQueuedPrompt semantically compacts history at eighty percent and continues" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    const first_calls = [_]ToolCall{toolCall(
        "auto_compact_1",
        "read_file",
        "{\"path\":\"first.txt\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .content = "Finish after the verified read and return the result." },
        .{ .tool_calls = &first_calls },
        .{ .content = "Automatic compaction complete." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const model = "provider/automatic-compaction";
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 45_000 },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &available_overrides;
    defer hooks.deinit();
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "AUTO_RESULT_SENTINEL" } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    config.host_instructions = "AUTO_COMPACTION_HOST_INSTRUCTIONS";
    config.skill_catalog = .{ .skills = &.{.{
        .name = "auto-compaction-workflow",
        .description = "Keep the selected workflow available during compaction.",
        .path = "/skills/auto-compaction-workflow",
        .source = .global_reirin,
    }} };
    var job = fixture.job();
    job.model = @constCast(model);
    var restored_calls = [_]ToolCall{toolCall(
        "auto_restored_1",
        "read_file",
        "{\"path\":\"restored.txt\"}",
    )};
    var restored_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("auto_restored_1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("AUTO_RESTORED_AVAILABLE_BYTES"),
        .output_bytes = 100,
        .stored_output_bytes = 29,
        .truncated = true,
    }};
    var restored_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = &restored_calls,
        .tool_results = &restored_results,
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("AUTO_HISTORY_USER_SENTINEL") },
            .assistant = @constCast("AUTO_HISTORY_ASSISTANT_SENTINEL\n" ++ ("h" ** 150_000)),
            .execution = .{ .tool_steps = &restored_steps },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("AUTO_RECENT_USER") },
            .assistant = @constCast("AUTO_RECENT_ASSISTANT"),
        } },
    };
    job.history = &history;
    job.unversioned_history_count = history.len;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    try std.testing.expect(hooks.history_turns.items[1] == .assistant);
    try std.testing.expect(std.mem.find(
        u8,
        hooks.history_turns.items[0].compacted_summary.summary,
        "Finish after the verified read",
    ) != null);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "AUTO_HISTORY_ASSISTANT_SENTINEL");
    try expectChatToolExchange(&gateway, 0, "auto_restored_1", "read_file");
    try expectBodyContains(&gateway, 0, "AUTO_RESTORED_AVAILABLE_BYTES");
    try expectToolsWithheld(&gateway, 0);
    try expectBodyContains(&gateway, 0, "HOST COMPACTION DIRECTIVE");
    try expectBodyContains(&gateway, 1, "context_handoff");
    try std.testing.expect((try prompt_context.measureProviderRequest(alloc, gateway.request_bodies.items[1], .{
        .model = model,
        .messages = &.{},
        .tool_choice = .none,
        .provider_options = .{},
    })).estimated_input_tokens <= 4_500);
    try expectBodyContains(&gateway, 1, "AUTO_COMPACTION_HOST_INSTRUCTIONS");
    try expectBodyContains(&gateway, 1, "auto-compaction-workflow");
    try expectBodyContains(&gateway, 1, "available_skills");
    try expectBodyNotContains(&gateway, 1, "AUTO_HISTORY_ASSISTANT_SENTINEL");
    try expectBodyContains(&gateway, 2, "AUTO_RESULT_SENTINEL");
    try expectBodyContains(&gateway, 2, "AUTO_COMPACTION_HOST_INSTRUCTIONS");
    try expectBodyContains(&gateway, 2, "auto-compaction-workflow");
    try std.testing.expectEqual(
        @as(usize, 1),
        hooks.successful_effect_count.load(.seq_cst),
    );
}

test "processQueuedPrompt delivers steering queued during in-turn compaction with the rebuilt request" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    const first_calls = [_]ToolCall{toolCall(
        "compact_steer_1",
        "read_file",
        "{\"path\":\"first.txt\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .content = "Finish after the verified read and return the result." },
        .{ .tool_calls = &first_calls },
        .{ .content = "Steered answer after compaction." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const model = "provider/compaction-steering";
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 45_000 },
    }};
    const steering = [_][]const u8{"STEER_DURING_COMPACT_SENTINEL"};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &available_overrides;
    // Step-top boundary is take 1; the post-compaction boundary is take 2.
    hooks.steering_messages = &steering;
    hooks.steering_take_at = 2;
    defer hooks.deinit();
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "COMPACT_STEER_RESULT" } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    config.host_instructions = "COMPACT_STEER_HOST_INSTRUCTIONS";
    config.skill_catalog = .{ .skills = &.{.{
        .name = "compact-steer-workflow",
        .description = "Keep the selected workflow available during compaction.",
        .path = "/skills/compact-steer-workflow",
        .source = .global_reirin,
    }} };
    var job = fixture.job();
    job.model = @constCast(model);
    var restored_calls = [_]ToolCall{toolCall(
        "compact_steer_restored_1",
        "read_file",
        "{\"path\":\"restored.txt\"}",
    )};
    var restored_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("compact_steer_restored_1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("COMPACT_STEER_RESTORED_BYTES"),
        .output_bytes = 100,
        .stored_output_bytes = 26,
        .truncated = true,
    }};
    var restored_steps = [_]types.ToolExecutionStep{.{
        .tool_calls = &restored_calls,
        .tool_results = &restored_results,
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("COMPACT_STEER_HISTORY_USER") },
            .assistant = @constCast("COMPACT_STEER_HISTORY_ASSISTANT\n" ++ ("h" ** 150_000)),
            .execution = .{ .tool_steps = &restored_steps },
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("COMPACT_STEER_RECENT_USER") },
            .assistant = @constCast("COMPACT_STEER_RECENT_ASSISTANT"),
        } },
    };
    job.history = &history;
    job.unversioned_history_count = history.len;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectToolsWithheld(&gateway, 0);
    try expectBodyContains(&gateway, 0, "HOST COMPACTION DIRECTIVE");
    // The first post-compaction request already carries the steering guidance.
    // (Before the boundary fix it only appeared in the reply after it.)
    try expectBodyContainsInOrder(&gateway, 1, &.{ "context_handoff", "user_steering", "STEER_DURING_COMPACT_SENTINEL" });
    try expectBodyContains(&gateway, 2, "COMPACT_STEER_RESULT");
    try std.testing.expectEqualStrings("Steered answer after compaction.", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    try std.testing.expect(hooks.history_turns.items[1] == .assistant);
}

test "automatic compaction preserves consumed input identity after overlay arena reuse" {
    try test_tier.requireSlow();
    const worker_runtime = @import("../../worker_runtime.zig");
    const session_event = @import("../../../session/session_event.zig");
    const session_log = @import("../../../session/session_log.zig");
    const Input = struct {
        const identity = "draft-compaction-origin-7";
        hooks: FakeAgentRuntimeDeps,
        overlay: std.heap.ArenaAllocator,
        writer: *session_log.ConversationWriter,
        commit: runtime_deps.ContextCompactionCommitEffect,
        follow_up: bool,
        model_boundaries: usize = 0,
        delivered: bool = false,
        recycled: bool = false,
        validated: bool = false,
        input_id: ?[]u8 = null,
        turns: [1]types.UserTurn = undefined,

        fn take(raw: *anyopaque, _: Allocator, _: u64, kind: worker_runtime.SteeringBoundaryKind) !worker_runtime.SteeringBoundaryResult {
            const hooks: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
            const self: *@This() = @fieldParentPtr("hooks", hooks);
            if (kind == .cancelled) return .interrupt;
            if (kind == .model) self.model_boundaries += 1;
            if (self.delivered) {
                if (!self.recycled and kind == .model) {
                    // Recycle the input boundary's scratch storage before the
                    // next request and compaction. Reuse, not freed bytes that
                    // might happen to remain intact, makes a borrowed ID fail.
                    const previous = self.input_id.?;
                    _ = self.overlay.reset(.retain_capacity);
                    const replacement = try self.overlay.allocator().alloc(u8, identity.len);
                    try std.testing.expectEqual(@intFromPtr(previous.ptr), @intFromPtr(replacement.ptr));
                    @memset(replacement, 0xff);
                    self.recycled = true;
                }
                return .none;
            }
            if (self.follow_up) {
                if (kind != .finalizing) return .none;
            } else if (kind != .model or self.model_boundaries != 2) return .none;
            self.input_id = try self.overlay.allocator().dupe(u8, identity);
            self.turns[0] = .{ .text = @constCast("COMPACTION_EXACT_USER_UPDATE"), .presentation_id = self.input_id.? };
            self.delivered = true;
            return if (self.follow_up) .{ .follow_up = &self.turns } else .{ .continue_turn = &self.turns };
        }

        fn commitCompaction(raw: *anyopaque, summary: types.CompactedSummaryHistoryTurn, active_prefix: ?types.AssistantHistoryTurn, retained_from: ?types.ContextHistoryCut) !void {
            const hooks: *FakeAgentRuntimeDeps = @ptrCast(@alignCast(raw));
            const self: *@This() = @fieldParentPtr("hooks", hooks);
            if (!self.recycled) return error.CompactionPublishedBeforeInputArenaReuse;
            const prefix = active_prefix orelse return error.TestExpectedCompactionPrefix;
            var events: std.ArrayList(session_event.ConversationEvent) = .empty;
            defer events.deinit(hooks.alloc);
            try session_event.appendHistoryTurnConversationEvents(hooks.alloc, &events, .{ .assistant = prefix });
            try std.testing.expect(events.pop().? == .turn_completed);
            var results_before_input: usize = 0;
            var inputs: usize = 0;
            for (events.items) |event| {
                // Exercise the real strict conversation writer, including the
                // steering identity check which rejected the compaction batch.
                _ = try self.writer.append(hooks.alloc, 1, event);
                if (event == .tool_result) results_before_input += 1;
                if (event == .steering and event.steering.presentation_id != null) {
                    try std.testing.expectEqualStrings(identity, event.steering.presentation_id.?);
                    try std.testing.expectEqualStrings("COMPACTION_EXACT_USER_UPDATE", event.steering.text);
                    try std.testing.expectEqual(@as(usize, if (self.follow_up) 0 else 1), results_before_input);
                    inputs += 1;
                }
            }
            try std.testing.expectEqual(@as(usize, 1), inputs);
            _ = try self.writer.append(hooks.alloc, 1, .{ .context_checkpoint = .{
                .covers_through_seq = self.writer.last_seq,
                .summary = summary.summary,
            } });
            self.validated = true;
            try self.commit.commit(raw, summary, active_prefix, retained_from);
        }
    };
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |follow_up| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(result_dir);
        const file = try tmp.dir.createFile(std.testing.io, "events.jsonl", .{ .read = true });
        var writer = try session_log.ConversationWriter.init(alloc, file);
        defer writer.deinit();
        var gateway = FakeGateway.init(alloc, &.{
            if (follow_up) .{ .content = "First reply before the follow-up." } else .{ .tool_calls = &.{toolCall("before-input", "read_file", "{\"path\":\"first.txt\"}")} },
            .{ .tool_calls = &.{toolCall("after-input", "read_file", "{\"path\":\"large.txt\"}")} },
            .{ .content = "The reads are complete. Preserve the user's exact update." },
            .{ .content = "COMPACTION_IDENTITY_FINISHED" },
        });
        defer gateway.deinit();
        var input = Input{
            .hooks = FakeAgentRuntimeDeps.init(alloc),
            .overlay = std.heap.ArenaAllocator.init(alloc),
            .writer = &writer,
            .commit = undefined,
            .follow_up = follow_up,
        };
        defer input.hooks.deinit();
        defer input.overlay.deinit();
        const model = "provider/compaction-input-identity";
        // Assistant-first handoff framing alone costs ~320 tokens, so the
        // window's usable/10 handoff target must exceed it.
        const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 6_000 } }};
        input.hooks.available_capability_overrides = &overrides;
        // Keep the result below the 16KiB stored-result preview threshold:
        // the model must actually receive enough inline text to compact.
        // Whitespace-separated words keep the request between the 80% high
        // water and the usable window, so compaction summarizes the prefix.
        input.hooks.exec_plans = if (follow_up)
            &.{.{ .result = .{ .model_output = "x " ** 5_000 } }}
        else
            &.{ .{ .result = .{ .model_output = "First read completed." } }, .{ .result = .{ .model_output = "x " ** 5_000 } } };
        var deps = input.hooks.deps();
        input.commit = deps.commit_context_compaction.?;
        deps.take_steering_boundary = Input.take;
        deps.commit_context_compaction = .{ .commit = Input.commitCompaction };
        deps.agent_stream_provider = gateway.provider();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.tool_result_dir = result_dir;
        var job = fixture.job();
        job.model = @constCast(model);
        job.turn_id = 7;
        job.root_turn_id = 7;
        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, test_support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, config.workspace_root), config, job);
        if (!input.validated) return error.CompactionDidNotPublishConsumedInput;
        try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, 2, "HOST COMPACTION DIRECTIVE");
        try expectBodyContains(&gateway, 3, "context_handoff");
        try std.testing.expectEqualStrings("COMPACTION_IDENTITY_FINISHED", input.hooks.finish_assistant_text.?);
        try std.testing.expectEqualStrings(Input.identity, input.hooks.compaction_prefixes.items[0].?.assistant.execution.steering[0].presentation_id.?);
    }
}

test "automatic compaction rejects fixed request overhead and escaped summaries that exceed the total target" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        model: []const u8,
        window: usize,
        completions: []const FakeCompletion,
        system_prompt: ?[]const u8,
        history_text: []const u8,
        requests: usize,
    }{
        .{
            .model = "provider/fixed-compaction-overhead",
            .window = 45_000,
            .completions = &.{ .{ .content = "The earlier task is complete." }, .{ .content = "Finished." } },
            .system_prompt = "fixed instruction " ** 10_000,
            .history_text = "history " ** 30_000,
            .requests = 0,
        },
        .{
            .model = "provider/escaped-compaction-summary",
            .window = 45_000,
            .completions = &.{.{ .content = "\"" ** 10_000 }},
            .system_prompt = null,
            .history_text = "history " ** 19_000,
            .requests = 1,
        },
    };
    for (cases) |case| {
        var gateway = FakeGateway.init(alloc, case.completions);
        defer gateway.deinit();
        const overrides = [_]ModelCapabilityOverride{.{
            .model = case.model,
            .capabilities = .{ .context_window = @intCast(case.window) },
        }};
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.available_capability_overrides = &overrides;
        var fixture = PromptFixture{};
        var config = fixture.config();
        if (case.system_prompt) |prompt| config.system_prompt = prompt;
        var job = fixture.job();
        job.model = @constCast(case.model);
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("earlier request") },
            .assistant = @constCast(case.history_text),
        } }};
        job.history = &history;

        try std.testing.expectError(error.ContextCapacityExceeded, runFakePrompt(&gateway, &hooks, config, job));
        try std.testing.expectEqual(case.requests, gateway.request_bodies.items.len);
        for (hooks.history_turns.items) |turn| try std.testing.expect(turn != .compacted_summary);
    }
}

test "automatic compaction shrinks recent history to fit fixed instructions" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "The earlier work is complete. Preserve the recent facts." },
        .{ .content = "Continued after compaction." },
    });
    defer gateway.deinit();
    const model = "fixture/retained-budget";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 128_000, .max_output_tokens = 8_192 } }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.system_prompt = "i" ** 104_000;
    var job = fixture.job();
    job.model = @constCast(model);
    var history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("older") }, .assistant = @constCast("OLD_BUDGET_FACT " ++ ("h" ** 380_000)) } },
        .{ .assistant = .{ .user = .{ .text = @constCast("middle") }, .assistant = @constCast("MIDDLE_BUDGET_FACT " ++ ("m" ** 8_000)) } },
        .{ .assistant = .{ .user = .{ .text = @constCast("recent") }, .assistant = @constCast("RECENT_BUDGET_FACT " ++ ("r" ** 8_000)) } },
    };
    job.history = &history;
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "OLD_BUDGET_FACT");
    try expectBodyContains(&gateway, 0, "MIDDLE_BUDGET_FACT");
    try expectBodyContains(&gateway, 1, "RECENT_BUDGET_FACT");
    try expectBodyNotContains(&gateway, 1, "MIDDLE_BUDGET_FACT");
    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
}

test "compaction remeasures its rebuilt continuation after calibrated preflight" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    var calls: [4][1]ToolCall = undefined;
    var states: [4][]u8 = undefined;
    var initialized: usize = 0;
    defer for (states[0..initialized]) |state| alloc.free(state);
    const ids = [_][]const u8{ "calibration-one", "calibration-two", "calibration-three", "calibration-four" };
    const inputs = [_]u64{ 10, 4_000, 8_000, 15_000 };
    var completions: [6]FakeCompletion = undefined;
    for (ids, 0..) |id, index| {
        calls[index] = .{toolCall(id, "read_file", "{\"path\":\"fixture.txt\"}")};
        states[index] = try std.fmt.allocPrint(alloc, "{{\"reasoning\":\"{s}\",\"_tool_call_ids\":[\"{s}\"]}}", .{ "r" ** 200_000, id });
        initialized += 1;
        completions[index] = .{ .tool_calls = &calls[index], .provider_state_json = states[index], .usage = .{ .input_tokens = inputs[index] } };
    }
    completions[4] = .{ .content = "The fixture reads completed successfully." };
    completions[5] = .{ .content = "Calibrated continuation completed." };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const model = "fixture/calibrated-compaction";
    const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 20_000 } }};
    hooks.available_capability_overrides = &overrides;
    hooks.permission_decisions = &.{ .once, .once, .once, .once };
    hooks.exec_plans = &.{ .{ .result = .{ .model_output = "read one" } }, .{ .result = .{ .model_output = "read two" } }, .{ .result = .{ .model_output = "read three" } }, .{ .result = .{ .model_output = "read four" } } };
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 6), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 5, "context_handoff");
    const raw = try prompt_context.measureProviderRequest(alloc, gateway.request_bodies.items[5], .{ .model = model, .messages = &.{}, .tool_choice = .auto, .provider_options = .{} });
    try std.testing.expect(raw.estimated_input_tokens < 20_000);
    try std.testing.expectEqualStrings("Calibrated continuation completed.", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 4), hooks.successful_effect_count.load(.seq_cst));
}

test "compaction can summarize the newest exchange when fixed context prevents retaining it" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |with_older_history| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(result_dir);
        const calls = [_]ToolCall{toolCall("completed-large-write", "write_file", "{\"path\":\"large.txt\",\"content\":\"" ++ ("x" ** 68_000) ++ "\"}")};
        var gateway = FakeGateway.init(alloc, &.{
            .{ .tool_calls = &calls },
            .{ .content = "The large write completed. Do not repeat it." },
            .{ .content = "Continued with the completed write preserved." },
        });
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        const model = "fixture/fixed-newest-budget";
        const overrides = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 20_000 } }};
        hooks.available_capability_overrides = &overrides;
        hooks.permission_decisions = &.{.once};
        hooks.exec_plans = &.{.{ .result = .{ .model_output = "Write completed." } }};
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.system_prompt = "i" ** 16_000;
        config.tool_result_dir = result_dir;
        var job = fixture.job();
        job.model = @constCast(model);
        var older = [_]HistoryTurn{.{ .assistant = .{ .user = .{ .text = @constCast("older request") }, .assistant = @constCast("older fact") } }};
        if (with_older_history) job.history = &older;
        try runFakePrompt(&gateway, &hooks, config, job);
        try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, 1, "completed-large-write");
        try expectBodyContains(&gateway, 2, "context_handoff");
        try expectBodyNotContains(&gateway, 2, "x" ** 68_000);
        try std.testing.expectEqual(@as(usize, 1), hooks.successful_effect_count.load(.seq_cst));
    }
}

test "processQueuedPrompt compacts and retries one context overflow and stops after a repeated overflow" {
    const alloc = std.testing.allocator;
    const model = "provider/context-overflow-recovery";
    const overflow = FakeCompletion{
        .status = .bad_request,
        .err_body =
        \\{"error":{"message":"AI_APICallError: Your input exceeds the context window of this model."}}
        ,
    };
    for ([_]bool{ false, true }) |repeated| {
        const completions = [_]FakeCompletion{
            overflow,
            .{ .content = "Retain the completed prior turn and continue from it." },
            if (repeated) overflow else .{ .content = "CONTEXT_OVERFLOW_RECOVERED" },
            .{ .content = "MUST_NOT_RUN" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.available_capability_overrides = &.{.{
            .model = model,
            .capabilities = .{ .context_window = 128_000, .max_output_tokens = 16_384 },
        }};
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast(model);
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("CONTEXT_OVERFLOW_PRIOR_USER") },
            .assistant = @constCast("CONTEXT_OVERFLOW_PRIOR_ASSISTANT"),
        } }};
        job.history = &history;

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
        try expectBodyContains(&gateway, 0, "CONTEXT_OVERFLOW_PRIOR_ASSISTANT");
        try expectToolsWithheld(&gateway, 1);
        try expectBodyContains(&gateway, 2, "context_handoff");
        try expectBodyNotContains(&gateway, 2, "CONTEXT_OVERFLOW_PRIOR_ASSISTANT");
        try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
        if (repeated) {
            try std.testing.expectEqual(@as(usize, 3), gateway.index);
            try std.testing.expectEqual(std.http.Status.bad_request, hooks.http_status.?);
            try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
            try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
        } else {
            try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
            try std.testing.expect(hooks.history_turns.items[1] == .assistant);
            try std.testing.expectEqualStrings("CONTEXT_OVERFLOW_RECOVERED", hooks.finish_assistant_text.?);
            try std.testing.expect(hooks.http_status == null);
        }
    }
}

test "image context overflow keeps one recovery and preserves the current image" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try writeTestImagePath(alloc, &tmp);
    defer alloc.free(path);
    const image = try testCapturedImage(alloc, &tmp, path, 1);
    defer types.freeImageAttachment(alloc, image);
    var images = [_]types.ImageAttachment{image};
    const overflow = FakeCompletion{
        .status = .bad_request,
        .err_body = "{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"maximum context length exceeded\"}}",
    };
    for ([_]bool{ false, true }) |repeated| {
        const completions = [_]FakeCompletion{
            overflow,
            .{ .content = "Retain the previous answer." },
            if (repeated) overflow else .{ .content = "IMAGE_OVERFLOW_RECOVERED" },
            .{ .content = "MUST_NOT_RUN" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.available_capability_overrides = &.{.{ .model = "fixture/image", .capabilities = .{
            .context_window = 128_000,
            .max_output_tokens = 16_384,
            .image_input_support = .native,
            .supports_vision = true,
            .supports_file_input = true,
        } }};
        hooks.capability_overrides = hooks.available_capability_overrides;
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast("fixture/image");
        job.images = &images;
        job.authorized_image_catalog = &images;
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("prior request") },
            .assistant = @constCast("prior answer"),
        } }};
        job.history = &history;
        try runFakePrompt(&gateway, &hooks, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 3), gateway.index);
        try expectBodyContains(&gateway, 0, "\"type\":\"image_url\"");
        try expectToolsWithheld(&gateway, 1);
        try expectBodyContains(&gateway, 2, "\"type\":\"image_url\"");
        try expectBodyContains(&gateway, 2, "context_handoff");
        if (repeated) {
            try std.testing.expectEqual(std.http.Status.bad_request, hooks.http_status.?);
            try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
        } else {
            try std.testing.expectEqualStrings("IMAGE_OVERFLOW_RECOVERED", hooks.finish_assistant_text.?);
            try std.testing.expect(hooks.http_status == null);
        }
    }
}

test "retained tool images stay out of the measured text estimate" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    // A payload that dominates the request body makes the text-vs-image
    // pricing gap unambiguous.
    const payload = "AAAA" ** 4096;
    const tool_images = [_]types.ToolImage{.{ .data = @constCast(payload), .mime_type = @constCast("image/png") }};
    const model = "provider/tool-image-measurement";
    const calls = [_]ToolCall{toolCall("call-1", "read_file", "{\"path\":\"a.png\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &.{.{ .model = model, .capabilities = .{
        .context_window = 1_000_000,
        .image_input_support = .native,
        .supports_vision = true,
        .supports_file_input = true,
    } }};
    hooks.capability_overrides = hooks.available_capability_overrides;
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{
        .model_output = "captured image",
        .tool_result_memory = .{ .tool_images = &tool_images },
    } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);
    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    const body = gateway.request_bodies.items[1];
    // Sanity: the real serializer really embedded the payload.
    try std.testing.expect(std.mem.find(u8, body, payload[0..64]) != null);

    const measurement_request = agent_stream_provider.RequestData{
        .model = model,
        .messages = &.{.{ .role = .tool, .content = "captured image", .tool_result_memory = .{ .tool_images = &tool_images } }},
        .tool_choice = .none,
        .provider_options = .{},
    };
    const measured = try prompt_context.measureProviderRequest(alloc, body, measurement_request);
    try std.testing.expect(measured.image_identity != null);

    var raw_estimator = token_estimate.StreamingEstimator{};
    raw_estimator.consume(body);
    const raw_text_tokens: usize = @intCast(@min(raw_estimator.estimate(), std.math.maxInt(usize)));
    // The payload dominates the body, so the image-aware estimate is a small
    // fraction of the raw text estimate.
    try std.testing.expect(measured.estimated_input_tokens * 4 < raw_text_tokens);

    // Without the tool-image signal the same body is priced as pure text: the
    // phantom estimate that drove premature compaction.
    const blind_request = agent_stream_provider.RequestData{ .model = model, .messages = &.{}, .tool_choice = .none, .provider_options = .{} };
    const blind = try prompt_context.measureProviderRequest(alloc, body, blind_request);
    try std.testing.expectEqual(raw_text_tokens, blind.estimated_input_tokens);
}

test "cancelled automatic compaction is retried by the next prompt" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    const model = "provider/cancelled-automatic-compaction";
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 45_000 },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &available_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("CANCELLED_AUTO_HISTORY_USER") },
            .assistant = @constCast("CANCELLED_AUTO_HISTORY_ASSISTANT\n" ++ ("h" ** 150_000)),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("CANCELLED_AUTO_RECENT_USER") },
            .assistant = @constCast("CANCELLED_AUTO_RECENT_ASSISTANT"),
        } },
    };
    var cancelled_job = fixture.job();
    cancelled_job.model = @constCast(model);
    cancelled_job.history = &history;
    const cancelled_completions = [_]FakeCompletion{.{
        .cancel_before_output = true,
    }};
    var cancelled_gateway = FakeGateway.init(alloc, &cancelled_completions);
    defer cancelled_gateway.deinit();

    try runFakePrompt(&cancelled_gateway, &hooks, config, cancelled_job);

    try std.testing.expectEqual(@as(usize, 1), cancelled_gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    var compacted_count: usize = 0;
    for (hooks.history_turns.items) |turn| {
        if (turn == .compacted_summary) compacted_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), compacted_count);

    fixture.cancel_flag.store(false, .seq_cst);
    var follow_up_history = [_]HistoryTurn{
        history[0],
        history[1],
        hooks.history_turns.items[0],
    };
    var follow_up_job = fixture.job();
    follow_up_job.prompt = @constCast("Continue after cancelled automatic compaction.");
    follow_up_job.model = @constCast(model);
    follow_up_job.history = &follow_up_history;
    const follow_up_completions = [_]FakeCompletion{
        .{ .content = "Preserve the prior work and continue from the follow-up." },
        .{ .content = "AUTOMATIC_COMPACTION_FOLLOW_UP_OK" },
    };
    var follow_up_gateway = FakeGateway.init(alloc, &follow_up_completions);
    defer follow_up_gateway.deinit();

    try runFakePrompt(&follow_up_gateway, &hooks, config, follow_up_job);

    try std.testing.expectEqual(@as(usize, 2), follow_up_gateway.request_bodies.items.len);
    try expectBodyContains(&follow_up_gateway, 0, "CANCELLED_AUTO_HISTORY_ASSISTANT");
    try expectToolsWithheld(&follow_up_gateway, 0);
    try expectBodyContains(&follow_up_gateway, 1, "context_handoff");
    try expectBodyNotContains(&follow_up_gateway, 1, "CANCELLED_AUTO_HISTORY_ASSISTANT");
    compacted_count = 0;
    for (hooks.history_turns.items) |turn| {
        if (turn == .compacted_summary) compacted_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), compacted_count);
    try std.testing.expectEqualStrings("AUTOMATIC_COMPACTION_FOLLOW_UP_OK", hooks.finish_assistant_text.?);
}

test "retained context automatic compaction archives oversized parallel results intact" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const old_text = "OLDER_HISTORY_SENTINEL " ++ ("o" ** 52_000);
    const result_a = "RECENT_EXACT_A\n" ++ ("a" ** 13_000);
    const result_b = "RECENT_EXACT_B\n" ++ ("b" ** 13_000);
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("previous work") },
        .assistant = @constCast(old_text),
    } }};
    const calls = [_]ToolCall{
        toolCall("retained-a", "read_file", "{\"path\":\"a.txt\"}"),
        toolCall("retained-b", "read_file", "{\"path\":\"b.txt\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &calls },
        .{ .content = "Earlier work established the project facts." },
        .{ .content = "Continued from the observed results." },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const model = "provider/retained-context";
    const old_tokens = prompt_context.estimateCompactionSourceTokens(&.{.{ .role = .assistant, .content = old_text }});
    const recent_tokens = prompt_context.estimateCompactionSourceTokens(&.{ .{ .role = .tool, .content = result_a }, .{ .role = .tool, .content = result_b } });
    const context_window = (old_tokens + recent_tokens / 2) * 5 / 4;
    const capabilities = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = @intCast(context_window) } }};
    hooks.available_capability_overrides = &capabilities;
    hooks.permission_decisions = &.{ .once, .once };
    hooks.exec_plans = &.{ .{ .result = .{ .model_output = result_a } }, .{ .result = .{ .model_output = result_b } } };
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);
    job.history = @constCast(&history);
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    const measurement_request = agent_stream_provider.RequestData{ .model = model, .messages = &.{}, .tool_choice = .none, .provider_options = .{} };
    try std.testing.expect((try prompt_context.measureProviderRequest(alloc, gateway.request_bodies.items[0], measurement_request)).estimated_input_tokens < context_window * 4 / 5);
    const continued_tokens = (try prompt_context.measureProviderRequest(alloc, gateway.request_bodies.items[2], measurement_request)).estimated_input_tokens;
    // Oversized exchanges use original backing rather than bypassing the recent budget.
    try std.testing.expect(continued_tokens < context_window / 4);
    try expectBodyContains(&gateway, 1, "OLDER_HISTORY_SENTINEL");
    try expectBodyContains(&gateway, 1, "RECENT_EXACT_A");
    try expectBodyContains(&gateway, 1, "RECENT_EXACT_B");
    try expectChatToolExchange(&gateway, 1, "retained-a", "read_file");
    try expectChatToolExchange(&gateway, 1, "retained-b", "read_file");
    try expectBodyContains(&gateway, 1, "HOST COMPACTION DIRECTIVE");
    try expectBodyContains(&gateway, 2, "context_handoff");
    try expectBodyContains(&gateway, 2, "Original source archives:");
    try expectBodyNotContains(&gateway, 2, "a" ** 13_000);
    try expectBodyNotContains(&gateway, 2, "b" ** 13_000);
    try expectBodyNotContains(&gateway, 2, "OLDER_HISTORY_SENTINEL");
    try std.testing.expectEqual(@as(usize, 2), hooks.successful_effect_count.load(.seq_cst));
    const completed = hooks.history_turns.items[hooks.history_turns.items.len - 1].assistant;
    try std.testing.expectEqual(@as(usize, 0), completed.execution.tool_steps.len);
    const saved = hooks.compaction_prefixes.items[0].?.assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), saved.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 2), saved.tool_steps[0].tool_results.len);
    try std.testing.expectEqualStrings(result_a, saved.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqualStrings(result_b, saved.tool_steps[0].tool_results[1].output);
    for (gateway.request_models.items) |requested_model| try std.testing.expectEqualStrings(model, requested_model);
}

test "retained context compaction preserves recovered historical replay" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const old_text = "OLDER_HISTORY_SENTINEL " ++ ("o" ** 52_000);
    const recent_result = "RECENT_RECOVERED_RESULT\n" ++ ("r" ** 1_000);
    const model = "provider/retained-recovery";
    const state = "{\"reasoning\":\"retained_reasoning\",\"_tool_call_ids\":[\"old_read\"]}";
    var calls = [_]ToolCall{toolCall("old_read", "read_file", "{\"path\":\"a.txt\"}")};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("old_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast(recent_result),
        .output_bytes = recent_result.len,
        .stored_output_bytes = recent_result.len,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast(""),
        .tool_calls = &calls,
        .tool_results = &results,
        .provider_replay = .{ .source = .{ .provider = test_support.fakeProviderId(), .model = model }, .parts_json = state },
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("earlier work") }, .assistant = @constCast(old_text) } },
        .{ .assistant = .{ .user = .{ .text = @constCast("recent work") }, .assistant = @constCast(""), .execution = .{ .tool_steps = &steps } } },
    };
    const old_tokens = prompt_context.estimateCompactionSourceTokens(&.{.{ .role = .assistant, .content = old_text }});
    const recent_tokens = prompt_context.estimateCompactionSourceTokens(&.{.{ .role = .tool, .content = recent_result }});
    const capabilities = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = @intCast((old_tokens + recent_tokens / 2) * 5 / 4) } }};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "Earlier work established the project facts." },
        .{ .content = "The saved read result remains available." },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &capabilities;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);
    job.history = &history;
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try expectBodyContains(&gateway, 0, "OLDER_HISTORY_SENTINEL");
    try expectBodyContains(&gateway, 1, "context_handoff");
    try expectBodyContains(&gateway, 1, "RECENT_RECOVERED_RESULT");
    try expectBodyContains(&gateway, 1, "retained_reasoning");
    try expectBodyNotContains(&gateway, 1, "_tool_call_ids");
    try expectBodyNotContains(&gateway, 1, "OLDER_HISTORY_SENTINEL");
    try std.testing.expectEqualStrings(state, steps[0].provider_replay.?.parts_json);
}

test "compaction summarizes an oversized only recent exchange without repeating it" {
    const alloc = std.testing.allocator;
    const original_result = "RECENT_ONLY\n" ++ ("r" ** 10_000);
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &.{toolCall("recent-only", "read_file", "{\"path\":\"large.txt\"}")} },
        .{ .content = "The read completed with RECENT_ONLY." },
        .{ .content = "Completed from the observed result." },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const model = "provider/recent-only";
    const capabilities = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 3_000 } }};
    hooks.available_capability_overrides = &capabilities;
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{ .model_output = original_result } }};
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast(model);
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);
    try expectToolsWithheld(&gateway, 1);
    try expectBodyContains(&gateway, 2, "RECENT_ONLY");
    try expectBodyNotContains(&gateway, 2, "r" ** 10_000);
    try expectBodyContains(&gateway, 2, "context_handoff");
    try std.testing.expectEqualStrings("Completed from the observed result.", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.successful_effect_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    try std.testing.expectEqual(@as(usize, 1), hooks.compaction_prefixes.items.len);
    const saved = hooks.compaction_prefixes.items[0].?.assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), saved.tool_steps.len);
    try std.testing.expectEqualStrings(original_result, saved.tool_steps[0].tool_results[0].output);
}

test "automatic compaction summarizes a newest exchange larger than the input window" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const arguments = "{\"path\":\"large.txt\",\"content\":\"" ++ ("x" ** 40_000) ++ "\"}";
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &.{toolCall("oversized-newest", "write_file", arguments)} },
        .{ .content = "The large file was written successfully. Do not repeat the write." },
        .{ .content = "Continued after the large write." },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const model = "provider/oversized-newest";
    const capabilities = [_]ModelCapabilityOverride{.{ .model = model, .capabilities = .{ .context_window = 8_000 } }};
    hooks.available_capability_overrides = &capabilities;
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "Write completed." } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);
    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "<tool name=\\\"write_file\\\" status=\\\"success\\\">");
    try expectBodyContains(&gateway, 1, "oversized-newest");
    try expectBodyContains(&gateway, 2, "context_handoff");
    try expectBodyNotContains(&gateway, 2, "x" ** 40_000);
    try std.testing.expectEqual(@as(usize, 1), hooks.successful_effect_count.load(.seq_cst));
    try std.testing.expectEqualStrings("Continued after the large write.", hooks.finish_assistant_text.?);
}

test "interruption after automatic compaction retains the recent and new execution" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const first_calls = [_]ToolCall{toolCall("before-checkpoint", "read_file", "{\"path\":\"first.txt\"}")};
    const later_calls = [_]ToolCall{toolCall("after-checkpoint", "read_file", "{\"path\":\"later.txt\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &first_calls },
        .{ .content = "The first read completed." },
        .{ .tool_calls = &later_calls },
        .{ .chunks = &.{"partial after checkpoint"}, .cancel_after_chunks = true },
    });
    defer gateway.deinit();
    const model = "provider/compaction-interruption";
    const overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 28_000 },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.permission_decisions = &.{ .once, .once };
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "x" ** (23 * 1024) } },
        .{ .result = .{ .model_output = "later result" } },
    };
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);

    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("earlier work") },
        .assistant = @constCast("o" ** 80_000),
    } }};
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    const interrupted = hooks.history_turns.items[1].interrupted;
    try std.testing.expectEqual(@as(usize, 1), interrupted.execution.tool_steps.len);
    try std.testing.expectEqualStrings("after-checkpoint", interrupted.execution.tool_steps[0].tool_calls[0].id);
    try std.testing.expectEqualStrings("x" ** (23 * 1024), hooks.compaction_prefixes.items[0].?.assistant.execution.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqual(@as(usize, 2), interrupted.execution.files.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.successful_effect_count.load(.seq_cst));
    try std.testing.expectEqualStrings("before-checkpoint", hooks.compaction_prefixes.items[0].?.assistant.execution.tool_steps[0].tool_calls[0].id);
}

test "context overflow after automatic compaction retries with new execution" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const first_calls = [_]ToolCall{toolCall("before-checkpoint", "read_file", "{\"path\":\"first.txt\"}")};
    const later_calls = [_]ToolCall{toolCall("after-checkpoint", "read_file", "{\"path\":\"later.txt\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &first_calls },
        .{ .content = "The first read completed." },
        .{ .tool_calls = &later_calls },
        .{ .status = .bad_request, .err_body = "{\"error\":{\"message\":\"input exceeds the context window\"}}" },
        .{ .content = "The prior reads both completed." },
        .{ .content = "Recovered after a second compaction." },
    });
    defer gateway.deinit();
    const model = "provider/compaction-interruption";
    const overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 28_000 },
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.available_capability_overrides = &overrides;
    hooks.permission_decisions = &.{ .once, .once };
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "x" ** (23 * 1024) } },
        .{ .result = .{ .model_output = "later result" } },
    };
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var job = fixture.job();
    job.model = @constCast(model);

    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("earlier work") },
        .assistant = @constCast("o" ** 80_000),
    } }};
    job.history = &history;

    try runFakePrompt(&gateway, &hooks, config, job);
    try std.testing.expectEqual(@as(usize, 6), gateway.request_bodies.items.len);
    try std.testing.expectEqualStrings("Recovered after a second compaction.", hooks.finish_assistant_text.?);
    const finished = hooks.history_turns.items[hooks.history_turns.items.len - 1].assistant;
    try std.testing.expectEqual(@as(usize, 0), finished.execution.tool_steps.len);
    try std.testing.expectEqualStrings("after-checkpoint", hooks.compaction_prefixes.items[1].?.assistant.execution.tool_steps[0].tool_calls[0].id);
    try std.testing.expectEqualStrings("later result", hooks.compaction_prefixes.items[1].?.assistant.execution.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqual(@as(usize, 2), finished.execution.files.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.successful_effect_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 2), hooks.compaction_prefixes.items.len);
    try std.testing.expectEqualStrings("before-checkpoint", hooks.compaction_prefixes.items[0].?.assistant.execution.tool_steps[0].tool_calls[0].id);
}

test "compaction preserves an incomplete handle-free result when it cannot fit" {
    const alloc = std.testing.allocator;
    const model = "provider/capacity-failure";
    const available_overrides = [_]ModelCapabilityOverride{.{
        .model = model,
        .capabilities = .{ .context_window = 1_500 },
    }};
    const calls = [_]ToolCall{toolCall(
        "capacity_result_1",
        "read_file",
        "{\"path\":\"capacity.txt\"}",
    )};
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.available_capability_overrides = &available_overrides;
    defer hooks.deinit();
    hooks.permission_decisions = &.{.once};
    hooks.exec_plans = &.{.{ .result = .{
        .model_output = "ineligible result\n" ++ ("x" ** (70 * 1024)),
    } }};
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.model = @constCast(model);

    try std.testing.expectError(
        error.IncompleteCompactionResult,
        runFakePrompt(&gateway, &hooks, fixture.config(), job),
    );
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.successful_effect_count.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), hooks.compaction_prefixes.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finish_terminal_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .assistant);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps[0].tool_results.len);
    const retained = execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqualStrings("capacity_result_1", retained.tool_call_id);
    try std.testing.expect(retained.truncated);
    try std.testing.expect(retained.output_handle == null);
    try std.testing.expect(std.mem.find(u8, retained.output, "ineligible result") != null);
}

test "processQueuedPrompt persists interruption when capability resolution returns cancellation" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "must not run" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var fixture = PromptFixture{};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.cancel_on_capability_resolution = &fixture.cancel_flag;
    defer hooks.deinit();
    var config = fixture.config();
    config.effort = types.ReasoningEffort.literal("high");
    var job = fixture.job();
    job.model = @constCast("provider/new-reasoning-model");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt does not dispatch when cancellation follows capability resolution" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "must not run" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "provider/new-reasoning-model",
        .capabilities = model_capabilities.resolveCapabilities(
            "provider/new-reasoning-model",
            .{ .supports_reasoning = true },
        ),
    }};
    var fixture = PromptFixture{};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    hooks.cancel_after_capability_resolution = &fixture.cancel_flag;
    defer hooks.deinit();
    var config = fixture.config();
    config.effort = types.ReasoningEffort.literal("high");
    var job = fixture.job();
    job.model = @constCast("provider/new-reasoning-model");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt emits submitted prompt token update before streamed output" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"hello"};
    const completions = [_]FakeCompletion{.{
        .chunks = &chunks,
        .content = "hello",
        .usage = .{ .input_tokens = 100, .output_tokens = 5 },
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    const job = fixture.job();
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expect(hooks.token_updates.items.len >= 3);
    var prompt_estimator = token_estimate.StreamingEstimator{};
    prompt_estimator.consume(job.prompt);
    try std.testing.expectEqual(prompt_estimator.estimate(), hooks.token_updates.items[0].input_tokens);
    try std.testing.expectEqual(@as(u64, 0), hooks.token_updates.items[0].output_tokens);
    try std.testing.expect(!hooks.token_updates.items[0].input_exact);
    try std.testing.expect(!hooks.token_updates.items[0].output_exact);
    try std.testing.expectEqual(types.TurnTokenProgress{
        .input_tokens = prompt_estimator.estimate(),
        .output_tokens = 5,
        .input_exact = false,
    }, hooks.token_updates.items[hooks.token_updates.items.len - 1]);
    var input_idx: ?usize = null;
    var text_idx: ?usize = null;
    for (hooks.log.items, 0..) |entry, i| {
        if (input_idx == null and std.mem.startsWith(u8, entry, "event:turn_tokens:")) {
            input_idx = i;
        }
        if (std.mem.startsWith(u8, entry, "text:")) {
            text_idx = i;
            break;
        }
    }
    try std.testing.expect(input_idx != null);
    try std.testing.expect(text_idx != null);
    try std.testing.expect(input_idx.? < text_idx.?);
}

test "processQueuedPrompt estimates raw reasoning and content independently of chunk boundaries" {
    const alloc = std.testing.allocator;
    const reasoning_chunks = [_][]const u8{ "thinking", " through" };
    const chunks = [_][]const u8{ "**bold**", " [docs](https://example.test)" };
    const completions = [_]FakeCompletion{.{
        .reasoning_chunks = &reasoning_chunks,
        .chunks = &chunks,
        .content = "**bold** [docs](https://example.test)",
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(hooks.token_updates.items.len >= 2);
    var expected_reasoning = token_estimate.StreamingEstimator{};
    for (reasoning_chunks) |chunk| expected_reasoning.consume(chunk);
    var expected_content = token_estimate.StreamingEstimator{};
    for (chunks) |chunk| expected_content.consume(chunk);
    const final_progress = hooks.token_updates.items[hooks.token_updates.items.len - 1];
    try std.testing.expectEqual(expected_reasoning.estimate() + expected_content.estimate(), final_progress.output_tokens);
    try std.testing.expect(!final_progress.output_exact);
}

test "processQueuedPrompt final summary counts submitted input once and sums output and reported cache usage across Gateway steps" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{
            .tool_calls = &calls,
            .usage = .{ .input_tokens = 100_000, .output_tokens = 20, .cache_read_tokens = 600, .cache_write_tokens = 80 },
        },
        .{
            .content = "Final",
            .usage = .{ .input_tokens = 200_000, .output_tokens = 30, .cache_read_tokens = 40 },
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    const job = fixture.job();
    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    const summary = hooks.finish_summary.?;
    var prompt_estimator = token_estimate.StreamingEstimator{};
    prompt_estimator.consume(job.prompt);
    try std.testing.expectEqual(types.TurnTokenProgress{
        .input_tokens = prompt_estimator.estimate(),
        .output_tokens = 50,
        .input_exact = false,
        .cache_read_tokens = 640,
        .cache_write_tokens = 80,
    }, summary.token_progress);
    try std.testing.expect(summary.turn_duration_ms >= summary.thinking_duration_ms);
}

test "processQueuedPrompt keeps search advertised after an empty search" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("search_empty", "find_tool", "{\"query\":\"missing capability\"}")};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .content = "Final" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.tool_registry = builtin_tools.registry;
    hooks.exec_plans = &.{.{ .result = .{ .model_output = "{\"state\":\"no_match\",\"skills\":[],\"tools\":[]}" } }};
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.advertised_tool_names = &.{ "find_tool", "skill" };
    config.advertised_functions = &.{ builtin_tools.find_tool.model_schema, builtin_tools.skill.model_schema };
    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    for (gateway.request_bodies.items, 0..) |body, index| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        var found = false;
        for (parsed.value.object.get("tools").?.array.items) |tool| {
            const name = tool.object.get("function").?.object.get("name") orelse continue;
            if (name == .string and std.mem.eql(u8, name.string, "find_tool")) found = true;
        }
        if (!found) return if (index == 0) error.MissingInitialSearchSchema else error.SearchSchemaLostAfterNoMatch;
    }
}

test "processQueuedPrompt retains complete skill content without granting ordinary results that status" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const cases = [_]struct { kind: tool_dispatch.ModelContentKind, parallel: bool }{
        .{ .kind = .ordinary, .parallel = false },
        .{ .kind = .ordinary, .parallel = true },
        .{ .kind = .complete_skill, .parallel = false },
        .{ .kind = .complete_skill, .parallel = true },
    };
    for (cases) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(result_dir);
        const calls = [_]ToolCall{
            toolCall("skill_one", "skill", "{\"location\":\"/skills/one\"}"),
            toolCall("skill_two", "skill", "{\"location\":\"/skills/two\"}"),
        };
        const count: usize = if (case.parallel) 2 else 1;
        const completions = [_]FakeCompletion{
            .{ .tool_calls = calls[0..count] },
            .{ .content = "Final" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.tool_registry = builtin_tools.registry;
        const result: runtime_tool_contracts.ToolExecutionResult = .{
            .model_content_kind = case.kind,
            .model_output = "SKILL START\n" ++ ("required instruction\n" ** 700) ++ "COMPLETE_SKILL_MIDDLE\n" ++ ("required instruction\n" ** 700) ++ "COMPLETE_SKILL_TAIL",
        };
        hooks.exec_plans = &.{ .{ .result = result }, .{ .result = result } };
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.tool_result_dir = result_dir;
        config.advertised_tool_names = &.{"skill"};
        config.advertised_functions = &.{builtin_tools.skill.model_schema};
        try runFakePrompt(&gateway, &hooks, config, fixture.job());
        try std.testing.expectEqual(count, hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        if (case.kind == .complete_skill) {
            try expectBodyContains(&gateway, 1, "COMPLETE_SKILL_MIDDLE");
            try expectBodyContains(&gateway, 1, "COMPLETE_SKILL_TAIL");
            try expectBodyNotContains(&gateway, 1, "<tool_result_preview");
        } else {
            try expectBodyNotContains(&gateway, 1, "COMPLETE_SKILL_MIDDLE");
            try expectBodyContains(&gateway, 1, "<tool_result_preview");
        }
    }
}

test "processQueuedPrompt reports a retained skill binding when discovery becomes empty" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{.{ .content = "Final" }});
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.skill_bindings = &.{.{ .name = "removed-workflow", .path = "/skills/removed-workflow" }};
    var job = fixture.job();
    job.prompt = @constCast("Apply the workflow selected in the picker.");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "was not found at advertised location");
    try expectBodyContains(&gateway, 0, "removed-workflow");
    try expectBodyContains(&gateway, 0, "/skills/removed-workflow");
    try expectBodyNotContains(&gateway, 0, "<skill_content");
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
}

test "processQueuedPrompt prepares each origin skill catalog with its supplied model and workspace" {
    const alloc = std.testing.allocator;
    const Skill = @import("../../../skills/skill_runtime.zig").Skill;
    const description = "Instruction detail. " ** 50;
    const names = [_][]const u8{ "alpha", "beta", "gamma", "delta" };
    const cases = [_]struct { model: []const u8, workspace: []const u8, context_window: u32, child: bool }{
        .{ .model = "fixture/parent-model", .workspace = "/tmp/parent-workspace", .context_window = 64_000, .child = false },
        .{ .model = "fixture/child-model", .workspace = "/tmp/child-workspace", .context_window = 16_000, .child = true },
    };
    var parent_catalog_bytes: usize = 0;
    for (cases) |case| {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        var skills: [names.len]Skill = undefined;
        for (names, &skills) |name, *skill| {
            skill.* = .{
                .name = name,
                .description = description,
                .path = try std.fs.path.join(scratch.allocator(), &.{ case.workspace, "skills", name }),
                .source = .workspace_shared,
            };
        }
        const completions = [_]FakeCompletion{.{ .content = "Final" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        const overrides = [_]ModelCapabilityOverride{.{
            .model = case.model,
            .capabilities = .{ .context_window = case.context_window },
        }};
        hooks.available_capability_overrides = &overrides;
        var fixture = PromptFixture{ .workspace_root = case.workspace };
        var config = fixture.config();
        config.origin = if (case.child) .subagent else .root;
        config.skill_catalog = .{ .skills = &skills };
        var job = fixture.job();
        job.model = @constCast(case.model);
        try runFakePrompt(&gateway, &hooks, config, job);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqualStrings(case.model, gateway.request_models.items[0]);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[0], .{});
        defer parsed.deinit();
        const system_content = parsed.value.object.get("messages").?.array.items[0].object.get("content").?.string;
        const catalog_start = std.mem.find(u8, system_content, "<available_skills>") orelse return error.TestUnexpectedResult;
        const catalog = system_content[catalog_start..];
        try std.testing.expect(catalog.len <= @as(usize, case.context_window) * 2 / 100 * 4);
        for (names) |name| {
            const entry = try std.fmt.allocPrint(scratch.allocator(), "- {s}: ", .{name});
            try std.testing.expect(std.mem.find(u8, catalog, entry) != null);
        }
        try std.testing.expect(std.mem.find(u8, catalog, case.workspace) != null);
        if (case.child) {
            try std.testing.expect(catalog.len < parent_catalog_bytes);
            try std.testing.expect(std.mem.find(u8, catalog, cases[0].workspace) == null);
            try std.testing.expect(std.mem.find(u8, catalog, description) == null);
        } else {
            parent_catalog_bytes = catalog.len;
            try std.testing.expect(std.mem.find(u8, catalog, description) != null);
        }
    }
}

test "processQueuedPrompt keeps the first runtime overlay and delivers a step change as a reminder" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .content = "Checking.", .tool_calls = &calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const overlays = [_][]const u8{ "runtime overlay step one", "runtime overlay step two" };
    hooks.runtime_context_texts = &overlays;
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "runtime overlay step one");
    try expectBodyNotContains(&gateway, 0, "runtime overlay step two");
    try expectBodyContains(&gateway, 1, "Checking.");
    try expectChatToolExchange(&gateway, 1, "call_read", "read_file");
    try expectBodyContains(&gateway, 1, "\"content\":\"ok\"");
    // The pinned overlay stays before history; the change follows the tool
    // result as a host reminder.
    const second_request_order = [_][]const u8{ "runtime overlay step one", "user prompt", "Checking.", "\"content\":\"ok\"", "runtime overlay step two" };
    try expectBodyContainsInOrder(&gateway, 1, &second_request_order);
    const first = gateway.request_bodies.items[0];
    const second = gateway.request_bodies.items[1];
    const prompt_end = (std.mem.find(u8, first, "user prompt") orelse return error.TestExpectedEqual) + "user prompt".len;
    try std.testing.expectEqualStrings(first[0..prompt_end], second[0..prompt_end]);
}

test "processQueuedPrompt stamps changed turn context on the user turn and keeps the prefix stable" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const first_completions = [_]FakeCompletion{
        .{ .content = "Checking.", .tool_calls = &calls },
        .{ .content = "First final" },
    };
    var first_gateway = FakeGateway.init(alloc, &first_completions);
    defer first_gateway.deinit();
    var first_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer first_hooks.deinit();
    first_hooks.runtime_context_text = "stable permission overlay";
    first_hooks.turn_context_text = "<reirin-turn-context>\ngit_worktree: clean\n</reirin-turn-context>";
    var fixture = PromptFixture{};
    try runFakePrompt(&first_gateway, &first_hooks, fixture.config(), fixture.job());

    // Both steps carry the same prefix through the stamped user message.
    try std.testing.expectEqual(@as(usize, 2), first_gateway.request_bodies.items.len);
    const step_one = first_gateway.request_bodies.items[0];
    const step_two = first_gateway.request_bodies.items[1];
    const stamp_end = (std.mem.find(u8, step_one, "git_worktree: clean") orelse return error.TestExpectedEqual) + "git_worktree: clean".len;
    try std.testing.expectEqualStrings(step_one[0..stamp_end], step_two[0..stamp_end]);
    try expectBodyContainsInOrder(&first_gateway, 0, &.{ "stable permission overlay", "user prompt", "git_worktree: clean" });
    const first_turn = first_hooks.history_turns.items[0].assistant;
    try std.testing.expectEqualStrings("user prompt", first_turn.user.text);
    try std.testing.expect(std.mem.find(u8, first_turn.user.runtime_context.?, "git_worktree: clean") != null);

    // Unchanged context: no new stamp, earlier user message replays identically.
    const second_completions = [_]FakeCompletion{.{ .content = "Second final" }};
    var second_gateway = FakeGateway.init(alloc, &second_completions);
    defer second_gateway.deinit();
    var second_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer second_hooks.deinit();
    second_hooks.runtime_context_text = "stable permission overlay";
    second_hooks.turn_context_text = first_hooks.turn_context_text;
    var second_job = fixture.job();
    second_job.prompt = @constCast("follow up");
    second_job.history = first_hooks.history_turns.items;
    try runFakePrompt(&second_gateway, &second_hooks, fixture.config(), second_job);
    const unchanged = second_gateway.request_bodies.items[0];
    try std.testing.expectEqualStrings(step_one[0..stamp_end], unchanged[0..stamp_end]);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, unchanged, "git_worktree"));
    try std.testing.expect(second_hooks.history_turns.items[0].assistant.user.runtime_context == null);

    // Changed context: stamped once on the new user message only.
    const third_completions = [_]FakeCompletion{.{ .content = "Third final" }};
    var third_gateway = FakeGateway.init(alloc, &third_completions);
    defer third_gateway.deinit();
    var third_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer third_hooks.deinit();
    third_hooks.runtime_context_text = "stable permission overlay";
    third_hooks.turn_context_text = "<reirin-turn-context>\ngit_worktree: dirty\n</reirin-turn-context>";
    const history = [_]types.HistoryTurn{ first_hooks.history_turns.items[0], second_hooks.history_turns.items[0] };
    var third_job = fixture.job();
    third_job.prompt = @constCast("after edit");
    third_job.history = @constCast(&history);
    try runFakePrompt(&third_gateway, &third_hooks, fixture.config(), third_job);
    const changed = third_gateway.request_bodies.items[0];
    try std.testing.expectEqualStrings(step_one[0..stamp_end], changed[0..stamp_end]);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, changed, "git_worktree: dirty"));
    try expectBodyContainsInOrder(&third_gateway, 0, &.{ "git_worktree: clean", "follow up", "after edit", "git_worktree: dirty" });
    try std.testing.expect(third_hooks.history_turns.items[0].assistant.user.runtime_context != null);
}

test "processQueuedPrompt refreshes and acknowledges parent deliveries for each tool step" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error },
        .{ .content = "Checking.", .tool_calls = &calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const prepared_contexts = [_][]const u8{
        "prepared child delivery for step one",
        "prepared child delivery for step two",
    };
    hooks.parent_turn_context_texts = &prepared_contexts;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.max_provider_attempts = 2;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), hooks.parent_turn_prepare_count);
    try std.testing.expectEqual(@as(usize, 2), hooks.parent_turn_ack_count);
    try std.testing.expectEqual(@as(u64, 2), hooks.parent_turn_last_ack_sequence);
    try std.testing.expect(hooks.parent_turn_ack_contract_valid);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "prepared child delivery for step one");
    try expectBodyNotContains(&gateway, 0, "prepared child delivery for step two");
    try expectBodyContains(&gateway, 1, "prepared child delivery for step one");
    try expectBodyNotContains(&gateway, 1, "prepared child delivery for step two");
    // Deliveries are tail reminders: the first stays where it was sent and
    // the second is appended after it.
    try expectBodyContainsInOrder(&gateway, 2, &.{ "prepared child delivery for step one", "prepared child delivery for step two" });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[1], "prepared child delivery for step one"));
}

test "processQueuedPrompt leaves parent delivery pending after pre-dispatch cancellation" {
    const alloc = std.testing.allocator;
    const first_completions = [_]FakeCompletion{.{ .content = "must not run" }};
    var first_gateway = FakeGateway.init(alloc, &first_completions);
    defer first_gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.parent_turn_context_text = "parent delivery survives pre-dispatch cancellation";
    hooks.parent_turn_context_sequence = 41;
    var fixture = PromptFixture{};
    fixture.cancel_flag.store(true, .seq_cst);

    try runFakePrompt(&first_gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.parent_turn_prepare_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.parent_turn_ack_count);
    try std.testing.expectEqual(@as(usize, 0), first_gateway.request_bodies.items.len);

    fixture.cancel_flag.store(false, .seq_cst);
    const second_completions = [_]FakeCompletion{.{ .content = "Final after cancellation" }};
    var second_gateway = FakeGateway.init(alloc, &second_completions);
    defer second_gateway.deinit();
    try runFakePrompt(&second_gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.parent_turn_prepare_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.parent_turn_ack_count);
    try std.testing.expectEqual(@as(u64, 41), hooks.parent_turn_last_ack_sequence);
    try expectBodyContains(
        &second_gateway,
        0,
        "parent delivery survives pre-dispatch cancellation",
    );
}

test "processQueuedPrompt leaves parent delivery pending after pre-send failure" {
    const alloc = std.testing.allocator;
    const first_completions = [_]FakeCompletion{.{ .pre_send_error = error.TestTransportFailure }};
    var first_gateway = FakeGateway.init(alloc, &first_completions);
    defer first_gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.parent_turn_context_text = "parent delivery survives pre-send failure";
    hooks.parent_turn_context_sequence = 42;
    var fixture = PromptFixture{};

    try std.testing.expectError(
        error.TestTransportFailure,
        runFakePrompt(&first_gateway, &hooks, fixture.config(), fixture.job()),
    );

    try std.testing.expectEqual(@as(usize, 1), hooks.parent_turn_prepare_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.parent_turn_ack_count);
    try expectBodyContains(
        &first_gateway,
        0,
        "parent delivery survives pre-send failure",
    );

    const second_completions = [_]FakeCompletion{.{ .content = "Final after pre-send failure" }};
    var second_gateway = FakeGateway.init(alloc, &second_completions);
    defer second_gateway.deinit();
    try runFakePrompt(&second_gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), hooks.parent_turn_prepare_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.parent_turn_ack_count);
    try std.testing.expectEqual(@as(u64, 42), hooks.parent_turn_last_ack_sequence);
    try expectBodyContains(
        &second_gateway,
        0,
        "parent delivery survives pre-send failure",
    );
}

test "processQueuedPrompt acknowledges parent delivery after ambiguous send failure" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .stream_error = error.TestTransportFailure }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.parent_turn_context_text = "parent delivery may have reached the model";
    var fixture = PromptFixture{};

    try std.testing.expectError(
        error.TestTransportFailure,
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
    );

    try std.testing.expectEqual(@as(usize, 1), hooks.parent_turn_prepare_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.parent_turn_ack_count);
    try expectBodyContains(
        &gateway,
        0,
        "parent delivery may have reached the model",
    );
}

test "processQueuedPrompt delivers parent context created between tool steps" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const first_completions = [_]FakeCompletion{
        .{ .content = "Checking.", .tool_calls = &calls },
        .{ .content = "Final" },
    };
    var first_gateway = FakeGateway.init(alloc, &first_completions);
    defer first_gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.parent_turn_context_after_execute = "late child delivery";
    var fixture = PromptFixture{};

    try runFakePrompt(&first_gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), hooks.parent_turn_prepare_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.parent_turn_ack_count);
    try expectBodyNotContains(&first_gateway, 0, "late child delivery");
    try expectBodyContains(&first_gateway, 1, "late child delivery");
}

test "processQueuedPrompt auto preserves non-English responses" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { prompt: []const u8, prose: []const u8 }{
        .{ .prompt = "The lockfile is broken again.", .prose = "我会先检查锁文件和依赖清单。" },
        .{ .prompt = "Answer in Japanese and keep it short.", .prose = "次にロックファイルを確認します。" },
    };
    for (cases) |case| {
        const completions = [_]FakeCompletion{.{ .chunks = &.{case.prose}, .content = case.prose }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.prompt = @constCast(case.prompt);

        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.assistant_sources.items.len);
        try std.testing.expectEqualStrings(case.prose, hooks.assistant_sources.items[0]);
        try std.testing.expectEqualStrings(case.prose, hooks.history_turns.items[0].assistant.assistant);
        try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    }
}

test "processQueuedPrompt sends live reply-language steering without enforcing the output script" {
    const alloc = std.testing.allocator;
    const first = "The lockfile has been checked.";
    const second = "锁文件和依赖清单已检查完毕。";
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{first}, .content = first },
        .{ .chunks = &.{second}, .content = second },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_take_at = 2;
    hooks.steering_messages = &.{"Please switch to Chinese for the next reply."};
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.assistant_sources.items.len);
    try std.testing.expectEqualStrings(first, hooks.assistant_sources.items[0]);
    try std.testing.expectEqualStrings(second, hooks.assistant_sources.items[1]);
    try std.testing.expectEqualStrings(second, hooks.history_turns.items[0].assistant.assistant);
    try expectBodyContains(&gateway, 1, "Please switch to Chinese for the next reply.");
    try expectBodyNotContains(&gateway, 1, "The previous candidate used another language");
}

test "processQueuedPrompt can omit the reply-language authority instructions" {
    const alloc = std.testing.allocator;
    const prose = "我会先检查锁文件和依赖清单。";
    const completions = [_]FakeCompletion{.{ .content = prose }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.guide_response_language = false;
    config.language = .en;
    var job = fixture.job();
    job.prompt = @constCast("The lockfile is broken again.");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqualStrings(prose, hooks.finish_assistant_text.?);
    try std.testing.expectEqualStrings(prose, hooks.history_turns.items[0].assistant.assistant);
    try expectBodyNotContains(&gateway, 0, "<response_language_control>");
}

test "language guidance preserves mismatched tool prose and provider replay" {
    const alloc = std.testing.allocator;
    const prose = "我会先检查锁文件和依赖清单。";
    const state = "{\"reasoning\":\"retained_reasoning\",\"reasoning_details\":[{\"signature\":\"retained_tool\"}],\"_tool_call_ids\":[\"call_read\"]}";
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{prose}, .content = prose, .tool_calls = &calls, .provider_state_json = state },
        .{ .content = "The notes are checked." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("Please check the notes.");

    var config = fixture.config();
    config.language = .en;
    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try expectBodyContains(&gateway, 1, prose);
    try expectBodyContains(&gateway, 1, "retained_reasoning");
    try expectBodyContains(&gateway, 1, "retained_tool");
    const step = hooks.history_turns.items[0].assistant.execution.tool_steps[0];
    try std.testing.expectEqualStrings(prose, step.assistant.?);
    try std.testing.expect(std.mem.find(u8, step.provider_replay.?.parts_json, "retained_reasoning") != null);
    try std.testing.expect(std.mem.find(u8, step.provider_replay.?.parts_json, "retained_tool") != null);
}

test "processQueuedPrompt recovers empty historical prose without changing source or repeating tools" {
    const alloc = std.testing.allocator;
    const state = "{\"reasoning\":\"retained_reasoning\",\"reasoning_details\":[{\"signature\":\"retained_tool\"}],\"_tool_call_ids\":[\"call_read\"]}";
    var calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("retained_result"),
        .output_bytes = 15,
        .stored_output_bytes = 15,
    }};
    var steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast(""),
        .tool_calls = &calls,
        .tool_results = &results,
        .provider_replay = .{ .source = .{ .provider = test_support.fakeProviderId(), .model = "fixture-model" }, .parts_json = state },
    }};
    var history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("Please read the notes.") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = &steps },
    } }};
    for (0..2) |_| {
        const completions = [_]FakeCompletion{.{ .content = "The saved result is intact." }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast("fixture-model");
        job.history = &history;
        try runFakePrompt(&gateway, &hooks, fixture.config(), job);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try expectBodyContains(&gateway, 0, "retained_reasoning");
        try expectBodyContains(&gateway, 0, "retained_tool");
        try expectBodyContains(&gateway, 0, "retained_result");
        try expectBodyNotContains(&gateway, 0, "_tool_call_ids");
        try std.testing.expectEqualStrings(state, steps[0].provider_replay.?.parts_json);
        try std.testing.expectEqualStrings("", steps[0].assistant.?);
    }
}

test "processQueuedPrompt empty history recovery preserves validation and source boundaries" {
    const Case = struct {
        state: []const u8,
        /// Null stamps the fake provider's own binding.
        provider: ?model_provider.ProviderId = null,
        model: []const u8 = "fixture-model",
        failure: bool = true,
    };
    const cases = [_]Case{
        .{ .state = "{" },
        .{ .state = "[42]" },
        .{ .state = "{\"unknown\":1,\"_tool_call_ids\":[]}" },
        .{ .state = "{\"reasoning\":\"kept\"}" },
        .{ .state = "{\"reasoning\":\"kept\",\"_tool_call_ids\":[]}", .failure = false },
        .{ .state = "not-json", .provider = model_provider.ProviderId.boundForTest("remote"), .failure = false },
        .{ .state = "not-json", .model = "other-model", .failure = false },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        var history = [_]HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("Please check the notes.") },
            .assistant = @constCast(""),
            .provider_replay = .{ .source = .{ .provider = case.provider orelse test_support.fakeProviderId(), .model = case.model }, .parts_json = case.state },
        } }};
        const completions = [_]FakeCompletion{.{ .content = "The saved result is intact." }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast("fixture-model");
        job.history = &history;
        if (case.failure) {
            try std.testing.expectError(error.InvalidProviderState, runFakePrompt(&gateway, &hooks, fixture.config(), job));
            try std.testing.expectEqual(@as(usize, 0), gateway.admitted_requests);
        } else {
            try runFakePrompt(&gateway, &hooks, fixture.config(), job);
            try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
        }
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqualStrings(case.state, history[0].assistant.provider_replay.?.parts_json);
        try std.testing.expectEqualStrings("", history[0].assistant.assistant);
    }
}

test "processQueuedPrompt reconciles provider error before tool execution" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_write", "write_file", "{\"path\":\"a.txt\",\"content\":\"x\"}")};
    const completions = [_]FakeCompletion{
        .{
            .tool_calls = &calls,
            .finish_reason = .provider_error,
        },
        .{ .content = "Recovered safely" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    var config = fixture.config();
    config.max_provider_attempts = 2;
    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_count);
    try expectToolsWithheld(&gateway, 1);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 1, .auto_retry);
    try expectRouteStatus(&hooks, 2, .auto_recovered);
}

test "processQueuedPrompt pauses when uncertain tool reconciliation returns another tool" {
    const alloc = std.testing.allocator;
    // exa_search stays a provider-executed alias; web_search is now local.
    const starts = [_]ToolCall{toolCall("provider_search", "exa_search", "{}")};
    const repeated = [_]ToolCall{toolCall("provider_search_repeat", "exa_search", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{ .tool_calls = &repeated, .finish_reason = .provider_error },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.max_provider_attempts = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectToolsWithheld(&gateway, 1);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    const status = hooks.route_recovery_statuses.items[hooks.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.ModelRecoveryRequiredAction.inspect_uncertain_tool, status.required_action);
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(session_codec.RecoveryToolState.uncertain, checkpoint.tool_state);
    try std.testing.expectEqual(@as(usize, 2), checkpoint.consumed_provider_attempts);
}

test "processQueuedPrompt pauses configured chat tool rejection during reconciliation" {
    const Script = struct {
        requests: usize = 0,

        fn build(_: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.RequestData) ![]u8 {
            const provider = test_support.fakeProviderStream();
            return provider.build_request_fn.?(provider.context, alloc, request);
        }

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.requests >= 2) return error.TestUnexpectedGatewayRequest;
            try std.testing.expectEqual(if (self.requests == 0) types.ToolChoice.auto else types.ToolChoice.none, request.tool_choice);
            self.requests += 1;
            try request.admission.admit();
            request.delivery.markPossiblySent();
            // The second request forbids tools. The real codec rejects this
            // chunk before publishing a tool-start event to the runtime.
            var source = std.Io.Reader.fixed("data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"uncertain_write\",\"type\":\"function\",\"function\":{\"name\":\"write_file\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"x\\\"}\"}}]}}]}\n\ndata: [DONE]\n\n");
            var credential: ?[]const u8 = null;
            return chat_completions.consume(&credential, alloc, &source, request);
        }
    };
    const alloc = std.testing.allocator;
    var script: Script = .{};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_recovery_checkpoint = true;
    var deps = hooks.deps();
    deps.agent_stream_provider = .{ .context = &script, .stream_fn = Script.stream, .build_request_fn = Script.build };
    var fixture = PromptFixture{};
    const config = fixture.config();
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, test_support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, config.workspace_root), config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), script.requests);
    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    const status = hooks.route_recovery_statuses.items[hooks.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.ModelRecoveryRequiredAction.inspect_uncertain_tool, status.required_action);
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(session_codec.RecoveryToolState.uncertain, checkpoint.tool_state);
    try std.testing.expectEqual(@as(usize, 2), checkpoint.consumed_provider_attempts);
}

test "processQueuedPrompt accumulates observed usage across failed and interrupted attempts" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |with_usage| {
        for ([_]bool{ false, true }) |interrupted| {
            const observed: types.Usage = if (with_usage) .{ .input_tokens = 1, .output_tokens = 1 } else .{};
            const failed: FakeCompletion = .{ .omit_finish = interrupted, .finish_reason = .provider_error, .usage = observed };
            const completions = [_]FakeCompletion{ failed, failed, .{ .content = "Recovered", .usage = .{ .input_tokens = 3, .output_tokens = 5 } } };
            var gateway = FakeGateway.init(alloc, &completions);
            defer gateway.deinit();
            var hooks = FakeAgentRuntimeDeps.init(alloc);
            defer hooks.deinit();
            var deps = hooks.deps();
            deps.agent_stream_provider = gateway.provider();
            var fixture = PromptFixture{};
            const config = fixture.config();
            var agent: runtime_agent.Agent = .{};
            defer agent.deinit(alloc);
            try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, test_support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, config.workspace_root), config, fixture.job());

            try std.testing.expectEqual(@as(usize, 3), gateway.admitted_requests);
            try std.testing.expectEqual(@as(?u64, if (with_usage) 5 else 3), agent.turn_usage.input_tokens);
            try std.testing.expectEqual(@as(?u64, if (with_usage) 7 else 5), agent.turn_usage.output_tokens);
        }
    }
}

test "processQueuedPrompt pauses uncertain tool recovery with an inspection action" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("uncertain_write", "write_file", "{\"path\":\"a.txt\",\"content\":\"x\"}"),
    };
    const completions = [_]FakeCompletion{.{
        .tool_calls = &calls,
        .finish_reason = .provider_error,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.max_provider_attempts = 1;
    // The provider-attempt budget no longer pauses; a lifecycle pause (the
    // user's try-later) parks the recovery retry instead.
    var pause_flag = std.atomic.Value(bool).init(false);
    hooks.pause_on_auto_retry_status = true;
    hooks.recovery_pause_flag = &pause_flag;
    config.recovery_pause_flag = &pause_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    const status = hooks.route_recovery_statuses.items[hooks.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.ModelRecoveryRequiredAction.inspect_uncertain_tool, status.required_action);
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(session_codec.RecoveryToolState.uncertain, checkpoint.tool_state);
}

test "processQueuedPrompt rejects content filter before tool execution" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_write", "write_file", "{\"path\":\"a.txt\",\"content\":\"x\"}")};
    const completions = [_]FakeCompletion{.{
        .tool_calls = &calls,
        .finish_reason = .content_filter,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try std.testing.expectError(
        error.RouteRecoveryStopped,
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
    );

    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_count);
    try std.testing.expectEqual(types.ProviderFinishReason.content_filter, hooks.last_route_recovery_finish_reason.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .content_filter);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expect(!hooks.last_route_recovery_replay_safe);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
}

test "processQueuedPrompt retries replay-safe provider errors before success" {
    const alloc = std.testing.allocator;
    const final_chunks = [_][]const u8{"Recovered"};
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error, .provider_failure_detail = "route failed once" },
        .{ .finish_reason = .provider_error, .provider_failure_detail = "route failed twice" },
        .{ .chunks = &final_chunks, .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), countText(&hooks, "Recovered"));
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(@as(usize, 5), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 1, .auto_retry);
    try expectRouteStatus(&hooks, 2, .auto_retry);
    // The in-flight republication mirrors the wait row's delay segment so the
    // status row never changes shape mid-cycle.
    try expectRouteStatus(&hooks, 3, .auto_retry);
    try expectRouteStatus(&hooks, 4, .auto_recovered);
}

test "processQueuedPrompt probes gateway stream timeout without consuming the attempt budget" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .finish_reason = .provider_error,
            .provider_failure_cause = .gateway_stream_timeout,
            .provider_failure_detail = "gateway_stream_timeout: stream exceeded maximum duration",
        },
        .{
            .finish_reason = .provider_error,
            .provider_failure_cause = .gateway_stream_timeout,
            .provider_failure_detail = "gateway_stream_timeout: stream exceeded maximum duration",
        },
        .{ .content = "Recovered after probe" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // A gateway stream timeout is never terminal on its own and never stalls:
    // the turn probes the connection immediately without consuming the
    // provider-attempt budget, then recovers on the first healthy response.
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqualStrings("Recovered after probe", hooks.history_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 5), hooks.route_recovery_statuses.items.len);
    // Probes are paced (250ms, then 1s) so a provider that always times out
    // cannot hot-loop; the pacing still never consumes the attempt budget.
    try expectRouteStatus(
        &hooks,
        0,
        .auto_retry,
    );
    try expectRouteStatus(
        &hooks,
        2,
        .auto_retry,
    );
    // Both probes transmitted nothing billable, so the success is attempt 1.
    try expectRouteStatus(&hooks, 4, .auto_recovered);
}

test "processQueuedPrompt retries post-tool provider error without synthetic recovery message" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read", "read_file", "{\"path\":\"a\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .finish_reason = .tool_calls },
        .{ .finish_reason = .provider_error, .provider_failure_detail = "route failed after tool" },
        .{ .content = "Recovered after tool" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 1;
    config.max_provider_attempts = 2;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    const retry_roles = [_]types.ChatRole{ .system, .user, .assistant, .tool };
    try expectGatewayPromptRoles(&gateway, 2, &retry_roles);
    try expectBodyNotContains(&gateway, 2, "network_recovery");
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
}

test "processQueuedPrompt masks and terminal-encodes provider diagnostics" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{
            .finish_reason = .provider_error,
            .provider_failure_detail = "provider_down: AI_GATEWAY_API_KEY=abcdefghijklmnop bad\x1b[31m",
        },
        .{
            .finish_reason = .provider_error,
            .provider_failure_detail = "provider_down: AI_GATEWAY_API_KEY=abcdefghijklmnop bad\x1b[31m",
        },
        .{
            .finish_reason = .provider_error,
            .provider_failure_detail = "provider_down: AI_GATEWAY_API_KEY=abcdefghijklmnop bad\x1b[31m",
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.max_provider_attempts = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // The detail must stay masked in every published status, including the
    // terminal stall stop after three identical failures.
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    for (hooks.route_recovery_statuses.items) |status| {
        var buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
        const text = status.label(&buf);
        try std.testing.expect(std.mem.find(u8, text, "abcdefghijklmnop") == null);
        try std.testing.expect(std.mem.find(u8, text, "\x1b") == null);
    }
    const last = hooks.route_recovery_statuses.items[hooks.route_recovery_statuses.items.len - 1];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.terminal_provider_error, last.kind);
    var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    const label = last.label(&label_buf);
    try std.testing.expect(std.mem.find(u8, label, "provider_down: AI_GATEWAY_API_KEY=[redacted] bad\\x1b[31m") != null);
}

test "processQueuedPrompt cancellation during backoff clears retry status and durable recovery" {
    const alloc = std.testing.allocator;
    const failures = [_]FakeCompletion{
        .{ .finish_reason = .provider_error },
        .{ .status = .service_unavailable },
        .{ .stream_error = error.ReadFailed },
    };
    for (failures) |failure| {
        const completions = [_]FakeCompletion{ failure, .{ .content = "must not send" } };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.enable_recovery_checkpoint = true;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
        var config = fixture.config();
        config.max_provider_attempts = 3;

        try runFakePrompt(&gateway, &hooks, config, fixture.job());

        try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
        try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
        try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_statuses.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_clear_count);
        const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
        try std.testing.expectEqual(@as(usize, 1), checkpoint.consumed_provider_attempts);
        try std.testing.expect(!checkpoint.outstanding_reservation);
        try std.testing.expect(hooks.recovery_checkpoint_calls > 0);
        try std.testing.expectEqual(@as(usize, 1), hooks.recovery_checkpoint_clears);
    }
}

test "processQueuedPrompt drops provider option fast after replay-safe SSE and HTTP failures but keeps it after a rate limit" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        model: []const u8,
        failure: FakeCompletion,
        second_fast: bool,
        cause: ?types.ModelRecoveryCause = null,
    }{
        .{ .model = "anthropic/claude-opus-4.6", .failure = .{ .finish_reason = .provider_error }, .second_fast = false },
        .{ .model = "anthropic/claude-opus-4.6", .failure = .{ .status = .service_unavailable }, .second_fast = false },
        .{
            .model = "fixture/model",
            .failure = .{ .finish_reason = .provider_error, .provider_failure_cause = .rate_limited, .provider_failure_detail = "rate_limit_exceeded: retry later" },
            .second_fast = true,
            .cause = .rate_limited,
        },
    };
    for (cases) |case| {
        const completions = [_]FakeCompletion{
            case.failure,
            .{ .content = "Recovered" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        const overrides = [_]ModelCapabilityOverride{.{
            .model = case.model,
            .capabilities = model_capabilities.resolveCapabilities(case.model, .{ .supports_fast_mode = true }),
        }};
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.capability_overrides = &overrides;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var job = fixture.job();
        job.model = @constCast(case.model);
        var config = fixture.config();
        config.fast_mode = true;
        config.max_provider_attempts = 2;

        try runFakePrompt(&gateway, &hooks, config, job);

        try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
        try expectRecordedFast(&gateway, 0, true);
        try expectRecordedFast(&gateway, 1, case.second_fast);
        if (case.cause) |cause| try std.testing.expectEqual(@as(?types.ModelRecoveryCause, cause), hooks.route_recovery_statuses.items[0].cause);
    }
}

test "processQueuedPrompt SSE and HTTP retries preserve directly selected intrinsic fast model ID" {
    const alloc = std.testing.allocator;
    const failures = [_]FakeCompletion{
        .{ .finish_reason = .provider_error },
        .{ .status = .service_unavailable },
    };
    for (failures) |failure| {
        const completions = [_]FakeCompletion{
            failure,
            .{ .content = "Recovered" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.enable_recovery_checkpoint = true;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.max_provider_attempts = 2;
        var job = fixture.job();
        job.model = @constCast("zai/glm-5.2-fast");

        try runFakePrompt(&gateway, &hooks, config, job);

        try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
        try std.testing.expectEqualStrings("zai/glm-5.2-fast", gateway.request_models.items[0]);
        try std.testing.expectEqualStrings("zai/glm-5.2-fast", gateway.request_models.items[1]);
    }
}

test "processQueuedPrompt retries replay-safe ReadFailed before success" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.fs.path.join(alloc, &.{ root, "read-failed-retry-telemetry.jsonl" });
    defer alloc.free(trace_path);

    var telemetry_capture: test_support.TelemetryCapture = undefined;
    telemetry_capture.install(trace_path, "gateway");
    defer telemetry_capture.deinit();

    const final_chunks = [_][]const u8{"Recovered"};
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .chunks = &final_chunks, .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), countText(&hooks, "Recovered"));
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try std.testing.expect(hooks.route_recovery_statuses.items[0].retry_deadline != null);
    try expectRouteStatus(&hooks, 1, .auto_retry);
    try std.testing.expect(hooks.route_recovery_statuses.items[1].retry_deadline == null);
    try expectRouteStatus(&hooks, 2, .auto_recovered);

    const trace = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "\"event\":\"stream_error\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, "err=ReadFailed") != null);
    try std.testing.expect(std.mem.find(u8, trace, "provider_attempts=1/3") != null);
    try std.testing.expect(std.mem.find(u8, trace, "replay_safe=true") != null);
    try std.testing.expect(std.mem.find(u8, trace, "retry=true") != null);
}

test "processQueuedPrompt counts definitely unsent native setup failures against durable checkpoints and keeps retrying them" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { failures: usize, max_attempts: usize }{
        .{ .failures = 1, .max_attempts = 2 },
        .{ .failures = 4, .max_attempts = 10 },
    };
    for (cases) |case| {
        var completions: [5]FakeCompletion = undefined;
        for (completions[0..case.failures]) |*completion| completion.* = .{ .pre_send_error = error.ConnectionSetupTimedOut };
        completions[case.failures] = .{ .content = "Recovered after setup" };
        var gateway = FakeGateway.init(alloc, completions[0 .. case.failures + 1]);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.enable_recovery_checkpoint = true;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.max_provider_attempts = case.max_attempts;

        try runFakePrompt(&gateway, &hooks, config, fixture.job());

        try std.testing.expectEqual(case.failures + 1, gateway.request_models.items.len);
        try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
        try expectRouteStatus(&hooks, hooks.route_recovery_statuses.items.len - 1, .auto_recovered);
        if (case.failures == 1) {
            try std.testing.expectEqual(@as(usize, 2), hooks.recovery_checkpoints.items.len);
            try std.testing.expectEqual(@as(usize, 1), hooks.recovery_checkpoints.items[0].consumed_provider_attempts);
            try std.testing.expect(!hooks.recovery_checkpoints.items[0].outstanding_reservation);
            try std.testing.expectEqual(@as(usize, 2), hooks.recovery_checkpoints.items[1].consumed_provider_attempts);
        }
    }
}

test "processQueuedPrompt surfaces TLS initialization failure without retrying" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .pre_send_error = error.TlsInitializationFailed }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try std.testing.expectError(
        error.TlsInitializationFailed,
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
    );
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_statuses.items.len);
}

test "processQueuedPrompt retries transient TLS handshake truncation and recovers" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .pre_send_error = error.TlsConnectionTruncated },
        .{ .content = "Recovered after transient TLS drop" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try expectRouteStatus(&hooks, hooks.route_recovery_statuses.items.len - 1, .auto_recovered);
}

test "processQueuedPrompt routes native network failure classes through one heartbeat" {
    const alloc = std.testing.allocator;
    const Stage = enum { before_send, after_send };
    const Case = struct {
        err: anyerror,
        stage: Stage,
        cause: types.ModelRecoveryCause = .network_interrupted,
    };
    const cases = [_]Case{
        .{ .err = error.UnknownHostName, .stage = .before_send },
        .{ .err = error.ConnectionRefused, .stage = .before_send },
        .{ .err = error.WriteFailed, .stage = .after_send },
        .{ .err = error.ReadFailed, .stage = .after_send },
        .{ .err = error.ConnectionResetByPeer, .stage = .after_send },
        .{ .err = error.SystemResumed, .stage = .after_send, .cause = .system_resumed },
    };

    for (cases) |case| {
        var completions = [_]FakeCompletion{
            .{},
            .{ .content = "Recovered" },
        };
        switch (case.stage) {
            .before_send => completions[0].pre_send_error = case.err,
            .after_send => completions[0].stream_error = case.err,
        }

        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.max_provider_attempts = 2;

        try runFakePrompt(&gateway, &hooks, config, fixture.job());

        try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
        try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
        try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.auto_retry, hooks.route_recovery_statuses.items[0].kind);
        try std.testing.expectEqual(case.cause, hooks.route_recovery_statuses.items[0].cause.?);
        try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_statuses.items[0].failed_attempt);
        try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.auto_retry, hooks.route_recovery_statuses.items[1].kind);
        try std.testing.expectEqual(case.cause, hooks.route_recovery_statuses.items[1].cause.?);
        try std.testing.expectEqual(@as(usize, 2), hooks.route_recovery_statuses.items[1].failed_attempt);
        try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.auto_recovered, hooks.route_recovery_statuses.items[2].kind);
        try std.testing.expectEqual(@as(usize, 2), hooks.route_recovery_statuses.items[2].succeeded_attempt);
    }
}

test "processQueuedPrompt starts network pacing independently from the shared retry budget" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .service_unavailable, .retry_after_seconds = 0 },
        .{ .status = .service_unavailable, .retry_after_seconds = 0 },
        .{ .status = .service_unavailable, .retry_after_seconds = 0 },
        .{ .status = .service_unavailable, .retry_after_seconds = 0 },
        .{ .status = .service_unavailable, .retry_after_seconds = 0 },
        .{ .stream_error = error.ReadFailed },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    hooks.cancel_on_auto_retry_attempt = 6;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 6), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 11), hooks.route_recovery_statuses.items.len);
    const network_status = hooks.route_recovery_statuses.items[10];
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.auto_retry, network_status.kind);
    try std.testing.expectEqual(types.ModelRecoveryCause.network_interrupted, network_status.cause.?);
    try std.testing.expectEqual(@as(usize, 6), network_status.failed_attempt);
    try std.testing.expectEqual(@as(u64, 0), network_status.delay_seconds);
}

test "processQueuedPrompt does not retry opaque JS host stream failures" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .stream_error = error.JsHostStreamFailed }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try std.testing.expectError(
        error.JsHostStreamFailed,
        runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job()),
    );

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_statuses.items.len);
}

test "processQueuedPrompt settles the durable attempt before history commit cleanup" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .content = "Done" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.recovery_checkpoints.items.len);
    const settled = hooks.recovery_checkpoints.items[0];
    try std.testing.expect(!settled.outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 1), settled.consumed_provider_attempts);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_propagation_count);
}

test "processQueuedPrompt retains interrupted source in the settled checkpoint and carries one durable budget across transport recovery" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"retained interrupted preview"};
    const completions = [_]FakeCompletion{
        .{ .chunks = &chunks, .stream_error_after_chunks = error.ReadFailed },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.max_provider_attempts = 2;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), hooks.recovery_checkpoints.items.len);
    for (hooks.recovery_checkpoints.items, 1..) |checkpoint, consumed| {
        try std.testing.expectEqual(consumed, checkpoint.consumed_provider_attempts);
        try std.testing.expectEqual(@as(usize, 2), checkpoint.max_provider_attempts);
        try std.testing.expect(!checkpoint.outstanding_reservation);
    }
    try std.testing.expectEqualStrings("retained interrupted preview", hooks.recovery_checkpoints.items[0].assistant_source);
    try expectBodyNotContains(&gateway, 1, "retained interrupted preview");
    try std.testing.expectEqualStrings("Recovered", hooks.history_turns.items[0].assistant.assistant);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_propagation_count);
}

test "processQueuedPrompt preserves fallback route and budget until selection changes" {
    const alloc = std.testing.allocator;
    var fixture = PromptFixture{};
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 44,
        .user = .{ .text = @constCast("user prompt") },
        .assistant_source = @constCast("partial"),
        .cause = .provider_unavailable,
        .action = .paused,
        .authority = .{
            .provider = test_support.fakeProviderId(),
            .model = @constCast("zai/glm-5.2"),
            .credential_source = .configured,
            .credential_identity = @import("../../../auth/credential_authority.zig").derive(.configured),
        },
        .requested_fast_mode = true,
        .fast_mode = false,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 3,
    };

    {
        const completions = [_]FakeCompletion{.{ .content = "partial recovered" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.enable_recovery_checkpoint = true;
        defer hooks.deinit();
        var config = fixture.config();
        config.fast_mode = true;
        config.max_provider_attempts = 4;
        var job = fixture.job();
        job.provider = test_support.fakeProviderId();
        job.model = @constCast("zai/glm-5.2");
        job.credential_source = .configured;
        job.account_id = @constCast("acct_1");
        job.recovery_checkpoint = checkpoint;

        try runFakePrompt(&gateway, &hooks, config, job);

        try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
        const settled = hooks.recovery_checkpoints.items[0];
        try std.testing.expectEqual(@as(usize, 10), settled.max_provider_attempts);
        try std.testing.expectEqual(@as(usize, 4), settled.consumed_provider_attempts);
        try std.testing.expect(settled.requested_fast_mode);
        try std.testing.expect(!settled.fast_mode);
    }

    {
        const completions = [_]FakeCompletion{.{ .content = "partial recovered" }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.enable_recovery_checkpoint = true;
        defer hooks.deinit();
        var config = fixture.config();
        config.fast_mode = false;
        config.max_provider_attempts = 4;
        var job = fixture.job();
        job.provider = test_support.fakeProviderId();
        job.model = @constCast("zai/glm-5.2");
        job.credential_source = .configured;
        job.account_id = @constCast("acct_1");
        job.recovery_checkpoint = checkpoint;

        try runFakePrompt(&gateway, &hooks, config, job);

        const settled = hooks.recovery_checkpoints.items[0];
        try std.testing.expectEqual(@as(usize, 4), settled.max_provider_attempts);
        try std.testing.expectEqual(@as(usize, 1), settled.consumed_provider_attempts);
        try std.testing.expect(!settled.requested_fast_mode);
        try std.testing.expect(!settled.fast_mode);
    }
}

test "processQueuedPrompt fails closed without stable credential authority" {
    const alloc = std.testing.allocator;
    var fixture = PromptFixture{};
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 45,
        .user = .{ .text = @constCast("user prompt") },
        .assistant_source = @constCast("partial response"),
        .cause = .system_resumed,
        .action = .waiting_for_connectivity,
        .authority = .{
            .provider = test_support.fakeProviderId(),
            .model = @constCast("zai/glm-5.2"),
            .credential_source = .configured,
        },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 3,
    };
    const completions = [_]FakeCompletion{.{ .content = "continued response" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.recovery_checkpoint = checkpoint;

    try std.testing.expectError(
        error.RecoveryCredentialAuthorityChanged,
        runFakePrompt(&gateway, &hooks, fixture.config(), job),
    );
    try std.testing.expectEqual(@as(usize, 0), gateway.request_models.items.len);
}

test "processQueuedPrompt counts only failed provider attempts across tool followups" {
    const alloc = std.testing.allocator;
    const first_calls = [_]ToolCall{
        toolCall("call_first", "read_file", "{\"path\":\"first.txt\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_calls },
        .{ .status = .bad_gateway, .err_body = "gateway unavailable" },
        .{ .status = .bad_gateway, .err_body = "gateway unavailable" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.max_provider_attempts = 2;
    // HTTP status failures retry patiently forever now; park the turn with a
    // lifecycle pause (the user's try-later) after the second failure.
    var pause_flag = std.atomic.Value(bool).init(false);
    hooks.pause_on_auto_retry_status = true;
    hooks.pause_on_auto_retry_attempt = 2;
    hooks.recovery_pause_flag = &pause_flag;
    config.recovery_pause_flag = &pause_flag;
    var initial_job = fixture.job();
    initial_job.credential_source = .configured;
    initial_job.account_id = @constCast("acct_1");

    try runFakePrompt(&gateway, &hooks, config, initial_job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(@as(usize, 2), checkpoint.consumed_provider_attempts);
    try std.testing.expect(!checkpoint.outstanding_reservation);
    try std.testing.expectEqual(@as(usize, 1), checkpoint.execution.tool_steps.len);
    try std.testing.expectEqual(types.ModelRecoveryCause.provider_unavailable, checkpoint.cause);
    // Each failure status is published once at failure and republished when the
    // next attempt is admitted, so the pause status lands at index 3.
    try expectRouteStatus(&hooks, 3, .terminal_provider_error);

    var continued_checkpoint = try checkpoint.dupe(alloc);
    defer continued_checkpoint.deinit(alloc);
    const continued_completions = [_]FakeCompletion{.{ .content = "Finished after Continue" }};
    var continued_gateway = FakeGateway.init(alloc, &continued_completions);
    defer continued_gateway.deinit();
    var continued_hooks = FakeAgentRuntimeDeps.init(alloc);
    continued_hooks.enable_recovery_checkpoint = true;
    defer continued_hooks.deinit();
    var continued_job = fixture.job();
    continued_job.credential_source = .configured;
    continued_job.account_id = @constCast("acct_1");
    continued_job.recovery_checkpoint = continued_checkpoint;
    var continued_config = fixture.config();
    continued_config.max_provider_attempts = 2;

    try runFakePrompt(&continued_gateway, &continued_hooks, continued_config, continued_job);

    try std.testing.expectEqual(@as(usize, 1), continued_gateway.request_models.items.len);
    try expectBodyContains(&continued_gateway, 0, "call_first");
    try expectBodyNotContains(&continued_gateway, 0, "Re-run the response for the same user request.");
    try std.testing.expectEqualStrings("Finished after Continue", continued_hooks.history_assistant_text.?);
}

test "processQueuedPrompt checkpoints settled tool results before the next request" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_settled", "read_file", "{\"path\":\"settled.txt\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    // A crash while the follow-up request is in flight resumes from the
    // checkpoint written between the tool batch and that request.
    try std.testing.expect(hooks.recovery_checkpoints.items.len >= 2);
    const settled = hooks.recovery_checkpoints.items[1];
    try std.testing.expectEqual(session_codec.RecoveryToolState.confirmed, settled.tool_state);
    try std.testing.expectEqual(types.ModelRecoveryAction.continuing_after_tool, settled.action);
    try std.testing.expectEqual(@as(usize, 1), settled.execution.tool_steps.len);
    const step = settled.execution.tool_steps[0];
    try std.testing.expectEqualStrings("call_settled", step.tool_calls[0].id);
    try std.testing.expectEqual(@as(usize, 1), step.tool_results.len);
    try std.testing.expectEqualStrings("call_settled", step.tool_results[0].tool_call_id);
}

test "provider send checkpoints delivered steering and reminders without resnapshotting unchanged suffixes" {
    const Script = struct {
        gateway: *FakeGateway,
        hooks: *FakeAgentRuntimeDeps,
        agent: *runtime_agent.Agent,
        remind_after_first_request: bool,
        checkpoints: [2]?session_codec.RecoveryCheckpoint = .{ null, null },
        checkpoint_counts: [2]usize = .{ 0, 0 },

        fn build(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.RequestData) ![]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const provider = self.gateway.provider();
            return provider.build_request_fn.?(provider.context, alloc, request);
        }

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const index = self.gateway.index;
            if (index >= self.checkpoints.len) return error.TestUnexpectedGatewayRequest;
            const saved = self.hooks.recovery_checkpoints.items;
            self.checkpoint_counts[index] = saved.len;
            // The fake sink owns every checkpoint until the test finishes.
            self.checkpoints[index] = if (saved.len > 0) saved[saved.len - 1] else null;
            const provider = self.gateway.provider();
            const result = try provider.stream_fn(provider.context, alloc, request);
            if (index == 0 and self.remind_after_first_request) {
                _ = try self.agent.recordHostReminder(.setting_change, "Use the updated setting", "checkpoint-setting");
            }
            return result;
        }
    };
    const Delivery = enum { unchanged, tool_boundary, follow_up, assistant_stop, subagent_continuation, host_reminder };
    for (std.enums.values(Delivery)) |delivery| {
        errdefer std.debug.print("checkpoint delivery scenario: {s}\n", .{@tagName(delivery)});
        const alloc = std.testing.allocator;
        const has_tool = delivery != .follow_up and delivery != .assistant_stop;
        const calls = [_]ToolCall{toolCall("checkpoint_read", "read_file", "{\"path\":\"evidence.txt\"}")};
        const completions = [_]FakeCompletion{
            if (has_tool) .{ .tool_calls = &calls } else .{
                .content = "Original answer",
                .chunks = &.{"Original answer"},
            },
            .{ .content = "Updated answer" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.enable_recovery_checkpoint = true;
        var fixture: PromptFixture = .{};
        const steering = [_][]const u8{"change direction"};
        if (delivery == .follow_up) {
            hooks.follow_up_messages = &steering;
        } else if (delivery != .unchanged and delivery != .host_reminder) {
            hooks.steering_messages = &steering;
            hooks.steering_take_at = 2;
        }
        var config = fixture.config();
        if (delivery == .subagent_continuation) config.origin = .subagent;
        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        var script: Script = .{
            .gateway = &gateway,
            .hooks = &hooks,
            .agent = &agent,
            .remind_after_first_request = delivery == .host_reminder,
        };
        var deps = hooks.deps();
        deps.agent_stream_provider = .{ .context = &script, .stream_fn = Script.stream, .build_request_fn = Script.build };
        try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, test_support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, config.workspace_root), config, fixture.job());

        try std.testing.expectEqual(@as(usize, 2), gateway.index);
        try std.testing.expectEqual(@as(usize, 0), script.checkpoint_counts[0]);
        try std.testing.expectEqual(@as(usize, if (has_tool) 2 else 1) + @intFromBool(delivery != .unchanged), script.checkpoint_counts[1]);
        const checkpoint = script.checkpoints[1].?;
        try std.testing.expectEqual(@as(usize, 1), checkpoint.consumed_provider_attempts);
        try std.testing.expect(!checkpoint.outstanding_reservation);
        try std.testing.expectEqualStrings("", checkpoint.assistant_source);
        try std.testing.expectEqual(@as(usize, @intFromBool(has_tool)), checkpoint.execution.tool_steps.len);
        if (has_tool) {
            const step = checkpoint.execution.tool_steps[0];
            try std.testing.expectEqual(session_codec.RecoveryToolState.confirmed, checkpoint.tool_state);
            try std.testing.expectEqual(types.ModelRecoveryAction.continuing_after_tool, checkpoint.action);
            try std.testing.expectEqualStrings("checkpoint_read", step.tool_calls[0].id);
            try std.testing.expectEqualStrings("checkpoint_read", step.tool_results[0].tool_call_id);
            try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
        }
        const saved_steering = checkpoint.execution.steering;
        if (delivery == .unchanged) {
            try std.testing.expectEqual(@as(usize, 0), saved_steering.len);
        } else {
            try std.testing.expectEqual(@as(usize, 1), saved_steering.len);
            try std.testing.expectEqual(@as(usize, @intFromBool(has_tool)), saved_steering[0].after_tool_step_count);
            if (!has_tool) {
                try std.testing.expectEqualStrings("Original answer", saved_steering[0].assistant_prefix.?);
            }
            if (delivery == .host_reminder) {
                try std.testing.expectEqualStrings("checkpoint-setting", saved_steering[0].host_reminder.?.id);
                try expectBodyContains(&gateway, 1, "Use the updated setting");
            } else {
                try std.testing.expectEqualStrings("change direction", saved_steering[0].text);
                try std.testing.expectEqual(@as(types.SteeringDeliveryForm, if (delivery == .subagent_continuation)
                    .parent_agent
                else if (delivery == .follow_up)
                    .plain
                else
                    .root_user), saved_steering[0].delivery);
                try expectBodyContains(&gateway, 1, "change direction");
                if (delivery == .follow_up) try test_support.expectGatewayPromptFinalUserText(&gateway, 1, "change direction");
            }
        }
    }
}

test "steering checkpoint refresh preserves restored source uncertainty and attempt accounting" {
    const alloc = std.testing.allocator;
    var fixture: PromptFixture = .{};
    const checkpoint = session_codec.RecoveryCheckpoint{
        .turn_id = 44,
        .user = .{ .text = @constCast("user prompt") },
        .assistant_source = @constCast("partial response"),
        .cause = .response_interrupted,
        .action = .reconciling_tool,
        .tool_state = .uncertain,
        .authority = .{
            .provider = test_support.fakeProviderId(),
            .model = @constCast("zai/glm-5.2"),
            .credential_source = .configured,
            .credential_identity = @import("../../../auth/credential_authority.zig").derive(.configured),
        },
        .requested_fast_mode = true,
        .fast_mode = false,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 3,
        .outstanding_reservation = true,
    };
    const completions = [_]FakeCompletion{.{ .content = "Reconciled answer" }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.enable_recovery_checkpoint = true;
    hooks.steering_messages = &.{"inspect the existing effect"};
    var config = fixture.config();
    config.fast_mode = true;
    var job = fixture.job();
    job.provider = test_support.fakeProviderId();
    job.model = @constCast("zai/glm-5.2");
    job.credential_source = .configured;
    job.account_id = @constCast("acct_1");
    job.recovery_checkpoint = checkpoint;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.index);
    try std.testing.expectEqual(@as(usize, 2), hooks.recovery_checkpoints.items.len);
    const refreshed = hooks.recovery_checkpoints.items[0];
    try std.testing.expectEqualStrings("partial response", refreshed.assistant_source);
    try std.testing.expectEqual(session_codec.RecoveryToolState.uncertain, refreshed.tool_state);
    try std.testing.expectEqual(types.ModelRecoveryAction.reconciling_tool, refreshed.action);
    try std.testing.expectEqual(types.ModelRecoveryCause.response_interrupted, refreshed.cause);
    try std.testing.expectEqual(@as(usize, 4), refreshed.consumed_provider_attempts);
    try std.testing.expectEqual(@as(usize, 10), refreshed.max_provider_attempts);
    try std.testing.expect(!refreshed.outstanding_reservation);
    try std.testing.expect(refreshed.requested_fast_mode);
    try std.testing.expect(!refreshed.fast_mode);
    try std.testing.expectEqualStrings("inspect the existing effect", refreshed.execution.steering[0].text);
    try std.testing.expectEqual(types.ToolChoice.none, gateway.request_controls.items[0].tool_choice);
    try std.testing.expectEqual(@as(usize, 5), hooks.recovery_checkpoints.items[1].consumed_provider_attempts);
}

test "processQueuedPrompt explicit checkpoint continuation starts a fresh attempt budget" {
    const alloc = std.testing.allocator;
    const partial_chunks = [_][]const u8{"partial"};
    const interrupted = [_]FakeCompletion{.{
        .chunks = &partial_chunks,
        .stream_error_after_chunks = error.ReadFailed,
    }};
    var first_gateway = FakeGateway.init(alloc, &interrupted);
    defer first_gateway.deinit();
    var first_hooks = FakeAgentRuntimeDeps.init(alloc);
    first_hooks.enable_recovery_checkpoint = true;
    defer first_hooks.deinit();
    var fixture = PromptFixture{};
    var first_config = fixture.config();
    first_config.max_provider_attempts = 1;
    // Park the interrupted first turn with a lifecycle pause (the user's
    // try-later); the provider-attempt budget no longer pauses on its own.
    var pause_flag = std.atomic.Value(bool).init(false);
    first_hooks.pause_on_auto_retry_status = true;
    first_hooks.recovery_pause_flag = &pause_flag;
    first_config.recovery_pause_flag = &pause_flag;
    var first_job = fixture.job();
    first_job.credential_source = .configured;
    first_job.account_id = @constCast("acct_1");

    try runFakePrompt(&first_gateway, &first_hooks, first_config, first_job);
    const saved = first_hooks.recovery_checkpoints.items[first_hooks.recovery_checkpoints.items.len - 1];
    var checkpoint = try saved.dupe(alloc);
    defer checkpoint.deinit(alloc);

    const recovered_chunks = [_][]const u8{"partial response finished"};
    const recovered = [_]FakeCompletion{.{
        .chunks = &recovered_chunks,
        .content = "partial response finished",
    }};
    var second_gateway = FakeGateway.init(alloc, &recovered);
    defer second_gateway.deinit();
    var second_hooks = FakeAgentRuntimeDeps.init(alloc);
    second_hooks.enable_recovery_checkpoint = true;
    defer second_hooks.deinit();
    var continued_job = fixture.job();
    continued_job.credential_source = .configured;
    continued_job.account_id = @constCast("acct_1");
    continued_job.recovery_checkpoint = checkpoint;
    var continued_config = fixture.config();
    continued_config.max_provider_attempts = 2;

    try runFakePrompt(&second_gateway, &second_hooks, continued_config, continued_job);

    try std.testing.expectEqual(@as(usize, 1), second_gateway.request_models.items.len);
    try expectGatewayPromptTailText(&second_gateway, 0, .user, "Restart that response from the beginning");
    try expectGatewayPromptTextCount(&second_gateway, 0, "partial", 0);
    try std.testing.expectEqualStrings("partial response finished", second_hooks.history_assistant_text.?);
    try std.testing.expectEqual(@as(usize, 1), second_hooks.history_propagation_count);
}

test "processQueuedPrompt retries system resume and timeouts before and after the response head through the heartbeat" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { err: anyerror, cause: types.ModelRecoveryCause, max_attempts: ?usize }{
        .{ .err = error.SystemResumed, .cause = .system_resumed, .max_attempts = 2 },
        .{ .err = error.StreamStalled, .cause = .provider_stream_timeout, .max_attempts = null },
        .{ .err = error.ResponseHeadTimeout, .cause = .network_interrupted, .max_attempts = null },
    };
    for (cases) |case| {
        const completions = [_]FakeCompletion{
            .{ .stream_error = case.err },
            .{ .content = "Recovered" },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        hooks.enable_recovery_checkpoint = true;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        if (case.max_attempts) |attempts| config.max_provider_attempts = attempts;

        try runFakePrompt(&gateway, &hooks, config, fixture.job());

        try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
        try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
        try std.testing.expectEqualStrings("Recovered", hooks.history_assistant_text.?);
        const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
        try std.testing.expectEqual(case.cause, checkpoint.cause);
        if (case.max_attempts != null) {
            try std.testing.expectEqual(@as(usize, 2), checkpoint.consumed_provider_attempts);
            try std.testing.expect(!checkpoint.outstanding_reservation);
        }
        try expectRouteStatus(&hooks, 0, .auto_retry);
    }
}

test "processQueuedPrompt interactive try later pauses instead of cancelling" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .pause_before_output = true }};
    var pause_flag = std.atomic.Value(bool).init(false);
    var gateway = FakeGateway.init(alloc, &completions);
    gateway.recovery_pause_flag = &pause_flag;
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.recovery_pause_flag = &pause_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_history_count);
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(@as(usize, 1), checkpoint.consumed_provider_attempts);
    try std.testing.expectEqual(types.ModelRecoveryAction.paused, checkpoint.action);
}

test "processQueuedPrompt try later interrupts heartbeat backoff" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .stream_error = error.SystemResumed }};
    var pause_flag = std.atomic.Value(bool).init(false);
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    hooks.pause_on_auto_retry_status = true;
    hooks.recovery_pause_flag = &pause_flag;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.recovery_pause_flag = &pause_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_history_count);
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(types.ModelRecoveryCause.system_resumed, checkpoint.cause);
    try std.testing.expectEqual(types.ModelRecoveryAction.paused, checkpoint.action);
}

test "processQueuedPrompt keeps the settled checkpoint when recovery pauses" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"partial"};
    const completions = [_]FakeCompletion{.{
        .chunks = &chunks,
        .stream_error_after_chunks = error.ReadFailed,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.max_provider_attempts = 1;
    // The pause now comes from the lifecycle pause flag (the user's try-later)
    // raised when the retry is scheduled, not from budget exhaustion.
    var pause_flag = std.atomic.Value(bool).init(false);
    hooks.pause_on_auto_retry_status = true;
    hooks.recovery_pause_flag = &pause_flag;
    config.recovery_pause_flag = &pause_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(@as(usize, 1), checkpoint.consumed_provider_attempts);
    try std.testing.expect(!checkpoint.outstanding_reservation);
    try std.testing.expectEqualStrings("partial", checkpoint.assistant_source);
    try std.testing.expectEqual(types.ModelRecoveryAction.paused, checkpoint.action);
}

test "processQueuedPrompt replaces a scheduled retry when the next attempt cannot be admitted or published" {
    const alloc = std.testing.allocator;
    const Failure = enum { pre_admission, publication };
    for ([_]Failure{ .pre_admission, .publication }) |failure| {
        const completions = [_]FakeCompletion{
            .{ .stream_error = error.ReadFailed },
            switch (failure) {
                .pre_admission => .{ .pre_admission_error = error.TestProviderSerializationFailed },
                .publication => .{ .content = "must not send" },
            },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        if (failure == .publication) hooks.route_recovery_status_error_attempt = 2;
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.max_provider_attempts = 2;

        try std.testing.expectError(
            switch (failure) {
                .pre_admission => error.TestProviderSerializationFailed,
                .publication => error.TestRouteRecoveryPublicationFailed,
            },
            runFakePrompt(&gateway, &hooks, config, fixture.job()),
        );

        try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
        try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
        try std.testing.expectEqual(@as(usize, 2), hooks.route_recovery_statuses.items.len);
        try std.testing.expect(hooks.route_recovery_statuses.items[0].retry_deadline != null);
        try expectRouteStatus(&hooks, 1, .terminal_provider_error);
        try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_clear_count);
    }
}

test "processQueuedPrompt stops replay-safe ReadFailed when identical failures stop progressing" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .stream_error = error.ReadFailed },
        .{ .stream_error = error.ReadFailed },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    // Each retry publishes its status at failure and republishes it when the
    // next attempt is admitted; the stall stop ends the sequence.
    try std.testing.expectEqual(@as(usize, 5), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 1, .auto_retry);
    try expectRouteStatus(&hooks, 2, .auto_retry);
    try expectRouteStatus(&hooks, 4, .terminal_provider_error);
    try std.testing.expect(hooks.recovery_checkpoint_calls > 0);
    try std.testing.expectEqual(@as(usize, 1), hooks.recovery_checkpoint_clears);
}

test "processQueuedPrompt replaces retry status after a replay fails differently or omits its finish" {
    const alloc = std.testing.allocator;
    const cases = [_][]const FakeCompletion{
        &.{ .{ .stream_error = error.ReadFailed }, .{ .stream_error = error.ConnectionResetByPeer }, .{ .stream_error = error.ConnectionResetByPeer } },
        &.{ .{ .stream_error = error.ReadFailed }, .{ .omit_finish = true }, .{ .omit_finish = true } },
    };
    for (cases) |completions| {
        var gateway = FakeGateway.init(alloc, completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        config.gateway_retry_count = 3;
        config.max_provider_attempts = 2;

        try runFakePrompt(&gateway, &hooks, config, fixture.job());

        // The budget no longer stops the turn; the no-progress detector does after
        // three identical zero-progress failures.
        try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
        try std.testing.expectEqual(@as(usize, 5), hooks.route_recovery_statuses.items.len);
        try expectRouteStatus(&hooks, 0, .auto_retry);
        try expectRouteStatus(&hooks, 2, .auto_retry);
        try expectRouteStatus(&hooks, 4, .terminal_provider_error);
    }
}

test "processQueuedPrompt clears retry status when a replay is cancelled" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .cancel_before_output = true },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 1, .auto_retry);
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_clear_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt replaces retry status after an invalid replay completion" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .stream_error = error.ReadFailed },
        .{ .finish_reason = .tool_calls },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 3;

    try std.testing.expectError(
        error.ModelError,
        runFakePrompt(&gateway, &hooks, config, fixture.job()),
    );

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 1, .auto_retry);
    try expectRouteStatus(&hooks, 2, .terminal_provider_error);
}

test "processQueuedPrompt retries ReadFailed after assistant source until the stall detector stops" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"partial"};
    const completions = [_]FakeCompletion{
        .{
            .chunks = &chunks,
            .stream_error_after_chunks = error.ReadFailed,
        },
        .{
            .chunks = &chunks,
            .stream_error_after_chunks = error.ReadFailed,
        },
        .{
            .chunks = &chunks,
            .stream_error_after_chunks = error.ReadFailed,
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 1;
    config.max_provider_attempts = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // No budget exhaustion stop: the turn restarts the interrupted response
    // until three identical failures trip the no-progress detector.
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 5), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 2, .auto_retry);
    try expectRouteStatus(&hooks, 4, .terminal_provider_error);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 0), hooks.finish_event_count);
}

test "processQueuedPrompt retries whitespace-only responses until the stall stop" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{" \n"};
    const completions = [_]FakeCompletion{
        .{
            .chunks = &chunks,
            .stream_error_after_chunks = error.ReadFailed,
        },
        .{
            .chunks = &chunks,
            .stream_error_after_chunks = error.ReadFailed,
        },
        .{
            .chunks = &chunks,
            .stream_error_after_chunks = error.ReadFailed,
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 1;
    config.max_provider_attempts = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 5), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 2, .auto_retry);
    try expectRouteStatus(&hooks, 4, .terminal_provider_error);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt regenerates a local tool until identical failures stall the turn" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"I will read it."};
    const starts = [_]ToolCall{toolCall("call_read_interrupted", "read_file", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .chunks = &chunks,
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{
            .chunks = &chunks,
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{
            .chunks = &chunks,
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 1;
    config.max_provider_attempts = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 5), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 2, .auto_retry);
    try expectRouteStatus(&hooks, 4, .terminal_provider_error);
    try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt settles retry tool starts before pausing" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("interrupted-read", "read_file", "{}")};
    const completions = [_]FakeCompletion{
        .{ .streamed_tool_starts = &starts, .stream_error_after_tool_starts = error.ReadFailed },
        .{ .stream_error_after_chunks = error.ReadFailed },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 1;
    config.max_provider_attempts = 2;
    // Park the turn with a lifecycle pause after the second identical failure;
    // the budget no longer pauses on its own.
    var pause_flag = std.atomic.Value(bool).init(false);
    hooks.pause_on_auto_retry_status = true;
    hooks.pause_on_auto_retry_attempt = 2;
    hooks.recovery_pause_flag = &pause_flag;
    config.recovery_pause_flag = &pause_flag;
    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    const paused = logIndex(&hooks, "event:turn_finished").?;
    var settled: usize = 0;
    for (hooks.log.items, 0..) |entry, index| {
        if (std.mem.startsWith(u8, entry, "status:finished:")) {
            try std.testing.expect(index < paused);
            settled += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), settled);
}

test "processQueuedPrompt cancellation absorbs ReadFailed after published source" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"partial cancelled"};
    const completions = [_]FakeCompletion{.{
        .chunks = &chunks,
        .cancel_after_chunks = true,
        .stream_error_after_chunks = error.ReadFailed,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqualStrings(
        "partial cancelled",
        hooks.history_turns.items[0].interrupted.assistant.?,
    );
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt regenerates and executes a local tool once after ReadFailed" {
    const alloc = std.testing.allocator;
    const interrupted_starts = [_]ToolCall{toolCall("call_read_interrupted", "read_file", "{}")};
    const recovered_calls = [_]ToolCall{toolCall("call_read_recovered", "read_file", "{\"path\":\"a\"}")};
    const final_chunks = [_][]const u8{"Finished"};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &interrupted_starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{
            .streamed_tool_starts = &recovered_calls,
            .tool_calls = &recovered_calls,
        },
        .{
            .chunks = &final_chunks,
            .content = "Finished",
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
    try std.testing.expectEqualStrings("call_read_recovered", hooks.executed_call_ids.items[0]);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 1, .auto_retry);
    try expectRouteStatus(&hooks, 2, .auto_recovered);
    try expectBodyContains(&gateway, 1, "reirin did not execute that call");
    try expectBodyContains(&gateway, 2, "call_read_recovered");
    try expectChatToolExchange(&gateway, 2, "call_read_recovered", "read_file");
    try expectBodyContains(&gateway, 2, "\"content\":\"ok\"");
    try expectFailedLifecycleContains(
        hooks.lifecycle_events.items,
        "call_read_interrupted",
        "before tool call ran",
    );
    try std.testing.expectEqualStrings("Finished", hooks.history_turns.items[0].assistant.assistant);
}

test "processQueuedPrompt settles an interrupted local tool after a different stream error" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_read_interrupted", "read_file", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{ .stream_error = error.ConnectionResetByPeer },
        .{ .stream_error = error.ConnectionResetByPeer },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 2;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // The unexecuted tool stays unexecuted while the turn retries; three
    // identical zero-progress failures then stop it via the stall detector.
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 5), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 2, .auto_retry);
    try expectRouteStatus(&hooks, 4, .terminal_provider_error);
    try expectFailedLifecycleContains(
        hooks.lifecycle_events.items,
        "call_read_interrupted",
        "before tool call ran",
    );
}

test "processQueuedPrompt settles an interrupted local tool after an HTTP failure" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_read_interrupted", "read_file", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{ .status = .bad_gateway, .err_body = "upstream failed" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 2;
    // HTTP status failures retry patiently forever now; park the turn with a
    // lifecycle pause (the user's try-later) after the HTTP failure.
    var pause_flag = std.atomic.Value(bool).init(false);
    hooks.pause_on_auto_retry_status = true;
    hooks.pause_on_auto_retry_attempt = 2;
    hooks.recovery_pause_flag = &pause_flag;
    config.recovery_pause_flag = &pause_flag;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(?std.http.Status, null), hooks.http_status);
    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    try expectFailedLifecycleContains(
        hooks.lifecycle_events.items,
        "call_read_interrupted",
        "before tool call ran",
    );
}

test "processQueuedPrompt cancels a carried local tool start" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_read_interrupted", "read_file", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{ .cancel_before_output = true },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    for (hooks.lifecycle_events.items) |event| {
        if (event != .terminal) continue;
        const terminal = event.terminal;
        if (!std.mem.eql(u8, terminal.id.call_id, "call_read_interrupted")) continue;
        try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, terminal.outcome.kind);
        return;
    }
    return error.TestExpectedEqual;
}

test "processQueuedPrompt reconciles a regenerated local tool with the same stream id" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_read_same", "read_file", "{\"path\":\"a\"}")};
    const final_chunks = [_][]const u8{"Finished"};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &calls,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{
            .streamed_tool_starts = &calls,
            .tool_calls = &calls,
        },
        .{
            .chunks = &final_chunks,
            .content = "Finished",
        },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("call_read_same", hooks.executed_call_ids.items[0]);
    var completed_terminal_count: usize = 0;
    var interrupted_terminal_count: usize = 0;
    for (hooks.lifecycle_events.items) |event| {
        switch (event) {
            .terminal => |terminal| {
                if (!std.mem.eql(u8, terminal.id.call_id, "call_read_same")) continue;
                if (terminal.outcome.kind == .completed) completed_terminal_count += 1;
                if (std.mem.find(u8, terminal.outcome.summary, "Connection interrupted") != null) {
                    interrupted_terminal_count += 1;
                }
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), completed_terminal_count);
    try std.testing.expectEqual(@as(usize, 0), interrupted_terminal_count);
}

test "processQueuedPrompt reconciles ReadFailed after provider-executed tool start" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_search", "exa_search", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .stream_error_after_tool_starts = error.ReadFailed,
        },
        .{ .content = "Reconciled" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 2;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 1, .auto_retry);
    try expectRouteStatus(&hooks, 2, .auto_recovered);
}

test "processQueuedPrompt restarts failed response without committing its partial preview" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"DISCARDED_PREVIEW software"};
    const recovered_chunks = [_][]const u8{"A complete replacement response."};
    const completions = [_]FakeCompletion{
        .{
            .chunks = &chunks,
            .content = "DISCARDED_PREVIEW software",
            .finish_reason = .provider_error,
            .provider_failure_detail = "failed after text",
        },
        .{ .chunks = &recovered_chunks, .content = "A complete replacement response." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 2;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try expectGatewayPromptTailText(&gateway, 1, .user, "Restart that response from the beginning");
    try expectBodyNotContains(&gateway, 1, "DISCARDED_PREVIEW");
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_count);
    try std.testing.expectEqual(@as(usize, 1), countText(&hooks, "DISCARDED_PREVIEW software"));
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 1, .auto_retry);
    try expectRouteStatus(&hooks, 2, .auto_recovered);
    try std.testing.expectEqualStrings("A complete replacement response.", hooks.history_turns.items[0].assistant.assistant);
}

test "processQueuedPrompt recovers provider error after streamed tool start" {
    const alloc = std.testing.allocator;
    const starts = [_]ToolCall{toolCall("call_read", "read_file", "{}")};
    const completions = [_]FakeCompletion{
        .{
            .streamed_tool_starts = &starts,
            .finish_reason = .provider_error,
            .provider_failure_detail = "failed after tool start",
        },
        .{ .content = "Recovered without the tool" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 2;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 1, .auto_retry);
    try expectRouteStatus(&hooks, 2, .auto_recovered);
}

test "processQueuedPrompt disable Fast recovery retries the same exact model" {
    const alloc = std.testing.allocator;
    const final_chunks = [_][]const u8{"Recovered without Fast"};
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error, .provider_failure_detail = "fast route failed" },
        .{ .chunks = &final_chunks, .content = "Recovered without Fast" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("high")};
    const capability_overrides = [_]ModelCapabilityOverride{.{
        .model = "zai/glm-5.2",
        .capabilities = model_capabilities.resolveCapabilities(
            "zai/glm-5.2",
            .{
                .reasoning_efforts = .fromSlice(&efforts),
                .supports_fast_mode = true,
            },
        ),
    }};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.capability_overrides = &capability_overrides;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.fast_mode = true;
    config.effort = types.ReasoningEffort.literal("high");
    config.gateway_retry_count = 1;
    config.max_provider_attempts = 2;
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[0]);
    try std.testing.expectEqualStrings("zai/glm-5.2", gateway.request_models.items[1]);
    try expectRecordedFast(&gateway, 0, true);
    try expectRecordedFast(&gateway, 1, false);
    try std.testing.expectEqual(@as(usize, 1), hooks.capability_queries.items.len);
    try std.testing.expectEqualStrings("zai/glm-5.2", hooks.capability_queries.items[0]);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_count);
    try std.testing.expectEqual(@as(usize, 1), visibleTextCount(&hooks, "Recovered without Fast"));
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.route_recovery_statuses.items.len);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try expectRouteStatus(&hooks, 1, .auto_retry);
    try expectRouteStatus(&hooks, 2, .auto_recovered);
}

test "processQueuedPrompt keeps retrying past the old budget without invoking route recovery" {
    const alloc = std.testing.allocator;
    const decisions = [_]runtime_deps.RouteRecoveryDecision{.cancel};
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error, .provider_failure_detail = "route failed" },
        .{ .finish_reason = .provider_error, .provider_failure_detail = "route failed" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.route_recovery_decisions = &decisions;
    var fixture = PromptFixture{};
    // Status-class failures retry patiently forever now; cancel is the user's
    // brake. Cancel when the second attempt's retry status publishes.
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;
    hooks.cancel_on_auto_retry_attempt = 2;
    defer hooks.deinit();
    var config = fixture.config();
    config.gateway_retry_count = 1;
    config.max_provider_attempts = 1;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
    try std.testing.expect(hooks.route_recovery_statuses.items.len >= 1);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
}

test "processQueuedPrompt stops nonretryable provider outcomes without releasing tools" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"accepted partial response"};
    const calls = [_]ToolCall{toolCall("rejected_call", "read_file", "{\"path\":\"a.txt\"}")};
    const completions = [_]FakeCompletion{
        .{ .chunks = &chunks, .content = "accepted partial response", .finish_reason = .provider_error, .provider_failure_cause = .non_retryable, .provider_failure_detail = "invalid_prompt: request rejected", .tool_calls = &calls },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.max_provider_attempts = 2;

    try std.testing.expectError(error.ModelError, runFakePrompt(&gateway, &hooks, config, fixture.job()));
    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
    try std.testing.expect(std.mem.find(u8, hooks.system_notices.items[0], "invalid_prompt: request rejected") != null);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const interrupted = hooks.history_turns.items[0].interrupted;
    try std.testing.expectEqualStrings("accepted partial response", interrupted.assistant.?);
    try std.testing.expectEqual(@as(?types.InterruptedTerminalReason, .failed), interrupted.terminal_reason);
    try std.testing.expectEqual(@as(usize, 0), interrupted.execution.tool_steps.len);
}

test "processQueuedPrompt finalizes blank replies after tool calls without continuing" {
    const alloc = std.testing.allocator;
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const call_two = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    for ([_]?[]const u8{ null, "", " ", "\t\r\n" }) |blank| {
        const completions = [_]FakeCompletion{
            .{ .tool_calls = &call_one },
            .{ .tool_calls = &call_two },
            .{ .content = blank },
        };
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
        try std.testing.expectEqualStrings("", hooks.finish_assistant_text.?);
        try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
        try std.testing.expectEqualStrings("", hooks.history_turns.items[0].assistant.assistant);
    }
}

test "processQueuedPrompt persists provider replay with an empty terminal reply" {
    const state = "{\"reasoning_details\":[{\"encrypted\":\"opaque\"}],\"_tool_call_ids\":[]}";
    const alloc = std.testing.allocator;
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const call_two = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .content = " \n", .provider_state_json = state },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    const turn = hooks.history_turns.items[0].assistant;
    try std.testing.expectEqualStrings("", turn.assistant);
    try std.testing.expectEqualStrings(state, turn.provider_replay.?.parts_json);
    try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
}

test "completed assistant provider replay survives turn materialization" {
    const alloc = std.testing.allocator;
    const state = "{\"reasoning\":\"Kept reasoning\",\"_tool_call_ids\":[]}";
    const completions = [_]FakeCompletion{.{ .content = "Answer", .provider_state_json = state }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());
    const turn = hooks.history_turns.items[0].assistant;
    try std.testing.expectEqualStrings("Answer", turn.assistant);
    try std.testing.expectEqualStrings(state, turn.provider_replay.?.parts_json);
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session_runtime.appendHistoryChatMessages(alloc, &messages, hooks.history_turns.items);
    try std.testing.expectEqualStrings(state, messages.items[messages.items.len - 1].provider_replay.?.parts_json);
}

test "processQueuedPrompt preserves empty history in a length-limited reply" {
    const alloc = std.testing.allocator;
    const call_one = [_]ToolCall{toolCall("call_1", "read_file", "{\"path\":\"a\"}")};
    const call_two = [_]ToolCall{toolCall("call_2", "read_file", "{\"path\":\"b\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .finish_reason = .length },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqual(types.ProviderCompletionDisposition.length_limited, hooks.finalized_disposition.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqualStrings("", hooks.finish_assistant_text.?);
    try std.testing.expectEqualStrings("", hooks.history_turns.items[0].assistant.assistant);
}

test "processQueuedPrompt non-ok gateway response trims and clips HTTP detail" {
    const alloc = std.testing.allocator;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try body.appendSlice(alloc, " \n");
    for (0..4200) |_| try body.append(alloc, 'x');
    try body.appendSlice(alloc, "\n ");
    const completions = [_]FakeCompletion{.{ .status = .bad_request, .err_body = body.items }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(std.http.Status.bad_request, hooks.http_status.?);
    try std.testing.expectEqual(@as(usize, 4096), hooks.http_detail.?.len);
    try std.testing.expect(hooks.http_detail.?[0] == 'x');
}

test "processQueuedPrompt non-ok gateway response records safe provider span metadata" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try test_env.dirJoinPath(alloc, tmp.dir, "provider-failure-telemetry.jsonl");
    defer alloc.free(trace_path);
    var telemetry_capture: test_support.TelemetryCapture = undefined;
    telemetry_capture.install(trace_path, "gateway");
    defer telemetry_capture.deinit();

    const detail =
        \\{"error":{"message":"Invalid input: expected string, received array","param":["prompt",0,"content"]}}
    ;
    const completions = [_]FakeCompletion{.{
        .status = .bad_request,
        .err_body = detail,
        .failure_schema = "path=prompt.0.content expected=string received=array",
        .failure_request_shape = "prompt.0 role=system content=string prompt.1 role=user content=array",
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    const records = try readTraceFile(alloc, trace_path, 65536);
    defer alloc.free(records);
    var lines = std.mem.splitScalar(u8, records, '\n');
    var provider_spans: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const record = parsed.value.object;
        if (!std.mem.eql(u8, record.get("type").?.string, "span")) continue;
        if (!std.mem.eql(u8, record.get("name").?.string, "chat anthropic/claude-opus-4.6")) continue;
        provider_spans += 1;
        try std.testing.expectEqualStrings("error", record.get("status").?.string);
        const attrs = record.get("attrs").?.object;
        try std.testing.expectEqual(@as(i64, 400), attrs.get("http.response.status_code").?.integer);
        try std.testing.expectEqualStrings("anthropic/claude-opus-4.6", attrs.get("gen_ai.request.model").?.string);
        try std.testing.expect(attrs.get("reirin.turn_id").?.integer != 0);
        try std.testing.expect(attrs.get("reirin.step_id").?.integer != 0);
        try std.testing.expect(attrs.get("error.type") != null);
    }
    try std.testing.expectEqual(@as(usize, 1), provider_spans);
    try std.testing.expect(std.mem.find(u8, records, "Invalid input: expected string, received array") == null);
}

test "processQueuedPrompt does not execute tool calls from length-truncated completion" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_write", "write_file", "{\"path\":\"a.txt\",\"content\":\"x\"}")};
    const completions = [_]FakeCompletion{.{
        .content = "Partial answer",
        .tool_calls = &calls,
        .finish_reason = .length,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.system_notices.items.len);
    try std.testing.expect(std.mem.find(u8, hooks.system_notices.items[0], "provider length limit") != null);
    try std.testing.expect(std.mem.find(u8, hooks.finish_assistant_text.?, "Partial answer") != null);
    try std.testing.expect(std.mem.find(u8, hooks.finish_assistant_text.?, "did not execute") != null);
    try std.testing.expectEqual(types.ProviderCompletionDisposition.length_limited, hooks.finalized_disposition.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expect(
        logIndex(&hooks, "event:turn_finished").? <
            logIndex(&hooks, "event:finish_prompt").?,
    );
}

test "processQueuedPrompt no-tool length preserves completed presentation with length disposition" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{
        .content = "Partial answer",
        .finish_reason = .length,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    try std.testing.expectEqual(types.ProviderCompletionDisposition.length_limited, hooks.finalized_disposition.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqualStrings("Partial answer", hooks.finish_assistant_text.?);
    try std.testing.expect(
        logIndex(&hooks, "event:turn_finished").? <
            logIndex(&hooks, "event:finish_prompt").?,
    );
}

test "processQueuedPrompt trace records history shape returned tool calls and waits" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.fs.path.join(alloc, &.{ root, "agent-loop-telemetry.jsonl" });
    defer alloc.free(trace_path);

    var telemetry_capture: test_support.TelemetryCapture = undefined;
    telemetry_capture.install(trace_path, "agent,gateway,history,tool,permission,interrupt");
    defer telemetry_capture.deinit();

    const prior_call = toolCall("prior_1", "write_file", "{\"path\":\"old.txt\",\"content\":\"old secret\"}");
    var history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("create old file") },
        .assistant = @constCast("I was about to write it."),
        .tool_call = prior_call,
    } }};
    const calls = [_]ToolCall{toolCall("call_1", "write_file", "{\"path\":\"secret.txt\",\"content\":\"super secret file contents\",\"metadata\":{\"token\":\"abc123\"}}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .finish_reason = .tool_calls },
        .{ .content = "Done" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.history = history[0..];

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    const trace = try readTraceFile(alloc, trace_path, 131072);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "\"event\":\"projection_end\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, "history_turn_kinds=interrupted") != null);
    try std.testing.expect(std.mem.find(u8, trace, "projected_message_roles=user,assistant,tool,user") != null);
    try std.testing.expect(std.mem.find(u8, trace, "\"event\":\"before_provider_preflight\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, "\"event\":\"provider_admitted\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, "\"event\":\"returned_tool_call\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, "call_id=call_1 tool_name=write_file") != null);
    try std.testing.expect(std.mem.find(u8, trace, "args_bytes=") != null);
    try std.testing.expect(std.mem.find(u8, trace, "args_preview=") == null);
    try std.testing.expect(std.mem.find(u8, trace, "\"event\":\"before_permission_wait\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, "\"event\":\"after_permission_decision\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, "\"event\":\"before_tool_execution\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, "\"event\":\"after_tool_execution\"") != null);
    try std.testing.expect(std.mem.find(u8, trace, "\"path\"") == null);
    try std.testing.expect(std.mem.find(u8, trace, "\"content\"") == null);
    try std.testing.expect(std.mem.find(u8, trace, "\"metadata\"") == null);
    try std.testing.expect(std.mem.find(u8, trace, "\"token\"") == null);
    try std.testing.expect(std.mem.find(u8, trace, "super secret file contents") == null);
    try std.testing.expect(std.mem.find(u8, trace, "secret.txt") == null);
    try std.testing.expect(std.mem.find(u8, trace, "abc123") == null);
}

test "processQueuedPrompt keeps provider uncertainty without tool terminals after pause" {
    const alloc = std.testing.allocator;
    const local = [_]ToolCall{toolCall("local-read", "read_file", "{}")};
    const provider = [_]ToolCall{toolCall("provider-search", "exa_search", "{}")};
    const completions = [_]FakeCompletion{
        .{ .streamed_tool_starts = &local, .stream_error_after_tool_starts = error.ReadFailed },
        .{ .streamed_tool_starts = &provider, .stream_error_after_tool_starts = error.ReadFailed },
        .{ .pause_before_output = true },
    };
    var pause_flag = std.atomic.Value(bool).init(false);
    var gateway = FakeGateway.init(alloc, &completions);
    gateway.recovery_pause_flag = &pause_flag;
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.recovery_pause_flag = &pause_flag;
    config.gateway_retry_count = 3;
    config.max_provider_attempts = 4;
    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    const checkpoint = hooks.recovery_checkpoints.items[hooks.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqual(types.ModelRecoveryAction.paused, checkpoint.action);
    try std.testing.expectEqual(.uncertain, checkpoint.tool_state);
    const paused = logIndex(&hooks, "event:turn_finished").?;
    var settled: usize = 0;
    for (hooks.log.items, 0..) |entry, index| {
        if (std.mem.startsWith(u8, entry, "status:finished:")) {
            try std.testing.expect(index < paused);
            settled += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), settled);
    try expectFailedLifecycleContains(hooks.lifecycle_events.items, "local-read", "before tool call ran");
}

const gateway_cutoff_body = "{\"error\":{\"message\":\"failed to stream request: context canceled\",\"type\":\"server_error\"}}";

test "processQueuedPrompt retries a gateway cutoff 500 before any SSE and recovers" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .internal_server_error, .err_body = gateway_cutoff_body },
        .{ .content = "Recovered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.enable_recovery_checkpoint = true;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 2), gateway.request_models.items.len);
    try std.testing.expect(hooks.http_status == null);
    try std.testing.expectEqual(types.ModelRecoveryCause.gateway_cutoff, hooks.route_recovery_statuses.items[0].cause.?);
    try expectRouteStatus(&hooks, 0, .auto_retry);
    const last = hooks.route_recovery_statuses.items.len - 1;
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.auto_recovered, hooks.route_recovery_statuses.items[last].kind);
    try std.testing.expectEqual(@as(usize, 2), hooks.route_recovery_statuses.items[last].succeeded_attempt);
}

test "processQueuedPrompt stops repeated gateway cutoffs at the attempt budget" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .internal_server_error, .err_body = gateway_cutoff_body },
        .{ .status = .internal_server_error, .err_body = gateway_cutoff_body },
        .{ .status = .internal_server_error, .err_body = gateway_cutoff_body },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.max_provider_attempts = 3;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 3), gateway.request_models.items.len);
    const last = hooks.route_recovery_statuses.items.len - 1;
    try expectRouteStatus(
        &hooks,
        last,
        .terminal_provider_error,
    );
    try std.testing.expectEqual(std.http.Status.internal_server_error, hooks.http_status.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
}

test "processQueuedPrompt does not retry a genuine 4xx" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .forbidden, .err_body = "{\"error\":{\"message\":\"context canceled\"}}" },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.route_recovery_statuses.items.len);
    try std.testing.expectEqual(std.http.Status.forbidden, hooks.http_status.?);
}

test "processQueuedPrompt cancellation during gateway cutoff backoff ends promptly" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .status = .internal_server_error, .err_body = gateway_cutoff_body },
        .{ .content = "must not send" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_auto_retry_status = &fixture.cancel_flag;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), gateway.request_models.items.len);
    try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_statuses.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.route_recovery_clear_count);
}

test "tool image capability resolution does not latch unknown and latches once native" {
    const alloc = std.testing.allocator;
    const ImageReadTool = struct {
        fn execute(_: *anyopaque, request: ToolExecutionRequest) !ToolExecutionResult {
            const res_alloc = request.result_allocator;
            const images = try res_alloc.alloc(types.ToolImage, 1);
            images[0] = .{
                .data = try res_alloc.dupe(u8, "aW1hZ2U="),
                .mime_type = try res_alloc.dupe(u8, "image/png"),
            };
            return .{
                .model_output = try std.fmt.allocPrint(res_alloc, "<read_file path=\"img.png\"/>", .{}),
                .status_detail = try res_alloc.dupe(u8, "read img.png"),
                .tool_result_memory = .{
                    .tool_images = images,
                },
            };
        }
    };
    var image_tool_ctx: u8 = 0;

    const call1 = [_]ToolCall{toolCall("img_1", "read_file", "{\"path\":\"img1.png\"}")};
    const call2 = [_]ToolCall{toolCall("img_2", "read_file", "{\"path\":\"img2.png\"}")};
    const call3 = [_]ToolCall{toolCall("img_3", "read_file", "{\"path\":\"img3.png\"}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &call1 },
        .{ .tool_calls = &call2 },
        .{ .tool_calls = &call3 },
        .{ .content = "Saw the image once vision resolved." },
    });
    defer gateway.deinit();

    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.default_model_capabilities = .{ .context_window = 262_144, .image_input_support = .unknown };
    hooks.capability_sequence = &.{
        .{ .context_window = 262_144, .image_input_support = .unknown },
        .{
            .context_window = 262_144,
            .supports_vision = true,
            .supports_file_input = true,
            .image_input_support = .native,
        },
    };
    hooks.execute_delegate = .{ .ctx = &image_tool_ctx, .run = ImageReadTool.execute };

    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 6;
    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    // Step 0 has no tool images -> 0 queries.
    // Step 1 sees img_1 -> query #1 returns .unknown (must NOT latch, must NOT send image_url).
    // Step 2 sees tool images -> query #2 returns .native (latches, sends image_url).
    // Step 3 already latched at .native -> no 3rd query, still sends image_url.
    try std.testing.expectEqual(@as(usize, 2), hooks.capability_queries.items.len);
    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectBodyNotContains(&gateway, 1, "\"type\":\"image_url\"");
    try expectBodyContains(&gateway, 2, "\"type\":\"image_url\"");
    try expectBodyContains(&gateway, 2, "data:image/png;base64,aW1hZ2U=");
    try expectBodyContains(&gateway, 3, "\"type\":\"image_url\"");
    try std.testing.expectEqualStrings("Saw the image once vision resolved.", hooks.finish_assistant_text.?);
}
