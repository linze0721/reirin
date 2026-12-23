//! Agent-loop phases. State is borrowed from the enclosing turn/step/batch.
//! Cleanup stays with its original owner; Flow carries only cross-phase jumps.
const state_module = @import("prompt_loop_state.zig");
const prompt_loop_parallel = @import("prompt_loop_parallel.zig");
const prompt_loop_tool_call = @import("prompt_loop_tool_call.zig");
const assembly_fingerprint = @import("assembly_fingerprint.zig");

pub fn Phases(comptime Support: type) type {
    return struct {
        const State = state_module.State(Support);
        const Flow = state_module.Flow;
        const PreparationClassifierContext = Support.PreparationClassifierContext;
        const PreparedToolCall = Support.PreparedToolCall;
        const ToolCall = Support.ToolCall;
        const agent_steps = Support.agent_steps;
        const agent_stream_provider = Support.agent_stream_provider;
        const candidateHasApplicableContextDelta = Support.candidateHasApplicableContextDelta;
        const code_action_runtime = Support.code_action_runtime;
        const commitSelectedContext = Support.commitSelectedContext;
        const otel = Support.otel;
        const finishCommonAssistantTerminal = Support.finishCommonAssistantTerminal;
        const finishFailedTurnWithNotice = Support.finishFailedTurnWithNotice;
        const finishPendingCancelledCalls = Support.finishPendingCancelledCalls;
        const finishPreparedCallsOnCancellation = Support.finishPreparedCallsOnCancellation;
        const finish_steering_handoff = Support.finish_steering_handoff;
        const hooks = Support.hooks;
        const mem_utils = Support.mem_utils;
        const normalize_request_tool_calls = Support.normalize_request_tool_calls;
        const observe_steering_boundary = Support.observe_steering_boundary;
        const parallelApplicableTargetsFresh = Support.parallelApplicableTargetsFresh;
        const permissionModeForAction = Support.permissionModeForAction;
        const persistRecoveryCheckpoint = Support.persistRecoveryCheckpoint;
        const prepareAvailabilityTerminal = Support.prepareAvailabilityTerminal;
        const prepareDeferredDynamicCandidate = Support.prepareDeferredDynamicCandidate;
        const prepareNoIdempotentTerminal = Support.prepareNoIdempotentTerminal;
        const prepareValidationTerminal = Support.prepareValidationTerminal;
        const repeated_malformed_arguments_notice = Support.repeated_malformed_arguments_notice;
        const repeated_terminal_validation_notice = Support.repeated_terminal_validation_notice;
        const runtime_context_deltas = Support.runtime_context_deltas;
        const runtime_finalization = Support.runtime_finalization;
        const runtime_gateway_step = Support.runtime_gateway_step;
        const runtime_interruption = Support.runtime_interruption;
        const runtime_lifecycle = Support.runtime_lifecycle;
        const runtime_parallel_execution = Support.runtime_parallel_execution;
        const runtime_telemetry = Support.runtime_telemetry;
        const runtime_tool_batch = Support.runtime_tool_batch;
        const runtime_tool_presentation = Support.runtime_tool_presentation;
        const runtime_look_contracts = Support.runtime_look_contracts;
        const settleFailedContextGate = Support.settleFailedContextGate;
        const snapshotRootPermissionMode = Support.snapshotRootPermissionMode;
        const std = Support.std;
        const tool_preparation = Support.tool_preparation;
        const tool_result_errors = Support.tool_result_errors;
        const types = Support.types;

        pub fn run_batches(t: *State.Turn, s: *State.Step) anyerror!Flow {
            while (true) {
                var batch_state: State.Batch = .{};
                const b = &batch_state;
                switch (try run_batch(t, s, b)) {
                    .proceed => break,
                    .next_batch => continue,
                    .next_step => {
                        if (t.config.orchestration and t.deps.turn_capture != null and t.deps.turn_capture.?.hasFinish()) break;
                        return .next_step;
                    },
                    else => |flow| return flow,
                }
            }
            if (t.config.orchestration and t.deps.turn_capture != null and t.deps.turn_capture.?.hasFinish()) {
                // Every result in this step is now recorded, including parallel
                // siblings. Do not enter continuation or request another model.
                try s.stream_ctx.finish_code_action(.completed);
                t.stop_state.terminal_materializing = true;
                try finishCommonAssistantTerminal(t.deps, t.finalization, t.arena, t.job, t.within_turn_suffix.items, &t.summary_accumulator, .{ .history = "" }, .completed, null, &t.finish_trace, "finish", null);
                return .done;
            }
            return .proceed;
        }

        fn settled_result(t: *const State.Turn, call_id: []const u8) ?types.ChatMessage {
            var index = t.within_turn_suffix.items.len;
            while (index > 0) {
                index -= 1;
                const message = t.within_turn_suffix.items[index];
                if (message.role == .tool and message.tool_call_id != null and std.mem.eql(u8, message.tool_call_id.?, call_id)) return message;
            }
            return null;
        }

        /// Marks whether this root turn performed mutating file edits or shell runs.
        fn record_workspace_work(t: *State.Turn, calls: []const ToolCall) void {
            if (t.config.origin != .root or t.had_workspace_work) return;
            for (calls) |call| {
                const message = settled_result(t, call.id) orelse continue;
                const status = message.tool_result_status orelse continue;
                const memory = message.tool_result_memory orelse types.ToolResultMemory{};
                if (memory.review_feedback) continue;
                const name = message.tool_name orelse call.name;
                if (std.mem.eql(u8, name, "shell") or
                    (status == .success and (std.mem.eql(u8, name, "edit_file") or std.mem.eql(u8, name, "write_file"))))
                {
                    t.had_workspace_work = true;
                    return;
                }
            }
        }

        fn run_batch(t: *State.Turn, s: *State.Step, b: *State.Batch) anyerror!Flow {
            defer s.finishToolPreparation();
            return run_batch_body(t, s, b) catch |err| {
                if (s.tool_prepare_span) |*span| span.fail(@errorName(err));
                return err;
            };
        }

        fn run_batch_body(t: *State.Turn, s: *State.Step, b: *State.Batch) anyerror!Flow {
            var preparation_arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer mem_utils.deinit_arena(preparation_arena_state);
            b.preparation_allocator = preparation_arena_state.allocator();
            switch (try prepare_batch(t, s, b)) {
                .proceed => {},
                else => |flow| return flow,
            }

            b.preparation_batch = tool_preparation.ReadyCallBatch.init(
                b.preparation_allocator,
                b.prepared_tool_calls.len,
            ) catch |err| {
                return settleFailedContextGate(
                    t.deps,
                    &s.stream_ctx.provisional_statuses,
                    s.stream_ctx.alloc,
                    t.turn_id,
                    b.effective_tool_calls,
                    s.advertised_dynamic_tool_names,
                    err,
                );
            };
            defer b.preparation_batch.deinit(b.preparation_allocator, b.preparation_allocator);
            switch (try prepare_context(t, s, b)) {
                .proceed => {},
                else => |flow| return flow,
            }
            switch (try record_batch(t, s, b)) {
                .proceed => {},
                else => |flow| return flow,
            }
            b.settled_look_ids = .empty;
            defer mem_utils.deinitList(t.arena, &b.settled_look_ids);
            b.parallel_skip_until = 0;
            for (b.prepared_tool_calls, 0..) |prepared_tool_call, tool_call_index| {
                var call_state: State.Call = .{ .prepared_tool_call = prepared_tool_call, .tool_call_index = tool_call_index };
                const c = &call_state;
                if (c.tool_call_index < b.parallel_skip_until) continue;
                c.tool_call = c.prepared_tool_call.call();
                c.root_live_permission_mode = snapshotRootPermissionMode(t.deps);
                c.root_action_permission_mode = permissionModeForAction(
                    t.job.permission_mode,
                    c.root_live_permission_mode,
                    null,
                );

                c.parallel_group = if (s.successful_vision_mode != .required and
                    !b.context_delta and
                    t.deps.live_tool_authority == null)
                    runtime_parallel_execution.leadingParallelGroup(
                        t.deps.tool_registry,
                        b.effective_tool_calls[c.tool_call_index..],
                    )
                else
                    runtime_parallel_execution.LeadingGroup{};
                const parallel_permission_eligible = switch (c.parallel_group.kind) {
                    .none => false,
                    .read_only => c.root_action_permission_mode == .auto or
                        c.root_action_permission_mode == .full_access,
                };
                const parallel_candidate_len = if (parallel_permission_eligible)
                    c.parallel_group.len
                else
                    0;
                c.parallel_len = if (parallel_candidate_len > 1) parallel: {
                    const applicable_targets_fresh = parallelApplicableTargetsFresh(
                        b.preparation_allocator,
                        t.deps,
                        t.config,
                        b.effective_tool_calls[c.tool_call_index .. c.tool_call_index + parallel_candidate_len],
                        b.preparation_batch.preparations[c.tool_call_index .. c.tool_call_index + parallel_candidate_len],
                    ) catch |err| {
                        return settleFailedContextGate(
                            t.deps,
                            &s.stream_ctx.provisional_statuses,
                            s.stream_ctx.alloc,
                            t.turn_id,
                            b.effective_tool_calls[c.tool_call_index..],
                            s.advertised_dynamic_tool_names,
                            err,
                        );
                    };
                    break :parallel if (applicable_targets_fresh) parallel_candidate_len else 0;
                } else 0;
                if (c.parallel_len > 1) {
                    switch (try prompt_loop_parallel.Phases(Support).run_parallel(t, s, b, c)) {
                        .proceed => {},
                        .next_tool => continue,
                        else => |flow| return flow,
                    }
                }

                switch (try prompt_loop_tool_call.Phases(Support).run_serial(t, s, b, c)) {
                    .proceed => {},
                    .next_tool => continue,
                    else => |flow| return flow,
                }
            }
            record_workspace_work(t, b.effective_tool_calls);
            if (b.context_reminder) |reminder| {
                // Keep the assistant call and every required tool result
                // contiguous; discovery joins the durable tail only afterwards.
                try runtime_context_deltas.appendDiscoveredProjectContext(t.agent, t.arena, &t.within_turn_suffix, reminder);
            }
            if (b.stop_after_native_results) {
                try runtime_tool_batch.drainPendingUserSuffix(t.arena, &b.step_batch, &t.within_turn_suffix);
                const assistant_text: runtime_finalization.TerminalText = .{
                    .history = "",
                    .presentation = if (t.stop_state.retained_candidate != null)
                        try hooks.prompt.joinVisibleSegments(t.arena, t.stop_state.retained_candidate, t.stop_state.latest_partial)
                    else
                        null,
                };
                t.stop_state.terminal_materializing = true;
                try s.stream_ctx.finish_code_action(.failed);
                try finishCommonAssistantTerminal(t.deps, t.finalization, t.arena, t.job, t.within_turn_suffix.items, &t.summary_accumulator, assistant_text, .completed, null, &t.finish_trace, "tool", null);
                return .done;
            }

            switch (try settle_batch(t, s, b)) {
                .proceed => {},
                else => |flow| return flow,
            }
            return .proceed;
        }

        fn prepare_batch(t: *State.Turn, s: *State.Step, b: *State.Batch) anyerror!Flow {
            if (s.code_action) |*action| {
                const action_step = try action.next(t.arena, &t.within_turn_suffix);
                const calls = switch (action_step) {
                    .calls => |pending_calls| pending_calls,
                    .terminal => |outcome| {
                        s.code_action_terminal = true;
                        s.code_action_outcome = if (outcome == .completed) "executed" else "failed";
                        try s.stream_ctx.finish_code_action(outcome);
                        return .next_step;
                    },
                };
                s.code_action_batches += 1;
                if (types.authoritativeToolAdmission(.{ .tool_calls = calls }) != .admitted) {
                    try action.finish(t.arena, &t.within_turn_suffix, "failed", "Invalid child tool identity; no effect was executed.", "");
                    s.code_action_span.?.attr("reirin.reason", "invalid_child_tool_identity");
                    try s.stream_ctx.finish_code_action(.failed);
                    return .next_step;
                }
                s.completion.tool_calls = try normalize_request_tool_calls(t.arena, t.deps.tool_registry, t.base_nested_terminal_advertised, t.base_nested_subagent_advertised, calls);
                _ = try runtime_gateway_step.snapshotDynamicTools(b.preparation_allocator, t.arena, t.deps, &t.selected_dynamic_tools, t.agent);
                assembly_fingerprint.markRemovedDynamicToolsUnavailable(t.selected_dynamic_tools.items, t.frozen_removed_dynamic_tool_names);
                s.advertised_dynamic_tools = try t.arena.dupe(@import("../stream_provider.zig").DynamicFunctionTool, t.selected_dynamic_tools.items);
                try t.agent.rememberSentDynamicTools(s.advertised_dynamic_tools);
                s.advertised_dynamic_tool_names = try runtime_gateway_step.callableDynamicToolNames(t.arena, s.advertised_dynamic_tools);
                if (s.code_action_span) |*span| span.attr("reirin.batch_size", calls.len);
                for (s.completion.tool_calls) |code_call| {
                    try runtime_tool_presentation.provisionCodeCall(
                        t.deps,
                        t.arena,
                        t.turn_id,
                        s.stream_ctx.provisional_statuses.presentation_group_id,
                        code_call,
                        s.advertised_dynamic_tool_names,
                    );
                }
            }
            b.prepared_tool_calls = try t.arena.alloc(
                PreparedToolCall,
                s.completion.tool_calls.len,
            );
            for (s.completion.tool_calls, 0..) |tool_call, tool_call_index| {
                if (s.successful_vision_mode == .required and
                    !std.mem.eql(u8, tool_call.name, "look"))
                {
                    const owned_call = try runtime_lifecycle.dupeBlockedToolCall(t.arena, tool_call);
                    errdefer types.freeToolCall(t.arena, owned_call);
                    b.prepared_tool_calls[tool_call_index] = .{ .blocked = .{
                        .call = owned_call,
                        .model_output = try tool_result_errors.toolExecutionFailureJson(
                            t.arena,
                            .{
                                .tool_name = tool_call.name,
                                .message = "Only look can be called while attached images are pending.",
                                .suggestion = "Call look for the pending images before using other tools.",
                            },
                        ),
                        .kind = .required_look,
                    } };
                    continue;
                }
                if (runtime_gateway_step.isUnavailableDynamicTool(s.advertised_dynamic_tools, tool_call.name)) {
                    const owned_call = try runtime_lifecycle.dupeBlockedToolCall(t.arena, tool_call);
                    errdefer types.freeToolCall(t.arena, owned_call);
                    b.prepared_tool_calls[tool_call_index] = .{ .blocked = .{
                        .call = owned_call,
                        .model_output = try tool_result_errors.toolExecutionFailureJson(
                            t.arena,
                            .{
                                .tool_name = tool_call.name,
                                .message = runtime_gateway_step.unavailable_dynamic_tool_message,
                                .suggestion = "Use find_tool to find a current alternative.",
                            },
                        ),
                        .kind = .dynamic_tool_unavailable,
                    } };
                    continue;
                }
                if (assembly_fingerprint.isUnavailableFrozenTool(s.frozen_unavailable_tool_names, tool_call.name)) {
                    const owned_call = try runtime_lifecycle.dupeBlockedToolCall(t.arena, tool_call);
                    errdefer types.freeToolCall(t.arena, owned_call);
                    b.prepared_tool_calls[tool_call_index] = .{ .blocked = .{
                        .call = owned_call,
                        .model_output = try tool_result_errors.toolExecutionFailureJson(
                            t.arena,
                            .{
                                .tool_name = tool_call.name,
                                .message = assembly_fingerprint.unavailable_frozen_tool_message,
                                .suggestion = "Choose another currently available tool or proceed without it.",
                            },
                        ),
                        .kind = .dynamic_tool_unavailable,
                    } };
                    continue;
                }
                if (std.mem.eql(u8, tool_call.name, "look") and
                    s.successful_vision_mode == .unavailable)
                {
                    const owned_call = try runtime_lifecycle.dupeBlockedToolCall(t.arena, tool_call);
                    errdefer types.freeToolCall(t.arena, owned_call);
                    b.prepared_tool_calls[tool_call_index] = .{ .blocked = .{
                        .call = owned_call,
                        .model_output = try tool_result_errors.toolExecutionFailureJson(
                            t.arena,
                            .{
                                .tool_name = "look",
                                .message = runtime_look_contracts.native_route_unavailable_message,
                                .suggestion = if (t.request_capabilities.image_input_support == .native or
                                    t.request_capabilities.image_input_support == .unknown)
                                    "Continue using the model's native image input without look."
                                else
                                    "Continue without look.",
                            },
                        ),
                        .kind = .route_unavailable,
                    } };
                    continue;
                }
                b.prepared_tool_calls[tool_call_index] = runtime_lifecycle.prepareToolCallForLifecycle(
                    t.arena,
                    t.lifecycle,
                    t.config.cancel_flag,
                    t.turn_id,
                    t.current_step_index,
                    tool_call,
                ) catch |err| {
                    if (err == error.Cancelled and t.config.cancel_flag.load(.seq_cst)) {
                        runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                        try s.stream_ctx.finish_code_action(.failed);
                        try finishPreparedCallsOnCancellation(
                            t.deps,
                            &s.stream_ctx.provisional_statuses,
                            s.stream_ctx.alloc,
                            t.arena,
                            t.config,
                            t.turn_id,
                            b.prepared_tool_calls[0..tool_call_index],
                            &.{},
                            s.advertised_dynamic_tool_names,
                        );
                        try finishPendingCancelledCalls(
                            t.deps,
                            &s.stream_ctx.provisional_statuses,
                            s.stream_ctx.alloc,
                            t.arena,
                            t.config,
                            t.turn_id,
                            s.completion.tool_calls[tool_call_index..],
                            s.advertised_dynamic_tool_names,
                        );
                        try runtime_interruption.persistInterruptedTurnOnce(
                            t.deps,
                            t.finalization,
                            t.job,
                            s.partial_assistant,
                            tool_call,
                            t.completed_tool_names.items,
                            &t.interrupted_persisted,
                            s.step_ctx,
                            t.within_turn_suffix.items,
                            t.stop_state.retained_candidate,
                            &t.stop_state.terminal_materializing,
                        );
                        t.finish_trace.finish("interrupted");
                        return .done;
                    }
                    return err;
                };
            }
            b.effective_tool_calls = try t.arena.alloc(
                ToolCall,
                b.prepared_tool_calls.len,
            );
            for (b.prepared_tool_calls, 0..) |prepared_call, i| {
                b.effective_tool_calls[i] = prepared_call.call();
            }
            const created_at_ms = @import("../../shared/io.zig").milliTimestamp();
            b.pending_assistant = .{
                .role = .assistant,
                .created_at_ms = created_at_ms,
                .tool_step_created_at_ms = created_at_ms,
                .content = if (s.terminal_provider_completion or s.partial_assistant.len == 0)
                    null
                else
                    s.partial_assistant,
                .tool_calls = b.effective_tool_calls,
                .provider_replay = s.provider_replay,
            };
            return .proceed;
        }

        fn prepare_context(t: *State.Turn, s: *State.Step, b: *State.Batch) anyerror!Flow {
            var classifier_ctx: PreparationClassifierContext = .{
                .deps = t.deps,
            };
            if (t.deps.context_enabled) {
                for (b.prepared_tool_calls, 0..) |prepared_call, i| {
                    switch (prepared_call) {
                        .ready => {},
                        .blocked, .provider_executed => continue,
                    }
                    const tool_call = prepared_call.call();
                    b.preparation_batch.prepare(b.preparation_allocator, i, tool_call, .{
                        .tool_registry = t.deps.tool_registry,
                        .telemetry_ctx = s.step_ctx,
                        .workspace_root = t.config.workspace_root,
                        .access_scope = t.config.access_scope,
                        .advertised_dynamic_tool_names = s.advertised_dynamic_tool_names,
                        .cancel_flag = t.config.cancel_flag,
                        .classifiers = .{
                            .ctx = @ptrCast(&classifier_ctx),
                            .idempotent = prepareNoIdempotentTerminal,
                            .validation = prepareValidationTerminal,
                            .availability = prepareAvailabilityTerminal,
                            .deferred_dynamic = prepareDeferredDynamicCandidate,
                        },
                    }) catch |err| {
                        if (err == error.Cancelled and t.config.cancel_flag.load(.seq_cst)) {
                            runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                            try s.stream_ctx.finish_code_action(.failed);
                            try finishPreparedCallsOnCancellation(
                                t.deps,
                                &s.stream_ctx.provisional_statuses,
                                s.stream_ctx.alloc,
                                t.arena,
                                t.config,
                                t.turn_id,
                                b.prepared_tool_calls,
                                b.preparation_batch.preparations,
                                s.advertised_dynamic_tool_names,
                            );
                            try runtime_interruption.persistInterruptedTurnOnce(
                                t.deps,
                                t.finalization,
                                t.job,
                                s.partial_assistant,
                                tool_call,
                                t.completed_tool_names.items,
                                &t.interrupted_persisted,
                                s.step_ctx,
                                t.within_turn_suffix.items,
                                t.stop_state.retained_candidate,
                                &t.stop_state.terminal_materializing,
                            );
                            t.finish_trace.finish("interrupted");
                            return .done;
                        }
                        return settleFailedContextGate(
                            t.deps,
                            &s.stream_ctx.provisional_statuses,
                            s.stream_ctx.alloc,
                            t.turn_id,
                            b.effective_tool_calls,
                            s.advertised_dynamic_tool_names,
                            err,
                        );
                    };
                }
            }

            b.context_deferred_calls = b.preparation_allocator.alloc(bool, b.prepared_tool_calls.len) catch |err| {
                return settleFailedContextGate(
                    t.deps,
                    &s.stream_ctx.provisional_statuses,
                    s.stream_ctx.alloc,
                    t.turn_id,
                    b.effective_tool_calls,
                    s.advertised_dynamic_tool_names,
                    err,
                );
            };
            @memset(b.context_deferred_calls, false);
            b.context_delta = false;
            if (t.deps.context_enabled and b.preparation_batch.applicable_targets.items.len > 0) {
                const context_registry = t.deps.context_registry orelse
                    return error.ContextRegistryUnavailable;
                var selected = context_registry.selectDefaultApplicableContext(b.preparation_allocator, .{
                    .workspace_root = t.config.workspace_root,
                    .access_scope = t.config.access_scope,
                    .targets = b.preparation_batch.applicable_targets.items,
                    .delivered_sources = t.context_delivery_state.delivered_sources.items,
                    .evaluated_endpoints = t.context_delivery_state.evaluated_endpoints.items,
                    .context_limits = t.config.context_limits,
                }) catch |err| {
                    return settleFailedContextGate(
                        t.deps,
                        &s.stream_ctx.provisional_statuses,
                        s.stream_ctx.alloc,
                        t.turn_id,
                        b.effective_tool_calls,
                        s.advertised_dynamic_tool_names,
                        err,
                    );
                };
                defer selected.deinit(b.preparation_allocator);
                for (selected.notices) |notice| try t.deps.pushContextNotice(notice);

                b.context_delta = selected.content != null;
                if (b.context_delta) {
                    if (b.prepared_tool_calls.len == 1) {
                        if (!runtime_parallel_execution.isReadOnlyCall(
                            t.deps.tool_registry,
                            b.effective_tool_calls[0],
                        )) {
                            if (b.preparation_batch.preparations[0]) |preparation| {
                                b.context_deferred_calls[0] = preparation == .candidate;
                            }
                        }
                    } else if (!t.config.cancel_flag.load(.seq_cst)) context_probes: {
                        for (b.preparation_batch.preparations, b.effective_tool_calls, 0..) |maybe_preparation, tool_call, index| {
                            if (runtime_parallel_execution.isReadOnlyCall(
                                t.deps.tool_registry,
                                tool_call,
                            )) continue;
                            const preparation = maybe_preparation orelse continue;
                            const candidate = switch (preparation) {
                                .terminal => continue,
                                .candidate => |candidate| candidate,
                            };
                            b.context_deferred_calls[index] = candidateHasApplicableContextDelta(
                                b.preparation_allocator,
                                context_registry,
                                t.config,
                                &t.context_delivery_state,
                                candidate,
                            ) catch |err| {
                                if (t.config.cancel_flag.load(.seq_cst)) break :context_probes;
                                return settleFailedContextGate(
                                    t.deps,
                                    &s.stream_ctx.provisional_statuses,
                                    s.stream_ctx.alloc,
                                    t.turn_id,
                                    b.effective_tool_calls,
                                    s.advertised_dynamic_tool_names,
                                    err,
                                );
                            };
                            if (t.config.cancel_flag.load(.seq_cst)) break :context_probes;
                        }
                    }
                }

                if (t.config.cancel_flag.load(.seq_cst)) {
                    var cancelled_call: ?ToolCall = null;
                    find_scoped_candidate: for (b.preparation_batch.preparations, b.effective_tool_calls) |maybe_preparation, tool_call| {
                        const preparation = maybe_preparation orelse continue;
                        switch (preparation) {
                            .candidate => |candidate| {
                                if (candidate.applicable_targets.len == 0) continue;
                                cancelled_call = tool_call;
                                break :find_scoped_candidate;
                            },
                            .terminal => {},
                        }
                    }
                    std.debug.assert(cancelled_call != null);
                    runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                    try s.stream_ctx.finish_code_action(.failed);
                    try finishPreparedCallsOnCancellation(
                        t.deps,
                        &s.stream_ctx.provisional_statuses,
                        s.stream_ctx.alloc,
                        t.arena,
                        t.config,
                        t.turn_id,
                        b.prepared_tool_calls,
                        b.preparation_batch.preparations,
                        s.advertised_dynamic_tool_names,
                    );
                    try runtime_interruption.persistInterruptedTurnOnce(
                        t.deps,
                        t.finalization,
                        t.job,
                        s.partial_assistant,
                        cancelled_call,
                        t.completed_tool_names.items,
                        &t.interrupted_persisted,
                        s.step_ctx,
                        t.within_turn_suffix.items,
                        t.stop_state.retained_candidate,
                        &t.stop_state.terminal_materializing,
                    );
                    t.finish_trace.finish("interrupted");
                    return .done;
                }

                b.context_reminder = commitSelectedContext(
                    t.arena,
                    t.turn_id,
                    t.within_turn_suffix.items.len,
                    &t.context_delivery_state,
                    &selected,
                ) catch |err| {
                    return settleFailedContextGate(
                        t.deps,
                        &s.stream_ctx.provisional_statuses,
                        s.stream_ctx.alloc,
                        t.turn_id,
                        b.effective_tool_calls,
                        s.advertised_dynamic_tool_names,
                        err,
                    );
                };
            }
            return .proceed;
        }

        fn record_batch(t: *State.Turn, s: *State.Step, b: *State.Batch) anyerror!Flow {
            if (s.code_action != null) {
                if (t.deps.turn_capture) |capture| capture.tool_calls += b.effective_tool_calls.len;
            }
            if (s.code_action) |*action| {
                for (b.effective_tool_calls) |call| {
                    var pending: std.Io.Writer.Allocating = .init(t.arena);
                    defer mem_utils.deinitWriter(&pending);
                    try std.json.Stringify.value(.{ .id = call.id, .name = call.name, .args_json = call.arguments_json }, .{}, &pending.writer);
                    try code_action_runtime.record(t.arena, &t.within_turn_suffix, action.id, "pending_child", pending.written(), "", t.config.code_language);
                }
                // A crash after this boundary is uncertain, never permission to
                // rerun source. Completed results replace this checkpoint below.
                try persistRecoveryCheckpoint(t.deps, t.finalization, t.job, t.within_turn_suffix.items, "", s.gateway_model, t.selected_fast_mode, t.route_fast_mode, t.semantic_limit, t.semantic_attempt + 1, false, .transport_interrupted, .reconcile_tool, .uncertain, s.step_ctx);
            }
            try runtime_tool_batch.appendAssistantToolCallStep(
                t.arena,
                &t.within_turn_suffix,
                if (s.terminal_provider_completion) null else s.completion.content,
                b.effective_tool_calls,
                if (s.terminal_provider_completion or s.filtered_provider_calls.removed > 0)
                    try t.deps.agent_stream_provider.projectReplay(t.arena, s.provider_replay, b.effective_tool_calls, !s.terminal_provider_completion, true)
                else
                    s.provider_replay,
            );

            const step_has_content = !s.terminal_provider_completion and s.completion.content != null and s.completion.content.?.len > 0;
            if (step_has_content) {
                const first_tool_is_ask = runtime_tool_presentation.activityKindForCall(t.arena, t.deps.tool_registry, b.effective_tool_calls[0]) == .ask;
                if (!first_tool_is_ask) try t.deps.push_text(t.deps.ctx, .{ .assistant_rendered = "\n" });
            }

            b.step_batch = .{};
            b.batch_results_start = t.within_turn_suffix.items.len;
            t.terminal_validation_retry.beginBatch();
            t.malformed_arguments_retry.beginBatch();
            for (b.effective_tool_calls) |tool_call| {
                t.malformed_arguments_retry.observe(tool_call);
            }
            return .proceed;
        }

        fn settle_batch(t: *State.Turn, s: *State.Step, b: *State.Batch) anyerror!Flow {
            try runtime_tool_batch.drainPendingUserSuffix(
                t.arena,
                &b.step_batch,
                &t.within_turn_suffix,
            );
            const batch_slice = if (b.batch_results_start <= t.within_turn_suffix.items.len)
                t.within_turn_suffix.items[b.batch_results_start..]
            else
                t.within_turn_suffix.items[t.within_turn_suffix.items.len..];
            t.repeated_failure_reminder = null;
            if (t.repeated_tool_failure.observeBatchWithCalls(b.effective_tool_calls, batch_slice)) |reminder| {
                var idx = batch_slice.len;
                while (idx > 0) {
                    idx -= 1;
                    if (batch_slice[idx].role != .tool or batch_slice[idx].permission_feedback) continue;
                    if (batch_slice[idx].content) |content| {
                        if (try @TypeOf(t.repeated_tool_failure).annotateXmlFailStreakAlloc(t.arena, content, reminder.streak)) |annotated| {
                            t.within_turn_suffix.items[b.batch_results_start + idx].content = annotated;
                        }
                    }
                    break;
                }
                otel.event(.warn, "agent", "repeated_tool_failure_streak", s.step_ctx, "tool={s} streak={d}", .{ reminder.tool_name, reminder.streak });
            }
            if (s.successful_vision_route == .text_only and b.settled_look_ids.items.len > 0) {
                const transition = try runtime_look_contracts.transition_pending_images(
                    t.arena,
                    .text_only,
                    t.pending_image_ids,
                    .{ .valid = b.settled_look_ids.items },
                );
                t.pending_image_ids = transition.pending_ids;
            }
            if (t.malformed_arguments_retry.finishBatch()) {
                if (agent_steps.allowsStep(t.config.agent_step_limit, t.step + 1)) {
                    const terminal_action = try observe_steering_boundary(
                        t.deps,
                        t.arena,
                        t.arena,
                        &t.within_turn_suffix,
                        t.turn_id,
                        t.config.origin,
                        .finalizing,
                    );
                    switch (terminal_action) {
                        // The turn is already ending; an ineligible prompt runs as
                        // the next turn after the normal terminal finish.
                        .handoff, .none => {},
                        .continued => return .next_step,
                    }
                }
                otel.event(
                    .err,
                    "agent",
                    "repeated_malformed_tool_arguments",
                    s.step_ctx,
                    "tool_call_count={d}",
                    .{b.effective_tool_calls.len},
                );
                try s.stream_ctx.finish_code_action(.failed);
                try finishFailedTurnWithNotice(
                    t.deps,
                    t.finalization,
                    t.arena,
                    t.job,
                    t.within_turn_suffix.items,
                    &t.summary_accumulator,
                    t.stop_state,
                    &t.finish_trace,
                    repeated_malformed_arguments_notice,
                    "repeated_malformed_tool_arguments",
                );
                return .done;
            }
            if (t.terminal_validation_retry.finishBatch()) {
                if (agent_steps.allowsStep(t.config.agent_step_limit, t.step + 1)) {
                    const terminal_action = try observe_steering_boundary(
                        t.deps,
                        t.arena,
                        t.arena,
                        &t.within_turn_suffix,
                        t.turn_id,
                        t.config.origin,
                        .finalizing,
                    );
                    switch (terminal_action) {
                        .handoff, .none => {},
                        .continued => return .next_step,
                    }
                }
                try t.deps.push_system_notice(
                    t.deps.ctx,
                    repeated_terminal_validation_notice,
                );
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
                    "terminal_validation_retry",
                    null,
                );
                return .done;
            }
            // Settled results replace the pre-execution checkpoint, so a crash
            // before the next response resumes from them instead of losing them.
            try persistRecoveryCheckpoint(t.deps, t.finalization, t.job, t.within_turn_suffix.items, "", s.gateway_model, t.selected_fast_mode, t.route_fast_mode, t.semantic_limit, t.semantic_attempt + 1, false, .transport_interrupted, .continue_after_confirmed_tool, .confirmed, s.step_ctx);
            if (s.code_action) |*action| {
                const boundary = try observe_steering_boundary(t.deps, t.arena, t.arena, &t.within_turn_suffix, t.turn_id, t.config.origin, .model);
                if (b.context_delta or boundary != .none) {
                    try action.finish(t.arena, &t.within_turn_suffix, "interrupted", "New context or steering requires model reconsideration. Settled effects remain recorded; this source will not be replayed.", "");
                    try s.stream_ctx.finish_code_action(.failed);
                    if (boundary == .handoff) {
                        try finish_steering_handoff(t.deps, t.finalization, t.job, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state, &t.finish_trace);
                        return .done;
                    }
                    return .next_step;
                }
                const settled_results = try b.preparation_allocator.alloc(types.ChatMessage, b.effective_tool_calls.len);
                for (b.effective_tool_calls, settled_results) |call, *result| {
                    result.* = settled_result(t, call.id) orelse return error.CodeChildResultMissing;
                }
                action.settle(b.preparation_allocator, settled_results) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    s.code_action_error = @errorName(err);
                    otel.log(.err, "agent", s.step_ctx, "code action settlement failed err={s}", .{@errorName(err)});
                    try action.finish(t.arena, &t.within_turn_suffix, "failed", @errorName(err), "");
                    try s.stream_ctx.finish_code_action(.failed);
                    return .next_step;
                };
                if (t.pending_image_ids.len == 0 and s.successful_vision_mode == .required) s.successful_vision_mode = .optional;
                return .next_batch;
            }
            return .proceed;
        }
    };
}
