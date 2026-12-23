const std = @import("std");
const types = @import("../../../shared/types.zig");
const session_runtime = @import("../../../session/session.zig");
const session_child_store = @import("../../../session/session_child_store.zig");
const command_replay_store = @import("../../../session/command_replay_store.zig");
const io_mod = @import("../../../shared/io.zig");
const worker_runtime = @import("../../worker_runtime.zig");
const agent_stream_provider = @import("../../stream_provider.zig");

const test_support = @import("support.zig");

const HistoryTurn = types.HistoryTurn;
const ToolCall = types.ToolCall;

const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const PromptFixture = test_support.PromptFixture;

const runFakePrompt = test_support.runFakePrompt;
const expectBodyContains = test_support.expectBodyContains;
const expectChatToolExchange = test_support.expectChatToolExchange;
const expectBodyNotContains = test_support.expectBodyNotContains;
const expectBodyContainsInOrder = test_support.expectBodyContainsInOrder;
const expectGatewayPromptFinalUserText = test_support.expectGatewayPromptFinalUserText;
const logIndex = test_support.logIndex;
const toolCall = test_support.toolCall;

const ExpectedToolTerminal = struct {
    call_id: []const u8,
    kind: types.ToolOutcomeKind,
};

fn expectToolTerminalsBeforeTurnFinished(
    hooks: *const FakeAgentRuntimeDeps,
    expected: []const ExpectedToolTerminal,
) !void {
    const turn_finished_index = logIndex(hooks, "event:turn_finished") orelse
        return error.TestMissingTurnFinalization;
    var terminal_log_count: usize = 0;
    for (hooks.log.items, 0..) |entry, entry_index| {
        if (!std.mem.startsWith(u8, entry, "status:finished:")) continue;
        terminal_log_count += 1;
        try std.testing.expect(entry_index < turn_finished_index);
    }
    try std.testing.expectEqual(expected.len, terminal_log_count);

    for (expected) |wanted| {
        var terminal_count: usize = 0;
        for (hooks.lifecycle_events.items) |event| {
            if (event != .terminal) continue;
            if (!std.mem.eql(u8, event.terminal.id.call_id, wanted.call_id)) continue;
            terminal_count += 1;
            try std.testing.expectEqual(wanted.kind, event.terminal.outcome.kind);
        }
        try std.testing.expectEqual(@as(usize, 1), terminal_count);
    }
}

/// Chat Completions shape: text content is a string; only an assistant
/// row that carries tool calls may leave content null.
fn expectChatPromptRoleContentKinds(gateway: *const FakeGateway, index: usize) !void {
    const alloc = std.testing.allocator;
    try std.testing.expect(index < gateway.request_bodies.items.len);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[index], .{});
    defer parsed.deinit();

    const prompt = parsed.value.object.get("messages").?.array.items;
    for (prompt) |entry| {
        try std.testing.expect(entry == .object);
        const role = entry.object.get("role") orelse return error.TestExpectedPromptRoleMissing;
        try std.testing.expect(role == .string);
        const content = entry.object.get("content") orelse return error.TestExpectedPromptMessageMissing;
        if (std.mem.eql(u8, role.string, "system") or
            std.mem.eql(u8, role.string, "user") or
            std.mem.eql(u8, role.string, "tool"))
        {
            try std.testing.expect(content == .string);
        } else if (std.mem.eql(u8, role.string, "assistant")) {
            try std.testing.expect(content == .string or (content == .null and entry.object.contains("tool_calls")));
        } else {
            return error.TestUnexpectedPromptRole;
        }
    }
}

test "processQueuedPrompt persists no-output cancellation as interrupted once" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .cancel_before_output = true }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expect(hooks.history_turns.items[0].interrupted.assistant == null);
    try std.testing.expect(hooks.history_turns.items[0].interrupted.tool_call == null);
}

