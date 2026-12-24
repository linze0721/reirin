//! Agent-loop phases. State is borrowed from the enclosing turn/step/batch.
//! Cleanup stays with its original owner; Flow carries only cross-phase jumps.
const state_module = @import("prompt_loop_state.zig");
const prompt_loop_compaction = @import("prompt_loop_compaction.zig");
const prompt_loop_recovery = @import("prompt_loop_recovery.zig");
const computer_screenshots = @import("../../computer/screenshots.zig");
const computer_native = @import("../../computer/native.zig");
const builtin_tools = @import("../../../builtins/tools.zig");
const model_tool_schema = @import("../../tooling/model_tool_schema.zig");
const computer_native_history = @import("../../computer/native_history.zig");
const read_supersession = @import("read_supersession.zig");
const collections = @import("../../shared/collections.zig");
const assembly_fingerprint = @import("assembly_fingerprint.zig");

pub fn Phases(comptime Support: type) type {
    return struct {
        const State = state_module.State(Support);
        const Flow = state_module.Flow;
        const ProviderAdmission = Support.ProviderAdmission;
        const ProviderEventContext = Support.ProviderEventContext;
        const agent_stream_provider = Support.agent_stream_provider;
        const appendRecoveryConversationContext = Support.appendRecoveryConversationContext;
        const assistant_prefill_recovery_prompt = Support.assistant_prefill_recovery_prompt;
        const build_provider_prompt_with_response_language_control = Support.build_provider_prompt_with_response_language_control;
        const clearAutoRetryStatusIfNeeded = Support.clearAutoRetryStatusIfNeeded;
        const clearRecoveryCheckpointOnUserCancel = Support.clearRecoveryCheckpointOnUserCancel;
        const code_action_runtime = Support.code_action_runtime;
        const copyLatestStopPartial = Support.copyLatestStopPartial;
        const otel = Support.otel;
        const effectiveRecoveryToolEvidence = Support.effectiveRecoveryToolEvidence;
        const failureStatus = Support.failureStatus;
        const finishPendingCancelledCalls = Support.finishPendingCancelledCalls;
        const finishRecoveryPaused = Support.finishRecoveryPaused;
        const io_mod = Support.io_mod;
        const materializeConfirmedProviderTools = Support.materializeConfirmedProviderTools;
        const mem_utils = Support.mem_utils;
        const model_capabilities = Support.model_capabilities;
        const normalize_request_tool_calls = Support.normalize_request_tool_calls;
        const observe_parent_delivery = Support.observe_parent_delivery;
        const onProviderEvent = Support.onProviderEvent;
        const pausedRequiredAction = Support.pausedRequiredAction;
        const persistRecoveryCheckpoint = Support.persistRecoveryCheckpoint;
        const postToolAssistantPrefillRejection = Support.postToolAssistantPrefillRejection;
        const project_call_arguments = Support.project_call_arguments;
        const projected_read_tool_result_arguments = Support.projected_read_tool_result_arguments;
        const provider_admission_admit = Support.provider_admission_admit;
        const pushNetworkRecord = Support.pushNetworkRecord;
        const pushTerminalAutoRetryStatusIfNeeded = Support.pushTerminalAutoRetryStatusIfNeeded;
        const recoveryPauseRequested = Support.recoveryPauseRequested;
        const registered_request_union_schema = Support.registered_request_union_schema;
        const restorePromptAfterTerminalFailure = Support.restorePromptAfterTerminalFailure;
        const retainCompletedResultInTurnArena = Support.retainCompletedResultInTurnArena;
        const runtime_context_deltas = Support.runtime_context_deltas;
        const runtime_assistant_stream = Support.runtime_assistant_stream;
        const runtime_execution_memory = Support.runtime_execution_memory;
        const runtime_gateway_step = Support.runtime_gateway_step;
        const runtime_interruption = Support.runtime_interruption;
        const runtime_prompt_context = Support.runtime_prompt_context;
        const runtime_telemetry = Support.runtime_telemetry;
        const runtime_look_contracts = Support.runtime_look_contracts;
        const shouldRecoverContextOverflow = Support.shouldRecoverContextOverflow;
        const snapcompact_compaction = Support.snapcompact_compaction;
        const std = Support.std;
        const streamCompletion = Support.streamCompletion;
        const streamCompletionPtr = Support.streamCompletionPtr;
        const streamFailure = Support.streamFailure;
        const streamReplaySafe = Support.streamReplaySafe;
        const streamSucceeded = Support.streamSucceeded;
        const stripHandoffFrames = Support.stripHandoffFrames;
        const types = Support.types;
        const visionPolicy = Support.visionPolicy;
        const with_replyable_conversation_tail = Support.with_replyable_conversation_tail;

        fn request_credential(t: *const State.Turn) agent_stream_provider.CredentialLease {
            return if (t.job.credential_source == .host_managed)
                .host_managed
            else
                .{ .direct = .{
                    .secret_bytes = t.active_api_key,
                    .source = t.job.credential_source orelse .configured,
                    .account_id = t.job.account_id,
                } };
        }

        pub fn run_attempts(t: *State.Turn, s: *State.Step) anyerror!Flow {
            while (true) {
                var preparing_tools = true;
                defer if (preparing_tools) s.finishToolPreparation();
                var attempt_state: State.Attempt = .{};
                const a = &attempt_state;
                a.prepared_request_body = null;
                defer if (a.prepared_request_body) |body| mem_utils.free(std.heap.c_allocator, body);
                switch (try prepare_request(t, s, a)) {
                    .proceed => {},
                    .retry_attempt => continue,
                    else => |flow| return flow,
                }
                if (t.capture_request) |capture| {
                    // Freeze precisely the normal projection. In particular,
                    // do not measure/compact it: either may execute a model.
                    capture.snapshot = try @import("review_scope.zig").Snapshot.init(
                        capture.allocator,
                        t.deps.agent_stream_provider,
                        request_credential(t),
                        t.lifecycle.scope.session_id,
                        a.request_data,
                    );
                    return .done;
                }
                switch (try measure_request(t, s, a)) {
                    .proceed => {},
                    .retry_attempt => continue,
                    else => |flow| return flow,
                }
                if (s.context_overflow_recovery == .pending) {
                    otel.event(.err, "context_compaction", "overflow_recovery_incomplete", s.step_ctx, "estimated_tokens={d}", .{if (a.request_cost_for_attempt) |cost| cost.estimated_input_tokens else 0});
                    return error.ContextCapacityExceeded;
                }
                const assembly_window_key: assembly_fingerprint.WindowKey = .{
                    .provider = t.job.provider.label(),
                    .model = s.gateway_model,
                    .compaction_count = t.compaction_count,
                };
                if (t.config.tool_call_mode == .native and
                    a.request_data.tool_choice != .none and
                    a.request_data.vision_mode != .required)
                {
                    try t.agent.ensureFrozenToolWindow(assembly_window_key, a.request_data.tools);
                }
                const assembly_obs = try t.agent.observeAssemblyFingerprint(
                    s.overlay_arena,
                    assembly_window_key,
                    a.request_data,
                    s.step_ctx,
                );
                s.last_assembly_observation = assembly_obs;
                t.summary_accumulator.prepareTokenRequest();
                runtime_assistant_stream.pushTokenProgressUpdate(&s.stream_ctx, .changed) catch |progress_err| {
                    otel.log(.err, "agent", s.step_ctx, "token progress publication failed source=gateway_prepare err={s}", .{@errorName(progress_err)});
                };
                a.gateway_wait_started_ms = io_mod.milliTimestamp();
                a.gateway_delivery = runtime_gateway_step.DeliveryCertainty.init();
                a.gateway_attempt_evidence = .{};
                var provider_events = ProviderEventContext{
                    .stream = &s.stream_ctx,
                    .required_look = a.vision_mode == .required,
                };
                var provider_admission = ProviderAdmission{
                    .deps = t.deps,
                    .stream = &s.stream_ctx,
                    .pending_status = &t.pending_auto_retry_status,
                };
                const model_request = agent_stream_provider.ModelRequest{
                    .credential = request_credential(t),
                    .session_id = t.lifecycle.scope.session_id,
                    .model = s.gateway_model,
                    .retry_count = t.config.gateway_retry_count,
                    .retry_attempt = t.semantic_attempt + 1,
                    .instructions = a.request_data.instructions,
                    .messages = a.request_data.messages,
                    .tools = a.request_data.tools,
                    .tool_choice = a.request_data.tool_choice,
                    .vision_mode = a.request_data.vision_mode,
                    .provider_options = a.request_data.provider_options,
                    .budget = a.request_data.budget,
                    .prepared_request_body = a.prepared_request_body,
                    .assembly_fingerprint = assembly_obs.fingerprint.hex,
                    .trace_ctx = s.step_ctx,
                    .content_capture_limit = null,
                    .cooperative_pulse = t.deps.cooperative_transport_pulse,
                    .delivery = &a.gateway_delivery,
                    .attempt_evidence = &a.gateway_attempt_evidence,
                    .events = .{ .context = &provider_events, .emit_fn = onProviderEvent },
                    .admission = .{ .context = &provider_admission, .admit_fn = provider_admission_admit },
                    .cancel_flag = t.config.cancel_flag,
                    .provider_attempt_owner = .agent,
                    .usage_origin = t.deps.usage_origin,
                };
                // Retain the root's warm request prefix for forked subagents, `/review`, and same-prefix stop verification.
                const retain_review_scope = t.config.retain_review_scope or t.deps.turn_checklist != null or collections.containsString(t.config.advertised_tool_names, "subagent");
                if (retain_review_scope and t.config.origin == .root and t.lifecycle.scope.kind != .subagent) {
                    // Optional review evidence never fails the root request; the
                    // review falls back to changed files when no snapshot exists.
                    t.agent.retainReviewScope(t.deps.agent_stream_provider, model_request.credential, model_request.session_id, a.request_data, assembly_obs.fingerprint) catch |err| {
                        otel.log(.warn, "agent", s.step_ctx, "review scope retention failed err={s}", .{@errorName(err)});
                        t.agent.clearReviewScope();
                    };
                }
                // Tool settlement can checkpoint before steering is drained.
                // All delivery paths converge here after request preparation,
                // including steering queued during compaction. Do not rebuild
                // execution memory for an unchanged suffix or a transport retry.
                const checkpoint = t.finalization.recovery_checkpoint;
                const checkpointed_suffix_len = if (checkpoint) |saved| saved.suffix_len else 0;
                if (t.within_turn_suffix.items.len > checkpointed_suffix_len) {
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
                        if (checkpoint) |saved| saved.consumed_attempts else t.semantic_attempt,
                        if (checkpoint) |saved| saved.outstanding_reservation else false,
                        if (checkpoint) |saved| saved.cause else t.recovery_cause,
                        if (checkpoint) |saved| saved.strategy else t.recovery_strategy,
                        if (checkpoint) |saved| saved.tool_evidence else t.preserved_tool_evidence,
                        s.step_ctx,
                    );
                }
                var keep_speculation = false;
                defer if (!keep_speculation) s.stream_ctx.discardSpeculation();
                if (comptime !@import("builtin").single_threaded) {
                    if (t.config.tool_call_mode == .code and t.config.speculation and t.recovery_strategy != .reconcile_tool and
                        a.vision_mode != .required and t.lifecycle.view.pre_tool_use_handlers.len == 0)
                    {
                        s.stream_ctx.speculation_text_start = s.stream_ctx.raw_text.items.len;
                        const speculation = @import("speculation.zig").Speculation;
                        // The same thread-safe host allocator backs the usage
                        // ledger and independent code-mode worker arenas.
                        const backing = t.deps.usage_allocator;
                        s.stream_ctx.speculation = speculation.create(backing, t.deps, t.config.code_language, t.mutation_epoch, t.config.cancel_flag, .{
                            .telemetry_ctx = s.step_ctx,
                            .skill_locations = if (t.skills.catalog) |catalog| &catalog.locations else null,
                            .banned_skill_names = t.skills.banned_names,
                            .call_allocator = backing,
                            .result_allocator = backing,
                            .call = undefined,
                            .authority = .ordinary,
                            .credential = model_request.credential,
                            .permission_mode = t.job.permission_mode,
                            .root_user_intent_context = t.root_user_intent_context,
                            .current_turn_messages = t.within_turn_suffix.items,
                            .session_grants = t.local_grants.items,
                            .advertised_dynamic_tool_names = s.advertised_dynamic_tool_names,
                            .max_tool_result_bytes = t.config.max_tool_result_bytes,
                            .step_id = s.step_ctx.step_id,
                        }, t.config.advertised_tool_names, s.advertised_dynamic_tools) catch null;
                    }
                }
                const stream_attempt = stream: {
                    // Release the serialized request body as soon as the provider
                    // call returns so it does not overlap with observe_response
                    // and recovery checkpoint persistence.
                    defer if (a.prepared_request_body) |body| {
                        mem_utils.free(std.heap.c_allocator, body);
                        a.prepared_request_body = null;
                    };
                    break :stream runtime_gateway_step.streamModelCompletion(
                        t.deps.agent_stream_provider,
                        t.arena,
                        model_request,
                        t.deps.usage,
                        t.deps.usage_allocator,
                    );
                };
                s.stream_result = stream_attempt catch |err| {
                    s.stream_ctx.discardSpeculation();
                    if (a.gateway_attempt_evidence.callback_error) |callback_error| {
                        defer restorePromptAfterTerminalFailure(t.deps, t.job, t.config);
                        pushTerminalAutoRetryStatusIfNeeded(
                            t.deps,
                            t.recovery_strategy != null,
                            t.semantic_attempt,
                            t.semantic_limit,
                            types.ModelFailureDiagnostic.init(@errorName(callback_error)),
                        ) catch |publication_error| {
                            otel.log(.err, "agent", s.step_ctx, "terminal callback failure publication failed err={s}", .{@errorName(publication_error)});
                            return callback_error;
                        };
                        t.pending_auto_retry_status = null;
                        return callback_error;
                    }
                    switch (try prompt_loop_recovery.Phases(Support).recover_transport(t, s, a, err)) {
                        .proceed => unreachable,
                        .retry_attempt => continue,
                        else => |flow| return flow,
                    }
                };
                if (streamCompletion(s.stream_result).tool_calls.len > 0) s.beginToolPreparation();
                switch (try observe_response(t, s, a)) {
                    .proceed => {},
                    .retry_attempt => continue,
                    else => |flow| return flow,
                }

                switch (try prompt_loop_recovery.Phases(Support).recover_http(t, s, a)) {
                    .proceed => {},
                    .retry_attempt => continue,
                    else => |flow| return flow,
                }

                switch (try accept_response(t, s, a)) {
                    .proceed => {},
                    .retry_attempt => continue,
                    else => |flow| return flow,
                }

                switch (try prompt_loop_recovery.Phases(Support).recover_completion(t, s, a)) {
                    .proceed => {},
                    .retry_attempt => continue,
                    else => |flow| return flow,
                }

                s.successful_gateway_model = s.gateway_model;
                s.successful_request_cost = a.request_cost_for_attempt;
                s.successful_vision_route = a.vision_route;
                s.successful_vision_mode = a.vision_mode;
                s.successful_recovery_strategy = t.recovery_strategy;
                retainCompletedResultInTurnArena(&s.stream_result);
                preparing_tools = false;
                keep_speculation = true;
                break;
            }
            return .proceed;
        }

        fn prepare_request(t: *State.Turn, s: *State.Step, a: *State.Attempt) anyerror!Flow {
            if (s.reset_stream_for_next_attempt) {
                try s.stream_ctx.beginRecoveryAttempt();
                s.reset_stream_for_next_attempt = false;
            }
            s.gateway_model = t.job.model;
            if (recoveryPauseRequested(t.config)) {
                t.recovery_strategy = .pause;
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
                    t.semantic_attempt,
                    false,
                    t.recovery_cause,
                    t.recovery_strategy,
                    t.preserved_tool_evidence,
                    s.step_ctx,
                );
                try finishRecoveryPaused(
                    t.deps,
                    t.finalization,
                    &s.stream_ctx,
                    t.arena,
                    &t.finish_trace,
                    t.recovery_cause,
                    t.semantic_attempt,
                    t.semantic_limit,
                    pausedRequiredAction(t.preserved_tool_evidence),
                    t.latest_recovery_diagnostic,
                );
                t.pending_auto_retry_status = null;
                return .done;
            }
            // The provider-attempt budget is deliberately not a turn limit:
            // transient failures keep recovering autonomously (throttled past
            // the billable window, stall-stopped when nothing progresses, and
            // always esc-cancellable). Only a lifecycle pause flag parks a turn.

            a.just_rebuilt_request = s.request_rebuilt_since_attempt and t.active_compaction_handoff != null and s.context_overflow_recovery != .pending;
            s.request_rebuilt_since_attempt = false;
            switch (try prepare_provider_prompt(t, s)) {
                .proceed => {},
                else => |flow| return flow,
            }
            otel.event(.debug, "agent", "before_provider_preflight", s.step_ctx, "model={s} messages={d}", .{ s.gateway_model, s.gateway_instructions.items.len + s.gateway_messages.items.len });
            a.vision_policy = visionPolicy(
                t.request_capabilities.image_input_support,
                t.config.provider_capabilities.vision_fallback,
                t.deps.tool_registry.lookup("look") != null,
                t.pending_image_ids.len > 0,
            );
            a.vision_route = if (a.vision_policy.route == .fallback)
                .text_only
            else
                .native_images;
            a.vision_mode = a.vision_policy.mode;
            otel.event(
                .info,
                "agent",
                "vision_policy",
                s.step_ctx,
                "model={s} image_support={s} route={s} mode={s} pending_images={d}",
                .{
                    s.gateway_model,
                    @tagName(t.request_capabilities.image_input_support),
                    @tagName(a.vision_policy.route),
                    @tagName(a.vision_mode),
                    t.pending_image_ids.len,
                },
            );
            try appendRecoveryConversationContext(
                s.overlay_arena,
                &s.gateway_messages,
                t.recovery_strategy,
            );
            const recovery_source_messages = if (t.request_capabilities.image_input_support == .native)
                s.gateway_messages.items
            else
                try stripHandoffFrames(s.overlay_arena, s.gateway_messages.items);
            const projected_request_messages = blk: {
                if (t.job.authorized_image_catalog.len == 0 and t.job.images.len == 0) {
                    break :blk recovery_source_messages;
                }
                break :blk switch (a.vision_policy.route) {
                    .native => try runtime_look_contracts.project_native_messages(
                        s.overlay_arena,
                        recovery_source_messages,
                        s.current_user_message_index,
                        t.deps.agent_stream_provider,
                        .{ .provider = t.job.provider, .model = s.gateway_model },
                    ),
                    .fallback => fallback: {
                        if (t.job.authorized_image_catalog.len == 0) {
                            return error.MissingAuthorizedImageCatalog;
                        }
                        break :fallback try runtime_look_contracts.project_text_only_messages(
                            s.overlay_arena,
                            recovery_source_messages,
                            s.current_user_message_index,
                            t.job.authorized_image_catalog,
                        );
                    },
                    .unavailable => switch (t.request_capabilities.image_input_support) {
                        .unknown => {
                            otel.event(.err, "model_catalog", "image_gate", s.step_ctx, "model={s} image_support=unknown err=ModelImageCapabilityUnavailable", .{s.gateway_model});
                            return error.ModelImageCapabilityUnavailable;
                        },
                        .non_native => {
                            otel.event(.err, "model_catalog", "image_gate", s.step_ctx, "model={s} image_support=non_native err=SubscriptionNativeImageUnavailable", .{s.gateway_model});
                            return error.SubscriptionNativeImageUnavailable;
                        },
                        .native => unreachable,
                    },
                };
            };
            if (a.vision_policy.route == .native and projected_request_messages.len < recovery_source_messages.len) {
                otel.log(.debug, "history", s.step_ctx, "native_vision_history_projected removed_messages={d} reason=native_image_input", .{
                    recovery_source_messages.len - projected_request_messages.len,
                });
            }
            // History projectors depend only on the registered tool schemas,
            // never on this request's advertised list or look mode, so old
            // calls and results keep the bytes they were first sent with.
            const terminal_request_eligible = registered_request_union_schema(t.deps.tool_registry, "shell");
            const subagent_request_eligible = registered_request_union_schema(t.deps.tool_registry, "subagent");
            const read_tool_result_request_eligible = registered_request_union_schema(t.deps.tool_registry, "read_tool_result");
            const history_projection = try t.history_projection_cache.project(
                s.overlay_arena,
                t.deps.tool_registry,
                terminal_request_eligible,
                subagent_request_eligible,
                recovery_source_messages,
                projected_request_messages,
                s.current_user_message_index,
                .{
                    .selection = .{ .provider = t.job.provider, .model = s.gateway_model },
                    .compaction_count = t.compaction_count,
                    .image_route = a.vision_policy.route,
                    .image_input_support = t.request_capabilities.image_input_support,
                },
            );
            if (history_projection.terminal_changed or history_projection.subagent_changed) {
                otel.log(.debug, "history", s.step_ctx, "request_tool_history_projected terminal={s} subagent={s} messages={d}", .{
                    if (history_projection.terminal_changed) "true" else "false",
                    if (history_projection.subagent_changed) "true" else "false",
                    history_projection.messages.len,
                });
            }
            const result_request_messages = if (read_tool_result_request_eligible)
                try project_call_arguments(s.overlay_arena, t.deps.tool_registry, .read_tool_result, projected_read_tool_result_arguments, history_projection.messages)
            else
                history_projection.messages;
            if (!t.tool_image_capabilities_resolved and t.request_capabilities.image_input_support == .unknown) {
                for (result_request_messages) |message| {
                    const memory = message.tool_result_memory orelse continue;
                    if (memory.tool_images.len == 0 and memory.tool_image_handle == null) continue;
                    t.request_capabilities = try t.deps.resolve_model_capabilities(t.deps.ctx, s.overlay_arena, s.gateway_model);
                    t.tool_image_capabilities_resolved = t.request_capabilities.image_input_support != .unknown;
                    break;
                }
            }
            // Native Vision may remove tool rows, but all user rows retain
            // their order. Find the current request after those projections.
            const screenshot_history_end = blk: {
                var preceding_users: usize = 0;
                for (recovery_source_messages[0..s.current_user_message_index]) |message| {
                    if (message.role == .user) preceding_users += 1;
                }
                for (result_request_messages, 0..) |message, index| {
                    if (message.role != .user) continue;
                    if (preceding_users == 0) break :blk index;
                    preceding_users -= 1;
                }
                unreachable;
            };
            const prior_replay_projection = if (t.config.provider_capabilities.protocol == .@"openai-chat-completions" and
                strips_prior_turn_chat_completions_reasoning(s.gateway_model))
                try strip_prior_turn_chat_completions_replay(s.overlay_arena, result_request_messages, screenshot_history_end)
            else
                PriorReplayProjection{ .messages = result_request_messages, .history_end = screenshot_history_end };
            // Hydrated screenshots must never enter the turn-lived history
            // projection cache: their storage belongs to this request arena.
            const screenshot_request_messages = try computer_screenshots.project_history(
                s.overlay_arena,
                prior_replay_projection.messages,
                prior_replay_projection.history_end,
                if (t.request_capabilities.image_input_support == .native) t.config.session_child_capability else null,
                t.config.max_tool_result_bytes,
            );
            const scene_request_messages = try computer_screenshots.project_scene_history(
                s.overlay_arena,
                screenshot_request_messages,
                // Chat-completions requires replayed reasoning on tool-call
                // turns, and unlike Messages/Responses it is not prefix-signed.
                t.config.provider_capabilities.protocol != .@"openai-chat-completions",
            );
            const materialized_messages = if (t.request_capabilities.image_input_support == .native) try runtime_execution_memory.materializeToolImages(s.overlay_arena, t.config, scene_request_messages) else scene_request_messages;
            const image_projection = try runtime_gateway_step.projectToolImageMessages(s.overlay_arena, materialized_messages, t.request_capabilities.image_input_support, a.vision_policy.route == .fallback, t.config.max_tool_result_bytes);
            var available_tools: agent_stream_provider.ToolSelection = .{
                .registry = t.deps.tool_registry,
                .advertised_names = t.config.advertised_tool_names,
                .advertised_functions = t.config.advertised_functions,
                .selected_dynamic = s.advertised_dynamic_tools,
            };
            if (t.config.computer_use and t.config.tool_call_mode == .native and
                t.config.origin == .root and t.lifecycle.scope.kind != .subagent)
            {
                if (t.locked_computer_config) |locked| {
                    available_tools.computer = locked.mode;
                    available_tools.computer_display_width = locked.display_width;
                    available_tools.computer_display_height = locked.display_height;
                } else {
                    for (available_tools.advertised_names) |name| {
                        if (!std.mem.eql(u8, name, "desktop")) continue;
                        available_tools.computer = model_capabilities.resolveComputer(
                            t.config.provider_capabilities.protocol,
                            s.gateway_model,
                            t.request_capabilities.computer_override,
                            t.config.computer_native_tools,
                        );
                        break;
                    }
                    if (available_tools.computer == .anthropic_20251124) {
                        const display = if (t.deps.active_computer_display) |active_display|
                            active_display(t.deps.ctx, s.overlay_arena) catch |err| switch (err) {
                                error.OutOfMemory, error.Cancelled => return err,
                                else => blk: {
                                    otel.log(.warn, "agent", s.step_ctx, "active computer display unavailable err={s}", .{@errorName(err)});
                                    break :blk null;
                                },
                            }
                        else
                            null;
                        if (display) |active_display| {
                            const size = try computer_native.screenshotSize(.anthropic_20251124, s.gateway_model, active_display.frame.width, active_display.frame.height);
                            available_tools.computer_display_width = size.width;
                            available_tools.computer_display_height = size.height;
                        } else {
                            // Legacy tools require real display dimensions. Keep the
                            // full desktop tool until an active display is available.
                            available_tools.computer = .none;
                        }
                    }
                    t.locked_computer_config = .{
                        .mode = available_tools.computer,
                        .display_width = available_tools.computer_display_width,
                        .display_height = available_tools.computer_display_height,
                    };
                }
            }
            if (available_tools.advertisedFunction("desktop")) |desktop_schema| {
                const virtual_desktop = desktop_schema.input_schema.properties.ptr == builtin_tools.virtual_desktop_model_schema.input_schema.properties.ptr or
                    desktop_schema.input_schema.properties.ptr == builtin_tools.native_virtual_desktop_model_schema.input_schema.properties.ptr;
                const reduced_schema = if (virtual_desktop) builtin_tools.native_virtual_desktop_model_schema else builtin_tools.native_desktop_model_schema;
                const already_reduced = desktop_schema.input_schema.properties.ptr == reduced_schema.input_schema.properties.ptr;
                if (already_reduced != (available_tools.computer != .none)) {
                    if (available_tools.registry.lookup("desktop")) |desktop| {
                        const functions = try s.overlay_arena.dupe(model_tool_schema.FunctionSchema, available_tools.advertised_functions);
                        for (functions) |*function| {
                            if (!std.mem.eql(u8, function.name, "desktop")) continue;
                            function.* = if (available_tools.computer != .none)
                                reduced_schema
                            else if (virtual_desktop)
                                builtin_tools.virtual_desktop_model_schema
                            else
                                desktop.model_schema;
                        }
                        available_tools.advertised_functions = functions;
                    }
                }
            }
            s.frozen_unavailable_tool_names = &.{};
            if (t.config.tool_call_mode == .native) {
                const freeze_key: assembly_fingerprint.WindowKey = .{
                    .provider = t.job.provider.label(),
                    .model = s.gateway_model,
                    .compaction_count = t.compaction_count,
                };
                if (t.agent.frozenToolWindowFor(freeze_key)) |frozen_window| {
                    const freeze_result = try frozen_window.applyToToolSelection(
                        s.overlay_arena,
                        &available_tools,
                        t.config.advertised_tool_names,
                    );
                    if (freeze_result.enforced) {
                        s.frozen_unavailable_tool_names = freeze_result.removed_names;
                        if (t.config.computer_use and t.config.origin == .root and t.lifecycle.scope.kind != .subagent) {
                            t.locked_computer_config = .{
                                .mode = available_tools.computer,
                                .display_width = available_tools.computer_display_width,
                                .display_height = available_tools.computer_display_height,
                            };
                        }
                        t.agent.noteFrozenMutationSuppressed();
                        otel.event(
                            .warn,
                            "agent",
                            "prefix_freeze_tools_enforced",
                            s.step_ctx,
                            "removed={d} deferred_added={d} schema_or_config_suppressed={} compaction_count={d} model={s}",
                            .{
                                freeze_result.removed_names.len,
                                freeze_result.deferred_added_names.len,
                                freeze_result.schema_or_config_suppressed,
                                t.compaction_count,
                                s.gateway_model,
                            },
                        );
                        if (freeze_result.deferred_added_names.len > 0) {
                            const newly_deferred = try t.agent.recordDeferredTools(s.overlay_arena, freeze_result.deferred_added_names);
                            if (newly_deferred.len > 0 and t.capture_request == null) {
                                const joined = try std.mem.join(s.overlay_arena, ", ", newly_deferred);
                                const notice = try std.fmt.allocPrint(
                                    s.overlay_arena,
                                    "New tool declarations ({s}) will become available after the next compaction or model switch (tools[] frozen for current KV cache window).",
                                    .{joined},
                                );
                                try t.deps.push_system_notice(t.deps.ctx, notice);
                            }
                        }
                    }
                }
            }
            const replay_signed_protocol = if (t.config.provider_capabilities.protocol) |proto|
                proto != .@"openai-chat-completions"
            else
                false;
            const computer_request_messages = try computer_native_history.project(s.overlay_arena, image_projection.messages, available_tools.computer);
            const code_projected_messages = try code_action_runtime.projectWithOptions(
                s.overlay_arena,
                computer_request_messages,
                .{ .provider = t.job.provider, .model = s.gateway_model },
                .{
                    .fold_epoch_bytes = if (replay_signed_protocol)
                        code_action_runtime.replay_signed_fold_epoch_bytes
                    else
                        code_action_runtime.fold_epoch_bytes,
                    .invalidate_signed_replay = replay_signed_protocol,
                },
            );
            a.request_messages = try with_replyable_conversation_tail(s.overlay_arena, code_projected_messages);
            // Repeated tool failure reminders are never injected as `.role = .user`
            // (which breaks Radix KV caching and elevates L39 </think> closure).
            // Identical >=3x failures are annotated at write-time in the `.tool` XML tag.
            if (a.request_messages.ptr != image_projection.messages.ptr) {
                otel.event(.debug, "history", "assistant_tail_continued", s.step_ctx, "messages={d}", .{image_projection.messages.len});
            }
            // Tool images withheld because the catalog could not confirm image
            // input are invisible in the transcript otherwise. Tell the user
            // once per turn, and only when the catalog itself is known to be
            // down; a confirmed model without image input relies on the
            // model-facing notice instead.
            if (image_projection.stripped and !t.tool_image_strip_notified and
                t.request_capabilities.image_input_support == .unknown and
                t.deps.model_catalog_unavailable != null and t.deps.model_catalog_unavailable.?(t.deps.ctx))
            {
                t.tool_image_strip_notified = true;
                try t.deps.push_text(t.deps.ctx, .{ .operational = "Images from tools aren't reaching the model right now because image support couldn't be confirmed (model catalog unavailable). reirin will retry automatically as the catalog recovers." });
                try t.deps.push_text(t.deps.ctx, .{ .operational = "\n" });
            }
            var provider_opts = model_capabilities.resolveProviderOptionsForCapabilities(t.request_capabilities, t.config.effort, t.route_fast_mode);
            if (provider_opts.parallel_tool_calls == null and
                t.config.tool_call_mode == .native and
                t.config.provider_capabilities.protocol == .@"openai-chat-completions" and
                enables_default_parallel_tool_calls_chat_completions(s.gateway_model))
            {
                provider_opts.parallel_tool_calls = true;
            }
            runtime_telemetry.traceGatewayProviderOptions(s.step_ctx, s.gateway_model, t.route_fast_mode, t.config.effort, provider_opts);
            // Fast drops silently when the catalog cannot confirm support.
            // Tell the user once per turn, but only when the catalog itself is
            // known to be down; a reachable catalog that simply lacks fast
            // metadata for the model stays quiet.
            if (t.route_fast_mode and !provider_opts.fast and !t.fast_unavailable_notified and
                t.deps.model_catalog_unavailable != null and t.deps.model_catalog_unavailable.?(t.deps.ctx))
            {
                t.fast_unavailable_notified = true;
                try t.deps.push_text(t.deps.ctx, .{ .operational = "Fast mode is unavailable for this model right now; continuing at standard speed." });
                try t.deps.push_text(t.deps.ctx, .{ .operational = "\n" });
            }
            const tool_choice: types.ToolChoice = if (t.recovery_strategy == .reconcile_tool) .none else .auto;
            if (t.config.tool_call_mode == .code) {
                // A forked child's inherited instructions already end with the
                // parent's pinned code-mode prompt; repeating it would break
                // the warm parent prefix.
                if (t.config.forked_parent_prefix == null) {
                    const current_prompt = try code_action_runtime.prompt(s.overlay_arena, available_tools, t.config.code_language);
                    var header_buffer: [256]u8 = undefined;
                    const change_header = try std.fmt.bufPrint(&header_buffer, "Code action settings changed: language {s}. These instructions supersede the earlier code-mode instructions:", .{t.config.code_language.id()});
                    const pinned_prompt = try runtime_context_deltas.stabilizeInstruction(t.agent, s.overlay_arena, .{ .key = "code_mode_prompt", .text = current_prompt, .change_header = change_header });
                    try s.gateway_instructions.append(s.overlay_arena, .{ .role = .system, .content = try s.overlay_arena.dupe(u8, pinned_prompt) });
                }
                // Tool schemas are known only after the ordinary prompt has
                // been projected. Deliver their delta in this same request,
                // retaining the exact reminder in the durable turn suffix.
                const suffix_start = t.within_turn_suffix.items.len;
                const added = try t.agent.drainHostReminders(t.arena, &t.within_turn_suffix);
                if (added > 0) {
                    var messages: std.ArrayList(types.ChatMessage) = .empty;
                    try messages.ensureTotalCapacity(s.overlay_arena, a.request_messages.len + added);
                    messages.appendSliceAssumeCapacity(a.request_messages);
                    messages.appendSliceAssumeCapacity(t.within_turn_suffix.items[suffix_start..]);
                    a.request_messages = messages.items;
                }
                if (a.vision_mode == .required) {
                    // A request-only tail note; instructions keep their pinned bytes.
                    const messages = try s.overlay_arena.alloc(types.ChatMessage, a.request_messages.len + 1);
                    @memcpy(messages[0..a.request_messages.len], a.request_messages);
                    messages[a.request_messages.len] = .{
                        .role = .user,
                        .content = try types.hostReminderText(s.overlay_arena, "Call look for pending attachments before using any other tools in a code action."),
                        .host_continuation = true,
                    };
                    a.request_messages = messages;
                }
            }
            a.unsuperseded_request_messages = a.request_messages;
            // OpenAI Chat Completions routes (e.g., DeepSeek thinking models) auto-cache
            // decoded reasoning_content on the server radix tree; retroactive mid-history
            // folding destroys cached prefixes and forces full re-prefill. Keep active
            // history 100% byte-immutable / monotonic until compaction.
            if (t.config.provider_capabilities.protocol != .@"openai-chat-completions") {
                const supersession_epoch_bytes = if (replay_signed_protocol)
                    read_supersession.replay_signed_epoch_bytes
                else
                    read_supersession.default_epoch_bytes;
                const supersession = try read_supersession.projectWithEpochBytes(s.overlay_arena, a.request_messages, supersession_epoch_bytes);
                a.request_messages = supersession.messages;
                if (supersession.stubbed_results > 0) {
                    a.request_messages = invalidate_superseded_replay(a.unsuperseded_request_messages, @constCast(supersession.messages));
                    otel.event(.info, "history", "read_supersession", s.step_ctx, "stubbed_results={d} stubbed_bytes={d} epochs={d}", .{
                        supersession.stubbed_results, supersession.stubbed_bytes, supersession.epochs,
                    });
                }
            }
            t.last_gateway_message_count = s.gateway_instructions.items.len + a.request_messages.len;
            // Summary compaction borrows the same protocol projection but
            // restores the original tool output before appending its directive.
            a.request_data = agent_stream_provider.RequestData{
                .model = s.gateway_model,
                .instructions = s.gateway_instructions.items,
                .messages = a.request_messages,
                .tools = if (t.config.tool_call_mode == .code) code_action_runtime.native_tools else available_tools,
                .tool_choice = if (t.config.tool_call_mode == .code and t.recovery_strategy != .reconcile_tool) .auto else tool_choice,
                .vision_mode = if (t.config.tool_call_mode == .code) .unavailable else a.vision_mode,
                .provider_options = provider_opts,
                .budget = .{ .cancel_flag = t.config.cancel_flag },
            };
            return .proceed;
        }

        fn measure_request(t: *State.Turn, s: *State.Step, a: *State.Attempt) anyerror!Flow {
            if (a.prepared_request_body) |body| mem_utils.free(std.heap.c_allocator, body);
            a.prepared_request_body = null;
            a.request_cost_for_attempt = null;
            if (try t.deps.agent_stream_provider.buildRequest(
                std.heap.c_allocator,
                a.request_data,
            )) |request_body| {
                a.prepared_request_body = request_body;
                const measured_request_cost = try runtime_prompt_context.measureProviderRequest(std.heap.c_allocator, request_body, a.request_data);
                const applicable_calibration = if (t.agent.request_token_calibration) |*calibration|
                    if (std.mem.eql(u8, calibration.modelSlice(), s.gateway_model) and calibration.cost.applies(measured_request_cost))
                        calibration.cost
                    else
                        null
                else
                    null;
                // Image payloads carry no text estimate; uncalibrated requests
                // price each snapcompact page at its billed-token estimate.
                a.request_cost = if (applicable_calibration) |calibration|
                    runtime_prompt_context.calibrateProviderRequest(measured_request_cost, calibration)
                else
                    snapcompact_compaction.withHandoffFrameTokens(measured_request_cost, a.request_messages, t.config.provider_capabilities.protocol, s.gateway_model);
                a.request_cost_for_attempt = a.request_cost;
                const has_new_compactable_context = !a.just_rebuilt_request;
                a.compaction_trigger =
                    if (s.context_overflow_recovery == .pending) .manual else .automatic;
                const projection_plan = runtime_prompt_context.planCompaction(.{
                    .trigger = a.compaction_trigger,
                    .automatic_enabled = t.config.auto_compaction,
                    .automatic_trigger_tokens = t.config.compaction_trigger_tokens,
                    .capabilities = t.request_capabilities,
                    .request_tokens = a.request_cost.estimated_input_tokens,
                    .source_tokens = if (has_new_compactable_context)
                        a.request_cost.estimated_input_tokens
                    else
                        0,
                });
                if (projection_plan.decision != .no_op) otel.event(
                    .info,
                    "context_compaction",
                    "decision",
                    s.step_ctx,
                    "decision={s} request_bytes={d} estimated_tokens={d} text_tokens={d} has_images={} image_baseline={} prior_input_tokens={any} usable_tokens={any} high_water_tokens={any} target_tokens={any} accepted_tokens={any} max_output_tokens={any}",
                    .{
                        @tagName(projection_plan.decision),
                        a.request_cost.serialized_bytes,
                        a.request_cost.estimated_input_tokens,
                        a.request_cost.text_tokens,
                        a.request_cost.image_identity != null,
                        a.request_cost.image_identity != null and applicable_calibration != null,
                        if (applicable_calibration) |calibration| calibration.exact_input_tokens else null,
                        projection_plan.usable_input_tokens,
                        projection_plan.high_water_tokens,
                        projection_plan.session_target_tokens,
                        projection_plan.accepted_handoff_tokens,
                        t.request_capabilities.max_output_tokens,
                    },
                );
                switch (projection_plan.decision) {
                    .no_op => if (s.context_overflow_recovery == .pending) {
                        otel.event(.err, "context_compaction", "overflow_without_compaction", s.step_ctx, "estimated_tokens={d} usable_tokens={any}", .{ a.request_cost.estimated_input_tokens, projection_plan.usable_input_tokens });
                        return error.ContextCapacityExceeded;
                    } else if (!has_new_compactable_context) {
                        if (projection_plan.usable_input_tokens) |usable_tokens| {
                            if (a.request_cost.estimated_input_tokens > usable_tokens) {
                                otel.event(.err, "context_compaction", "no_compactable_context", s.step_ctx, "estimated_tokens={d} usable_tokens={d}", .{ a.request_cost.estimated_input_tokens, usable_tokens });
                                return error.ContextCapacityExceeded;
                            }
                        }
                    },
                    .compact => {
                        switch (try prompt_loop_compaction.Phases(Support).compact_request(t, s, a)) {
                            .proceed => {},
                            else => |flow| return flow,
                        }
                    },
                }
            }
            return .proceed;
        }

        fn observe_response(t: *State.Turn, s: *State.Step, a: *State.Attempt) anyerror!Flow {
            observe_parent_delivery(
                &s.parent_turn_delivery,
                t.deps,
                s.overlay_arena,
                a.gateway_delivery.load(),
            );
            s.stream_result_set = true;
            pushNetworkRecord(t.deps, t.job.provider, s.gateway_model, a.gateway_wait_started_ms, &s.stream_result);
            if (streamCompletionPtr(&s.stream_result)) |completion| {
                t.agent.observeUsage(completion.usage);
                // The completion buffer is step-scoped, so no cross-step
                // dedupe: each completion reports its serving provider once.
                // The push_event callback takes ownership of the payload on
                // every outcome, including error returns, so this scope never
                // frees `owned` after the call.
                if (completion.resolved_provider) |provider| {
                    if (mem_utils.dupe(std.heap.c_allocator, provider)) |owned| {
                        t.deps.push_event(t.deps.ctx, .{ .provider_resolved = owned }) catch |err| {
                            otel.log(.err, "agent", s.step_ctx, "provider_resolved event dropped err={s}", .{@errorName(err)});
                        };
                    } else |_| {
                        otel.log(.err, "agent", s.step_ctx, "provider_resolved event dropped err=OutOfMemory", .{});
                    }
                }
                // The model's own new calls follow what this request
                // advertised; required look advertises look alone.
                completion.tool_calls = try normalize_request_tool_calls(
                    t.arena,
                    t.deps.tool_registry,
                    t.base_nested_terminal_advertised and a.vision_mode != .required,
                    t.base_nested_subagent_advertised and a.vision_mode != .required,
                    completion.tool_calls,
                );
            }
            if (t.recovery_strategy == .reconcile_tool and
                streamSucceeded(s.stream_result) and
                (streamCompletion(s.stream_result).tool_calls.len > 0 or
                    s.stream_ctx.saw_tool_start))
            {
                otel.event(
                    .warn,
                    "agent",
                    "uncertain_provider_tool_rejected",
                    s.step_ctx,
                    "tool_call_count={d} tool_choice=none",
                    .{streamCompletion(s.stream_result).tool_calls.len},
                );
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
                    t.recovery_cause,
                    .pause,
                    .uncertain,
                    s.step_ctx,
                );
                try runtime_assistant_stream.flushAssistantStream(&s.stream_ctx);
                try finishRecoveryPaused(
                    t.deps,
                    t.finalization,
                    &s.stream_ctx,
                    t.arena,
                    &t.finish_trace,
                    t.recovery_cause,
                    t.semantic_attempt + 1,
                    t.semantic_limit,
                    .inspect_uncertain_tool,
                    types.ModelFailureDiagnostic.init("UnexpectedToolCallDuringReconciliation"),
                );
                return .done;
            }
            a.response_completion = streamCompletion(s.stream_result);
            a.response_failure = streamFailure(s.stream_result);
            const has_compactable_context = if (t.active_compaction_handoff == null)
                t.history_messages.items.len > 0 or t.within_turn_suffix.items.len > 0
            else
                t.compacted_suffix_len < t.within_turn_suffix.items.len;
            if (a.response_failure) |failure| {
                if (shouldRecoverContextOverflow(
                    failure,
                    has_compactable_context,
                    streamReplaySafe(&s.stream_ctx),
                    s.context_overflow_recovery == .ready,
                    t.config.cancel_flag.load(.seq_cst),
                )) {
                    otel.event(
                        .warn,
                        "context_compaction",
                        "provider_overflow_recovery",
                        s.step_ctx,
                        "model={s} request_bytes={d} estimated_tokens={d}",
                        .{
                            s.gateway_model,
                            if (a.request_cost_for_attempt) |cost| cost.serialized_bytes else 0,
                            if (a.request_cost_for_attempt) |cost| cost.estimated_input_tokens else 0,
                        },
                    );
                    _ = t.summary_accumulator.finishTokenRequestWithoutUsage(false);
                    s.stream_result.deinit(t.arena);
                    s.stream_result_set = false;
                    s.context_overflow_recovery = .pending;
                    s.reset_stream_for_next_attempt = true;
                    s.request_rebuilt_since_attempt = true;
                    return .retry_attempt;
                }
            }
            a.settled_disposition = if (streamSucceeded(s.stream_result))
                types.classifyProviderCompletion(a.response_completion)
            else
                types.ProviderCompletionDisposition.completed;
            if (streamSucceeded(s.stream_result) and
                (a.settled_disposition == .interrupted or
                    a.settled_disposition == .provider_failure))
            {
                try materializeConfirmedProviderTools(
                    t.deps,
                    &s.stream_ctx,
                    t.arena,
                    t.config,
                    t.turn_id,
                    a.response_completion,
                    .{ .provider = t.job.provider, .model = s.gateway_model },
                    s.advertised_dynamic_tool_names,
                    s.step_ctx,
                    &t.within_turn_suffix,
                    &t.completed_tool_names,
                );
            }
            const settled_attempts = t.semantic_attempt + 1;
            if (a.response_failure == null or a.response_failure.?.kind != .unauthorized) {
                var checkpoint_span = otel.startSpan("reirin.recovery_checkpoint", s.step_ctx, .internal);
                defer checkpoint_span.end();
                persistRecoveryCheckpoint(
                    t.deps,
                    t.finalization,
                    t.job,
                    t.within_turn_suffix.items,
                    s.stream_ctx.interruption_source_or(a.response_completion.content orelse ""),
                    s.gateway_model,
                    t.selected_fast_mode,
                    t.route_fast_mode,
                    t.semantic_limit,
                    settled_attempts,
                    false,
                    t.recovery_cause,
                    t.recovery_strategy,
                    effectiveRecoveryToolEvidence(
                        t.preserved_tool_evidence,
                        a.response_completion,
                        &s.stream_ctx,
                    ),
                    checkpoint_span.context(),
                ) catch |err| {
                    checkpoint_span.fail(@errorName(err));
                    return err;
                };
            }
            runtime_assistant_stream.pushTokenProgressUpdate(&s.stream_ctx, t.summary_accumulator.reconcileTokenRequest(a.response_completion.usage, a.response_completion.delivery_ambiguous)) catch |progress_err| {
                otel.log(.err, "agent", s.step_ctx, "token progress publication failed source=gateway_usage err={s}", .{@errorName(progress_err)});
            };
            const gateway_wait_finished_ms = io_mod.milliTimestamp();
            t.summary_accumulator.addThinkingWait(a.gateway_wait_started_ms, s.stream_ctx.first_model_output_at_ms orelse gateway_wait_finished_ms);

            const prefill_tool_name: ?[]const u8 = if (!s.assistant_prefill_recovery_used and
                t.semantic_attempt + 1 < t.semantic_limit and
                streamReplaySafe(&s.stream_ctx))
                postToolAssistantPrefillRejection(
                    if (a.response_failure) |failure| failureStatus(failure) else .ok,
                    if (a.response_failure) |failure| failure.detail orelse "" else "",
                    a.request_messages,
                )
            else
                null;
            if (prefill_tool_name) |tool_name| {
                otel.event(
                    .info,
                    "gateway",
                    "assistant_prefill_recovery",
                    s.step_ctx,
                    "tool_name={s} provider_attempt={d}/{d}",
                    .{ tool_name, t.semantic_attempt + 1, t.semantic_limit },
                );
                try t.within_turn_suffix.append(t.arena, .{
                    .role = .user,
                    .content = assistant_prefill_recovery_prompt,
                });
                s.stream_result.deinit(t.arena);
                s.stream_result_set = false;
                s.assistant_prefill_recovery_used = true;
                t.semantic_attempt += 1;
                t.retry_pacing = .idle;
                s.reset_stream_for_next_attempt = true;
                return .retry_attempt;
            }
            return .proceed;
        }

        fn accept_response(t: *State.Turn, s: *State.Step, a: *State.Attempt) anyerror!Flow {
            a.attempt_completion = a.response_completion;
            const accepted_partial_assistant = s.stream_ctx.interruption_source_or(
                a.attempt_completion.content orelse "",
            );

            if (t.config.cancel_flag.load(.seq_cst)) {
                runtime_telemetry.traceCancelObserved(s.step_ctx, false);
                try s.stream_ctx.finish_code_action(.failed);
                try clearAutoRetryStatusIfNeeded(t.deps, t.recovery_strategy != null);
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
                const interruption_source = s.stream_ctx.interruption_source_or(
                    a.attempt_completion.content orelse "",
                );
                clearRecoveryCheckpointOnUserCancel(t.deps);
                try runtime_interruption.persistInterruptedTurnOnce(t.deps, t.finalization, t.job, interruption_source, null, t.completed_tool_names.items, &t.interrupted_persisted, s.step_ctx, t.within_turn_suffix.items, t.stop_state.retained_candidate, &t.stop_state.terminal_materializing);
                t.finish_trace.finish("interrupted");
                return .done;
            }

            a.attempt_disposition = a.settled_disposition;
            if (t.config.tool_call_mode == .code and s.stream_ctx.raw_text.items.len == 0) {
                if (a.attempt_completion.content) |content| {
                    try s.stream_ctx.restoreRecoverySource(content, false);
                }
            }
            if (a.attempt_disposition == .completed or a.attempt_disposition == .length_limited) {
                try s.stream_ctx.complete_code_display();
            }

            try runtime_assistant_stream.flushAssistantStream(&s.stream_ctx);

            a.partial_assistant = if (a.attempt_disposition == .completed)
                s.stream_ctx.accepted_source_or(a.attempt_completion.content orelse "")
            else
                accepted_partial_assistant;
            if (t.stop_state.retained_candidate != null) {
                try copyLatestStopPartial(t.arena, t.stop_state, a.partial_assistant);
            }
            return .proceed;
        }

        pub fn prepare_provider_prompt(t: *State.Turn, s: *State.Step) anyerror!Flow {
            // Step preparation already built the first prompt. Nothing that runs
            // before the first preflight mutates its inputs; every retry still rebuilds.
            if (s.first_request) {
                s.first_request = false;
                return .proceed;
            }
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
            s.current_user_message_index = s.provider_prompt.current_user_index;
            return .proceed;
        }
    };
}

