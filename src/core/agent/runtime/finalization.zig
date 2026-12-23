const std = @import("std");
const mem_utils = @import("../../shared/mem_utils.zig");
const hooks = @import("../../hooks/hooks.zig");
const types = @import("../../shared/types.zig");
const otel = @import("../../telemetry/telemetry.zig");
const deps_mod = @import("deps.zig");
const execution_memory = @import("execution_memory.zig");
const lifecycle_runtime = @import("lifecycle.zig");
const model_response_recovery = @import("model_response_recovery.zig");
const telemetry = @import("telemetry.zig");
const worker_runtime = @import("../worker_runtime.zig");

const Allocator = std.mem.Allocator;
const AgentRuntimeDeps = deps_mod.AgentRuntimeDeps;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const LifecycleContext = lifecycle_runtime.LifecycleContext;
const QueuedPrompt = worker_runtime.QueuedPrompt;
const TurnSummaryAccumulator = telemetry.TurnSummaryAccumulator;

pub const PromptFinishTrace = struct {
    ctx: otel.Context,
    emitted: bool = false,

    pub fn finish(self: *PromptFinishTrace, outcome: []const u8) void {
        if (self.emitted) return;
        self.emitted = true;
        otel.event(.info, "agent", "prompt_finish", self.ctx, "outcome_kind={s}", .{outcome});
    }
};

