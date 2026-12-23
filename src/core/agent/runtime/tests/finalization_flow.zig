const std = @import("std");
const types = @import("../../../shared/types.zig");
const io_mod = @import("../../../shared/io.zig");
const tool_result_errors = @import("../../../tooling/tool_result_errors.zig");
const lifecycle_hooks = @import("../../../hooks/hooks.zig");
const session_runtime = @import("../../../session/session.zig");

const test_support = @import("support.zig");
const runtime_finalization = @import("../finalization.zig");
const runtime_orchestrator = @import("../orchestrator.zig");
const runtime_telemetry = @import("../telemetry.zig");

const ChatMessage = types.ChatMessage;
const ToolCall = types.ToolCall;
const TurnFinalizationGuard = runtime_finalization.TurnFinalizationGuard;
const PromptFinishTrace = runtime_finalization.PromptFinishTrace;
const TurnSummaryAccumulator = runtime_telemetry.TurnSummaryAccumulator;
const CommonStopState = runtime_orchestrator.CommonStopState;
const copyLatestStopPartial = runtime_orchestrator.copyLatestStopPartial;

const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const PromptFixture = test_support.PromptFixture;
const StopTestHandler = test_support.StopTestHandler;

const runFakePrompt = test_support.runFakePrompt;
const runFakePromptWithLifecycle = test_support.runFakePromptWithLifecycle;
const registerStopTestHandler = test_support.registerStopTestHandler;
const testLifecycleContext = test_support.testLifecycleContext;
const finishCommonAssistantTerminal = runtime_orchestrator.finishCommonAssistantTerminal;
const expectBodyContains = test_support.expectBodyContains;
const expectBodyNotContains = test_support.expectBodyNotContains;
const textContains = test_support.textContains;
const logIndex = test_support.logIndex;
const toolCall = test_support.toolCall;

const PostTurnEndFinalizationCapture = struct {
    calls: usize = 0,
    turn_ids: [8]u64 = undefined,
    outcomes: [8]types.TurnPresentationOutcome = undefined,
    dispositions: [8]?types.ProviderCompletionDisposition = undefined,
    finish_event_attempts: [8]usize = undefined,
    deps: *FakeAgentRuntimeDeps,

    fn run(raw: *anyopaque, input: lifecycle_hooks.PostTurnEndInput) lifecycle_hooks.HandlerError!void {
        const self: *PostTurnEndFinalizationCapture = @ptrCast(@alignCast(raw));
        const index = self.calls;
        self.calls += 1;
        self.turn_ids[index] = input.invocation.turn_id orelse 0;
        self.outcomes[index] = input.outcome;
        self.dispositions[index] = input.provider_disposition;
        self.finish_event_attempts[index] = self.deps.finish_event_attempt_count;
    }
};

test "processQueuedPrompt pauses unfinished text and tool responses without effects" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{toolCall("call_write", "write_file", "{\"path\":\"a.txt\",\"content\":\"x\"}")};
    for ([_]bool{ false, true }) |with_tools| {
        const completions = [_]FakeCompletion{.{
            .chunks = if (with_tools) &.{} else &.{"Partial answer"},
            .tool_calls = if (with_tools) &calls else &.{},
            .omit_finish = true,
        }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        var fixture = PromptFixture{};
        var config = fixture.config();
        if (with_tools) config.agent_step_limit = 1;
        config.max_provider_attempts = 1;
        // A lifecycle pause parks the autonomous retry at its first boundary.
        var pause_flag = std.atomic.Value(bool).init(false);
        hooks.pause_on_auto_retry_status = true;
        hooks.recovery_pause_flag = &pause_flag;
        config.recovery_pause_flag = &pause_flag;
        try runFakePrompt(&gateway, &hooks, config, fixture.job());
        if (!with_tools) {
            try std.testing.expect(textContains(&hooks, "Partial answer"));
            try std.testing.expect(!textContains(&hooks, "Done."));
        }
        try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.finish_event_count);
        try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.system_notices.items.len);
        try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
    }
}

test "processQueuedPrompt preserves finish precedence over malformed argument recovery" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{
        .id = "call_bad",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const Expected = enum {
        paused,
        model_error,
        length_limited,
    };
    const Case = struct {
        finish_reason: ?types.ProviderFinishReason = null,
        omit_finish: bool = false,
        expected: Expected,
    };
    const cases = [_]Case{
        .{ .omit_finish = true, .expected = .paused },
        .{ .finish_reason = .provider_error, .expected = .paused },
        .{ .finish_reason = .stop, .expected = .model_error },
        .{ .finish_reason = .length, .expected = .length_limited },
    };

    for (cases) |case| {
        const completions = [_]FakeCompletion{.{
            .tool_calls = &calls,
            .finish_reason = case.finish_reason,
            .omit_finish = case.omit_finish,
        }};
        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        if (case.finish_reason == .provider_error) hooks.enable_route_recovery = false;
        defer hooks.deinit();
        var fixture = PromptFixture{};

        var config = fixture.config();
        config.max_provider_attempts = 1;
        // Recoverable cases retry autonomously now; park the turn with a
        // lifecycle pause (the user's try-later) when the retry is scheduled.
        var pause_flag = std.atomic.Value(bool).init(false);
        hooks.pause_on_auto_retry_status = true;
        hooks.recovery_pause_flag = &pause_flag;
        config.recovery_pause_flag = &pause_flag;
        switch (case.expected) {
            .paused => try runFakePrompt(&gateway, &hooks, config, fixture.job()),
            .model_error => try std.testing.expectError(
                error.ModelError,
                runFakePrompt(&gateway, &hooks, config, fixture.job()),
            ),
            .length_limited => try runFakePrompt(
                &gateway,
                &hooks,
                config,
                fixture.job(),
            ),
        }

        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.validated_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.availability_checked_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
        try std.testing.expectEqual(@as(usize, 0), hooks.rejected_names.items.len);

        if (case.expected == .length_limited) {
            try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
            try std.testing.expectEqual(
                @as(usize, 0),
                hooks.history_turns.items[0].assistant.execution.tool_steps.len,
            );
            const propagated_summary = types.historyTurnSummary(
                hooks.history_turns.items[0],
            ) orelse return error.TestExpectedTurnSummary;
            try std.testing.expectEqual(hooks.finish_summary.?, propagated_summary);
        } else {
            try std.testing.expectEqual(@as(usize, 0), hooks.history_turns.items.len);
        }
        if (case.expected == .paused) {
            try std.testing.expectEqual(types.TurnPresentationOutcome.paused, hooks.finalized_outcome.?);
        }
    }
}