const PriorReplayProjection = struct {
    messages: []const @import("../../shared/types.zig").ChatMessage,
    history_end: usize,
};

fn enables_default_parallel_tool_calls_chat_completions(model: []const u8) bool {
    return @import("std").ascii.indexOfIgnoreCase(model, "deepseek") != null;
}

fn is_deepseek_v4_1_model(model: []const u8) bool {
    const ascii = @import("std").ascii;
    if (ascii.indexOfIgnoreCase(model, "deepseek") == null) return false;
    return ascii.indexOfIgnoreCase(model, "v4.1") != null or
        ascii.indexOfIgnoreCase(model, "v4-1") != null or
        ascii.indexOfIgnoreCase(model, "v4_1") != null or
        ascii.indexOfIgnoreCase(model, "1214") != null;
}

/// DeepSeek Thinking-in-Tool-Use models on Chat Completions (such as V3.2 /
/// deepseek-reasoner) require replayed reasoning_content across tool steps
/// within the active user turn while clearing prior completed turns so stale
/// drafts do not inflate context. DeepSeek-V4.1 handles prior-turn thinking
/// drop natively in its chat template; client-side stripping would force
/// downstream relays to inject empty reasoning_content tombstones and break
/// Turn-2 KV prefix reuse.
fn strips_prior_turn_chat_completions_reasoning(model: []const u8) bool {
    return enables_default_parallel_tool_calls_chat_completions(model) and !is_deepseek_v4_1_model(model);
}