pub const TurnFinalizationGuard = struct {
    pub const State = enum {
        open,
        emitted,
        fatal,
    };

    deps: *const AgentRuntimeDeps,
    turn_id: u64,
    lifecycle: LifecycleContext,
    state: State = .open,
    outcome: ?types.TurnPresentationOutcome = null,
    provider_error: ?@import("../../i18n/localized_text.zig").LocalizedText = null,
    compacted_execution: execution_memory.CompactedExecutionBoundary = .{},
    compacted_replay_strip_tool_steps_end: usize = 0,
    compacted_replay_strip_protocol: ?@import("../../config/configured_provider.zig").Protocol = null,
    agent: ?*const @import("agent.zig").Agent = null,
    // Only scalars survive a checkpoint write; message/source storage remains
    // borrowed by the synchronous sink. The suffix itself is append-only.
    recovery_checkpoint: ?struct {
        suffix_len: usize,
        consumed_attempts: usize,
        outstanding_reservation: bool,
        cause: model_response_recovery.FailureCause,
        strategy: ?model_response_recovery.Strategy,
        tool_evidence: model_response_recovery.ToolEvidence,
    } = null,
    lease_allocator: Allocator = std.heap.c_allocator,
    agent_terminal_leases: std.ArrayList([]u8) = .empty,

    pub fn init(
        deps: *const AgentRuntimeDeps,
        turn_id: u64,
        lifecycle_context: LifecycleContext,
    ) TurnFinalizationGuard {
        std.debug.assert(turn_id != 0);
        return .{
            .deps = deps,
            .turn_id = turn_id,
            .lifecycle = lifecycle_context,
        };
    }

    pub fn deinit(self: *TurnFinalizationGuard) void {
        for (self.agent_terminal_leases.items) |session_id| {
            self.lease_allocator.free(session_id);
        }
        self.agent_terminal_leases.deinit(self.lease_allocator);
        self.* = undefined;
    }

    /// Projects context history for persistence after compaction and attaches the
    /// planner's latest checklist, allocated in `arena`. Display completion uses
    /// presentationTurn instead of treating this trimmed suffix as the archive.
    pub fn finishedExecution(self: *const TurnFinalizationGuard, arena: Allocator, execution: types.ExecutionMemory) !types.ExecutionMemory {
        var projected = try self.compacted_execution.project(arena, execution);
        projected.provider_error = self.provider_error;
        if (self.agent) |agent| projected.cot_reviews = try execution_memory.projectCotReviews(arena, agent.cot_reviews.items, self.compacted_execution.tool_steps);
        try execution_memory.stripCompactedRetainedToolStepReplay(
            arena,
            &projected,
            self.compacted_replay_strip_tool_steps_end -| self.compacted_execution.tool_steps,
            self.compacted_replay_strip_protocol,
        );
        if (self.agent) |agent| projected.conversation_pins = try agent.snapshotPersistedConversationState(arena);
        if (self.deps.turn_checklist) |lookup| {
            projected.checklist = lookup(self.deps.ctx, arena, self.turn_id) catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                otel.log(.err, "agent", self.lifecycle.telemetry_ctx, "turn checklist unavailable turn_id={d} err={s}", .{ self.turn_id, @errorName(err) });
                break :blk null;
            };
        }
        return projected;
    }

    /// Borrows the full original execution for terminal display reconciliation.
    /// Context-only publication remains trimmed; checklist, summary, files and
    /// pins keep the already prepared terminal values without another lookup.
    pub fn presentationTurn(self: *const TurnFinalizationGuard, context_turn: HistoryTurn, full_execution: types.ExecutionMemory) HistoryTurn {
        var turn = context_turn;
        const display = switch (turn) {
            .assistant => |*entry| &entry.execution,
            .interrupted => |*entry| &entry.execution,
            .compacted_summary => return turn,
        };
        display.tool_steps = full_execution.tool_steps;
        display.steering = full_execution.steering;
        display.cot_reviews = if (self.agent) |agent| agent.cot_reviews.items else full_execution.cot_reviews;
        return turn;
    }

    /// Recovery snapshots share the terminal pin boundary without invoking
    /// checklist lookup on each provider reservation.
    pub fn checkpointExecution(self: *const TurnFinalizationGuard, arena: Allocator, execution: types.ExecutionMemory) !types.ExecutionMemory {
        var projected = try self.compacted_execution.project(arena, execution);
        if (self.agent) |agent| projected.cot_reviews = try execution_memory.projectCotReviews(arena, agent.cot_reviews.items, self.compacted_execution.tool_steps);
        try execution_memory.stripCompactedRetainedToolStepReplay(
            arena,
            &projected,
            self.compacted_replay_strip_tool_steps_end -| self.compacted_execution.tool_steps,
            self.compacted_replay_strip_protocol,
        );
        if (self.agent) |agent| projected.conversation_pins = try agent.snapshotPersistedConversationState(arena);
        return projected;
    }

    pub fn track_agent_terminal_lease(
        self: *TurnFinalizationGuard,
        session_id: []const u8,
    ) Allocator.Error!void {
        for (self.agent_terminal_leases.items) |tracked| {
            if (std.mem.eql(u8, tracked, session_id)) return;
        }
        const owned = try self.lease_allocator.dupe(u8, session_id);
        errdefer self.lease_allocator.free(owned);
        try self.agent_terminal_leases.append(self.lease_allocator, owned);
    }

    pub fn remove_agent_terminal_lease(
        self: *TurnFinalizationGuard,
        session_id: []const u8,
    ) void {
        for (self.agent_terminal_leases.items, 0..) |tracked, index| {
            if (!std.mem.eql(u8, tracked, session_id)) continue;
            const removed = self.agent_terminal_leases.swapRemove(index);
            self.lease_allocator.free(removed);
            return;
        }
    }

    fn cleanup_agent_terminal_leases(self: *TurnFinalizationGuard) void {
        for (self.agent_terminal_leases.items) |session_id| {
            self.deps.release_agent_terminal_lease(
                self.deps.ctx,
                session_id,
            ) catch |err| {
                otel.log(
                    .err,
                    "terminal",
                    self.lifecycle.telemetry_ctx,
                    "turn lease cleanup failed turn_id={d} session_id={s} err={s}",
                    .{ self.turn_id, session_id, @errorName(err) },
                );
            };
        }
    }

    pub fn finish(
        self: *TurnFinalizationGuard,
        outcome: types.TurnPresentationOutcome,
        disposition: ?types.ProviderCompletionDisposition,
        finished_prompt: ?types.FinishedPrompt,
    ) !void {
        if (self.state != .open) {
            if (finished_prompt) |finished| {
                types.freeFinishedPrompt(std.heap.c_allocator, finished);
            }
            otel.log(
                .debug,
                "agent",
                self.lifecycle.telemetry_ctx,
                "duplicate turn finalization ignored turn_id={d} state={s}",
                .{ self.turn_id, @tagName(self.state) },
            );
            return;
        }

        if (outcome == .failed) {
            if (self.deps.turn_capture) |capture| capture.failed = true;
        }

        self.cleanup_agent_terminal_leases();

        self.deps.finalize_turn(self.deps.ctx, self.turn_id, outcome, disposition) catch |err| {
            self.state = .fatal;
            if (finished_prompt) |finished| {
                types.freeFinishedPrompt(std.heap.c_allocator, finished);
            }
            return err;
        };
        self.state = .emitted;
        self.outcome = outcome;
        if (outcome == .interrupted) otel.count("reirin.interrupts", self.lifecycle.telemetry_ctx, 1, .{});

        defer lifecycle_runtime.dispatchPostTurnEndCheckpoint(self.lifecycle, .{
            .turn_id = self.turn_id,
            .outcome = outcome,
            .provider_disposition = disposition,
        });

        if (finished_prompt) |finished| {
            var qualified_finished = finished;
            qualified_finished.terminal_outcome = outcome;
            try self.deps.push_event(self.deps.ctx, .{ .finish_prompt = qualified_finished });
        }
    }
};

