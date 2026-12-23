//! Agent-loop phases. State is borrowed from the enclosing turn/step/batch.
//! Cleanup stays with its original owner; Flow carries only cross-phase jumps.
const state_module = @import("prompt_loop_state.zig");

pub fn Phases(comptime Support: type) type {
    return struct {
        const State = state_module.State(Support);
        const Flow = state_module.Flow;
        const ToolExecutionResult = Support.ToolExecutionResult;
        const activeCredentialLease = Support.activeCredentialLease;
        const appendAuthorizedLookAttemptIds = Support.appendAuthorizedLookAttemptIds;
        const appendPermissionFeedbackAfterToolResult = Support.appendPermissionFeedbackAfterToolResult;
        const buildReviewTurnContext = Support.buildReviewTurnContext;
        const buildToolExecutionRootUserContext = Support.buildToolExecutionRootUserContext;
        const command_admission = Support.command_admission;
        const otel = Support.otel;
        const finishPendingCancelledCalls = Support.finishPendingCancelledCalls;
        const liveAuthorityUnavailable = Support.liveAuthorityUnavailable;
        const permissionDeniedModelOutput = Support.permissionDeniedModelOutput;
        const rejectPermissionForLiveAuthority = Support.rejectPermissionForLiveAuthority;
        const resolveLiveToolAuthority = Support.resolveLiveToolAuthority;
        const reviewFeedbackMemory = Support.reviewFeedbackMemory;
        const runtime_execution_memory = Support.runtime_execution_memory;
        const runtime_interruption = Support.runtime_interruption;
        const runtime_telemetry = Support.runtime_telemetry;
        const runtime_tool_admission = Support.runtime_tool_admission;
        const runtime_tool_batch = Support.runtime_tool_batch;
        const runtime_tool_presentation = Support.runtime_tool_presentation;
        const tool_dispatch = Support.tool_dispatch;
        const types = Support.types;

        pub fn request_permission(t: *State.Turn, s: *State.Step, b: *State.Batch, c: *State.Call) anyerror!Flow {
            c.execution_call = if (c.is_file_mutation)
                try types.dupeToolCall(c.call_allocator, c.tool_call)
            else
                c.tool_call;
            const review_attempt_available = c.action_permission_mode != .auto or
                t.turn_review_cache.reviewAttemptAvailable(c.execution_call);
            c.tool_execution_root_user_context = try buildToolExecutionRootUserContext(
                c.call_allocator,
                t.root_user_intent_context,
                t.within_turn_suffix.items,
                b.step_batch.pending_user_suffix.items,
            );
            c.review_context = buildReviewTurnContext(
                t.config,
                s.successful_gateway_model,
                c.tool_execution_root_user_context,
                t.within_turn_suffix.items,
                b.pending_assistant,
                activeCredentialLease(t.active_api_key, t.job),
                c.execution_call.id,
                review_attempt_available,
                s.step_ctx,
            );
            const permission_authority_generation = if (c.live_authority) |resolved|
                resolved.authority.generation
            else
                0;
            const preserved_denial = if (c.external_file_action_identity) |identity|
                t.turn_file_mutation_denials.preservedOutcome(identity)
            else
                null;
            const preserved_review_hold = if (c.action_permission_mode == .auto)
                t.turn_review_cache.cached(c.execution_call)
            else
                null;
            const effective_preserved_denial = preserved_denial orelse
                preserved_review_hold;
            if (effective_preserved_denial != null) {
                var permission_span = otel.startSpan("reirin.permission", s.step_ctx, .internal);
                defer permission_span.end();
                const decision = if (preserved_denial != null) "deny" else "hold";
                const source = if (preserved_denial != null) "user" else "review";
                permission_span.attr("reirin.permission.tool", c.execution_call.name);
                permission_span.attr("reirin.permission.mode", c.action_permission_mode.id());
                permission_span.attr("reirin.permission.decision", decision);
                permission_span.attr("reirin.permission.source", source);
                permission_span.content("reirin.permission.action", c.execution_call.arguments_json);
                if (preserved_review_hold) |outcome| {
                    if (outcome.denial_reason) |reason| permission_span.attr("reirin.permission.review_outcome", switch (reason) {
                        .review_caution => "caution",
                        .review_evidence_incomplete => "incomplete",
                        else => "unavailable",
                    });
                }
                otel.count("reirin.permission.decisions", permission_span.context(), 1, .{ .decision = decision, .source = source });
                otel.event(
                    .info,
                    "permission",
                    "turn_permission_denial_preserved",
                    s.step_ctx,
                    "call_id={s} tool_name={s}",
                    .{ c.tool_call.id, c.tool_call.name },
                );
            }
            const maybe_permission: ?command_admission.PermissionOutcome = if (c.live_target_failure) |failure|
                .{ .tool_failure = failure }
            else if (effective_preserved_denial) |outcome|
                outcome
            else
                (if (c.prepared_file_mutation) |*prepared|
                    runtime_tool_admission.requestPreparedFileMutationPermissionTraced(
                        t.deps,
                        c.call_allocator,
                        c.execution_call,
                        prepared,
                        c.review_context,
                        c.action_permission_mode,
                        c.action_grants,
                        if (c.live_authority) |resolved| resolved.authority else null,
                        s.advertised_dynamic_tool_names,
                        t.config.workspace_root,
                        s.step_ctx,
                    )
                else
                    runtime_tool_admission.requestToolPermissionTraced(
                        t.deps,
                        c.call_allocator,
                        c.execution_call,
                        c.review_context,
                        c.action_permission_mode,
                        c.action_grants,
                        if (c.live_authority) |resolved| resolved.authority else null,
                        null,
                        s.advertised_dynamic_tool_names,
                        s.advertised_dynamic_tools,
                        t.config.workspace_root,
                        s.step_ctx,
                    )) catch |err| blk: {
                    if (err != error.Cancelled or !t.config.cancel_flag.load(.seq_cst)) return err;
                    break :blk null;
                };
            if (maybe_permission == null or t.config.cancel_flag.load(.seq_cst)) {
                runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                try s.stream_ctx.finish_code_action(.failed);
                if (!c.status_started and (c.is_file_mutation or c.defer_auto_command_lifecycle)) {
                    c.status_started = try runtime_tool_presentation.startToolVisibleLifecycle(
                        t.deps,
                        c.call_allocator,
                        s.step_ctx,
                        s.stream_ctx.provisional_statuses.presentation_group_id,
                        c.execution_call,
                        c.tool_display_target,
                        s.advertised_dynamic_tool_names,
                    );
                }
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
            c.permission_result = maybe_permission.?;
            c.validated_permission_generation = permission_authority_generation;
            c.exact_human_approval = c.permission_result.human_approval;
            switch (try revalidate_permission(t, s, b, c)) {
                .proceed => {},
                else => |flow| return flow,
            }
            if (c.external_file_action_identity) |identity| {
                try t.turn_file_mutation_denials.rememberHumanDenial(
                    t.arena,
                    identity,
                    c.permission_result,
                );
            }
            if (c.permission_result.tool_failure) |failure_output| {
                if (!c.status_started) {
                    c.status_started = try runtime_tool_presentation.startToolVisibleLifecycle(
                        t.deps,
                        c.call_allocator,
                        s.step_ctx,
                        s.stream_ctx.provisional_statuses.presentation_group_id,
                        c.execution_call,
                        c.tool_display_target,
                        s.advertised_dynamic_tool_names,
                    );
                }
                const failure: ToolExecutionResult = .{
                    .status = .failure,
                    .model_output = failure_output,
                    .status_detail = "preflight failed",
                    .failure_kind = .preflight,
                };
                const prepared_failure = try runtime_execution_memory.dupePreparedResult(t.arena, try runtime_execution_memory.prepareToolModelOutput(
                    c.call_allocator,
                    t.config,
                    c.tool_call,
                    failure_output,
                ));
                _ = try s.stream_ctx.provisional_statuses.finishExecutedCall(
                    t.deps,
                    s.stream_ctx.alloc,
                    c.call_allocator,
                    t.turn_id,
                    c.execution_call,
                    c.status_started,
                    c.tool_display_target,
                    failure,
                    prepared_failure.model_output,
                    prepared_failure.memory,
                    null,
                    s.advertised_dynamic_tool_names,
                );
                try runtime_tool_batch.appendToolResultContent(
                    t.arena,
                    &t.within_turn_suffix,
                    &t.completed_tool_names,
                    &b.step_batch,
                    c.tool_call,
                    prepared_failure.model_output,
                    prepared_failure.memory,
                    .{ .increment_error = true },
                );
                // A permission-stage tool_failure ran the tool's preflight
                // content checks and failed them; record a tool failure.
                try runtime_tool_admission.recordFailedToolCall(
                    t.deps,
                    t.arena,
                    c.tool_call,
                    prepared_failure.model_output,
                    null,
                );
                otel.event(
                    .err,
                    "tool",
                    "execution_result",
                    s.step_ctx,
                    "call_id={s} name={s} result_kind=permission_preflight_failure model_output_bytes={d}",
                    .{ c.tool_call.id, c.tool_call.name, prepared_failure.model_output.len },
                );
                return .next_tool;
            }
            c.permission_outcome = c.permission_result;
            c.decision = c.permission_outcome.decision;
            if (c.decision.isDenied()) {
                if (s.successful_vision_route == .text_only) {
                    _ = try appendAuthorizedLookAttemptIds(
                        t.arena,
                        &b.settled_look_ids,
                        c.tool_call,
                        t.job.authorized_image_catalog,
                    );
                }
                const reason = c.permission_outcome.denial_reason orelse
                    c.decision.denialReason() orelse .user_denied;
                try t.turn_review_cache.remember(
                    t.arena,
                    c.tool_call,
                    c.permission_outcome,
                );
                const denied_output = try permissionDeniedModelOutput(
                    t.arena,
                    c.tool_call.name,
                    reason,
                    c.permission_outcome,
                );
                if (!c.status_started and (c.is_file_mutation or c.defer_auto_command_lifecycle)) {
                    c.status_started = try runtime_tool_presentation.startToolVisibleLifecycle(
                        t.deps,
                        c.call_allocator,
                        s.step_ctx,
                        s.stream_ctx.provisional_statuses.presentation_group_id,
                        c.execution_call,
                        c.tool_display_target,
                        s.advertised_dynamic_tool_names,
                    );
                }
                _ = try s.stream_ctx.provisional_statuses.finishDeniedCall(
                    t.deps,
                    s.stream_ctx.alloc,
                    c.call_allocator,
                    t.turn_id,
                    c.execution_call,
                    c.status_started,
                    c.tool_display_target,
                    runtime_tool_admission.permissionDeniedStatusLabel(reason),
                    s.advertised_dynamic_tool_names,
                );
                tool_dispatch.traceDeniedWebSearch(s.step_ctx, c.tool_call, reason);
                otel.event(.info, "tool", "execution_result", s.step_ctx, "call_id={s} name={s} result_kind=permission_denied reason={s} model_output_bytes={d}", .{ c.tool_call.id, c.tool_call.name, @tagName(reason), denied_output.len });
                try runtime_tool_batch.appendToolResultContent(
                    t.arena,
                    &t.within_turn_suffix,
                    &t.completed_tool_names,
                    &b.step_batch,
                    c.tool_call,
                    denied_output,
                    reviewFeedbackMemory(reason, denied_output),
                    .{
                        .increment_total = false,
                        .status = .failure,
                    },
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
                try runtime_tool_admission.recordRejectedToolCall(
                    t.deps,
                    t.arena,
                    c.tool_call,
                    denied_output,
                    null,
                );
                if (t.deps.tool_activity_recorder) |recorder| {
                    recorder.record(c.tool_call.id, c.tool_call.name, .denied) catch |err| {
                        otel.event(
                            .err,
                            "subagent",
                            "tool_activity_projection_lag",
                            s.step_ctx,
                            "call_id={s} tool_name={s} phase=denied outcome={s}",
                            .{ c.tool_call.id, c.tool_call.name, @errorName(err) },
                        );
                    };
                }
                return .next_tool;
            }
            return .proceed;
        }

        pub noinline fn revalidate_permission(t: *State.Turn, s: *State.Step, b: *State.Batch, c: *State.Call) anyerror!Flow {
            while (c.permission_result.tool_failure == null and
                !c.permission_result.decision.isDenied() and
                t.deps.live_tool_authority != null)
            {
                const refreshed = switch (try resolveLiveToolAuthority(
                    t.deps,
                    c.call_allocator,
                    c.tool_call,
                    t.config.workspace_root,
                    s.advertised_dynamic_tool_names,
                    c.live_authority_target,
                )) {
                    .resolved => |value| value,
                    .tool_failure => |failure| {
                        c.permission_result = .{ .tool_failure = failure };
                        break;
                    },
                };
                c.live_authority = refreshed;
                if (refreshed.authority.generation == c.validated_permission_generation) {
                    if (liveAuthorityUnavailable(refreshed)) {
                        otel.event(
                            .warn,
                            "subagent",
                            "live_authority_rejected",
                            s.step_ctx,
                            "call_id={s} tool_name={s} generation={d} outcome=unavailable",
                            .{ c.tool_call.id, c.tool_call.name, refreshed.authority.generation },
                        );
                        rejectPermissionForLiveAuthority(&c.permission_result);
                    }
                    break;
                }

                c.validated_permission_generation = refreshed.authority.generation;
                const prepared_authority = c.permission_result.execution_authority orelse
                    return error.MissingToolExecutionAuthority;
                const maybe_revalidated: ?command_admission.PermissionOutcome = runtime_tool_admission.requestToolPermissionTraced(
                    t.deps,
                    c.call_allocator,
                    c.execution_call,
                    c.review_context,
                    refreshed.authority.permission_mode,
                    refreshed.authority.grants,
                    refreshed.authority,
                    .{ .action = .{
                        .authority = prepared_authority,
                        .human_approval = c.exact_human_approval,
                    } },
                    s.advertised_dynamic_tool_names,
                    s.advertised_dynamic_tools,
                    t.config.workspace_root,
                    s.step_ctx,
                ) catch |err| blk: {
                    if (err != error.Cancelled or !t.config.cancel_flag.load(.seq_cst)) return err;
                    break :blk null;
                };
                if (maybe_revalidated == null or t.config.cancel_flag.load(.seq_cst)) {
                    runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                    try s.stream_ctx.finish_code_action(.failed);
                    if (!c.status_started and (c.is_file_mutation or c.defer_auto_command_lifecycle)) {
                        c.status_started = try runtime_tool_presentation.startToolVisibleLifecycle(
                            t.deps,
                            c.call_allocator,
                            s.step_ctx,
                            null,
                            c.execution_call,
                            c.tool_display_target,
                            s.advertised_dynamic_tool_names,
                        );
                    }
                    try runtime_tool_presentation.finishDeniedToolStatus(
                        t.deps,
                        c.call_allocator,
                        t.turn_id,
                        c.execution_call,
                        c.status_started,
                        c.tool_display_target,
                        "Cancelled",
                        s.advertised_dynamic_tool_names,
                    );
                    try runtime_tool_batch.drainPendingUserSuffix(t.arena, &b.step_batch, &t.within_turn_suffix);
                    try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, s.partial_assistant, c.tool_call, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                    t.finish_trace.finish("interrupted");
                    return .done;
                }
                c.permission_result = maybe_revalidated.?;
                if (c.exact_human_approval != .once) {
                    c.exact_human_approval = c.permission_result.human_approval;
                }
            }
            return .proceed;
        }
    };
}