fn has_opaque_reasoning_details(parts_json: []const u8) bool {
    const std = @import("std");
    const key_pos = std.mem.find(u8, parts_json, "\"reasoning_details\"") orelse return false;
    const after_key = parts_json[key_pos + "\"reasoning_details\"".len ..];
    const colon = std.mem.indexOfScalar(u8, after_key, ':') orelse return false;
    const value = std.mem.trimStart(u8, after_key[colon + 1 ..], " \t\r\n");
    return std.mem.startsWith(u8, value, "[");
}

fn strip_prior_turn_chat_completions_replay(
    arena: @import("std").mem.Allocator,
    messages: []const @import("../../shared/types.zig").ChatMessage,
    history_end: usize,
) !PriorReplayProjection {
    const types = @import("../../shared/types.zig");
    const prefix_end = @min(history_end, messages.len);
    var needs_strip = false;
    for (messages[0..prefix_end]) |message| {
        if (message.role == .assistant) if (message.provider_replay) |replay| {
            if (!has_opaque_reasoning_details(replay.parts_json)) {
                needs_strip = true;
                break;
            }
        };
    }
    if (!needs_strip) return .{ .messages = messages, .history_end = prefix_end };

    const out = try arena.alloc(types.ChatMessage, messages.len);
    var retained: usize = 0;
    for (messages[0..prefix_end]) |message| {
        if (message.role == .assistant) if (message.provider_replay) |replay| {
            if (!has_opaque_reasoning_details(replay.parts_json)) {
                var stripped = message;
                stripped.provider_replay = null;
                if (stripped.tool_calls.len == 0 and (stripped.content == null or stripped.content.?.len == 0)) continue;
                out[retained] = stripped;
                retained += 1;
                continue;
            }
        };
        out[retained] = message;
        retained += 1;
    }
    const new_history_end = retained;
    const tail = messages[prefix_end..];
    @memcpy(out[retained .. retained + tail.len], tail);
    retained += tail.len;
    return .{ .messages = out[0..retained], .history_end = new_history_end };
}