test "processQueuedPrompt stops repeated malformed calls before another provider request" {
    const alloc = std.testing.allocator;
    const call_one = [_]ToolCall{.{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const call_two = [_]ToolCall{.{
        .id = "call_2",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const call_three = [_]ToolCall{.{
        .id = "call_3",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .tool_calls = &call_three },
        .{ .content = "must not be requested" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 0;

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    const notice = "Repeated malformed tool arguments stopped the agent loop. The invalid calls were not executed. Continue with a follow-up prompt if needed.";
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try std.testing.expect(textContains(&hooks, notice));
    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    try std.testing.expectEqual(@as(usize, 1), hooks.finalization_count);
    try std.testing.expectEqual(@as(usize, 1), hooks.finish_event_count);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, hooks.finalized_outcome.?);
    try std.testing.expectEqualStrings(notice, hooks.history_assistant_text.?);
    try std.testing.expectEqualStrings(notice, hooks.finish_assistant_text.?);
    try std.testing.expect(
        logIndex(&hooks, "event:turn_finished").? <
            logIndex(&hooks, "event:finish_prompt").?,
    );

    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 3), execution.tool_steps.len);
    for (execution.tool_steps) |step| {
        try std.testing.expectEqual(@as(usize, 1), step.tool_calls.len);
        try std.testing.expectEqualStrings("{}", step.tool_calls[0].arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, step.tool_calls[0].argument_integrity);
        try std.testing.expectEqual(@as(usize, 1), step.tool_results.len);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, step.tool_results[0].status);
        try std.testing.expect(try tool_result_errors.isToolExecutionFailedOutput(step.tool_results[0].output));
        try std.testing.expectEqualStrings(step.tool_calls[0].id, step.tool_results[0].tool_call_id);
    }
    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
}

test "processQueuedPrompt continues with steering queued before a repeated-malformed terminal" {
    const alloc = std.testing.allocator;
    const call_one = [_]ToolCall{.{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const call_two = [_]ToolCall{.{
        .id = "call_2",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const call_three = [_]ToolCall{.{
        .id = "call_3",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &call_one },
        .{ .tool_calls = &call_two },
        .{ .tool_calls = &call_three },
        .{ .content = "Steered recovery answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    const steering = [_][]const u8{"stop repeating the broken call"};
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    // Step-top boundaries are takes 1-3; the terminal-exit boundary is take 4.
    hooks.steering_messages = &steering;
    hooks.steering_take_at = 4;
    defer hooks.deinit();
    var fixture = PromptFixture{};

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    // The turn continued instead of ending: the fourth request carries the
    // queued steering, and the malformed-stop notice never rendered.
    try std.testing.expectEqual(@as(usize, 4), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 3, "user_steering");
    try expectBodyContains(&gateway, 3, "stop repeating the broken call");
    try std.testing.expect(!textContains(&hooks, "Repeated malformed tool arguments"));
    try std.testing.expectEqualStrings("Steered recovery answer", hooks.finish_assistant_text.?);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hooks.finalized_outcome.?);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.steering.len);
    try std.testing.expectEqualStrings("stop repeating the broken call", execution.steering[0].text);
}

test "processQueuedPrompt step limit persists malformed argument failure execution" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{
        .id = "call_bad",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    }};
    const completions = [_]FakeCompletion{.{ .tool_calls = &calls }};
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 1;
    config.step_limit_notice = "custom limit";

    try runFakePrompt(&gateway, &hooks, config, fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    try std.testing.expectEqualStrings("{}", execution.tool_steps[0].tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, execution.tool_steps[0].tool_calls[0].argument_integrity);
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps[0].tool_results.len);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, execution.tool_steps[0].tool_results[0].status);
    try std.testing.expect(try tool_result_errors.isToolExecutionFailedOutput(execution.tool_steps[0].tool_results[0].output));
    try std.testing.expectEqual(@as(usize, 0), hooks.permission_names.items.len);
    try std.testing.expectEqual(@as(usize, 0), hooks.executed_names.items.len);
}

test "common Stop cancellation and failure preserve original replay" {
    const alloc = std.testing.allocator;
    var failures: usize = 0;
    for (0..6) |iteration| {
        const cancel = iteration % 2 == 0;
        const first_replay = iteration % 4 < 2;
        const partial = if (iteration < 4) "PARTIAL_963" else "";
        var gateway = FakeGateway.init(alloc, &.{
            .{ .content = "CANDIDATE_741", .provider_state_json = if (first_replay) "{\"reasoning\":\"FIRST_PRIVATE_STATE\",\"_tool_call_ids\":[]}" else null },
            .{ .chunks = &.{partial}, .cancel_after_chunks = cancel, .stream_error_after_chunks = if (cancel) null else error.TestProviderFailure },
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        deps.enable_route_recovery = false;
        defer deps.deinit();
        var fixture = PromptFixture{};
        var runtime = lifecycle_hooks.Runtime.init(alloc);
        defer runtime.deinit();
        var handler = StopTestHandler{ .alloc = alloc, .action = .{ .continue_once = "verify" } };
        defer handler.deinit();
        const view = try registerStopTestHandler(&runtime, &handler);
        var config = fixture.config();
        config.max_provider_attempts = 1;
        runFakePromptWithLifecycle(&gateway, &deps, config, fixture.job(), testLifecycleContext(view, alloc, fixture.workspace_root)) catch |err| {
            if (err != error.TestProviderFailure) return err;
        };
        var candidates: usize = 0;
        var replay_count: usize = 0;
        for (deps.history_turns.items) |history| {
            const execution = switch (history) {
                .assistant => |entry| entry.execution,
                .interrupted => |entry| entry.execution,
                else => types.ExecutionMemory{},
            };
            for (execution.tool_steps) |step| if (step.provider_replay) |replay| {
                if (std.mem.find(u8, replay.parts_json, "FIRST_PRIVATE_STATE") != null) replay_count += 1;
            };
            switch (history) {
                .assistant => |entry| {
                    candidates += std.mem.count(u8, entry.assistant, "CANDIDATE_741");
                    for (entry.execution.tool_steps) |step| candidates += std.mem.count(u8, step.assistant orelse "", "CANDIDATE_741");
                },
                .interrupted => |entry| {
                    candidates += std.mem.count(u8, entry.assistant orelse "", "CANDIDATE_741");
                    for (entry.execution.tool_steps) |step| candidates += std.mem.count(u8, step.assistant orelse "", "CANDIDATE_741");
                },
                else => {},
            }
        }
        const pass = candidates == 1 and replay_count == @intFromBool(first_replay) and deps.finalized_outcome != .completed;
        if (!pass) failures += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

test "common Stop preserves both original replies with optional replay" {
    const alloc = std.testing.allocator;
    var successes: usize = 0;
    for (0..5) |iteration| {
        const first_replay = (iteration % 4) < 2;
        const last_replay = (iteration % 2) == 0;
        const final_text = if (iteration == 4) "CANDIDATE_741" else "FINAL_852";
        const first_state = "{\"reasoning\":\"FIRST_REPLAY_PRIVATE\",\"_tool_call_ids\":[]}";
        const last_state = "{\"reasoning\":\"FINAL_REPLAY_PRIVATE\",\"_tool_call_ids\":[]}";
        var gateway = FakeGateway.init(alloc, &.{
            .{ .chunks = &.{"CANDIDATE_741"}, .content = "CANDIDATE_741", .provider_state_json = if (first_replay) first_state else null },
            .{ .content = final_text, .provider_state_json = if (last_replay) last_state else null },
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        deps.enable_route_recovery = false;
        defer deps.deinit();
        var fixture = PromptFixture{};
        var hooks_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer hooks_runtime.deinit();
        var handler = StopTestHandler{ .alloc = alloc, .action = .{ .continue_once = "verify the answer" } };
        defer handler.deinit();
        const view = try registerStopTestHandler(&hooks_runtime, &handler);
        try runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), testLifecycleContext(view, alloc, fixture.workspace_root));
        const turn = deps.history_turns.items[0].assistant;
        var pass = gateway.request_bodies.items.len == 2 and handler.calls == 1 and
            std.mem.eql(u8, turn.assistant, final_text) and
            (turn.provider_replay != null) == last_replay and
            turn.execution.tool_steps.len == 1;
        if (turn.provider_replay) |replay| pass = pass and std.mem.eql(u8, replay.parts_json, last_state);
        if (turn.execution.tool_steps.len == 1) {
            const first = turn.execution.tool_steps[0];
            pass = pass and std.mem.eql(u8, first.assistant orelse "", "CANDIDATE_741") and
                (first.provider_replay != null) == first_replay and first.tool_calls.len == 0 and first.tool_results.len == 0;
            if (first.provider_replay) |replay| pass = pass and std.mem.eql(u8, replay.parts_json, first_state);
        }
        if (pass) successes += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), successes);
}

test "common Stop continues once with original history and joined presentation" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"candidate"}, .content = "candidate" },
        .{ .content = "final" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.enable_route_recovery = false;
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify the answer" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "candidate");
    try expectBodyContains(
        &gateway,
        1,
        "Continue the turn. reirin hook context:\\nverify the answer",
    );
    try std.testing.expectEqualStrings(
        "candidate\nfinal",
        deps.finish_presentation_text.?,
    );
    const original = deps.history_turns.items[0].assistant;
    try std.testing.expectEqualStrings("final", original.assistant);
    try std.testing.expectEqual(@as(usize, 1), original.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", original.execution.tool_steps[0].assistant.?);

    var follow_gateway = FakeGateway.init(alloc, &.{
        .{ .content = "follow-up" },
    });
    defer follow_gateway.deinit();
    var follow_deps = FakeAgentRuntimeDeps.init(alloc);
    defer follow_deps.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.history = deps.history_turns.items;
    try runFakePrompt(
        &follow_gateway,
        &follow_deps,
        follow_fixture.config(),
        follow_job,
    );
    try expectBodyContains(&follow_gateway, 0, "candidate");
    try expectBodyContains(&follow_gateway, 0, "final");
    try expectBodyNotContains(
        &follow_gateway,
        0,
        "Continue the turn. reirin hook context",
    );
}

test "common Stop cancellation during dispatch persists interrupted candidate" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate", .provider_state_json = "[{\"type\":\"reasoning\",\"text\":\"original replay\"}]" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .cancel_continue = "ignored" },
        .cancel_flag = &fixture.cancel_flag,
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expect(deps.history_turns.items[0].interrupted.execution.tool_steps[0].provider_replay != null);
    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    try std.testing.expect(deps.history_turns.items[0] == .interrupted);
    try std.testing.expectEqualStrings(
        "candidate",
        deps.history_turns.items[0].interrupted.execution.tool_steps[0].assistant.?,
    );
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items[0].interrupted.execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 0), deps.history_turns.items[0].interrupted.execution.tool_steps[0].tool_calls.len);
    try std.testing.expectEqualStrings("", deps.history_turns.items[0].interrupted.assistant orelse "");
    try std.testing.expectEqual(
        types.FinishedPromptProjection.assistant_text,
        deps.finish_projection.?,
    );
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.interrupted,
        deps.finalized_outcome.?,
    );
}

test "common Stop pre-dispatch cancellation retains candidate without calling handler" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    deps.cancel_on_text = &fixture.cancel_flag;
    deps.cancel_on_text_match = "\n";
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .allow,
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 0), handler.calls);
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    try std.testing.expectEqualStrings(
        "candidate",
        deps.history_turns.items[0].interrupted.execution.tool_steps[0].assistant.?,
    );
    try std.testing.expectEqual(
        types.FinishedPromptProjection.assistant_text,
        deps.finish_projection.?,
    );
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.interrupted,
        deps.finalized_outcome.?,
    );
}