const MidstreamInput = struct {
    worker: *worker_runtime.WorkerRuntime,
    steering: ?[]const u8 = null,
    follow_up: ?[]const u8 = null,
    chunks: usize = 0,

    fn enqueue(self: *@This(), text: []const u8, follow_up: bool) !void {
        const alloc = std.testing.allocator;
        const prompt = try alloc.dupe(u8, text);
        errdefer alloc.free(prompt);
        const model = try alloc.dupe(u8, "anthropic/claude-opus-4.6");
        errdefer alloc.free(model);
        const api_key = try alloc.dupe(u8, "key");
        errdefer alloc.free(api_key);
        if (!try self.worker.admitRootSteering(alloc, .{
            .prompt = prompt,
            .model = model,
            .api_key = api_key,
            .images = &.{},
            .history = &.{},
            .grants = &.{},
            .permission_mode = .ask,
            .follow_up = follow_up,
        })) return error.TestInputAdmissionRejected;
    }

    fn onChunk(raw: *anyopaque, request: agent_stream_provider.ModelRequest) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.chunks += 1;
        if (self.chunks == 1) {
            // Queue the follow-up first: steering must still take priority.
            if (self.follow_up) |text| try self.enqueue(text, true);
            if (self.steering) |text| try self.enqueue(text, false);
        }
        try std.testing.expect(!request.cancel_flag.load(.seq_cst));
    }
};

test "midstream steering leaves the provider stream and admitted tool batch running" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("first_read", "read_file", "{\"path\":\"first.txt\"}"),
        toolCall("second_read", "read_file", "{\"path\":\"second.txt\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{ "Original ", "stream finished" }, .tool_calls = &calls },
        .{ .content = "Updated answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    try std.testing.expect(worker.beginDirectProcessing(41));
    var input: MidstreamInput = .{ .worker = &worker, .steering = "change direction" };
    gateway.on_content_chunk_ctx = &input;
    gateway.on_content_chunk = MidstreamInput.onChunk;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_worker = &worker;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.cancel_flag = &worker.worker_cancel_requested;
    var job = fixture.job();
    job.turn_id = 41;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 2), input.chunks);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_call_ids.items.len);
    // This fixture emits prose only as stream deltas; native batch replay uses
    // the authoritative completion.content, which is intentionally null here.
    try std.testing.expect(test_support.textContains(&hooks, "Original stream finished"));
    try expectChatToolExchange(&gateway, 1, "first_read", "read_file");
    try expectChatToolExchange(&gateway, 1, "second_read", "read_file");
    try expectBodyContainsInOrder(&gateway, 1, &.{ "\"tool_call_id\":\"first_read\"", "\"tool_call_id\":\"second_read\"", "user_steering", "change direction" });
    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(@as(u64, 41), hooks.finalized_turn_id);
    try std.testing.expectEqualStrings("Updated answer", hooks.finish_assistant_text.?);
    try std.testing.expectEqualStrings("change direction", hooks.history_turns.items[0].assistant.execution.steering[0].text);
}

