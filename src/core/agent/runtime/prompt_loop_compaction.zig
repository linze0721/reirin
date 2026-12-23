//! Agent-loop phases. State is borrowed from the enclosing turn/step/batch.
//! Cleanup stays with its original owner; Flow carries only cross-phase jumps.
const state_module = @import("prompt_loop_state.zig");
const computer_native_history = @import("../../computer/native_history.zig");
const runtime_gateway_step = @import("gateway_step.zig");
const stream_provider = @import("../stream_provider.zig");

pub fn Phases(comptime Support: type) type {
    return struct {
        const State = state_module.State(Support);
        const Flow = state_module.Flow;
        const CompactionContinuation = Support.CompactionContinuation;
        const HistoryTurn = Support.HistoryTurn;
        const appendRecoveryConversationContext = Support.appendRecoveryConversationContext;
        const build_provider_prompt_with_response_language_control = Support.build_provider_prompt_with_response_language_control;
        const code_action_runtime = Support.code_action_runtime;
        const compactContextTransaction = Support.compactContextTransaction;
        const compaction_activity = Support.compaction_activity;
        const otel = Support.otel;
        const finish_steering_handoff = Support.finish_steering_handoff;
        const observe_steering_boundary = Support.observe_steering_boundary;
        const persist_compaction_source = Support.persist_compaction_source;
        const prepareRetainedCompactionWindow = Support.prepareRetainedCompactionWindow;
        const retainCompactionTail = Support.retainCompactionTail;
        const runtime_context_compaction = Support.runtime_context_compaction;
        const runtime_execution_memory = Support.runtime_execution_memory;
        const runtime_interruption = Support.runtime_interruption;
        const runtime_prompt_context = Support.runtime_prompt_context;
        const runtime_telemetry = Support.runtime_telemetry;
        const runtime_look_contracts = Support.runtime_look_contracts;
        const session_runtime = Support.session_runtime;
        const std = Support.std;
        const types = Support.types;
        const with_replyable_conversation_tail = Support.with_replyable_conversation_tail;

        pub noinline fn compact_request(t: *State.Turn, s: *State.Step, a: *State.Attempt) anyerror!Flow {
            var retention_target = runtime_prompt_context.recentContextTarget(t.request_capabilities, a.request_cost.estimated_input_tokens);
            var installed_compaction = false;
            var compact_scratch_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer compact_scratch_state.deinit();
            compact_attempt: while (true) {
                _ = compact_scratch_state.reset(.{ .retain_with_limit = 256 * 1024 });
                const compact_scratch = compact_scratch_state.allocator();
                const uncertain_history_count = @min(
                    t.job.unversioned_history_count,
                    t.job.history.len,
                );
                var prefix_execution = try runtime_execution_memory.buildExecutionMemory(compact_scratch, t.within_turn_suffix.items[t.compacted_suffix_len..]);
                if (t.finalization.agent) |agent| prefix_execution.cot_reviews = try runtime_execution_memory.projectCotReviews(compact_scratch, agent.cot_reviews.items, t.finalization.compacted_execution.tool_steps);
                // The pending user is source too, even before the first tool.
                const active_prefix: ?types.AssistantHistoryTurn = .{
                    .user = t.job.borrowedUserTurn(),
                    .assistant = @constCast(""),
                    .execution = prefix_execution,
                };
                const window = try prepareRetainedCompactionWindow(compact_scratch, t.compaction_history, .{
                    .user = t.job.borrowedUserTurn(),
                    .assistant = @constCast(""),
                    .execution = prefix_execution,
                }, t.request_capabilities, a.request_cost.estimated_input_tokens, t.deps.agent_stream_provider, .{ .provider = t.job.provider, .model = s.gateway_model }, .{ .target = retention_target });
                if (window.source.len == 0) {
                    if (s.context_overflow_recovery == .pending or a.request_cost.estimated_input_tokens > (runtime_prompt_context.usableInputTokens(t.request_capabilities) orelse std.math.maxInt(usize))) {
                        if (retention_target == 0) {
                            otel.event(.err, "context_compaction", "retention_exhausted", s.step_ctx, "estimated_tokens={d}", .{a.request_cost.estimated_input_tokens});
                            return error.ContextCapacityExceeded;
                        }
                        otel.event(.warn, "context_compaction", "retention_forced_zero", s.step_ctx, "estimated_tokens={d} retention_target={d}", .{ a.request_cost.estimated_input_tokens, retention_target });
                        retention_target = 0;
                        continue :compact_attempt;
                    }
                    break :compact_attempt;
                }
                const raw_history_turns = session_runtime.rawHistoryTurnCount(t.compaction_history);
                const active_cut: runtime_execution_memory.CompactedExecutionBoundary = if (window.cut.turns == raw_history_turns) .{
                    .tool_steps = window.cut.tool_steps,
                    .steering = window.cut.steering,
                } else .{};
                const next_compacted_suffix_len = t.compacted_suffix_len + try runtime_execution_memory.retainedMessageOffset(t.within_turn_suffix.items[t.compacted_suffix_len..], active_cut);
                const result_storage: runtime_context_compaction.ResultStorage =
                    if (t.config.session_child_capability) |capability|
                        .{ .managed = capability }
                    else if (t.config.tool_result_dir) |dir|
                        .{ .legacy_dir = dir }
                    else
                        .unavailable;
                const compaction_source_message_count = window.source.len;
                var continuation_projection = try build_provider_prompt_with_response_language_control(
                    compact_scratch,
                    t.stable_prefix.items,
                    s.ephemeral_overlay.items,
                    &.{},
                    t.current_user_effective,
                    t.within_turn_suffix.items,
                    t.config.origin,
                    t.config.guide_response_language,
                    .{ .role = .user, .content = "", .context_origin = .handoff },
                    window.retained_messages,
                    next_compacted_suffix_len,
                    t.within_turn_suffix.items.len,
                    t.config.provider_capabilities.protocol,
                );
                try appendRecoveryConversationContext(
                    compact_scratch,
                    &continuation_projection.messages,
                    t.recovery_strategy,
                );
                var continuation_request = a.request_data;
                continuation_request.instructions = continuation_projection.instructions.items;
                const base_continuation_messages = if (a.vision_policy.route == .fallback)
                    try runtime_look_contracts.project_text_only_messages(
                        compact_scratch,
                        continuation_projection.messages.items,
                        continuation_projection.current_user_index,
                        t.job.authorized_image_catalog,
                    )
                else
                    continuation_projection.messages.items;
                const computer_continuation_messages = try computer_native_history.project(
                    compact_scratch,
                    base_continuation_messages,
                    continuation_request.tools.computer,
                );
                const replay_signed_protocol = if (t.config.provider_capabilities.protocol) |proto|
                    proto != .@"openai-chat-completions"
                else
                    false;
                const code_continuation_messages = try code_action_runtime.projectWithOptions(
                    compact_scratch,
                    computer_continuation_messages,
                    .{ .provider = t.job.provider, .model = s.gateway_model },
                    .{
                        .fold_epoch_bytes = if (replay_signed_protocol)
                            code_action_runtime.replay_signed_fold_epoch_bytes
                        else
                            code_action_runtime.fold_epoch_bytes,
                        .invalidate_signed_replay = replay_signed_protocol,
                    },
                );
                continuation_request.messages = try with_replyable_conversation_tail(
                    compact_scratch,
                    code_continuation_messages,
                );
                const handoff_message_index: usize = 0;
                std.debug.assert(continuation_request.messages[handoff_message_index].context_origin == .handoff);
                const continuation = CompactionContinuation{
                    .request = continuation_request,
                    .handoff_message_index = handoff_message_index,
                };
                const refine = window.refine_budget(compact_scratch, t.deps.agent_stream_provider, continuation, t.request_capabilities, a.request_cost.estimated_input_tokens, &retention_target) catch |err| blk: {
                    if (err == error.Cancelled and t.config.cancel_flag.load(.seq_cst)) break :blk false;
                    return err;
                };
                if (refine) continue :compact_attempt;
                const next_compaction_count = t.compaction_count + 1;
                try persist_compaction_source(t.deps, t.finalization, compact_scratch, t.job, t.within_turn_suffix.items, s.gateway_model, t.selected_fast_mode, t.route_fast_mode, t.semantic_limit, t.semantic_attempt, t.preserved_tool_evidence, s.step_ctx);
                const summary_request = a.request_data;
                var compaction_failure: ?compaction_activity.ErrorProvenance = null;
                const transaction_result = compactContextTransaction(t.arena, t.deps, .{
                    .trigger = a.compaction_trigger,
                    .automatic_enabled = t.config.auto_compaction,
                    .automatic_trigger_tokens = t.config.compaction_trigger_tokens,
                    .activity_origin = if (s.context_overflow_recovery == .pending) .provider_overflow else .automatic,
                    .failure_provenance = &compaction_failure,
                    .provider = t.job.provider,
                    .working_capabilities = t.request_capabilities,
                    .request_tokens = a.request_cost.estimated_input_tokens,
                    .source_tokens = a.request_cost.estimated_input_tokens,
                    .continuation = continuation,
                    .summary_prefix = if (s.context_overflow_recovery != .pending and a.request_cost.estimated_input_tokens <= (runtime_prompt_context.usableInputTokens(t.request_capabilities) orelse std.math.maxInt(usize))) summary_request else null,
                    .summary_boundary = try runtime_prompt_context.describe_compaction_boundary(compact_scratch, window.cut, raw_history_turns + 1 - window.cut.turns),
                    .active_prefix = active_prefix,
                    .retained_from = window.cut,
                    .newest_exchange_tokens = window.newest_exchange_tokens,
                    .source_messages = window.source,
                    .uncertain_source_message_count = if (uncertain_history_count > 0) compaction_source_message_count else 0,
                    .result_storage = result_storage,
                    .api_key = t.active_api_key,
                    .credential_source = t.job.credential_source,
                    .account_id = t.job.account_id,
                    .session_id = t.lifecycle.scope.session_id,
                    .retry_count = t.config.gateway_retry_count,
                    .cancel_flag = t.config.cancel_flag,
                    .trace_ctx = s.step_ctx,
                    .removed_turn_count = window.cut.turns,
                    .compaction_count = next_compaction_count,
                    .compaction_strategy = t.config.compaction_strategy,
                    .snapcompact_overflow = t.config.snapcompact_overflow,
                    .provider_protocol = t.config.provider_capabilities.protocol,
                }) catch |err| {
                    if (compaction_activity.failure(err, .preparation, t.config.cancel_flag.load(.seq_cst)).outcome == .cancelled) {
                        runtime_telemetry.traceCancelObserved(s.step_ctx, false);
                        try s.stream_ctx.finish_code_action(.failed);
                        try runtime_interruption.persistCompactionInterruptedTurnOnce(
                            t.deps,
                            t.finalization,
                            t.job,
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
                    if (t.deps.compaction_failure) |out| out.* = compaction_failure;
                    return err;
                };
                const transaction = transaction_result orelse
                    return error.ContextCapacityExceeded;
                const retained_tail = try retainCompactionTail(
                    t.arena,
                    t.compaction_history,
                    window.cut,
                    t.deps.agent_stream_provider,
                    .{ .provider = t.job.provider, .model = s.gateway_model },
                );
                const next_history = try t.arena.alloc(HistoryTurn, retained_tail.retained_history.len + 1);
                t.active_compaction_handoff = .{
                    .role = .user,
                    .content = transaction.compacted.handoff,
                    .images = transaction.compacted.frames,
                    .context_origin = .handoff,
                    .snapcompact_archive = transaction.compacted.snapcompact_archive,
                };
                t.active_compaction_history_tail = retained_tail.retained_messages;
                next_history[0] = .{ .compacted_summary = .{
                    .summary = transaction.compacted.handoff,
                    .removed_turn_count = window.cut.turns,
                    .compaction_count = next_compaction_count,
                    .frames = transaction.compacted.frames,
                    .snapcompact_archive = transaction.compacted.snapcompact_archive,
                    .retained_turn_count = retained_tail.retained_history.len,
                } };
                @memcpy(next_history[1..], retained_tail.retained_history);
                t.compaction_history = next_history;
                t.compacted_suffix_len = next_compacted_suffix_len;
                t.compacted_suffix_replay_strip_end = t.within_turn_suffix.items.len;
                const prev_compacted_tool_steps = t.finalization.compacted_execution.tool_steps;
                t.finalization.compacted_execution = .{
                    .tool_steps = prev_compacted_tool_steps + active_cut.tool_steps,
                    .steering = t.finalization.compacted_execution.steering + active_cut.steering,
                };
                t.finalization.compacted_replay_strip_tool_steps_end = prev_compacted_tool_steps + prefix_execution.tool_steps.len;
                t.finalization.compacted_replay_strip_protocol = t.config.provider_capabilities.protocol;
                t.compaction_count = next_compaction_count;
                if (s.context_overflow_recovery == .pending) {
                    s.context_overflow_recovery = .used;
                }
                otel.event(
                    .info,
                    "context_compaction",
                    "installed",
                    s.step_ctx,
                    "request_bytes_before={d} estimated_tokens_before={d} handoff_bytes={d} accepted_tokens={d}",
                    .{ a.request_cost.serialized_bytes, a.request_cost.estimated_input_tokens, transaction.compacted.handoff.len, transaction.accepted_tokens },
                );
                t.agent.request_token_calibration = null;
                // A genuine compaction starts a new KV-cache window: unfreeze
                // wire tool declarations, drop removed-tool tombstones, and
                // refresh deferred/updated dynamic tools without injecting any
                // synthetic user messages.
                t.agent.onCompactionBoundary();
                t.locked_computer_config = null;
                t.frozen_removed_dynamic_tool_names = &.{};
                {
                    var refreshed: std.ArrayList(stream_provider.DynamicFunctionTool) = .empty;
                    try refreshed.ensureTotalCapacity(t.arena, t.selected_dynamic_tools.items.len + t.config.initial_dynamic_tools.len);
                    for (t.selected_dynamic_tools.items) |existing| {
                        if (existing.unavailable) continue;
                        refreshed.appendAssumeCapacity(existing);
                    }
                    merge_initial: for (t.config.initial_dynamic_tools) |tool| {
                        if (tool.unavailable) continue;
                        for (refreshed.items) |*existing| {
                            if (!std.mem.eql(u8, existing.name, tool.name)) continue;
                            existing.* = tool;
                            continue :merge_initial;
                        }
                        refreshed.appendAssumeCapacity(tool);
                    }
                    t.selected_dynamic_tools = refreshed;
                    _ = try runtime_gateway_step.snapshotDynamicTools(s.overlay_arena, t.arena, t.deps, &t.selected_dynamic_tools, null);
                    var kept: usize = 0;
                    for (t.selected_dynamic_tools.items) |tool| {
                        if (tool.unavailable) continue;
                        t.selected_dynamic_tools.items[kept] = tool;
                        kept += 1;
                    }
                    t.selected_dynamic_tools.items.len = kept;
                    s.advertised_dynamic_tools = try t.arena.dupe(stream_provider.DynamicFunctionTool, t.selected_dynamic_tools.items);
                    try t.agent.rememberSentDynamicTools(s.advertised_dynamic_tools);
                    s.advertised_dynamic_tool_names = try runtime_gateway_step.callableDynamicToolNames(t.arena, s.advertised_dynamic_tools);
                }
                s.request_rebuilt_since_attempt = true;
                installed_compaction = true;
                break :compact_attempt;
            }
            if (installed_compaction) {
                // A message queued while the compaction ran must ride the
                // rebuilt request, not wait for the reply after it.
                const post_compaction_action = try observe_steering_boundary(
                    t.deps,
                    t.arena,
                    s.overlay_arena,
                    &t.within_turn_suffix,
                    t.turn_id,
                    t.config.origin,
                    .model,
                );
                if (post_compaction_action == .handoff) {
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
                return .retry_attempt;
            }
            return .proceed;
        }
    };
}