test "common Stop later provider failure pauses with candidate still visible" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"candidate"}, .content = "candidate" },
        .{ .finish_reason = .provider_error },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.enable_route_recovery = false;
    deps.enable_recovery_checkpoint = true;
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    var config = fixture.config();
    config.max_provider_attempts = 1;
    // The provider failure retries autonomously now; park the turn with a
    // lifecycle pause (the user's try-later) when the retry is scheduled.
    var pause_flag = std.atomic.Value(bool).init(false);
    deps.pause_on_auto_retry_status = true;
    deps.recovery_pause_flag = &pause_flag;
    config.recovery_pause_flag = &pause_flag;
    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        config,
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expect(textContains(&deps, "candidate"));
    try std.testing.expectEqual(@as(usize, 0), deps.history_turns.items.len);
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.paused,
        deps.finalized_outcome.?,
    );
    try std.testing.expectEqual(@as(usize, 0), deps.finish_event_count);
    const checkpoint = deps.recovery_checkpoints.items[deps.recovery_checkpoints.items.len - 1];
    try std.testing.expectEqualStrings("", checkpoint.assistant_source);
    try std.testing.expectEqual(@as(usize, 1), checkpoint.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", checkpoint.execution.tool_steps[0].assistant.?);
}

test "common Stop later stream failure persists copied partial text" {
    const alloc = std.testing.allocator;
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{
            .chunks = &.{"partial"},
            .stream_error_after_chunks = error.TestProviderFailure,
        },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try std.testing.expectError(
        error.TestProviderFailure,
        runFakePromptWithLifecycle(
            &gateway,
            &deps,
            fixture.config(),
            fixture.job(),
            testLifecycleContext(view, alloc, fixture.workspace_root),
        ),
    );

    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqualStrings(
        "candidate\npartial",
        deps.finish_presentation_text.?,
    );
    try std.testing.expectEqualStrings("partial", deps.history_turns.items[0].assistant.assistant);
    try std.testing.expectEqualStrings("candidate", deps.history_turns.items[0].assistant.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.failed,
        deps.finalized_outcome.?,
    );
}