test "followup waits until would-end then becomes plain user input in the same turn" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("first_read", "read_file", "{\"path\":\"first.txt\"}"),
        toolCall("second_read", "read_file", "{\"path\":\"second.txt\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{ "Original ", "stream finished" }, .tool_calls = &calls },
        .{ .content = "First task finished" },
        .{ .content = "Followup answered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    try std.testing.expect(worker.beginDirectProcessing(42));
    var input: MidstreamInput = .{ .worker = &worker, .follow_up = "Now explain the result" };
    gateway.on_content_chunk_ctx = &input;
    gateway.on_content_chunk = MidstreamInput.onChunk;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_worker = &worker;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.cancel_flag = &worker.worker_cancel_requested;
    var job = fixture.job();
    job.turn_id = 42;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyNotContains(&gateway, 1, "Now explain the result");
    try expectBodyContainsInOrder(&gateway, 2, &.{ "First task finished", "Now explain the result" });
    try expectGatewayPromptFinalUserText(&gateway, 2, "Now explain the result");
    try expectBodyNotContains(&gateway, 2, "user_steering");
    try std.testing.expectEqual(@as(usize, 2), hooks.executed_call_ids.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(@as(u64, 42), hooks.finalized_turn_id);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
    try std.testing.expectEqualStrings("Now explain the result", execution.steering[0].text);
    try std.testing.expect(execution.steering[0].root_user_authority);
    try std.testing.expectEqualStrings("Followup answered", hooks.finish_assistant_text.?);
}

test "steering takes priority over an earlier queued followup at would-end" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .chunks = &.{ "Original ", "stream finished" } },
        .{ .content = "Steering answered" },
        .{ .content = "Followup answered" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var worker: worker_runtime.WorkerRuntime = .{};
    defer worker.deinit(alloc);
    try std.testing.expect(worker.beginDirectProcessing(43));
    var input: MidstreamInput = .{ .worker = &worker, .steering = "change direction", .follow_up = "Later question" };
    gateway.on_content_chunk_ctx = &input;
    gateway.on_content_chunk = MidstreamInput.onChunk;
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_worker = &worker;
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.cancel_flag = &worker.worker_cancel_requested;
    var job = fixture.job();
    job.turn_id = 43;

    try runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContainsInOrder(&gateway, 1, &.{ "Original stream finished", "user_steering", "change direction" });
    try expectBodyNotContains(&gateway, 1, "Later question");
    try expectGatewayPromptFinalUserText(&gateway, 2, "Later question");
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(@as(u64, 43), hooks.finalized_turn_id);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 2), execution.steering.len);
    try std.testing.expectEqualStrings("change direction", execution.steering[0].text);
    try std.testing.expectEqualStrings("Later question", execution.steering[1].text);
}

test "explicit cancellation does not recover through pending steering or followup" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{.{ .chunks = &.{"Partial answer"}, .cancel_after_chunks = true }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.steering_messages = &.{"Pending steering"};
    hooks.steering_take_at = 2;
    hooks.follow_up_messages = &.{"Pending followup"};
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.steering_take_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.follow_up_take_count);
    try std.testing.expectEqualStrings("Partial answer", hooks.history_turns.items[0].interrupted.assistant.?);
}

test "streamed presentation preserves raw partial through cancellation" {
    const alloc = std.testing.allocator;
    const invisible_chunks = [_][]const u8{" \t\r\n"};
    const visible_chunks = [_][]const u8{ " \t\r\n", "Visible content\n" };
    const cases = [_]struct {
        chunks: []const []const u8,
        raw_assistant: []const u8,
        rendered_text: ?[]const u8,
    }{
        .{
            .chunks = &invisible_chunks,
            .raw_assistant = " \t\r\n",
            .rendered_text = null,
        },
        .{
            .chunks = &visible_chunks,
            .raw_assistant = " \t\r\nVisible content\n",
            .rendered_text = "Visible content\n",
        },
    };

    for (cases) |case| {
        const completions = [_]FakeCompletion{.{ .chunks = case.chunks, .cancel_after_chunks = true }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};

        try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

        try std.testing.expect(fixture.cancel_flag.load(.seq_cst));
        try std.testing.expectEqual(@as(usize, 1), gateway.index);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
        try std.testing.expectEqual(types.TurnPresentationOutcome.interrupted, hooks.finalized_outcome.?);
        try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
        try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
        try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
        try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
        try std.testing.expectEqualStrings(case.raw_assistant, hooks.history_turns.items[0].interrupted.assistant.?);
        try std.testing.expect(hooks.history_turns.items[0].interrupted.tool_call == null);

        if (case.rendered_text) |text| {
            try std.testing.expectEqual(@as(usize, 1), hooks.texts.items.len);
            try std.testing.expectEqualStrings(text, hooks.texts.items[0]);
        } else {
            try std.testing.expectEqual(@as(usize, 0), hooks.texts.items.len);
        }
    }
}

