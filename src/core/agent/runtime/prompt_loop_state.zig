//! Borrowed, stack-resident state at the original loop lifetime boundaries.
//! Turn fields retain turn-arena storage; Step/Attempt borrow the overlay arena
//! until the next step reset. Batch/Call never outlive their enclosing step.
//! Fields without a default value are caller inputs. Other fields are assigned
//! at the same ordered initialization point as the original loop, before use.
//! Resource cleanup is registered in the owning driver, not on these records.
const types = @import("../../shared/types.zig");

pub const Flow = enum { proceed, next_step, retry_attempt, next_batch, next_tool, done };

pub const LockedComputerConfig = struct {
    mode: @import("../../config/model_capabilities.zig").Computer,
    display_width: u32 = 0,
    display_height: u32 = 0,
};

pub fn State(comptime Support: type) type {
    return struct {
        const AgentRuntimeDeps = Support.AgentRuntimeDeps;
        const Allocator = Support.Allocator;
        const ChatMessage = Support.ChatMessage;
        const CommonStopState = Support.CommonStopState;
        const Config = Support.Config;
        const ContextOverflowRecoveryState = Support.ContextOverflowRecoveryState;
        const FilteredProviderCalls = Support.FilteredProviderCalls;
        const HistoryProjectionCache = Support.HistoryProjectionCache;
        const HistoryTurn = Support.HistoryTurn;
        const LifecycleContext = Support.LifecycleContext;
        const ParentTurnDeliveryState = Support.ParentTurnDeliveryState;
        const PermissionGrant = Support.PermissionGrant;
        const PreparedSkills = Support.PreparedSkills;
        const PreparedToolCall = Support.PreparedToolCall;
        const PromptFinishTrace = Support.PromptFinishTrace;
        const ProviderPromptProjection = Support.ProviderPromptProjection;
        const QueuedPrompt = Support.QueuedPrompt;
        const ToolCall = Support.ToolCall;
        const ToolExecutionResult = Support.ToolExecutionResult;
        const TraceContext = Support.otel.Context;
        const TurnFinalizationGuard = Support.TurnFinalizationGuard;
        const VisionPolicy = Support.VisionPolicy;
        const agent_stream_provider = Support.agent_stream_provider;
        const code_action_runtime = Support.code_action_runtime;
        const command_admission = Support.command_admission;
        const context_contract = Support.context_contract;
        const otel = Support.otel;
        const model_capabilities = Support.model_capabilities;
        const model_response_recovery = Support.model_response_recovery;
        const permission_auto_classifier = Support.permission_auto_classifier;
        const runtime_agent = Support.runtime_agent;
        const runtime_assistant_stream = Support.runtime_assistant_stream;
        const runtime_deps = Support.runtime_deps;
        const runtime_gateway_step = Support.runtime_gateway_step;
        const runtime_parallel_execution = Support.runtime_parallel_execution;
        const runtime_prompt_context = Support.runtime_prompt_context;
        const runtime_telemetry = Support.runtime_telemetry;
        const runtime_tool_admission = Support.runtime_tool_admission;
        const runtime_tool_batch = Support.runtime_tool_batch;
        const runtime_look_contracts = Support.runtime_look_contracts;
        const std = Support.std;
        const tool_preparation = Support.tool_preparation;
        const tooling_tool_admission = Support.tooling_tool_admission;

        pub const Turn = struct {
            deps: *const AgentRuntimeDeps,
            semantic_presentation: ?runtime_assistant_stream.SemanticPresentationSink,
            lifecycle: LifecycleContext,
            config: Config,
            job: QueuedPrompt,
            skills: PreparedSkills,
            initial_request_capabilities: model_capabilities.Capabilities,
            base_nested_terminal_advertised: bool,
            base_nested_subagent_advertised: bool,
            finalization: *TurnFinalizationGuard,
            arena: Allocator,
            turn_id: u64,
            trace_ctx: TraceContext,
            stable_prefix_ptr: *std.ArrayList(ChatMessage),
            history_messages_ptr: *std.ArrayList(ChatMessage),
            within_turn_suffix_ptr: *std.ArrayList(ChatMessage),
            overlay_arena_state: *std.heap.ArenaAllocator,
            local_grants_ptr: *std.ArrayList(PermissionGrant),
            completed_tool_names_ptr: *std.ArrayList([]u8),
            summary_accumulator_ptr: *runtime_telemetry.TurnSummaryAccumulator,
            finish_trace_ptr: *PromptFinishTrace,
            interrupted_persisted_ptr: *bool,
            current_user_message: ChatMessage,
            stop_state: *CommonStopState,
            agent: *runtime_agent.Agent,
            capture_request: ?*Support.RootRequestCapture = null,
            request_capabilities: model_capabilities.Capabilities = undefined,
            tool_image_capabilities_resolved: bool = undefined,
            stable_prefix: std.ArrayList(ChatMessage) = undefined,
            history_messages: std.ArrayList(ChatMessage) = undefined,
            within_turn_suffix: std.ArrayList(ChatMessage) = undefined,
            local_grants: std.ArrayList(PermissionGrant) = undefined,
            code_kernel: ?code_action_runtime.Kernel = undefined,
            code_kernel_restarted: bool = undefined,
            mutation_epoch: u64 = 0,
            /// True once this root turn mutated files or ran a shell command.
            had_workspace_work: bool = false,
            /// First-step computer tool selection pinned for the turn to avoid mid-turn tools-prefix churn.
            locked_computer_config: ?LockedComputerConfig = null,
            ask_model_turn: @import("ask_model_executor.zig").AskModelTurn = undefined,
            turn_file_mutation_denials: runtime_tool_admission.TurnFileMutationDenials = undefined,
            turn_review_cache: runtime_tool_admission.TurnReviewCache = undefined,
            terminal_validation_retry: runtime_tool_admission.TerminalValidationRetryState = undefined,
            malformed_arguments_retry: runtime_tool_admission.MalformedArgumentsRetryState = undefined,
            repeated_tool_failure: runtime_tool_admission.RepeatedToolFailureState = undefined,
            repeated_failure_reminder: ?[]const u8 = null,
            active_compaction_handoff: ?ChatMessage = undefined,
            active_compaction_history_tail: []const ChatMessage = undefined,
            compaction_history: []const HistoryTurn = undefined,
            compacted_suffix_len: usize = undefined,
            compacted_suffix_replay_strip_end: usize = undefined,
            compaction_count: usize = undefined,
            completed_tool_names: std.ArrayList([]u8) = undefined,
            context_delivery_state: context_contract.DeliveryState = undefined,
            root_user_intent_context: []const u8 = undefined,
            active_api_key: []const u8 = undefined,
            summary_accumulator: runtime_telemetry.TurnSummaryAccumulator = undefined,
            finish_trace: PromptFinishTrace = undefined,
            interrupted_persisted: bool = undefined,
            fenced_call_rejected: bool = undefined,
            closeout_gate_dispatched: bool = undefined,
            last_step_ctx: TraceContext = undefined,
            current_step_index: usize = undefined,
            last_tool_call_name: []const u8 = undefined,
            last_tool_call_id: []const u8 = undefined,
            last_gateway_message_count: usize = undefined,
            selected_dynamic_tools: std.ArrayList(agent_stream_provider.DynamicFunctionTool) = undefined,
            frozen_removed_dynamic_tool_names: []const []const u8 = &.{},
            current_user_effective: ChatMessage = undefined,
            pending_image_ids: []const usize = undefined,
            active_presentation_group_id: ?types.ToolPresentationGroupId = undefined,
            selected_fast_mode: bool = undefined,
            semantic_limit: usize = undefined,
            route_fast_mode: bool = undefined,
            fast_unavailable_notified: bool = undefined,
            tool_image_strip_notified: bool = undefined,
            semantic_attempt: usize = undefined,
            retry_pacing: model_response_recovery.RetryPacingState = undefined,
            recovery_started_at_ms: ?i64 = undefined,
            recovery_last_progress: ?usize = undefined,
            recovery_no_progress_streak: usize = undefined,
            recovery_strategy: ?model_response_recovery.Strategy = undefined,
            recovery_cause: model_response_recovery.FailureCause = undefined,
            latest_recovery_diagnostic: ?types.ModelFailureDiagnostic = undefined,
            pending_auto_retry_status: ?types.RouteRecoveryStatus = undefined,
            preserved_tool_evidence: model_response_recovery.ToolEvidence = undefined,
            restore_recovery_source: bool = undefined,
            step: usize = undefined,
            history_projection_cache: HistoryProjectionCache = undefined,
        };

        pub const Step = struct {
            step_ctx: TraceContext = undefined,
            overlay_arena: Allocator = undefined,
            parent_turn_delivery: ParentTurnDeliveryState = undefined,
            ephemeral_overlay: std.ArrayList(ChatMessage) = undefined,
            provider_prompt: ProviderPromptProjection = undefined,
            gateway_instructions: std.ArrayList(ChatMessage) = undefined,
            gateway_messages: std.ArrayList(ChatMessage) = undefined,
            current_user_message_index: usize = undefined,
            stream_ctx: runtime_assistant_stream.StreamChunkContext = undefined,
            advertised_dynamic_tools: []const agent_stream_provider.DynamicFunctionTool = undefined,
            advertised_dynamic_tool_names: []const []const u8 = undefined,
            frozen_unavailable_tool_names: []const []const u8 = &.{},
            last_assembly_observation: ?@import("assembly_fingerprint.zig").AuditObservation = null,
            stream_result: runtime_gateway_step.StreamResult = undefined,
            stream_result_set: bool = undefined,
            gateway_model: []const u8 = undefined,
            successful_gateway_model: []const u8 = undefined,
            successful_request_cost: ?runtime_prompt_context.RequestCost = undefined,
            successful_vision_route: runtime_look_contracts.VisionRoute = undefined,
            successful_vision_mode: runtime_gateway_step.LookToolMode = undefined,
            reset_stream_for_next_attempt: bool = undefined,
            assistant_prefill_recovery_used: bool = undefined,
            request_rebuilt_since_attempt: bool = undefined,
            context_overflow_recovery: ContextOverflowRecoveryState = undefined,
            recovery_has_unexecuted_tool_start: bool = undefined,
            successful_recovery_strategy: ?model_response_recovery.Strategy = undefined,
            completion: types.ModelCompletion = undefined,
            provider_replay: ?types.ProviderReplay = undefined,
            filtered_provider_calls: FilteredProviderCalls = undefined,
            partial_assistant: []const u8 = undefined,
            disposition: types.ProviderCompletionDisposition = undefined,
            finish_reason: types.ProviderFinishReason = undefined,
            terminal_provider_completion: bool = undefined,
            final_provider_replay: ?types.ProviderReplay = undefined,
            code_action: ?code_action_runtime.Driver = undefined,
            code_action_terminal: bool = false,
            first_request: bool = true,
            cot_review_reminder: ?[]const u8 = null,
            cot_review_regenerated: bool = false,
            code_action_span: ?otel.Span = null,
            code_action_outcome: []const u8 = "failed",
            code_action_error: ?[]const u8 = null,
            code_action_calls: usize = 0,
            code_action_batches: usize = 0,
            tool_prepare_span: ?otel.Span = null,

            pub fn beginToolPreparation(self: *Step) void {
                self.finishToolPreparation();
                self.tool_prepare_span = otel.startSpan("reirin.tool_prepare", self.step_ctx, .internal);
            }

            pub fn finishToolPreparation(self: *Step) void {
                if (self.tool_prepare_span) |*span| {
                    span.end();
                }
                self.tool_prepare_span = null;
            }
        };

        pub const Attempt = struct {
            just_rebuilt_request: bool = undefined,
            vision_policy: VisionPolicy = undefined,
            vision_route: runtime_look_contracts.VisionRoute = undefined,
            vision_mode: runtime_gateway_step.LookToolMode = undefined,
            request_messages: []const ChatMessage = undefined,
            // Borrow the pre-supersession request so summary compaction sees
            // original tool output, never the request-only replacement text.
            unsuperseded_request_messages: []const ChatMessage = undefined,
            request_data: agent_stream_provider.RequestData = undefined,
            prepared_request_body: ?[]const u8 = undefined,
            request_cost_for_attempt: ?runtime_prompt_context.RequestCost = undefined,
            request_cost: runtime_prompt_context.RequestCost = undefined,
            compaction_trigger: runtime_prompt_context.CompactionTrigger = undefined,
            gateway_wait_started_ms: i64 = undefined,
            gateway_delivery: runtime_gateway_step.DeliveryCertainty = undefined,
            gateway_attempt_evidence: runtime_gateway_step.AttemptEvidence = undefined,
            response_completion: types.ModelCompletion = undefined,
            response_failure: ?agent_stream_provider.Failure = undefined,
            settled_disposition: types.ProviderCompletionDisposition = undefined,
            attempt_completion: types.ModelCompletion = undefined,
            attempt_disposition: types.ProviderCompletionDisposition = undefined,
            partial_assistant: []const u8 = undefined,
        };

        pub const Batch = struct {
            preparation_allocator: Allocator = undefined,
            prepared_tool_calls: []PreparedToolCall = undefined,
            effective_tool_calls: []ToolCall = undefined,
            pending_assistant: ChatMessage = undefined,
            preparation_batch: tool_preparation.ReadyCallBatch = undefined,
            context_deferred_calls: []bool = undefined,
            context_delta: bool = undefined,
            context_reminder: ?ChatMessage = null,
            step_batch: runtime_tool_batch.StepBatchState = undefined,
            batch_results_start: usize = 0,
            settled_look_ids: std.ArrayList(usize) = undefined,
            parallel_skip_until: usize = undefined,
            /// Responses cannot accept a computer error without a screenshot;
            /// still settle every block before ending the turn locally.
            stop_after_native_results: bool = false,
        };

        pub const Call = struct {
            tool_call: ToolCall = undefined,
            root_live_permission_mode: ?types.PermissionMode = undefined,
            root_action_permission_mode: types.PermissionMode = undefined,
            parallel_group: runtime_parallel_execution.LeadingGroup = undefined,
            parallel_len: usize = undefined,
            tool_display_target: ?[]const u8 = undefined,
            expected_mcp_runtime_generation: ?u64 = undefined,
            is_file_mutation: bool = undefined,
            prepared_file_mutation: ?tooling_tool_admission.PreparedFileMutationCall = undefined,
            external_file_action_identity: ?tooling_tool_admission.FileMutationActionIdentity = undefined,
            live_authority_target: ?[]const u8 = undefined,
            live_target_failure: ?[]const u8 = undefined,
            live_authority: ?runtime_deps.ResolvedLiveToolAuthority = undefined,
            action_permission_mode: types.PermissionMode = undefined,
            action_grants: []const PermissionGrant = undefined,
            status_started: bool = undefined,
            defer_auto_command_lifecycle: bool = undefined,
            call_allocator: Allocator = undefined,
            result_allocator: Allocator = undefined,
            execution_call: ToolCall = undefined,
            review_context: permission_auto_classifier.ReviewTurnContext = undefined,
            tool_execution_root_user_context: []const u8 = undefined,
            permission_result: command_admission.PermissionOutcome = undefined,
            validated_permission_generation: u64 = undefined,
            exact_human_approval: command_admission.HumanApprovalProvenance = undefined,
            permission_outcome: command_admission.PermissionOutcome = undefined,
            decision: types.ToolPermissionDecision = undefined,
            execution_authority: command_admission.ToolExecutionAuthority = undefined,
            file_display_path: ?[]const u8 = undefined,
            one_time_execution_grants: std.ArrayList(PermissionGrant) = undefined,
            committed_file_tool_name: ?[]u8 = undefined,
            execution_lifecycle_id: types.ToolLifecycleId = undefined,
            execution_is_command: bool = undefined,
            execution_error: ?anyerror = undefined,
            execution: ToolExecutionResult = undefined,
            result_commit_pending: bool = undefined,
            prepared_tool_call: PreparedToolCall = undefined,
            tool_call_index: usize = undefined,
        };
    };
}
