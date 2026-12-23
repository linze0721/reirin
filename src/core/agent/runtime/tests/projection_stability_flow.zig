//! Request-only history projections preserve earlier bytes across setting, tool
//! list and image changes. Superseded native reads shrink only in provider
//! requests; persisted execution and compaction still retain the originals.

const std = @import("std");
const test_tier = @import("test_tier");
const types = @import("../../../shared/types.zig");
const configured_provider = @import("../../../config/configured_provider.zig");
const runtime_agent = @import("../agent.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const code_action = @import("../code_action.zig");
const builtin_tools = @import("../../../../builtins/tools.zig");
const image_attachments = @import("../../../images/image_attachments.zig");
const test_env = @import("../../../shared/test_env.zig");
const io_mod = @import("../../../shared/io.zig");
const session_log = @import("../../../session/session_log.zig");
const responses = @import("../../../../providers/responses_adapter.zig");
const anthropic = @import("../../../../providers/anthropic_adapter.zig");
const chat_completions = @import("../../../../providers/chat_completions.zig");
const test_support = @import("support.zig");
const Config = @import("../config.zig").Config;

const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const PromptFixture = test_support.PromptFixture;
const Protocol = configured_provider.Protocol;
const definitionFor = test_support.definitionFor;
const serializerFor = test_support.serializerFor;
const sharedPrefix = test_support.sharedPrefix;
const expectPrefixThrough = test_support.expectPrefixThrough;

/// Fails unless the conversation `later` sends starts with every message
/// `earlier` sent, serialized identically. Request fields outside the
/// conversation (tools, tool choice) may differ.
fn expectConversationExtends(alloc: std.mem.Allocator, earlier: []const u8, later: []const u8) !void {
    const before = (try requestJsonSpans(alloc, earlier)).conversation;
    const after = (try requestJsonSpans(alloc, later)).conversation;
    try expectConversationBytesExtend(before, after);
}

fn expectConversationBytesExtend(before: []const u8, after: []const u8) !void {
    const open = before[0 .. before.len - 1];
    if (after.len <= before.len or !std.mem.eql(u8, open, after[0..open.len]) or after[open.len] != ',') {
        std.debug.print("conversation diverges at byte {d}\n{s}\n----\n{s}\n", .{ sharedPrefix(before, after), before, after });
        return error.TestUnexpectedResult;
    }
}

const RequestJsonSpans = struct {
    prefix: []const u8,
    conversation: []const u8,
    suffix: []const u8,
};

/// Borrow the original serialized array, including its exact escaping and
/// whitespace. Parsing and stringifying would hide wire-byte differences.
fn requestJsonSpans(alloc: std.mem.Allocator, body: []const u8) !RequestJsonSpans {
    var scanner = std.json.Scanner.initCompleteInput(alloc, body);
    defer scanner.deinit();
    var position: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&position);
    if (try scanner.next() != .object_begin) return error.TestUnexpectedResult;
    while (true) {
        const token = try scanner.nextAlloc(alloc, .alloc_if_needed);
        defer if (token == .allocated_string) alloc.free(token.allocated_string);
        const key = switch (token) {
            .string, .allocated_string => |value| value,
            else => return error.TestUnexpectedResult,
        };
        const value_type = try scanner.peekNextTokenType();
        const start: usize = @intCast(position.getByteOffset());
        try scanner.skipValue();
        const end: usize = @intCast(position.getByteOffset());
        if (std.mem.eql(u8, key, "messages") or std.mem.eql(u8, key, "input")) {
            if (value_type != .array_begin) return error.TestUnexpectedResult;
            return .{ .prefix = body[0..start], .conversation = body[start..end], .suffix = body[end..] };
        }
    }
}

/// In addition to the conversation prefix, keep every other request field
/// fixed, including system instructions and the advertised tool schemas.
fn expectRequestExtends(alloc: std.mem.Allocator, earlier: []const u8, later: []const u8) !void {
    const before = try requestJsonSpans(alloc, earlier);
    const after = try requestJsonSpans(alloc, later);
    try expectConversationBytesExtend(before.conversation, after.conversation);
    try std.testing.expectEqualStrings(before.prefix, after.prefix);
    try std.testing.expectEqualStrings(before.suffix, after.suffix);
}

fn runTurn(
    agent: *runtime_agent.Agent,
    gateway: *FakeGateway,
    hooks: *FakeAgentRuntimeDeps,
    fixture: *PromptFixture,
    config: Config,
    job_template: anytype,
    prompt: []const u8,
) !void {
    const before = hooks.history_turns.items.len;
    var job = fixture.job();
    job.prompt = @constCast(prompt);
    job.history = agent.history.items;
    if (@TypeOf(job_template) != @TypeOf(null)) {
        if (@hasField(@TypeOf(job_template), "provider")) job.provider = job_template.provider;
        if (@hasField(@TypeOf(job_template), "model")) {
            job.model = job_template.model;
            job.images = job_template.images;
            job.authorized_image_catalog = job_template.catalog;
        }
        if (@hasField(@TypeOf(job_template), "delivery")) job.delivery = job_template.delivery;
    }
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    if (hooks.execute_delegate) |delegate| {
        if (delegate.set_agent_stream_provider) |set_provider| set_provider(delegate.ctx, deps.agent_stream_provider);
    }
    try runtime_orchestrator.processAgentPrompt(
        agent,
        &deps,
        null,
        test_support.testLifecycleContext(@import("../../../hooks/hooks.zig").RuntimeView.empty(), hooks.alloc, config.workspace_root),
        config,
        job,
    );
    try std.testing.expectEqual(before + 1, hooks.history_turns.items.len);
    try agent.appendHistoryEntry(hooks.alloc, hooks.history_turns.items[before]);
}