pub const TerminalText = struct {
    history: []const u8,
    presentation: ?[]const u8 = null,
};

/// The candidate is already retained as an original response. History borrows
/// only current text; the caller owns the joined presentation.
pub fn stopTerminalText(
    alloc: std.mem.Allocator,
    candidate: ?[]const u8,
    current: ?[]const u8,
) Allocator.Error!TerminalText {
    const presentation = try hooks.prompt.joinVisibleSegments(alloc, candidate, current);
    return .{
        .history = current orelse "",
        .presentation = presentation,
    };
}

pub fn finishAssistantTerminalWithExecution(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: QueuedPrompt,
    execution: types.ExecutionMemory,
    summary: *TurnSummaryAccumulator,
    assistant_text: []const u8,
    outcome: types.TurnPresentationOutcome,
    disposition: ?types.ProviderCompletionDisposition,
    finish_trace: *PromptFinishTrace,
    trace_outcome: []const u8,
    replay: ?types.ProviderReplay,
    presentation_text: ?[]const u8,
    assistant_created_at_ms: ?i64,
) !void {
    var projection_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer mem_utils.deinit_arena(projection_arena);
    const context_execution = try finalization.finishedExecution(projection_arena.allocator(), execution);
    const completed_summary = summary.finish();
    var turn: HistoryTurn = .{ .assistant = .{
        .user = job.borrowedUserTurn(),
        .assistant = @constCast(assistant_text),
        .assistant_created_at_ms = assistant_created_at_ms,
        .provider_replay = replay,
        .execution = context_execution,
    } };
    types.setHistoryTurnSummary(&turn, completed_summary);
    const finished = try types.dupeFinishedPrompt(
        std.heap.c_allocator,
        .{
            .turn = finalization.presentationTurn(turn, execution),
            .summary = completed_summary,
            .presentation_text = presentation_text,
        },
    );

    var propagation_error: ?anyerror = null;
    deps.propagate_history_turn(deps.ctx, turn) catch |err| {
        propagation_error = err;
    };
    try finalization.finish(outcome, disposition, finished);
    finish_trace.finish(trace_outcome);
    if (propagation_error) |err| return err;
}

pub fn finishExecutionOnlyFailureIfNeeded(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    arena: Allocator,
    job: QueuedPrompt,
    current_turn_messages: []const ChatMessage,
    summary: *TurnSummaryAccumulator,
    finish_trace: *PromptFinishTrace,
    terminal_materializing: *bool,
    trace_outcome: []const u8,
) !bool {
    const execution = try execution_memory.buildExecutionMemory(
        arena,
        current_turn_messages,
    );
    if (execution.isEmpty() and finalization.provider_error == null and (finalization.agent == null or finalization.agent.?.cot_reviews.items.len == 0)) return false;

    terminal_materializing.* = true;
    try finishAssistantTerminalWithExecution(
        deps,
        finalization,
        job,
        execution,
        summary,
        "",
        .failed,
        null,
        finish_trace,
        trace_outcome,
        null,
        null,
        null,
    );
    return true;
}

pub fn finalizeRetainedCandidateFailure(
    deps: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    arena: Allocator,
    job: QueuedPrompt,
    current_turn_messages: []const ChatMessage,
    summary: *TurnSummaryAccumulator,
    finish_trace: *PromptFinishTrace,
    retained_candidate: ?[]const u8,
    latest_partial: ?[]const u8,
    terminal_materializing: *bool,
) !void {
    terminal_materializing.* = true;
    const assistant_text = try stopTerminalText(
        arena,
        retained_candidate,
        latest_partial,
    );
    const execution = try execution_memory.buildExecutionMemory(
        arena,
        current_turn_messages,
    );
    try finishAssistantTerminalWithExecution(
        deps,
        finalization,
        job,
        execution,
        summary,
        assistant_text.history,
        .failed,
        null,
        finish_trace,
        "error",
        null,
        assistant_text.presentation,
        null,
    );
}
