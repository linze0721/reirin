//! Agent-loop phases. State is borrowed from the enclosing turn/step/batch.
//! Cleanup stays with its original owner; Flow carries only cross-phase jumps.
const state_module = @import("prompt_loop_state.zig");
const prompt_loop_provider = @import("prompt_loop_provider.zig");
const prompt_loop_response = @import("prompt_loop_response.zig");
const prompt_loop_tools = @import("prompt_loop_tools.zig");
const assembly_fingerprint = @import("assembly_fingerprint.zig");

pub fn Phases(comptime Support: type) type {
    return struct {
        const State = state_module.State(Support);
        const Flow = state_module.Flow;
        const ChatMessage = Support.ChatMessage;
        const HistoryProjectionCache = Support.HistoryProjectionCache;
        const agent_steps = Support.agent_steps;
        const appendPreparedParentTurnContext = Support.appendPreparedParentTurnContext;
        const auto_classifier_context = Support.auto_classifier_context;
        const build_provider_prompt_with_response_language_control = Support.build_provider_prompt_with_response_language_control;
        const clearRecoveryCheckpointOnUserCancel = Support.clearRecoveryCheckpointOnUserCancel;
        const clear_deferred_retry_status = Support.clear_deferred_retry_status;
        const code_action_runtime = Support.code_action_runtime;
        const context_contract = Support.context_contract;
        const otel = Support.otel;
        const finishFailedTurnWithNotice = Support.finishFailedTurnWithNotice;
        const finish_steering_handoff = Support.finish_steering_handoff;
        const image_attachments = Support.image_attachments;
        const latestCompactionCount = Support.latestCompactionCount;
        const observe_steering_boundary = Support.observe_steering_boundary;
        const recoverySelectionChanged = Support.recoverySelectionChanged;
        const restoredConsumedAttempts = Support.restoredConsumedAttempts;
        const restoredRecoveryCause = Support.restoredRecoveryCause;
        const restoredRecoveryStrategy = Support.restoredRecoveryStrategy;
        const restoredRecoveryToolEvidence = Support.restoredRecoveryToolEvidence;
        const runtime_assistant_stream = Support.runtime_assistant_stream;
        const runtime_context_deltas = Support.runtime_context_deltas;
        const runtime_gateway_step = Support.runtime_gateway_step;
        const runtime_interruption = Support.runtime_interruption;
        const runtime_telemetry = Support.runtime_telemetry;
        const runtime_tool_presentation = Support.runtime_tool_presentation;
        const semanticAttemptLimit = Support.semanticAttemptLimit;
        const settle_deferred_tool_starts = Support.settle_deferred_tool_starts;
        const shouldRejectRecoveryAuthority = Support.shouldRejectRecoveryAuthority;
        const std = Support.std;

        pub fn run(t: *State.Turn) anyerror!Flow {
            t.ask_model_turn = @import("ask_model_executor.zig").AskModelTurn.init(t.deps.usage_allocator, t.agent);
            defer t.ask_model_turn.deinit();
            t.code_kernel = null;
            defer if (t.code_kernel) |*kernel| kernel.deinit();
            if (t.config.tool_call_mode == .code and !code_action_runtime.supported(t.config.code_language)) {
                const notice = try std.fmt.allocPrint(t.arena, "Code tool mode is unavailable on this host: embedded {s} is unsupported. Select native tool mode.", .{t.config.code_language.displayName()});
                try t.deps.push_system_notice(t.deps.ctx, notice);
                return error.CodeModeUnsupported;
            }
            t.agent.clearCotReviews();
            if (t.job.recovery_checkpoint) |checkpoint| {
                try t.agent.restoreCotReviews(checkpoint.execution.cot_reviews);
            }
            t.history_projection_cache = HistoryProjectionCache.init(std.heap.c_allocator);
            defer t.history_projection_cache.deinit();
            t.request_capabilities = t.initial_request_capabilities;
            t.tool_image_capabilities_resolved = false;
            t.stable_prefix = t.stable_prefix_ptr.*;
            defer t.stable_prefix_ptr.* = t.stable_prefix;
            t.history_messages = t.history_messages_ptr.*;
            t.within_turn_suffix = t.within_turn_suffix_ptr.*;
            defer t.within_turn_suffix_ptr.* = t.within_turn_suffix;
            t.code_kernel_restarted = for (t.within_turn_suffix.items) |message| {
                if (code_action_runtime.recordKind(message) != null) break true;
            } else false;
            t.local_grants = t.local_grants_ptr.*;
            defer t.local_grants_ptr.* = t.local_grants;
            t.turn_file_mutation_denials = .{};
            defer t.turn_file_mutation_denials.deinit(t.arena);
            t.turn_review_cache = .{};
            defer t.turn_review_cache.deinit(t.arena);
            t.terminal_validation_retry = .{};
            defer t.terminal_validation_retry.deinit(t.arena);
            t.malformed_arguments_retry = .{};
            t.repeated_tool_failure = .{};
            t.repeated_failure_reminder = null;
            t.active_compaction_handoff = null;
            t.had_workspace_work = false;
            t.locked_computer_config = null;
            t.active_compaction_history_tail = &.{};
            t.compaction_history = t.job.history;
            t.compacted_suffix_len = 0;
            t.compacted_suffix_replay_strip_end = 0;
            t.compaction_count = latestCompactionCount(t.job.history);
            // Request-token calibration lives on the agent so the first request of a
            // new turn still calibrates from the previous turn's exact usage.
            t.completed_tool_names = t.completed_tool_names_ptr.*;
            defer t.completed_tool_names_ptr.* = t.completed_tool_names;
            t.context_delivery_state = if (t.deps.context_enabled)
                try context_contract.DeliveryState.initFromSnapshot(t.arena, t.job.context_snapshot)
            else
                .{};
            defer t.context_delivery_state.deinit(t.arena);
            t.root_user_intent_context = switch (t.config.origin) {
                .subagent => if (t.config.current_prompt_is_root_authority)
                    try auto_classifier_context.buildRootUserContextFromVerifiedRequests(
                        t.arena,
                        t.job.prompt,
                        t.config.root_user_messages,
                        t.config.root_user_evidence_complete,
                    )
                else if (t.config.root_user_intent_context.len > 0)
                    t.config.root_user_intent_context
                else if (t.config.root_user_messages.len > 0)
                    try auto_classifier_context.buildRootUserContextFromVerifiedRequests(
                        t.arena,
                        t.config.root_user_messages[t.config.root_user_messages.len - 1],
                        t.config.root_user_messages,
                        t.config.root_user_evidence_complete,
                    )
                else
                    "",
                .root => if (t.job.root_user_intent_context.len > 0)
                    t.job.root_user_intent_context
                else
                    try auto_classifier_context.buildCanonicalRootUserContext(
                        t.arena,
                        t.job.prompt,
                        t.job.history,
                        t.job.host_continuation,
                    ),
            };
            t.active_api_key = t.job.api_key;
            t.summary_accumulator = t.summary_accumulator_ptr.*;
            defer t.summary_accumulator_ptr.* = t.summary_accumulator;
            t.finish_trace = t.finish_trace_ptr.*;
            defer t.finish_trace_ptr.* = t.finish_trace;
            t.interrupted_persisted = t.interrupted_persisted_ptr.*;
            defer t.interrupted_persisted_ptr.* = t.interrupted_persisted;
            // Code mode: a fenced `tools.call(` was already rejected this turn, so a
            // repeat is a deliberate example and ends the turn as final text.
            t.fenced_call_rejected = false;
            t.closeout_gate_dispatched = false;
            t.last_step_ctx = t.finish_trace.ctx;
            t.current_step_index = 0;
            t.last_tool_call_name = "none";
            t.last_tool_call_id = "none";
            t.last_gateway_message_count = t.stable_prefix.items.len + t.history_messages.items.len + 1;
            t.selected_dynamic_tools = .empty;
            t.frozen_removed_dynamic_tool_names = &.{};
            const initial_window_key: assembly_fingerprint.WindowKey = .{
                .provider = t.job.provider.label(),
                .model = t.job.model,
                .compaction_count = t.compaction_count,
            };
            if (t.agent.hasWindowMismatch(initial_window_key)) {
                // Provider/model switch or compaction between turns unfreezes
                // the previous window and drops removed-tool tombstones.
                t.agent.onCompactionBoundary();
            }
            if (t.agent.frozenToolWindowFor(initial_window_key)) |frozen_window| {
                try t.selected_dynamic_tools.ensureTotalCapacity(t.arena, t.agent.sent_dynamic_tools.items.len + frozen_window.initial_dynamic_tools.len);
                try t.agent.appendSentDynamicTools(t.arena, &t.selected_dynamic_tools);
                const delta = try frozen_window.reconcileInitialDynamicTools(
                    t.arena,
                    t.config.initial_dynamic_tools,
                    &t.selected_dynamic_tools,
                );
                t.frozen_removed_dynamic_tool_names = delta.removed_names;
                if (delta.anySuppressed()) {
                    t.agent.noteFrozenMutationSuppressed();
                    otel.event(
                        .warn,
                        "agent",
                        "prefix_freeze_dynamic_tools_reconciled",
                        t.finish_trace.ctx,
                        "removed={d} deferred_added={d} schema_or_desc_suppressed={} compaction_count={d}",
                        .{
                            delta.removed_names.len,
                            delta.deferred_added_names.len,
                            delta.schema_or_desc_suppressed,
                            t.compaction_count,
                        },
                    );
                }
                if (delta.deferred_added_names.len > 0) {
                    const newly_deferred = try t.agent.recordDeferredTools(t.arena, delta.deferred_added_names);
                    if (newly_deferred.len > 0 and t.capture_request == null) {
                        const joined = try std.mem.join(t.arena, ", ", newly_deferred);
                        const notice = try std.fmt.allocPrint(
                            t.arena,
                            "New tool declarations ({s}) will become available after the next compaction or model switch (tools[] frozen for current KV cache window).",
                            .{joined},
                        );
                        try t.deps.push_system_notice(t.deps.ctx, notice);
                    }
                }
            } else {
                try t.selected_dynamic_tools.ensureTotalCapacity(t.arena, t.agent.sent_dynamic_tools.items.len + t.config.initial_dynamic_tools.len);
                // Restored definitions lead in their original first-sent order;
                // newly selected tools must not move ahead of that cache prefix.
                try t.agent.appendSentDynamicTools(t.arena, &t.selected_dynamic_tools);
                initial_tools: for (t.config.initial_dynamic_tools) |tool| {
                    for (t.selected_dynamic_tools.items) |*existing| {
                        if (!std.mem.eql(u8, existing.name, tool.name)) continue;
                        existing.* = tool;
                        continue :initial_tools;
                    }
                    t.selected_dynamic_tools.appendAssumeCapacity(tool);
                }
            }
            t.current_user_effective = t.current_user_message;
            const initial_pending_image_ids = try t.arena.alloc(usize, t.job.images.len);
            for (t.job.images, 0..) |attachment, index| initial_pending_image_ids[index] = attachment.id;
            if (initial_pending_image_ids.len > 0) {
                try image_attachments.validate_image_ids(initial_pending_image_ids);
            }
            t.pending_image_ids = initial_pending_image_ids;
            t.active_presentation_group_id = null;
            const restored_attempts = if (t.job.recovery_checkpoint) |checkpoint|
                restoredConsumedAttempts(checkpoint)
            else
                0;
            t.selected_fast_mode = t.config.fast_mode;
            const selection_changed = if (t.job.recovery_checkpoint) |checkpoint|
                recoverySelectionChanged(checkpoint, t.job.provider, t.job.model, t.selected_fast_mode)
            else
                false;
            if (t.job.recovery_checkpoint) |checkpoint| {
                if (shouldRejectRecoveryAuthority(
                    checkpoint,
                    t.job.credential_source,
                )) {
                    return error.RecoveryCredentialAuthorityChanged;
                }
            }
            const restored_budget_exhausted = if (t.job.recovery_checkpoint) |checkpoint|
                !selection_changed and restored_attempts >= checkpoint.max_provider_attempts
            else
                false;
            t.semantic_limit = if (selection_changed or restored_budget_exhausted)
                semanticAttemptLimit(t.config.max_provider_attempts)
            else if (t.job.recovery_checkpoint) |checkpoint|
                checkpoint.max_provider_attempts
            else
                semanticAttemptLimit(t.config.max_provider_attempts);
            t.route_fast_mode = if (selection_changed)
                t.selected_fast_mode
            else if (t.job.recovery_checkpoint) |checkpoint|
                checkpoint.fast_mode
            else
                t.selected_fast_mode;
            t.fast_unavailable_notified = false;
            t.tool_image_strip_notified = false;
            t.semantic_attempt = if (selection_changed or restored_budget_exhausted)
                0
            else
                restored_attempts;
            t.retry_pacing = .idle;
            // Wall-clock state for autonomous recovery: when this turn entered
            // recovery (drives the billable-retry throttle), and the no-progress
            // detector that stops identical-failure restart loops.
            t.recovery_started_at_ms = null;
            t.recovery_last_progress = null;
            t.recovery_no_progress_streak = 0;
            t.recovery_strategy = if (t.job.recovery_checkpoint) |checkpoint|
                restoredRecoveryStrategy(checkpoint)
            else
                null;
            t.recovery_cause = if (t.job.recovery_checkpoint) |checkpoint|
                restoredRecoveryCause(checkpoint.cause)
            else
                .transport_interrupted;
            t.latest_recovery_diagnostic = null;
            t.pending_auto_retry_status = null;
            errdefer if (t.pending_auto_retry_status != null) clear_deferred_retry_status(t.deps);
            t.preserved_tool_evidence = if (t.job.recovery_checkpoint) |checkpoint|
                restoredRecoveryToolEvidence(checkpoint.tool_state)
            else
                .none;
            t.restore_recovery_source = t.job.recovery_checkpoint != null;
            if (t.finalization.recovery_checkpoint) |*checkpoint| {
                // Selection changes may reset the budget. Keep the suffix
                // boundary captured before setup could consume new steering.
                checkpoint.consumed_attempts = t.semantic_attempt;
                checkpoint.cause = t.recovery_cause;
                checkpoint.strategy = t.recovery_strategy;
                checkpoint.tool_evidence = t.preserved_tool_evidence;
            }
            t.step = 0;
            while (agent_steps.allowsStep(t.config.agent_step_limit, t.step)) : (t.step += 1) {
                var step_state: State.Step = .{};
                const s = &step_state;
                switch (try run_step(t, s)) {
                    .proceed => {},
                    .next_step => continue,
                    else => |flow| return flow,
                }
            }

            switch (try finish_step_limit(t)) {
                .proceed => {},
                else => |flow| return flow,
            }
            return .done;
        }

        pub fn run_step(t: *State.Turn, s: *State.Step) anyerror!Flow {
            t.current_step_index = t.step + 1;
            var step_parent = t.trace_ctx;
            step_parent.step_id = otel.nextStepId();
            var step_span = otel.startSpan("reirin.step", step_parent, .internal);
            defer step_span.end();
            var step_error: ?[]const u8 = null;
            defer if (step_error) |err| step_span.fail(err);
            step_span.attr("reirin.step.index", t.current_step_index);
            if (t.config.telemetry_steps) |steps| steps.* += 1;
            s.step_ctx = step_span.context();
            t.lifecycle.telemetry_ctx = s.step_ctx;
            defer s.finishToolPreparation();
            defer if (s.code_action_span) |*span| {
                span.attr("reirin.calls", s.code_action_calls);
                span.attr("reirin.outcome", s.code_action_outcome);
                if (!std.mem.eql(u8, s.code_action_outcome, "executed")) span.fail(s.code_action_error orelse "CodeActionFailed");
                span.end();
            };
            defer if (step_error) |err| {
                if (s.tool_prepare_span) |*span| span.fail(err);
                s.code_action_error = err;
            };
            // Report failures after the body unwinds, before the owning spans end.
            return run_step_inner(t, s) catch |err| {
                step_error = @errorName(err);
                return err;
            };
        }

        fn run_step_inner(t: *State.Turn, s: *State.Step) !Flow {
            const presentation_group_id = runtime_tool_presentation.presentationGroupForStep(
                t.active_presentation_group_id,
                t.turn_id,
                s.step_ctx.step_id,
            );
            t.last_step_ctx = s.step_ctx;
            if (t.config.cancel_flag.load(.seq_cst)) {
                if (t.capture_request != null) return error.Cancelled;
                runtime_telemetry.traceCancelObserved(s.step_ctx, false);
                clearRecoveryCheckpointOnUserCancel(t.deps);
                try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, null, null, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                t.finish_trace.finish("interrupted");
                return .done;
            }
            _ = t.overlay_arena_state.reset(.{ .retain_with_limit = 256 * 1024 });
            s.overlay_arena = t.overlay_arena_state.allocator();
            const steering_action = try observe_steering_boundary(
                t.deps,
                t.arena,
                s.overlay_arena,
                &t.within_turn_suffix,
                t.turn_id,
                t.config.origin,
                .model,
            );
            if (steering_action == .handoff) {
                try finish_steering_handoff(
                    t.deps,
                    t.finalization,
                    t.job,
                    t.completed_tool_names.items,
                    &t.interrupted_persisted,
                    s.step_ctx,
                    t.within_turn_suffix.items,
                    t.stop_state,
                    &t.finish_trace,
                );
                return .done;
            }
            // Reply-language reminders follow the captured turn configuration,
            // just like its response-language control.
            // Live settings changes apply together on the next turn.
            if (t.config.origin == .root and t.agent.noteResponseLanguage(t.config.language)) {
                const text = if (t.config.language.instruction()) |instruction|
                    try std.fmt.allocPrint(t.arena, "Language changed to {s}; this supersedes earlier Language guidance:\n\n{s}", .{ t.config.language.id(), instruction })
                else
                    "Language changed to auto; earlier Language guidance no longer applies.";
                const reminder_id = try std.fmt.allocPrint(t.arena, "response_language:{s}:{d}", .{ t.config.language.id(), t.turn_id });
                _ = try t.agent.recordHostReminder(.setting_change, text, reminder_id);
            }
            // The runtime overlay keeps its first-request bytes once the prefix
            // is pinned; a later change becomes a reminder drained just below.
            var runtime_overlay: std.ArrayList(ChatMessage) = .empty;
            if (t.config.forked_parent_prefix == null) {
                try t.deps.append_runtime_context(t.deps.ctx, s.overlay_arena, &runtime_overlay);
                try runtime_context_deltas.stabilizeRuntimeOverlay(t.agent, s.overlay_arena, &runtime_overlay);
            }
            // Host reminders recorded since the last request and pending child
            // deliveries join the tail here, so every earlier byte of the request
            // stays unchanged.
            _ = try t.agent.drainHostReminders(t.arena, &t.within_turn_suffix);
            s.parent_turn_delivery = try appendPreparedParentTurnContext(
                t.deps,
                t.arena,
                s.overlay_arena,
                t.job.history,
                &t.within_turn_suffix,
            );
            s.ephemeral_overlay = .empty;
            if (t.skills.explicit) |section| {
                if (section.text.len > 0) try s.ephemeral_overlay.append(s.overlay_arena, .{ .role = .system, .content = section.text });
            }
            try s.ephemeral_overlay.appendSlice(s.overlay_arena, runtime_overlay.items);
            s.provider_prompt = try build_provider_prompt_with_response_language_control(
                s.overlay_arena,
                t.stable_prefix.items,
                s.ephemeral_overlay.items,
                t.history_messages.items,
                t.current_user_effective,
                t.within_turn_suffix.items,
                t.config.origin,
                t.config.guide_response_language,
                t.active_compaction_handoff,
                t.active_compaction_history_tail,
                t.compacted_suffix_len,
                t.compacted_suffix_replay_strip_end,
                t.config.provider_capabilities.protocol,
            );
            s.gateway_instructions = s.provider_prompt.instructions;
            s.gateway_messages = s.provider_prompt.messages;
            const initial_decision_pending = t.recovery_strategy == .continue_after_confirmed_tool;
            t.last_gateway_message_count = s.gateway_instructions.items.len + s.gateway_messages.items.len +
                @intFromBool(initial_decision_pending);
            s.current_user_message_index = s.provider_prompt.current_user_index;
            otel.log(.info, "agent", s.step_ctx, "step start step={d} limit={d} messages={d}", .{ t.current_step_index, t.config.agent_step_limit, s.gateway_instructions.items.len + s.gateway_messages.items.len });
            otel.event(.info, "agent", "step_begin", s.step_ctx, "step_index={d} step_limit={d} gateway_messages={d}", .{ t.current_step_index, t.config.agent_step_limit, s.gateway_instructions.items.len + s.gateway_messages.items.len });

            s.stream_ctx = runtime_assistant_stream.StreamChunkContext{
                .hooks = t.deps,
                .telemetry_ctx = s.step_ctx,
                .markdown = .{ .locale = t.config.locale },
                .flush_assistant_stream_per_content_chunk = t.deps.flush_assistant_stream_per_content_chunk,
                .semantic_presentation = t.semantic_presentation,
                .token_progress = &t.summary_accumulator,
                .turn_id = t.turn_id,
                .step_id = s.step_ctx.step_id,
                .code_mode = t.config.tool_call_mode == .code,
                .code_language = t.config.code_language,
                .provisional_statuses = .{
                    .presentation_group_id = presentation_group_id,
                    .model_step_id = s.step_ctx.step_id,
                },
            };
            defer s.stream_ctx.deinit();
            defer s.stream_ctx.finish_code_action(.failed) catch |err| {
                otel.log(.err, "agent", s.step_ctx, "failed to settle code action card err={s}", .{@errorName(err)});
            };

            if (t.restore_recovery_source and t.capture_request == null) {
                const checkpoint = t.job.recovery_checkpoint.?;
                try s.stream_ctx.restoreRecoverySource(
                    checkpoint.assistant_source,
                    t.job.recovery_source_already_presented,
                );
                try s.stream_ctx.beginRecoveryAttempt();
                t.restore_recovery_source = false;
            }

            try runtime_gateway_step.ensureReadToolResultAdvertisedIfNeeded(
                s.overlay_arena,
                t.arena,
                t.deps.tool_registry,
                t.config.advertised_tool_names,
                t.history_messages.items,
                t.within_turn_suffix.items,
                &t.selected_dynamic_tools,
                t.agent,
            );
            _ = try runtime_gateway_step.snapshotDynamicTools(s.overlay_arena, t.arena, t.deps, &t.selected_dynamic_tools, t.agent);
            assembly_fingerprint.markRemovedDynamicToolsUnavailable(t.selected_dynamic_tools.items, t.frozen_removed_dynamic_tool_names);
            s.advertised_dynamic_tools = try t.arena.dupe(@import("../stream_provider.zig").DynamicFunctionTool, t.selected_dynamic_tools.items);
            try t.agent.rememberSentDynamicTools(s.advertised_dynamic_tools);
            s.advertised_dynamic_tool_names = try runtime_gateway_step.callableDynamicToolNames(t.arena, s.advertised_dynamic_tools);
            s.stream_result = undefined;
            s.stream_result_set = false;
            s.gateway_model = t.job.model;
            s.successful_gateway_model = "";
            s.successful_request_cost = null;
            s.successful_vision_route = .native_images;
            s.successful_vision_mode = .unavailable;
            s.reset_stream_for_next_attempt = false;
            s.assistant_prefill_recovery_used = false;
            s.request_rebuilt_since_attempt = false;
            s.context_overflow_recovery = .ready;
            s.recovery_has_unexecuted_tool_start = false;
            s.successful_recovery_strategy = null;
            defer {
                if (s.recovery_has_unexecuted_tool_start and t.finalization.outcome != .paused) {
                    settle_deferred_tool_starts(t.deps, &s.stream_ctx, t.arena, t.turn_id, t.config.cancel_flag);
                }
            }

            if (t.deps.turn_capture) |capture| capture.steps += 1;
            const provider_flow = prompt_loop_provider.Phases(Support).run_attempts(t, s) catch |err| {
                if (t.deps.turn_capture) |capture| {
                    const text = s.stream_ctx.accepted_source();
                    if (text.len != 0) try capture.recordText(text);
                }
                return err;
            };
            if (provider_flow != .proceed) {
                if (t.deps.turn_capture) |capture| {
                    const text = s.stream_ctx.accepted_source();
                    if (text.len != 0) try capture.recordText(text);
                }
                return provider_flow;
            }
            defer if (s.stream_result_set) s.stream_result.deinit(t.arena);

            switch (try prompt_loop_response.Phases(Support).accept_completion(t, s)) {
                .proceed => {},
                else => |flow| return flow,
            }

            switch (try prompt_loop_response.Phases(Support).finish_length_limited(t, s)) {
                .proceed => {},
                else => |flow| return flow,
            }

            s.code_action = null;
            defer if (s.code_action) |action| {
                s.code_action_calls = action.ordinal;
                s.code_action = null;
                if (!s.code_action_terminal) {
                    if (t.code_kernel) |*kernel| kernel.deinit();
                    t.code_kernel = null;
                    t.code_kernel_restarted = true;
                }
            };
            switch (try prompt_loop_response.Phases(Support).prepare_code_action(t, s)) {
                .proceed => {},
                else => |flow| return flow,
            }

            switch (try prompt_loop_response.Phases(Support).finish_text_response(t, s)) {
                .proceed => {},
                else => |flow| return flow,
            }

            switch (try prompt_loop_tools.Phases(Support).run_batches(t, s)) {
                .proceed => {},
                else => |flow| return flow,
            }

            switch (try prompt_loop_response.Phases(Support).finish_provider_response(t, s)) {
                .proceed => {},
                else => |flow| return flow,
            }
            return .next_step;
        }

        pub noinline fn finish_step_limit(t: *State.Turn) anyerror!Flow {
            if (t.deps.turn_capture) |capture| capture.step_limit = true;
            runtime_telemetry.traceStepLimitReached(.{
                .ctx = t.last_step_ctx,
                .step_index = t.current_step_index,
                .step_limit = t.config.agent_step_limit,
                .gateway_message_count = t.last_gateway_message_count,
                .completed_tool_names = t.completed_tool_names.items,
                .last_tool_call_name = t.last_tool_call_name,
                .last_tool_call_id = t.last_tool_call_id,
            });
            try finishFailedTurnWithNotice(
                t.deps,
                t.finalization,
                t.arena,
                t.job,
                t.within_turn_suffix.items,
                &t.summary_accumulator,
                t.stop_state,
                &t.finish_trace,
                t.config.step_limit_notice,
                "step_limit",
            );
            return .proceed;
        }
    };
}