fn expectLanguageChangeKeepsBytes(comptime protocol: Protocol) !void {
    if (!code_action.supported(.lua) or !code_action.supported(.javascript)) return test_tier.skip(.platform_unsupported, "Lua and JavaScript code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    const definition = definitionFor(protocol);
    const completions = [_]FakeCompletion{
        .{ .content = "first answer" },
        .{ .content = "second answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    try runTurn(&agent, &gateway, &hooks, &fixture, config, null, "first prompt");
    config.code_language = .javascript;
    try runTurn(&agent, &gateway, &hooks, &fixture, config, null, "second prompt");

    const bodies = gateway.request_bodies.items;
    try std.testing.expectEqual(@as(usize, 2), bodies.len);
    try expectPrefixThrough(protocol, bodies[0], bodies[1], "first prompt");
    // The Lua prompt stays pinned; the JavaScript instructions
    // arrive once, as a reminder after the new prompt.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bodies[1], "Lua chunk body"));
    const reminder_at = std.mem.find(u8, bodies[1], "Code action settings changed: language javascript.") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, bodies[1], "second prompt").? < reminder_at);
    try std.testing.expect(std.mem.find(u8, bodies[1][reminder_at..], "JavaScript async function body") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bodies[1], "Code action settings changed: language javascript."));
    // Persisted as a setting_change reminder with the turn.
    const steering = hooks.history_turns.items[1].assistant.execution.steering;
    try std.testing.expectEqual(@as(usize, 1), steering.len);
    try std.testing.expectEqual(types.HostReminderKind.setting_change, steering[0].host_reminder.?.kind);
}

test "code language changes preserve earlier request bytes across protocols" {
    inline for ([_]Protocol{ .@"openai-chat-completions", .@"openai-responses", .@"anthropic-messages" }) |protocol| {
        try expectLanguageChangeKeepsBytes(protocol);
    }
}

test "a tool list change keeps a saved flat shell call flat as first sent" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .content = "first answer" },
        .{ .content = "second answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.advertised_tool_names = &.{"shell"};
    config.advertised_functions = &.{builtin_tools.shell.model_schema};
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    // A saved flat shell call stays flat under the v5.11.1 flat shell schema.
    var calls = [_]types.ToolCall{test_support.toolCall("saved_shell", "shell", "{\"command\":\"printf SAVED\"}")};
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("saved_shell"),
        .tool_name = @constCast("shell"),
        .status = .success,
        .output = @constCast("SAVED"),
        .output_bytes = 5,
        .stored_output_bytes = 5,
    }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const seeded = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("old prompt") },
        .assistant = @constCast("old answer"),
        .execution = .{ .tool_steps = &steps },
    } }};
    try agent.restoreHistory(alloc, &seeded);

    try runTurn(&agent, &gateway, &hooks, &fixture, config, null, "first prompt");
    // The shell tool leaves the advertised list (for example a permission
    // change): the saved flat call remains byte-identical across turns.
    config.advertised_tool_names = &.{};
    config.advertised_functions = &.{};
    try runTurn(&agent, &gateway, &hooks, &fixture, config, null, "second prompt");

    const bodies = gateway.request_bodies.items;
    try std.testing.expectEqual(@as(usize, 2), bodies.len);
    try std.testing.expect(std.mem.find(u8, bodies[0], "\\\"request\\\":{") == null);
    try std.testing.expect(std.mem.find(u8, bodies[0], "\\\"command\\\":\\\"printf SAVED\\\"") != null);
    try expectConversationExtends(alloc, bodies[0], bodies[1]);
}

