//! Agent-loop phases. State is borrowed from the enclosing turn/step/batch.
//! Cleanup stays with its original owner; Flow carries only cross-phase jumps.
const state_module = @import("prompt_loop_state.zig");
const workspace_files = @import("../../workspace/workspace_files.zig");

pub fn Phases(comptime Support: type) type {
    return struct {
        const State = state_module.State(Support);
        const Flow = state_module.Flow;
        const ToolCall = Support.ToolCall;
        const ToolExecutionResult = Support.ToolExecutionResult;
        const activeCredentialLease = Support.activeCredentialLease;
        const buildReviewTurnContext = Support.buildReviewTurnContext;
        const buildToolExecutionRootUserContext = Support.buildToolExecutionRootUserContext;
        const command_admission = Support.command_admission;
        const otel = Support.otel;
        const finishPendingParallelCancelled = Support.finishPendingParallelCancelled;
        const host_target = Support.host_target;
        const mem_utils = Support.mem_utils;
        const permissionDeniedModelOutput = Support.permissionDeniedModelOutput;
        const prepareSkillCall = Support.prepareSkillCall;
        const preparedCandidateClassificationComplete = Support.preparedCandidateClassificationComplete;
        const preparedTerminalModelOutput = Support.preparedTerminalModelOutput;
        const releaseParallelSkillPreparations = Support.releaseParallelSkillPreparations;
        const reviewFeedbackMemory = Support.reviewFeedbackMemory;
        const runtime_interruption = Support.runtime_interruption;
        const runtime_parallel_execution = Support.runtime_parallel_execution;
        const runtime_telemetry = Support.runtime_telemetry;
        const runtime_tool_admission = Support.runtime_tool_admission;
        const runtime_tool_batch = Support.runtime_tool_batch;
        const runtime_tool_presentation = Support.runtime_tool_presentation;
        const skillPreparationFailure = Support.skillPreparationFailure;
        const skill_contract = Support.skill_contract;
        const std = Support.std;
        const tool_dispatch = Support.tool_dispatch;

        pub fn run_parallel(t: *State.Turn, s: *State.Step, b: *State.Batch, c: *State.Call) anyerror!Flow {
            var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer mem_utils.deinit_arena(arena_state);
            const scratch = arena_state.allocator();
            const parallel_calls = b.effective_tool_calls[c.tool_call_index .. c.tool_call_index + c.parallel_len];
            const parallel_prepared = b.prepared_tool_calls[c.tool_call_index .. c.tool_call_index + c.parallel_len];
            const parallel_skill_preparations = try scratch.alloc(?skill_contract.CallPreparation, parallel_calls.len);
            @memset(parallel_skill_preparations, null);
            defer releaseParallelSkillPreparations(scratch, parallel_calls, parallel_skill_preparations);
            const precomputed_results = try scratch.alloc(?ToolExecutionResult, parallel_calls.len);
            @memset(precomputed_results, null);
            const parallel_status_started = try scratch.alloc(bool, parallel_calls.len);
            @memset(parallel_status_started, false);
            const parallel_status_terminalized = try scratch.alloc(bool, parallel_calls.len);
            @memset(parallel_status_terminalized, false);
            var parallel_review_root_context: ?[]const u8 = null;
            for (parallel_prepared, 0..) |parallel_prepared_call, group_index| {
                const parallel_call = parallel_prepared_call.call();
                t.last_tool_call_name = parallel_call.name;
                t.last_tool_call_id = parallel_call.id;
                otel.event(.info, "tool", "tool_call", s.step_ctx, "call_id={s} name={s}", .{ parallel_call.id, parallel_call.name });
                switch (parallel_prepared_call) {
                    .blocked => |blocked| {
                        precomputed_results[group_index] = .{
                            .status = .failure,
                            .model_output = blocked.model_output.?,
                        };
                        continue;
                    },
                    .provider_executed => unreachable,
                    .ready => {},
                }
                if (t.config.cancel_flag.load(.seq_cst)) {
                    runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                    try finishPendingParallelCancelled(
                        t.deps,
                        &s.stream_ctx.provisional_statuses,
                        s.stream_ctx.alloc,
                        t.arena,
                        t.config,
                        t.turn_id,
                        parallel_calls,
                        precomputed_results,
                        parallel_status_started,
                        parallel_status_terminalized,
                        s.advertised_dynamic_tool_names,
                    );
                    try runtime_tool_batch.drainPendingUserSuffix(t.arena, &b.step_batch, &t.within_turn_suffix);
                    try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, s.partial_assistant, parallel_call, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                    t.finish_trace.finish("interrupted");
                    return .done;
                }
                if (b.preparation_batch.preparations[c.tool_call_index + group_index]) |preparation| {
                    switch (preparation) {
                        .candidate => |candidate| {
                            if (preparedCandidateClassificationComplete(candidate)) {
                                continue;
                            }
                        },
                        .terminal => |terminal| {
                            const model_output = try preparedTerminalModelOutput(
                                scratch,
                                parallel_call,
                                terminal,
                            );
                            precomputed_results[group_index] = .{
                                .status = switch (terminal.status) {
                                    .success => .success,
                                    .failure => .failure,
                                },
                                .model_output = model_output,
                            };
                            continue;
                        },
                    }
                }
                if (try runtime_tool_admission.registeredToolValidationFailure(t.deps, scratch, parallel_call)) |failure| {
                    precomputed_results[group_index] = failure;
                    continue;
                }
                if (try runtime_tool_admission.toolAvailabilityFailure(t.deps, scratch, parallel_call)) |failure| {
                    precomputed_results[group_index] = failure;
                    continue;
                }
            }

            var executable_calls: std.ArrayList(ToolCall) = .empty;
            defer mem_utils.deinitList(scratch, &executable_calls);
            var executable_classification_complete: std.ArrayList(bool) = .empty;
            defer mem_utils.deinitList(scratch, &executable_classification_complete);
            for (parallel_calls, precomputed_results, 0..) |unbound_call, precomputed, group_index| {
                if (precomputed != null) continue;
                var parallel_call = unbound_call;
                if (t.config.cancel_flag.load(.seq_cst)) {
                    runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                    try finishPendingParallelCancelled(
                        t.deps,
                        &s.stream_ctx.provisional_statuses,
                        s.stream_ctx.alloc,
                        t.arena,
                        t.config,
                        t.turn_id,
                        parallel_calls,
                        precomputed_results,
                        parallel_status_started,
                        parallel_status_terminalized,
                        s.advertised_dynamic_tool_names,
                    );
                    try runtime_tool_batch.drainPendingUserSuffix(t.arena, &b.step_batch, &t.within_turn_suffix);
                    try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, s.partial_assistant, parallel_call, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                    t.finish_trace.finish("interrupted");
                    return .done;
                }
                parallel_skill_preparations[group_index] = prepareSkillCall(t.deps, scratch, parallel_call, if (t.skills.catalog) |catalog| &catalog.locations else null, t.skills.banned_names) catch |err| {
                    if (err != error.Cancelled or !t.config.cancel_flag.load(.seq_cst)) return err;
                    runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                    try finishPendingParallelCancelled(
                        t.deps,
                        &s.stream_ctx.provisional_statuses,
                        s.stream_ctx.alloc,
                        t.arena,
                        t.config,
                        t.turn_id,
                        parallel_calls,
                        precomputed_results,
                        parallel_status_started,
                        parallel_status_terminalized,
                        s.advertised_dynamic_tool_names,
                    );
                    try runtime_tool_batch.drainPendingUserSuffix(t.arena, &b.step_batch, &t.within_turn_suffix);
                    try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, s.partial_assistant, parallel_call, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                    t.finish_trace.finish("interrupted");
                    return .done;
                };
                if (parallel_skill_preparations[group_index]) |*prepared| switch (prepared.*) {
                    .selected => |*skill| {
                        parallel_call.resolved_skill = skill;
                        parallel_calls[group_index].resolved_skill = skill;
                    },
                    .failure => |output| {
                        precomputed_results[group_index] = try skillPreparationFailure(scratch, output);
                        continue;
                    },
                };
                if (!runtime_tool_admission.deferVisibleLifecycleUntilAfterPermission(parallel_call.name)) {
                    parallel_status_started[group_index] = try runtime_tool_presentation.startToolVisibleLifecycle(t.deps, scratch, s.step_ctx, s.stream_ctx.provisional_statuses.presentation_group_id, parallel_call, null, s.advertised_dynamic_tool_names);
                }

                const parallel_preserved_review_hold = if (c.root_action_permission_mode == .auto)
                    t.turn_review_cache.cached(parallel_call)
                else
                    null;
                const parallel_review_attempt_available = c.root_action_permission_mode != .auto or
                    t.turn_review_cache.reviewAttemptAvailable(parallel_call);
                if (parallel_review_root_context == null) {
                    parallel_review_root_context = try buildToolExecutionRootUserContext(scratch, t.root_user_intent_context, t.within_turn_suffix.items, &.{});
                }
                const parallel_review_context = buildReviewTurnContext(
                    t.config,
                    s.successful_gateway_model,
                    parallel_review_root_context.?,
                    t.within_turn_suffix.items,
                    b.pending_assistant,
                    activeCredentialLease(t.active_api_key, t.job),
                    parallel_call.id,
                    parallel_review_attempt_available,
                    s.step_ctx,
                );
                if (parallel_preserved_review_hold) |outcome| {
                    var permission_span = otel.startSpan("reirin.permission", s.step_ctx, .internal);
                    defer permission_span.end();
                    permission_span.attr("reirin.permission.tool", parallel_call.name);
                    permission_span.attr("reirin.permission.mode", c.root_action_permission_mode.id());
                    permission_span.attr("reirin.permission.decision", "hold");
                    permission_span.attr("reirin.permission.source", "review");
                    permission_span.content("reirin.permission.action", parallel_call.arguments_json);
                    if (outcome.denial_reason) |reason| permission_span.attr("reirin.permission.review_outcome", switch (reason) {
                        .review_caution => "caution",
                        .review_evidence_incomplete => "incomplete",
                        else => "unavailable",
                    });
                    otel.count("reirin.permission.decisions", permission_span.context(), 1, .{ .decision = "hold", .source = "review" });
                    otel.event(
                        .info,
                        "permission",
                        "turn_permission_denial_preserved",
                        s.step_ctx,
                        "call_id={s} tool_name={s}",
                        .{ parallel_call.id, parallel_call.name },
                    );
                }
                const maybe_parallel_permission: ?command_admission.PermissionOutcome = if (parallel_preserved_review_hold) |outcome|
                    outcome
                else
                    runtime_tool_admission.requestToolPermissionTraced(t.deps, scratch, parallel_call, parallel_review_context, c.root_action_permission_mode, t.local_grants.items, null, null, s.advertised_dynamic_tool_names, s.advertised_dynamic_tools, t.config.workspace_root, s.step_ctx) catch |err| blk: {
                        if (err != error.Cancelled or !t.config.cancel_flag.load(.seq_cst)) return err;
                        break :blk null;
                    };
                if (maybe_parallel_permission == null or t.config.cancel_flag.load(.seq_cst)) {
                    runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                    try finishPendingParallelCancelled(
                        t.deps,
                        &s.stream_ctx.provisional_statuses,
                        s.stream_ctx.alloc,
                        t.arena,
                        t.config,
                        t.turn_id,
                        parallel_calls,
                        precomputed_results,
                        parallel_status_started,
                        parallel_status_terminalized,
                        s.advertised_dynamic_tool_names,
                    );
                    try runtime_tool_batch.drainPendingUserSuffix(t.arena, &b.step_batch, &t.within_turn_suffix);
                    try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, s.partial_assistant, parallel_call, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                    t.finish_trace.finish("interrupted");
                    return .done;
                }
                const permission_outcome = maybe_parallel_permission.?;
                if (permission_outcome.tool_failure) |failure_output| {
                    const failure: ToolExecutionResult = .{
                        .status = .failure,
                        .model_output = failure_output,
                        .status_detail = "preflight failed",
                        .failure_kind = .preflight,
                    };
                    precomputed_results[group_index] = failure;
                    continue;
                }
                const decision = permission_outcome.decision;
                if (decision.isDenied()) {
                    const reason = permission_outcome.denial_reason orelse
                        decision.denialReason() orelse .user_denied;
                    try t.turn_review_cache.remember(
                        t.arena,
                        parallel_call,
                        permission_outcome,
                    );
                    const denied_output = try permissionDeniedModelOutput(
                        scratch,
                        parallel_call.name,
                        reason,
                        permission_outcome,
                    );
                    parallel_status_terminalized[group_index] = try s.stream_ctx.provisional_statuses.finishDeniedCall(
                        t.deps,
                        s.stream_ctx.alloc,
                        t.arena,
                        t.turn_id,
                        parallel_call,
                        parallel_status_started[group_index],
                        null,
                        runtime_tool_admission.permissionDeniedStatusLabel(reason),
                        s.advertised_dynamic_tool_names,
                    );
                    tool_dispatch.traceDeniedWebSearch(s.step_ctx, parallel_call, reason);
                    otel.event(.info, "tool", "execution_result", s.step_ctx, "call_id={s} name={s} result_kind=permission_denied reason={s} model_output_bytes={d}", .{ parallel_call.id, parallel_call.name, @tagName(reason), denied_output.len });
                    precomputed_results[group_index] = .{
                        .status = .failure,
                        .model_output = denied_output,
                        .tool_result_memory = reviewFeedbackMemory(reason, denied_output),
                    };
                    continue;
                }

                if (decision == .always) {
                    const target_path = try t.deps.permission_target_for_call(t.deps.ctx, scratch, parallel_call, s.advertised_dynamic_tool_names);
                    try runtime_tool_admission.applyInitialSessionGrants(t.deps, t.arena, &t.local_grants, t.config.workspace_root, parallel_call, target_path);
                }

                if (!parallel_status_started[group_index]) {
                    parallel_status_started[group_index] = try runtime_tool_presentation.startToolVisibleLifecycle(t.deps, scratch, s.step_ctx, s.stream_ctx.provisional_statuses.presentation_group_id, parallel_call, null, s.advertised_dynamic_tool_names);
                }
                const parallel_authority = permission_outcome.execution_authority orelse
                    return error.MissingToolExecutionAuthority;
                if (parallel_authority != .ordinary) {
                    return error.UnexpectedCommandExecutionAuthority;
                }
                try executable_calls.append(scratch, parallel_call);
                const classification_complete = if (b.preparation_batch.preparations[c.tool_call_index + group_index]) |preparation|
                    switch (preparation) {
                        .candidate => |candidate| preparedCandidateClassificationComplete(candidate),
                        .terminal => false,
                    }
                else
                    false;
                try executable_classification_complete.append(
                    scratch,
                    classification_complete,
                );
            }

            var parallel_run: ?runtime_parallel_execution.ParallelRunResult = null;
            if (executable_calls.items.len > 0) {
                if (t.config.cancel_flag.load(.seq_cst)) {
                    runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                    try finishPendingParallelCancelled(
                        t.deps,
                        &s.stream_ctx.provisional_statuses,
                        s.stream_ctx.alloc,
                        t.arena,
                        t.config,
                        t.turn_id,
                        parallel_calls,
                        precomputed_results,
                        parallel_status_started,
                        parallel_status_terminalized,
                        s.advertised_dynamic_tool_names,
                    );
                    try runtime_tool_batch.drainPendingUserSuffix(t.arena, &b.step_batch, &t.within_turn_suffix);
                    try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, s.partial_assistant, executable_calls.items[0], t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                    t.finish_trace.finish("interrupted");
                    return .done;
                }
                for (executable_calls.items) |executable_call| {
                    otel.event(
                        .debug,
                        "tool",
                        "before_tool_execution",
                        s.step_ctx,
                        "call_id={s} name={s}",
                        .{ executable_call.id, executable_call.name },
                    );
                    otel.event(
                        .info,
                        "tool",
                        "execution_start",
                        s.step_ctx,
                        "call_id={s} name={s}",
                        .{ executable_call.id, executable_call.name },
                    );
                    if (t.deps.tool_activity_recorder) |recorder| {
                        recorder.record(
                            executable_call.id,
                            executable_call.name,
                            .started,
                        ) catch |err| {
                            otel.event(
                                .err,
                                "subagent",
                                "tool_activity_projection_lag",
                                s.step_ctx,
                                "call_id={s} tool_name={s} phase=started outcome={s}",
                                .{
                                    executable_call.id,
                                    executable_call.name,
                                    @errorName(err),
                                },
                            );
                        };
                    }
                }
                otel.event(
                    .info,
                    "tool",
                    "parallel_tool_group_start",
                    s.step_ctx,
                    "kind={s} count={d}",
                    .{ @tagName(c.parallel_group.kind), executable_calls.items.len },
                );
                const parallel_execution_root_user_context = try buildToolExecutionRootUserContext(
                    scratch,
                    t.root_user_intent_context,
                    t.within_turn_suffix.items,
                    b.step_batch.pending_user_suffix.items,
                );
                s.finishToolPreparation();
                var parallel_exec_ctx = runtime_parallel_execution.ParallelHookExecContext{
                    .telemetry_ctx = s.step_ctx,
                    .skill_locations = if (t.skills.catalog) |catalog| &catalog.locations else null,
                    .banned_skill_names = t.skills.banned_names,
                    .hooks = t.deps,
                    .turn_capture = if (t.config.orchestration) t.deps.turn_capture else null,
                    .turn_id = t.turn_id,
                    .step_id = s.step_ctx.step_id,
                    .root_user_intent_context = parallel_execution_root_user_context,
                    .current_turn_messages = t.within_turn_suffix.items,
                    .session_grants = t.local_grants.items,
                    .permission_mode = c.root_action_permission_mode,
                    .advertised_dynamic_tool_names = s.advertised_dynamic_tool_names,
                    .max_tool_result_bytes = t.config.max_tool_result_bytes,
                    .classification_complete = executable_classification_complete.items,
                    .speculation = s.stream_ctx.speculation,
                    .mutation_epoch = t.mutation_epoch,
                    .ask_model_turn = &t.ask_model_turn,
                    .turn_deadline_ms = t.config.turn_deadline_ms,
                    .native_vision = t.request_capabilities.image_input_support == .native,
                };
                if (comptime host_target.is_wasm) {
                    parallel_run = try runtime_parallel_execution.runSequentialCalls(scratch, executable_calls.items, .{
                        .telemetry_ctx = s.step_ctx,
                        .exec_ctx = &parallel_exec_ctx,
                        .execute = runtime_parallel_execution.parallelHookExecute,
                        .format_ctx = &parallel_exec_ctx,
                        .format_error = runtime_parallel_execution.parallelHookFormatError,
                        .cancel_flag = t.config.cancel_flag,
                    });
                } else {
                    var discovery_memo = workspace_files.DiscoveryMemo.init(std.heap.c_allocator);
                    defer {
                        parallel_exec_ctx.workspace_discovery_memo = null;
                        discovery_memo.deinit();
                    }
                    parallel_exec_ctx.workspace_discovery_memo = &discovery_memo;
                    parallel_run = try runtime_parallel_execution.runParallelCalls(scratch, executable_calls.items, .{
                        .telemetry_ctx = s.step_ctx,
                        .exec_ctx = &parallel_exec_ctx,
                        .execute = runtime_parallel_execution.parallelHookExecute,
                        .format_ctx = &parallel_exec_ctx,
                        .format_error = runtime_parallel_execution.parallelHookFormatError,
                        .cancel_flag = t.config.cancel_flag,
                    });
                }
            }
            defer if (parallel_run) |*run| run.deinit(scratch);

            const admitted_parallel_calls = parallel_calls;
            const admitted_precomputed_results = precomputed_results;
            const admitted_status_started = parallel_status_started;
            for (
                admitted_parallel_calls,
                admitted_precomputed_results,
            ) |parallel_call, precomputed| {
                const execution = precomputed orelse continue;
                if (parallel_call.argument_integrity != .valid) continue;
                // Results that failed the tool's own preflight/content
                // checks are tool failures, not permission rejections.
                switch (execution.failure_kind) {
                    .preflight, .apply => try runtime_tool_admission.recordFailedToolCall(
                        t.deps,
                        t.arena,
                        parallel_call,
                        execution.model_output,
                        null,
                    ),
                    .none, .denied => try runtime_tool_admission.recordRejectedToolCall(
                        t.deps,
                        t.arena,
                        parallel_call,
                        execution.model_output,
                        null,
                    ),
                }
            }
            const cancelled_call = try runtime_tool_batch.assembleParallelToolResults(
                t.arena,
                t.deps,
                t.config,
                &t.within_turn_suffix,
                &t.completed_tool_names,
                &b.step_batch,
                &s.stream_ctx.provisional_statuses,
                s.stream_ctx.alloc,
                admitted_parallel_calls,
                admitted_precomputed_results,
                if (parallel_run) |run| run.attempts else &.{},
                admitted_status_started,
                parallel_status_terminalized,
                t.turn_id,
                s.advertised_dynamic_tool_names,
                s.step_ctx,
            );
            otel.event(
                .info,
                "tool",
                "parallel_tool_group_finish",
                s.step_ctx,
                "kind={s} count={d}",
                .{
                    @tagName(c.parallel_group.kind),
                    if (parallel_run) |run| run.attempts.len else 0,
                },
            );
            if (t.config.cancel_flag.load(.seq_cst)) {
                runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                try runtime_tool_batch.drainPendingUserSuffix(t.arena, &b.step_batch, &t.within_turn_suffix);
                try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, s.partial_assistant, cancelled_call, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                t.finish_trace.finish("interrupted");
                return .done;
            }

            b.parallel_skip_until = c.tool_call_index + c.parallel_len;
            return .next_tool;
        }
    };
}