test "processQueuedPrompt cancellation after valid tool finish settles streamed calls" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        .{
            .id = "call_search",
            .name = "web_search",
            .arguments_json = "{\"query\":\"zig\"}",
            .provider_result = "{\"results\":[]}",
            .provenance = .provider_executed,
        },
        toolCall("call_read", "read_file", "{\"path\":\"README.md\"}"),
    };
    const completions = [_]FakeCompletion{.{
        .tool_calls = &calls,
        .streamed_tool_starts = &calls,
        .finish_reason = .tool_calls,
        .cancel_after_chunks = true,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try expectToolTerminalsBeforeTurnFinished(&hooks, &.{
        .{ .call_id = "call_search", .kind = .completed },
        .{ .call_id = "call_read", .kind = .cancelled },
    });
}

test "processQueuedPrompt in-stream cancellation settles every eligible provisional start" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_command", "terminal", "{}"),
        toolCall("call_read", "read_file", "{}"),
    };
    const completions = [_]FakeCompletion{.{
        .streamed_tool_starts = &calls,
        .cancel_during_tool_stream = true,
    }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try expectToolTerminalsBeforeTurnFinished(&hooks, &.{
        .{ .call_id = "call_read", .kind = .cancelled },
    });
}

test "processQueuedPrompt persists completed tool names when cancelled during next gateway wait" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_read", "read_file", "{\"path\":\"README.md\"}"),
        toolCall("call_glob", "glob_files", "{\"pattern\":\"*\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .cancel_before_output = true },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast("use all ur tools 1 by 1 - I need u to test them");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("read_file", hooks.executed_names.items[0]);
    try std.testing.expectEqualStrings("glob_files", hooks.executed_names.items[1]);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expect(hooks.history_turns.items[0].interrupted.tool_call == null);
    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items[0].interrupted.completed_tool_names.len);
    try std.testing.expectEqualStrings("read_file", hooks.history_turns.items[0].interrupted.completed_tool_names[0]);
    try std.testing.expectEqualStrings("glob_files", hooks.history_turns.items[0].interrupted.completed_tool_names[1]);
}

test "processQueuedPrompt persists interrupted turn with aborted tool output for follow-up" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_browser", "browser_snapshot", "{}")};
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.exec_plans = &.{.{ .err = error.Cancelled }};
    hooks.cancel_on_execute = &fixture.cancel_flag;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqualStrings("browser_snapshot", hooks.interrupted_tool_name.?);
    try std.testing.expectEqualStrings("browser_snapshot", hooks.history_turns.items[0].interrupted.tool_call.?.name);

    const follow_completions = [_]FakeCompletion{.{ .content = "The previous turn was interrupted." }};
    var follow_gateway = FakeGateway.init(alloc, &follow_completions);
    defer follow_gateway.deinit();
    var follow_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer follow_hooks.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.prompt = @constCast("what happened?");
    follow_job.history = hooks.history_turns.items;

    try runFakePrompt(&follow_gateway, &follow_hooks, follow_fixture.config(), follow_job);

    try expectBodyContains(&follow_gateway, 0, "<turn_aborted>");
    try expectBodyContains(&follow_gateway, 0, session_runtime.aborted_tool_output);
    try expectChatToolExchange(&follow_gateway, 0, "call_browser", "browser_snapshot");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, follow_gateway.request_bodies.items[0], "<turn_aborted>"));
    try expectChatPromptRoleContentKinds(&follow_gateway, 0);
}