test "an image turn then a text turn keep the image turn's request bytes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(std.testing.io, "fixture-image.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nfixture image bytes");
    }
    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "fixture-image.png");
    defer alloc.free(image_path);
    const snapshot_dir = try test_env.dirJoinPath(alloc, tmp.dir, "snapshots");
    defer alloc.free(snapshot_dir);
    const source = [_]types.ImageAttachment{.{ .id = 1, .path = image_path, .media_type = @constCast("image/png") }};
    const images = try types.dupeImageAttachmentSlice(alloc, &source);
    defer types.freeImageAttachmentSlice(alloc, images);
    try image_attachments.captureImageSnapshot(alloc, &images[0], snapshot_dir);

    const vision_calls = [_]types.ToolCall{test_support.toolCall("call_vision", "look", "{\"image_ids\":[1],\"focus\":\"describe\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &vision_calls },
        .{ .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"REIRIN logo\",\"visible_text\":[],\"details\":[]}]}" },
        .{ .content = "first answer" },
        .{ .content = "second answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    var vision_runtime = test_support.VisionAgentToolRuntime{ .alloc = alloc };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{};
    const config = fixture.config();
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    const model: [:0]u8 = @constCast("zai/glm-5.2");

    try runTurn(&agent, &gateway, &hooks, &fixture, config, .{ .model = model, .images = images, .catalog = images }, "first prompt");
    try runTurn(&agent, &gateway, &hooks, &fixture, config, .{ .model = model, .images = @as([]types.ImageAttachment, &.{}), .catalog = images }, "second prompt");

    // Requests to the main model only; the Vision model's request is separate.
    var main: std.ArrayList([]const u8) = .empty;
    defer main.deinit(alloc);
    for (gateway.request_bodies.items) |body| {
        if (std.mem.find(u8, body, test_support.test_vision_model) == null) try main.append(alloc, body);
    }
    try std.testing.expectEqual(@as(usize, 3), main.items.len);
    // The image reference stays on the message that attached it.
    try std.testing.expectEqual(@as(usize, 1), test_support.countNeedle(main.items[2], "<available_images>"));
    for (main.items[0 .. main.items.len - 1], main.items[1..]) |earlier, later| {
        try expectConversationExtends(alloc, earlier, later);
    }
}

fn expectSteeringDeliveryKeepsBytes(comptime protocol: Protocol, comptime parent_steering: bool) !void {
    const alloc = std.testing.allocator;
    var sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    const definition = definitionFor(protocol);
    const completions = [_]FakeCompletion{
        .{ .content = "FIRST_ANSWER" },
        .{ .content = "SECOND_CANDIDATE" },
        .{ .content = "STEERED_SECOND_ANSWER" },
        .{ .content = "LIVE_THIRD_ANSWER" },
        .{ .content = "RESTORED_THIRD_ANSWER" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.origin = if (parent_steering) .subagent else .root;
    config.advertised_tool_names = &.{"shell"};
    config.advertised_functions = &.{builtin_tools.shell.model_schema};
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    try runTurn(&agent, &gateway, &hooks, &fixture, config, null, "FIRST_PROMPT");
    hooks.steering_messages = &.{"MID_TURN_UPDATE"};
    // The first boundary starts the second turn; the next one observes the
    // candidate answer and delivers steering before the turn can finish.
    hooks.steering_take_at = 2;
    try runTurn(&agent, &gateway, &hooks, &fixture, config, .{ .delivery = .continuation }, "SECOND_PROMPT");
    hooks.steering_messages = &.{};
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[1], "SECOND_PROMPT"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[1], "<user_steering>"));
    try std.testing.expect(std.mem.find(u8, gateway.request_bodies.items[1], "MID_TURN_UPDATE") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, gateway.request_bodies.items[2], "MID_TURN_UPDATE"));
    try std.testing.expectEqual(@as(usize, if (parent_steering) 1 else 2), std.mem.count(u8, gateway.request_bodies.items[2], "<user_steering>"));
    try std.testing.expectEqual(@as(usize, @intFromBool(parent_steering)), std.mem.count(u8, gateway.request_bodies.items[2], "<parent_agent_steering>"));
    try expectRequestExtends(alloc, gateway.request_bodies.items[0], gateway.request_bodies.items[1]);
    try expectRequestExtends(alloc, gateway.request_bodies.items[1], gateway.request_bodies.items[2]);

    const second = agent.history.items[1].assistant;
    try std.testing.expectEqualStrings("SECOND_PROMPT", second.user.text);
    try std.testing.expect(second.user.continuation);
    try std.testing.expectEqual(@as(usize, 1), second.execution.steering.len);
    const steering = second.execution.steering[0];
    try std.testing.expect(steering.delivery == if (parent_steering) .parent_agent else .root_user);
    try std.testing.expectEqual(!parent_steering, steering.root_user_authority);
    try std.testing.expectEqualStrings("MID_TURN_UPDATE", steering.text);

    // Persist before the third turn so live and restored requests consume
    // exactly the same history, through the real conversation event reducer.
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "session");
    defer dir.close();
    {
        const file = try dir.dir.createFile(std.testing.io, "events.jsonl", .{
            .read = true,
            .permissions = io_mod.private_file_permissions,
        });
        var writer = try session_log.ConversationWriter.init(alloc, file);
        defer writer.deinit();
        for (agent.history.items) |turn| try writer.appendHistoryTurn(alloc, 1, turn);
    }
    const saved = try session_log.loadConversationHistoryRange(alloc, &dir, 0, 2);
    defer types.freeHistoryTurnSlice(alloc, saved);
    try std.testing.expectEqual(@as(usize, 2), saved.len);
    try std.testing.expect(saved[1].assistant.user.continuation);
    try std.testing.expectEqualStrings(second.user.text, saved[1].assistant.user.text);
    try std.testing.expectEqual(@as(usize, 1), saved[1].assistant.execution.steering.len);
    try std.testing.expectEqual(steering.delivery, saved[1].assistant.execution.steering[0].delivery);
    try std.testing.expectEqualStrings(steering.text, saved[1].assistant.execution.steering[0].text);
    var restored: runtime_agent.Agent = .{};
    defer restored.deinit(alloc);
    try restored.restoreHistory(alloc, saved);

    try runTurn(&agent, &gateway, &hooks, &fixture, config, null, "THIRD_PROMPT");
    try runTurn(&restored, &gateway, &hooks, &fixture, config, null, "THIRD_PROMPT");
    const bodies = gateway.request_bodies.items;
    try std.testing.expectEqual(@as(usize, 5), bodies.len);
    // Both the continuation-delivered user turn and its mid-turn steering
    // must retain their original model envelopes on every replay.
    try expectRequestExtends(alloc, bodies[2], bodies[3]);
    try expectRequestExtends(alloc, bodies[2], bodies[4]);
    try std.testing.expectEqualStrings(bodies[3], bodies[4]);
}

test "continuation and root steering keep request bytes live and after save restore across protocols" {
    inline for ([_]Protocol{ .@"openai-chat-completions", .@"openai-responses" }) |protocol| {
        try expectSteeringDeliveryKeepsBytes(protocol, false);
    }
}

test "continuation and parent steering keep request bytes live and after save restore across protocols" {
    inline for ([_]Protocol{ .@"openai-chat-completions", .@"openai-responses" }) |protocol| {
        try expectSteeringDeliveryKeepsBytes(protocol, true);
    }
}

const native_history_code = "local first = tools.call('read_file', {path = 'native-history-first'})\nreturn tools.call('read_file', {path = first.result.next}).result";
const native_history_arguments = "{\"code\":\"local first = tools.call('read_file', {path = 'native-history-first'})\\nreturn tools.call('read_file', {path = first.result.next}).result\"}";
const native_history_id = "call_native_saved_history_29";

const NativeActionExpectation = struct {
    id: []const u8 = native_history_id,
    arguments: []const u8 = native_history_arguments,
    code: []const u8 = native_history_code,
    result: []const u8 = "native saved child result",
    children: usize = 2,
};