/// A changed tool result invalidates later prefix-signed provider replay, just
/// like screenshot pruning. The caller owns the changed request-only slice.
/// Chat Completions must not use this: its tool turns require replayed reasoning.
fn invalidate_superseded_replay(original: []const @import("../../shared/types.zig").ChatMessage, projected: []@import("../../shared/types.zig").ChatMessage) []const @import("../../shared/types.zig").ChatMessage {
    const std = @import("std");
    var first_change = original.len;
    for (original, projected, 0..) |before, after, index| {
        if (!std.mem.eql(u8, before.content orelse "", after.content orelse "")) {
            first_change = index + 1;
            break;
        }
    }
    var retained = first_change;
    for (projected[first_change..], first_change..) |*message, index| {
        const had_replay = message.provider_replay != null;
        message.provider_replay = null;
        if (had_replay and message.role == .assistant and message.tool_calls.len == 0 and
            (message.content == null or message.content.?.len == 0)) continue;
        if (retained != index) projected[retained] = message.*;
        retained += 1;
    }
    return projected[0..retained];
}

test "chat completions strips prior-turn reasoning replay while preserving active-turn tool replay" {
    const std = @import("std");
    const types = @import("../../shared/types.zig");
    const replay = types.ProviderReplay{
        .source = .{ .provider = @import("../../config/model_provider.zig").ProviderId.boundForTest("local"), .model = "deepseek-v4.1-flash-1017" },
        .parts_json = "{\"reasoning_content\":\"draft thought\",\"_tool_call_ids\":[]}",
    };
    const call1 = types.ToolCall{ .id = "call_1", .name = "read_file", .arguments_json = "{}" };
    const call2 = types.ToolCall{ .id = "call_2", .name = "edit_file", .arguments_json = "{}" };
    const original = [_]types.ChatMessage{
        .{ .role = .user, .content = "turn 1" },
        .{ .role = .assistant, .tool_calls = &.{call1}, .provider_replay = replay },
        .{ .role = .tool, .tool_call_id = "call_1", .content = "file body" },
        .{ .role = .assistant, .provider_replay = replay },
        .{ .role = .assistant, .content = "turn 1 answer", .provider_replay = replay },
        .{ .role = .user, .content = "turn 2" },
        .{ .role = .assistant, .tool_calls = &.{call2}, .provider_replay = replay },
        .{ .role = .tool, .tool_call_id = "call_2", .content = "edited" },
    };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const projected = try strip_prior_turn_chat_completions_replay(arena_state.allocator(), &original, 5);
    // Replay-only assistant message at index 3 was dropped, shifting turn 2 user to index 4.
    try std.testing.expectEqual(@as(usize, 4), projected.history_end);
    try std.testing.expectEqual(@as(usize, 7), projected.messages.len);
    // Turn 1 assistant tool step and final answer have replay cleared, text/calls preserved.
    try std.testing.expect(projected.messages[1].provider_replay == null);
    try std.testing.expectEqualStrings("call_1", projected.messages[1].tool_calls[0].id);
    try std.testing.expect(projected.messages[3].provider_replay == null);
    try std.testing.expectEqualStrings("turn 1 answer", projected.messages[3].content.?);
    // Active Turn 2 user message and its tool-step reasoning_content remain intact.
    try std.testing.expectEqualStrings("turn 2", projected.messages[4].content.?);
    try std.testing.expect(projected.messages[5].provider_replay != null);
    try std.testing.expectEqualStrings(replay.parts_json, projected.messages[5].provider_replay.?.parts_json);
    // Original canonical slice is untouched.
    try std.testing.expect(original[1].provider_replay != null);
    try std.testing.expect(original[3].provider_replay != null);
    try std.testing.expect(original[4].provider_replay != null);
    // Zero-allocation fast path when no prior replay exists.
    const unchanged = try strip_prior_turn_chat_completions_replay(arena_state.allocator(), projected.messages, projected.history_end);
    try std.testing.expectEqual(projected.messages.ptr, unchanged.messages.ptr);
    // Model gating keeps parallel_tool_calls enabled across all DeepSeek models while
    // skipping client-side prior-turn stripping on DeepSeek-V4.1 / 1214 variants.
    inline for (.{
        "deepseek-v4.1-flash-1214",
        "deepseek-v4.1",
        "deepseek-ai/DeepSeek-V4.1-Flash",
        "deepseek-v4.1-flash-1017",
        "deepseek-v4-1-flash",
        "deepseek_v4_1",
        "deepseek-chat-1214",
    }) |model| {
        try std.testing.expect(enables_default_parallel_tool_calls_chat_completions(model));
        try std.testing.expect(!strips_prior_turn_chat_completions_reasoning(model));
    }
    inline for (.{
        "deepseek-reasoner",
        "DeepSeek-Reasoner",
        "deepseek-v3.2",
        "deepseek/deepseek-v3.2",
    }) |model| {
        try std.testing.expect(enables_default_parallel_tool_calls_chat_completions(model));
        try std.testing.expect(strips_prior_turn_chat_completions_reasoning(model));
    }
    inline for (.{ "fixture-model", "gpt-5.4", "model-1214", "v4.1-model" }) |model| {
        try std.testing.expect(!enables_default_parallel_tool_calls_chat_completions(model));
        try std.testing.expect(!strips_prior_turn_chat_completions_reasoning(model));
    }
    const opaque_replay = types.ProviderReplay{
        .source = replay.source,
        .parts_json = "{\"reasoning_details\":[{\"type\":\"reasoning.encrypted\",\"data\":\"abc\"}],\"_tool_call_ids\":[]}",
    };
    const with_opaque = [_]types.ChatMessage{
        .{ .role = .user, .content = "turn 1" },
        .{ .role = .assistant, .content = "answer", .provider_replay = opaque_replay },
        .{ .role = .user, .content = "turn 2" },
    };
    const kept = try strip_prior_turn_chat_completions_replay(arena_state.allocator(), &with_opaque, 2);
    try std.testing.expect(kept.messages[1].provider_replay != null);
}