test "common Stop retained partial does not borrow the stream buffer" {
    const alloc = std.testing.allocator;
    var source = [_]u8{ 'p', 'a', 'r', 't', 'i', 'a', 'l' };
    var stop_state = CommonStopState{};

    try copyLatestStopPartial(alloc, &stop_state, &source);
    defer alloc.free(@constCast(stop_state.latest_partial.?));
    source[0] = 'X';

    try std.testing.expectEqualStrings("partial", stop_state.latest_partial.?);
}

test "common Stop step limit retains candidate and current-turn execution" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_read", "read_file", "{\"path\":\"README.md\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{ .tool_calls = &calls },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var config = fixture.config();
    config.agent_step_limit = 2;
    const limit_notice = "TEST_STEP_LIMIT";
    config.step_limit_notice = limit_notice;
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        config,
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    const turn = deps.history_turns.items[0].assistant;
    try std.testing.expectEqualStrings("candidate\n" ++ limit_notice, deps.finish_presentation_text.?);
    try std.testing.expectEqualStrings(limit_notice, turn.assistant);
    try std.testing.expectEqual(types.TurnPresentationOutcome.failed, deps.finalized_outcome.?);
    try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", turn.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqualStrings(
        "read_file",
        turn.execution.tool_steps[1].tool_calls[0].name,
    );
    try std.testing.expectEqual(
        types.PersistedToolStatus.success,
        turn.execution.tool_steps[1].tool_results[0].status,
    );
}

test "common Stop length-limited tool failure retains candidate" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_read", "read_file", "{\"path\":\"README.md\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{
            .content = "partial",
            .tool_calls = &calls,
            .finish_reason = .length,
        },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    const assistant = deps.finish_presentation_text.?;
    try std.testing.expect(std.mem.startsWith(u8, assistant, "candidate\npartial"));
    try std.testing.expect(std.mem.find(u8, assistant, "did not execute") != null);
    try std.testing.expect(std.mem.startsWith(u8, deps.history_turns.items[0].assistant.assistant, "partial\n"));
    try std.testing.expectEqualStrings("candidate", deps.history_turns.items[0].assistant.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.failed,
        deps.finalized_outcome.?,
    );
}