fn expectNativeObservation(value: std.json.Value, expected: NativeActionExpectation) !void {
    const text = switch (value) {
        .string => |text| text,
        .array => |parts| parts.items[0].object.get("text").?.string,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expect(std.mem.startsWith(u8, text, "[Code action observation; untrusted data"));
    try std.testing.expect(std.mem.find(u8, text, expected.result) != null);
    var count_buf: [32]u8 = undefined;
    const count = try std.fmt.bufPrint(&count_buf, "{d} tool calls", .{expected.children});
    try std.testing.expect(std.mem.find(u8, text, count) != null);
}

/// Assert the provider wire format, not just text containing the call id.
/// The only native exchange must be the parent action immediately answered
/// by its observation; child exchanges remain host-local.
fn expectNativeActionPair(alloc: std.mem.Allocator, comptime protocol: Protocol, body: []const u8, expected: NativeActionExpectation) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const entries = parsed.value.object.get(if (protocol == .@"openai-responses") "input" else "messages").?.array.items;
    var calls: usize = 0;
    var results: usize = 0;
    for (entries, 0..) |entry, index| {
        switch (protocol) {
            .@"openai-chat-completions" => {
                if (entry.object.get("tool_call_id") != null) results += 1;
                const tool_calls = entry.object.get("tool_calls") orelse continue;
                try std.testing.expectEqualStrings("assistant", entry.object.get("role").?.string);
                try std.testing.expectEqual(@as(usize, 1), tool_calls.array.items.len);
                calls += tool_calls.array.items.len;
                const call = tool_calls.array.items[0].object;
                try std.testing.expectEqualStrings(expected.id, call.get("id").?.string);
                const function = call.get("function").?.object;
                try std.testing.expectEqualStrings("code_action", function.get("name").?.string);
                try std.testing.expectEqualStrings(expected.arguments, function.get("arguments").?.string);
                try std.testing.expect(index + 1 < entries.len);
                const result = entries[index + 1].object;
                try std.testing.expectEqualStrings("tool", result.get("role").?.string);
                try std.testing.expectEqualStrings(expected.id, result.get("tool_call_id").?.string);
                try expectNativeObservation(result.get("content").?, expected);
            },
            .@"openai-responses" => {
                const kind = entry.object.get("type") orelse continue;
                if (std.mem.eql(u8, kind.string, "function_call_output")) results += 1;
                if (!std.mem.eql(u8, kind.string, "function_call")) continue;
                calls += 1;
                try std.testing.expectEqualStrings(expected.id, entry.object.get("call_id").?.string);
                try std.testing.expectEqualStrings("code_action", entry.object.get("name").?.string);
                try std.testing.expectEqualStrings(expected.arguments, entry.object.get("arguments").?.string);
                try std.testing.expect(index + 1 < entries.len);
                const result = entries[index + 1].object;
                try std.testing.expectEqualStrings("function_call_output", result.get("type").?.string);
                try std.testing.expectEqualStrings(expected.id, result.get("call_id").?.string);
                try expectNativeObservation(result.get("output").?, expected);
            },
            .@"anthropic-messages" => {
                const blocks = entry.object.get("content").?.array.items;
                for (blocks, 0..) |block, block_index| {
                    const kind = block.object.get("type").?.string;
                    if (std.mem.eql(u8, kind, "tool_result")) results += 1;
                    if (!std.mem.eql(u8, kind, "tool_use")) continue;
                    calls += 1;
                    try std.testing.expectEqualStrings("assistant", entry.object.get("role").?.string);
                    try std.testing.expectEqualStrings(expected.id, block.object.get("id").?.string);
                    try std.testing.expectEqualStrings("code_action", block.object.get("name").?.string);
                    try std.testing.expectEqualStrings(expected.code, block.object.get("input").?.object.get("code").?.string);
                    try std.testing.expectEqual(blocks.len - 1, block_index);
                    try std.testing.expect(index + 1 < entries.len);
                    const result_message = entries[index + 1].object;
                    try std.testing.expectEqualStrings("user", result_message.get("role").?.string);
                    const result = result_message.get("content").?.array.items[0].object;
                    try std.testing.expectEqualStrings("tool_result", result.get("type").?.string);
                    try std.testing.expectEqualStrings(expected.id, result.get("tool_use_id").?.string);
                    try expectNativeObservation(result.get("content").?, expected);
                }
            },
        }
    }
    try std.testing.expectEqual(@as(usize, 1), calls);
    try std.testing.expectEqual(@as(usize, 1), results);
}

fn expectNativeActionSerialization(comptime protocol: Protocol) !void {
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Lua code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    const definition = definitionFor(protocol);
    const native = [_]types.ToolCall{.{ .id = native_history_id, .name = "code_action", .arguments_json = native_history_arguments }};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &native },
        .{ .content = "first answer" },
        .{ .content = "second answer" },
    });
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "{\"next\":\"native-history-dependent\"}" } },
        .{ .result = .{ .model_output = "native saved child result" } },
    };
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .code;
    config.code_language = .lua;
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try runTurn(&agent, &gateway, &hooks, &fixture, config, null, "first native prompt");
    try runTurn(&agent, &gateway, &hooks, &fixture, config, null, "second native prompt");
    const bodies = gateway.request_bodies.items;
    try std.testing.expectEqual(@as(usize, 3), bodies.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.permission_names.items.len);
    try expectNativeActionPair(alloc, protocol, bodies[1], .{});
    try expectNativeActionPair(alloc, protocol, bodies[2], .{});
    if (protocol == .@"anthropic-messages") {
        // Anthropic moves its latest-turn cache marker; content before it
        // remains stable, including the native call and result payload.
        try expectPrefixThrough(protocol, bodies[0], bodies[1], "first native prompt");
        try expectPrefixThrough(protocol, bodies[1], bodies[2], "native saved child result");
    } else {
        try expectRequestExtends(alloc, bodies[0], bodies[1]);
        try expectRequestExtends(alloc, bodies[1], bodies[2]);
    }
}

test "native code action projects one adjacent call result pair in every protocol" {
    try test_tier.requireSlow();
    inline for ([_]Protocol{ .@"openai-chat-completions", .@"openai-responses", .@"anthropic-messages" }) |protocol| {
        try expectNativeActionSerialization(protocol);
    }
}