test "chat completions DeepSeek V4.1 preserves prior-turn replay while enabling parallel tool calls" {
    const std = @import("std");
    const support = @import("tests/support.zig");
    const types = @import("../../shared/types.zig");
    const configured_provider = @import("../../config/configured_provider.zig");
    const stream_provider = @import("../stream_provider.zig");
    const runtime_agent = @import("agent.zig");
    const runtime_orchestrator = @import("orchestrator.zig");
    const hooks_module = @import("../../hooks/hooks.zig");

    const Cases = struct {
        const Case = struct {
            model: []const u8,
            expect_parallel_tool_calls: ?bool,
            expect_prior_replay_kept: bool,
        };
        const entries = [_]Case{
            .{ .model = "deepseek-v4.1-flash-1214", .expect_parallel_tool_calls = true, .expect_prior_replay_kept = true },
            .{ .model = "deepseek-v4.1", .expect_parallel_tool_calls = true, .expect_prior_replay_kept = true },
            .{ .model = "deepseek-reasoner", .expect_parallel_tool_calls = true, .expect_prior_replay_kept = false },
            .{ .model = "deepseek-v3.2", .expect_parallel_tool_calls = true, .expect_prior_replay_kept = false },
            .{ .model = "fixture-model", .expect_parallel_tool_calls = null, .expect_prior_replay_kept = true },
        };

        fn observe(request: stream_provider.ModelRequest) !void {
            const case = for (entries) |entry| {
                if (std.mem.eql(u8, request.model, entry.model)) break entry;
            } else return error.TestUnexpectedModel;
            try std.testing.expectEqual(case.expect_parallel_tool_calls, request.provider_options.parallel_tool_calls);
            var prior_tool_step: ?types.ChatMessage = null;
            var prior_assistant: ?types.ChatMessage = null;
            for (request.messages) |message| {
                if (message.role == .assistant and message.tool_calls.len == 1 and std.mem.eql(u8, message.tool_calls[0].id, "call_turn1")) {
                    prior_tool_step = message;
                } else if (message.role == .assistant and std.mem.eql(u8, message.content orelse "", "turn 1 answer")) {
                    prior_assistant = message;
                }
            }
            const found_tool_step = prior_tool_step orelse return error.TestExpectedPriorToolStep;
            const found = prior_assistant orelse return error.TestExpectedPriorAssistant;
            if (case.expect_prior_replay_kept) {
                try std.testing.expect(found_tool_step.provider_replay != null);
                try std.testing.expectEqualStrings("{\"reasoning_content\":\"turn 1 tool thought\",\"_tool_call_ids\":[\"call_turn1\"]}", found_tool_step.provider_replay.?.parts_json);
                try std.testing.expect(found.provider_replay != null);
                try std.testing.expectEqualStrings("{\"reasoning_content\":\"turn 1 thought\",\"_tool_call_ids\":[]}", found.provider_replay.?.parts_json);
            } else {
                try std.testing.expect(found_tool_step.provider_replay == null);
                try std.testing.expect(found.provider_replay == null);
            }
        }
    };

    const alloc = std.testing.allocator;
    for (Cases.entries) |case| {
        var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "turn 2 answer" }});
        defer gateway.deinit();
        gateway.observe_request = Cases.observe;
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.tool_registry = .{ .tools = &.{builtin_tools.read_file} };
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.provider_capabilities.protocol = configured_provider.Protocol.@"openai-chat-completions";
        config.tool_call_mode = .native;
        config.advertised_tool_names = &.{"read_file"};
        config.advertised_functions = &.{builtin_tools.read_file.model_schema};
        var job = fixture.job();
        job.model = @constCast(case.model);
        var deps = hooks.deps();
        deps.agent_stream_provider = gateway.provider();
        const lifecycle = support.testLifecycleContext(hooks_module.RuntimeView.empty(), alloc, config.workspace_root);
        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        var turn1_calls = [_]types.ToolCall{.{
            .id = "call_turn1",
            .name = "read_file",
            .arguments_json = "{\"path\":\"note.txt\"}",
        }};
        const turn1_output = "<path>note.txt</path>\n<content>\n1 hello\n</content>";
        var turn1_results = [_]types.PersistedToolResult{.{
            .tool_call_id = @constCast("call_turn1"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast(turn1_output),
            .output_bytes = turn1_output.len,
            .stored_output_bytes = turn1_output.len,
        }};
        var turn1_steps = [_]types.ToolExecutionStep{.{
            .tool_calls = &turn1_calls,
            .tool_results = &turn1_results,
            .provider_replay = .{
                .source = .{ .provider = job.provider, .model = case.model },
                .parts_json = "{\"reasoning_content\":\"turn 1 tool thought\",\"_tool_call_ids\":[\"call_turn1\"]}",
            },
        }};
        var history = [_]types.HistoryTurn{.{ .assistant = .{
            .user = .{ .text = @constCast("turn 1") },
            .assistant = @constCast("turn 1 answer"),
            .execution = .{ .tool_steps = &turn1_steps },
            .provider_replay = .{
                .source = .{ .provider = job.provider, .model = case.model },
                .parts_json = "{\"reasoning_content\":\"turn 1 thought\",\"_tool_call_ids\":[]}",
            },
        } }};
        job.history = &history;
        try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, lifecycle, config, job);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    }
}

