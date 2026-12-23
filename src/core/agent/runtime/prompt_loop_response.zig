//! Agent-loop phases. State is borrowed from the enclosing turn/step/batch.
//! Cleanup stays with its original owner; Flow carries only cross-phase jumps.
const state_module = @import("prompt_loop_state.zig");
const compaction_policy = @import("compaction_policy.zig");
const closeout_gate = @import("closeout_gate.zig");

pub fn Phases(comptime Support: type) type {
    return struct {
        const State = state_module.State(Support);
        const Flow = state_module.Flow;
        const HistoryTurn = Support.HistoryTurn;
        const agent_steps = Support.agent_steps;
        const agent_stream_provider = Support.agent_stream_provider;
        const append_pending_steering_after_assistant = Support.append_pending_steering_after_assistant;
        const code_action_runtime = Support.code_action_runtime;
        const observe_steering_boundary = Support.observe_steering_boundary;
        const otel = Support.otel;
        const failureStatus = Support.failureStatus;
        const filterMaterializedProviderCalls = Support.filterMaterializedProviderCalls;
        const finishCommonAssistantTerminal = Support.finishCommonAssistantTerminal;
        const hooks = Support.hooks;
        const http_error_detail_max_bytes = Support.http_error_detail_max_bytes;
        const isTerminalProviderExecutedCompletion = Support.isTerminalProviderExecutedCompletion;
        const mem_utils = Support.mem_utils;
        const pushAutoRecoveredStatus = Support.pushAutoRecoveredStatus;
        const pushTerminalAutoRetryStatusIfNeeded = Support.pushTerminalAutoRetryStatusIfNeeded;
        const reportProviderExecutedUsage = Support.reportProviderExecutedUsage;
        const runtime_assistant_stream = Support.runtime_assistant_stream;
        const runtime_execution_memory = Support.runtime_execution_memory;
        const runtime_finalization = Support.runtime_finalization;
        const runtime_gateway_step = Support.runtime_gateway_step;
        const runtime_interruption = Support.runtime_interruption;
        const runtime_lifecycle = Support.runtime_lifecycle;
        const runtime_telemetry = Support.runtime_telemetry;
        const runtime_tool_presentation = Support.runtime_tool_presentation;
        const std = Support.std;
        const streamCompletion = Support.streamCompletion;
        const streamFailure = Support.streamFailure;
        const types = Support.types;

        pub fn accept_completion(t: *State.Turn, s: *State.Step) anyerror!Flow {
            s.completion = streamCompletion(s.stream_result);
            s.provider_replay = if (s.completion.provider_state_json) |parts| replay: {
                // Later requests borrow these turn-arena bytes after response cleanup.
                s.stream_result.completed.completion.provider_state_json = null;
                break :replay .{ .source = .{ .provider = t.job.provider, .model = s.gateway_model }, .parts_json = parts };
            } else null;
            if (s.successful_request_cost) |request_cost| {
                if (s.completion.usage.input_tokens) |exact_input_tokens| {
                    t.agent.storeRequestTokenCalibration(s.successful_gateway_model, .{
                        .request = request_cost,
                        .exact_input_tokens = @intCast(@min(
                            exact_input_tokens,
                            std.math.maxInt(usize),
                        )),
                    });
                }
            }
            const tool_admission = types.authoritativeToolAdmission(s.completion);
            s.filtered_provider_calls = if (tool_admission == .admitted) try filterMaterializedProviderCalls(
                t.arena,
                t.within_turn_suffix.items,
                s.completion.tool_calls,
            ) else .{ .calls = s.completion.tool_calls, .removed = 0 };
            s.completion.tool_calls = s.filtered_provider_calls.calls;
            if (s.filtered_provider_calls.removed > 0) {
                otel.event(
                    .info,
                    "agent",
                    "provider_tool_recovery_duplicate_suppressed",
                    s.step_ctx,
                    "tool_call_count={d}",
                    .{s.filtered_provider_calls.removed},
                );
                if (s.completion.tool_calls.len == 0 and
                    s.completion.finish_reason == .tool_calls)
                {
                    const has_novel_content = std.mem.trim(
                        u8,
                        s.stream_ctx.raw_text.items,
                        " \t\r\n",
                    ).len > 0;
                    if (!has_novel_content) {
                        try s.stream_ctx.start_response();
                        if (s.successful_recovery_strategy != null) {
                            try pushAutoRecoveredStatus(t.deps, t.semantic_attempt, t.semantic_limit);
                        }
                        t.latest_recovery_diagnostic = null;
                        t.recovery_strategy = null;
                        t.recovery_cause = .transport_interrupted;
                        t.preserved_tool_evidence = .none;
                        t.recovery_started_at_ms = null;
                        t.recovery_last_progress = null;
                        t.recovery_no_progress_streak = 0;
                        return .next_step;
                    }
                    s.completion.finish_reason = .stop;
                }
            }
            const current_partial_assistant = if (s.stream_ctx.raw_text.items.len > 0)
                s.stream_ctx.raw_text.items
            else if (s.completion.content) |content|
                content
            else
                "";
            s.partial_assistant = current_partial_assistant;
            if (t.deps.turn_capture) |capture| {
                try capture.recordText(current_partial_assistant);
                capture.tool_calls += s.completion.tool_calls.len;
            }

            if (streamFailure(s.stream_result)) |failure| {
                switch (try finish_http_failure(t, s, failure)) {
                    .proceed => {},
                    else => |flow| return flow,
                }
            }

            s.disposition = types.classifyProviderCompletion(s.completion);
            switch (s.disposition) {
                .completed, .length_limited => {},
                .interrupted => {
                    try pushTerminalAutoRetryStatusIfNeeded(
                        t.deps,
                        s.successful_recovery_strategy != null,
                        t.semantic_attempt,
                        t.semantic_limit,
                        types.ModelFailureDiagnostic.init("StreamInterrupted"),
                    );
                    otel.event(.err, "agent", "provider_finish_missing", s.step_ctx, "content_bytes={d} tool_call_count={d}", .{
                        if (s.completion.content) |content| content.len else 0,
                        s.completion.tool_calls.len,
                    });
                    t.finish_trace.finish("stream_interrupted");
                    return error.StreamInterrupted;
                },
                .provider_failure => unreachable,
                .invalid_completion => {
                    try pushTerminalAutoRetryStatusIfNeeded(
                        t.deps,
                        s.successful_recovery_strategy != null,
                        t.semantic_attempt,
                        t.semantic_limit,
                        types.ModelFailureDiagnostic.init("InvalidProviderCompletion"),
                    );
                    const finish_reason = s.completion.finish_reason.?;
                    if (s.completion.tool_calls.len > 0) {
                        otel.event(.err, "agent", "provider_tool_calls_rejected", s.step_ctx, "finish_reason={s} tool_call_count={d}", .{
                            finish_reason.label(),
                            s.completion.tool_calls.len,
                        });
                    } else {
                        otel.event(.err, "agent", "provider_tool_finish_missing_calls", s.step_ctx, "finish_reason={s}", .{finish_reason.label()});
                    }
                    t.finish_trace.finish("invalid_tool_finish");
                    return error.ModelError;
                },
            }
            if (t.config.tool_call_mode != .code and s.successful_vision_mode == .required and s.completion.tool_calls.len == 0) {
                try pushTerminalAutoRetryStatusIfNeeded(
                    t.deps,
                    s.successful_recovery_strategy != null,
                    t.semantic_attempt,
                    t.semantic_limit,
                    types.ModelFailureDiagnostic.init("RequiredLookToolCallMissing"),
                );
                otel.event(
                    .err,
                    "agent",
                    "required_look_call_missing",
                    s.step_ctx,
                    "pending_images={d}",
                    .{t.pending_image_ids.len},
                );
                t.finish_trace.finish("required_look_call_missing");
                return error.RequiredLookToolCallMissing;
            }
            if (s.recovery_has_unexecuted_tool_start) {
                try s.stream_ctx.provisional_statuses.finishUnmatchedRecoveryStarts(
                    t.deps,
                    s.stream_ctx.alloc,
                    t.arena,
                    t.turn_id,
                    s.completion.tool_calls,
                );
                s.recovery_has_unexecuted_tool_start = false;
            }
            s.finish_reason = s.completion.finish_reason.?;
            if (s.successful_recovery_strategy != null) {
                try pushAutoRecoveredStatus(t.deps, t.semantic_attempt, t.semantic_limit);
            }
            t.latest_recovery_diagnostic = null;
            t.recovery_strategy = null;
            t.recovery_cause = .transport_interrupted;
            t.retry_pacing = .idle;
            t.preserved_tool_evidence = .none;
            t.recovery_started_at_ms = null;
            t.recovery_last_progress = null;
            t.recovery_no_progress_streak = 0;

            if (t.deps.report_usage) |report_fn| {
                if (s.completion.usage.input_tokens != null or s.completion.usage.output_tokens != null) {
                    report_fn(t.deps.ctx, s.completion.usage);
                }
            }

            if (s.disposition == .completed and s.completion.tool_calls.len > 0) {
                switch (tool_admission) {
                    .admitted => try reportProviderExecutedUsage(t.deps, s.completion.tool_calls),
                    .reject_duplicate_identity => {
                        try s.stream_ctx.provisional_statuses.finishRejectedCompletions(t.deps, t.arena, t.turn_id, s.completion.tool_calls, s.advertised_dynamic_tool_names);
                        otel.event(.err, "agent", "authoritative_tool_admission_rejected", s.step_ctx, "failure=duplicate", .{});
                        t.finish_trace.finish("duplicate_tool_identity");
                        return error.MalformedAuthoritativeToolIdentity;
                    },
                    .reject_malformed_identity => |failure| {
                        try s.stream_ctx.provisional_statuses.finishRejectedCompletions(t.deps, t.arena, t.turn_id, s.completion.tool_calls, s.advertised_dynamic_tool_names);
                        otel.event(.err, "agent", "authoritative_tool_admission_rejected", s.step_ctx, "failure={s} provenance=reirin_local", .{@tagName(failure)});
                        t.finish_trace.finish("malformed_tool_identity");
                        return error.MalformedAuthoritativeToolIdentity;
                    },
                    .reject_unstorable_identity => |failure| {
                        try s.stream_ctx.provisional_statuses.finishRejectedCompletions(t.deps, t.arena, t.turn_id, s.completion.tool_calls, s.advertised_dynamic_tool_names);
                        otel.event(.err, "agent", "authoritative_tool_admission_rejected", s.step_ctx, "field={s} failure={s}", .{ @tagName(failure.field), @tagName(failure.reason) });
                        t.finish_trace.finish("unstorable_tool_identity");
                        return error.MalformedAuthoritativeToolIdentity;
                    },
                    .reject_malformed_provider_result => |failure| {
                        try s.stream_ctx.provisional_statuses.finishRejectedCompletions(t.deps, t.arena, t.turn_id, s.completion.tool_calls, s.advertised_dynamic_tool_names);
                        otel.event(.err, "agent", "authoritative_tool_admission_rejected", s.step_ctx, "failure={s} provenance=provider_executed", .{@tagName(failure)});
                        t.finish_trace.finish("malformed_provider_result");
                        return error.MalformedProviderResultIdentity;
                    },
                    .reject_malformed_provider_arguments => {
                        try s.stream_ctx.provisional_statuses.finishMalformedProviderToolArguments(
                            t.deps,
                            t.arena,
                            t.turn_id,
                            s.completion.tool_calls,
                        );
                        otel.event(
                            .err,
                            "agent",
                            "provider_tool_arguments_rejected",
                            s.step_ctx,
                            "failure=malformed_json provenance=provider_executed",
                            .{},
                        );
                        t.finish_trace.finish("malformed_provider_tool_arguments");
                        return error.MalformedProviderToolArguments;
                    },
                }
            }
            if (s.disposition == .completed) try s.stream_ctx.start_response();
            var step_has_visible_tool_calls = false;
            for (s.completion.tool_calls) |call| {
                if (runtime_tool_presentation.activityKindForCall(s.overlay_arena, t.deps.tool_registry, call) == .ask) continue;
                step_has_visible_tool_calls = true;
                break;
            }
            const step_has_visible_text =
                s.stream_ctx.saw_visible_text or
                (s.completion.content != null and
                    std.mem.trim(u8, s.completion.content.?, " \t\r\n").len > 0);
            const presentation_group_transition =
                runtime_tool_presentation.transitionPresentationGroup(
                    t.active_presentation_group_id,
                    s.stream_ctx.provisional_statuses.presentation_group_id,
                    t.turn_id,
                    s.step_ctx.step_id,
                    .{
                        .has_visible_tool_calls = step_has_visible_tool_calls,
                        .has_visible_text = step_has_visible_text,
                        .saw_tool_start = s.stream_ctx.saw_tool_start,
                        .saw_visible_text_after_tool_start = s.stream_ctx.saw_visible_text_after_tool_start,
                    },
                );
            s.stream_ctx.provisional_statuses.presentation_group_id =
                presentation_group_transition.tool_group_id;
            t.active_presentation_group_id =
                presentation_group_transition.active_group_id;
            otel.event(
                .debug,
                "agent",
                "tool_presentation_group",
                s.step_ctx,
                "anchor_step_id={d} visible_tool_calls={s} saw_tool_start={s} visible_text={s} saw_visible_text_after_tool_start={s}",
                .{
                    if (t.active_presentation_group_id) |group| group.anchor_step_id else 0,
                    if (step_has_visible_tool_calls) "true" else "false",
                    if (s.stream_ctx.saw_tool_start) "true" else "false",
                    if (step_has_visible_text) "true" else "false",
                    if (s.stream_ctx.saw_visible_text_after_tool_start) "true" else "false",
                },
            );

            otel.log(
                .info,
                "agent",
                s.step_ctx,
                "step completion step={d} content_bytes={d} tool_calls={d} finish_reason={s}",
                .{
                    t.step + 1,
                    if (s.completion.content) |content| content.len else 0,
                    s.completion.tool_calls.len,
                    s.finish_reason.label(),
                },
            );
            otel.event(
                .info,
                "agent",
                "assistant_completion",
                s.step_ctx,
                "content_bytes={d} tool_call_count={d} finish_reason={s}",
                .{
                    if (s.completion.content) |content| content.len else 0,
                    s.completion.tool_calls.len,
                    s.finish_reason.label(),
                },
            );
            try runtime_telemetry.traceReturnedToolCalls(t.arena, s.step_ctx, s.completion.tool_calls);
            try runtime_assistant_stream.emitProviderLengthNotice(t.deps, t.arena, s.disposition);
            s.terminal_provider_completion = isTerminalProviderExecutedCompletion(s.completion);
            s.final_provider_replay = if (s.terminal_provider_completion or s.filtered_provider_calls.removed > 0)
                try t.deps.agent_stream_provider.projectReplay(t.arena, s.provider_replay, &.{}, true, !s.terminal_provider_completion)
            else
                s.provider_replay;
            return .proceed;
        }

        noinline fn finish_http_failure(t: *State.Turn, s: *State.Step, failure: agent_stream_provider.Failure) anyerror!Flow {
            try s.stream_ctx.finish_code_action(.failed);
            const detail = if (failure.detail) |body| std.mem.trim(u8, body, " \r\n\t") else "";
            const clipped = detail[0..@min(detail.len, http_error_detail_max_bytes)];
            const http_detail = try runtime_gateway_step.gatewayHttpErrorDetail(
                t.arena,
                failureStatus(failure),
                clipped,
                t.job.model,
                t.request_capabilities,
            );
            t.finalization.provider_error = try t.deps.push_http_error(t.deps.ctx, t.arena, failureStatus(failure), http_detail, t.job.credential_source, failure.request_path);
            if (t.stop_state.retained_candidate != null) {
                t.stop_state.terminal_materializing = true;
                const assistant_text = try runtime_finalization.stopTerminalText(
                    t.arena,
                    t.stop_state.retained_candidate,
                    t.stop_state.latest_partial,
                );
                try finishCommonAssistantTerminal(
                    t.deps,
                    t.finalization,
                    t.arena,
                    t.job,
                    t.within_turn_suffix.items,
                    &t.summary_accumulator,
                    assistant_text,
                    .failed,
                    null,
                    &t.finish_trace,
                    "http_error",
                    null,
                );
                return .done;
            }
            if (std.mem.trim(u8, s.partial_assistant, " \t\r\n").len > 0) {
                t.stop_state.terminal_materializing = true;
                try finishCommonAssistantTerminal(
                    t.deps,
                    t.finalization,
                    t.arena,
                    t.job,
                    t.within_turn_suffix.items,
                    &t.summary_accumulator,
                    .{ .history = s.partial_assistant },
                    .failed,
                    null,
                    &t.finish_trace,
                    "http_error",
                    null,
                );
                return .done;
            }
            if (try runtime_finalization.finishExecutionOnlyFailureIfNeeded(
                t.deps,
                t.finalization,
                t.arena,
                t.job,
                t.within_turn_suffix.items,
                &t.summary_accumulator,
                &t.finish_trace,
                &t.stop_state.terminal_materializing,
                "http_error",
            )) return .done;
            try t.finalization.finish(.failed, null, null);
            t.finish_trace.finish("http_error");
            return .done;
        }

        pub noinline fn finish_length_limited(t: *State.Turn, s: *State.Step) anyerror!Flow {
            if (s.disposition == .length_limited and s.completion.tool_calls.len > 0) {
                try s.stream_ctx.finish_code_action(.failed);
                const assistant_text = try runtime_assistant_stream.finishLengthLimitedToolCallCompletion(t.deps, t.arena, s.completion, s.stream_ctx.raw_text.items.len);
                otel.event(.warn, "agent", "provider_completion_blocked", s.step_ctx, "finish_reason={s} tool_calls={d}", .{
                    s.finish_reason.label(),
                    s.completion.tool_calls.len,
                });
                if (agent_steps.allowsStep(t.config.agent_step_limit, t.step + 1) and
                    try append_pending_steering_after_assistant(
                        t.deps,
                        t.arena,
                        &t.within_turn_suffix,
                        t.turn_id,
                        assistant_text,
                        s.provider_replay,
                        t.config.origin,
                        .finalizing,
                    ))
                {
                    try t.deps.push_text(t.deps.ctx, .{ .assistant_rendered = "\n" });
                    return .next_step;
                }
                if (t.stop_state.retained_candidate != null) {
                    const persisted_text = try runtime_finalization.stopTerminalText(
                        t.arena,
                        t.stop_state.retained_candidate,
                        assistant_text,
                    );
                    t.stop_state.terminal_materializing = true;
                    try finishCommonAssistantTerminal(
                        t.deps,
                        t.finalization,
                        t.arena,
                        t.job,
                        t.within_turn_suffix.items,
                        &t.summary_accumulator,
                        persisted_text,
                        .failed,
                        .length_limited,
                        &t.finish_trace,
                        "provider_length",
                        null,
                    );
                    return .done;
                }
                const finish_execution = try runtime_execution_memory.buildExecutionMemory(t.arena, t.within_turn_suffix.items);
                const completed_summary = t.summary_accumulator.finish();
                var turn: HistoryTurn = .{ .assistant = .{
                    .user = t.job.borrowedUserTurn(),
                    .assistant = @constCast(assistant_text),
                    .assistant_created_at_ms = s.stream_ctx.assistant_created_at_ms,
                    .execution = try t.finalization.finishedExecution(t.arena, finish_execution),
                } };
                types.setHistoryTurnSummary(&turn, completed_summary);
                try t.deps.propagate_history_turn(t.deps.ctx, turn);
                try t.finalization.finish(.failed, .length_limited, .{
                    .turn = try types.dupeHistoryTurn(std.heap.c_allocator, t.finalization.presentationTurn(turn, finish_execution)),
                    .summary = completed_summary,
                });
                t.finish_trace.finish("provider_length");
                return .done;
            }
            return .proceed;
        }

        pub fn prepare_code_action(t: *State.Turn, s: *State.Step) anyerror!Flow {
            if (t.config.tool_call_mode == .code) {
                const parsed = try code_action_runtime.parseResponse(t.arena, s.partial_assistant, s.completion.tool_calls, t.config.code_language);
                const source = if (parsed == .fenced_call and t.fenced_call_rejected and s.completion.tool_calls.len == 0) .final_text else parsed;
                if (source == .fenced_call) t.fenced_call_rejected = true;
                if (source != .final_text or s.completion.tool_calls.len > 0) {
                    if (s.tool_prepare_span == null) s.beginToolPreparation();
                    s.code_action_span = otel.startSpan("reirin.code_action", s.step_ctx, .internal);
                    s.code_action_span.?.attr("reirin.language", @tagName(t.config.code_language));
                    s.code_action_span.?.attr("reirin.source_bytes", if (source == .code) source.code.body.len else s.partial_assistant.len);
                    s.code_action_span.?.attr("reirin.encoding", if (source == .code and source.code.native_call != null) "native" else "block");
                    try s.stream_ctx.begin_code_action();
                    try s.stream_ctx.publish_code_source(if (source == .code and source.code.native_call != null) source.code.body else code_action_runtime.full_detail_source(s.partial_assistant, t.config.code_language));
                    const action_id = s.stream_ctx.code_card_id.?;
                    // Native reasoning remains associated with its original call;
                    // text actions carry only the response's standalone reasoning.
                    const replay_calls = if (source == .code and source.code.native_call != null) s.completion.tool_calls else &.{};
                    const reasoning = try t.deps.agent_stream_provider.projectReplay(t.arena, s.provider_replay, replay_calls, false, true);
                    try code_action_runtime.recordSource(t.arena, &t.within_turn_suffix, action_id, s.partial_assistant, source, t.config.code_language, reasoning);
                    if (s.successful_recovery_strategy == .reconcile_tool) {
                        try s.stream_ctx.finish_code_action(.failed);
                        try t.deps.push_system_notice(t.deps.ctx, "Code execution is blocked while reconciling an uncertain prior effect. Inspect the saved child record before issuing a new action.");
                        return error.CodeActionDuringReconciliation;
                    }
                    if (s.disposition != .completed or source != .code) {
                        const reason = if (source != .code) source.rejectionReason() else "provider completion was truncated before finishing the code action";
                        try code_action_runtime.recordRejected(t.arena, &t.within_turn_suffix, action_id, try std.fmt.allocPrint(t.arena, "Code action rejected: {s}. No code was executed.", .{reason}), t.config.code_language);
                        s.code_action_outcome = "rejected";
                        s.code_action_span.?.attr("reirin.reason", reason);
                        try s.stream_ctx.finish_code_action(.failed);
                        if (try code_action_runtime.rejection_limit_reached(t.arena, t.within_turn_suffix.items, t.semantic_limit)) return error.CodeActionRetryLimit;
                        return .next_step;
                    }
                    s.code_action = begin_code_action(t, action_id, source.code.body, source.code.inputs_json) catch |err| {
                        if (err == error.OutOfMemory) return err;
                        try code_action_runtime.recordRejected(t.arena, &t.within_turn_suffix, action_id, @errorName(err), t.config.code_language);
                        s.code_action_error = @errorName(err);
                        s.code_action_span.?.attr("reirin.reason", @errorName(err));
                        otel.log(.err, "agent", s.step_ctx, "code action initialization failed err={s}", .{@errorName(err)});
                        try s.stream_ctx.finish_code_action(.failed);
                        return .next_step;
                    };
                    if (s.stream_ctx.speculation) |speculation| speculation.accept(source.code.native_call);
                    s.stream_ctx.code_started_ms = s.code_action.?.started_ms;
                    // The actual provider response was recorded above with its
                    // reasoning. Children are local batches, never fabricated
                    // provider completions, and carry no provider replay.
                    s.completion.content = null;
                    s.completion.tool_calls = &.{};
                    s.provider_replay = null;
                    s.partial_assistant = "";
                }
            }
            return .proceed;
        }

        fn begin_code_action(t: *State.Turn, action_id: u64, source: []const u8, inputs_json: ?[]const u8) !code_action_runtime.Driver {
            if (t.code_kernel) |*kernel| {
                if (kernel.lost()) {
                    kernel.deinit();
                    t.code_kernel = null;
                    t.code_kernel_restarted = true;
                }
            }
            if (t.code_kernel == null) {
                t.code_kernel = try code_action_runtime.Kernel.init(t.config.code_language, t.arena, t.config.cancel_flag);
            }
            const result_storage: compaction_policy.Storage = if (t.config.session_child_capability) |capability|
                .{ .managed = capability }
            else if (t.config.tool_result_dir) |dir|
                .{ .legacy_dir = dir }
            else
                .unavailable;
            const driver = try code_action_runtime.Driver.init(t.arena, action_id, source, &t.code_kernel.?, .{
                .kernel_restarted = t.code_kernel_restarted,
                .result_storage = result_storage,
                .inputs_json = inputs_json,
                .turn_deadline_ms = t.config.turn_deadline_ms,
            });
            t.code_kernel_restarted = false;
            return driver;
        }

        pub fn finish_text_response(t: *State.Turn, s: *State.Step) anyerror!Flow {
            if (s.code_action == null and s.completion.tool_calls.len == 0) {
                // Unclaimed by any code action: show what the code projection
                // withheld, such as a fenced tools.call example.
                try s.stream_ctx.release_final_display();
                const has_content = std.mem.trim(u8, s.partial_assistant, " \t\r\n").len > 0;
                const history_text = if (has_content) try mem_utils.dupe(t.arena, s.partial_assistant) else "";
                const history_replay = if (has_content) s.final_provider_replay else try t.deps.agent_stream_provider.projectReplay(t.arena, s.final_provider_replay, &.{}, false, true);

                if (agent_steps.allowsStep(t.config.agent_step_limit, t.step + 1) and
                    try append_pending_steering_after_assistant(
                        t.deps,
                        t.arena,
                        &t.within_turn_suffix,
                        t.turn_id,
                        history_text,
                        history_replay,
                        t.config.origin,
                        .model,
                    ))
                {
                    try t.deps.push_text(t.deps.ctx, .{ .assistant_rendered = "\n" });
                    return .next_step;
                }

                if (try tryCloseoutAudit(t, s, history_text, history_replay)) {
                    try t.deps.push_text(t.deps.ctx, .{ .assistant_rendered = "\n" });
                    return .next_step;
                }

                if (!t.lifecycle.view.hasStop() or t.stop_state.dispatched) {
                    if (agent_steps.allowsStep(t.config.agent_step_limit, t.step + 1) and
                        try append_pending_steering_after_assistant(t.deps, t.arena, &t.within_turn_suffix, t.turn_id, history_text, history_replay, t.config.origin, .finalizing))
                    {
                        try t.deps.push_text(t.deps.ctx, .{ .assistant_rendered = "\n" });
                        return .next_step;
                    }
                    if (!has_content) {
                        try t.deps.push_text(t.deps.ctx, .{ .operational = "Done." });
                    }
                    try t.deps.push_text(t.deps.ctx, .{ .assistant_rendered = "\n" });

                    const persisted_text = try runtime_finalization.stopTerminalText(
                        t.arena,
                        t.stop_state.retained_candidate,
                        history_text,
                    );
                    t.stop_state.terminal_materializing =
                        t.stop_state.retained_candidate != null;
                    try finishCommonAssistantTerminal(
                        t.deps,
                        t.finalization,
                        t.arena,
                        t.job,
                        t.within_turn_suffix.items,
                        &t.summary_accumulator,
                        persisted_text,
                        .completed,
                        if (s.disposition == .length_limited)
                            .length_limited
                        else
                            null,
                        &t.finish_trace,
                        "assistant",
                        .{ .role = .assistant, .content = history_text, .created_at_ms = s.stream_ctx.assistant_created_at_ms, .provider_replay = history_replay },
                    );
                    return .done;
                }

                try t.within_turn_suffix.append(t.arena, .{
                    .role = .assistant,
                    .content = history_text,
                    .created_at_ms = s.stream_ctx.assistant_created_at_ms,
                    .provider_replay = history_replay,
                    .standalone_response = true,
                });
                t.stop_state.retained_candidate = history_text;
                t.stop_state.latest_partial = null;
                if (!has_content) {
                    try t.deps.push_text(t.deps.ctx, .{ .operational = "Done." });
                }
                try t.deps.push_text(t.deps.ctx, .{ .assistant_rendered = "\n" });

                const display_final = if (t.config.tool_call_mode == .code) code_action_runtime.final_prefix(history_text).prose else history_text;
                const final_text = try runtime_assistant_stream.normalizeAssistantTextForDisplay(t.arena, display_final);
                var stop_outcome = runtime_lifecycle.dispatchStopCheckpoint(
                    t.lifecycle,
                    t.config.cancel_flag,
                    .{
                        .turn_id = t.turn_id,
                        .step_index = t.current_step_index,
                        .assistant_text = final_text,
                        .provider_disposition = s.disposition,
                        .can_continue = agent_steps.allowsStep(t.config.agent_step_limit, t.step + 1),
                    },
                ) catch |err| switch (err) {
                    error.Cancelled => {
                        runtime_telemetry.traceCancelObserved(s.step_ctx, false);
                        try runtime_interruption.persistInterruptedTurnOnce(
                            t.deps,
                            t.finalization,
                            t.job,
                            null,
                            null,
                            t.completed_tool_names.items,
                            &t.interrupted_persisted,
                            s.step_ctx,
                            t.within_turn_suffix.items,
                            t.stop_state.retained_candidate,
                            &t.stop_state.terminal_materializing,
                        );
                        t.finish_trace.finish("interrupted");
                        return .done;
                    },
                };
                defer stop_outcome.deinit(t.lifecycle.outcome_allocator);

                t.stop_state.dispatched = true;
                switch (stop_outcome) {
                    .allow => {
                        if (agent_steps.allowsStep(t.config.agent_step_limit, t.step + 1) and
                            try observe_steering_boundary(t.deps, t.arena, t.arena, &t.within_turn_suffix, t.turn_id, t.config.origin, .finalizing) == .continued) return .next_step;
                        t.stop_state.terminal_materializing = true;
                        try finishCommonAssistantTerminal(
                            t.deps,
                            t.finalization,
                            t.arena,
                            t.job,
                            t.within_turn_suffix.items,
                            &t.summary_accumulator,
                            .{ .history = "", .presentation = history_text },
                            .completed,
                            if (s.disposition == .length_limited)
                                .length_limited
                            else
                                null,
                            &t.finish_trace,
                            "assistant",
                            null,
                        );
                        return .done;
                    },
                    .continue_once => |context| {
                        const synthetic = try hooks.prompt.buildContinuationMessage(
                            t.arena,
                            context,
                        );
                        try t.within_turn_suffix.append(t.arena, .{
                            .role = .user,
                            .content = synthetic,
                        });
                        return .next_step;
                    },
                }
            }
            return .proceed;
        }

        pub fn finish_provider_response(t: *State.Turn, s: *State.Step) anyerror!Flow {
            if (s.terminal_provider_completion) {
                const raw_final = s.completion.content.?;
                const display_final = if (t.config.tool_call_mode == .code) code_action_runtime.final_prefix(raw_final).prose else raw_final;
                const final_text = try runtime_assistant_stream.normalizeAssistantTextForDisplay(t.arena, display_final);
                const rendered = if (final_text.len > 0) final_text else "Done.";

                if (agent_steps.allowsStep(t.config.agent_step_limit, t.step + 1) and
                    try append_pending_steering_after_assistant(
                        t.deps,
                        t.arena,
                        &t.within_turn_suffix,
                        t.turn_id,
                        raw_final,
                        s.final_provider_replay,
                        t.config.origin,
                        .model,
                    ))
                {
                    try t.deps.push_text(t.deps.ctx, .{ .assistant_rendered = "\n" });
                    return .next_step;
                }

                if (try tryCloseoutAudit(t, s, try mem_utils.dupe(t.arena, raw_final), s.final_provider_replay)) {
                    try t.deps.push_text(t.deps.ctx, .{ .assistant_rendered = "\n" });
                    return .next_step;
                }

                if (!t.lifecycle.view.hasStop() or t.stop_state.dispatched) {
                    if (agent_steps.allowsStep(t.config.agent_step_limit, t.step + 1) and
                        try append_pending_steering_after_assistant(t.deps, t.arena, &t.within_turn_suffix, t.turn_id, raw_final, s.final_provider_replay, t.config.origin, .finalizing))
                    {
                        try t.deps.push_text(t.deps.ctx, .{ .assistant_rendered = "\n" });
                        return .next_step;
                    }
                    try t.deps.push_text(t.deps.ctx, .{ .assistant_rendered = "\n" });

                    const history_text = try mem_utils.dupe(t.arena, raw_final);
                    const persisted_text = try runtime_finalization.stopTerminalText(
                        t.arena,
                        t.stop_state.retained_candidate,
                        history_text,
                    );
                    t.stop_state.terminal_materializing =
                        t.stop_state.retained_candidate != null;
                    try finishCommonAssistantTerminal(
                        t.deps,
                        t.finalization,
                        t.arena,
                        t.job,
                        t.within_turn_suffix.items,
                        &t.summary_accumulator,
                        persisted_text,
                        .completed,
                        null,
                        &t.finish_trace,
                        "assistant",
                        .{ .role = .assistant, .content = s.partial_assistant, .created_at_ms = s.stream_ctx.assistant_created_at_ms, .provider_replay = s.final_provider_replay },
                    );
                    return .done;
                }

                const retained_final = try mem_utils.dupe(t.arena, raw_final);
                try t.within_turn_suffix.append(t.arena, .{
                    .role = .assistant,
                    .content = retained_final,
                    .created_at_ms = s.stream_ctx.assistant_created_at_ms,
                    .provider_replay = s.final_provider_replay,
                    .standalone_response = true,
                });
                t.stop_state.retained_candidate = retained_final;
                t.stop_state.latest_partial = null;
                try t.deps.push_text(t.deps.ctx, .{ .assistant_rendered = "\n" });

                var stop_outcome = runtime_lifecycle.dispatchStopCheckpoint(
                    t.lifecycle,
                    t.config.cancel_flag,
                    .{
                        .turn_id = t.turn_id,
                        .step_index = t.current_step_index,
                        .assistant_text = rendered,
                        .provider_disposition = s.disposition,
                        .can_continue = agent_steps.allowsStep(t.config.agent_step_limit, t.step + 1),
                    },
                ) catch |err| switch (err) {
                    error.Cancelled => {
                        runtime_telemetry.traceCancelObserved(s.step_ctx, false);
                        try runtime_interruption.persistInterruptedTurnOnce(
                            t.deps,
                            t.finalization,
                            t.job,
                            null,
                            null,
                            t.completed_tool_names.items,
                            &t.interrupted_persisted,
                            s.step_ctx,
                            t.within_turn_suffix.items,
                            t.stop_state.retained_candidate,
                            &t.stop_state.terminal_materializing,
                        );
                        t.finish_trace.finish("interrupted");
                        return .done;
                    },
                };
                defer stop_outcome.deinit(t.lifecycle.outcome_allocator);

                t.stop_state.dispatched = true;
                switch (stop_outcome) {
                    .allow => {
                        if (agent_steps.allowsStep(t.config.agent_step_limit, t.step + 1) and
                            try observe_steering_boundary(t.deps, t.arena, t.arena, &t.within_turn_suffix, t.turn_id, t.config.origin, .finalizing) == .continued) return .next_step;
                        t.stop_state.terminal_materializing = true;
                        try finishCommonAssistantTerminal(
                            t.deps,
                            t.finalization,
                            t.arena,
                            t.job,
                            t.within_turn_suffix.items,
                            &t.summary_accumulator,
                            .{ .history = "", .presentation = retained_final },
                            .completed,
                            null,
                            &t.finish_trace,
                            "assistant",
                            null,
                        );
                        return .done;
                    },
                    .continue_once => |context| {
                        const synthetic = try hooks.prompt.buildContinuationMessage(
                            t.arena,
                            context,
                        );
                        try t.within_turn_suffix.append(t.arena, .{
                            .role = .user,
                            .content = synthetic,
                        });
                        return .next_step;
                    },
                }
            }
            return .proceed;
        }

        fn tryCloseoutAudit(
            t: *State.Turn,
            s: *State.Step,
            history_text: []const u8,
            history_replay: ?@import("../../shared/types.zig").ProviderReplay,
        ) anyerror!bool {
            const audit_fn = t.deps.run_closeout_audit orelse return false;
            if (!t.config.closeout_audit or t.closeout_gate_dispatched or t.config.origin != .root) return false;
            if (s.disposition != .completed or !agent_steps.allowsStep(t.config.agent_step_limit, t.step + 1)) return false;
            if (!t.had_workspace_work) return false;
            if (!closeout_gate.hasDeadlineHeadroom(t.config.turn_deadline_ms)) return false;
            t.closeout_gate_dispatched = true;

            const display_final = if (t.config.tool_call_mode == .code) code_action_runtime.final_prefix(history_text).prose else history_text;
            const original_prompts = try closeout_gate.collectOriginalPrompts(t.arena, t.history_messages.items, t.job.prompt);
            const changed_files = try closeout_gate.collectChangedFiles(t.arena, t.within_turn_suffix.items, t.config.workspace_root);
            const verdict = audit_fn(t.deps.ctx, t.arena, .{
                .original_prompts = original_prompts,
                .changed_files = changed_files,
                .candidate_final = display_final,
                .workspace_root = t.config.workspace_root,
                .model = s.gateway_model,
                .turn_deadline_ms = t.config.turn_deadline_ms,
                .cancel_flag = t.config.cancel_flag,
                .trace_ctx = s.step_ctx,
            }) catch |err| switch (err) {
                error.OutOfMemory, error.Cancelled => return err,
                else => {
                    otel.log(.warn, "agent", s.step_ctx, "closeout audit hook failed err={s}", .{@errorName(err)});
                    return false;
                },
            };
            switch (verdict) {
                .pass => {
                    otel.event(.info, "agent", "closeout_audit_pass", s.step_ctx, "changed_files={d}", .{changed_files.len});
                    return false;
                },
                .fail => |failure| {
                    otel.event(.info, "agent", "closeout_audit_fail", s.step_ctx, "changed_files={d}", .{changed_files.len});
                    try t.within_turn_suffix.append(t.arena, .{
                        .role = .assistant,
                        .content = history_text,
                        .created_at_ms = s.stream_ctx.assistant_created_at_ms,
                        .provider_replay = history_replay,
                        .standalone_response = true,
                    });
                    try t.within_turn_suffix.append(t.arena, .{
                        .role = .user,
                        .content = try closeout_gate.buildContinuationMessage(t.arena, failure),
                    });
                    return true;
                },
            }
        }
    };
}