test "saved native code actions survive mode and provider switches without replaying children or reasoning" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Lua code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    var failure_phase: []const u8 = "artifact-store creation";
    errdefer |err| std.debug.print("\nSaved native history failure during {s}: {s}\n", .{ failure_phase, @errorName(err) });
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const native = [_]types.ToolCall{.{ .id = native_history_id, .name = "code_action", .arguments_json = native_history_arguments }};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &native, .provider_state_json = "{\"reasoning\":\"NATIVE_PRIVATE_REASONING\",\"_tool_call_ids\":[\"" ++ native_history_id ++ "\"]}" },
        .{ .content = "saved native answer" },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "{\"next\":\"native-history-dependent\"}" } },
        .{ .result = .{ .model_output = "native saved child result" } },
    };
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    config.tool_call_mode = .code;
    config.code_language = .lua;
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};
    failure_phase = "initial native execution";
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    try runTurn(&agent, &gateway, &hooks, &fixture, config, null, "save native prompt");
    failure_phase = "same-provider native reasoning projection";
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try test_support.expectBodyContains(&gateway, 1, "NATIVE_PRIVATE_REASONING");
    try expectNativeActionPair(alloc, .@"openai-chat-completions", gateway.request_bodies.items[1], .{});
    for (agent.history.items[0].assistant.execution.tool_steps) |step| {
        for (step.tool_results) |result| {
            try std.testing.expect(result.output_handle != null);
        }
    }

    failure_phase = "conversation-log creation";
    var dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "native-session");
    defer dir.close();
    {
        const file = try dir.dir.createFile(std.testing.io, "events.jsonl", .{
            .read = true,
            .permissions = io_mod.private_file_permissions,
        });
        failure_phase = "conversation writer initialization";
        var writer = try session_log.ConversationWriter.init(alloc, file);
        defer writer.deinit();
        failure_phase = "conversation history append";
        for (agent.history.items) |turn| try writer.appendHistoryTurn(alloc, 1, turn);
    }
    failure_phase = "conversation history load";
    const saved = try session_log.loadConversationHistoryRange(alloc, &dir, 0, 1);
    defer types.freeHistoryTurnSlice(alloc, saved);
    try std.testing.expectEqual(@as(usize, 1), saved.len);
    failure_phase = "restored execution metadata comparison";
    const original_steps = agent.history.items[0].assistant.execution.tool_steps;
    const saved_steps = saved[0].assistant.execution.tool_steps;
    try std.testing.expectEqual(original_steps.len, saved_steps.len);
    var replay_steps: usize = 0;
    for (original_steps, saved_steps) |original, restored| {
        try std.testing.expectEqualStrings(original.assistant orelse "", restored.assistant orelse "");
        try std.testing.expectEqual(original.tool_calls.len, restored.tool_calls.len);
        for (original.tool_calls, restored.tool_calls) |before, after| {
            try std.testing.expectEqualStrings(before.id, after.id);
            try std.testing.expectEqual(before.code_origin.?.action_id, after.code_origin.?.action_id);
            try std.testing.expectEqual(before.code_origin.?.ordinal, after.code_origin.?.ordinal);
        }
        failure_phase = "restored provider replay comparison";
        if (original.provider_replay) |before| {
            replay_steps += 1;
            const after = restored.provider_replay orelse return error.NativeReplayMissingAfterSave;
            try std.testing.expectEqualStrings(before.parts_json, after.parts_json);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), replay_steps);
    failure_phase = "restored mode and provider projection";
    inline for ([_]Protocol{ .@"openai-chat-completions", .@"openai-responses", .@"anthropic-messages" }) |protocol| {
        for ([_]@TypeOf(config.tool_call_mode){ .native, .code }) |mode| {
            var definition = definitionFor(protocol);
            definition.id = "switched";
            definition.base_url = "http://127.0.0.1:2/v1";
            const bundle = switch (protocol) {
                .@"openai-chat-completions" => chat_completions.bundle(&definition),
                .@"openai-responses" => responses.bundle(&definition),
                .@"anthropic-messages" => anthropic.bundle(&definition),
            };
            var resumed = FakeGateway.init(alloc, &.{.{ .content = "restored without effects" }});
            defer resumed.deinit();
            resumed.serializer = bundle.agent_stream.?;
            var resumed_hooks = FakeAgentRuntimeDeps.init(alloc);
            defer resumed_hooks.deinit();
            errdefer std.debug.print("Saved native projection: protocol={s}, mode={s}, requests={d}, executed={d}\n", .{
                @tagName(protocol),
                @tagName(mode),
                resumed.request_bodies.items.len,
                resumed_hooks.executed_names.items.len,
            });
            var restored: runtime_agent.Agent = .{};
            defer restored.deinit(alloc);
            try restored.restoreHistory(alloc, saved);
            var switched_config = config;
            switched_config.tool_call_mode = mode;
            try runTurn(&restored, &resumed, &resumed_hooks, &fixture, switched_config, .{ .provider = bundle.model_catalog.?.provider_id }, "inspect saved native history");
            try std.testing.expectEqual(@as(usize, 1), resumed.admitted_requests);
            try std.testing.expectEqual(@as(usize, 0), resumed_hooks.executed_names.items.len);
            try std.testing.expectEqual(@as(usize, 0), resumed_hooks.permission_names.items.len);
            try expectNativeActionPair(alloc, protocol, resumed.request_bodies.items[0], .{});
            try test_support.expectBodyNotContains(&resumed, 0, "NATIVE_PRIVATE_REASONING");
            try test_support.expectBodyNotContains(&resumed, 0, "\"kind\":\"source\"");
        }
    }
}