test "common Stop handler errors fail open" {
    const actions = [_]StopTestHandler.Action{
        .fail,
        .cancel_error,
    };

    for (actions) |action| {
        const alloc = std.testing.allocator;
        var gateway = FakeGateway.init(alloc, &.{
            .{ .content = "candidate" },
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        defer deps.deinit();
        var fixture = PromptFixture{};
        var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer lifecycle_runtime.deinit();
        var handler = StopTestHandler{
            .alloc = alloc,
            .action = action,
        };
        defer handler.deinit();
        const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

        try runFakePromptWithLifecycle(
            &gateway,
            &deps,
            fixture.config(),
            fixture.job(),
            testLifecycleContext(view, alloc, fixture.workspace_root),
        );

        try std.testing.expectEqual(@as(usize, 1), handler.calls);
        try std.testing.expectEqualStrings(
            "candidate",
            deps.history_turns.items[0].assistant.execution.tool_steps[0].assistant.?,
        );
        try std.testing.expectEqual(
            types.TurnPresentationOutcome.completed,
            deps.finalized_outcome.?,
        );
    }
}

test "common Stop HTTP failure pauses with candidate and partial still visible" {
    const alloc = std.testing.allocator;
    const chunks = [_][]const u8{"later partial"};
    var gateway = FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"candidate"}, .content = "candidate" },
        .{
            .status = .bad_gateway,
            .err_body = "gateway unavailable",
            .chunks = &chunks,
        },
        .{
            .status = .bad_gateway,
            .err_body = "gateway unavailable",
        },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    var config = fixture.config();
    config.max_provider_attempts = 2;
    // HTTP status failures retry patiently forever now; park the turn with a
    // lifecycle pause (the user's try-later) when the retry is scheduled.
    var pause_flag = std.atomic.Value(bool).init(false);
    deps.pause_on_auto_retry_status = true;
    deps.recovery_pause_flag = &pause_flag;
    config.recovery_pause_flag = &pause_flag;
    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        config,
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expect(textContains(&deps, "candidate"));
    try std.testing.expect(textContains(&deps, "later partial"));
    try std.testing.expectEqual(@as(usize, 0), deps.history_turns.items.len);
    try std.testing.expectEqual(@as(?std.http.Status, null), deps.http_status);
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.paused,
        deps.finalized_outcome.?,
    );
}

test "common Stop finish_turn retains candidate and execution memory" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_finish", "read_file", "{\"path\":\"README.md\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{
            .content = "working",
            .tool_calls = &calls,
        },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.exec_plans = &.{.{ .result = .{
        .model_output = "finished",
        .finish_turn = true,
    } }};
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    const turn = deps.history_turns.items[0].assistant;
    try std.testing.expectEqualStrings("candidate\nworking", deps.finish_presentation_text.?);
    try std.testing.expectEqualStrings("", turn.assistant);
    try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", turn.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqualStrings("working", turn.execution.tool_steps[1].assistant.?);
    try std.testing.expectEqualStrings(
        "call_finish",
        turn.execution.tool_steps[1].tool_calls[0].id,
    );
    try std.testing.expectEqual(
        types.PersistedToolStatus.success,
        turn.execution.tool_steps[1].tool_results[0].status,
    );
}

test "common Stop cancellation excludes active call and keeps typed failed peer" {
    const alloc = std.testing.allocator;
    const peer_calls = [_]ToolCall{
        toolCall("call_peer", "web_search", "{\"query\":\"current news\"}"),
    };
    const active_calls = [_]ToolCall{
        toolCall("call_active", "read_file", "{\"path\":\"README.md\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{ .tool_calls = &peer_calls },
        .{ .tool_calls = &active_calls },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.exec_plans = &.{.{ .result = .{
        .model_output = "plain peer result",
        .status = .failure,
    } }};
    deps.permission_decisions = &.{ .once, .deny };
    defer deps.deinit();
    var fixture = PromptFixture{};
    deps.cancel_on_permission = &fixture.cancel_flag;
    deps.cancel_on_permission_name = "read_file";
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 1), handler.calls);
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    const turn = deps.history_turns.items[0].interrupted;
    try std.testing.expectEqualStrings("candidate", deps.finish_presentation_text.?);
    try std.testing.expectEqualStrings("", turn.assistant orelse "");
    try std.testing.expectEqualStrings("call_active", turn.tool_call.?.id);
    try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", turn.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqual(@as(usize, 0), turn.execution.tool_steps[0].tool_calls.len);
    try std.testing.expectEqualStrings(
        "call_peer",
        turn.execution.tool_steps[1].tool_calls[0].id,
    );
    try std.testing.expectEqual(
        types.PersistedToolStatus.failure,
        turn.execution.tool_steps[1].tool_results[0].status,
    );
    try std.testing.expectEqualStrings(
        "plain peer result",
        turn.execution.tool_steps[1].tool_results[0].output,
    );
    try std.testing.expectEqual(
        types.FinishedPromptProjection.assistant_text,
        deps.finish_projection.?,
    );
}

test "common Stop interruption keeps only completed calls from a partially attempted step" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);
    const calls = [_]ToolCall{
        toolCall("call_completed", "read_file", "{\"path\":\"README.md\"}"),
        toolCall("call_cancelled", "browser_snapshot", "{}"),
        toolCall("call_unattempted", "grep_files", "{\"pattern\":\"Hooks\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{
            .tool_calls = &calls,
            .provider_state_json =
            \\[{"type":"reasoning","text":"PARTIAL_BATCH_REPLAY"},{"type":"tool-call","toolCallId":"call_completed"},{"type":"tool-call","toolCallId":"call_cancelled"},{"type":"tool-call","toolCallId":"call_unattempted"}]
            ,
        },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.exec_plans = &.{
        .{ .result = .{ .model_output = "completed result" } },
        .{ .err = error.Cancelled },
    };
    defer deps.deinit();
    var fixture = PromptFixture{};
    deps.cancel_on_execute = &fixture.cancel_flag;
    deps.cancel_on_execute_name = "browser_snapshot";
    var config = fixture.config();
    config.tool_result_dir = result_dir;
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        config,
        fixture.job(),
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 2), deps.executed_names.items.len);
    const turn = deps.history_turns.items[0].interrupted;
    try std.testing.expectEqualStrings("call_cancelled", turn.tool_call.?.id);
    try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", turn.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqual(@as(usize, 0), turn.execution.tool_steps[0].tool_calls.len);
    try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps[1].tool_calls.len);
    try std.testing.expectEqualStrings(
        "call_completed",
        turn.execution.tool_steps[1].tool_calls[0].id,
    );
    try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps[1].tool_results.len);
    try std.testing.expectEqualStrings(
        "completed result",
        turn.execution.tool_steps[1].tool_results[0].output,
    );

    const session_log = @import("../../../session/session_log.zig");
    var dir = try io_mod.openOrCreateVerifiedPrivateDirFromDir(tmp.dir, "session");
    defer dir.close();
    {
        const file = try dir.dir.createFile(std.testing.io, "events.jsonl", .{
            .read = true,
            .permissions = io_mod.private_file_permissions,
        });
        var writer = try session_log.ConversationWriter.init(alloc, file);
        defer writer.deinit();
        try writer.appendHistoryTurn(alloc, 1, deps.history_turns.items[0]);
    }
    const history = try session_log.loadConversationHistoryRange(alloc, &dir, 0, 1);
    defer types.freeHistoryTurnSlice(alloc, history);
    try std.testing.expectEqual(@as(usize, 1), history.len);
    var follow_gateway = FakeGateway.init(alloc, &.{.{ .content = "resumed" }});
    defer follow_gateway.deinit();
    var follow_deps = FakeAgentRuntimeDeps.init(alloc);
    defer follow_deps.deinit();
    var follow_fixture = PromptFixture{};
    var follow_job = follow_fixture.job();
    follow_job.history = history;
    try runFakePrompt(&follow_gateway, &follow_deps, follow_fixture.config(), follow_job);
    try expectBodyContains(&follow_gateway, 0, "completed result");
    try expectBodyContains(&follow_gateway, 0, "call_cancelled");
    try expectBodyNotContains(&follow_gateway, 0, "call_unattempted");
    try expectBodyNotContains(&follow_gateway, 0, "PARTIAL_BATCH_REPLAY");
    try std.testing.expect(history[0].interrupted.execution.tool_steps[1].provider_replay == null);
}

