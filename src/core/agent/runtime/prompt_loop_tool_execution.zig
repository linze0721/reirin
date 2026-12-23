//! Agent-loop phases. State is borrowed from the enclosing turn/step/batch.
//! Cleanup stays with its original owner; Flow carries only cross-phase jumps.
const std = @import("std");
const types = @import("../../shared/types.zig");
const result_store = @import("../../session/result_store.zig");
const state_module = @import("prompt_loop_state.zig");
const speculation_runtime = @import("speculation.zig");

pub fn Phases(comptime Support: type) type {
    return struct {
        const State = state_module.State(Support);
        const Flow = state_module.Flow;
        const PermissionGrant = Support.PermissionGrant;
        const ToolExecutionResult = Support.ToolExecutionResult;
        const activeCredentialLease = Support.activeCredentialLease;
        const agentShellWriteLeaseSessionId = Support.agentShellWriteLeaseSessionId;
        const appendAuthorizedLookAttemptIds = Support.appendAuthorizedLookAttemptIds;
        const appendPermissionFeedbackAfterToolResult = Support.appendPermissionFeedbackAfterToolResult;
        const command_result_mapping = Support.command_result_mapping;
        const otel = Support.otel;
        const finishCommonAssistantTerminal = Support.finishCommonAssistantTerminal;
        const finishPendingCancelledCalls = Support.finishPendingCancelledCalls;
        const hooks = Support.hooks;
        const mem_utils = Support.mem_utils;
        const preparedCandidateClassificationComplete = Support.preparedCandidateClassificationComplete;
        const runtime_execution_memory = Support.runtime_execution_memory;
        const runtime_finalization = Support.runtime_finalization;
        const runtime_gateway_step = Support.runtime_gateway_step;
        const runtime_interruption = Support.runtime_interruption;
        const runtime_parallel_execution = Support.runtime_parallel_execution;
        const runtime_telemetry = Support.runtime_telemetry;
        const runtime_tool_admission = Support.runtime_tool_admission;
        const runtime_tool_batch = Support.runtime_tool_batch;
        const runtime_tool_presentation = Support.runtime_tool_presentation;

        pub fn execute_action(t: *State.Turn, s: *State.Step, b: *State.Batch, c: *State.Call) anyerror!Flow {
            var execution_grants: []const PermissionGrant = if (c.live_authority) |resolved|
                resolved.authority.grants
            else
                t.local_grants.items;
            if (c.decision == .once and c.execution_authority == .file_mutation) {
                if (c.execution_authority.file_mutation.grant_offer) |offer| {
                    try c.one_time_execution_grants.appendSlice(
                        c.call_allocator,
                        execution_grants,
                    );
                    try runtime_tool_admission.appendFrozenFileMutationGrants(
                        c.call_allocator,
                        &c.one_time_execution_grants,
                        offer.grants,
                    );
                    if (c.one_time_execution_grants.items.len > execution_grants.len) {
                        execution_grants = c.one_time_execution_grants.items;
                    }
                }
            }

            if (t.config.cancel_flag.load(.seq_cst)) {
                runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                try s.stream_ctx.finish_code_action(.failed);
                _ = try s.stream_ctx.provisional_statuses.finishDeniedCall(
                    t.deps,
                    s.stream_ctx.alloc,
                    c.call_allocator,
                    t.turn_id,
                    c.execution_call,
                    c.status_started,
                    c.tool_display_target,
                    "Cancelled",
                    s.advertised_dynamic_tool_names,
                );
                try finishPendingCancelledCalls(
                    t.deps,
                    &s.stream_ctx.provisional_statuses,
                    s.stream_ctx.alloc,
                    t.arena,
                    t.config,
                    t.turn_id,
                    b.effective_tool_calls[c.tool_call_index + 1 ..],
                    s.advertised_dynamic_tool_names,
                );
                try runtime_tool_batch.drainPendingUserSuffix(t.arena, &b.step_batch, &t.within_turn_suffix);
                try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, s.partial_assistant, c.tool_call, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                t.finish_trace.finish("interrupted");
                return .done;
            }

            c.committed_file_tool_name = if (c.is_file_mutation)
                try runtime_tool_batch.reserveCommittedFileBookkeeping(t.arena, &t.within_turn_suffix, &t.completed_tool_names, c.tool_call.name)
            else
                null;

            // Track writes before execution; tool decoding owns argument validation.
            const terminal_write_lease_session_id = try agentShellWriteLeaseSessionId(
                c.call_allocator,
                t.deps.tool_registry,
                c.execution_call,
            );
            if (terminal_write_lease_session_id) |session_id| {
                try t.finalization.track_agent_terminal_lease(session_id);
            }

            otel.event(.debug, "tool", "before_tool_execution", s.step_ctx, "call_id={s} name={s}", .{ c.tool_call.id, c.tool_call.name });
            otel.event(.info, "tool", "execution_start", s.step_ctx, "call_id={s} name={s}", .{ c.tool_call.id, c.tool_call.name });
            if (t.deps.tool_activity_recorder) |recorder| {
                recorder.record(c.tool_call.id, c.tool_call.name, .started) catch |err| {
                    otel.event(
                        .err,
                        "subagent",
                        "tool_activity_projection_lag",
                        s.step_ctx,
                        "call_id={s} tool_name={s} phase=started outcome={s}",
                        .{ c.tool_call.id, c.tool_call.name, @errorName(err) },
                    );
                };
            }
            c.execution_lifecycle_id = types.ToolLifecycleId{ .turn_id = t.turn_id, .call_id = c.execution_call.id };
            c.execution_is_command = runtime_tool_presentation.activityKindForCall(c.call_allocator, t.deps.tool_registry, c.tool_call) == .command;
            c.execution_error = null;
            s.finishToolPreparation();
            const mcp_binding = for (s.advertised_dynamic_tools) |tool| {
                if (std.mem.eql(u8, tool.name, c.execution_call.name)) break tool.mcp_binding;
            } else null;
            if (!runtime_parallel_execution.isReadOnlyCall(t.deps.tool_registry, c.execution_call) and
                (mcp_binding == null or !mcp_binding.?.speculation_eligible))
            {
                t.mutation_epoch +%= 1;
            }
            const speculation: @import("tool_contracts.zig").SpeculationLookup = if (s.stream_ctx.speculation) |state|
                state.lookup(c.call_allocator, c.execution_call, mcp_binding, t.mutation_epoch)
            else
                .{};
            c.execution = speculation_runtime.dispatch(t.deps, .{
                .speculation = speculation,
                .ask_model_turn = &t.ask_model_turn,
                .turn_deadline_ms = t.config.turn_deadline_ms,
                .native_vision = t.request_capabilities.image_input_support == .native,
                .telemetry_ctx = s.step_ctx,
                .skill_locations = if (t.skills.catalog) |catalog| &catalog.locations else null,
                .banned_skill_names = t.skills.banned_names,
                .turn_capture = if (t.config.orchestration) t.deps.turn_capture else null,
                .call_allocator = c.call_allocator,
                .result_allocator = c.result_allocator,
                .call = c.execution_call,
                .authority = c.execution_authority,
                .credential = activeCredentialLease(t.active_api_key, t.job),
                .permission_mode = c.action_permission_mode,
                .permission_review_turn = c.review_context,
                .root_user_intent_context = c.tool_execution_root_user_context,
                .root_user_messages = &.{},
                .root_user_evidence_complete = true,
                .authorized_image_catalog = t.job.authorized_image_catalog,
                .current_turn_messages = t.within_turn_suffix.items,
                .session_grants = execution_grants,
                .live_authority = if (c.live_authority) |resolved| resolved.authority else null,
                .advertised_dynamic_tool_names = s.advertised_dynamic_tool_names,
                .max_tool_result_bytes = t.config.max_tool_result_bytes,
                .expected_mcp_runtime_generation = c.expected_mcp_runtime_generation,
                .expected_mcp_binding = mcp_binding,
                .classification_complete = if (b.preparation_batch.preparations[c.tool_call_index]) |preparation|
                    switch (preparation) {
                        .candidate => |candidate| preparedCandidateClassificationComplete(candidate),
                        .terminal => false,
                    }
                else
                    false,
                .lifecycle_id = c.execution_lifecycle_id,
                .step_id = s.step_ctx.step_id,
            }) catch |err| blk: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                if (err == error.Cancelled and t.config.cancel_flag.load(.seq_cst)) {
                    break :blk ToolExecutionResult{
                        .status = .failure,
                        .cancelled = true,
                        .model_output = "command cancelled\n",
                    };
                }
                c.execution_error = err;
                break :blk ToolExecutionResult{ .status = .failure, .model_output = try t.deps.format_tool_execution_error(t.deps.ctx, c.result_allocator, c.tool_call.name, err) };
            };
            if (c.execution_call.native) |native| {
                if (native.kind == .openai_computer and c.execution.finish_turn) {
                    b.stop_after_native_results = true;
                    c.execution.finish_turn = false;
                }
            }
            c.result_commit_pending = c.execution.result_commit != null;
            defer if (c.result_commit_pending) {
                c.execution.result_commit.?.cancel();
            };

            if (c.execution.cancelled and t.config.cancel_flag.load(.seq_cst)) {
                switch (try finish_cancelled_execution(t, s, b, c)) {
                    .proceed => {},
                    else => |flow| return flow,
                }
            }

            if (c.execution.status == .success) {
                if (terminal_write_lease_session_id) |session_id| {
                    t.finalization.remove_agent_terminal_lease(session_id);
                }
            }

            if (t.deps.tool_activity_recorder) |recorder| {
                recorder.record(
                    c.tool_call.id,
                    c.tool_call.name,
                    if (c.execution.status == .success) .succeeded else .failed,
                ) catch |err| {
                    otel.event(
                        .err,
                        "subagent",
                        "tool_activity_projection_lag",
                        s.step_ctx,
                        "call_id={s} tool_name={s} phase={s} outcome={s}",
                        .{
                            c.tool_call.id,
                            c.tool_call.name,
                            if (c.execution.status == .success) "succeeded" else "failed",
                            @errorName(err),
                        },
                    );
                };
            }

            if (c.execution.committed_file_handoff != null) {
                switch (try settle_committed_file(t, s, b, c)) {
                    .proceed => {},
                    else => |flow| return flow,
                }
            }
            switch (try settle_output(t, s, b, c)) {
                .proceed => {},
                else => |flow| return flow,
            }
            return .proceed;
        }

        pub noinline fn finish_cancelled_execution(t: *State.Turn, s: *State.Step, b: *State.Batch, c: *State.Call) anyerror!Flow {
            runtime_telemetry.traceCancelObserved(s.step_ctx, true);
            try s.stream_ctx.finish_code_action(.failed);
            if (c.execution.result_commit) |commit| {
                try commit.commit();
                c.result_commit_pending = false;
            }
            var replay_handed_off = c.execution.command_replay_capture == null;
            defer if (!replay_handed_off) {
                c.execution.command_replay_capture.?.discard(c.result_allocator);
            };
            const cancelled_command = if (c.execution_is_command and
                (t.config.session_child_capability != null or
                    t.config.ephemeral_command_replay != null))
                try runtime_execution_memory.retainCancelledCommandReplay(
                    c.result_allocator,
                    c.execution.tool_result_memory,
                    c.execution.command_replay_capture,
                )
            else
                null;
            _ = try s.stream_ctx.provisional_statuses.finishCancelledCall(
                t.deps,
                s.stream_ctx.alloc,
                c.call_allocator,
                t.turn_id,
                c.execution_call,
                c.status_started,
                c.tool_display_target,
                c.execution,
                s.advertised_dynamic_tool_names,
            );
            try finishPendingCancelledCalls(
                t.deps,
                &s.stream_ctx.provisional_statuses,
                s.stream_ctx.alloc,
                t.arena,
                t.config,
                t.turn_id,
                b.effective_tool_calls[c.tool_call_index + 1 ..],
                s.advertised_dynamic_tool_names,
            );
            if (c.execution_is_command) {
                try t.deps.push_command_output_complete(t.deps.ctx, c.execution_lifecycle_id);
            }
            try runtime_tool_batch.drainPendingUserSuffix(t.arena, &b.step_batch, &t.within_turn_suffix);
            const persist_error = if (c.execution_is_command)
                runtime_interruption.persistInterruptedCommandTurnOnce(
                    t.deps,
                    t.finalization,
                    t.job,
                    s.partial_assistant,
                    c.tool_call,
                    t.completed_tool_names.items,
                    &t.interrupted_persisted,
                    s.step_ctx,
                    t.within_turn_suffix.items,
                    t.stop_state.retained_candidate,
                    &t.stop_state.terminal_materializing,
                    cancelled_command,
                )
            else
                runtime_interruption.persistInterruptedTurnOnce(
                    t.deps,
                    t.finalization,
                    t.job,
                    s.partial_assistant,
                    c.tool_call,
                    t.completed_tool_names.items,
                    &t.interrupted_persisted,
                    s.step_ctx,
                    t.within_turn_suffix.items,
                    t.stop_state.retained_candidate,
                    &t.stop_state.terminal_materializing,
                );
            persist_error catch |err| {
                replay_handed_off = t.interrupted_persisted;
                return err;
            };
            replay_handed_off = true;
            t.finish_trace.finish("interrupted");
            return .done;
        }

        pub noinline fn settle_committed_file(t: *State.Turn, s: *State.Step, b: *State.Batch, c: *State.Call) anyerror!Flow {
            var prepared = try runtime_execution_memory.prepareToolModelOutput(
                c.result_allocator,
                t.config,
                c.tool_call,
                c.execution.model_output,
            );
            runtime_execution_memory.applyToolResultMemory(
                &prepared.memory,
                c.execution.tool_result_memory,
            );
            prepared = try runtime_execution_memory.dupePreparedResult(t.arena, prepared);
            const committed_output = if (t.config.turn_deadline_ms != null and
                t.config.tool_call_mode != .code and
                c.tool_call.code_origin == null and
                c.tool_call_index + 1 == b.effective_tool_calls.len)
                try appendTurnDeadlineRemaining(t.arena, prepared.model_output, t.config.turn_deadline_ms.?)
            else
                prepared.model_output;
            try runtime_tool_batch.processCommittedFileResult(
                t.deps,
                c.call_allocator,
                t.arena,
                &t.within_turn_suffix,
                &t.completed_tool_names,
                &b.step_batch,
                c.tool_call,
                c.execution_call,
                c.execution,
                committed_output,
                prepared.memory,
                c.committed_file_tool_name.?,
                c.status_started,
                c.file_display_path,
                c.is_file_mutation,
                t.turn_id,
                s.advertised_dynamic_tool_names,
                s.step_ctx,
            );
            if (c.permission_outcome.feedback) |feedback| {
                try appendPermissionFeedbackAfterToolResult(
                    t.deps,
                    t.arena,
                    &b.step_batch,
                    c.tool_call.id,
                    &.{feedback},
                );
            }
            return .next_tool;
        }

        pub fn settle_output(t: *State.Turn, s: *State.Step, b: *State.Batch, c: *State.Call) anyerror!Flow {
            if (c.execution.tool_result_memory_prepared or
                c.execution.deferred_tool_completion != null)
            {
                return error.InvalidPreparedToolExecutionResult;
            }
            if (s.successful_vision_route == .text_only) {
                _ = try appendAuthorizedLookAttemptIds(
                    t.arena,
                    &b.settled_look_ids,
                    c.tool_call,
                    t.job.authorized_image_catalog,
                );
            }

            runtime_parallel_execution.reportInnerToolUsage(t.deps, c.tool_call.name, c.execution);
            if (c.execution.diff_entry) |payload| {
                try t.deps.push_diff_block(t.deps.ctx, payload);
            }
            var replay_handed_off = c.execution.command_replay_capture == null;
            defer if (!replay_handed_off) {
                c.execution.command_replay_capture.?.discard(c.result_allocator);
            };
            var prepared = try runtime_execution_memory.prepareToolExecutionOutput(
                c.result_allocator,
                t.config,
                c.tool_call,
                c.execution,
                c.execution.command_replay_capture,
            );
            runtime_execution_memory.applyToolResultMemory(
                &prepared.memory,
                c.execution.tool_result_memory,
            );
            try runtime_execution_memory.retainToolImages(c.result_allocator, t.config, c.tool_call, &prepared);
            runtime_execution_memory.finalizeCommandReplay(
                c.result_allocator,
                c.tool_call,
                &prepared,
                t.config.session_child_capability,
                c.execution.command_replay_capture,
            ) catch |err| switch (err) {
                error.CommandOutputCaptureFailed => {
                    const capture_failure = try command_result_mapping.Command.outputCaptureFailure(c.result_allocator);
                    c.execution.status = .failure;
                    c.execution.model_output = capture_failure.model_output;
                    prepared.model_output = capture_failure.model_output;
                    prepared.memory.command_output_replay = .unavailable;
                    if (c.execution.command_replay_capture) |capture| {
                        capture.discard(c.result_allocator);
                        c.execution.command_replay_capture = null;
                    }
                    replay_handed_off = true;
                },
                else => return err,
            };
            prepared = try runtime_execution_memory.dupePreparedResult(t.arena, prepared);
            const safe_tool_output = prepared.model_output;
            try runtime_tool_presentation.finishExecutedToolStatus(
                t.deps,
                c.call_allocator,
                t.turn_id,
                c.execution_call,
                c.status_started,
                c.tool_display_target,
                c.execution,
                safe_tool_output,
                prepared.memory,
                c.execution.diff_entry,
                s.advertised_dynamic_tool_names,
            );
            if (c.status_started) replay_handed_off = true;
            if (c.execution_is_command) {
                try t.deps.push_command_output_complete(t.deps.ctx, c.execution_lifecycle_id);
            }
            for (c.execution.context_notices) |notice| {
                try t.deps.pushContextNotice(notice);
            }
            for (c.execution.skill_discovery_notices) |notice| try t.deps.pushSkillDiscoveryNotice(notice, s.step_ctx);

            if (c.execution.finish_turn) {
                try appendSettledOutput(t, b, c, prepared);
                if (c.execution.result_commit) |commit| {
                    try commit.commit();
                    c.result_commit_pending = false;
                }
                replay_handed_off = true;
                if (c.permission_outcome.feedback) |feedback| {
                    try appendPermissionFeedbackAfterToolResult(
                        t.deps,
                        t.arena,
                        &b.step_batch,
                        c.tool_call.id,
                        &.{feedback},
                    );
                }
                try runtime_tool_batch.drainPendingUserSuffix(
                    t.arena,
                    &b.step_batch,
                    &t.within_turn_suffix,
                );
                var pushed_interactive_notice = false;
                if (c.execution.interactive_notice) |notice| {
                    if (t.deps.push_interactive_notice) |push_notice| {
                        try push_notice(t.deps.ctx, notice);
                        pushed_interactive_notice = true;
                    }
                }
                if (!pushed_interactive_notice) {
                    if (c.execution.system_notice) |notice| {
                        try t.deps.push_system_notice(t.deps.ctx, notice);
                    }
                }
                const assistant_text: runtime_finalization.TerminalText = .{ .history = "", .presentation = if (t.stop_state.retained_candidate != null)
                    try hooks.prompt.joinVisibleSegments(
                        t.arena,
                        t.stop_state.retained_candidate,
                        t.stop_state.latest_partial,
                    )
                else
                    null };
                t.stop_state.terminal_materializing = true;
                try s.stream_ctx.finish_code_action(.failed);
                try finishCommonAssistantTerminal(
                    t.deps,
                    t.finalization,
                    t.arena,
                    t.job,
                    t.within_turn_suffix.items,
                    &t.summary_accumulator,
                    assistant_text,
                    .completed,
                    null,
                    &t.finish_trace,
                    "tool",
                    null,
                );
                otel.event(.info, "tool", "after_tool_execution", s.step_ctx, "call_id={s} name={s} result_kind=finish_turn model_output_bytes={d}", .{ c.tool_call.id, c.tool_call.name, safe_tool_output.len });
                otel.event(.info, "tool", "execution_result", s.step_ctx, "call_id={s} name={s} result_kind=finish_turn model_output_bytes={d}", .{ c.tool_call.id, c.tool_call.name, safe_tool_output.len });
                return .done;
            }

            if (c.execution_error) |err| {
                otel.event(.err, "tool", "after_tool_execution", s.step_ctx, "call_id={s} name={s} result_kind={s} err={s} model_output_bytes={d}", .{ c.tool_call.id, c.tool_call.name, runtime_telemetry.toolExecutionResultKind(c.execution), @errorName(err), safe_tool_output.len });
                otel.event(.err, "tool", "execution_result", s.step_ctx, "call_id={s} name={s} result_kind={s} err={s} model_output_bytes={d}", .{ c.tool_call.id, c.tool_call.name, runtime_telemetry.toolExecutionResultKind(c.execution), @errorName(err), safe_tool_output.len });
            } else {
                otel.event(if (c.execution.status == .failure) .err else .info, "tool", "after_tool_execution", s.step_ctx, "call_id={s} name={s} result_kind={s} model_output_bytes={d}", .{ c.tool_call.id, c.tool_call.name, runtime_telemetry.toolExecutionResultKind(c.execution), safe_tool_output.len });
                otel.event(if (c.execution.status == .failure) .err else .info, "tool", "execution_result", s.step_ctx, "call_id={s} name={s} result_kind={s} model_output_bytes={d}", .{ c.tool_call.id, c.tool_call.name, runtime_telemetry.toolExecutionResultKind(c.execution), safe_tool_output.len });
            }
            try runtime_gateway_step.recordSelectedDynamicTools(c.result_allocator, t.arena, &t.selected_dynamic_tools, c.execution, t.agent);
            try appendSettledOutput(t, b, c, prepared);
            if (c.execution.result_commit) |commit| {
                try commit.commit();
                c.result_commit_pending = false;
            }
            replay_handed_off = true;
            if (c.execution.system_notice) |notice| {
                try t.within_turn_suffix.append(t.arena, .{
                    .role = .user,
                    .content = try mem_utils.dupe(t.arena, notice),
                });
            }
            if (c.execution.interactive_notice) |notice| {
                if (t.deps.push_interactive_notice) |push_notice| {
                    try push_notice(t.deps.ctx, notice);
                } else {
                    const body = try notice.body.render(t.arena, t.deps.locale);
                    defer t.arena.free(body);
                    try t.deps.push_system_notice(t.deps.ctx, body);
                }
            }
            if (c.permission_outcome.feedback) |feedback| {
                try appendPermissionFeedbackAfterToolResult(
                    t.deps,
                    t.arena,
                    &b.step_batch,
                    c.tool_call.id,
                    &.{feedback},
                );
            }
            return .proceed;
        }

        fn appendSettledOutput(t: *State.Turn, b: *State.Batch, c: *const State.Call, prepared: result_store.PreparedResult) !void {
            const output = if (t.config.turn_deadline_ms != null and
                t.config.tool_call_mode != .code and
                c.tool_call.code_origin == null and
                c.tool_call_index + 1 == b.effective_tool_calls.len)
                try appendTurnDeadlineRemaining(t.arena, prepared.model_output, t.config.turn_deadline_ms.?)
            else
                prepared.model_output;
            if (!c.execution.finish_turn) {
                return runtime_tool_batch.appendOrdinaryExecutedResult(
                    t.arena,
                    &t.within_turn_suffix,
                    &t.completed_tool_names,
                    &b.step_batch,
                    c.tool_call,
                    output,
                    prepared.memory,
                    c.execution,
                );
            }
            const status = try runtime_execution_memory.persistedStatusForCurrentReirinLocalResult(c.execution.status, prepared.model_output);
            try runtime_tool_batch.appendToolResultContent(
                t.arena,
                &t.within_turn_suffix,
                &t.completed_tool_names,
                &b.step_batch,
                c.tool_call,
                output,
                prepared.memory,
                .{
                    .increment_error = status == .failure,
                    .record_completion = c.execution.status == .success,
                    .status = status,
                },
            );
        }

        fn appendTurnDeadlineRemaining(alloc: @import("std").mem.Allocator, text: []const u8, turn_deadline_ms: i64) ![]const u8 {
            const remaining_ms: u64 = @intCast(@max(turn_deadline_ms - @import("../../shared/io.zig").awakeMillis(), 0));
            var buf: [24]u8 = undefined;
            const formatted = if (remaining_ms < 60_000)
                std.fmt.bufPrint(&buf, "{d}.{d}s", .{ remaining_ms / 1000, remaining_ms % 1000 / 100 }) catch unreachable
            else
                std.fmt.bufPrint(&buf, "{d}m {d}s", .{ remaining_ms / 60_000, remaining_ms % 60_000 / 1000 }) catch unreachable;
            const sep = if (text.len > 0 and !std.mem.endsWith(u8, text, "\n")) "\n" else "";
            return std.fmt.allocPrint(alloc, "{s}{s}[turn deadline: {s} remaining]\n", .{ text, sep, formatted });
        }
    };
}