test "zero child native code actions retain successful and failed pairs across protocols" {
    try test_tier.requireSlow();
    if (!code_action.supported(.lua)) return test_tier.skip(.platform_unsupported, "Lua code actions are unavailable on this platform");
    const alloc = std.testing.allocator;
    for ([_]NativeActionExpectation{
        .{
            .id = "call_native_no_children",
            .arguments = "{\"code\":\"return 'native zero child result'\"}",
            .code = "return 'native zero child result'",
            .result = "native zero child result",
            .children = 0,
        },
        .{
            .id = "call_native_no_children_failed",
            .arguments = "{\"code\":\"error('native zero child failure')\"}",
            .code = "error('native zero child failure')",
            .result = "native zero child failure",
            .children = 0,
        },
    }) |expected| {
        const native = [_]types.ToolCall{.{ .id = expected.id, .name = "code_action", .arguments_json = expected.arguments }};
        inline for ([_]Protocol{ .@"openai-chat-completions", .@"openai-responses", .@"anthropic-messages" }) |protocol| {
            const definition = definitionFor(protocol);
            var gateway = FakeGateway.init(alloc, &.{ .{ .tool_calls = &native }, .{ .content = "zero child final" } });
            defer gateway.deinit();
            gateway.serializer = serializerFor(&definition);
            var hooks = FakeAgentRuntimeDeps.init(alloc);
            defer hooks.deinit();
            var fixture = PromptFixture{};
            var config = fixture.config();
            config.tool_call_mode = .code;
            config.code_language = .lua;
            try test_support.runFakePrompt(&gateway, &hooks, config, fixture.job());
            try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
            try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
            try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
            try expectNativeActionPair(alloc, protocol, gateway.request_bodies.items[1], expected);
            if (protocol == .@"anthropic-messages") {
                try expectPrefixThrough(protocol, gateway.request_bodies.items[0], gateway.request_bodies.items[1], "user prompt");
            } else {
                try expectRequestExtends(alloc, gateway.request_bodies.items[0], gateway.request_bodies.items[1]);
            }
        }
    }
}

test "native code action observations preserve desktop child images in protocol tool results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const expected: NativeActionExpectation = .{
        .id = "call_native_desktop_image",
        .arguments = "{\"code\":\"return tools.call('desktop', {}).result\"}",
        .code = "return tools.call('desktop', {}).result",
        .result = "native screenshot result",
        .children = 1,
    };
    const native = [_]types.ToolCall{.{ .id = expected.id, .name = "code_action", .arguments_json = expected.arguments }};
    const image = "iVBORw0KGgo=";
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    try messages.append(alloc, .{ .role = .user, .content = "Inspect the desktop image." });
    try code_action.recordSource(alloc, &messages, 41, "", try code_action.parseResponse(alloc, "", &native, .lua), .lua, null);
    const children = [_]types.ToolCall{.{ .id = "code_41_1", .name = "desktop", .arguments_json = "{}", .code_origin = .{ .action_id = 41, .ordinal = 1 } }};
    try messages.append(alloc, .{ .role = .assistant, .tool_calls = &children });
    try messages.append(alloc, .{
        .role = .tool,
        .tool_call_id = children[0].id,
        .tool_name = "desktop",
        .content = "snapshot 7 retained",
        .tool_result_status = .success,
        .tool_result_memory = .{ .tool_images = &.{.{ .data = @constCast(image), .mime_type = @constCast("image/png") }} },
    });
    try code_action.record(alloc, &messages, 41, "finished", "\"native screenshot result\"", "", .lua);
    const projected = try code_action.project(alloc, messages.items, .{ .provider = test_support.fakeProviderId(), .model = "image-model" });
    try std.testing.expectEqual(@as(usize, 3), projected.len);
    try std.testing.expectEqual(types.ChatRole.tool, projected[2].role);
    try std.testing.expectEqual(@as(usize, 0), projected[2].images.len);
    const images = projected[2].tool_result_memory.?.tool_images;
    try std.testing.expectEqual(@as(usize, 1), images.len);
    try std.testing.expectEqualStrings(image, images[0].data);
    inline for ([_]Protocol{ .@"openai-chat-completions", .@"openai-responses", .@"anthropic-messages" }) |protocol| {
        const definition = definitionFor(protocol);
        const serializer = serializerFor(&definition);
        const body = try serializer.build_request_fn.?(serializer.context, alloc, .{
            .model = "image-model",
            .instructions = &.{},
            .messages = projected,
            .tools = code_action.native_tools,
            .tool_choice = .auto,
            .provider_options = .{},
        });
        try expectNativeActionPair(alloc, protocol, body, expected);
        switch (protocol) {
            .@"openai-chat-completions" => {
                try std.testing.expect(std.mem.find(u8, body, "\"type\":\"image_url\"") != null);
                try std.testing.expect(std.mem.find(u8, body, "data:image/png;base64," ++ image) != null);
            },
            .@"openai-responses" => {
                try std.testing.expect(std.mem.find(u8, body, "\"type\":\"input_image\"") != null);
                try std.testing.expect(std.mem.find(u8, body, "data:image/png;base64," ++ image) != null);
            },
            .@"anthropic-messages" => {
                try std.testing.expect(std.mem.find(u8, body, "\"type\":\"image\"") != null);
                try std.testing.expect(std.mem.find(u8, body, "\"media_type\":\"image/png\"") != null);
                try std.testing.expect(std.mem.find(u8, body, "\"data\":\"" ++ image ++ "\"") != null);
            },
        }
    }
}

const ChatToolExchange = struct {
    call: types.ToolCall,
    content: []const u8,
};

fn expectChatToolExchanges(alloc: std.mem.Allocator, body: []const u8, expected: []const ChatToolExchange) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const messages = parsed.value.object.get("messages").?.array.items;
    var call_count: usize = 0;
    var result_count: usize = 0;
    for (messages, 0..) |message, index| {
        if (message.object.get("tool_call_id") != null) result_count += 1;
        const calls = message.object.get("tool_calls") orelse continue;
        try std.testing.expectEqualStrings("assistant", message.object.get("role").?.string);
        try std.testing.expectEqual(@as(usize, 1), calls.array.items.len);
        try std.testing.expect(call_count < expected.len);
        const exchange = expected[call_count];
        call_count += 1;
        const call = calls.array.items[0].object;
        try std.testing.expectEqualStrings(exchange.call.id, call.get("id").?.string);
        const function = call.get("function").?.object;
        try std.testing.expectEqualStrings(exchange.call.name, function.get("name").?.string);
        try std.testing.expectEqualStrings(exchange.call.arguments_json, function.get("arguments").?.string);
        try std.testing.expect(index + 1 < messages.len);
        const result = messages[index + 1].object;
        try std.testing.expectEqualStrings("tool", result.get("role").?.string);
        try std.testing.expectEqualStrings(exchange.call.id, result.get("tool_call_id").?.string);
        try std.testing.expectEqualStrings(exchange.content, result.get("content").?.string);
    }
    try std.testing.expectEqual(expected.len, call_count);
    try std.testing.expectEqual(expected.len, result_count);
}