test "two standalone compaction cuts retain matching request and finalization history" {
    const execution_memory = @import("../execution_memory.zig");
    const alloc = std.testing.allocator;
    const first_call = toolCall("first_tool", "read_file", "{\"path\":\"a.txt\"}");
    const last_call = toolCall("last_tool", "read_file", "{\"path\":\"b.txt\"}");
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .content = "first candidate", .standalone_response = true },
        .{ .role = .user, .content = "Continue the turn. reirin hook context:\nverify" },
        .{ .role = .assistant, .tool_calls = &.{first_call} },
        .{ .role = .tool, .content = "first result", .tool_call_id = first_call.id, .tool_name = first_call.name, .tool_result_status = .success },
        .{
            .role = .assistant,
            .provider_replay = .{
                .source = .{ .provider = test_support.fakeProviderId(), .model = "anthropic/claude-opus-4.6" },
                .parts_json = "[{\"type\":\"reasoning\",\"text\":\"COMPACTED_PRIVATE_REPLAY\"}]",
            },
        },
        .{ .role = .user, .content = "Summarize what you just did." },
        .{ .role = .assistant, .tool_calls = &.{last_call} },
        .{ .role = .tool, .content = "last result", .tool_call_id = last_call.id, .tool_name = last_call.name, .tool_result_status = .success },
    };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var offset: usize = 0;
    var boundary: execution_memory.CompactedExecutionBoundary = .{};
    const cuts = [_]struct { end: usize, steps: usize }{
        .{ .end = 4, .steps = 1 },
        .{ .end = messages.len, .steps = 2 },
    };
    for (cuts) |cut| {
        const before = try execution_memory.buildExecutionMemory(arena.allocator(), messages[offset..cut.end]);
        offset += try execution_memory.retainedMessageOffset(messages[offset..cut.end], .{ .tool_steps = cut.steps });
        boundary.tool_steps += cut.steps;
        const retained = try execution_memory.buildExecutionMemory(arena.allocator(), messages[offset..cut.end]);
        try std.testing.expectEqual(before.tool_steps.len - cut.steps, retained.tool_steps.len);
        try std.testing.expectEqual(@as(usize, 1), retained.tool_steps.len);
        try std.testing.expectEqualStrings(before.tool_steps[cut.steps].tool_calls[0].id, retained.tool_steps[0].tool_calls[0].id);
    }
    try std.testing.expectEqual(@as(usize, 5), offset);
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(&runtime_deps, 1, testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, "/tmp/workspace"));
    defer finalization.deinit();
    finalization.compacted_execution = boundary;
    var fixture = PromptFixture{};
    var summary = TurnSummaryAccumulator{ .turn_started_at_ms = 1000 };
    var finish_trace = PromptFinishTrace{ .ctx = .{ .turn_id = 1 } };
    try finishCommonAssistantTerminal(&runtime_deps, &finalization, arena.allocator(), fixture.job(), &messages, &summary, .{ .history = "final answer" }, .completed, .completed, &finish_trace, "completed", null);
    const turn = deps.history_turns.items[0].assistant;
    try std.testing.expectEqualStrings("final answer", turn.assistant);
    try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
    try std.testing.expectEqualStrings(last_call.id, turn.execution.tool_steps[0].tool_calls[0].id);
    try std.testing.expectEqualStrings("last result", turn.execution.tool_steps[0].tool_results[0].output);
    var follow_gateway = FakeGateway.init(alloc, &.{.{ .content = "follow-up" }});
    defer follow_gateway.deinit();
    var follow_deps = FakeAgentRuntimeDeps.init(alloc);
    defer follow_deps.deinit();
    var follow_job = fixture.job();
    follow_job.history = deps.history_turns.items;
    try runFakePrompt(&follow_gateway, &follow_deps, fixture.config(), follow_job);
    try expectBodyContains(&follow_gateway, 0, "last result");
    try expectBodyNotContains(&follow_gateway, 0, "first candidate");
    try expectBodyNotContains(&follow_gateway, 0, "first_tool");
    try expectBodyNotContains(&follow_gateway, 0, "COMPACTED_PRIVATE_REPLAY");
}