test "processQueuedPrompt retains cancelled command replay in interrupted history" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(
        io_mod.getIo(),
        "session",
        io_mod.private_dir_permissions,
    );
    var session_dir = try tmp.dir.openDir(io_mod.getIo(), "session", .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer session_dir.close(io_mod.getIo());
    const session_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "session");
    defer alloc.free(session_path);
    var capability = try session_child_store.SessionChildCapability.initForTesting(
        alloc,
        session_dir,
        session_path,
        .writable,
        .{},
    );
    defer capability.deinit();
    const artifact_path = "/tmp/session/logs/commands/reirin-command-cancelled.log";
    const artifact_handle = "reirin-command-cancelled.log";
    const result_output = "RESULT-ONLY-OUTPUT-SENTINEL\nTERM-TAIL-SENTINEL\n";
    const result_json =
        "{\"kind\":\"command\",\"command\":\"sleep 5\",\"cwd\":\"/tmp/RESULT-JSON-ONLY-SENTINEL\",\"exit_code\":null,\"signal\":15,\"timed_out\":false,\"duration_ms\":7,\"stdout_bytes\":49,\"stderr_bytes\":0,\"truncated\":false,\"output_file\":\"" ++ artifact_path ++ "\",\"stdout_file\":null,\"stderr_file\":null}";
    const replay_output = "CANCELLED-REPLAY-SENTINEL\n";
    const calls = [_]ToolCall{toolCall("call_cancelled_command", "terminal", "{\"action\":\"exec\",\"command\":\"sleep 5\",\"timeout_ms\":600000}")};
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.exec_plans = &.{.{ .result = .{
        .status = .failure,
        .cancelled = true,
        .model_output = result_output,
        .command_result_json = result_json,
    } }};
    hooks.command_replay_output = replay_output;
    hooks.command_replay_capability = &capability;
    hooks.cancel_on_execute = &fixture.cancel_flag;

    var config = fixture.config();
    config.session_child_capability = &capability;
    try runFakePrompt(&gateway, &hooks, config, fixture.job());
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings("terminal", hooks.executed_names.items[0]);
    try std.testing.expectEqual(@as(usize, 3), hooks.lifecycle_events.items.len);
    const terminal = hooks.lifecycle_events.items[2].terminal;
    try std.testing.expectEqual(types.ToolOutcomeKind.cancelled, terminal.outcome.kind);
    try std.testing.expectEqualStrings(
        artifact_handle,
        terminal.command_artifact_handle orelse return error.TestExpectedArtifactHandle,
    );
    try std.testing.expect(terminal.result == null);
    try std.testing.expect(terminal.result_memory == null);
    try std.testing.expectEqual(@as(usize, 1), hooks.command_complete_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const interrupted = hooks.history_turns.items[0].interrupted;
    const interrupted_call = interrupted.tool_call orelse return error.TestExpectedInterruptedToolCall;
    try std.testing.expectEqualStrings("call_cancelled_command", interrupted_call.id);
    try std.testing.expectEqualStrings("terminal", interrupted_call.name);
    try std.testing.expectEqual(@as(usize, 0), interrupted.completed_tool_names.len);
    try std.testing.expect(interrupted.execution.isEmpty());
    const presentation = interrupted.cancelled_command orelse
        return error.TestExpectedCancelledCommandPresentation;
    const descriptor = switch (presentation.output_replay orelse
        return error.TestExpectedReplay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    const page = try command_replay_store.readAgentPageManaged(
        alloc,
        &capability,
        descriptor.handle,
        1,
        4096,
    );
    defer alloc.free(page);
    try std.testing.expect(
        std.mem.find(u8, page, "CANCELLED-REPLAY-SENTINEL") != null,
    );
    var artifacts = try capability.iterate(alloc, .command_artifacts);
    defer artifacts.deinit();
    try std.testing.expectEqual(@as(usize, 1), artifacts.names.len);

    const complete_log = try std.fmt.allocPrint(
        alloc,
        "command_output_complete:{d}:call_cancelled_command",
        .{terminal.id.turn_id},
    );
    defer alloc.free(complete_log);
    const terminal_index = logIndex(&hooks, "status:finished:Cancelled terminal") orelse return error.TestMissingCancelledTerminal;
    const complete_index = logIndex(&hooks, complete_log) orelse return error.TestMissingCommandCompletion;
    const history_index = logIndex(&hooks, "history:interrupted") orelse return error.TestMissingInterruptedHistory;
    const finalized_index = logIndex(&hooks, "event:turn_finished") orelse return error.TestMissingTurnFinalization;
    try std.testing.expect(terminal_index < complete_index);
    try std.testing.expect(complete_index < history_index);
    try std.testing.expect(history_index < finalized_index);

    const follow_completions = [_]FakeCompletion{.{ .content = "The command was interrupted." }};
    var follow_gateway = FakeGateway.init(alloc, &follow_completions);
    defer follow_gateway.deinit();
    var follow_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer follow_hooks.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.prompt = @constCast("what happened?");
    follow_job.history = hooks.history_turns.items;

    try runFakePrompt(&follow_gateway, &follow_hooks, follow_fixture.config(), follow_job);

    try expectBodyContains(&follow_gateway, 0, "<turn_aborted>");
    try expectBodyContains(&follow_gateway, 0, session_runtime.aborted_tool_output);
    try expectChatToolExchange(&follow_gateway, 0, "call_cancelled_command", "terminal");
    try expectBodyNotContains(&follow_gateway, 0, "RESULT-ONLY-OUTPUT-SENTINEL");
    try expectBodyNotContains(&follow_gateway, 0, "RESULT-JSON-ONLY-SENTINEL");
    try expectBodyNotContains(&follow_gateway, 0, "TERM-TAIL-SENTINEL");
    try expectBodyNotContains(&follow_gateway, 0, replay_output);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, follow_gateway.request_bodies.items[0], descriptor.handle),
    );
    try expectBodyNotContains(&follow_gateway, 0, artifact_handle);
    try expectBodyNotContains(&follow_gateway, 0, artifact_path);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, follow_gateway.request_bodies.items[0], session_runtime.aborted_tool_output));
}