test "chat completions DeepSeek V4.1 strips retained tail reasoning across compaction while keeping post-compaction reasoning" {
    const std = @import("std");
    const support = @import("tests/support.zig");
    const types = @import("../../shared/types.zig");
    const io_mod = @import("../../shared/io.zig");
    const configured_provider = @import("../../config/configured_provider.zig");
    const stream_provider = @import("../stream_provider.zig");
    const runtime_agent = @import("agent.zig");
    const runtime_orchestrator = @import("orchestrator.zig");
    const hooks_module = @import("../../hooks/hooks.zig");

    const Observer = struct {
        var saw_post_compaction_first: bool = false;
        var saw_post_compaction_second: bool = false;

        fn observe(request: stream_provider.ModelRequest) !void {
            var has_handoff = false;
            for (request.messages) |message| {
                if (message.context_origin == .handoff) {
                    has_handoff = true;
                    break;
                }
            }
            if (!has_handoff) return;

            var retained_step: ?types.ChatMessage = null;
            var post_step: ?types.ChatMessage = null;
            for (request.messages) |message| {
                if (message.role != .assistant or message.tool_calls.len != 1) continue;
                if (std.mem.eql(u8, message.tool_calls[0].id, "call_step2")) {
                    retained_step = message;
                } else if (std.mem.eql(u8, message.tool_calls[0].id, "call_step3")) {
                    post_step = message;
                }
            }
            const found_retained = retained_step orelse return error.TestExpectedRetainedStep;
            // Retained pre-compaction tail assistant has stale reasoning_content stripped,
            // while its visible text and tool call remain intact.
            try std.testing.expect(found_retained.provider_replay == null);
            try std.testing.expectEqualStrings("Reading step 2 file.", found_retained.content.?);
            if (post_step) |found_post| {
                saw_post_compaction_second = true;
                // Post-compaction active tool step keeps its fresh reasoning_content intact.
                try std.testing.expect(found_post.provider_replay != null);
                try std.testing.expect(std.mem.find(u8, found_post.provider_replay.?.parts_json, "STEP3_POST_COMPACT_COT") != null);
            } else {
                saw_post_compaction_first = true;
            }
        }
    };
    Observer.saw_post_compaction_first = false;
    Observer.saw_post_compaction_second = false;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const result_dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(result_dir);

    const step1_calls = [_]types.ToolCall{.{
        .id = "call_step1",
        .name = "read_file",
        .arguments_json = "{\"path\":\"old.txt\"}",
    }};
    const step2_calls = [_]types.ToolCall{.{
        .id = "call_step2",
        .name = "read_file",
        .arguments_json = "{\"path\":\"recent.txt\"}",
    }};
    const step3_calls = [_]types.ToolCall{.{
        .id = "call_step3",
        .name = "read_file",
        .arguments_json = "{\"path\":\"post.txt\"}",
    }};
    const large_step1_output = "OLD_FILE_CONTENT " ++ ("a" ** 22_000);
    const step2_output = "RECENT_FILE_CONTENT " ++ ("b" ** 8_000);
    const step3_output = "POST_COMPACT_FILE_CONTENT";

    var gateway = support.FakeGateway.init(alloc, &.{
        .{
            .content = "Reading step 1 file.",
            .tool_calls = &step1_calls,
            .provider_state_json = "{\"reasoning_content\":\"STEP1_STALE_COT\",\"_tool_call_ids\":[\"call_step1\"]}",
        },
        .{
            .content = "Reading step 2 file.",
            .tool_calls = &step2_calls,
            .provider_state_json = "{\"reasoning_content\":\"STEP2_RETAINED_TAIL_COT\",\"_tool_call_ids\":[\"call_step2\"]}",
        },
        .{ .content = "Summary of step 1 file inspection." },
        .{
            .content = "Reading post-compaction file.",
            .tool_calls = &step3_calls,
            .provider_state_json = "{\"reasoning_content\":\"STEP3_POST_COMPACT_COT\",\"_tool_call_ids\":[\"call_step3\"]}",
        },
        .{ .content = "Finished after compaction." },
    });
    defer gateway.deinit();
    gateway.observe_request = Observer.observe;

    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.tool_registry = .{ .tools = &.{builtin_tools.read_file} };
    hooks.default_model_capabilities.context_window = 32_000;
    hooks.permission_decisions = &.{ .once, .once, .once };
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = large_step1_output } },
        .{ .result = .{ .model_output = step2_output } },
        .{ .result = .{ .model_output = step3_output } },
    };

    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.provider_capabilities.protocol = configured_provider.Protocol.@"openai-chat-completions";
    config.tool_call_mode = .native;
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};
    config.tool_result_dir = result_dir;
    config.auto_compaction = true;
    config.compaction_trigger_tokens = 7_500;

    var job = fixture.job();
    job.model = @constCast("deepseek-v4.1-flash-1214");
    job.prompt = @constCast("Inspect old.txt, recent.txt, and post.txt.");

    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    const lifecycle = support.testLifecycleContext(hooks_module.RuntimeView.empty(), alloc, config.workspace_root);
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, lifecycle, config, job);

    try std.testing.expectEqual(@as(usize, 1), hooks.compaction_prefixes.items.len);
    try std.testing.expect(Observer.saw_post_compaction_first);
    try std.testing.expect(Observer.saw_post_compaction_second);
    try std.testing.expectEqualStrings("Finished after compaction.", hooks.finish_assistant_text.?);

    // Persisted Turn 1 context history must keep the same stripped-tail / kept-post-compaction
    // boundary so Turn 2 reuses Turn 1's post-compaction KV prefix instead of re-injecting stale CoT.
    try std.testing.expectEqual(@as(usize, 2), hooks.history_turns.items.len);
    try std.testing.expect(hooks.history_turns.items[0] == .compacted_summary);
    const persisted_steps = hooks.history_turns.items[1].assistant.execution.tool_steps;
    try std.testing.expectEqual(@as(usize, 2), persisted_steps.len);
    try std.testing.expectEqualStrings("call_step2", persisted_steps[0].tool_calls[0].id);
    try std.testing.expect(persisted_steps[0].provider_replay == null);
    try std.testing.expectEqualStrings("call_step3", persisted_steps[1].tool_calls[0].id);
    try std.testing.expect(persisted_steps[1].provider_replay != null);
    try std.testing.expect(std.mem.find(u8, persisted_steps[1].provider_replay.?.parts_json, "STEP3_POST_COMPACT_COT") != null);

    // Turn 2 running on the persisted history must still omit STEP2_RETAINED_TAIL_COT and keep STEP3_POST_COMPACT_COT.
    var turn2_gateway = support.FakeGateway.init(alloc, &.{.{ .content = "Turn 2 complete." }});
    defer turn2_gateway.deinit();
    Observer.saw_post_compaction_second = false;
    turn2_gateway.observe_request = Observer.observe;
    deps.agent_stream_provider = turn2_gateway.provider();
    var turn2_job = fixture.job();
    turn2_job.model = @constCast("deepseek-v4.1-flash-1214");
    turn2_job.prompt = @constCast("Continue on Turn 2.");
    turn2_job.history = hooks.history_turns.items;
    try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, lifecycle, config, turn2_job);
    try std.testing.expect(Observer.saw_post_compaction_second);
}