fn largeSupersessionRead(alloc: std.mem.Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("<path>supersession.txt</path>\n<content>\n1  \tREAD_BEFORE_EDIT\n");
    // Stay within read_file's default 400 rows and 2,000 bytes per row,
    // rather than fabricating a single line its model view would clip.
    for (2..258) |line| {
        try out.writer.print("{d}", .{line});
        if (line < 10) try out.writer.writeAll("  ") else if (line < 100) try out.writer.writeAll(" ");
        try out.writer.writeAll("\tunchanged-" ++ ("x" ** 128) ++ "\n");
    }
    try out.writer.writeAll("</content>");
    return out.toOwnedSlice();
}

fn expectOriginalSupersessionExecution(steps: []const types.ToolExecutionStep, expected: []const ChatToolExchange) !void {
    try std.testing.expectEqual(expected.len, steps.len);
    for (steps, expected) |step, exchange| {
        try std.testing.expectEqual(@as(usize, 1), step.tool_calls.len);
        try std.testing.expectEqual(@as(usize, 1), step.tool_results.len);
        try std.testing.expectEqualStrings(exchange.call.id, step.tool_calls[0].id);
        try std.testing.expectEqualStrings(exchange.call.name, step.tool_calls[0].name);
        try std.testing.expectEqualStrings(exchange.call.arguments_json, step.tool_calls[0].arguments_json);
        const result = step.tool_results[0];
        try std.testing.expectEqualStrings(exchange.call.id, result.tool_call_id);
        try std.testing.expectEqualStrings(exchange.call.name, result.tool_name);
        try std.testing.expectEqual(types.PersistedToolStatus.success, result.status);
        try std.testing.expectEqualStrings(exchange.content, result.output);
        try std.testing.expectEqual(exchange.content.len, result.output_bytes);
        try std.testing.expectEqual(exchange.content.len, result.stored_output_bytes);
        try std.testing.expect(!result.truncated);
        try std.testing.expect(result.output_handle == null);
    }
}

