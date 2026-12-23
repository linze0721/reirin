//! Agent-loop phases. State is borrowed from the enclosing turn/step/batch.
//! Cleanup stays with its original owner; Flow carries only cross-phase jumps.
const state_module = @import("prompt_loop_state.zig");
const prompt_loop_tool_execution = @import("prompt_loop_tool_execution.zig");
const prompt_loop_tool_permission = @import("prompt_loop_tool_permission.zig");
const native_turn = @import("../../computer/native_turn.zig");

pub fn Phases(comptime Support: type) type {
    return struct {
        const State = state_module.State(Support);
        const Flow = state_module.Flow;
        const ToolExecutionResult = Support.ToolExecutionResult;
        const appendContextDeferredToolResult = Support.appendContextDeferredToolResult;
        const appendNotExecutedToolResult = Support.appendNotExecutedToolResult;
        const appendProviderExecutedToolResult = Support.appendProviderExecutedToolResult;
        const otel = Support.otel;
        const file_mutation_contract = Support.file_mutation_contract;
        const finishPendingCancelledCalls = Support.finishPendingCancelledCalls;
        const liveAuthorityRejectsExecution = Support.liveAuthorityRejectsExecution;
        const mem_utils = Support.mem_utils;
        const permissionModeForAction = Support.permissionModeForAction;
        const prepareSkillCall = Support.prepareSkillCall;
        const preparedCallApplicableTargetsFresh = Support.preparedCallApplicableTargetsFresh;
        const preparedCandidateClassificationComplete = Support.preparedCandidateClassificationComplete;
        const preparedFileMutationTargetMatches = Support.preparedFileMutationTargetMatches;
        const preparedTerminalModelOutput = Support.preparedTerminalModelOutput;
        const releaseSkillPreparation = Support.releaseSkillPreparation;
        const resolveLiveToolAuthority = Support.resolveLiveToolAuthority;
        const runtime_execution_memory = Support.runtime_execution_memory;
        const runtime_interruption = Support.runtime_interruption;
        const runtime_telemetry = Support.runtime_telemetry;
        const runtime_tool_admission = Support.runtime_tool_admission;
        const runtime_tool_batch = Support.runtime_tool_batch;
        const runtime_tool_presentation = Support.runtime_tool_presentation;
        const settleFailedContextGate = Support.settleFailedContextGate;
        const skillPreparationFailure = Support.skillPreparationFailure;
        const std = Support.std;
        const tool_mcp_runtime = Support.tool_mcp_runtime;
        const tool_result_errors = Support.tool_result_errors;
        const tooling_tool_admission = Support.tooling_tool_admission;

        pub fn run_serial(t: *State.Turn, s: *State.Step, b: *State.Batch, c: *State.Call) anyerror!Flow {
            var call_arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer mem_utils.deinit_arena(call_arena_state);
            c.call_allocator = call_arena_state.allocator();
            // File mutations require distinct call and result owners. Both
            // scopes stay alive through publication, replay and cancellation.
            var result_arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer mem_utils.deinit_arena(result_arena_state);
            c.result_allocator = result_arena_state.allocator();
            c.tool_display_target = if (c.tool_call.native != null)
                null
            else if (t.deps.resolve_tool_action_display_target) |resolve|
                try resolve(t.deps.ctx, c.call_allocator, c.tool_call)
            else
                null;
            t.last_tool_call_name = c.tool_call.name;
            t.last_tool_call_id = c.tool_call.id;
            otel.event(.info, "tool", "tool_call", s.step_ctx, "call_id={s} name={s}", .{ c.tool_call.id, c.tool_call.name });
            const native_halted = c.tool_call.native != null and
                (try native_turn.inspect(c.call_allocator, t.within_turn_suffix.items, c.tool_call)).halted;
            if (c.tool_call.native) |native| {
                if (native.kind == .openai_computer and c.prepared_tool_call == .blocked)
                    b.stop_after_native_results = true;
            }
            if (!native_halted) switch (try settle_prepared(t, s, b, c)) {
                .proceed => {},
                else => |flow| return flow,
            };
            if (!native_halted) switch (try validate_action(t, s, b, c)) {
                .proceed => {},
                else => |flow| return flow,
            };
            var skill_preparation = prepareSkillCall(t.deps, c.call_allocator, c.tool_call, if (t.skills.catalog) |catalog| &catalog.locations else null, t.skills.banned_names) catch |err| {
                if (err != error.Cancelled or !t.config.cancel_flag.load(.seq_cst)) return err;
                runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                try s.stream_ctx.finish_code_action(.failed);
                try finishPendingCancelledCalls(
                    t.deps,
                    &s.stream_ctx.provisional_statuses,
                    s.stream_ctx.alloc,
                    t.arena,
                    t.config,
                    t.turn_id,
                    b.effective_tool_calls[c.tool_call_index..],
                    s.advertised_dynamic_tool_names,
                );
                try runtime_tool_batch.drainPendingUserSuffix(t.arena, &b.step_batch, &t.within_turn_suffix);
                try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, s.partial_assistant, c.tool_call, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                t.finish_trace.finish("interrupted");
                return .done;
            };
            defer releaseSkillPreparation(c.call_allocator, &skill_preparation);
            if (skill_preparation) |*skill_prepared| {
                switch (skill_prepared.*) {
                    .selected => |*skill| c.tool_call.resolved_skill = skill,
                    .failure => |output| {
                        const execution = try skillPreparationFailure(c.call_allocator, output);
                        const prepared = try runtime_execution_memory.dupePreparedResult(t.arena, try runtime_execution_memory.prepareToolExecutionOutput(c.call_allocator, t.config, c.tool_call, execution, null));
                        _ = try s.stream_ctx.provisional_statuses.finishExecutedCall(
                            t.deps,
                            s.stream_ctx.alloc,
                            c.call_allocator,
                            t.turn_id,
                            c.tool_call,
                            false,
                            c.tool_display_target,
                            execution,
                            prepared.model_output,
                            prepared.memory,
                            null,
                            s.advertised_dynamic_tool_names,
                        );
                        try runtime_tool_admission.recordRejectedToolCall(t.deps, c.call_allocator, c.tool_call, prepared.model_output, null);
                        for (execution.context_notices) |notice| try t.deps.pushContextNotice(notice);
                        for (execution.skill_discovery_notices) |notice| try t.deps.pushSkillDiscoveryNotice(notice, s.step_ctx);
                        try runtime_tool_batch.appendToolResultContent(
                            t.arena,
                            &t.within_turn_suffix,
                            &t.completed_tool_names,
                            &b.step_batch,
                            c.tool_call,
                            prepared.model_output,
                            prepared.memory,
                            .{ .increment_error = true },
                        );
                        return .next_tool;
                    },
                }
            }
            c.is_file_mutation = c.tool_call.native == null and file_mutation_contract.isToolName(c.tool_call.name) and
                // A host tool may reuse a reserved file-mutation name; it owns
                // its own execution and never enters the builtin contract. A
                // missing registry entry keeps the contract's own failure path.
                (t.deps.tool_registry.lookup(c.tool_call.name) == null or
                    t.deps.tool_registry.lookup(c.tool_call.name).?.executor_kind != .host);
            c.prepared_file_mutation = null;
            defer if (c.prepared_file_mutation) |*prepared| prepared.deinit(c.call_allocator);

            switch (try prepare_file_action(t, s, b, c)) {
                .proceed => {},
                else => |flow| return flow,
            }

            switch (try prompt_loop_tool_permission.Phases(Support).request_permission(t, s, b, c)) {
                .proceed => {},
                else => |flow| return flow,
            }

            c.execution_authority = c.permission_outcome.execution_authority orelse {
                otel.event(
                    .err,
                    "permission",
                    "missing_execution_authority",
                    s.step_ctx,
                    "call_id={s} tool_name={s}",
                    .{ c.tool_call.id, c.tool_call.name },
                );
                return error.MissingToolExecutionAuthority;
            };
            if (try tooling_tool_admission.callUsesCommandAuthority(
                t.deps.tool_registry,
                c.call_allocator,
                c.tool_call,
            )) {
                if (c.execution_authority != .run_command) return error.InvalidRunCommandExecutionAuthority;
            } else if (c.is_file_mutation) {
                if (c.execution_authority != .file_mutation) {
                    return error.InvalidFileMutationExecutionAuthority;
                }
            } else if (std.mem.eql(u8, c.tool_call.name, "look")) {
                switch (c.execution_authority) {
                    .ordinary, .look_paths => {},
                    .run_command, .file_mutation => return error.InvalidLookExecutionAuthority,
                }
            } else if (c.execution_authority != .ordinary) {
                return error.UnexpectedCommandExecutionAuthority;
            }
            c.file_display_path = try runtime_tool_presentation.fileMutationDisplayPath(
                c.call_allocator,
                c.execution_authority,
            );
            if (c.file_display_path) |display_path| {
                c.tool_display_target = display_path;
            }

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

            if (c.decision == .always and c.live_authority == null) {
                if (c.execution_authority == .file_mutation) {
                    const offer = c.execution_authority.file_mutation.grant_offer orelse
                        return error.MissingToolExecutionAuthority;
                    try runtime_tool_admission.applyFrozenFileMutationSessionGrants(
                        t.arena,
                        t.deps,
                        &t.local_grants,
                        offer.grants,
                    );
                } else if (c.execution_authority == .look_paths) {
                    for (c.execution_authority.look_paths.targets) |target| {
                        try runtime_tool_admission.applyInitialSessionGrants(
                            t.deps,
                            t.arena,
                            &t.local_grants,
                            t.config.workspace_root,
                            c.tool_call,
                            target.canonical_path,
                        );
                    }
                } else {
                    const target_path = try t.deps.permission_target_for_call(t.deps.ctx, c.call_allocator, c.tool_call, s.advertised_dynamic_tool_names);
                    try runtime_tool_admission.applyInitialSessionGrants(t.deps, t.arena, &t.local_grants, t.config.workspace_root, c.tool_call, target_path);
                }
            }

            c.one_time_execution_grants = .empty;
            defer mem_utils.deinitList(c.call_allocator, &c.one_time_execution_grants);
            switch (try prompt_loop_tool_execution.Phases(Support).execute_action(t, s, b, c)) {
                .proceed => {},
                else => |flow| return flow,
            }
            return .proceed;
        }

        fn settle_prepared(t: *State.Turn, s: *State.Step, b: *State.Batch, c: *State.Call) anyerror!Flow {
            switch (c.prepared_tool_call) {
                .blocked => |blocked| {
                    if (blocked.kind == .malformed_arguments) {
                        otel.event(
                            .warn,
                            "tool",
                            "argument_integrity_rejected",
                            s.step_ctx,
                            "call_id={s} name={s} failure={s} provenance=reirin_local",
                            .{ c.tool_call.id, c.tool_call.name, @tagName(c.tool_call.argument_integrity) },
                        );
                    } else if (blocked.kind == .route_unavailable) {
                        otel.event(
                            .warn,
                            "tool",
                            "route_tool_unavailable",
                            s.step_ctx,
                            "call_id={s} name={s}",
                            .{ c.tool_call.id, c.tool_call.name },
                        );
                    } else if (blocked.kind == .required_look) {
                        otel.event(
                            .warn,
                            "tool",
                            "required_look_tool_rejected",
                            s.step_ctx,
                            "call_id={s} name={s}",
                            .{ c.tool_call.id, c.tool_call.name },
                        );
                    } else {
                        otel.event(
                            .warn,
                            "tool",
                            "pre_tool_use_blocked",
                            s.step_ctx,
                            "call_id={s} name={s} kind={s}",
                            .{ c.tool_call.id, c.tool_call.name, @tagName(blocked.kind) },
                        );
                    }
                    const execution: ToolExecutionResult = .{
                        .status = .failure,
                        .model_output = blocked.model_output.?,
                    };
                    const prepared = try runtime_execution_memory.dupePreparedResult(t.arena, try runtime_execution_memory.prepareToolExecutionOutput(c.call_allocator, t.config, c.tool_call, execution, null));
                    const requested_only = c.tool_call.code_origin != null and
                        (blocked.kind == .route_unavailable or blocked.kind == .required_look);
                    if (requested_only or (blocked.kind != .route_unavailable and
                        blocked.kind != .required_look))
                    {
                        _ = try s.stream_ctx.provisional_statuses.finishExecutedCall(
                            t.deps,
                            s.stream_ctx.alloc,
                            c.call_allocator,
                            t.turn_id,
                            c.tool_call,
                            requested_only,
                            c.tool_display_target,
                            execution,
                            prepared.model_output,
                            prepared.memory,
                            null,
                            s.advertised_dynamic_tool_names,
                        );
                    }
                    try runtime_tool_admission.recordRejectedToolCall(
                        t.deps,
                        c.call_allocator,
                        c.tool_call,
                        prepared.model_output,
                        null,
                    );
                    otel.event(
                        .info,
                        "tool",
                        "execution_result",
                        s.step_ctx,
                        "call_id={s} name={s} result_kind={s} model_output_bytes={d} argument_integrity={s}",
                        .{
                            c.tool_call.id,
                            c.tool_call.name,
                            @tagName(blocked.kind),
                            prepared.model_output.len,
                            @tagName(c.tool_call.argument_integrity),
                        },
                    );
                    try runtime_tool_batch.appendToolResultContent(
                        t.arena,
                        &t.within_turn_suffix,
                        &t.completed_tool_names,
                        &b.step_batch,
                        c.tool_call,
                        prepared.model_output,
                        prepared.memory,
                        .{ .increment_error = true },
                    );
                    return .next_tool;
                },
                .provider_executed, .ready => {},
            }
            if (t.config.cancel_flag.load(.seq_cst)) {
                runtime_telemetry.traceCancelObserved(s.step_ctx, true);
                try s.stream_ctx.finish_code_action(.failed);
                try finishPendingCancelledCalls(
                    t.deps,
                    &s.stream_ctx.provisional_statuses,
                    s.stream_ctx.alloc,
                    t.arena,
                    t.config,
                    t.turn_id,
                    b.effective_tool_calls[c.tool_call_index..],
                    s.advertised_dynamic_tool_names,
                );
                try runtime_tool_batch.drainPendingUserSuffix(t.arena, &b.step_batch, &t.within_turn_suffix);
                try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, s.partial_assistant, c.tool_call, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                t.finish_trace.finish("interrupted");
                return .done;
            }
            if (c.tool_call.provenance == .provider_executed) {
                try appendProviderExecutedToolResult(
                    t.deps,
                    &s.stream_ctx,
                    t.arena,
                    t.config,
                    t.turn_id,
                    c.tool_call,
                    s.advertised_dynamic_tool_names,
                    s.step_ctx,
                    &t.within_turn_suffix,
                    &t.completed_tool_names,
                    &b.step_batch,
                );
                return .next_tool;
            }
            if (b.context_deferred_calls[c.tool_call_index]) {
                try appendContextDeferredToolResult(
                    t.deps,
                    &s.stream_ctx.provisional_statuses,
                    s.stream_ctx.alloc,
                    t.arena,
                    t.turn_id,
                    c.tool_call,
                    s.advertised_dynamic_tool_names,
                    s.step_ctx,
                    &t.within_turn_suffix,
                    &t.completed_tool_names,
                    &b.step_batch,
                );
                return .next_tool;
            }
            if (b.preparation_batch.preparations[c.tool_call_index]) |preparation| {
                switch (preparation) {
                    .candidate => {},
                    .terminal => |terminal| {
                        const model_output = try preparedTerminalModelOutput(
                            c.call_allocator,
                            c.tool_call,
                            terminal,
                        );
                        const prepared_terminal = try runtime_execution_memory.dupePreparedResult(t.arena, try runtime_execution_memory.prepareToolModelOutput(
                            c.call_allocator,
                            t.config,
                            c.tool_call,
                            model_output,
                        ));
                        const safe_output = prepared_terminal.model_output;
                        switch (terminal.kind) {
                            .idempotent_skip => {
                                const execution: ToolExecutionResult = .{
                                    .status = if (terminal.status == .success) .success else .failure,
                                    .model_output = safe_output,
                                };
                                _ = try s.stream_ctx.provisional_statuses.finishExecutedCall(
                                    t.deps,
                                    s.stream_ctx.alloc,
                                    c.call_allocator,
                                    t.turn_id,
                                    c.tool_call,
                                    false,
                                    c.tool_display_target,
                                    execution,
                                    safe_output,
                                    prepared_terminal.memory,
                                    null,
                                    s.advertised_dynamic_tool_names,
                                );
                                try runtime_tool_batch.appendToolResultContent(
                                    t.arena,
                                    &t.within_turn_suffix,
                                    &t.completed_tool_names,
                                    &b.step_batch,
                                    c.tool_call,
                                    safe_output,
                                    prepared_terminal.memory,
                                    .{
                                        .increment_error = terminal.status == .failure or
                                            try tool_result_errors.isToolOutputError(safe_output),
                                        .record_completion = true,
                                    },
                                );
                            },
                            .validation_failure, .availability_failure => {
                                if (terminal.kind == .validation_failure) {
                                    try t.terminal_validation_retry.observe(
                                        t.arena,
                                        c.tool_call,
                                        model_output,
                                    );
                                }
                                const execution: ToolExecutionResult = .{
                                    .status = .failure,
                                    .model_output = safe_output,
                                };
                                _ = try s.stream_ctx.provisional_statuses.finishExecutedCall(
                                    t.deps,
                                    s.stream_ctx.alloc,
                                    c.call_allocator,
                                    t.turn_id,
                                    c.tool_call,
                                    false,
                                    c.tool_display_target,
                                    execution,
                                    safe_output,
                                    prepared_terminal.memory,
                                    null,
                                    s.advertised_dynamic_tool_names,
                                );
                                try runtime_tool_admission.recordRejectedToolCall(
                                    t.deps,
                                    c.call_allocator,
                                    c.tool_call,
                                    safe_output,
                                    null,
                                );
                                try runtime_tool_batch.appendToolResultContent(
                                    t.arena,
                                    &t.within_turn_suffix,
                                    &t.completed_tool_names,
                                    &b.step_batch,
                                    c.tool_call,
                                    safe_output,
                                    prepared_terminal.memory,
                                    .{ .increment_error = true },
                                );
                            },
                            .file_mutation_failure => {
                                const status_started = try runtime_tool_presentation.startToolVisibleLifecycle(
                                    t.deps,
                                    c.call_allocator,
                                    s.step_ctx,
                                    s.stream_ctx.provisional_statuses.presentation_group_id,
                                    c.tool_call,
                                    c.tool_display_target,
                                    s.advertised_dynamic_tool_names,
                                );
                                const execution: ToolExecutionResult = .{
                                    .status = .failure,
                                    .model_output = safe_output,
                                    .status_detail = "preflight failed",
                                };
                                _ = try s.stream_ctx.provisional_statuses.finishExecutedCall(
                                    t.deps,
                                    s.stream_ctx.alloc,
                                    c.call_allocator,
                                    t.turn_id,
                                    c.tool_call,
                                    status_started,
                                    c.tool_display_target,
                                    execution,
                                    safe_output,
                                    prepared_terminal.memory,
                                    null,
                                    s.advertised_dynamic_tool_names,
                                );
                                try runtime_tool_batch.appendToolResultContent(
                                    t.arena,
                                    &t.within_turn_suffix,
                                    &t.completed_tool_names,
                                    &b.step_batch,
                                    c.tool_call,
                                    safe_output,
                                    prepared_terminal.memory,
                                    .{ .increment_error = true },
                                );
                                try runtime_tool_admission.recordRejectedToolCall(
                                    t.deps,
                                    c.call_allocator,
                                    c.tool_call,
                                    safe_output,
                                    null,
                                );
                            },
                            .unsupported => {
                                const execution: ToolExecutionResult = .{
                                    .status = .failure,
                                    .model_output = safe_output,
                                };
                                _ = try s.stream_ctx.provisional_statuses.finishExecutedCall(
                                    t.deps,
                                    s.stream_ctx.alloc,
                                    c.call_allocator,
                                    t.turn_id,
                                    c.tool_call,
                                    false,
                                    c.tool_display_target,
                                    execution,
                                    safe_output,
                                    prepared_terminal.memory,
                                    null,
                                    s.advertised_dynamic_tool_names,
                                );
                                try runtime_tool_batch.appendToolResultContent(
                                    t.arena,
                                    &t.within_turn_suffix,
                                    &t.completed_tool_names,
                                    &b.step_batch,
                                    c.tool_call,
                                    safe_output,
                                    prepared_terminal.memory,
                                    .{
                                        .increment_error = true,
                                        .record_completion = true,
                                        .status = try runtime_execution_memory.persistedStatusForCurrentReirinLocalResult(
                                            .failure,
                                            safe_output,
                                        ),
                                    },
                                );
                            },
                        }
                        otel.event(
                            .info,
                            "tool",
                            "execution_result",
                            s.step_ctx,
                            "call_id={s} name={s} result_kind={s} model_output_bytes={d}",
                            .{ c.tool_call.id, c.tool_call.name, @tagName(terminal.kind), safe_output.len },
                        );
                        return .next_tool;
                    },
                }
            }
            return .proceed;
        }

        fn validate_action(t: *State.Turn, s: *State.Step, b: *State.Batch, c: *State.Call) anyerror!Flow {
            const requires_legacy_classification = if (b.preparation_batch.preparations[c.tool_call_index]) |preparation|
                switch (preparation) {
                    .candidate => |candidate| !preparedCandidateClassificationComplete(candidate),
                    .terminal => false,
                }
            else
                true;
            c.expected_mcp_runtime_generation = null;
            const requires_action_validation = requires_legacy_classification or
                tool_mcp_runtime.isAdvertisedDynamicToolName(
                    s.advertised_dynamic_tool_names,
                    c.tool_call.name,
                );
            if (c.tool_call.native == null and requires_action_validation) {
                const validation_failure: ?ToolExecutionResult = switch (try runtime_tool_admission.toolCallValidation(t.deps, c.call_allocator, c.tool_call)) {
                    .not_registered => null,
                    .valid => |witness| valid: {
                        c.expected_mcp_runtime_generation = witness.mcp_runtime_generation;
                        break :valid null;
                    },
                    .failure => |reason| .{
                        .model_output = reason,
                        .status = .failure,
                    },
                };
                if (validation_failure) |execution| {
                    try t.terminal_validation_retry.observe(
                        t.arena,
                        c.tool_call,
                        execution.model_output,
                    );
                    const prepared = try runtime_execution_memory.dupePreparedResult(t.arena, try runtime_execution_memory.prepareToolExecutionOutput(c.call_allocator, t.config, c.tool_call, execution, null));
                    const safe_tool_output = prepared.model_output;
                    _ = try s.stream_ctx.provisional_statuses.finishExecutedCall(
                        t.deps,
                        s.stream_ctx.alloc,
                        c.call_allocator,
                        t.turn_id,
                        c.tool_call,
                        false,
                        c.tool_display_target,
                        execution,
                        safe_tool_output,
                        prepared.memory,
                        null,
                        s.advertised_dynamic_tool_names,
                    );
                    try runtime_tool_admission.recordRejectedToolCall(
                        t.deps,
                        c.call_allocator,
                        c.tool_call,
                        safe_tool_output,
                        null,
                    );
                    otel.event(.err, "tool", "execution_result", s.step_ctx, "call_id={s} name={s} result_kind=validation_failure model_output_bytes={d}", .{ c.tool_call.id, c.tool_call.name, safe_tool_output.len });
                    try runtime_tool_batch.appendToolResultContent(
                        t.arena,
                        &t.within_turn_suffix,
                        &t.completed_tool_names,
                        &b.step_batch,
                        c.tool_call,
                        safe_tool_output,
                        prepared.memory,
                        .{ .increment_error = true },
                    );
                    return .next_tool;
                }
                if (try runtime_tool_admission.toolAvailabilityFailure(t.deps, c.call_allocator, c.tool_call)) |execution| {
                    const prepared = try runtime_execution_memory.dupePreparedResult(t.arena, try runtime_execution_memory.prepareToolExecutionOutput(c.call_allocator, t.config, c.tool_call, execution, null));
                    const safe_tool_output = prepared.model_output;
                    _ = try s.stream_ctx.provisional_statuses.finishExecutedCall(
                        t.deps,
                        s.stream_ctx.alloc,
                        c.call_allocator,
                        t.turn_id,
                        c.tool_call,
                        false,
                        c.tool_display_target,
                        execution,
                        safe_tool_output,
                        prepared.memory,
                        null,
                        s.advertised_dynamic_tool_names,
                    );
                    try runtime_tool_admission.recordRejectedToolCall(
                        t.deps,
                        c.call_allocator,
                        c.tool_call,
                        safe_tool_output,
                        null,
                    );
                    otel.event(.err, "tool", "execution_result", s.step_ctx, "call_id={s} name={s} result_kind=availability_failure model_output_bytes={d}", .{ c.tool_call.id, c.tool_call.name, safe_tool_output.len });
                    try runtime_tool_batch.appendToolResultContent(
                        t.arena,
                        &t.within_turn_suffix,
                        &t.completed_tool_names,
                        &b.step_batch,
                        c.tool_call,
                        safe_tool_output,
                        prepared.memory,
                        .{ .increment_error = true },
                    );
                    return .next_tool;
                }
            }
            return .proceed;
        }

        fn prepare_file_action(t: *State.Turn, s: *State.Step, b: *State.Batch, c: *State.Call) anyerror!Flow {
            const applicable_targets_fresh = if (c.is_file_mutation and
                b.preparation_batch.preparations[c.tool_call_index] != null)
            fresh: {
                const admission = tooling_tool_admission.prepareFileMutationCall(
                    c.call_allocator,
                    c.tool_call,
                    .{
                        .tool_registry = t.deps.tool_registry,
                        .telemetry_ctx = s.step_ctx,
                        .workspace_root = t.config.workspace_root,
                        .access_scope = t.config.access_scope,
                    },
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
                switch (admission) {
                    .tool_failure => break :fresh false,
                    // A host tool reuses a reserved mutation name; it has no
                    // builtin mutation targets to keep fresh.
                    .not_file_mutation => break :fresh false,
                    .prepared => |prepared| {
                        c.prepared_file_mutation = prepared;
                        break :fresh preparedFileMutationTargetMatches(
                            &b.preparation_batch.preparations[c.tool_call_index].?,
                            prepared,
                        );
                    },
                }
            } else if (b.preparation_batch.preparations[c.tool_call_index]) |*preparation|
                if (t.job.permission_mode == .full_access and
                    preparation.* == .candidate and
                    preparation.candidate.kind == .legacy_target_resolution)
                    true
                else
                    preparedCallApplicableTargetsFresh(
                        c.call_allocator,
                        t.deps,
                        t.config,
                        c.tool_call,
                        preparation,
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
                    }
            else
                true;
            if (!applicable_targets_fresh) {
                try appendNotExecutedToolResult(
                    t.deps,
                    &s.stream_ctx.provisional_statuses,
                    s.stream_ctx.alloc,
                    t.arena,
                    t.turn_id,
                    c.tool_call,
                    s.advertised_dynamic_tool_names,
                    s.step_ctx,
                    &t.within_turn_suffix,
                    &t.completed_tool_names,
                    &b.step_batch,
                    "applicable_targets_changed",
                );
                return .next_tool;
            }
            c.external_file_action_identity = if (c.prepared_file_mutation) |prepared|
                prepared.externalActionIdentity()
            else
                null;
            c.live_authority_target = if (c.prepared_file_mutation) |prepared|
                try mem_utils.dupe(c.call_allocator, prepared.targetPath())
            else
                null;
            c.live_target_failure = null;
            c.live_authority = if (t.deps.live_tool_authority != null) live: {
                const resolved = switch (try resolveLiveToolAuthority(
                    t.deps,
                    c.call_allocator,
                    c.tool_call,
                    t.config.workspace_root,
                    s.advertised_dynamic_tool_names,
                    c.live_authority_target,
                )) {
                    .resolved => |value| value,
                    .tool_failure => |failure| {
                        c.live_target_failure = failure;
                        break :live null;
                    },
                };
                if (liveAuthorityRejectsExecution(resolved)) {
                    const outcome: []const u8 = if (resolved.decision == .deny)
                        "denied"
                    else
                        "unavailable";
                    otel.event(
                        .warn,
                        "subagent",
                        "live_authority_rejected",
                        s.step_ctx,
                        "call_id={s} tool_name={s} generation={d} outcome={s}",
                        .{ c.tool_call.id, c.tool_call.name, resolved.authority.generation, outcome },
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
                    try appendNotExecutedToolResult(
                        t.deps,
                        &s.stream_ctx.provisional_statuses,
                        s.stream_ctx.alloc,
                        t.arena,
                        t.turn_id,
                        c.tool_call,
                        s.advertised_dynamic_tool_names,
                        s.step_ctx,
                        &t.within_turn_suffix,
                        &t.completed_tool_names,
                        &b.step_batch,
                        if (resolved.decision == .deny)
                            "live_authority_denied"
                        else
                            "live_authority_unavailable",
                    );
                    return .next_tool;
                }
                break :live resolved;
            } else null;
            c.action_permission_mode = permissionModeForAction(
                t.job.permission_mode,
                c.root_live_permission_mode,
                if (c.live_authority) |resolved| resolved.authority.permission_mode else null,
            );
            c.action_grants = if (c.live_authority) |resolved|
                resolved.authority.grants
            else
                t.local_grants.items;
            c.status_started = false;
            c.defer_auto_command_lifecycle = try runtime_tool_admission.deferCapturedCommandLifecycleForAutoPermissionNotice(
                t.deps.tool_registry,
                c.call_allocator,
                c.tool_call,
                c.action_permission_mode,
                t.lifecycle.scope.kind,
            );
            if (!runtime_tool_admission.deferVisibleLifecycleUntilAfterPermission(c.tool_call.name) and
                !c.defer_auto_command_lifecycle)
            {
                c.status_started = try runtime_tool_presentation.startToolVisibleLifecycle(t.deps, c.call_allocator, s.step_ctx, s.stream_ctx.provisional_statuses.presentation_group_id, c.tool_call, c.tool_display_target, s.advertised_dynamic_tool_names);
            }
            return .proceed;
        }
    };
}