test "chat completions DeepSeek V4.1 strips retained prior turn after compaction while preserving post-compaction turns" {
    const std = @import("std");
    const support = @import("tests/support.zig");
    const types = @import("../../shared/types.zig");
    const session = @import("../../session/session.zig");
    const configured_provider = @import("../../config/configured_provider.zig");
    const stream_provider = @import("../stream_provider.zig");
    const runtime_agent = @import("agent.zig");
    const runtime_orchestrator = @import("orchestrator.zig");
    const hooks_module = @import("../../hooks/hooks.zig");

    const Observer = struct {
        var checked: bool = false;

        fn observe(request: stream_provider.ModelRequest) !void {
            checked = true;
            var saw_retained_tool = false;
            var saw_retained_reply = false;
            var saw_post_tool = false;
            var saw_post_reply = false;
            for (request.messages) |message| {
                if (message.role != .assistant) continue;
                if (message.tool_calls.len == 1 and std.mem.eql(u8, message.tool_calls[0].id, "call_retained")) {
                    saw_retained_tool = true;
                    try std.testing.expect(message.provider_replay == null);
                } else if (message.content != null and std.mem.eql(u8, message.content.?, "retained turn answer")) {
                    saw_retained_reply = true;
                    try std.testing.expect(message.provider_replay == null);
                } else if (message.tool_calls.len == 1 and std.mem.eql(u8, message.tool_calls[0].id, "call_post")) {
                    saw_post_tool = true;
                    try std.testing.expect(message.provider_replay != null);
                    try std.testing.expect(std.mem.find(u8, message.provider_replay.?.parts_json, "POST_TURN_TOOL_COT") != null);
                } else if (message.content != null and std.mem.eql(u8, message.content.?, "post-compaction answer")) {
                    saw_post_reply = true;
                    try std.testing.expect(message.provider_replay != null);
                    try std.testing.expect(std.mem.find(u8, message.provider_replay.?.parts_json, "POST_TURN_REPLY_COT") != null);
                }
            }
            try std.testing.expect(saw_retained_tool);
            try std.testing.expect(saw_retained_reply);
            try std.testing.expect(saw_post_tool);
            try std.testing.expect(saw_post_reply);
        }
    };
    Observer.checked = false;

    const alloc = std.testing.allocator;
    const model = "deepseek-v4.1-flash-1214";
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.provider_capabilities.protocol = configured_provider.Protocol.@"openai-chat-completions";
    config.tool_call_mode = .native;
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};

    var job = fixture.job();
    job.model = @constCast(model);
    job.prompt = @constCast("Proceed with Turn 3.");

    var retained_calls = [_]types.ToolCall{.{ .id = "call_retained", .name = "read_file", .arguments_json = "{\"path\":\"old.zig\"}" }};
    var retained_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_retained"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("old content"),
        .output_bytes = 11,
        .stored_output_bytes = 11,
    }};
    var retained_steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Inspecting old.zig"),
        .tool_calls = &retained_calls,
        .tool_results = &retained_results,
        .provider_replay = .{
            .source = .{ .provider = job.provider, .model = model },
            .parts_json = "{\"reasoning_content\":\"STALE_PRE_COMPACT_TOOL_COT\",\"_tool_call_ids\":[\"call_retained\"]}",
        },
    }};
    var post_calls = [_]types.ToolCall{.{ .id = "call_post", .name = "read_file", .arguments_json = "{\"path\":\"new.zig\"}" }};
    var post_results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_post"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("new content"),
        .output_bytes = 11,
        .stored_output_bytes = 11,
    }};
    var post_steps = [_]types.ToolExecutionStep{.{
        .assistant = @constCast("Inspecting new.zig"),
        .tool_calls = &post_calls,
        .tool_results = &post_results,
        .provider_replay = .{
            .source = .{ .provider = job.provider, .model = model },
            .parts_json = "{\"reasoning_content\":\"POST_TURN_TOOL_COT\",\"_tool_call_ids\":[\"call_post\"]}",
        },
    }};
    const pre_compact_source = [_]types.HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("older turn") }, .assistant = @constCast("older answer") } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("retained turn") },
            .assistant = @constCast("retained turn answer"),
            .execution = .{ .tool_steps = &retained_steps },
            .provider_replay = .{
                .source = .{ .provider = job.provider, .model = model },
                .parts_json = "{\"reasoning_content\":\"STALE_PRE_COMPACT_REPLY_COT\",\"_tool_call_ids\":[]}",
            },
        } },
    };
    const compacted = try session.prepareCompactedHistory(alloc, &pre_compact_source, .{
        .summary = @constCast("<context_handoff>older facts</context_handoff>"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    }, .{ .turns = 1 });
    defer session.freeHistoryTurnSlice(alloc, compacted);
    try std.testing.expectEqual(@as(usize, 1), compacted[0].compacted_summary.retained_turn_count);

    var combined: [3]types.HistoryTurn = .{
        compacted[0],
        compacted[1],
        .{ .assistant = .{
            .user = .{ .text = @constCast("post-compaction turn") },
            .assistant = @constCast("post-compaction answer"),
            .execution = .{ .tool_steps = &post_steps },
            .provider_replay = .{
                .source = .{ .provider = job.provider, .model = model },
                .parts_json = "{\"reasoning_content\":\"POST_TURN_REPLY_COT\",\"_tool_call_ids\":[]}",
            },
        } },
    };
    job.history = &combined;

    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "Turn 3 done." }});
    defer gateway.deinit();
    gateway.observe_request = Observer.observe;

    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    hooks.tool_registry = .{ .tools = &.{builtin_tools.read_file} };
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    const lifecycle = support.testLifecycleContext(hooks_module.RuntimeView.empty(), alloc, config.workspace_root);
    var agent: runtime_agent.Agent = .{};
    defer agent.deinit(alloc);

    try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, lifecycle, config, job);
    try std.testing.expect(Observer.checked);
}

test "read supersession invalidates only later prefix-signed provider replay" {
    const std = @import("std");
    const types = @import("../../shared/types.zig");
    const replay = types.ProviderReplay{ .source = .{ .provider = @import("../../config/model_provider.zig").ProviderId.boundForTest("local"), .model = "model" }, .parts_json = "[]" };
    const call = types.ToolCall{ .id = "edit", .name = "edit_file", .arguments_json = "{}" };
    const original = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &.{call}, .provider_replay = replay },
        .{ .role = .tool, .tool_call_id = "read", .content = "source" },
        .{ .role = .assistant, .provider_replay = replay },
        .{ .role = .assistant, .tool_calls = &.{call}, .provider_replay = replay },
        .{ .role = .tool, .tool_call_id = "edit", .content = "edited" },
    };
    var changed = original;
    changed[1].content = "[Superseded: file was modified or re-read later; use the later result.]";
    const result = invalidate_superseded_replay(&original, &changed);
    try std.testing.expectEqual(@as(usize, 4), result.len);
    try std.testing.expect(result[0].provider_replay != null);
    try std.testing.expect(result[2].provider_replay == null);
    try std.testing.expectEqualStrings("edit", result[2].tool_calls[0].id);
    try std.testing.expectEqualStrings("edit", result[3].tool_call_id.?);
    try std.testing.expect(original[2].provider_replay != null);
    try std.testing.expect(original[3].provider_replay != null);
}

test "native computer request projection follows root permission and transport gates" {
    const std = @import("std");
    const support = @import("tests/support.zig");
    const capabilities = @import("../../config/model_capabilities.zig");
    const configured_provider = @import("../../config/configured_provider.zig");
    const ComputerNativeTools = @import("../../config/computer_native_tools.zig").ComputerNativeTools;
    const stream_provider = @import("../stream_provider.zig");
    const runtime_config = @import("config.zig");
    const runtime_agent = @import("agent.zig");
    const runtime_orchestrator = @import("orchestrator.zig");
    const hooks_module = @import("../../hooks/hooks.zig");
    const protocol = @import("../../computer/protocol.zig");
    const Cases = struct {
        const Case = struct {
            model: []const u8,
            computer: ?capabilities.Computer = .anthropic_toolset,
            mode: ComputerNativeTools = .on,
            protocol: ?configured_provider.Protocol = .@"anthropic-messages",
            enabled: bool = true,
            advertised: bool = true,
            origin: runtime_config.TurnOrigin = .root,
            scope: hooks_module.ScopeKind = .ask,
            code_mode: bool = false,
            initially_reduced: bool = false,
            virtual_desktop: bool = false,
            display_available: bool = true,
            expected: capabilities.Computer = .none,
        };
        const entries = [_]Case{
            .{ .model = "toolset-enabled", .expected = .anthropic_toolset },
            .{ .model = "toolset-unchanged", .initially_reduced = true, .expected = .anthropic_toolset },
            .{ .model = "full-unchanged", .computer = .none },
            .{ .model = "computer-disabled", .enabled = false, .initially_reduced = true },
            .{ .model = "desktop-denied", .advertised = false },
            .{ .model = "subagent-origin", .origin = .subagent, .initially_reduced = true },
            .{ .model = "subagent-scope", .scope = .subagent, .initially_reduced = true },
            .{ .model = "chat-transport", .protocol = .@"openai-chat-completions", .initially_reduced = true },
            .{ .model = "gateway-transport", .protocol = null, .initially_reduced = true },
            .{ .model = "incompatible-transport", .protocol = .@"openai-responses", .initially_reduced = true },
            .{ .model = "responses-enabled", .computer = .openai_computer, .protocol = .@"openai-responses", .expected = .openai_computer },
            .{ .model = "model-disabled", .computer = .none, .initially_reduced = true },
            .{ .model = "legacy-scaled", .computer = .anthropic_20251124, .expected = .anthropic_20251124 },
            .{ .model = "legacy-no-display", .computer = .anthropic_20251124, .display_available = false, .initially_reduced = true },
            .{ .model = "code-mode", .code_mode = true, .initially_reduced = true },
            .{ .model = "claude-opus-4-8", .computer = null, .expected = .anthropic_toolset },
            .{ .model = "claude-opus-4-7", .computer = null, .expected = .anthropic_20251124 },
            .{ .model = "gpt-5.4", .computer = null, .protocol = .@"openai-responses", .expected = .openai_computer },
            .{ .model = "unknown-model", .computer = null },
            .{ .model = "claude-sonnet-5", .computer = null, .mode = .off, .initially_reduced = true },
            .{ .model = "gpt-5.4-mini", .computer = null, .mode = .off, .protocol = .@"openai-responses", .initially_reduced = true },
            .{ .model = "off-with-model-override", .mode = .off, .expected = .anthropic_toolset },
            .{ .model = "claude-haiku-5-5", .computer = .none, .initially_reduced = true },
            .{ .model = "gpt-6-astra", .protocol = .@"openai-responses", .initially_reduced = true },
            .{ .model = "virtual-toolset-enabled", .virtual_desktop = true, .expected = .anthropic_toolset },
            .{ .model = "virtual-toolset-unchanged", .virtual_desktop = true, .initially_reduced = true, .expected = .anthropic_toolset },
            .{ .model = "virtual-model-disabled", .virtual_desktop = true, .computer = .none, .initially_reduced = true },
            .{ .model = "virtual-full-unchanged", .virtual_desktop = true, .computer = .none },
            .{ .model = "virtual-responses-enabled", .virtual_desktop = true, .computer = .openai_computer, .protocol = .@"openai-responses", .expected = .openai_computer },
            .{ .model = "virtual-chat-transport", .virtual_desktop = true, .protocol = .@"openai-chat-completions", .initially_reduced = true },
            .{ .model = "virtual-legacy-no-display", .virtual_desktop = true, .computer = .anthropic_20251124, .display_available = false, .initially_reduced = true },
            .{ .model = "virtual-computer-disabled", .virtual_desktop = true, .enabled = false, .initially_reduced = true },
            .{ .model = "virtual-desktop-denied", .virtual_desktop = true, .advertised = false },
            .{ .model = "virtual-code-mode", .virtual_desktop = true, .code_mode = true, .initially_reduced = true },
        };

        fn functions(case: Case) []const model_tool_schema.FunctionSchema {
            if (!case.advertised) return &.{builtin_tools.read_file.model_schema};
            if (case.virtual_desktop) {
                return if (case.initially_reduced)
                    &.{ builtin_tools.read_file.model_schema, builtin_tools.native_virtual_desktop_model_schema }
                else
                    &.{ builtin_tools.read_file.model_schema, builtin_tools.virtual_desktop_model_schema };
            }
            return if (case.initially_reduced)
                &.{ builtin_tools.read_file.model_schema, builtin_tools.native_desktop_model_schema }
            else
                &.{ builtin_tools.read_file.model_schema, builtin_tools.desktop.model_schema };
        }

        fn observe(request: stream_provider.ModelRequest) !void {
            const case = for (entries) |entry| {
                if (std.mem.eql(u8, request.model, entry.model)) break entry;
            } else return error.TestUnexpectedModel;
            try std.testing.expectEqual(case.expected, request.tools.computer);
            if (!case.code_mode) {
                const read_file = request.tools.advertisedFunction("read_file") orelse return error.TestExpectedReadFileTool;
                try std.testing.expectEqual(builtin_tools.read_file.model_schema.input_schema.properties.ptr, read_file.input_schema.properties.ptr);
                if (!case.advertised or case.initially_reduced == (case.expected != .none)) {
                    try std.testing.expectEqual(functions(case).ptr, request.tools.advertised_functions.ptr);
                }
            }
            if (!case.advertised or case.code_mode) {
                try std.testing.expect(request.tools.advertisedFunction("desktop") == null);
                return;
            }
            const desktop = request.tools.advertisedFunction("desktop") orelse return error.TestExpectedDesktopTool;
            const expected_schema = if (case.virtual_desktop)
                if (case.expected == .none) builtin_tools.virtual_desktop_model_schema else builtin_tools.native_virtual_desktop_model_schema
            else if (case.expected == .none)
                builtin_tools.desktop.model_schema
            else
                builtin_tools.native_desktop_model_schema;
            try std.testing.expectEqual(expected_schema.input_schema.properties.ptr, desktop.input_schema.properties.ptr);
            var has_focus = false;
            for (desktop.input_schema.properties[0].shape.?.array_objects.one_of) |action| {
                for (action.properties[0].shape.?.enum_values) |name| {
                    if (std.mem.eql(u8, name, "focus")) has_focus = true;
                }
            }
            try std.testing.expectEqual(!case.virtual_desktop, has_focus);
            if (case.expected == .anthropic_20251124) {
                const size = try computer_native.screenshotSize(.anthropic_20251124, request.model, 3840, 2160);
                try std.testing.expectEqual(size.width, request.tools.computer_display_width);
                try std.testing.expectEqual(size.height, request.tools.computer_display_height);
            }
        }

        fn display(_: *anyopaque, _: std.mem.Allocator) !?protocol.Display {
            return .{ .id = 1, .frame = .{ .x = 0, .y = 0, .width = 3840, .height = 2160 }, .primary = true };
        }
    };

    const alloc = std.testing.allocator;
    for (Cases.entries) |case| {
        var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "ok" }});
        defer gateway.deinit();
        gateway.observe_request = Cases.observe;
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.tool_registry = .{ .tools = &.{ builtin_tools.read_file, builtin_tools.desktop } };
        hooks.default_model_capabilities.computer = capabilities.resolveComputer(case.protocol, case.model, case.computer, .on);
        hooks.default_model_capabilities.computer_override = case.computer;
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.computer_use = case.enabled;
        config.computer_native_tools = case.mode;
        config.provider_capabilities.protocol = case.protocol;
        config.origin = case.origin;
        config.tool_call_mode = if (case.code_mode) .code else .native;
        config.advertised_tool_names = if (case.advertised) &.{ "read_file", "desktop" } else &.{"read_file"};
        config.advertised_functions = Cases.functions(case);
        var job = fixture.job();
        job.model = @constCast(case.model);
        var deps = hooks.deps();
        deps.agent_stream_provider = gateway.provider();
        deps.active_computer_display = if (case.display_available) Cases.display else null;
        var lifecycle = support.testLifecycleContext(hooks_module.RuntimeView.empty(), alloc, config.workspace_root);
        lifecycle.scope.kind = case.scope;
        var agent: runtime_agent.Agent = .{};
        defer agent.deinit(alloc);
        try runtime_orchestrator.processAgentPrompt(&agent, &deps, null, lifecycle, config, job);
        try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    }
}

