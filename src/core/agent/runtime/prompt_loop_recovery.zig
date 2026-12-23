//! Agent-loop phases. State is borrowed from the enclosing turn/step/batch.
//! Cleanup stays with its original owner; Flow carries only cross-phase jumps.
const state_module = @import("prompt_loop_state.zig");

pub fn Phases(comptime Support: type) type {
    return struct {
        const State = state_module.State(Support);
        const Flow = state_module.Flow;
        const auto_retry_status = Support.auto_retry_status;
        const checkpointCause = Support.checkpointCause;
        const clearAutoRetryStatusIfNeeded = Support.clearAutoRetryStatusIfNeeded;
        const clearRecoveryCheckpointOnUserCancel = Support.clearRecoveryCheckpointOnUserCancel;
        const completionContentBytes = Support.completionContentBytes;
        const copyLatestStopPartial = Support.copyLatestStopPartial;
        const otel = Support.otel;
        const defaultRecoveryDiagnosticText = Support.defaultRecoveryDiagnosticText;
        const disableFastRouteAfterFailure = Support.disableFastRouteAfterFailure;
        const effectiveRecoveryToolEvidence = Support.effectiveRecoveryToolEvidence;
        const failureStatus = Support.failureStatus;
        const finishPendingCancelledCalls = Support.finishPendingCancelledCalls;
        const finishRecoveryPaused = Support.finishRecoveryPaused;
        const finishRecoveryStalled = Support.finishRecoveryStalled;
        const gatewayCutoffDiagnostic = Support.gatewayCutoffDiagnostic;
        const gatewayCutoffSeconds = Support.gatewayCutoffSeconds;
        const httpFailureDiagnostic = Support.httpFailureDiagnostic;
        const inFlightDelaySeconds = Support.inFlightDelaySeconds;
        const io_mod = Support.io_mod;
        const isRetryableModelFailure = Support.isRetryableModelFailure;
        const model_response_recovery = Support.model_response_recovery;
        const observe_parent_delivery = Support.observe_parent_delivery;
        const pausedRequiredAction = Support.pausedRequiredAction;
        const persistRecoveryCheckpoint = Support.persistRecoveryCheckpoint;
        const providerCompletionDiagnostic = Support.providerCompletionDiagnostic;
        const providerFailureReplaySafe = Support.providerFailureReplaySafe;
        const pushAutoRetryStatus = Support.pushAutoRetryStatus;
        const pushRouteRecoveryStatus = Support.pushRouteRecoveryStatus;
        const pushTerminalProviderFailureStatus = Support.pushTerminalProviderFailureStatus;
        const pushUnsafeNoRetryStatus = Support.pushUnsafeNoRetryStatus;
        const recoveryElapsedNs = Support.recoveryElapsedNs;
        const recoveryPauseRequested = Support.recoveryPauseRequested;
        const recoveryRequiredAction = Support.recoveryRequiredAction;
        const restorePromptAfterTerminalFailure = Support.restorePromptAfterTerminalFailure;
        const runtime_assistant_stream = Support.runtime_assistant_stream;
        const runtime_interruption = Support.runtime_interruption;
        const runtime_telemetry = Support.runtime_telemetry;
        const std = Support.std;
        const streamReplaySafe = Support.streamReplaySafe;
        const streamSucceeded = Support.streamSucceeded;
        const traceRouteFailure = Support.traceRouteFailure;
        const types = Support.types;
        const unsafeNoRetryReason = Support.unsafeNoRetryReason;
        const wait_for_recovery_deadline = Support.wait_for_recovery_deadline;

        pub noinline fn recover_transport(t: *State.Turn, s: *State.Step, a: *State.Attempt, err: anyerror) anyerror!Flow {
            observe_parent_delivery(
                &s.parent_turn_delivery,
                t.deps,
                s.overlay_arena,
                a.gateway_delivery.load(),
            );
            runtime_assistant_stream.pushTokenProgressUpdate(&s.stream_ctx, t.summary_accumulator.finishTokenRequestWithoutUsage(a.gateway_delivery.load() == .possibly_sent)) catch |progress_err| {
                otel.log(.err, "agent", s.step_ctx, "token progress publication failed source=gateway_error err={s}", .{@errorName(progress_err)});
            };
            const cancel_requested = t.config.cancel_flag.load(.seq_cst);
            const consumed_attempts = t.semantic_attempt +
                @as(usize, @intFromBool(a.gateway_attempt_evidence.provider_admitted));
            const network_failure = a.gateway_attempt_evidence.network_failure;
            const cutoff_seconds: ?u64 = if (network_failure) |evidence| if (cancel_requested)
                null
            else
                gatewayCutoffSeconds(.{ .network = evidence }, &s.stream_ctx, a.gateway_wait_started_ms, io_mod.milliTimestamp()) else null;
            const failure_cause: model_response_recovery.FailureCause = if (cutoff_seconds != null)
                .gateway_cutoff
            else if (network_failure) |evidence|
                switch (evidence.cause) {
                    .transport_interrupted => .transport_interrupted,
                    .system_resumed => .system_resumed,
                    .connectivity_lost => .connectivity_lost,
                    .stream_stalled => .provider_stream_timeout,
                }
            else
                t.recovery_cause;
            const failure_diagnostic = if (cutoff_seconds) |seconds|
                gatewayCutoffDiagnostic(seconds)
            else
                types.ModelFailureDiagnostic.init(@errorName(err));
            t.latest_recovery_diagnostic = failure_diagnostic;
            if (recoveryPauseRequested(t.config)) {
                try persistRecoveryCheckpoint(
                    t.deps,
                    t.finalization,
                    t.job,
                    t.within_turn_suffix.items,
                    s.stream_ctx.interruption_source_or(""),
                    s.gateway_model,
                    t.selected_fast_mode,
                    t.route_fast_mode,
                    t.semantic_limit,
                    consumed_attempts,
                    false,
                    failure_cause,
                    .pause,
                    effectiveRecoveryToolEvidence(
                        t.preserved_tool_evidence,
                        null,
                        &s.stream_ctx,
                    ),
                    s.step_ctx,
                );
                try runtime_assistant_stream.flushAssistantStream(&s.stream_ctx);
                try finishRecoveryPaused(
                    t.deps,
                    t.finalization,
                    &s.stream_ctx,
                    t.arena,
                    &t.finish_trace,
                    failure_cause,
                    consumed_attempts,
                    t.semantic_limit,
                    pausedRequiredAction(effectiveRecoveryToolEvidence(
                        t.preserved_tool_evidence,
                        null,
                        &s.stream_ctx,
                    )),
                    failure_diagnostic,
                );
                t.pending_auto_retry_status = null;
                return .done;
            }
            const failure_progress = s.stream_ctx.streamed_output_bytes;
            if (t.recovery_started_at_ms == null) t.recovery_started_at_ms = io_mod.milliTimestamp();
            // Retry policy already distinguishes recoverable network failures
            // from local failures. A recoverable failure before delivery is not
            // evidence of a stalled response, even if it repeats. A failure that
            // may have reached the provider can stall at the same output offset.
            const stream_evidence = if (network_failure) |evidence|
                evidence.delivery != .definitely_unsent
            else
                true;
            const had_previous_progress = t.recovery_last_progress != null;
            if (stream_evidence) {
                if (t.recovery_last_progress != null and t.recovery_last_progress.? == failure_progress) {
                    t.recovery_no_progress_streak += 1;
                } else {
                    t.recovery_no_progress_streak = 0;
                }
                t.recovery_last_progress = failure_progress;
            }
            const progress_evidence: model_response_recovery.Progress = if (!stream_evidence)
                .unknown
            else if (t.recovery_no_progress_streak >= 2)
                .stalled
            else if (had_previous_progress)
                .advancing
            else
                .unknown;

            var recovery_decision = if (network_failure) |evidence|
                model_response_recovery.decide(.{
                    .cause = failure_cause,
                    .delivery = switch (evidence.delivery) {
                        .definitely_unsent => .definitely_unsent,
                        .possibly_sent => .possibly_sent,
                    },
                    .attempts = .{ .consumed = consumed_attempts, .limit = t.semantic_limit },
                    .pacing = t.retry_pacing,
                    .output = if (s.stream_ctx.interruption_source_or("").len > 0) .partial else .none,
                    .tool = effectiveRecoveryToolEvidence(
                        t.preserved_tool_evidence,
                        null,
                        &s.stream_ctx,
                    ),
                    .cancelled = cancel_requested,
                    .progress = progress_evidence,
                    .recovery_elapsed_ns = recoveryElapsedNs(t.recovery_started_at_ms),
                })
            else
                model_response_recovery.Decision{ .strategy = .stop };
            const replay_safe = network_failure != null and streamReplaySafe(&s.stream_ctx);
            // Configured codecs can reject tool_choice=none before
            // emitting a tool start. That is still a reconciliation
            // violation, not evidence that the uncertain tool settled.
            const reconciliation_tool_violation = t.recovery_strategy == .reconcile_tool and
                (s.stream_ctx.saw_tool_start or err == error.UnexpectedToolCall);
            if (reconciliation_tool_violation) {
                otel.event(
                    .err,
                    "agent",
                    "uncertain_provider_tool_rejected",
                    s.step_ctx,
                    "tool_choice=none err={s}",
                    .{@errorName(err)},
                );
                recovery_decision = .{
                    .strategy = .pause,
                    .required_action = .inspect_uncertain_tool,
                };
            }
            const will_auto_retry = recovery_decision.autoRecovers();
            otel.event(
                .err,
                "gateway",
                "stream_error",
                s.step_ctx,
                "err={s} cancel_requested={s} provider_attempts={d}/{d} saw_content={s} saw_tool_start={s} saw_provider_tool_start={s} recovery={s} replay_safe={s} retry={s} rejected_event={s}",
                .{
                    @errorName(err),
                    if (cancel_requested) "true" else "false",
                    consumed_attempts,
                    t.semantic_limit,
                    if (s.stream_ctx.saw_visible_text) "true" else "false",
                    if (s.stream_ctx.saw_tool_start) "true" else "false",
                    if (s.stream_ctx.saw_provider_tool_start) "true" else "false",
                    @tagName(recovery_decision.strategy),
                    if (replay_safe) "true" else "false",
                    if (will_auto_retry) "true" else "false",
                    if (a.gateway_attempt_evidence.rejected_event) |rejected| rejected.kind else "none",
                },
            );
            if (t.stop_state.retained_candidate != null) {
                try copyLatestStopPartial(
                    t.arena,
                    t.stop_state,
                    s.stream_ctx.accepted_source(),
                );
            }
            try persistRecoveryCheckpoint(
                t.deps,
                t.finalization,
                t.job,
                t.within_turn_suffix.items,
                s.stream_ctx.interruption_source_or(""),
                s.gateway_model,
                t.selected_fast_mode,
                t.route_fast_mode,
                t.semantic_limit,
                consumed_attempts,
                false,
                failure_cause,
                recovery_decision.strategy,
                effectiveRecoveryToolEvidence(
                    t.preserved_tool_evidence,
                    null,
                    &s.stream_ctx,
                ),
                s.step_ctx,
            );
            const auto_retry_status_published = will_auto_retry;
            var retry_deadline: ?std.Io.Clock.Timestamp = null;
            if (auto_retry_status_published) {
                retry_deadline = try pushAutoRetryStatus(
                    t.deps,
                    consumed_attempts,
                    t.semantic_limit,
                    failure_cause,
                    recovery_decision,
                    failure_diagnostic,
                );
            }
            const delay_completed = !will_auto_retry or wait_for_recovery_deadline(
                t.config.cancel_flag,
                t.config.recovery_pause_flag,
                retry_deadline.?,
                s.step_ctx,
            );
            if (recoveryPauseRequested(t.config)) {
                try persistRecoveryCheckpoint(
                    t.deps,
                    t.finalization,
                    t.job,
                    t.within_turn_suffix.items,
                    s.stream_ctx.interruption_source_or(""),
                    s.gateway_model,
                    t.selected_fast_mode,
                    t.route_fast_mode,
                    t.semantic_limit,
                    consumed_attempts,
                    false,
                    failure_cause,
                    .pause,
                    effectiveRecoveryToolEvidence(
                        t.preserved_tool_evidence,
                        null,
                        &s.stream_ctx,
                    ),
                    s.step_ctx,
                );
                try runtime_assistant_stream.flushAssistantStream(&s.stream_ctx);
                try finishRecoveryPaused(
                    t.deps,
                    t.finalization,
                    &s.stream_ctx,
                    t.arena,
                    &t.finish_trace,
                    failure_cause,
                    consumed_attempts,
                    t.semantic_limit,
                    pausedRequiredAction(effectiveRecoveryToolEvidence(
                        t.preserved_tool_evidence,
                        null,
                        &s.stream_ctx,
                    )),
                    failure_diagnostic,
                );
                return .done;
            }
            if (cancel_requested or !delay_completed) {
                runtime_telemetry.traceCancelObserved(s.step_ctx, false);
                try s.stream_ctx.finish_code_action(.failed);
                try clearAutoRetryStatusIfNeeded(
                    t.deps,
                    t.recovery_strategy != null or auto_retry_status_published,
                );
                t.pending_auto_retry_status = null;
                try s.stream_ctx.provisional_statuses.finishTrackedCancelled(
                    t.deps,
                    s.stream_ctx.alloc,
                    t.arena,
                    t.turn_id,
                );
                const interruption_source = s.stream_ctx.interruption_source_or("");
                try runtime_assistant_stream.flushAssistantStream(&s.stream_ctx);
                clearRecoveryCheckpointOnUserCancel(t.deps);
                try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, interruption_source, null, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                t.finish_trace.finish("interrupted");
                return .done;
            }
            if (will_auto_retry) {
                std.debug.assert(t.pending_auto_retry_status == null);
                t.pending_auto_retry_status = auto_retry_status(
                    consumed_attempts + 1,
                    t.semantic_limit,
                    failure_cause,
                    recovery_decision.strategy,
                    inFlightDelaySeconds(recovery_decision.delay_ns),
                    null,
                    failure_diagnostic,
                );
                t.preserved_tool_evidence = effectiveRecoveryToolEvidence(
                    t.preserved_tool_evidence,
                    null,
                    &s.stream_ctx,
                );
                t.recovery_strategy = recovery_decision.strategy;
                t.recovery_cause = failure_cause;
                t.retry_pacing = recovery_decision.next_pacing;
                if (t.recovery_strategy == .regenerate_tool) {
                    s.recovery_has_unexecuted_tool_start = true;
                }
                t.semantic_attempt = consumed_attempts;
                s.reset_stream_for_next_attempt = true;
                return .retry_attempt;
            }
            if (recovery_decision.strategy == .pause) {
                try runtime_assistant_stream.flushAssistantStream(&s.stream_ctx);
                try finishRecoveryPaused(
                    t.deps,
                    t.finalization,
                    &s.stream_ctx,
                    t.arena,
                    &t.finish_trace,
                    failure_cause,
                    consumed_attempts,
                    t.semantic_limit,
                    recoveryRequiredAction(recovery_decision.required_action),
                    failure_diagnostic,
                );
                return .done;
            }
            if (recovery_decision.required_action == .surface_stall) {
                try runtime_assistant_stream.flushAssistantStream(&s.stream_ctx);
                try finishRecoveryStalled(
                    t.deps,
                    t.finalization,
                    &s.stream_ctx,
                    t.arena,
                    &t.finish_trace,
                    failure_cause,
                    consumed_attempts,
                    t.semantic_limit,
                    failure_diagnostic,
                );
                restorePromptAfterTerminalFailure(t.deps, t.job, t.config);
                return .done;
            }
            if (network_failure != null) {
                const exhausted_retryable =
                    s.stream_ctx.interruption_source_or("").len == 0 and
                    !s.stream_ctx.saw_provider_tool_start and
                    consumed_attempts >= t.semantic_limit;
                if (replay_safe or exhausted_retryable) {
                    try pushRouteRecoveryStatus(t.deps, .{
                        .kind = .terminal_provider_error,
                        .failed_attempt = consumed_attempts,
                        .attempt_limit = t.semantic_limit,
                        .cause = checkpointCause(failure_cause),
                        .required_action = recoveryRequiredAction(recovery_decision.required_action),
                        .diagnostic = failure_diagnostic,
                    });
                    t.pending_auto_retry_status = null;
                    restorePromptAfterTerminalFailure(t.deps, t.job, t.config);
                } else {
                    try pushUnsafeNoRetryStatus(
                        t.deps,
                        if (s.stream_ctx.saw_tool_start)
                            .tool_start
                        else
                            .assistant_output,
                        failure_diagnostic,
                    );
                    restorePromptAfterTerminalFailure(t.deps, t.job, t.config);
                }
            } else if (t.semantic_attempt > 0) {
                try pushRouteRecoveryStatus(t.deps, .{
                    .kind = .terminal_provider_error,
                    .failed_attempt = consumed_attempts,
                    .attempt_limit = t.semantic_limit,
                    .cause = checkpointCause(failure_cause),
                    .required_action = recoveryRequiredAction(recovery_decision.required_action),
                    .diagnostic = failure_diagnostic,
                });
                t.pending_auto_retry_status = null;
                restorePromptAfterTerminalFailure(t.deps, t.job, t.config);
            }
            try runtime_assistant_stream.flushAssistantStream(&s.stream_ctx);
            const failed_assistant_source = s.stream_ctx.interruption_source_or("");
            if (t.stop_state.retained_candidate != null) {
                try copyLatestStopPartial(
                    t.arena,
                    t.stop_state,
                    failed_assistant_source,
                );
            }
            if (!s.recovery_has_unexecuted_tool_start and
                s.stream_ctx.saw_tool_start and
                !s.stream_ctx.saw_provider_tool_start)
            {
                try s.stream_ctx.provisional_statuses.finishUnmatchedRecoveryStarts(
                    t.deps,
                    s.stream_ctx.alloc,
                    t.arena,
                    t.turn_id,
                    &.{},
                );
            }
            if (std.mem.trim(u8, failed_assistant_source, " \t\r\n").len > 0) {
                if (t.stop_state.retained_candidate == null) {
                    try s.stream_ctx.finish_code_action(.failed);
                    try runtime_interruption.persistFailedPartialTurnOnce(
                        t.deps,
                        t.finalization,
                        t.job,
                        failed_assistant_source,
                        &t.interrupted_persisted,
                        s.step_ctx,
                        t.within_turn_suffix.items,
                        &t.stop_state.terminal_materializing,
                    );
                }
            }
            return err;
        }

        pub noinline fn recover_http(t: *State.Turn, s: *State.Step, a: *State.Attempt) anyerror!Flow {
            if (a.response_failure) |failure| if (isRetryableModelFailure(failure.kind)) {
                const cutoff_seconds = gatewayCutoffSeconds(
                    .{ .http = failure },
                    &s.stream_ctx,
                    a.gateway_wait_started_ms,
                    io_mod.milliTimestamp(),
                );
                const cause: model_response_recovery.FailureCause = if (failure.kind == .rate_limited)
                    .rate_limited
                else if (cutoff_seconds != null)
                    .gateway_cutoff
                else
                    .provider_unavailable;
                const diagnostic = if (cutoff_seconds) |seconds|
                    gatewayCutoffDiagnostic(seconds)
                else
                    try httpFailureDiagnostic(
                        t.arena,
                        failureStatus(failure),
                        failure.detail orelse "",
                    );
                t.latest_recovery_diagnostic = diagnostic;
                const route_changed = disableFastRouteAfterFailure(
                    &t.route_fast_mode,
                    &s.gateway_model,
                    t.job.model,
                    cause,
                    streamReplaySafe(&s.stream_ctx),
                    s.step_ctx,
                );
                // HTTP-status failures (5xx, 429) carry no stream progress, so
                // they are exempt from the no-progress detector and keep
                // retrying patiently. The billable retry window still applies:
                // past it, the cadence throttles instead of hammering.
                if (t.recovery_started_at_ms == null) t.recovery_started_at_ms = io_mod.milliTimestamp();
                const recovery_elapsed_ns = recoveryElapsedNs(t.recovery_started_at_ms).?;
                const decision = model_response_recovery.decide(.{
                    .cause = cause,
                    .delivery = .possibly_sent,
                    .attempts = .{ .consumed = t.semantic_attempt + 1, .limit = t.semantic_limit },
                    .pacing = t.retry_pacing,
                    .output = if (s.stream_ctx.interruption_source_or("").len > 0) .partial else .none,
                    .tool = effectiveRecoveryToolEvidence(
                        t.preserved_tool_evidence,
                        a.response_completion,
                        &s.stream_ctx,
                    ),
                    .retry_after_seconds = failure.retry_after_seconds,
                    .cancelled = t.config.cancel_flag.load(.seq_cst),
                    .recovery_elapsed_ns = recovery_elapsed_ns,
                });
                if (decision.strategy == .pause) {
                    try persistRecoveryCheckpoint(
                        t.deps,
                        t.finalization,
                        t.job,
                        t.within_turn_suffix.items,
                        s.stream_ctx.interruption_source_or(""),
                        s.gateway_model,
                        t.selected_fast_mode,
                        t.route_fast_mode,
                        t.semantic_limit,
                        t.semantic_attempt + 1,
                        false,
                        cause,
                        .pause,
                        effectiveRecoveryToolEvidence(
                            t.preserved_tool_evidence,
                            a.response_completion,
                            &s.stream_ctx,
                        ),
                        s.step_ctx,
                    );
                    try runtime_assistant_stream.flushAssistantStream(&s.stream_ctx);
                    try finishRecoveryPaused(
                        t.deps,
                        t.finalization,
                        &s.stream_ctx,
                        t.arena,
                        &t.finish_trace,
                        cause,
                        t.semantic_attempt + 1,
                        t.semantic_limit,
                        recoveryRequiredAction(decision.required_action),
                        diagnostic,
                    );
                    return .done;
                }
                if (decision.required_action == .surface_stall) {
                    try runtime_assistant_stream.flushAssistantStream(&s.stream_ctx);
                    try finishRecoveryStalled(
                        t.deps,
                        t.finalization,
                        &s.stream_ctx,
                        t.arena,
                        &t.finish_trace,
                        cause,
                        t.semantic_attempt + 1,
                        t.semantic_limit,
                        diagnostic,
                    );
                    restorePromptAfterTerminalFailure(t.deps, t.job, t.config);
                    return .done;
                }
                if (decision.reserve_provider_attempt) {
                    if (route_changed) {
                        try persistRecoveryCheckpoint(
                            t.deps,
                            t.finalization,
                            t.job,
                            t.within_turn_suffix.items,
                            s.stream_ctx.interruption_source_or(""),
                            s.gateway_model,
                            t.selected_fast_mode,
                            t.route_fast_mode,
                            t.semantic_limit,
                            t.semantic_attempt + 1,
                            false,
                            cause,
                            decision.strategy,
                            effectiveRecoveryToolEvidence(
                                t.preserved_tool_evidence,
                                a.response_completion,
                                &s.stream_ctx,
                            ),
                            s.step_ctx,
                        );
                    }
                    const retry_deadline = try pushAutoRetryStatus(
                        t.deps,
                        t.semantic_attempt + 1,
                        t.semantic_limit,
                        cause,
                        decision,
                        diagnostic,
                    );
                    if (wait_for_recovery_deadline(t.config.cancel_flag, null, retry_deadline, s.step_ctx)) {
                        std.debug.assert(t.pending_auto_retry_status == null);
                        t.pending_auto_retry_status = auto_retry_status(
                            t.semantic_attempt + 2,
                            t.semantic_limit,
                            cause,
                            decision.strategy,
                            inFlightDelaySeconds(decision.delay_ns),
                            null,
                            diagnostic,
                        );
                        t.preserved_tool_evidence = effectiveRecoveryToolEvidence(
                            t.preserved_tool_evidence,
                            a.response_completion,
                            &s.stream_ctx,
                        );
                        s.stream_result.deinit(t.arena);
                        s.stream_result_set = false;
                        t.semantic_attempt += 1;
                        t.recovery_strategy = decision.strategy;
                        t.recovery_cause = cause;
                        t.retry_pacing = decision.next_pacing;
                        s.reset_stream_for_next_attempt = true;
                        return .retry_attempt;
                    }
                    if (t.config.cancel_flag.load(.seq_cst)) {
                        runtime_telemetry.traceCancelObserved(s.step_ctx, false);
                        try s.stream_ctx.finish_code_action(.failed);
                        try clearAutoRetryStatusIfNeeded(t.deps, true);
                        try finishPendingCancelledCalls(
                            t.deps,
                            &s.stream_ctx.provisional_statuses,
                            s.stream_ctx.alloc,
                            t.arena,
                            t.config,
                            t.turn_id,
                            a.response_completion.tool_calls,
                            s.advertised_dynamic_tool_names,
                        );
                        const interruption_source = s.stream_ctx.interruption_source_or("");
                        clearRecoveryCheckpointOnUserCancel(t.deps);
                        try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, interruption_source, null, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                        t.finish_trace.finish("interrupted");
                        return .done;
                    }
                }
                if (cause == .gateway_cutoff and decision.strategy == .stop and !t.config.cancel_flag.load(.seq_cst)) {
                    try pushRouteRecoveryStatus(t.deps, .{
                        .kind = .terminal_provider_error,
                        .failed_attempt = t.semantic_attempt + 1,
                        .attempt_limit = t.semantic_limit,
                        .cause = .gateway_cutoff,
                        .required_action = recoveryRequiredAction(decision.required_action),
                        .diagnostic = diagnostic,
                    });
                    t.pending_auto_retry_status = null;
                    restorePromptAfterTerminalFailure(t.deps, t.job, t.config);
                }
            };
            return .proceed;
        }

        pub noinline fn recover_completion(t: *State.Turn, s: *State.Step, a: *State.Attempt) anyerror!Flow {
            var attempt_failure_diagnostic: ?types.ModelFailureDiagnostic = null;
            if (streamSucceeded(s.stream_result) and
                (a.attempt_disposition == .interrupted or
                    a.attempt_disposition == .provider_failure))
            {
                const finish_reason = a.attempt_completion.finish_reason;
                const cause: model_response_recovery.FailureCause = if (a.attempt_completion.provider_failure_cause == .gateway_stream_timeout)
                    .provider_stream_timeout
                else if (a.attempt_completion.provider_failure_cause == .rate_limited)
                    .rate_limited
                else if (a.attempt_disposition == .interrupted)
                    .response_interrupted
                else if (finish_reason.? == .content_filter)
                    .content_filter
                else
                    .provider_unavailable;
                const diagnostic = try providerCompletionDiagnostic(
                    t.arena,
                    a.attempt_completion,
                    defaultRecoveryDiagnosticText(cause),
                );
                attempt_failure_diagnostic = diagnostic;
                t.latest_recovery_diagnostic = diagnostic;
                const non_retryable = a.attempt_completion.provider_failure_cause == .non_retryable;
                // Interrupted streams and provider-error completions carry
                // progress evidence; bare HTTP status failures (5xx, 429) and
                // gateway timeout metadata are exempt from the stall detector.
                const failure_progress = s.stream_ctx.streamed_output_bytes;
                const track_progress = cause == .response_interrupted or
                    (a.attempt_disposition == .provider_failure and cause == .provider_unavailable);
                if (track_progress) {
                    if (t.recovery_started_at_ms == null) t.recovery_started_at_ms = io_mod.milliTimestamp();
                    if (t.recovery_last_progress != null and t.recovery_last_progress.? == failure_progress) {
                        t.recovery_no_progress_streak += 1;
                    } else {
                        t.recovery_no_progress_streak = 0;
                    }
                    t.recovery_last_progress = failure_progress;
                }
                const decision = if (non_retryable)
                    model_response_recovery.Decision{ .strategy = .stop, .required_action = .change_request }
                else
                    model_response_recovery.decide(.{
                        .cause = cause,
                        .delivery = .possibly_sent,
                        .attempts = .{ .consumed = t.semantic_attempt + 1, .limit = t.semantic_limit },
                        .pacing = t.retry_pacing,
                        .output = if (a.partial_assistant.len > 0) .partial else .none,
                        .tool = effectiveRecoveryToolEvidence(
                            t.preserved_tool_evidence,
                            a.attempt_completion,
                            &s.stream_ctx,
                        ),
                        .cancelled = t.config.cancel_flag.load(.seq_cst),
                        .progress = if (track_progress and t.recovery_no_progress_streak >= 2)
                            .stalled
                        else
                            .unknown,
                        .recovery_elapsed_ns = recoveryElapsedNs(t.recovery_started_at_ms),
                    });
                if (a.attempt_disposition == .provider_failure or
                    a.attempt_completion.provider_failure_cause == .gateway_stream_timeout)
                {
                    traceRouteFailure(
                        s.step_ctx,
                        t.job.model,
                        s.gateway_model,
                        t.route_fast_mode,
                        t.semantic_attempt + 1,
                        t.semantic_limit,
                        a.attempt_completion,
                        &s.stream_ctx,
                        decision.reserve_provider_attempt,
                    );
                }
                const route_changed = !non_retryable and disableFastRouteAfterFailure(
                    &t.route_fast_mode,
                    &s.gateway_model,
                    t.job.model,
                    cause,
                    providerFailureReplaySafe(a.attempt_completion, &s.stream_ctx),
                    s.step_ctx,
                );
                if (decision.strategy == .pause) {
                    try persistRecoveryCheckpoint(
                        t.deps,
                        t.finalization,
                        t.job,
                        t.within_turn_suffix.items,
                        a.partial_assistant,
                        s.gateway_model,
                        t.selected_fast_mode,
                        t.route_fast_mode,
                        t.semantic_limit,
                        t.semantic_attempt + 1,
                        false,
                        cause,
                        .pause,
                        effectiveRecoveryToolEvidence(
                            t.preserved_tool_evidence,
                            a.attempt_completion,
                            &s.stream_ctx,
                        ),
                        s.step_ctx,
                    );
                    try finishRecoveryPaused(
                        t.deps,
                        t.finalization,
                        &s.stream_ctx,
                        t.arena,
                        &t.finish_trace,
                        cause,
                        t.semantic_attempt + 1,
                        t.semantic_limit,
                        recoveryRequiredAction(decision.required_action),
                        diagnostic,
                    );
                    return .done;
                }
                if (decision.required_action == .surface_stall) {
                    try runtime_assistant_stream.flushAssistantStream(&s.stream_ctx);
                    try finishRecoveryStalled(
                        t.deps,
                        t.finalization,
                        &s.stream_ctx,
                        t.arena,
                        &t.finish_trace,
                        cause,
                        t.semantic_attempt + 1,
                        t.semantic_limit,
                        diagnostic,
                    );
                    restorePromptAfterTerminalFailure(t.deps, t.job, t.config);
                    return .done;
                }
                const decision_auto_recovers = decision.autoRecovers();
                if (decision_auto_recovers) {
                    if (route_changed and decision.reserve_provider_attempt) {
                        try persistRecoveryCheckpoint(
                            t.deps,
                            t.finalization,
                            t.job,
                            t.within_turn_suffix.items,
                            a.partial_assistant,
                            s.gateway_model,
                            t.selected_fast_mode,
                            t.route_fast_mode,
                            t.semantic_limit,
                            t.semantic_attempt + 1,
                            false,
                            cause,
                            decision.strategy,
                            effectiveRecoveryToolEvidence(
                                t.preserved_tool_evidence,
                                a.attempt_completion,
                                &s.stream_ctx,
                            ),
                            s.step_ctx,
                        );
                    }
                    const retry_deadline = try pushAutoRetryStatus(
                        t.deps,
                        t.semantic_attempt + 1,
                        t.semantic_limit,
                        cause,
                        decision,
                        diagnostic,
                    );
                    if (wait_for_recovery_deadline(t.config.cancel_flag, null, retry_deadline, s.step_ctx)) {
                        std.debug.assert(t.pending_auto_retry_status == null);
                        t.pending_auto_retry_status = auto_retry_status(
                            t.semantic_attempt + 2,
                            t.semantic_limit,
                            cause,
                            decision.strategy,
                            inFlightDelaySeconds(decision.delay_ns),
                            null,
                            diagnostic,
                        );
                        t.preserved_tool_evidence = effectiveRecoveryToolEvidence(
                            t.preserved_tool_evidence,
                            a.attempt_completion,
                            &s.stream_ctx,
                        );
                        // Probes and connectivity waits are not provider
                        // attempts: nothing billable was sent.
                        if (decision.reserve_provider_attempt) t.semantic_attempt += 1;
                        t.recovery_strategy = decision.strategy;
                        t.recovery_cause = cause;
                        t.retry_pacing = decision.next_pacing;
                        if (decision.strategy == .regenerate_tool) {
                            s.recovery_has_unexecuted_tool_start = true;
                        }
                        s.reset_stream_for_next_attempt = true;
                        return .retry_attempt;
                    }
                    if (t.config.cancel_flag.load(.seq_cst)) {
                        runtime_telemetry.traceCancelObserved(s.step_ctx, false);
                        try s.stream_ctx.finish_code_action(.failed);
                        try clearAutoRetryStatusIfNeeded(t.deps, true);
                        try finishPendingCancelledCalls(
                            t.deps,
                            &s.stream_ctx.provisional_statuses,
                            s.stream_ctx.alloc,
                            t.arena,
                            t.config,
                            t.turn_id,
                            a.attempt_completion.tool_calls,
                            s.advertised_dynamic_tool_names,
                        );
                        clearRecoveryCheckpointOnUserCancel(t.deps);
                        try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, a.partial_assistant, null, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                        t.finish_trace.finish("interrupted");
                        return .done;
                    }
                }
            }
            if (streamSucceeded(s.stream_result) and a.attempt_disposition == .provider_failure) {
                const finish_reason = a.attempt_completion.finish_reason.?;
                const diagnostic = attempt_failure_diagnostic.?;
                const replay_safe = providerFailureReplaySafe(a.attempt_completion, &s.stream_ctx);
                otel.event(.err, "agent", "provider_completion_failed", s.step_ctx, "finish_reason={s} content_bytes={d} tool_call_count={d}", .{
                    finish_reason.label(),
                    completionContentBytes(a.attempt_completion),
                    a.attempt_completion.tool_calls.len,
                });
                if (a.attempt_completion.provider_failure_cause == .non_retryable) {
                    try t.deps.push_system_notice(t.deps.ctx, diagnostic.view());
                    restorePromptAfterTerminalFailure(t.deps, t.job, t.config);
                    const failed_assistant_source = s.stream_ctx.interruption_source_or("");
                    if (t.stop_state.retained_candidate == null and
                        std.mem.trim(u8, failed_assistant_source, " \t\r\n").len > 0)
                    {
                        try s.stream_ctx.finish_code_action(.failed);
                        try runtime_interruption.persistFailedPartialTurnOnce(
                            t.deps,
                            t.finalization,
                            t.job,
                            failed_assistant_source,
                            &t.interrupted_persisted,
                            s.step_ctx,
                            t.within_turn_suffix.items,
                            &t.stop_state.terminal_materializing,
                        );
                    }
                } else if (finish_reason == .provider_error) {
                    if (replay_safe) {
                        try pushTerminalProviderFailureStatus(
                            t.deps,
                            t.semantic_attempt + 1,
                            t.semantic_limit,
                            a.attempt_completion,
                            diagnostic,
                        );
                    } else {
                        try pushUnsafeNoRetryStatus(
                            t.deps,
                            unsafeNoRetryReason(a.attempt_completion, &s.stream_ctx),
                            diagnostic,
                        );
                    }
                    restorePromptAfterTerminalFailure(t.deps, t.job, t.config);
                }

                if (finish_reason == .content_filter) {
                    try pushTerminalProviderFailureStatus(
                        t.deps,
                        t.semantic_attempt + 1,
                        t.semantic_limit,
                        a.attempt_completion,
                        diagnostic,
                    );
                    if (t.deps.request_route_recovery) |recover| {
                        const decision = try recover(t.deps.ctx, t.arena, .{
                            .locale = t.deps.locale,
                            .selected_model = t.job.model,
                            .route_model = s.gateway_model,
                            .fast_mode = t.route_fast_mode,
                            .replay_safe = false,
                            .finish_reason = finish_reason,
                            .semantic_attempts = t.semantic_attempt + 1,
                            .provider_failure_detail = a.attempt_completion.provider_failure_detail,
                        });
                        otel.event(.info, "agent", "route_recovery_decision", s.step_ctx, "decision={s} replay_safe=false", .{@tagName(decision)});
                        switch (decision) {
                            .switch_model, .cancel => {
                                t.finish_trace.finish("route_recovery_stopped");
                                return error.RouteRecoveryStopped;
                            },
                            .disable_fast => {},
                        }
                    }
                }
                t.finish_trace.finish(if (finish_reason == .provider_error) "provider_error" else "content_filter");
                return error.ModelError;
            }
            return .proceed;
        }
    };
}