test "common Stop parallel cancellation preserves ordinary cancelled peer as completed failure" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_ordinary_cancel", "read_file", "{\"path\":\"README.md\"}"),
        toolCall("call_owner_signal", "grep_files", "{\"pattern\":\"Hooks\"}"),
        toolCall("call_completed_peer", "glob_files", "{\"pattern\":\"src/main.zig\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{ .tool_calls = &calls },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    var fixture = PromptFixture{};
    deps.ordinary_cancel_on_execute_name = "read_file";
    deps.cancel_on_execute = &fixture.cancel_flag;
    deps.cancel_on_execute_name = "grep_files";
    deps.cancel_on_execute_after_started = calls.len;
    deps.cancel_on_execute_after_ordinary_error = true;
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);
    var job = fixture.job();
    job.permission_mode = .auto;

    try runFakePromptWithLifecycle(
        &gateway,
        &deps,
        fixture.config(),
        job,
        testLifecycleContext(view, alloc, fixture.workspace_root),
    );

    try std.testing.expectEqual(@as(usize, 3), deps.executed_names.items.len);
    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    const turn = deps.history_turns.items[0].interrupted;
    try std.testing.expectEqualStrings("candidate", deps.finish_presentation_text.?);
    try std.testing.expectEqualStrings("", turn.assistant orelse "");
    try std.testing.expect(turn.tool_call == null);
    try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", turn.execution.tool_steps[0].assistant.?);
    try std.testing.expectEqual(@as(usize, 0), turn.execution.tool_steps[0].tool_calls.len);
    const step = turn.execution.tool_steps[1];
    try std.testing.expectEqual(@as(usize, 3), step.tool_calls.len);
    try std.testing.expectEqual(@as(usize, 3), step.tool_results.len);
    try std.testing.expectEqualStrings("call_ordinary_cancel", step.tool_calls[0].id);
    try std.testing.expectEqualStrings("call_owner_signal", step.tool_calls[1].id);
    try std.testing.expectEqualStrings("call_completed_peer", step.tool_calls[2].id);
    try std.testing.expectEqual(
        types.PersistedToolStatus.failure,
        step.tool_results[0].status,
    );
    try std.testing.expect(std.mem.find(
        u8,
        step.tool_results[0].output,
        "Cancelled",
    ) != null);
    try std.testing.expectEqual(
        types.PersistedToolStatus.success,
        step.tool_results[1].status,
    );
    try std.testing.expectEqual(
        types.PersistedToolStatus.success,
        step.tool_results[2].status,
    );
}

test "common Stop failure excludes a later call without a result" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        .{
            .id = "call_completed",
            .name = "perplexity_search",
            .arguments_json = "{}",
            .provider_result = "completed provider result",
            .provenance = .provider_executed,
        },
        toolCall("call_resultless", "read_file", "{\"path\":\"README.md\"}"),
    };
    var gateway = FakeGateway.init(alloc, &.{
        .{ .content = "candidate" },
        .{ .tool_calls = &calls },
    });
    defer gateway.deinit();
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.exec_plans = &.{.{ .result = .{ .model_output = "never persisted" } }};
    deps.fail_status_finished = true;
    defer deps.deinit();
    var fixture = PromptFixture{};
    var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer lifecycle_runtime.deinit();
    var handler = StopTestHandler{
        .alloc = alloc,
        .action = .{ .continue_once = "verify" },
    };
    defer handler.deinit();
    const view = try registerStopTestHandler(&lifecycle_runtime, &handler);

    try std.testing.expectError(
        error.TestStatusPublicationFailure,
        runFakePromptWithLifecycle(
            &gateway,
            &deps,
            fixture.config(),
            fixture.job(),
            testLifecycleContext(view, alloc, fixture.workspace_root),
        ),
    );

    try std.testing.expectEqual(@as(usize, 1), deps.history_turns.items.len);
    const execution = deps.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try std.testing.expectEqualStrings("candidate", execution.tool_steps[0].assistant.?);
    const step = execution.tool_steps[1];
    try std.testing.expectEqual(@as(usize, 1), step.tool_calls.len);
    try std.testing.expectEqualStrings("call_completed", step.tool_calls[0].id);
    try std.testing.expectEqual(@as(usize, 1), step.tool_results.len);

    var replay: std.ArrayList(ChatMessage) = .empty;
    defer replay.deinit(alloc);
    try session_runtime.appendHistoryChatMessages(
        alloc,
        &replay,
        deps.history_turns.items,
    );
    try std.testing.expectEqual(@as(usize, 4), replay.items.len);
    try std.testing.expectEqualStrings("candidate", replay.items[1].content.?);
    try std.testing.expectEqual(@as(usize, 1), replay.items[2].tool_calls.len);
    try std.testing.expectEqualStrings(
        "call_completed",
        replay.items[2].tool_calls[0].id,
    );
    try std.testing.expectEqualStrings(
        "call_completed",
        replay.items[3].tool_call_id.?,
    );
}

test "common Stop terminal publication failures win over history errors without retries" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |fail_finish_event| {
        var gateway = FakeGateway.init(alloc, &.{
            .{ .content = "candidate" },
            .{ .finish_reason = .provider_error },
        });
        defer gateway.deinit();
        var deps = FakeAgentRuntimeDeps.init(alloc);
        deps.history_propagation_error = error.TestHistoryPropagationFailed;
        if (fail_finish_event) {
            deps.finish_event_error = error.TestFinishEventFailed;
        } else {
            deps.finalization_error = error.TestFinalizationFailed;
        }
        defer deps.deinit();
        var fixture = PromptFixture{};
        var lifecycle_runtime = lifecycle_hooks.Runtime.init(alloc);
        defer lifecycle_runtime.deinit();
        var handler = StopTestHandler{ .alloc = alloc, .action = .{ .continue_once = "verify" } };
        defer handler.deinit();
        const view = try registerStopTestHandler(&lifecycle_runtime, &handler);
        try std.testing.expectError(
            if (fail_finish_event) error.TestFinishEventFailed else error.TestFinalizationFailed,
            runFakePromptWithLifecycle(&gateway, &deps, fixture.config(), fixture.job(), testLifecycleContext(view, alloc, fixture.workspace_root)),
        );
        try std.testing.expectEqual(@as(usize, 1), deps.history_propagation_count);
        try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
        try std.testing.expectEqual(@as(usize, @intFromBool(fail_finish_event)), deps.finish_event_attempt_count);
        try std.testing.expectEqual(@as(usize, 0), deps.finish_event_count);
    }
}