test "vision tools stay identical after restoring history with a cold model catalog" {
    const std = @import("std");
    const support = @import("tests/support.zig");
    const configured_provider = @import("../../config/configured_provider.zig");
    const tool_projection = @import("../../tooling/tool_projection.zig");
    const tool_set_contract = @import("../../tooling/tool_set.zig");
    const runtime_agent = @import("agent.zig");
    const runtime_orchestrator = @import("orchestrator.zig");
    const hooks_module = @import("../../hooks/hooks.zig");
    const tool_set = tool_set_contract.ToolSet{
        .registry = .{ .tools = &.{ builtin_tools.read_file, builtin_tools.look } },
        .order = &.{ "read_file", "look" },
        .read_only_tool_names = &.{"read_file"},
    };
    const alloc = std.testing.allocator;
    inline for (.{
        configured_provider.Protocol.@"openai-chat-completions",
        configured_provider.Protocol.@"openai-responses",
        configured_provider.Protocol.@"anthropic-messages",
    }) |protocol| {
        const definition = configured_provider.Definition{
            .id = "local",
            .protocol = protocol,
            .base_url = "http://127.0.0.1:1/v1",
            .auth = .none,
        };
        var gateway = support.FakeGateway.init(alloc, &.{
            .{ .content = "first answer" },
            .{ .content = "next answer" },
            .{ .content = "next answer" },
        });
        defer gateway.deinit();
        gateway.serializer = switch (protocol) {
            .@"openai-chat-completions" => @import("../../../providers/chat_completions.zig").bundle(&definition).agent_stream.?,
            .@"openai-responses" => @import("../../../providers/responses_adapter.zig").bundle(&definition).agent_stream.?,
            .@"anthropic-messages" => @import("../../../providers/anthropic_adapter.zig").bundle(&definition).agent_stream.?,
        };
        var hooks = support.FakeAgentRuntimeDeps.init(alloc);
        defer hooks.deinit();
        hooks.tool_registry = tool_set.registry;
        hooks.default_model_capabilities = .{ .context_window = 262_144, .image_input_support = .non_native };
        var projection = try tool_projection.buildModelToolProjectionForSet(alloc, tool_set, .{});
        defer projection.deinit(alloc);
        var fixture = support.PromptFixture{};
        var config = fixture.config();
        config.provider_capabilities.protocol = protocol;
        config.advertised_tool_names = projection.advertised_names;
        config.advertised_functions = projection.advertised_functions;
        var job = fixture.job();
        job.model = @constCast("endpoint-only-model");
        var deps = hooks.deps();
        deps.agent_stream_provider = gateway.provider();
        const lifecycle = support.testLifecycleContext(hooks_module.RuntimeView.empty(), alloc, config.workspace_root);
        var live: runtime_agent.Agent = .{};
        defer live.deinit(alloc);
        try runtime_orchestrator.processAgentPrompt(&live, &deps, null, lifecycle, config, job);
        try std.testing.expectEqual(@as(usize, 1), hooks.history_turns.items.len);
        try live.appendHistoryEntry(alloc, hooks.history_turns.items[0]);
        var restored: runtime_agent.Agent = .{};
        defer restored.deinit(alloc);
        try restored.restoreHistory(alloc, live.history.items);

        job.prompt = @constCast("next prompt");
        job.history = live.history.items;
        try runtime_orchestrator.processAgentPrompt(&live, &deps, null, lifecycle, config, job);
        // Endpoint-only ids acquire non_native from a warm picker listing,
        // but have unknown image support after restart until it loads again.
        hooks.default_model_capabilities.image_input_support = .unknown;
        job.history = restored.history.items;
        try runtime_orchestrator.processAgentPrompt(&restored, &deps, null, lifecycle, config, job);
        try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
        var expected = try std.json.parseFromSlice(std.json.Value, alloc, gateway.request_bodies.items[0], .{});
        defer expected.deinit();
        const expected_tools = try std.json.Stringify.valueAlloc(alloc, expected.value.object.get("tools").?, .{});
        defer alloc.free(expected_tools);
        try std.testing.expect(std.mem.find(u8, expected_tools, "\"name\":\"look\"") != null);
        for (gateway.request_bodies.items[1..]) |body| {
            var actual = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
            defer actual.deinit();
            const actual_tools = try std.json.Stringify.valueAlloc(alloc, actual.value.object.get("tools").?, .{});
            defer alloc.free(actual_tools);
            try std.testing.expectEqualStrings(expected_tools, actual_tools);
        }
        for (gateway.request_controls.items) |controls| try std.testing.expectEqual(@import("../stream_provider.zig").VisionMode.optional, controls.vision_mode);
    }
}

test "provider request prunes computer scene history and signed reasoning at the checkpoint" {
    const std = @import("std");
    const support = @import("tests/support.zig");
    const types = @import("../../shared/types.zig");
    const configured_provider = @import("../../config/configured_provider.zig");
    const anthropic = @import("../../../providers/anthropic_adapter.zig");
    const runtime_agent = @import("agent.zig");
    const runtime_orchestrator = @import("orchestrator.zig");
    const hooks_module = @import("../../hooks/hooks.zig");
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const history_alloc = arena.allocator();
    const definition = configured_provider.Definition{
        .id = "local",
        .protocol = .@"anthropic-messages",
        .base_url = "http://127.0.0.1:1/v1",
        .auth = .none,
    };
    const bundle = anthropic.bundle(&definition);
    const model = "scene-model";
    const scene = "[{\"action\":\"observe\",\"machine\":null,\"text\":\"s7:1 scene-element-marker\\n\",\"failed\":false}]";
    var calls: [40]types.ToolCall = undefined;
    var results: [40]types.PersistedToolResult = undefined;
    var steps: [40]types.ToolExecutionStep = undefined;
    for (&steps, 0..) |*step, index| {
        const id = try std.fmt.allocPrint(history_alloc, "desktop_{d}", .{index});
        calls[index] = .{ .id = id, .name = "desktop", .arguments_json = "{}" };
        results[index] = .{
            .tool_call_id = id,
            .tool_name = @constCast("desktop"),
            .status = .success,
            .output = @constCast(scene),
            .output_bytes = scene.len,
            .stored_output_bytes = scene.len,
        };
        step.* = .{ .tool_calls = calls[index .. index + 1], .tool_results = results[index .. index + 1] };
    }
    const replay = "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"scene-private-reasoning\",\"signature\":\"scene-signature\"}],\"_tool_call_ids\":[\"desktop_39\"]}";
    steps[39].provider_replay = .{ .source = .{ .provider = bundle.model_catalog.?.provider_id, .model = model }, .parts_json = replay };
    var history = [_]types.HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("Use the desktop") },
        .assistant = @constCast("Finished"),
        .execution = .{ .tool_steps = &steps },
    } }};
    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "Next answer" }});
    defer gateway.deinit();
    gateway.serializer = bundle.agent_stream.?;
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.provider_capabilities.protocol = .@"anthropic-messages";
    config.auto_compaction = false;
    var job = fixture.job();
    job.provider = bundle.model_catalog.?.provider_id;
    job.model = @constCast(model);
    job.history = &history;
    var deps = hooks.deps();
    deps.agent_stream_provider = gateway.provider();
    deps.agent_stream_provider.project_replay_fn = bundle.agent_stream.?.project_replay_fn;
    const lifecycle = support.testLifecycleContext(hooks_module.RuntimeView.empty(), alloc, config.workspace_root);
    var live: runtime_agent.Agent = .{};
    defer live.deinit(alloc);
    try runtime_orchestrator.processAgentPrompt(&live, &deps, null, lifecycle, config, job);
    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    const body = gateway.request_bodies.items[0];
    try std.testing.expectEqual(@as(usize, 8), std.mem.count(u8, body, "scene-element-marker"));
    try std.testing.expect(std.mem.find(u8, body, "scene-private-reasoning") == null);
    try std.testing.expect(std.mem.find(u8, body, "scene-signature") == null);
    try std.testing.expectEqualStrings(scene, results[0].output);
    try std.testing.expectEqualStrings(replay, steps[39].provider_replay.?.parts_json);
}

test "forked code-mode subagent keeps the parent's pinned code-mode prompt without repeating it" {
    const std = @import("std");
    const support = @import("tests/support.zig");
    const types = @import("../../shared/types.zig");
    const review_scope = @import("review_scope.zig");
    const alloc = std.testing.allocator;
    var gateway = support.FakeGateway.init(alloc, &.{.{ .content = "Forked child summary." }});
    defer gateway.deinit();
    var hooks = support.FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    const parent_instructions = [_]types.ChatMessage{
        .{ .role = .system, .content = "Parent frozen system instructions." },
        .{ .role = .system, .content = "Parent pinned code-mode prompt." },
    };
    const parent_messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "Parent root task." },
        .{ .role = .assistant, .content = "Parent inspected workspace." },
    };
    var parent_snapshot = try review_scope.Snapshot.init(alloc, gateway.provider(), .host_managed, null, .{
        .model = "test-model",
        .instructions = &parent_instructions,
        .messages = &parent_messages,
        .tool_choice = .auto,
        .provider_options = .{},
    });
    defer parent_snapshot.deinit();

    var fixture = support.PromptFixture{};
    var config = fixture.config();
    config.origin = .subagent;
    config.tool_call_mode = .code;
    config.guide_response_language = false;
    config.forked_parent_prefix = &parent_snapshot;
    config.advertised_tool_names = &.{"read_file"};
    config.advertised_functions = &.{builtin_tools.read_file.model_schema};
    var job = fixture.job();
    job.prompt = @constCast("<subagent_lifecycle>\nChild guidance.\n</subagent_lifecycle>\n\nInspect module X.");
    try support.runFakePrompt(&gateway, &hooks, config, job);

    try std.testing.expectEqual(@as(usize, 1), gateway.request_bodies.items.len);
    const body = gateway.request_bodies.items[0];
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "Parent pinned code-mode prompt."));
    try std.testing.expect(std.mem.find(u8, body, "Tool calling mode: code.") == null);
    const prompt_pos = std.mem.find(u8, body, "Parent pinned code-mode prompt.").?;
    const root_pos = std.mem.find(u8, body, "Parent root task.") orelse return error.TestUnexpectedResult;
    const child_pos = std.mem.find(u8, body, "Inspect module X.") orelse return error.TestUnexpectedResult;
    try std.testing.expect(prompt_pos < root_pos);
    try std.testing.expect(root_pos < child_pos);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const tools = parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), tools.len);
    try std.testing.expectEqualStrings("code_action", tools[0].object.get("function").?.object.get("name").?.string);
}