test "processQueuedPrompt does not interrupt for an unconfirmed cancellation result" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_unconfirmed", "terminal", "{\"action\":\"exec\",\"command\":\"sleep 5\"}")};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Recovered after the failed command." },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.exec_plans = &.{.{ .result = .{
        .status = .failure,
        .cancelled = true,
        .model_output = "command cancelled\n",
    } }};
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 0), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.command_complete_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .assistant);
    try std.testing.expectEqual(types.ToolOutcomeKind.failed, hooks.lifecycle_events.items[2].terminal.outcome.kind);
    try expectBodyContains(&gateway, 1, "command cancelled");
}

test "processQueuedPrompt cancellation during permission persists active tool call" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_write", "write_file", "{\"path\":\"test.md\",\"content\":\"x\"}")};
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    hooks.permission_decisions = &.{.deny};
    defer hooks.deinit();
    var fixture = PromptFixture{};
    hooks.cancel_on_permission = &fixture.cancel_flag;

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqualStrings("write_file", hooks.permission_names.items[0]);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 3), hooks.lifecycle_events.items.len);
    try std.testing.expect(hooks.lifecycle_events.items[0] == .authoritative_started);
    try std.testing.expect(hooks.lifecycle_events.items[1] == .progress);
    try std.testing.expectEqual(
        types.ToolOutcomeKind.cancelled,
        hooks.lifecycle_events.items[2].terminal.outcome.kind,
    );
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_history_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.interrupted_event_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .interrupted);
    try std.testing.expectEqualStrings("write_file", hooks.history_turns.items[0].interrupted.tool_call.?.name);
    try std.testing.expectEqualStrings("call_write", hooks.history_turns.items[0].interrupted.tool_call.?.id);

    const follow_completions = [_]FakeCompletion{.{ .content = "The file creation was interrupted before approval." }};
    var follow_gateway = FakeGateway.init(alloc, &follow_completions);
    defer follow_gateway.deinit();
    var follow_hooks = FakeAgentRuntimeDeps.init(alloc);
    defer follow_hooks.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.prompt = @constCast("are you stuck?");
    follow_job.history = hooks.history_turns.items;

    try runFakePrompt(&follow_gateway, &follow_hooks, follow_fixture.config(), follow_job);

    try expectBodyContains(&follow_gateway, 0, "<turn_aborted>");
    try expectBodyContains(&follow_gateway, 0, session_runtime.aborted_tool_output);
    try expectChatToolExchange(&follow_gateway, 0, "call_write", "write_file");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, follow_gateway.request_bodies.items[0], "<turn_aborted>"));
}