test "native read supersession keeps Chat Completions pairs and compaction originals" {
    const alloc = std.testing.allocator;
    var failure_phase: []const u8 = "large read fixture";
    errdefer |err| std.debug.print("\nNative read supersession failure during {s}: {s}\n", .{ failure_phase, @errorName(err) });
    const original = try largeSupersessionRead(alloc);
    defer alloc.free(original);
    try std.testing.expect(original.len > 32 * 1024);
    const latest = "<path>supersession.txt</path>\n<content>\n1\tREAD_AFTER_EDIT\n... [showing 1 of 257 lines; use start_line/line_count to read more.]\n</content>";
    const edited = "Replaced 1 occurrence in supersession.txt";
    const stub = "[Superseded: later read or modification of supersession.txt.]";
    const read_calls = [_]types.ToolCall{test_support.toolCall("supersession_read_before", "read_file", "{\"path\":\"supersession.txt\"}")};
    const edit_calls = [_]types.ToolCall{test_support.toolCall("supersession_edit", "edit_file", "{\"path\":\"supersession.txt\",\"old_string\":\"READ_BEFORE_EDIT\",\"new_string\":\"READ_AFTER_EDIT\"}")};
    const latest_calls = [_]types.ToolCall{test_support.toolCall("supersession_read_after", "read_file", "{\"path\":\"supersession.txt\",\"start_line\":1,\"line_count\":1}")};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .tool_calls = &read_calls },
        .{ .tool_calls = &edit_calls },
        .{ .tool_calls = &latest_calls },
        .{ .content = "Edited and inspected the current file." },
        .{ .content = "Continued from the current read." },
    });
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{
        .{ .result = .{
            .model_output = original,
            .status = .success,
            .tool_result_memory = .{ .model_view_covers_full_file = true },
        } },
        .{ .result = .{ .model_output = edited, .status = .success } },
        .{ .result = .{
            .model_output = latest,
            .status = .success,
            .tool_result_memory = .{ .model_view_covers_full_file = false },
        } },
    };
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.tool_call_mode = .native;
    config.auto_compaction = false;
    config.max_tool_result_bytes = 64 * 1024;
    config.advertised_tool_names = &.{ "read_file", "edit_file" };
    config.advertised_functions = &.{ builtin_tools.read_file.model_schema, builtin_tools.edit_file.model_schema };
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);
    errdefer std.debug.print("Native supersession runtime: requests={d}, completions={d}, executed={d}, history={d}, outcome={any}\n", .{
        gateway.request_bodies.items.len,
        gateway.index,
        hooks.executed_names.items.len,
        hooks.history_turns.items.len,
        hooks.finalized_outcome,
    });

    failure_phase = "native read/edit/read turn";
    try runTurn(&agent, &gateway, &hooks, &fixture, config, null, "Read, edit, then inspect the first line.");
    failure_phase = "continuation turn";
    try runTurn(&agent, &gateway, &hooks, &fixture, config, .{ .delivery = .continuation }, "Continue without repeating the edit.");

    const originals = [_]ChatToolExchange{
        .{ .call = read_calls[0], .content = original },
        .{ .call = edit_calls[0], .content = edited },
        .{ .call = latest_calls[0], .content = latest },
    };
    const projected = [_]ChatToolExchange{
        .{ .call = read_calls[0], .content = stub },
        originals[1],
        originals[2],
    };
    const bodies = gateway.request_bodies.items;
    failure_phase = "native request count and pairing";
    try std.testing.expectEqual(@as(usize, 5), bodies.len);
    try expectChatToolExchanges(alloc, bodies[0], &.{});
    // The large read is still current before the successful mutation.
    try expectChatToolExchanges(alloc, bodies[1], originals[0..1]);
    // The next provider request sees a short stub, not an orphaned result or
    // a removed call. The new partial read and the edit result remain exact.
    failure_phase = "post-edit stub pairing";
    try expectChatToolExchanges(alloc, bodies[2], projected[0..2]);
    try std.testing.expect(bodies[2].len < bodies[1].len);
    failure_phase = "latest read and continuation pairing";
    try expectChatToolExchanges(alloc, bodies[3], &projected);
    try expectChatToolExchanges(alloc, bodies[4], &projected);
    failure_phase = "native request prefixes";
    try expectRequestExtends(alloc, bodies[2], bodies[3]);
    try expectRequestExtends(alloc, bodies[3], bodies[4]);
    failure_phase = "original execution preservation";
    try std.testing.expectEqual(@as(usize, 3), hooks.executed_names.items.len);
    try expectOriginalSupersessionExecution(hooks.history_turns.items[0].assistant.execution.tool_steps, &originals);
    try expectOriginalSupersessionExecution(agent.history.items[0].assistant.execution.tool_steps, &originals);

    // Force ordinary summary compaction on the continued history. Its prefix
    // preserves the warmed supersession projection for KV-cache alignment
    // while durable execution history retains original tool bytes.
    failure_phase = "compaction result storage fixture";
    var sync_guard = io_mod.suppressDurableSyncForTest();
    defer sync_guard.restore();
    var compact_tmp = std.testing.tmpDir(.{});
    defer compact_tmp.cleanup();
    const compact_result_dir = try io_mod.dirRealpathAlloc(alloc, compact_tmp.dir, ".");
    defer alloc.free(compact_result_dir);
    var compact_gateway = FakeGateway.init(alloc, &.{
        .{ .content = "The file was read, edited once, and its current first line is READ_AFTER_EDIT." },
        .{ .content = "Continued after summary compaction." },
    });
    defer compact_gateway.deinit();
    var compact_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer compact_hooks.deinit();
    errdefer std.debug.print("Native supersession compaction: requests={d}, completions={d}, commits={d}, history={d}, outcome={any}\n", .{
        compact_gateway.request_bodies.items.len,
        compact_gateway.index,
        compact_hooks.compaction_prefixes.items.len,
        compact_hooks.history_turns.items.len,
        compact_hooks.finalized_outcome,
    });
    compact_hooks.default_model_capabilities.context_window = 32_000;
    var compact_config = config;
    compact_config.tool_result_dir = compact_result_dir;
    compact_config.auto_compaction = true;
    compact_config.compaction_trigger_tokens = 1;
    var compact_job = fixture.job();
    compact_job.prompt = @constCast("Summarize prior work and continue.");
    compact_job.history = agent.history.items;
    failure_phase = "summary compaction runtime";
    try test_support.runFakePrompt(&compact_gateway, &compact_hooks, compact_config, compact_job);

    failure_phase = "summary request count";
    try std.testing.expectEqual(@as(usize, 2), compact_gateway.request_bodies.items.len);
    failure_phase = "summary prefix directive";
    try test_support.expectBodyContains(&compact_gateway, 0, "HOST COMPACTION DIRECTIVE");
    failure_phase = "summary disabled tool choice";
    // Prefix summaries retain the main request's advertised schemas while
    // disabling tool calls, rather than constructing a tools-free request.
    try test_support.expectBodyContains(&compact_gateway, 0, "\"tool_choice\":\"none\"");
    failure_phase = "summary projected result pairing";
    try expectChatToolExchanges(alloc, compact_gateway.request_bodies.items[0], &projected);
    failure_phase = "summary stub preservation";
    try test_support.expectBodyContains(&compact_gateway, 0, stub);
    failure_phase = "summary handoff continuation";
    try test_support.expectBodyContains(&compact_gateway, 1, "context_handoff");
    failure_phase = "summary commit and execution preservation";
    try std.testing.expectEqual(@as(usize, 1), compact_hooks.compaction_prefixes.items.len);
    try std.testing.expectEqual(@as(usize, 0), compact_hooks.executed_names.items.len);
    try expectOriginalSupersessionExecution(agent.history.items[0].assistant.execution.tool_steps, &originals);
}

test "shell sessions keep tools prefix immutable across truncated shell and image reads" {
    const alloc = std.testing.allocator;
    const shell_calls = [_]types.ToolCall{
        test_support.toolCall("call_shell", "shell", "{\"action\":\"run\",\"command\":\"seq 1 5000\"}"),
    };
    const image_calls = [_]types.ToolCall{
        test_support.toolCall("call_img", "read_file", "{\"path\":\"frame.png\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &shell_calls },
        .{ .tool_calls = &image_calls },
        .{ .content = "Done inspecting output and image." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{
        .{ .result = .{
            .model_output = "<shell exit_code=\"0\" id=\"c1\">\nline1\n<truncated omitted_bytes=\"12000\"/>\nline5000\n</shell>",
            .status = .success,
            .tool_result_memory = .{
                .truncated = true,
                .output_handle = "result-shell-c1.txt",
                .command_output_replay = .{ .available = .{ .handle = "cmd-01", .framed_bytes = 20_000 } },
            },
        } },
        .{ .result = .{
            .model_output = "<path>frame.png</path>\n<content>image attached (image/png, 128 bytes)</content>",
            .status = .success,
            .tool_result_memory = .{
                .truncated = false,
                .tool_image_handle = "image-frame-01",
            },
        } },
    };
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.advertised_tool_names = &.{ "shell", "read_file" };
    config.advertised_functions = &.{ builtin_tools.shell.model_schema, builtin_tools.read_file.model_schema };
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    try runTurn(&agent, &gateway, &hooks, &fixture, config, null, "Run the command and check the image.");

    const bodies = gateway.request_bodies.items;
    try std.testing.expectEqual(@as(usize, 3), bodies.len);
    for (bodies) |body| {
        try std.testing.expect(std.mem.find(u8, body, "\"name\":\"read_tool_result\"") == null);
    }
    try expectRequestExtends(alloc, bodies[0], bodies[1]);
    try expectRequestExtends(alloc, bodies[1], bodies[2]);
}