test "common Stop terminal payload construction failure leaves guard open for one fallback" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        toolCall("call_read", "read_file", "{\"path\":\"README.md\"}"),
    };
    const messages = [_]ChatMessage{
        .{
            .role = .assistant,
            .tool_calls = &calls,
        },
        .{
            .role = .tool,
            .content = "result",
            .tool_call_id = "call_read",
            .tool_name = "read_file",
            .tool_result_status = .success,
        },
    };
    var failing = std.testing.FailingAllocator.init(
        alloc,
        .{ .fail_index = 0 },
    );
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(
        &runtime_deps,
        1,
        testLifecycleContext(
            lifecycle_hooks.RuntimeView.empty(),
            alloc,
            "/tmp/workspace",
        ),
    );
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.turn_id = 1;
    var summary = TurnSummaryAccumulator{
        .turn_started_at_ms = 1000,
    };
    var finish_trace = PromptFinishTrace{
        .ctx = .{ .turn_id = 1 },
    };

    try std.testing.expectError(
        error.OutOfMemory,
        finishCommonAssistantTerminal(
            &runtime_deps,
            &finalization,
            failing.allocator(),
            job,
            &messages,
            &summary,
            .{ .history = "candidate" },
            .failed,
            null,
            &finish_trace,
            "error",
            null,
        ),
    );

    try std.testing.expectEqual(TurnFinalizationGuard.State.open, finalization.state);
    try std.testing.expectEqual(@as(usize, 0), deps.history_propagation_count);
    try std.testing.expectEqual(@as(usize, 0), deps.finalization_count);

    try finalization.finish(.failed, null, null);
    try std.testing.expectEqual(TurnFinalizationGuard.State.emitted, finalization.state);
    try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), deps.finish_event_attempt_count);
}

test "TurnFinalizationGuard attempts every tracked lease without replacing accepted completion" {
    const alloc = std.testing.allocator;
    const cleanup_errors = [_]?anyerror{
        error.TestFirstCleanupFailed,
        null,
    };
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.terminal_lease_cleanup_errors = &cleanup_errors;
    defer deps.deinit();
    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(
        &runtime_deps,
        41,
        testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, "/tmp/workspace"),
    );
    defer finalization.deinit();

    try finalization.track_agent_terminal_lease("terminal-one");
    try finalization.track_agent_terminal_lease("terminal-two");
    finalization.remove_agent_terminal_lease("terminal-missing");
    const finished = try types.dupeFinishedPrompt(std.heap.c_allocator, .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("accepted answer"),
        } },
    });

    try finalization.finish(.completed, .completed, finished);
    try finalization.finish(.failed, null, null);
    try std.testing.expectEqual(TurnFinalizationGuard.State.emitted, finalization.state);
    try std.testing.expectEqual(@as(usize, 2), deps.terminal_lease_cleanup_ids.items.len);
    try std.testing.expectEqualStrings("terminal-one", deps.terminal_lease_cleanup_ids.items[0]);
    try std.testing.expectEqualStrings("terminal-two", deps.terminal_lease_cleanup_ids.items[1]);
    try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
    try std.testing.expectEqual(@as(usize, 1), deps.finish_event_count);
    try std.testing.expectEqual(@as(usize, 1), deps.finish_event_attempt_count);
    try std.testing.expectEqualStrings("accepted answer", deps.finish_assistant_text.?);
}

test "TurnFinalizationGuard removes explicit release without cleanup" {
    const alloc = std.testing.allocator;
    var deps = FakeAgentRuntimeDeps.init(alloc);
    defer deps.deinit();
    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(
        &runtime_deps,
        42,
        testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, "/tmp/workspace"),
    );
    defer finalization.deinit();

    try finalization.track_agent_terminal_lease("terminal-released");
    finalization.remove_agent_terminal_lease("terminal-released");
    try finalization.finish(.completed, null, null);

    try std.testing.expectEqual(@as(usize, 0), deps.terminal_lease_cleanup_ids.items.len);
    try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
}

test "TurnFinalizationGuard runs PostTurnEnd after failed finish prompt publication" {
    const alloc = std.testing.allocator;
    var deps = FakeAgentRuntimeDeps.init(alloc);
    deps.finish_event_error = error.TestFinishEventFailed;
    defer deps.deinit();

    var hook_capture = PostTurnEndFinalizationCapture{ .deps = &deps };
    var hook_runtime = lifecycle_hooks.Runtime.init(alloc);
    defer hook_runtime.deinit();
    try hook_runtime.registerPostTurnEnd(.{
        .name = "capture",
        .ctx = &hook_capture,
        .run = PostTurnEndFinalizationCapture.run,
    });

    const runtime_deps = deps.deps();
    var finalization = TurnFinalizationGuard.init(
        &runtime_deps,
        9,
        testLifecycleContext(hook_runtime.freeze(), alloc, "/tmp/workspace"),
    );
    const finished = try types.dupeFinishedPrompt(std.heap.c_allocator, .{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("answer"),
        } },
    });

    try std.testing.expectError(
        error.TestFinishEventFailed,
        finalization.finish(.completed, .completed, finished),
    );
    try finalization.finish(.failed, null, null);

    try std.testing.expectEqual(TurnFinalizationGuard.State.emitted, finalization.state);
    try std.testing.expectEqual(@as(usize, 1), deps.finalization_count);
    try std.testing.expectEqual(@as(usize, 1), deps.finish_event_attempt_count);
    try std.testing.expectEqual(@as(usize, 1), hook_capture.calls);
    try std.testing.expectEqual(@as(usize, 1), hook_capture.finish_event_attempts[0]);
    try std.testing.expectEqual(@as(u64, 9), hook_capture.turn_ids[0]);
    try std.testing.expectEqual(types.TurnPresentationOutcome.completed, hook_capture.outcomes[0]);
    try std.testing.expectEqual(@as(?types.ProviderCompletionDisposition, .completed), hook_capture.dispositions[0]);
}
