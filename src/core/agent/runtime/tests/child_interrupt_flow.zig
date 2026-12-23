//! Cache-safe child deliveries and interrupted turns: a child result and a
//! steering continuation are appended after the existing conversation, so
//! every earlier request byte stays a prefix of the next request.

const std = @import("std");
const types = @import("../../../shared/types.zig");
const configured_provider = @import("../../../config/configured_provider.zig");
const runtime_agent = @import("../agent.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const test_support = @import("support.zig");

const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const PromptFixture = test_support.PromptFixture;
const HistoryTurn = types.HistoryTurn;
const Protocol = configured_provider.Protocol;
const definitionFor = test_support.definitionFor;
const serializerFor = test_support.serializerFor;
const expectPrefixThrough = test_support.expectPrefixThrough;

fn runTurn(
    agent: *runtime_agent.Agent,
    gateway: *FakeGateway,
    hooks: *FakeAgentRuntimeDeps,
    fixture: *PromptFixture,
    prompt: []const u8,
) !void {
    const before = hooks.history_turns.items.len;
    var job = fixture.job();
    job.prompt = @constCast(prompt);
    job.history = agent.history.items;
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    var config = fixture.config();
    config.system_prompt = "pinned system prompt";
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

fn expectChildResultAppendOnly(comptime protocol: Protocol) !void {
    const alloc = std.testing.allocator;
    const definition = definitionFor(protocol);
    const calls = [_]types.ToolCall{read_call};
    const completions = [_]FakeCompletion{
        .{ .content = "Checking.", .tool_calls = &calls },
        .{ .content = "first answer" },
        .{ .content = "second answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    // The child finishes while the parent's tool runs.
    hooks.parent_turn_context_after_execute = "CHILD_RESULT_SENTINEL";
    var fixture = PromptFixture{};
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    try runTurn(&agent, &gateway, &hooks, &fixture, "first prompt");
    // Acknowledged once, by the request that carried it.
    try std.testing.expectEqual(@as(usize, 1), hooks.parent_turn_ack_count);
    // A real host stops offering acknowledged deliveries.
    hooks.parent_turn_context_text = null;
    try runTurn(&agent, &gateway, &hooks, &fixture, "second prompt");

    const bodies = gateway.request_bodies.items;
    try std.testing.expectEqual(@as(usize, 3), bodies.len);
    try std.testing.expect(std.mem.find(u8, bodies[0], "CHILD_RESULT_SENTINEL") == null);
    // The delivery is appended after the tool step, not inserted before
    // history, and the next turn repeats it at the same position.
    try expectPrefixThrough(protocol, bodies[0], bodies[1], "first prompt");
    try expectPrefixThrough(protocol, bodies[1], bodies[2], "CHILD_RESULT_SENTINEL");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bodies[2], "CHILD_RESULT_SENTINEL"));

    // Persisted with the turn as a child_result host reminder.
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
    const reminder = execution.steering[0];
    try std.testing.expectEqual(types.HostReminderKind.child_result, reminder.host_reminder.?.kind);
    try std.testing.expectEqualStrings("child_result:CHILD_RESULT_SENTINEL", reminder.host_reminder.?.id);
    try std.testing.expectEqualStrings("<system-reminder>\nCHILD_RESULT_SENTINEL\n</system-reminder>", reminder.text);
    try std.testing.expectEqual(@as(usize, 1), reminder.after_tool_step_count);
    // With file evidence, it follows every byte the turn sent.
    const evidence_at = std.mem.find(u8, bodies[2], "Session file evidence") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.find(u8, bodies[2], "CHILD_RESULT_SENTINEL").? < evidence_at);
}

// read_file records file evidence on the saved turn; it must not move bytes
// the turn's own requests already sent.
const read_call = test_support.toolCall("call_read", "read_file", "{\"path\":\"a\"}");

test "child results preserve earlier request bytes across provider protocols" {
    inline for ([_]Protocol{ .@"openai-responses", .@"openai-chat-completions", .@"anthropic-messages" }) |protocol| {
        try expectChildResultAppendOnly(protocol);
    }
}

test "a definitely-unsent child delivery retries with the same bytes and is acknowledged once" {
    const alloc = std.testing.allocator;
    const completions = [_]FakeCompletion{
        .{ .finish_reason = .provider_error },
        .{ .content = "answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.parent_turn_context_text = "CHILD_RETRY_SENTINEL";
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.max_provider_attempts = 2;

    try test_support.runFakePrompt(&gateway, &hooks, config, fixture.job());

    const bodies = gateway.request_bodies.items;
    try std.testing.expectEqual(@as(usize, 2), bodies.len);
    try std.testing.expectEqualStrings(bodies[0], bodies[1]);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bodies[1], "CHILD_RETRY_SENTINEL"));
    try std.testing.expectEqual(@as(usize, 1), hooks.parent_turn_ack_count);
}

fn interruptedHistory() [1]HistoryTurn {
    return .{.{ .interrupted = .{
        .user = .{ .text = @constCast("tell me a story") },
        .assistant = @constCast("Once the keeper lifted the lantern"),
    } }};
}

fn runDelivery(
    gateway: *FakeGateway,
    delivery: @import("../../worker_runtime.zig").PromptDelivery,
    prompt: []const u8,
) !void {
    const alloc = std.testing.allocator;
    var history = interruptedHistory();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.prompt = @constCast(prompt);
    job.history = &history;
    job.delivery = delivery;
    try test_support.runFakePrompt(gateway, &hooks, fixture.config(), job);
}

fn expectInterruptedProjectionShared(comptime protocol: Protocol) !void {
    const alloc = std.testing.allocator;
    const definition = definitionFor(protocol);
    const completions = [_]FakeCompletion{ .{ .content = "queued answer" }, .{ .content = "steered answer" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    gateway.serializer = serializerFor(&definition);

    try runDelivery(&gateway, .ordinary, "QUEUED_PROMPT_SENTINEL");
    try runDelivery(&gateway, .continuation, "STEERING_SENTINEL");

    const bodies = gateway.request_bodies.items;
    try std.testing.expectEqual(@as(usize, 2), bodies.len);
    // Everything through the interrupted turn's closure is identical; only
    // the new prompt differs.
    try expectPrefixThrough(protocol, bodies[0], bodies[1], "</turn_aborted>");
    try expectPrefixThrough(protocol, bodies[1], bodies[0], "</turn_aborted>");
    const aborted_at = std.mem.find(u8, bodies[1], "</turn_aborted>").?;
    const steering_at = std.mem.find(u8, bodies[1], "STEERING_SENTINEL") orelse return error.TestUnexpectedResult;
    try std.testing.expect(aborted_at < steering_at);
    try std.testing.expect(std.mem.find(u8, bodies[1], "user_steering") != null);
}

test "interrupted turns project identically before queued prompts and steering across protocols" {
    inline for ([_]Protocol{ .@"openai-responses", .@"openai-chat-completions", .@"anthropic-messages" }) |protocol| {
        try expectInterruptedProjectionShared(protocol);
    }
}
