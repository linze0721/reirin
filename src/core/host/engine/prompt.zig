const std = @import("std");
const test_tier = @import("test_tier");
const mem_utils = @import("../../shared/mem_utils.zig");
const i18n = @import("../../i18n/i18n.zig");
const skill_contract = @import("../../skills/skill_contract.zig");
const skill_presentation = @import("../../skills/skill_presentation.zig");
const command_admission = @import("../../permissions/command_admission.zig");
const auth_runtime = @import("../../auth/auth_runtime.zig");
const credentials = @import("../../auth/credentials.zig");
const host_target = @import("../../hosts/target.zig");
const browser_capabilities = @import("../../hosts/browser_capabilities.zig");
const session_title_generation = @import("../../session/session_title_generation.zig");
const js_host_tools = if (host_target.is_wasm)
    @import("../../hosts/js_host_tools.zig")
else
    struct {};
const js_host_steering = if (host_target.is_wasm)
    @import("../../hosts/js_host_steering.zig")
else
    struct {};
const io_mod = @import("../../shared/io.zig");
const image_attachments = @import("../../images/image_attachments.zig");
const jsonrpc = @import("../../shared/jsonrpc.zig");
const TestRpcCapture = @import("test_rpc_capture.zig").Capture;
const acp_types = @import("types.zig");
const server = @import("runtime.zig");
const sessions = @import("sessions.zig");
const agent_runtime = @import("../../agent/agent_runtime.zig");
const agent_execution_memory = @import("../../agent/execution_memory.zig");
const turn_evidence = @import("../../agent/turn_evidence.zig");
const diff_mod = @import("../../output/diff.zig");
const file_mutation_contract = @import("../../tooling/file_mutation_contract.zig");
const mcp_runtime = @import("../../mcp/mcp_runtime.zig");
const mcp_model_catalog = @import("../../mcp/model_catalog.zig");
const mcp_elicitation = @import("../../mcp/elicitation.zig");
const mcp_elicitation_interaction = @import("../../mcp/elicitation_interaction.zig");
const mrtr = @import("../../mcp/mrtr.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const auto_classifier_context = @import("../../permissions/auto_classifier_context.zig");
const permissions = @import("../../permissions/permissions.zig");
const permission_request = @import("../../permissions/permission_request.zig");
const session_codec = @import("../../session/session_codec.zig");
const session_store = @import("../../session/session_store.zig");
const session_runtime = @import("../../session/session.zig");
const session_usage = @import("../../session/session_usage.zig");
const subagent_agent_adapter = @import("../../subagent/agent_adapter.zig");
const subagent_domain = @import("../../subagent/domain.zig");
const subagent_execution = @import("../../subagent/execution.zig");
const subagent_model_contract = @import("../../subagent/model_contract.zig");
const gateway_model_catalog = @import("../../providers/model_catalog.zig");
const gateway_provider = @import("../../providers/gateway_provider.zig");
const usage_recovery = @import("../../session/usage_recovery.zig");
const skill_invocation = @import("../../skills/skill_invocation.zig");
const context_contract = @import("../../workspace/context_contract.zig");
const config_runtime = @import("../../config/config_runtime.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const computer_protocol = @import("../../computer/protocol.zig");
const provider_set = @import("../../providers/provider_set.zig");
const mode_registry = @import("../../modes/mode_registry.zig");
const telemetry = @import("../../telemetry/telemetry.zig");
const display_width = @import("../../shared/display_width.zig");
const tool_projection_mod = @import("../../tooling/tool_projection.zig");
const model_tool_schema = @import("../../tooling/model_tool_schema.zig");
const tool_admission = @import("../../tooling/tool_admission.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_mcp_runtime = @import("../../tooling/tool_mcp_runtime.zig");
const tool_presentation = @import("../../tooling/tool_presentation.zig");
const tool_call_presentation = @import("tool_call_presentation.zig");
const tool_result_errors = @import("../../tooling/tool_result_errors.zig");
const tool_result_limits = @import("../../tooling/tool_result_limits.zig");
const result_store = @import("../../session/result_store.zig");
const tool_runtime = @import("../../tooling/tool_runtime.zig");
const command_output_content = @import("../../tooling/command_output_content.zig");
const builtin_tools = @import("../../../builtins/tools.zig");
const types = @import("../../shared/types.zig");
const worker_runtime = @import("../../agent/worker_runtime.zig");
const turn_capture = @import("../../agent/runtime/turn_capture.zig");
const committed_files = @import("../../tooling/committed_files.zig");
const file_mutation = @import("../../tooling/file_mutation.zig");
const interactions = @import("../../host/interactions.zig");
const localized_text = @import("../../i18n/localized_text.zig");
const session_host = @import("../../host/session_host.zig");
const background = @import("../../host/background.zig");
const intent_planner = @import("../../progress/intent_planner.zig");
const command_services = @import("../../host/command_services.zig");
const review_scope = @import("../../agent/runtime/review_scope.zig");

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;

const no_active_session_rpc_error = jsonrpc.RpcError{
    .code = ErrorCode.invalid_params,
    .message = "No active session",
};
const ToolCall = types.ToolCall;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolPermissionDecision = types.ToolPermissionDecision;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;

pub const TerminalOutcome = union(enum) {
    stop_reason: acp_types.StopReason,
    rpc_error: jsonrpc.RpcError,
};

fn promptInputFailure(err: anyerror) anyerror!TerminalOutcome {
    return switch (err) {
        error.OutOfMemory => err,
        error.UnsupportedPromptImage => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Image prompt blocks are not supported in this runtime",
        } },
        error.InvalidPromptImage,
        error.InvalidImageId,
        error.ImageIdOverflow,
        error.UnsupportedImageType,
        error.ImageSnapshotMediaTypeMismatch,
        => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid image prompt block",
        } },
        error.ImageTooLarge => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Image prompt exceeds size limit",
        } },
        else => err,
    };
}

fn promptExecutionFailure(err: anyerror) anyerror!TerminalOutcome {
    return switch (err) {
        error.ModelImageCapabilityUnavailable,
        error.SubscriptionNativeImageUnavailable,
        => .{ .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Image prompts are unavailable for the selected model",
        } },
        else => err,
    };
}

/// Admission performs the same prompt checks before starting a hosted worker.
pub fn hostedInputFailure(err: anyerror) anyerror!TerminalOutcome {
    return switch (err) {
        error.EmptyPrompt => .{ .rpc_error = .{ .code = ErrorCode.invalid_params, .message = "Empty prompt" } },
        error.InvalidRecoveryPrompt => .{ .rpc_error = .{ .code = ErrorCode.invalid_params, .message = "Recovery continuation cannot include a new prompt" } },
        else => promptInputFailure(err),
    };
}

test "ACP hosted input rejection preserves canonical error and accepts the next prompt" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/workspace", .ask);
    defer state.deinit();
    const session = &state.active_session.?;
    try std.testing.expectError(error.EmptyPrompt, prepareHostedInput(alloc, session, "{\"prompt\":[]}"));
    const empty = try hostedInputFailure(error.EmptyPrompt);
    try std.testing.expectEqual(ErrorCode.invalid_params, empty.rpc_error.code);
    try std.testing.expectEqualStrings("Empty prompt", empty.rpc_error.message);
    try std.testing.expectError(error.InvalidPromptImage, prepareHostedInput(alloc, session, "{\"prompt\":[{\"type\":\"image\",\"data\":\"not base64\",\"mimeType\":\"image/png\"}]}"));
    const image = try hostedInputFailure(error.InvalidPromptImage);
    try std.testing.expectEqual(ErrorCode.invalid_params, image.rpc_error.code);
    try std.testing.expectEqualStrings("Invalid image prompt block", image.rpc_error.message);
    var next = try prepareHostedInput(alloc, session, "{\"prompt\":[{\"type\":\"text\",\"text\":\"next request\"}]}");
    defer next.deinit(alloc);
    try std.testing.expectEqualStrings("next request", next.text);
    try std.testing.expectEqual(@as(usize, 0), session.session_rt.agent.history.items.len);
}

const ProviderTerminalPublication = enum {
    not_applicable,
    pending,
    published,
};

const AgentMessageKind = enum {
    assistant,
    operational,
};

const AcpContext = struct {
    alloc: Allocator,
    state: *server.ServerState,
    session_override: ?*session_host.State = null,
    root: ?*background.Root = null,
    /// Auxiliary model lookups must not mutate the canonical route's resolver.
    /// The main root model uses its value-only admission snapshot instead.
    auxiliary_capabilities: gateway_provider.CapabilityResolver = .{},
    project_context_override: ?*const context_contract.GatheredContextSnapshot = null,
    session_id: []const u8,
    /// Tool-call IDs already announced with a pending update. Keys are owned
    /// copies of provider call ids so the ID stays stable from permission
    /// review through execution.
    published_tool_calls: std.StringHashMapUnmanaged(ProviderTerminalPublication) = .empty,
    message_id: acp_types.MessageIdBuffer = undefined,
    message_kind: ?AgentMessageKind = null,
    stop_reason: acp_types.StopReason = .end_turn,
    /// Mode and permission policy captured at prompt dispatch so mid-turn
    /// session/set_mode changes never mutate a running turn.
    captured_mode: ?[]const u8 = null,
    captured_permission_mode: ?PermissionMode = null,
    client_capabilities: ?server.ClientCapabilities = null,
    current_prompt_input: ?*ParsedPromptInput = null,
    root_request: ?[]const u8 = null,
    workspace_capture: ?*@import("workspace_capture.zig").Turn = null,
    active_turn_id: u64 = 0,
    turn_capture: ?*turn_capture.TurnCapture = null,
    committed: ?*committed_files.Ledger = null,
    committed_mutex: std.Io.Mutex = .init,
    search_runtime: @import("../../tooling/web_search_runtime.zig").Runtime = .init(.{}),
    side_started: bool = false,
    side_outcome: ?types.TurnPresentationOutcome = null,
    /// Session-service tool modes frozen at root admission; null for children,
    /// plain ACP turns and hosts without command services.
    root_features: ?RootFeatures = null,

    fn activeSession(self: *AcpContext) ?*session_host.State {
        return self.session_override orelse if (self.state.active_session) |*active| active else null;
    }

    fn capabilityResolver(self: *AcpContext) *gateway_provider.CapabilityResolver {
        return if (self.root != null) &self.auxiliary_capabilities else &self.state.capability_resolver;
    }

    fn intentPlanner(self: *AcpContext) ?*intent_planner.Planner {
        if (comptime host_target.is_wasm) return null;
        if (self.state.cfg.minimal_kernel or !self.state.progress_tracker) return null;
        const root = self.root orelse return null;
        if (root.runtime.coordinator.foregroundId() != root.owner.id) return null;
        return &self.state.side_services.planner;
    }

    fn beginSideServices(self: *AcpContext, job: *const worker_runtime.QueuedPrompt, computer_use_available: bool) !void {
        if (comptime host_target.is_wasm) return;
        if (self.state.cfg.minimal_kernel) return;
        const root = self.root orelse return;
        self.state.side_services.setPlannerEnabled(self.state.progress_tracker);
        if (!self.state.progress_tracker) {
            self.state.side_services.beginWithoutPlanner(root, job.prompt, @intCast(job.images.len));
            self.side_started = true;
            return;
        }
        const bundle = self.state.cfg.provider_set.select(job.provider);
        const stream = bundle.agent_stream orelse return;
        const model = bundle.title_model orelse job.model;
        const capabilities = availableModelCapabilities(self, model);
        var previous: ?types.TurnChecklist = null;
        var index = job.history.len;
        while (index != 0) {
            index -= 1;
            switch (job.history[index]) {
                .assistant => |turn| {
                    previous = turn.execution.checklist;
                    break;
                },
                .interrupted => |turn| {
                    previous = turn.execution.checklist;
                    break;
                },
                .compacted_summary => {},
            }
        }
        try self.state.side_services.begin(root, .{
            .turn_id = job.turn_id,
            .telemetry_ctx = root.telemetry_context,
            .user_request = job.prompt,
            .route = .{
                .stream_provider = stream,
                .model = model,
                .api_key = if (job.api_key.len != 0) job.api_key else null,
                .credential_source = job.credential_source,
                .account_id = job.account_id,
                .capabilities = capabilities,
                .provider_options = model_capabilities.resolveProviderOptionsForCapabilities(capabilities, types.ReasoningEffort.literal("low"), false),
            },
            .previous_checklist = previous,
            .computer_use_available = computer_use_available,
        }, @intCast(job.images.len));
        self.side_started = true;
    }

    fn finishSideServices(self: *AcpContext) void {
        if (comptime host_target.is_wasm) return;
        if (!self.side_started) return;
        const root = self.root orelse return;
        const history = root.state.session_rt.agent.history.items;
        const reply = if (history.len != 0) switch (history[history.len - 1]) {
            .assistant => |turn| turn.assistant,
            .interrupted => |turn| turn.assistant orelse "",
            .compacted_summary => "",
        } else "";
        self.state.side_services.finish(root, if (root.state.cancel_flag.load(.acquire)) "cancelled" else @tagName(self.side_outcome orelse .failed), reply);
    }

    fn interactionBroker(self: *const AcpContext) ?*interactions.Broker {
        // Plain ACP retains its negotiated direct permission/elicitation protocol.
        if (!self.state.cfg.interactive_admission) return null;
        return if (self.root) |root| root.state.interaction_broker else self.state.interaction_broker;
    }

    fn rpcWriter(self: *AcpContext) *jsonrpc.Writer {
        return if (self.root) |root| root.response_writer orelse &self.state.writer else &self.state.writer;
    }

    fn outboundTarget(self: *AcpContext) ?server.OutboundTarget {
        const root = self.root orelse return null;
        const writer = root.response_writer orelse return null;
        const active: *server.ActivePrompt = @ptrCast(@alignCast(root.context orelse return null));
        return .{ .connection_id = active.connection_id orelse return null, .writer = writer };
    }

    fn backgrounded(self: *AcpContext) bool {
        return if (self.root) |root| root.runtime.coordinator.isBackgrounded(root.owner.id) else false;
    }

    fn requireWritable(session: *session_host.State, root: ?*background.Root) !void {
        if (root) |value| return value.requireWritable();
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        if (session.writable) |*loaded| try loaded.requireWritable();
    }

    fn persistHistory(self: *AcpContext, turn: HistoryTurn) !void {
        if (self.root) |root| {
            errdefer if (root.owner.history_committed) if (self.current_prompt_input) |input| input.retainImageSnapshots();
            try root.appendHistoryTurn(turn);
            if (self.current_prompt_input) |input| input.retainImageSnapshots();
            return;
        }
        const session = self.activeSession() orelse return error.SessionPersistenceUnavailable;
        try persistAcpHistoryTurn(self.alloc, session, turn, self.current_prompt_input);
        if (comptime !host_target.is_wasm) if (self.workspace_capture) |capture_turn| {
            session.session_write_mutex.lockUncancelable(io_mod.getIo());
            defer session.session_write_mutex.unlock(io_mod.getIo());
            @import("workspace_capture.zig").committed(self.state.alloc, capture_turn, if (session.writable) |*value| value else null, null);
        };
    }

    fn rememberCommittedFile(self: *AcpContext, path: []const u8) !void {
        if (self.root) |root| {
            try root.rememberChangedFile(path);
            if (self.state.command_host) |host| host.recordCrewCommittedFile(root.owner.id, path);
            return;
        }
        if (self.committed) |ledger| _ = try ledger.remember(self.alloc, path);
    }

    fn emitOutput(self: *AcpContext, event: worker_runtime.WorkerEvent) !void {
        if (self.root) |root| {
            // Root output bypasses the worker queue; keep its connectivity
            // wait state current for `_reirin/turn/pause_recovery`.
            root.owner.worker.observeRecoveryEvent(event);
            return root.emitOutput(event) catch |err| {
                // The root retained this semantic event and the original sink
                // failure. Its terminal projection rebuilds durable history;
                // client presentation cannot discard a completed suffix.
                if (err == error.RootOutputDeliveryFailed) return;
                return err;
            };
        }
        return server.emitOutput(self.state, event);
    }

    fn childCapability(self: *AcpContext) ?*@import("../../session/session_child_store.zig").SessionChildCapability {
        const writable = if (self.root) |root| root.runtime.binding.?.writable else if (self.activeSession()) |session| if (session.writable) |*value| value else null else null;
        return if (writable) |value| value.childCapability() catch |err| {
            telemetry.log(.warn, "acp", .{ .session_id = self.session_id, .turn_id = self.active_turn_id }, "session child capability unavailable err={s}", .{@errorName(err)});
            return null;
        } else null;
    }

    fn deinitPublishedToolCalls(self: *AcpContext) void {
        var keys = self.published_tool_calls.keyIterator();
        while (keys.next()) |key| mem_utils.free(self.alloc, key.*);
        self.published_tool_calls.deinit(self.alloc);
        self.auxiliary_capabilities.deinit(self.alloc);
    }

    fn sendUpdate(self: *AcpContext, update_json: []const u8) !void {
        if (self.backgrounded()) return;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&out);
        try acp_types.writeSessionUpdate(&out.writer, self.session_id, update_json);
        try self.rpcWriter().writeNotification(self.alloc, "session/update", out.writer.buffered());
    }

    fn assistantMessageId(self: *AcpContext) []const u8 {
        return self.messageId(.assistant);
    }

    fn operationalMessageId(self: *AcpContext) []const u8 {
        return self.messageId(.operational);
    }

    fn messageId(self: *AcpContext, kind: AgentMessageKind) []const u8 {
        if (self.message_kind != kind) {
            _ = acp_types.generateMessageId(&self.message_id);
            self.message_kind = kind;
        }
        return &self.message_id;
    }

    fn sendAgentText(self: *AcpContext, message_id: []const u8, text: []const u8) !void {
        const plain = try stripAnsiAlloc(self.alloc, text);
        defer if (plain.ptr != text.ptr) mem_utils.free(self.alloc, plain);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&out);
        try acp_types.writeAgentMessageChunk(&out.writer, message_id, plain);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendModelRecoveryStatus(
        self: *AcpContext,
        status: types.RouteRecoveryStatus,
    ) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&out);
        try acp_types.writeModelRecoveryInfoUpdate(
            &out.writer,
            self.state.locale,
            status,
            self.root != null or self.activeSession().?.writable != null,
        );
        try self.sendUpdate(out.writer.buffered());
    }

    fn clearModelRecoveryStatus(self: *AcpContext) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&out);
        try acp_types.writeModelRecoveryInfoUpdate(&out.writer, self.state.locale, null, false);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendToolCallPending(self: *AcpContext, arena: Allocator, call: ToolCall) ![]const u8 {
        if (self.published_tool_calls.getKey(call.id)) |published| return published;
        const registry = self.toolRegistry();
        const title = try tool_call_presentation.describeToolTitle(registry, arena, self.state.locale, call);
        const name = tool_call_presentation.acpToolName(call.name);
        const kind = tool_call_presentation.mapToolKind(name);
        const masked_arguments = try agent_execution_memory.redactToolArgumentsJson(
            arena,
            call.name,
            call.arguments_json,
        );
        defer mem_utils.free(arena, masked_arguments);
        var parsed_arguments: ?std.json.Parsed(std.json.Value) = std.json.parseFromSlice(
            std.json.Value,
            arena,
            masked_arguments,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        defer if (parsed_arguments) |*parsed| parsed.deinit();
        const raw_input = if (parsed_arguments) |*parsed| parsed.value else null;

        try self.published_tool_calls.ensureUnusedCapacity(self.alloc, 1);
        const owned_id = try mem_utils.dupe(self.alloc, call.id);
        errdefer mem_utils.free(self.alloc, owned_id);
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&out);
        try acp_types.writeToolCall(&out.writer, owned_id, name, title, kind, .pending, raw_input);
        try self.sendUpdate(out.writer.buffered());
        self.published_tool_calls.putAssumeCapacity(
            owned_id,
            if (tool_presentation.isProviderSearchAlias(call.name)) .pending else .not_applicable,
        );
        return owned_id;
    }

    fn sendProviderTerminal(
        self: *AcpContext,
        tool_call_id: []const u8,
        outcome: types.ToolOutcome,
        result: ?[]const u8,
    ) !void {
        const publication = self.published_tool_calls.getPtr(tool_call_id) orelse return;
        if (publication.* != .pending) return;
        const status = providerTerminalStatus(outcome.kind) orelse return;

        const detail = if (self.state.cfg.minimal_kernel) result else null;
        switch (status) {
            .completed => try self.sendToolCallCompletedWithCommandResult(tool_call_id, detail orelse i18n.acp.text(self.state.locale, .web_search_completed), null),
            .failed => try self.sendToolCallErrorWithCommandResult(tool_call_id, detail orelse i18n.acp.text(self.state.locale, .web_search_failed), null),
            .pending, .in_progress => unreachable,
        }
        const updated = self.published_tool_calls.getPtr(tool_call_id) orelse
            return error.ToolCallPublicationStateLost;
        updated.* = .published;
    }

    fn sendToolCallProgressText(self: *AcpContext, tool_call_id: []const u8, text: ?[]const u8) !void {
        const plain = if (text) |value| try stripAnsiAlloc(self.alloc, value) else null;
        defer if (plain) |value| if (text) |original| {
            if (value.ptr != original.ptr) mem_utils.free(self.alloc, value);
        };
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&out);
        try acp_types.writeToolCallUpdate(&out.writer, tool_call_id, .in_progress, plain);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendWebSearchProgress(self: *AcpContext, tool_call_id: []const u8, progress: types.WebSearchProgress) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&out);
        try writeWebSearchProgressUpdate(self.alloc, self.state.locale, &out.writer, tool_call_id, progress);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendWebFetchProgress(self: *AcpContext, tool_call_id: []const u8, progress: types.WebFetchProgress) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&out);
        try writeWebFetchProgressUpdate(self.alloc, self.state.locale, &out.writer, tool_call_id, progress);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendToolCallCompletedWithCommandResult(self: *AcpContext, tool_call_id: []const u8, result_text: ?[]const u8, command_result_json: ?[]const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&out);
        try acp_types.writeToolCallUpdateWithCommandResult(&out.writer, tool_call_id, .completed, result_text, command_result_json);
        try self.sendUpdate(out.writer.buffered());
    }

    fn sendToolCallError(self: *AcpContext, tool_call_id: []const u8, err_text: []const u8) !void {
        try self.sendToolCallErrorWithCommandResult(tool_call_id, err_text, null);
    }

    fn sendToolCallErrorWithCommandResult(self: *AcpContext, tool_call_id: []const u8, err_text: []const u8, command_result_json: ?[]const u8) !void {
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer mem_utils.deinitWriter(&out);
        try acp_types.writeToolCallUpdateWithCommandResult(&out.writer, tool_call_id, .failed, err_text, command_result_json);
        try self.sendUpdate(out.writer.buffered());
    }

    fn toolContext(self: *AcpContext) tool_runtime.Context {
        const session = self.activeSession() orelse unreachable;
        const provider_capabilities = self.state.cfg.provider_set.select(session.provider).capabilities;
        const web_search_backend = self.search_runtime.configureFromSet(self.state.cfg.provider_set, &session.session_rt.usage, self.state.alloc);
        var tc: tool_runtime.Context = .{
            .locale = self.state.locale,
            .workspace_root = self.state.workspace_root,
            .access_scope = self.state.workspace_access.scope(self.state.workspace_root),
            .ignored_list_entries = self.state.cfg.ignored_list_entries,
            .max_list_entries = self.state.cfg.max_list_entries,
            .max_read_file_bytes = self.state.cfg.max_read_file_bytes,
            .max_read_file_lines = self.state.cfg.max_read_file_lines,
            .max_read_file_line_len = self.state.cfg.max_read_file_line_len,
            .max_command_output_bytes = self.state.cfg.max_command_output_bytes,
            .max_tool_result_bytes = session.max_tool_result_bytes,
            .api_key = session.api_key,
            .agent_stream_provider = self.state.cfg.provider_set.select(session.provider).agent_stream_or_unavailable(),
            .credential_source = session.credential_source,
            .account_id = session.account_id,
            .provider = session.provider,
            .provider_capabilities = provider_capabilities,
            .model = session.model,
            .tool_call_mode = self.state.tool_call_mode,
            .computer_native_tools = self.state.computer_native_tools,
            .computer_override = availableModelCapabilities(@ptrCast(self), session.model).computer_override,
            .gateway_retry_count = self.state.cfg.gateway_retry_count,
            .gateway_chat_url = self.state.cfg.gateway_chat_url,
            .provider_set = self.state.cfg.provider_set,
            .gateway_models_path = self.state.cfg.gateway_models_path,
            .agent_step_limit = session.agent_step_limit,
            .fast_mode = session.fast_mode,
            .effort = session.effort,
            .permission_mode = self.captured_permission_mode orelse session.permission_mode,
            .permission_grants = session.session_grants,
            .permission_rules = session.permission_rules,
            .committed_files = self.committed,
            .read_action_authority = .{
                .context = @ptrCast(self),
                .resolve_fn = resolveReadActionPolicy,
                .grant_fn = retainAcpGrant,
            },
            .tool_registry = self.toolRegistry(),
            .host_tool_provider = hostToolProvider(self.state),
            .permission_reviewer_provider = self.state.cfg.provider_set.select(session.provider).permission_reviewer,
            .review_model = &self.state.review_model,
            .subagent_host = self.state.dispatch_subagent_host,
            .subagent_caller_id = session.session_id,
            .worker = if (self.root) |root| &root.owner.worker else &self.state.worker,
            .parent_wait_steering = if (self.root) |root| .{
                .context = @ptrCast(root),
                .has_pending_fn = hasPendingRootWaitSteering,
            } else null,
            .permission_prompter = if (self.state.initialized or self.interactionBroker() != null) .{
                .context = @ptrCast(self),
                .request_fn = requestAcpPermission,
                .retain_grant_fn = retainAcpGrant,
            } else null,
            .interaction_broker = self.interactionBroker(),
            .interaction_origin = .{ .kind = if (self.backgrounded()) .background else .root },
            .cancel_flag = &session.cancel_flag,
            .root_turn_id = if (self.root) |root| root.owner.id else self.active_turn_id,
            .progress_graph = if (self.root) |root| &root.owner.progress_graph else null,
            .session = &session.session_rt,
            .session_allocator = self.alloc,
            .skills_dir = self.state.skills.dir,
            .context_limits = self.state.context_limits,
            .context_enabled = self.state.context_enabled,
            .context_registry = self.state.cfg.context_registry,
            .output_chunk_ctx = @ptrCast(self),
            .on_output_chunk = onCommandOutputChunk,
            .workspace_executor = if (self.state.cfg.workspace_host) |workspace| workspace.executor else null,
            .host_sandbox_default = if (self.state.cfg.workspace_host) |workspace| switch (workspace.info.permission) {
                .allow_sandboxed => .allow_sandboxed,
                .prompt => .prompt,
            } else .none,
            .mcp_progress_ctx = @ptrCast(self),
            .on_mcp_progress = onMcpProgress,
            .session_child_capability = self.childCapability(),
            .terminal_client = &self.state.terminal_client,
            .computer_runtime = if (self.state.computer_use and
                (if (session.writable) |writable| writable.external_prompt_origin != .persistent_child else true))
                session.computer_runtime
            else
                null,
            .managed_executions = self.state.managedExecutions(),
            .ephemeral_command_replay = self.state.managedExecutions().replayStore(),
            .web_fetch_runtime = &self.state.web_fetch_runtime,
            .web_fetch_artifact_store = if (self.root) |root| root.runtime.binding.?.session.webFetchArtifactStore() else session.session_rt.webFetchArtifactStore(),
            .web_fetch_artifact_error = if (self.root) |root| root.runtime.binding.?.session.webFetchArtifactError() else session.session_rt.webFetchArtifactError(),
            .web_search_runtime_ready = web_search_backend != null,
            .web_search_backend = web_search_backend,
            .model_capability_resolver = .{
                .ctx = @ptrCast(self),
                .resolve_fn = resolveModelCapabilities,
            },
            .model_override_resolver = .{
                .context = @ptrCast(self),
                .resolve_fn = resolveModelOverride,
            },
            .interactive = false,
            .lifecycle_view = self.state.lifecycle_view,
            .lifecycle_scope = .{
                .kind = .acp,
                .workspace_root = session.workspace_root,
                .session_id = session.session_id,
            },
        };
        if (comptime !host_target.is_wasm) {
            if (session.mcp != null) {
                tc.mcp_ctx = @ptrCast(self);
                tc.mcp_has_tool = mcpHasTool;
                tc.mcp_validate_tool = mcpValidateTool;
                tc.mcp_call_tool = mcpCallTool;
                tc.mcp_search_tools = mcpSearchTools;
                tc.mcp_tool_schema = mcpToolSchemaJson;
                tc.mcp_snapshot_tool = mcpSnapshotTool;
                tc.mcp_call_feature = mcpCallFeature;
            }
            if (self.root_features != null) {
                if (self.state.command_host) |host| tc.visual_host = host.visualHostBridge();
            }
        }
        return tc;
    }

    fn hasPendingRootWaitSteering(raw: *anyopaque) bool {
        const root: *background.Root = @ptrCast(@alignCast(raw));
        root.steering_boundary_mutex.lockUncancelable(io_mod.getIo());
        defer root.steering_boundary_mutex.unlock(io_mod.getIo());
        if (root.state.cancel_flag.load(.acquire) or root.richSteeringDeferred()) return false;
        return root.state.steering.headSequence() != null or root.hasRichSteering(false);
    }

    fn resolveReadActionPolicy(raw_ctx: *anyopaque, arena: Allocator) anyerror!tool_runtime.ReadActionPolicy {
        const self: *AcpContext = @ptrCast(@alignCast(raw_ctx));
        self.state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer self.state.subagent_authority_mutex.unlock(io_mod.getIo());
        const session = if (self.state.active_session) |*active| active else return error.ReadActionAuthorityUnavailable;
        if (!std.mem.eql(u8, session.session_id, self.session_id)) return error.ReadActionAuthorityUnavailable;
        const grants = try types.dupePermissionGrantSlice(arena, session.session_grants);
        errdefer types.freePermissionGrantSlice(arena, grants);
        var rules = try types.dupePermissionRuleSet(arena, session.permission_rules);
        errdefer rules.deinit(arena);
        return .{
            .mode = session.permission_mode,
            .grants = grants,
            .rules = rules,
            .state = try session.session_rt.snapshotPermissionState(arena),
        };
    }

    fn clientCapabilities(self: *const AcpContext) server.ClientCapabilities {
        return self.client_capabilities orelse server.ClientCapabilities.fromRuntime(self.state);
    }

    fn elicitationCapabilities(self: *const AcpContext) mcp_elicitation.Capabilities {
        return if (self.interactionBroker() != null)
            .{ .form = true, .url = true }
        else
            self.clientCapabilities().elicitation;
    }

    fn modelVisibleProjectContext(self: *const AcpContext) []const u8 {
        if (!self.state.context_enabled) return "";
        return (self.project_context_override orelse &self.state.context_snapshot).modelVisibleBytes();
    }

    fn toolRegistry(self: *const AcpContext) tool_dispatch.Registry {
        return tool_call_presentation.activeToolSet(self.state, self.clientCapabilities().orchestration).registry;
    }
};

/// Root-only model tools backed by the session's command services. Like main,
/// only native interactive hosts advertise them: plain ACP, wasm and restricted
/// kernels have no service-owned interaction surface.
const RootFeatures = struct {
    fn capture(state: *const server.ServerState, session: *const session_host.State) ?RootFeatures {
        if (comptime host_target.is_wasm) return null;
        if (state.command_host == null or state.cfg.minimal_kernel or !state.cfg.interactive_admission) return null;
        if (session.writable) |writable| if (writable.external_prompt_origin == .persistent_child) return null;
        return .{};
    }
};

/// One root projection for admitted turns, manual compaction and feature
/// captures, so each freezes the same advertised tool prefix.
fn rootProjectionOptions(
    ctx: *AcpContext,
    session: *session_host.State,
    permission_mode: PermissionMode,
    orchestration: bool,
    computer_enabled: bool,
    features: ?RootFeatures,
) tool_projection_mod.Options {
    const state = ctx.state;
    var skill_catalog = state.skills.acquireCatalog();
    defer skill_catalog.deinit();
    return .{
        .permission_mode = permission_mode,
        .tool_call_mode = state.tool_call_mode,
        .orchestration = orchestration,
        .permission_rules = session.permission_rules,
        .subagent_available = state.dispatch_subagent_host != null,
        .interactive_ui = true,
        .skills_available = skill_catalog.items.len > 0,
        .mcp_available = if (session.mcp) |mcp| mcp.hasConfiguredServers() else false,
        .web_search_available = state.cfg.provider_set.searchRoute() != null,
        .gateway_available = false,
        .session_search = state.session_search,
        .architecture = state.architecture,
        .shinu = state.shinu,
        .retained_tool_results_available = false,
        .plan_available = features != null,
        .review_available = features != null,
        .computer_use = computer_enabled,
        .computer_virtual_desktop = state.computer_virtual_desktop,
        .native_computer = computer_enabled and state.tool_call_mode == .native and
            model_capabilities.resolveComputer(state.cfg.provider_set.select(session.provider).capabilities.protocol, session.model, availableModelCapabilities(@ptrCast(ctx), session.model).computer_override, state.computer_native_tools) != .none,
    };
}
fn hostToolProvider(state: *server.ServerState) ?tool_dispatch.HostToolProvider {
    if (state.host_tools.tools.len == 0) return null;
    if (comptime host_target.is_wasm) return js_host_tools.provider();
    return .{
        .context = @ptrCast(state),
        .call_fn = callHostTool,
    };
}

fn callHostTool(
    raw_state: *anyopaque,
    alloc: Allocator,
    name: []const u8,
    arguments_json: []const u8,
    max_result_bytes: usize,
    cancel_flag: ?*std.atomic.Value(bool),
) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
    const state: *server.ServerState = @ptrCast(@alignCast(raw_state));
    if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
    const outbound_id = (server.beginOutboundRequest(state, .host_tool, null) catch
        return .{ .failure = try mem_utils.dupe(alloc, "Host tool request failed") }) orelse
        return .{ .failure = try mem_utils.dupe(alloc, "Host tool request limit reached") };
    var awaiting = true;
    errdefer if (awaiting) {
        server.cancelOutboundRequest(state, outbound_id);
        if (server.awaitOutboundResponse(state, outbound_id, .host_tool)) |owned| {
            var abandoned = owned;
            abandoned.deinit(state.alloc);
        }
    };

    var params: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&params);
    params.writer.writeAll("{\"sessionId\":") catch return error.OutOfMemory;
    std.json.Stringify.value(
        if (state.active_session) |*session| session.session_id else "",
        .{},
        &params.writer,
    ) catch return error.OutOfMemory;
    params.writer.writeAll(",\"name\":") catch return error.OutOfMemory;
    std.json.Stringify.value(name, .{}, &params.writer) catch return error.OutOfMemory;
    params.writer.writeAll(",\"input\":") catch return error.OutOfMemory;
    params.writer.writeAll(arguments_json) catch return error.OutOfMemory;
    params.writer.writeByte('}') catch return error.OutOfMemory;
    state.writer.writeRequest(
        alloc,
        .{ .integer = @intCast(outbound_id) },
        "libreirin/tool_call",
        params.written(),
    ) catch |err| {
        telemetry.log(.warn, "acp", .{}, "host tool request publication failed err={s}", .{@errorName(err)});
        return .{ .failure = try mem_utils.dupe(alloc, "Host tool request failed") };
    };

    var response = server.awaitOutboundResponse(state, outbound_id, .host_tool) orelse
        return .{ .failure = try mem_utils.dupe(alloc, "Host tool request failed") };
    awaiting = false;
    defer response.deinit(state.alloc);
    if (cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
    if (response.cancelled) {
        if (cancel_flag) |flag| flag.store(true, .seq_cst);
        return error.Cancelled;
    }
    if (response.error_json != null) {
        return .{ .failure = try mem_utils.dupe(alloc, "Host tool failed") };
    }
    const raw = response.result_json orelse
        return .{ .failure = try mem_utils.dupe(alloc, "Host tool returned no result") };
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch
        return .{ .failure = try mem_utils.dupe(alloc, "Host tool returned an invalid result") };
    defer parsed.deinit();
    if (parsed.value != .object) {
        return .{ .failure = try mem_utils.dupe(alloc, "Host tool returned an invalid result") };
    }
    const content = parsed.value.object.get("content") orelse
        return .{ .failure = try mem_utils.dupe(alloc, "Host tool returned an invalid result") };
    if (content == .string) {
        if (parsed.value.object.get("contentType")) |kind| {
            if (kind == .string and std.mem.eql(u8, kind.string, "rich")) {
                const failed = if (parsed.value.object.get("isError")) |value| value == .bool and value.bool else false;
                return @import("../../tooling/tool_content.zig").parseRichResult(alloc, content.string, @min(state.max_tool_result_bytes, max_result_bytes), failed);
            }
        }
    }
    if (content != .string or content.string.len > @min(state.max_tool_result_bytes, max_result_bytes)) {
        return .{ .failure = try mem_utils.dupe(alloc, "Host tool result exceeded the configured limit") };
    }
    const owned = try mem_utils.dupe(alloc, content.string);
    const is_error = if (parsed.value.object.get("isError")) |value|
        value == .bool and value.bool
    else
        false;
    return if (is_error) .{ .failure = owned } else .{ .success = owned };
}

const AcpElicitationResponderContext = struct {
    const AcceptedLegacyUrl = struct {
        acp_id: []u8,

        fn deinit(self: *AcceptedLegacyUrl, alloc: Allocator) void {
            mem_utils.free(alloc, self.acp_id);
            self.* = undefined;
        }
    };

    acp: *AcpContext,
    tool_call_id: []const u8,
    operation_cancel_flag: ?*const std.atomic.Value(bool),
    accepted_url_ids: std.ArrayListUnmanaged([]u8) = .empty,
    accepted_legacy_urls: std.ArrayListUnmanaged(AcceptedLegacyUrl) = .empty,

    fn deinit(self: *AcpElicitationResponderContext) void {
        for (self.accepted_url_ids.items) |id| self.acp.state.alloc.free(id);
        self.accepted_url_ids.deinit(self.acp.state.alloc);
        for (self.accepted_legacy_urls.items) |*accepted| {
            server.removeLegacyUrl(self.acp.state, accepted.acp_id);
            accepted.deinit(self.acp.state.alloc);
        }
        self.accepted_legacy_urls.deinit(self.acp.state.alloc);
        self.* = undefined;
    }

    fn responder(self: *AcpElicitationResponderContext) ?tool_mcp_runtime.InputResponder {
        const capabilities = self.acp.elicitationCapabilities();
        if (!capabilities.any()) return null;
        return .{
            .context = @ptrCast(self),
            .locale = self.acp.state.locale,
            .capabilities = capabilities,
            .callback = respondToAcpMcpInput,
            .continuation_terminal = finishAcpUrlElicitations,
        };
    }
};

const Osc8Link = struct {
    uri: []const u8,
    end: usize,
};

/// Parses an OSC-8 hyperlink sequence (`ESC ]8;params;uri ST`) starting at
/// `index`. An empty uri marks the end of a hyperlink span.
fn parseOsc8Link(text: []const u8, index: usize) ?Osc8Link {
    if (!std.mem.startsWith(u8, text[index..], "\x1b]8;")) return null;
    const end = display_width.ansiSequenceEnd(text, index);
    var body_end = end;
    if (body_end > index and text[body_end - 1] == 0x07) {
        body_end -= 1;
    } else if (body_end >= index + 2 and text[body_end - 2] == 0x1b and text[body_end - 1] == '\\') {
        body_end -= 2;
    }
    const body_start = index + "\x1b]8;".len;
    if (body_end < body_start) return null;
    const body = text[body_start..body_end];
    const separator = std.mem.findScalar(u8, body, ';') orelse return null;
    return .{ .uri = body[separator + 1 ..], .end = end };
}

/// Removes ANSI escape sequences so ACP clients receive Markdown-compatible
/// text. OSC-8 hyperlinks become Markdown links so their targets survive the
/// conversion. Returns the original slice when no escape byte is present;
/// callers free the result only when it differs from the input.
fn stripAnsiAlloc(alloc: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, text, 0x1b) == null) return text;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var open_link_uri: ?[]const u8 = null;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == 0x1b) {
            if (parseOsc8Link(text, index)) |link| {
                if (link.uri.len > 0) {
                    if (open_link_uri == null) {
                        try out.append(alloc, '[');
                        open_link_uri = link.uri;
                    }
                } else if (open_link_uri) |uri| {
                    try appendMarkdownLinkClose(alloc, &out, uri);
                    open_link_uri = null;
                }
                index = link.end;
            } else {
                index = display_width.ansiSequenceEnd(text, index);
            }
        } else {
            try out.append(alloc, text[index]);
            index += 1;
        }
    }
    // A link left open by a chunk boundary still closes with its target so
    // the emitted Markdown stays balanced.
    if (open_link_uri) |uri| try appendMarkdownLinkClose(alloc, &out, uri);
    return try out.toOwnedSlice(alloc);
}

fn appendMarkdownLinkClose(alloc: Allocator, out: *std.ArrayList(u8), uri: []const u8) !void {
    try out.appendSlice(alloc, "](");
    try out.appendSlice(alloc, uri);
    try out.append(alloc, ')');
}

/// Runs a prompt turn under the mode and permission policy captured at
/// dispatch. Mid-turn session/set_mode changes only affect later prompts.
pub fn handlePrompt(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    captured_mode: []const u8,
    captured_permission_mode: PermissionMode,
    max_steps: ?usize,
    capture: ?*turn_capture.TurnCapture,
    committed: ?*committed_files.Ledger,
) !TerminalOutcome {
    return handlePromptForRoot(state, alloc, msg, captured_mode, captured_permission_mode, max_steps, capture, committed, null, server.ClientCapabilities.fromRuntime(state), null);
}

pub fn handlePromptForRoot(
    state: *server.ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    captured_mode: []const u8,
    captured_permission_mode: PermissionMode,
    max_steps: ?usize,
    capture: ?*turn_capture.TurnCapture,
    committed: ?*committed_files.Ledger,
    root: ?*background.Root,
    client_capabilities: server.ClientCapabilities,
    prepared_input: ?*?ParsedPromptInput,
) !TerminalOutcome {
    const session = if (root) |value| &value.state else if (state.active_session) |*active| active else return .{
        .rpc_error = no_active_session_rpc_error,
    };
    const hosted_active: ?*server.ActivePrompt = if (root) |value| if (value.context) |raw| @ptrCast(@alignCast(raw)) else null else null;
    const staged_workspace = hosted_active != null and hosted_active.?.workspace_prepared;
    if (staged_workspace) if (hosted_active.?.workspace_capture_failure) |err| {
        hosted_active.?.workspace_capture_failure = null;
        @import("workspace_capture.zig").reportFailure(state, "before_prompt", err);
    };
    try AcpContext.requireWritable(session, root);
    try state.ensureManagedExecutions();
    if (root == null and !try server.selectCredentialForProvider(state, session.provider)) {
        return .{ .rpc_error = .{
            .code = ErrorCode.invalid_request,
            .message = credentials.missing_credential_message,
        } };
    }

    const params = msg.params_raw orelse return .{
        .rpc_error = .{
            .code = ErrorCode.invalid_params,
            .message = "Missing params",
        },
    };

    const staged_image_catalog = if (hosted_active) |active| active.prepared_image_catalog else null;
    const prior_image_catalog = staged_image_catalog orelse catalog: {
        var images = try session.session_rt.snapshotImageCatalog(alloc, &.{});
        errdefer types.freeImageAttachmentSlice(alloc, images);
        const prior_checkpoint = if (root) |value| value.checkpoint else if (session.writable) |writable| writable.state.recovery_checkpoint else null;
        if (prior_checkpoint) |checkpoint| {
            const merged = try session_runtime.merge_image_catalog_history_turn(alloc, images, checkpoint.interruptedTurn());
            types.freeImageAttachmentSlice(alloc, images);
            images = merged;
        }
        break :catalog images;
    };
    if (hosted_active) |active| active.prepared_image_catalog = null;
    defer types.freeImageAttachmentSlice(alloc, prior_image_catalog);
    const prepared = if (prepared_input) |slot| slot.* else null;
    const storage_session = if (root != null) (if (state.active_session) |*active| active else session) else session;
    var prompt_input = prepared orelse (capturePromptInput(alloc, storage_session, params, (try image_attachments.calculate_next_image_id(prior_image_catalog)).next_id) catch |err| return promptInputFailure(err));
    if (prepared_input) |slot| slot.* = null;
    defer prompt_input.deinit(alloc);
    var execution_started = false;
    defer if (!execution_started and !prompt_input.continue_recovery) {
        if (root) |value| if (!value.owner.history_committed) {
            // Admission publishes the initial checkpoint before releasing the
            // worker. Preflight rejection must durably remove that ownership
            // before deleting its images; uncertain persistence keeps them.
            if (value.stopReason() == .connection_lost) {
                prompt_input.retainImageSnapshots();
            } else if (value.checkpoint) |checkpoint| if (checkpoint.consumed_provider_attempts == 0) {
                if (value.clearRecoveryCheckpoint()) |_| {
                    prompt_input.retain_image_snapshots = false;
                } else |err| {
                    prompt_input.retainImageSnapshots();
                    telemetry.log(.err, "session", value.telemetry_context, "rejected prompt checkpoint cleanup failed err={s}", .{@errorName(err)});
                }
            };
        };
    };
    const prompt_text = prompt_input.text;

    if (prompt_input.continue_recovery and prompt_text.len != 0) {
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "Recovery continuation cannot include a new prompt",
            },
        };
    }
    if (!prompt_input.continue_recovery and prompt_text.len == 0) {
        return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "Empty prompt",
            },
        };
    }
    // ACP has no masked input, so `/login` never reaches the model; the user
    // is pointed at the terminal instead.
    if (!prompt_input.continue_recovery and std.mem.eql(u8, std.mem.trim(u8, prompt_text, " \t\r\n"), "/login")) {
        var notice_ctx = AcpContext{ .alloc = alloc, .state = state, .session_override = session, .root = root, .session_id = session.session_id, .captured_mode = captured_mode, .captured_permission_mode = captured_permission_mode };
        try notice_ctx.sendAgentText(notice_ctx.operationalMessageId(), i18n.acp.text(state.locale, .login_in_terminal));
        return .{ .stop_reason = .end_turn };
    }

    var gathered_context: context_contract.GatheredContextSnapshot = .{};
    defer gathered_context.deinit(alloc);
    const current_context = if (root != null) context: {
        const staged_context = if (hosted_active) |active| active.prepared_context else null;
        if (staged_context) |snapshot| {
            gathered_context = snapshot;
            hosted_active.?.prepared_context = null;
        } else if (state.context_enabled) gathered_context = try state.cfg.context_registry.gatherDefaultSnapshot(alloc, .{
            .workspace_root = session.workspace_root,
            .access_scope = state.workspace_access.scope(session.workspace_root),
            .targets = prompt_input.targets,
            .omissions = prompt_input.omissions,
            .omission_summary = prompt_input.omission_summary,
            .context_limits = state.context_limits,
        });
        break :context &gathered_context;
    } else context: {
        try refreshProjectContext(state, alloc, prompt_input.targets, prompt_input.omissions, prompt_input.omission_summary);
        break :context &state.context_snapshot;
    };

    session.pending_prompt_id = msg.id;
    defer session.pending_prompt_id = null;

    var ctx = AcpContext{
        .alloc = alloc,
        .state = state,
        .session_override = session,
        .root = root,
        .project_context_override = current_context,
        .session_id = session.session_id,
        .captured_mode = captured_mode,
        .captured_permission_mode = captured_permission_mode,
        .client_capabilities = client_capabilities,
        .current_prompt_input = &prompt_input,
        .turn_capture = capture,
        .committed = if (root) |value| &value.committed_files else committed,
        .root_features = RootFeatures.capture(state, session),
    };
    defer ctx.deinitPublishedToolCalls();
    defer if (comptime !host_target.is_wasm) state.managedExecutions().rebind_output_context(&ctx, if (root) |value| if (value.context) |context| .{ .ctx = context, .on_output_chunk = onHostedCommandOutputChunk } else null else null);

    var recovery_checkpoint: ?session_codec.RecoveryCheckpoint = null;
    defer if (recovery_checkpoint) |*checkpoint| checkpoint.deinit(alloc);
    if (prompt_input.continue_recovery) {
        const checkpoint = if (root) |value| value.checkpoint else if (session.writable) |writable| writable.state.recovery_checkpoint else return .{
            .rpc_error = .{ .code = ErrorCode.invalid_params, .message = "This session does not support durable recovery" },
        };
        const paused = checkpoint orelse return .{
            .rpc_error = .{
                .code = ErrorCode.invalid_params,
                .message = "No paused model response to continue",
            },
        };
        recovery_checkpoint = try paused.dupe(alloc);
    } else if (session.writable) |*writable| {
        if (writable.conversation_writer.turn_open) {
            const checkpoint = writable.state.recovery_checkpoint orelse
                return error.InvalidRecoveryCheckpoint;
            try persistAcpHistoryTurn(alloc, session, checkpoint.interruptedTurn(), null);
        }
    }

    var local_workspace_capture: @import("workspace_capture.zig").Turn = .{};
    const capture_turn = if (root) |value| &value.workspace_capture else &local_workspace_capture;
    defer if (root == null) local_workspace_capture.deinit(state.alloc);
    if (comptime !host_target.is_wasm) {
        if (!staged_workspace) @import("workspace_capture.zig").before(state, session, capture_turn, if (root) |value| value.file_snapshots else state.file_snapshots, recovery_checkpoint != null) catch |err| {
            @import("workspace_capture.zig").reportFailure(state, "before_prompt", err);
        };
    }
    var workspace_writer: ?@import("../../workspace/workspace_coordination.zig").Lease = if (comptime host_target.is_wasm)
        null
    else if (staged_workspace)
        null
    else
        try @import("workspace_capture.zig").acquireWriter(state, session);
    defer if (comptime !host_target.is_wasm) {
        if (!staged_workspace) {
            if (workspace_writer) |*lease| lease.release();
            @import("workspace_capture.zig").after(state, session, capture_turn, root);
        }
    };
    ctx.workspace_capture = capture_turn;

    const computer_enabled = if (root != null) state.computer_use and session.computer_runtime != null else try server.configureComputerRuntime(state);
    var tool_projection = try state.cfg.mode_registry.buildModelToolProjection(alloc, tool_call_presentation.activeToolSet(state, client_capabilities.orchestration), captured_mode, rootProjectionOptions(&ctx, session, captured_permission_mode, client_capabilities.orchestration, computer_enabled, ctx.root_features));
    defer tool_projection.deinit(alloc);

    const owned_prompt = try alloc.dupe(
        u8,
        if (recovery_checkpoint) |checkpoint| checkpoint.user.text else prompt_text,
    );
    defer mem_utils.free(alloc, owned_prompt);
    ctx.root_request = owned_prompt;

    var skill_catalog = state.skills.acquireCatalog();
    defer skill_catalog.deinit();
    const host_instructions = try mem_utils.dupe(alloc, state.host_instructions);
    defer mem_utils.free(alloc, host_instructions);

    session.session_rt.setConversationLanguageFromUserMessage(owned_prompt);
    const context_history = try session.session_rt.snapshotHistory(alloc);
    defer types.freeHistoryTurnSlice(alloc, context_history);
    var context_snapshot = try current_context.dupe(alloc);
    defer context_snapshot.deinit(alloc);
    const root_user_intent_context = try auto_classifier_context.buildCanonicalRootUserContext(
        alloc,
        owned_prompt,
        session.session_rt.agent.history.items,
        if (recovery_checkpoint) |checkpoint| checkpoint.user.host_continuation else if (root) |value| value.owner.host_continuation else false,
    );
    defer mem_utils.free(alloc, root_user_intent_context);

    const current_images = if (recovery_checkpoint) |checkpoint| checkpoint.user.images else prompt_input.images;
    const prompt_correction = if (recovery_checkpoint) |checkpoint| checkpoint.user.correction else if (root) |value| value.correction else null;
    var selection_arena = std.heap.ArenaAllocator.init(alloc);
    defer selection_arena.deinit();
    const selection_alloc = selection_arena.allocator();
    const selection: @import("../skill_selection.zig").Selection = if (root) |value|
        value.skill_selection
    else if (recovery_checkpoint != null and recovery_checkpoint.?.skill_selection_captured)
        .{ .names = recovery_checkpoint.?.user.skills, .bindings = recovery_checkpoint.?.skill_bindings, .ambiguities = recovery_checkpoint.?.skill_ambiguities }
    else
        try @import("../skill_selection.zig").capture(selection_alloc, skill_catalog.items, if (recovery_checkpoint) |checkpoint| checkpoint.user.text else prompt_text, &.{}, null);
    const explicit_bindings = try selection_alloc.alloc(skill_invocation.ExplicitBinding, selection.bindings.len);
    for (explicit_bindings, selection.bindings) |*binding, captured| binding.* = .{ .name = captured.name, .path = captured.path };
    const authorized_image_catalog = if (recovery_checkpoint != null or staged_image_catalog != null)
        prior_image_catalog
    else
        try session.session_rt.snapshotImageCatalog(alloc, current_images);
    defer if (recovery_checkpoint == null and staged_image_catalog == null) types.freeImageAttachmentSlice(alloc, authorized_image_catalog);

    // Root checkpoint writes replace their source, so the executing job must
    // retain its presentation identity independently for the whole turn.
    const presentation_id = if (recovery_checkpoint) |checkpoint| checkpoint.user.presentation_id else if (root) |value| if (value.checkpoint) |checkpoint| checkpoint.user.presentation_id else null else null;
    ctx.active_turn_id = if (root) |value| value.owner.id else if (recovery_checkpoint) |checkpoint| checkpoint.turn_id else state.host_turn_id orelse telemetry.nextTurnId();
    const job: worker_runtime.QueuedPrompt = .{
        .turn_id = ctx.active_turn_id,
        .root_turn_id = if (root) |value| value.owner.id else null,
        .delivery = if (root != null and root.?.continuation) .continuation else .ordinary,
        .prompt = @constCast(owned_prompt),
        .host_continuation = if (recovery_checkpoint) |checkpoint| checkpoint.user.host_continuation else if (root) |value| value.owner.host_continuation else false,
        .correction = prompt_correction,
        .images = @constCast(current_images),
        .skills = selection.names,
        .skill_bindings = selection.bindings,
        .skill_ambiguities = selection.ambiguities,
        .skill_selection_captured = true,
        .presentation_id = if (presentation_id) |id| try selection_alloc.dupe(u8, id) else null,
        .authorized_image_catalog = authorized_image_catalog,
        .model = session.model,
        .api_key = @constCast(session.api_key),
        .credential_source = session.credential_source,
        .account_id = if (session.account_id) |account_id| @constCast(account_id) else null,
        .provider = session.provider,
        .permission_mode = captured_permission_mode,
        .history = context_history,
        .unversioned_history_count = session.session_rt.unversionedHistoryEnd(),
        .root_user_intent_context = root_user_intent_context,
        .grants = session.session_grants,
        .context_snapshot = context_snapshot,
        .recovery_checkpoint = recovery_checkpoint,
        .recovery_source_already_presented = recovery_checkpoint != null,
    };

    session.session_rt.usage.configureCheckpointSink(
        if (root != null or session.writable != null)
            .{
                .context = @ptrCast(&ctx),
                .allocator = alloc,
                .persist = persistUsageCheckpoint,
            }
        else
            null,
    );
    defer session.session_rt.usage.configureCheckpointSink(null);
    const deps = agentRuntimeDeps(&ctx);
    const current_prompt_is_root_authority = if (session.writable) |writable|
        writable.external_prompt_origin == .persistent_child and
            recovery_checkpoint == null
    else
        false;
    var agent_config = buildAgentConfig(state, session, .{
        .skill_catalog = .{ .skills = skill_catalog.items, .diagnostics = skill_catalog.diagnostics },
        .host_instructions = host_instructions,
        .advertised_tool_names = tool_projection.advertised_names,
        .advertised_functions = tool_projection.advertised_functions,
        .custom_tool_guidance = tool_projection.custom_guidance,
    }, current_prompt_is_root_authority);
    agent_config.orchestration = client_capabilities.orchestration;
    agent_config.skill_bindings = explicit_bindings;
    agent_config.skill_selection_captured = true;
    agent_config.skill_ambiguities = selection.ambiguities;
    if (max_steps) |limit| agent_config.agent_step_limit = limit;
    if (hosted_active) |active| {
        if (active.limits.deadline_ms) |deadline_ms| {
            const delta: i64 = std.math.cast(i64, deadline_ms) orelse std.math.maxInt(i64);
            agent_config.turn_deadline_ms = std.math.add(i64, active.received_ms, delta) catch std.math.maxInt(i64);
        }
    }
    agent_config.session_child_capability = ctx.childCapability();
    if (root) |value| {
        agent_config.telemetry_ctx = value.telemetry_context;
        agent_config.recovery_pause_flag = &value.owner.worker.worker_recovery_pause_requested;
    }
    // Like main's terminal worker: a required server that is still starting is
    // awaited, and one that failed blocks the turn before any model request.
    if (comptime !host_target.is_wasm) {
        if (root != null and state.cfg.interactive_admission) {
            if (try requiredMcpFailure(&ctx, &session.cancel_flag)) |failure| {
                defer failure.deinit(alloc);
                try ctx.emitOutput(.{ .semantic_notice = .{ .topic = "mcp", .tone = .warning, .body = failure } });
                return .{ .stop_reason = .refused };
            }
            if (session.cancel_flag.load(.acquire)) return .{ .stop_reason = .cancelled };
        }
    }
    const title_session = if (root != null) (if (state.active_session) |*active| active else session) else session;
    if (!ctx.backgrounded()) maybeStartAcpTitleTask(state, title_session, owned_prompt, recovery_checkpoint != null);
    defer completeAcpTitleTask(state, title_session, alloc);
    try ctx.beginSideServices(&job, agent_config.computer_use);
    defer ctx.finishSideServices();
    if (prompt_input.skill_display_spans.len > 0) {
        try ctx.emitOutput(.{ .begin_prompt_with_skill_bindings = .{
            .prompt = job.borrowedUserTurn(),
            .skill_display_spans = prompt_input.skill_display_spans,
        } });
    } else {
        try ctx.emitOutput(.{ .begin_prompt = job.borrowedUserTurn() });
    }
    if (root) |value| {
        var environment_scope = if (state.environment) |environment| environment.bind() else null;
        defer if (environment_scope) |*scope| scope.deinit();
        telemetry.event(.info, "worker", "worker_begin", value.telemetry_context, "prompt_bytes={d} remaining_queue={d} cancel_reset=true fast_mode={s} effort={s}", .{ job.prompt.len, value.owner.worker.queuedPromptCount(), if (value.state.fast_mode) "true" else "false", value.state.effort.label() });
    }
    for (current_context.notices) |notice| try pushContextNotice(@ptrCast(&ctx), notice);
    session_host.execute(&session.session_rt.agent, &deps, null, .{
        .view = state.lifecycle_view,
        .scope = .{
            .kind = server.hookScopeKind(state),
            .workspace_root = session.workspace_root,
            .session_id = session.session_id,
        },
        .outcome_allocator = alloc,
    }, agent_config, job) catch |err| {
        if (err == error.NonInteractivePermissionRequired) {
            ctx.stop_reason = .refused;
        } else {
            return promptExecutionFailure(err);
        }
    };
    execution_started = true;
    prompt_input.retainImageSnapshots();
    completeAcpTitleTask(state, title_session, alloc);
    if (!ctx.backgrounded()) {
        try sessions.sendActiveSessionInfoUpdate(state, alloc);
        try sessions.sendSessionUsageUpdate(state, alloc, session);
    }
    const history = session.session_rt.agent.history.items;
    const evidence_card = if (!session.cancel_flag.load(.seq_cst) and
        ctx.stop_reason != .refused and ctx.stop_reason != .cancelled and
        history.len > 0 and history[history.len - 1] == .assistant)
        try turn_evidence.latestRootCard(alloc, history[history.len - 1 ..], session.workspace_root)
    else
        null;
    defer if (evidence_card) |card| card.deinit(alloc);
    var evidence_update: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&evidence_update);
    try acp_types.writeEvidenceCardInfoUpdate(&evidence_update.writer, evidence_card);
    try ctx.sendUpdate(evidence_update.written());

    if (session.cancel_flag.load(.seq_cst)) {
        ctx.stop_reason = .cancelled;
    }

    return .{ .stop_reason = ctx.stop_reason };
}

/// Starts background title generation for a fresh persisted ACP session. The
/// task runs concurrently with the first prompt turn and is applied by
/// `completeAcpTitleTask` before the session info update goes out. The locally
/// derived title remains when generation is skipped or unavailable.
fn maybeStartAcpTitleTask(
    state: *server.ServerState,
    session: *session_host.State,
    prompt_text: []const u8,
    recovery: bool,
) void {
    if (comptime host_target.is_wasm) return;
    if (recovery) return;
    session.title_task_mutex.lockUncancelable(io_mod.getIo());
    defer session.title_task_mutex.unlock(io_mod.getIo());
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (session.title_task != null) return;
    if (session.session_rt.agent.history.items.len != 0) return;
    const writable = if (session.writable) |*value| value else return;
    const bundle = state.cfg.provider_set.select(session.provider);
    const title_model = bundle.title_model orelse return;
    const agent_stream = bundle.agent_stream orelse return;
    const excerpt = session_title_generation.promptExcerpt(prompt_text) orelse return;
    if (session.credential_source != .host_managed and session.api_key.len == 0) return;
    const task = session_title_generation.Task.create(.{
        .session_id = writable.active_id,
        .model = title_model,
        .prompt_excerpt = excerpt,
        .api_key = if (session.api_key.len > 0) session.api_key else null,
        .account_id = session.account_id,
        .credential_source = session.credential_source,
        .stream_provider = agent_stream,
    }) catch |err| {
        telemetry.event(.warn, "session", "title_generation", .{}, "result=unavailable reason=create err={s}", .{@errorName(err)});
        session.title_generation_last.recordSpawnFailure(writable.active_id, title_model, err);
        return;
    };
    task.spawn() catch |err| {
        telemetry.event(.warn, "session", "title_generation", .{}, "result=unavailable reason=spawn err={s}", .{@errorName(err)});
        session.title_generation_last.recordSpawnFailure(writable.active_id, title_model, err);
        task.destroy();
        return;
    };
    session.title_task = task;
}

/// Joins the bounded title task and installs the generated title unless the
/// session already carries a user-set title. No-op without a pending task.
fn completeAcpTitleTask(state: *server.ServerState, session: *session_host.State, alloc: Allocator) void {
    _ = state;
    session.title_task_mutex.lockUncancelable(io_mod.getIo());
    defer session.title_task_mutex.unlock(io_mod.getIo());
    const task = session.title_task orelse return;
    session.title_task = null;
    defer task.destroy();
    task.join();
    session.title_generation_last.recordFinished(task);
    const title = task.takeTitle() orelse return;
    defer mem_utils.free(std.heap.c_allocator, title);
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const writable = if (session.writable) |*value| value else {
        session.title_generation_last.recordDropped(.not_writable, "");
        return;
    };
    if (!std.mem.eql(u8, writable.active_id, task.session_id)) {
        telemetry.event(.info, "session", "title_generation_apply", .{}, "result=dropped reason=session_changed session={s}", .{task.session_id});
        session.title_generation_last.recordDropped(.session_changed, "");
        return;
    }
    const installed = session_title_generation.installGeneratedTitle(alloc, writable, session.session_rt.agent.history.items, title) catch |err| {
        telemetry.event(.err, "session", "title_generation_apply", .{}, "result=failed session={s} err={s}", .{ task.session_id, @errorName(err) });
        session.title_generation_last.recordDropped(.install_failed, @errorName(err));
        return;
    };
    if (installed) {
        telemetry.event(.info, "session", "title_generation_apply", .{}, "result=installed session={s}", .{task.session_id});
    } else session.title_generation_last.recordDropped(.user_title_present, "");
}

pub fn runSubagentChild(
    raw: ?*anyopaque,
    turn: *subagent_execution.TurnContext,
    message: subagent_domain.QueuedMessage,
    admission: subagent_domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) subagent_execution.ServiceError!subagent_execution.RunOutcome {
    const state: *server.ServerState = @ptrCast(@alignCast(raw.?));
    const subagent_host = state.dispatch_subagent_host orelse return error.ProviderFailed;
    const alloc = state.alloc;
    const child_snapshots = @import("../child_snapshot.zig");
    var observation: ?child_snapshots.Live = null;
    defer if (observation) |*value| value.deinit();
    if (state.command_host) |parent| {
        observation = child_snapshots.Live.init(alloc, parent, subagent_host, turn, admission) catch |err| {
            return if (err == error.OutOfMemory) error.OutOfMemory else error.ProviderFailed;
        };
        const value = &observation.?;
        subagent_host.registerChildObservation(.{ .child_id = turn.child_id.?, .context = value, .read_fn = child_snapshots.Live.snapshot, .read_blob_fn = child_snapshots.Live.imageBytes }) catch return error.ProviderFailed;
        turn.event_observer = .{ .context = value, .observe_fn = child_snapshots.Live.observe };
    }
    defer {
        turn.event_observer = null;
        if (observation) |*value| subagent_host.unregisterChildObservation(value);
    }
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    const active = if (state.active_session) |*session| session else {
        state.subagent_authority_mutex.unlock(io_mod.getIo());
        return error.ProviderFailed;
    };
    const session_id = active.session_id;
    const captured_mode = active.mode;
    state.subagent_authority_mutex.unlock(io_mod.getIo());
    var ctx = AcpContext{
        .alloc = alloc,
        .state = state,
        .session_id = session_id,
        .captured_mode = captured_mode,
        .captured_permission_mode = admission.permission_mode,
    };
    defer ctx.deinitPublishedToolCalls();
    var skill_catalog = state.skills.acquireCatalog();
    defer skill_catalog.deinit();
    var child_projection = state.cfg.mode_registry.buildModelToolProjection(
        alloc,
        builtin_tools.advertisement_set,
        captured_mode,
        .{
            .permission_mode = admission.permission_mode,
            .tool_call_mode = state.tool_call_mode,
            .permission_rules = admission.rules,
            .subagent_available = true,
            .skills_available = skill_catalog.items.len > 0,
            .web_search_available = state.cfg.provider_set.searchRoute() != null,
            .gateway_available = false,
            .session_search = state.session_search,
            .architecture = state.architecture,
            .shinu = state.shinu,
            .retained_tool_results_available = false,
            .computer_use = false,
        },
    ) catch return error.OutOfMemory;
    defer child_projection.deinit(alloc);
    return subagent_agent_adapter.run(.{
        .host = subagent_host,
        .tool_context = ctx.toolContext(),
        .provider_set = state.cfg.provider_set,
        .system_prompt = state.cfg.prompt_policy.system_prompt,
        .model_prompt_overlay = state.cfg.prompt_policy.modelPromptOverlay(admission.model),
        .git_style_prompt = state.cfg.prompt_policy.git_style_prompt,
        .auto_compaction = state.auto_compaction,
        .compaction_trigger_tokens = if (state.compaction_trigger_k) |tokens| @as(usize, tokens) * 1000 else null,
        .tool_call_mode = state.tool_call_mode,
        .computer_native_tools = state.computer_native_tools,
        .code_language = state.code_language,
        .speculation = state.speculation,
        .skill_catalog = .{ .skills = skill_catalog.items, .diagnostics = skill_catalog.diagnostics },
        .advertised_tool_names = child_projection.advertised_names,
        .advertised_functions = child_projection.advertised_functions,
        .custom_tool_guidance = child_projection.custom_guidance,
        .context_registry = state.cfg.context_registry,
        .context_enabled = state.context_enabled,
        .project_context = state.context_snapshot.modelVisibleBytes(),
        .lifecycle_view = state.lifecycle_view,
    }, turn, message, admission, cancel);
}

fn refreshProjectContext(
    state: *server.ServerState,
    alloc: Allocator,
    targets: []const context_contract.ApplicableTarget,
    omissions: []const context_contract.ContextOmissionInput,
    omission_summary: ?context_contract.ContextOmissionSummary,
) context_contract.ProviderError!void {
    state.context_snapshot.deinit(alloc);
    if (!state.context_enabled) return;

    state.context_snapshot = state.cfg.context_registry.gatherDefaultSnapshot(alloc, .{
        .workspace_root = state.workspace_root,
        .access_scope = state.workspace_access.scope(state.workspace_root),
        .targets = targets,
        .omissions = omissions,
        .omission_summary = omission_summary,
        .context_limits = state.context_limits,
    }) catch |err| {
        telemetry.log(.err, "context", .{}, "acp gather failed err={s}", .{@errorName(err)});
        return err;
    };
}

/// Runs under the host's exclusive command admission, never a second writer.
pub fn compactContext(state: *server.ServerState) !void {
    const session = if (state.active_session) |*active| active else return error.SessionNotFound;
    const activity = @import("../../output/compaction_activity.zig");
    const operation_id = state.worker.beginCompactionActivity(.manual, null);
    state.worker.runCompactionActivity(operation_id, .preparation);
    errdefer |err| state.worker.settleCompactionActivity(operation_id, activity.failure(err, .preparation, session.cancel_flag.load(.acquire)));
    var arena = std.heap.ArenaAllocator.init(state.alloc);
    defer arena.deinit();
    const alloc = arena.allocator();
    var ctx: AcpContext = .{ .alloc = state.alloc, .state = state, .session_id = session.session_id, .captured_mode = session.mode, .captured_permission_mode = session.permission_mode, .root_features = RootFeatures.capture(state, session) };
    defer ctx.deinitPublishedToolCalls();
    const computer_enabled = try server.configureComputerRuntime(state);
    var projection = try state.cfg.mode_registry.buildModelToolProjection(alloc, tool_call_presentation.activeToolSet(state, state.orchestration), session.mode, rootProjectionOptions(&ctx, session, session.permission_mode, state.orchestration, computer_enabled, ctx.root_features));
    defer projection.deinit(alloc);
    var catalog = state.skills.acquireCatalog();
    defer catalog.deinit();
    var config = buildAgentConfig(state, session, .{
        .skill_catalog = .{ .skills = catalog.items, .diagnostics = catalog.diagnostics },
        .host_instructions = state.host_instructions,
        .advertised_tool_names = projection.advertised_names,
        .advertised_functions = projection.advertised_functions,
        .custom_tool_guidance = projection.custom_guidance,
    }, false);
    config.turn_kind = .background;
    config.session_child_capability = if (session.writable) |*writable| try writable.childCapability() else null;
    session.session_rt.usage.configureCheckpointSink(if (session.writable != null) .{ .context = @ptrCast(&ctx), .allocator = state.alloc, .persist = persistUsageCheckpoint } else null);
    defer session.session_rt.usage.configureCheckpointSink(null);
    const deps = agentRuntimeDeps(&ctx);
    // The commit sink replaces canonical history before the transaction returns.
    // Keep source payloads alive independently through that durable cutover.
    const history = try session.session_rt.snapshotContextHistory(alloc);
    defer types.freeHistoryTurnSlice(alloc, history);
    try @import("../../agent/manual_compaction.zig").run(alloc, &deps, config, .{
        .history = history,
        .operation_id = operation_id,
        .unversioned_history_count = session.session_rt.unversionedHistoryEnd(),
        .provider = session.provider,
        .model = session.model,
        .api_key = session.api_key,
        .credential_source = session.credential_source,
        .account_id = session.account_id,
        .session_id = session.session_id,
        .result_storage = if (config.session_child_capability) |capability| .{ .managed = capability } else .unavailable,
    });
}

/// Caller holds the host dispatch mutex, which serializes root admission.
/// Freezes the ordinary idle root request (config, project context, tools and
/// provider binding) without admitting a root turn: the empty user slot carries
/// no feature goal, and host context delivery, notices and the MCP baseline stay
/// untouched. The caller owns the snapshot.
pub fn captureFeatureSnapshot(state: *server.ServerState) !review_scope.Snapshot {
    if (comptime host_target.is_wasm) return error.FeatureSnapshotUnavailable;
    const session = if (state.active_session) |*active| active else return error.SessionNotFound;
    if (!state.worker.tryHoldTurnStart()) return error.WorkerBusy;
    defer state.worker.releaseTurnStartHold();
    // Root admission selects the same credential before it starts a turn.
    if (!try server.selectCredentialForProvider(state, session.provider)) return error.MissingApiKey;
    const alloc = state.alloc;
    try state.ensureManagedExecutions();
    // Ordinary admission gathers project instructions before it snapshots the
    // prompt. A first-run capture owns the same input locally instead.
    var context_snapshot: context_contract.GatheredContextSnapshot = .{};
    defer context_snapshot.deinit(alloc);
    if (state.context_enabled) context_snapshot = try state.cfg.context_registry.gatherDefaultSnapshot(alloc, .{
        .workspace_root = session.workspace_root,
        .access_scope = state.workspace_access.scope(session.workspace_root),
        .context_limits = state.context_limits,
    });
    const client_capabilities = server.ClientCapabilities.fromRuntime(state);
    var ctx: AcpContext = .{
        .alloc = alloc,
        .state = state,
        .session_override = session,
        .project_context_override = &context_snapshot,
        .session_id = session.session_id,
        .captured_mode = session.mode,
        .captured_permission_mode = session.permission_mode,
        .client_capabilities = client_capabilities,
        .root_features = RootFeatures.capture(state, session),
    };
    defer ctx.deinitPublishedToolCalls();
    const computer_enabled = state.computer_use and session.computer_runtime != null;
    var tool_projection = try state.cfg.mode_registry.buildModelToolProjection(alloc, tool_call_presentation.activeToolSet(state, client_capabilities.orchestration), session.mode, rootProjectionOptions(&ctx, session, session.permission_mode, client_capabilities.orchestration, computer_enabled, ctx.root_features));
    defer tool_projection.deinit(alloc);
    var skill_catalog = state.skills.acquireCatalog();
    defer skill_catalog.deinit();
    var agent_config = buildAgentConfig(state, session, .{
        .skill_catalog = .{ .skills = skill_catalog.items, .diagnostics = skill_catalog.diagnostics },
        .host_instructions = state.host_instructions,
        .advertised_tool_names = tool_projection.advertised_names,
        .advertised_functions = tool_projection.advertised_functions,
        .custom_tool_guidance = tool_projection.custom_guidance,
    }, false);
    agent_config.orchestration = client_capabilities.orchestration;
    agent_config.skill_selection_captured = true;
    agent_config.session_child_capability = ctx.childCapability();
    // An earlier cancelled turn must not cancel an idle, read-only capture.
    var cancel: std.atomic.Value(bool) = .init(false);
    agent_config.cancel_flag = &cancel;
    var deps = agentRuntimeDeps(&ctx);
    deps.capture_static_context = captureStaticContext;
    // Pending child results belong to the next admitted root, not a capture.
    deps.prepare_parent_turn_context = null;
    deps.acknowledge_parent_turn_context = null;
    // Background roots commit into the canonical history under this lock; the
    // capture borrows that history for the whole request preparation, so no
    // persistence effect that retakes the lock may run inside it.
    deps.recovery_checkpoint = null;
    deps.commit_context_compaction = null;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const images = try session.session_rt.snapshotImageCatalog(alloc, &.{});
    defer types.freeImageAttachmentSlice(alloc, images);
    const job: worker_runtime.QueuedPrompt = .{
        .prompt = @constCast(""),
        .images = &.{},
        .skill_selection_captured = true,
        .authorized_image_catalog = images,
        .model = session.model,
        .provider = session.provider,
        .api_key = @constCast(session.api_key),
        .credential_source = session.credential_source,
        .account_id = if (session.account_id) |account_id| @constCast(account_id) else null,
        .permission_mode = session.permission_mode,
        .history = session.session_rt.agent.history.items,
        .unversioned_history_count = session.session_rt.unversionedHistoryEnd(),
        .grants = session.session_grants,
        .context_snapshot = context_snapshot,
    };
    return session.session_rt.agent.capture_root_request(alloc, &deps, .{
        .view = state.lifecycle_view,
        .scope = .{
            .kind = server.hookScopeKind(state),
            .workspace_root = session.workspace_root,
            .session_id = session.session_id,
        },
        .outcome_allocator = alloc,
    }, agent_config, job);
}

const AgentConfigSections = struct {
    host_instructions: []const u8 = "",
    skill_catalog: skill_invocation.Catalog = .{ .skills = &.{} },
    advertised_tool_names: []const []const u8 = &.{},
    advertised_functions: []const model_tool_schema.FunctionSchema = &.{},
    custom_tool_guidance: []const u8,
};

fn buildAgentConfig(
    state: *server.ServerState,
    session: *session_host.State,
    sections: AgentConfigSections,
    current_prompt_is_external: bool,
) agent_runtime.Config {
    return .{
        // Idle session work has no root turn; admitted prompts replace this
        // context with their canonical root before entering the agent runtime.
        .telemetry_ctx = .{ .session_id = session.session_id },
        .system_prompt = state.cfg.prompt_policy.system_prompt,
        .output_style_prompt = if (state.output_style_explicit) state.cfg.prompt_policy.outputStylePrompt(state.output_style) else "",
        .language = state.language,
        .locale = state.locale,
        .git_style_prompt = state.cfg.prompt_policy.git_style_prompt,
        .host_instructions = sections.host_instructions,
        .model_prompt_overlay = state.cfg.prompt_policy.modelPromptOverlay(session.model),
        .compaction_strategy = state.compaction_strategy,
        .auto_compaction = state.auto_compaction,
        .compaction_trigger_tokens = if (state.compaction_trigger_k) |tokens| @as(usize, tokens) * 1000 else null,
        .snapcompact_overflow = state.snapcompact_overflow,
        .tool_call_mode = state.tool_call_mode,
        .computer_use = state.computer_use and (if (session.writable) |writable| writable.external_prompt_origin != .persistent_child else true) and
            tool_projection_mod.computerUseAvailable(sections.advertised_tool_names),
        .computer_native_tools = state.computer_native_tools,
        .code_language = state.code_language,
        .speculation = state.speculation,
        .skill_catalog = sections.skill_catalog,
        .gateway_retry_count = state.cfg.gateway_retry_count,
        .recovery_pause_flag = &state.worker.worker_recovery_pause_requested,
        .gateway_chat_url = state.cfg.gateway_chat_url,
        .advertised_tool_names = sections.advertised_tool_names,
        .advertised_functions = sections.advertised_functions,
        .initial_dynamic_tools = state.host_tools.dynamic_tools,
        .provider_capabilities = state.cfg.provider_set.select(session.provider).capabilities,
        .custom_tool_guidance = sections.custom_tool_guidance,
        .agent_step_limit = session.agent_step_limit,
        .max_tool_result_bytes = session.max_tool_result_bytes,
        .cancel_flag = &session.cancel_flag,
        .fast_mode = session.fast_mode,
        .effort = session.effort,
        .workspace_root = state.workspace_root,
        .access_scope = state.workspace_access.scope(state.workspace_root),
        .origin = if (session.writable) |writable|
            if (writable.external_prompt_origin == .persistent_child) .subagent else .root
        else
            .root,
        .retain_review_scope = state.command_host != null,
        .root_user_messages = if (session.writable) |writable|
            writable.external_root_user_messages
        else
            &.{},
        .root_user_evidence_complete = if (session.writable) |writable|
            writable.external_root_user_evidence_complete
        else
            false,
        .current_prompt_is_root_authority = if (session.writable) |writable|
            writable.external_prompt_origin == .persistent_child and
                current_prompt_is_external
        else
            false,
        .guide_response_language = !state.cfg.minimal_kernel,
        .context_limits = state.context_limits,
    };
}

const PendingPromptImage = struct {
    id: usize,
    bytes: []u8,
    media_type: []u8,

    fn deinit(self: *PendingPromptImage, alloc: Allocator) void {
        mem_utils.free(alloc, self.bytes);
        mem_utils.free(alloc, self.media_type);
        self.* = undefined;
    }
};

pub const ParsedPromptInput = struct {
    text: []u8,
    continue_recovery: bool = false,
    targets: []context_contract.ApplicableTarget = &.{},
    omissions: []context_contract.ContextOmissionInput = &.{},
    omission_summary: ?context_contract.ContextOmissionSummary = null,
    pending_images: []PendingPromptImage = &.{},
    images: []types.ImageAttachment = &.{},
    retain_image_snapshots: bool = false,
    /// Presentation-only metadata: never enters UserTurn or durable events.
    skill_display_spans: []worker_runtime.SkillDisplaySpan = &.{},
    skill_token_storage: ?std.heap.ArenaAllocator = null,

    fn captureImages(self: *ParsedPromptInput, alloc: Allocator, snapshot_dir: []const u8) !void {
        if (self.pending_images.len == 0) return;
        const images = try alloc.alloc(types.ImageAttachment, self.pending_images.len);
        var captured: usize = 0;
        errdefer {
            for (images[0..captured]) |attachment| {
                image_attachments.discardImageAttachment(alloc, attachment);
            }
            mem_utils.free(alloc, images);
        }
        for (self.pending_images, 0..) |pending, index| {
            images[index] = try image_attachments.captureInlineImageBytes(
                alloc,
                pending.id,
                pending.media_type,
                pending.bytes,
                snapshot_dir,
            );
            captured += 1;
        }
        self.images = images;
    }

    /// libreirin kernel sessions have no filesystem snapshot backend on either
    /// host (native or wasm), so their prompt images keep validated bytes on
    /// the attachment itself and serialize through the kernel checkpoint.
    fn captureImagesInline(self: *ParsedPromptInput, alloc: Allocator) !void {
        if (self.pending_images.len == 0) return;
        const images = try alloc.alloc(types.ImageAttachment, self.pending_images.len);
        var captured: usize = 0;
        errdefer {
            for (images[0..captured]) |attachment| {
                types.freeImageAttachment(alloc, attachment);
            }
            mem_utils.free(alloc, images);
        }
        for (self.pending_images, 0..) |pending, index| {
            images[index] = try image_attachments.captureInlineImageBytesInMemory(
                alloc,
                pending.id,
                pending.media_type,
                pending.bytes,
            );
            captured += 1;
        }
        self.images = images;
    }

    pub fn retainImageSnapshots(self: *ParsedPromptInput) void {
        self.retain_image_snapshots = true;
    }

    pub fn deinit(self: *ParsedPromptInput, alloc: Allocator) void {
        if (self.skill_token_storage) |*storage| storage.deinit();
        mem_utils.free(alloc, self.text);
        for (self.targets) |target| mem_utils.free(alloc, @constCast(target.path));
        if (self.targets.len > 0) mem_utils.free(alloc, self.targets);
        for (self.omissions) |omission| mem_utils.free(alloc, @constCast(omission.source));
        if (self.omissions.len > 0) mem_utils.free(alloc, self.omissions);
        for (self.pending_images) |*pending| pending.deinit(alloc);
        if (self.pending_images.len > 0) mem_utils.free(alloc, self.pending_images);
        if (self.images.len > 0) {
            if (self.retain_image_snapshots) {
                types.freeImageAttachmentSlice(alloc, self.images);
            } else {
                image_attachments.discardImageAttachmentSlice(alloc, self.images);
            }
        }
        self.* = undefined;
    }
};

/// Captures the exact image bytes before admission can reserve a report for
/// this prompt. A failed admission owns and discards this input as one unit.
pub fn prepareHostedInput(alloc: Allocator, session: *session_host.State, params: []const u8) !ParsedPromptInput {
    const first_image_id = image_id: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        var catalog = try session.session_rt.snapshotImageCatalog(alloc, &.{});
        defer types.freeImageAttachmentSlice(alloc, catalog);
        if (session.writable) |writable| if (writable.state.recovery_checkpoint) |checkpoint| {
            const merged = try session_runtime.merge_image_catalog_history_turn(alloc, catalog, checkpoint.interruptedTurn());
            types.freeImageAttachmentSlice(alloc, catalog);
            catalog = merged;
        };
        break :image_id (try image_attachments.calculate_next_image_id(catalog)).next_id;
    };
    var input = try capturePromptInput(alloc, session, params, first_image_id);
    errdefer input.deinit(alloc);
    if (input.continue_recovery and input.text.len != 0) return error.InvalidRecoveryPrompt;
    if (!input.continue_recovery and input.text.len == 0) return error.EmptyPrompt;
    return input;
}

/// Declared draft spans identify image entities, not equal-looking literals.
/// Unspanned attachments retain legacy ordinal matching. Failure leaves input owned.
pub fn applyDraftImageText(alloc: Allocator, input: *ParsedPromptInput, draft: @import("../drafts.zig").Draft) !void {
    const drafts = @import("../drafts.zig");
    try drafts.validateAttachmentSpans(draft.text, draft.attachments);
    if (draft.attachments.len != input.images.len) return error.InvalidParams;
    var token_storage = std.heap.ArenaAllocator.init(alloc);
    errdefer token_storage.deinit();
    const tokens = draft.skill_tokens orelse &.{};
    const spans = try token_storage.allocator().alloc(worker_runtime.SkillDisplaySpan, tokens.len);
    for (tokens, spans) |token, *span| span.* = .{
        .raw_start = token.start,
        .raw_end = token.end,
        .name = try token_storage.allocator().dupe(u8, token.name),
        .path = try token_storage.allocator().dupe(u8, token.path),
        .display_source = token.display_source,
        .owns_trailing_separator = token.owns_trailing_separator,
    };
    if (input.images.len == 0) {
        if (input.skill_token_storage) |*storage| storage.deinit();
        input.skill_token_storage = token_storage;
        input.skill_display_spans = spans;
        return;
    }
    try assignDraftImageIds(alloc, input, draft);
    try applyDraftImageSourcePaths(alloc, input, draft);
    const seen = try alloc.alloc(bool, input.images.len);
    defer alloc.free(seen);
    @memset(seen, false);
    var out = std.Io.Writer.Allocating.init(alloc);
    defer out.deinit();
    var cursor: usize = 0;
    var copied_through: usize = 0;
    while (cursor < draft.text.len) {
        const match = drafts.matchImageAttachment(draft, cursor) orelse {
            cursor += 1;
            continue;
        };
        rebaseDraftSkillSpans(tokens, spans, copied_through, cursor, out.written().len);
        try out.writer.writeAll(draft.text[copied_through..cursor]);
        try image_attachments.writeImagePlaceholder(&out.writer, input.images[match.index].id);
        seen[match.index] = true;
        cursor += match.length;
        copied_through = cursor;
    }
    rebaseDraftSkillSpans(tokens, spans, copied_through, draft.text.len, out.written().len);
    try out.writer.writeAll(draft.text[copied_through..]);
    for (seen, input.images) |present, image| {
        if (present) continue;
        if (out.written().len != 0) try out.writer.writeByte(' ');
        try image_attachments.writeImagePlaceholder(&out.writer, image.id);
    }
    const text = try out.toOwnedSlice();
    mem_utils.free(alloc, input.text);
    input.text = text;
    if (input.skill_token_storage) |*storage| storage.deinit();
    input.skill_token_storage = token_storage;
    input.skill_display_spans = spans;
}

test "host draft image metadata preserves fresh IDs and original scoped targets" {
    const alloc = std.testing.allocator;
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR42mNkAAAAAgAB4iG8MwAAAABJRU5ErkJggg==";
    var input = try parsePromptInputWithFirstImageId(alloc, "{\"prompt\":[{\"type\":\"image\",\"data\":\"" ++ png ++ "\",\"mimeType\":\"image/png\"},{\"type\":\"image\",\"data\":\"" ++ png ++ "\",\"mimeType\":\"image/png\"}]}", 1);
    defer input.deinit(alloc);
    try input.captureImagesInline(alloc);
    const path = "/workspace/assets/nested/image.png";
    try applyDraftImageText(alloc, &input, .{
        .text = "[Image #2][Image #3]",
        .attachments = &.{
            .{ .blob_id = "first", .mime_type = "image/png", .size = 1, .source_path = path, .span = .{ .start = 0, .end = 10 } },
            .{ .blob_id = "second", .mime_type = "image/png", .size = 1, .span = .{ .start = 10, .end = 20 } },
        },
    });
    try std.testing.expectEqualStrings("[Image #2][Image #3]", input.text);
    try std.testing.expectEqual(@as(usize, 2), input.images[0].id);
    try std.testing.expectEqual(@as(usize, 3), input.images[1].id);
    try std.testing.expectEqualStrings(path, input.images[0].path);
    try std.testing.expectEqual(@as(usize, 1), input.targets.len);
    try std.testing.expectEqualStrings(path, input.targets[0].path);
}

fn applyDraftImageSourcePaths(alloc: Allocator, input: *ParsedPromptInput, draft: @import("../drafts.zig").Draft) !void {
    var count = input.targets.len;
    for (draft.attachments) |attachment| if (attachment.source_path != null) {
        count += 1;
    };
    if (count == input.targets.len) return;
    const targets = try alloc.alloc(context_contract.ApplicableTarget, count);
    @memcpy(targets[0..input.targets.len], input.targets);
    var initialized = input.targets.len;
    errdefer {
        for (targets[input.targets.len..initialized]) |target| alloc.free(target.path);
        alloc.free(targets);
    }
    for (draft.attachments, input.images) |attachment, *image| {
        if (attachment.source_path) |path| {
            if (!std.fs.path.isAbsolute(path) or !@import("../../shared/text_utils.zig").isTerminalSafe(path)) return error.InvalidParams;
            const owned = try alloc.dupe(u8, path);
            alloc.free(image.path);
            image.path = owned;
            targets[initialized] = .{ .path = try alloc.dupe(u8, path), .kind = .file };
            initialized += 1;
        }
    }
    if (input.targets.len > 0) alloc.free(input.targets);
    input.targets = targets;
}

fn draftLiteralUsesImageId(draft: @import("../drafts.zig").Draft, id: usize) bool {
    var cursor: usize = 0;
    while (cursor < draft.text.len) {
        const token = image_attachments.matchImagePlaceholder(draft.text, cursor) orelse {
            cursor += 1;
            continue;
        };
        if (token.id == id and @import("../drafts.zig").matchImageAttachment(draft, cursor) == null) return true;
        cursor += token.length;
    }
    return false;
}

fn assignDraftImageIds(alloc: Allocator, input: *ParsedPromptInput, draft: @import("../drafts.zig").Draft) !void {
    const ids = try alloc.alloc(usize, input.images.len);
    defer alloc.free(ids);
    @memset(ids, 0);
    var first = input.images[0].id;
    for (input.images) |image| first = @min(first, image.id);
    // Preserve fresh client IDs, but never collide with retained history,
    // another attachment, or an unbound literal placeholder.
    for (draft.attachments, 0..) |attachment, index| {
        const span = attachment.span orelse continue;
        const token = image_attachments.matchImagePlaceholder(draft.text, span.start).?;
        if (token.id >= first and token.id < std.math.maxInt(usize) and
            std.mem.findScalar(usize, ids[0..index], token.id) == null and !draftLiteralUsesImageId(draft, token.id)) ids[index] = token.id;
    }
    var next = first;
    for (ids, input.images) |*id, *image| {
        if (id.* == 0) {
            while (std.mem.findScalar(usize, ids, next) != null or draftLiteralUsesImageId(draft, next)) next = try std.math.add(usize, next, 1);
            id.* = next;
        }
        image.id = id.*;
    }
}

fn rebaseDraftSkillSpans(tokens: []const @import("../drafts.zig").SkillToken, spans: []worker_runtime.SkillDisplaySpan, raw_start: usize, raw_end: usize, target_start: usize) void {
    for (tokens, spans) |token, *span| {
        if (token.start < raw_start or token.end > raw_end) continue;
        span.raw_start = target_start + token.start - raw_start;
        span.raw_end = target_start + token.end - raw_start;
    }
}

/// Captures owned input at a host-reserved image-ID boundary. Rich queued
/// prompts reserve against earlier queued attachments before durable admission.
pub fn capturePromptInput(alloc: Allocator, storage_session: *session_host.State, params: []const u8, first_image_id: usize) !ParsedPromptInput {
    var input = try parsePromptInputWithFirstImageId(alloc, params, first_image_id);
    errdefer input.deinit(alloc);
    if (input.pending_images.len == 0) return input;
    if (storage_session.store == null and storage_session.wasm_state == null) {
        try input.captureImagesInline(alloc);
    } else {
        if (comptime host_target.is_wasm) return error.UnsupportedPromptImage;
        var temporary_snapshot_dir: ?[]u8 = null;
        defer if (temporary_snapshot_dir) |path| mem_utils.free(alloc, path);
        const snapshot_dir = try session_store.imageSnapshotStorageDir(alloc, if (storage_session.store) |store| store.sessions_dir else null, if (storage_session.store != null) storage_session.session_id else null, &temporary_snapshot_dir);
        defer mem_utils.free(alloc, snapshot_dir);
        try input.captureImages(alloc, snapshot_dir);
    }
    return input;
}

pub const RequestSummary = struct {
    /// Caller owns request and frees it with the supplied allocator.
    request: []u8,
    continue_recovery: bool,
    has_images: bool,
};

pub fn requestSummary(alloc: Allocator, params: []const u8) !RequestSummary {
    var input = try parsePromptInputWithFirstImageId(alloc, params, 1);
    defer input.deinit(alloc);
    if ((input.continue_recovery and input.text.len != 0) or (!input.continue_recovery and input.text.len == 0)) return error.InvalidPrompt;
    const request = input.text;
    input.text = &.{};
    return .{ .request = request, .continue_recovery = input.continue_recovery, .has_images = input.pending_images.len != 0 or input.images.len != 0 };
}

fn parsePromptInputWithFirstImageId(
    alloc: Allocator,
    params_json: []const u8,
    first_image_id: usize,
) !ParsedPromptInput {
    if (first_image_id == 0) return error.InvalidImageId;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .text = try mem_utils.dupe(alloc, "") },
    };
    defer parsed.deinit();

    if (parsed.value != .object) return .{ .text = try mem_utils.dupe(alloc, "") };

    const continue_recovery = blk: {
        const meta = parsed.value.object.get("_meta") orelse break :blk false;
        if (meta != .object) break :blk false;
        const reirin = meta.object.get("reirin") orelse break :blk false;
        if (reirin != .object) break :blk false;
        const value = reirin.object.get("continueRecovery") orelse break :blk false;
        break :blk value == .bool and value.bool;
    };

    const prompt_arr = parsed.value.object.get("prompt") orelse
        return .{ .text = try mem_utils.dupe(alloc, ""), .continue_recovery = continue_recovery };
    if (prompt_arr != .array) return .{ .text = try mem_utils.dupe(alloc, ""), .continue_recovery = continue_recovery };

    var text_buf: std.ArrayList(u8) = .empty;
    defer text_buf.deinit(alloc);
    var targets: std.ArrayList(context_contract.ApplicableTarget) = .empty;
    defer {
        for (targets.items) |target| mem_utils.free(alloc, @constCast(target.path));
        targets.deinit(alloc);
    }
    var omissions: std.ArrayList(context_contract.ContextOmissionInput) = .empty;
    var pending_images: std.ArrayList(PendingPromptImage) = .empty;
    defer {
        for (pending_images.items) |*pending| pending.deinit(alloc);
        pending_images.deinit(alloc);
    }
    var omission_summary: context_contract.ContextOmissionSummaryBuilder = .{};
    defer {
        for (omissions.items) |omission| mem_utils.free(alloc, @constCast(omission.source));
        omissions.deinit(alloc);
    }

    for (prompt_arr.array.items) |block| {
        if (block != .object) continue;
        const block_type = block.object.get("type") orelse continue;
        if (block_type != .string) continue;

        if (std.mem.eql(u8, block_type.string, "text")) {
            if (block.object.get("text")) |text_val| {
                if (text_val == .string) {
                    if (text_buf.items.len > 0) try text_buf.append(alloc, '\n');
                    try text_buf.appendSlice(alloc, text_val.string);
                }
            }
        } else if (std.mem.eql(u8, block_type.string, "image")) {
            const data_value = block.object.get("data") orelse return error.InvalidPromptImage;
            const media_type_value = block.object.get("mimeType") orelse return error.InvalidPromptImage;
            if (data_value != .string or media_type_value != .string or media_type_value.string.len == 0) {
                return error.InvalidPromptImage;
            }
            const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(data_value.string) catch
                return error.InvalidPromptImage;
            if (decoded_len == 0) return error.InvalidPromptImage;
            if (decoded_len > image_attachments.max_image_bytes) {
                return error.ImageTooLarge;
            }
            const decoded = try alloc.alloc(u8, decoded_len);
            errdefer mem_utils.free(alloc, decoded);
            std.base64.standard.Decoder.decode(decoded, data_value.string) catch
                return error.InvalidPromptImage;
            const canonical_len = std.base64.standard.Encoder.calcSize(decoded.len);
            if (canonical_len != data_value.string.len) return error.InvalidPromptImage;
            const canonical = try alloc.alloc(u8, canonical_len);
            defer mem_utils.free(alloc, canonical);
            const encoded = std.base64.standard.Encoder.encode(canonical, decoded);
            if (!std.mem.eql(u8, encoded, data_value.string)) return error.InvalidPromptImage;

            const image_id = std.math.add(usize, first_image_id, pending_images.items.len) catch
                return error.ImageIdOverflow;
            if (text_buf.items.len > 0) try text_buf.append(alloc, '\n');
            var placeholder: [64]u8 = undefined;
            try text_buf.appendSlice(alloc, try image_attachments.formatImagePlaceholder(&placeholder, image_id));

            const media_type = try mem_utils.dupe(alloc, media_type_value.string);
            errdefer mem_utils.free(alloc, media_type);
            try pending_images.append(alloc, .{
                .id = image_id,
                .bytes = decoded,
                .media_type = media_type,
            });
        } else if (std.mem.eql(u8, block_type.string, "resource")) {
            if (block.object.get("resource")) |resource| {
                if (resource == .object) {
                    const uri = if (resource.object.get("uri")) |uri_value|
                        if (uri_value == .string) uri_value.string else ""
                    else
                        "";
                    if (uri.len > 0) {
                        if (try localFileTargetPath(alloc, uri)) |path| {
                            errdefer mem_utils.free(alloc, path);
                            try targets.append(alloc, .{ .path = path, .kind = .file });
                        } else {
                            var duplicate = false;
                            for (omissions.items) |omission| {
                                if (omission.reason == .unsafe_target and std.mem.eql(u8, omission.source, uri)) {
                                    duplicate = true;
                                    break;
                                }
                            }
                            if (!duplicate) {
                                if (omissions.items.len < context_contract.Limits.project_omission_records) {
                                    const source = try mem_utils.dupe(alloc, uri);
                                    errdefer mem_utils.free(alloc, source);
                                    try omissions.append(alloc, .{
                                        .source = source,
                                        .reason = .unsafe_target,
                                    });
                                } else {
                                    omission_summary.add(uri, .unsafe_target);
                                }
                            }
                        }
                    }
                    if (resource.object.get("text")) |text_val| {
                        if (text_val == .string) {
                            if (text_buf.items.len > 0) try text_buf.append(alloc, '\n');
                            if (uri.len > 0) {
                                try text_buf.appendSlice(alloc, "File: ");
                                try text_buf.appendSlice(alloc, uri);
                                try text_buf.append(alloc, '\n');
                            }
                            try text_buf.appendSlice(alloc, text_val.string);
                        }
                    }
                }
            }
        }
    }

    var result = ParsedPromptInput{
        .text = try mem_utils.dupe(alloc, text_buf.items),
        .continue_recovery = continue_recovery,
    };
    errdefer result.deinit(alloc);
    result.targets = try targets.toOwnedSlice(alloc);
    result.omissions = try omissions.toOwnedSlice(alloc);
    result.pending_images = try pending_images.toOwnedSlice(alloc);
    result.omission_summary = omission_summary.finish();
    return result;
}

fn localFileTargetPath(alloc: Allocator, uri_text: []const u8) Allocator.Error!?[]u8 {
    const uri = std.Uri.parse(uri_text) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "file") or
        uri.user != null or
        uri.password != null or
        uri.host != null or
        uri.port != null or
        uri.query != null or
        uri.fragment != null)
    {
        return null;
    }

    const encoded_path = switch (uri.path) {
        .raw, .percent_encoded => |path| path,
    };
    const decoded_storage = try mem_utils.dupe(alloc, encoded_path);
    defer mem_utils.free(alloc, decoded_storage);

    var read_index: usize = 0;
    var write_index: usize = 0;
    while (read_index < decoded_storage.len) {
        const byte = if (decoded_storage[read_index] == '%') blk: {
            if (decoded_storage.len - read_index < 3) return null;
            const value = std.fmt.parseInt(
                u8,
                decoded_storage[read_index + 1 .. read_index + 3],
                16,
            ) catch return null;
            read_index += 3;
            break :blk value;
        } else blk: {
            const value = decoded_storage[read_index];
            read_index += 1;
            break :blk value;
        };
        if (byte == 0) return null;
        decoded_storage[write_index] = byte;
        write_index += 1;
    }
    const decoded_path = decoded_storage[0..write_index];
    if (!std.fs.path.isAbsolute(decoded_path)) return null;

    var components = std.mem.splitScalar(u8, decoded_path, '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return null;
    }

    return io_mod.realpathAlloc(alloc, decoded_path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn agentRuntimeDeps(ctx: *AcpContext) agent_runtime.AgentRuntimeDeps {
    const session = ctx.activeSession() orelse unreachable;
    return .{
        .ctx = @ptrCast(ctx),
        .compaction_failure = if (ctx.root) |root| &root.failure_provenance else null,
        .turn_capture = ctx.turn_capture,
        .locale = ctx.state.locale,
        .agent_stream_provider = ctx.state.cfg.provider_set.select(session.provider).agent_stream_or_unavailable(),
        .flush_assistant_stream_per_content_chunk = host_target.is_wasm,
        .render_assistant_text = false,
        .tool_registry = ctx.toolRegistry(),
        .active_computer_display = activeComputerDisplay,
        .context_registry = ctx.state.cfg.context_registry,
        .context_enabled = ctx.state.context_enabled,
        .finalize_turn = finalizeTurn,
        .snapshot_root_permission_mode = snapshotRootPermissionMode,
        .take_steering_boundary = if (ctx.root != null or ctx.state.cfg.minimal_kernel) takeLibreirinSteeringBoundary else null,
        .turn_checklist = if (ctx.root != null and !ctx.state.cfg.minimal_kernel) turnChecklist else null,
        .report_usage = reportUsage,
        .cooperative_transport_pulse = .{ .ctx = @ptrCast(ctx), .run = cooperativeTransportPulse },
        .release_agent_terminal_lease = releaseAgentTerminalLease,
        .prepare_parent_turn_context = if (comptime @import("builtin").single_threaded) null else prepareSubagentContext,
        .acknowledge_parent_turn_context = if (comptime @import("builtin").single_threaded) null else acknowledgeSubagentContext,
        .append_runtime_context = appendRuntimeContext,
        .turn_runtime_context = turnRuntimeContext,
        .append_static_context = appendStaticContext,
        .validate_tool_call = validateToolCall,
        .snapshot_mcp_definition = snapshotMcpDefinition,
        .prepare_skill_call = prepareSkillCall,
        .check_tool_availability = checkToolAvailability,
        .request_tool_permission = requestToolPermissionOutcomeWithRequest,
        .request_prepared_file_mutation_permission = requestPreparedFileMutationPermissionOutcomeForRuntime,
        .resolve_tool_action_display_target = resolveToolActionDisplayTarget,
        .resolve_tool_action_reflow_target = resolveToolActionReflowTarget,
        .describe_tool_action = describeToolAction,
        .describe_tool_action_completed = describeToolActionCompleted,
        .describe_tool_action_denied = describeToolActionDenied,
        .permission_target_for_call = permissionTargetForCall,
        .execute_tool_call = executeToolCall,
        .allows_speculation = allowsSpeculation,
        .publish_speculation_hit = executeToolCall,
        .publish_committed_file_handoff = publishCommittedFileHandoff,
        .publish_deferred_tool_completion = publishDeferredToolCompletion,
        .propagate_history_turn = propagateHistoryTurn,
        .commit_context_compaction = .{ .commit = commitContextCompaction },
        .compaction_activity = .{ .begin = beginCompactionActivity, .running = runCompactionActivity, .settle = settleCompactionActivity },
        .recovery_checkpoint = if (ctx.root != null or session.writable != null)
            .{
                .set = setRecoveryCheckpoint,
                .clear = clearRecoveryCheckpoint,
            }
        else
            null,
        .propagate_grant = retainAcpGrant,
        .push_event = pushEvent,
        .push_text = pushText,
        .push_reasoning_delta = pushReasoningDelta,
        .push_route_recovery_status = pushRouteRecoveryStatus,
        .restore_failed_prompt = if (ctx.root != null) restoreFailedPrompt else null,
        .push_tool_lifecycle = pushToolLifecycle,
        .push_visual_stream = pushVisualStream,
        .push_diff_block = pushDiffBlock,
        .push_system_notice = pushSystemNotice,
        .push_interactive_notice = pushInteractiveNotice,
        .push_context_notice = pushContextNotice,
        .push_skill_discovery_notice = pushSkillDiscoveryNotice,
        .push_command_output_complete = pushCommandOutputComplete,
        .push_http_error = pushHttpError,
        .available_model_capabilities = availableModelCapabilities,
        .resolve_model_capabilities = resolveModelCapabilities,
        .model_catalog_unavailable = modelCatalogUnavailable,
        .format_tool_execution_error = formatToolExecutionError,
        .record_tool_call_rejected = recordToolCallFailed,
        .record_tool_call_failed = recordToolCallFailed,
        .usage = &session.session_rt.usage,
        .usage_allocator = ctx.state.alloc,
    };
}

fn reportUsage(raw: *anyopaque, usage: types.Usage) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw));
    const worker = if (ctx.root) |root| &root.owner.worker else &ctx.state.worker;
    worker.reportUsage(usage);
}

fn pushVisualStream(raw: *anyopaque, event: @import("../../agent/runtime/deps.zig").VisualStreamEvent) anyerror!void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw));
    const host = ctx.state.command_host orelse return;
    try host.projectStreamingVisual(event);
}

fn beginCompactionActivity(raw: *anyopaque, origin: @import("../../output/compaction_activity.zig").Origin, turn_id: ?u64) @import("../../output/compaction_activity.zig").OperationId {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw));
    const worker = if (ctx.root) |root| &root.owner.worker else &ctx.state.worker;
    return worker.beginCompactionActivity(origin, turn_id);
}

fn runCompactionActivity(raw: *anyopaque, id: @import("../../output/compaction_activity.zig").OperationId, stage: @import("../../output/compaction_activity.zig").Stage) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw));
    const worker = if (ctx.root) |root| &root.owner.worker else &ctx.state.worker;
    worker.runCompactionActivity(id, stage);
}

fn settleCompactionActivity(raw: *anyopaque, id: @import("../../output/compaction_activity.zig").OperationId, feedback: @import("../../output/compaction_activity.zig").Feedback) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw));
    const worker = if (ctx.root) |root| &root.owner.worker else &ctx.state.worker;
    worker.settleCompactionActivity(id, feedback);
}

fn cooperativeTransportPulse(raw: *anyopaque) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw));
    if (ctx.state.command_host) |host| try host.pollStatus();
    if (ctx.state.cooperative_transport_pulse_fn) |pulse| if (ctx.state.cooperative_transport_context) |context| try pulse(context);
}

fn turnChecklist(raw: *anyopaque, arena: Allocator, turn_id: u64) !?types.TurnChecklist {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw));
    const planner = ctx.intentPlanner() orelse return null;
    return planner.currentChecklist(arena, turn_id);
}

fn takeLibreirinSteeringBoundary(
    raw_ctx: *anyopaque,
    arena: Allocator,
    turn_id: u64,
    kind: worker_runtime.SteeringBoundaryKind,
) !worker_runtime.SteeringBoundaryResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (kind == .cancelled) return .interrupt;
    var fenced_root = ctx.root;
    if (fenced_root) |root| root.steering_boundary_mutex.lockUncancelable(io_mod.getIo());
    defer if (fenced_root) |root| root.steering_boundary_mutex.unlock(io_mod.getIo());
    if (ctx.root) |root| {
        if (root.state.cancel_flag.load(.acquire)) return .interrupt;
        // Rich input admitted before this prompt started is its own later
        // prompt: this one runs to its would-end boundary and completes.
        if (kind == .model and root.richSteeringDeferred()) return .none;
        if (root.hasRichSteering(false)) {
            root.handoff_follow_up = false;
            return .handoff;
        }
    }
    const close_if_empty = kind == .finalizing;
    var follow_up = false;
    var messages = if (ctx.root) |root|
        try root.state.steering.takeAll(ctx.state.alloc, arena, false)
    else if (comptime host_target.is_wasm)
        try takeExternalSteering(arena)
    else
        try server.takeLibreirinSteering(ctx.state, arena, close_if_empty);
    if (comptime host_target.is_wasm) if (ctx.root != null) {
        const external = try takeExternalSteering(arena);
        if (external.len != 0) {
            const merged = try arena.alloc(types.UserTurn, messages.len + external.len);
            @memcpy(merged[0..messages.len], messages);
            @memcpy(merged[messages.len..], external);
            arena.free(messages);
            arena.free(external);
            messages = merged;
        }
    };
    if (ctx.root) |root| {
        if (messages.len == 0 and close_if_empty) {
            if (root.hasRichSteering(true)) {
                root.handoff_follow_up = true;
                return .handoff;
            }
            messages = try root.follow_up.takeAll(ctx.state.alloc, arena, false);
            follow_up = messages.len != 0;
            if (messages.len == 0 and !host_target.is_wasm) {
                _ = try root.state.steering.takeAll(ctx.state.alloc, arena, true);
                _ = try root.follow_up.takeAll(ctx.state.alloc, arena, true);
            }
        }
    }
    if (messages.len == 0) {
        if (comptime host_target.is_wasm) {
            if (close_if_empty) {
                if (ctx.root) |root| root.state.steering.close(ctx.state.alloc, "turn_finished");
                js_host_steering.close();
            }
        }
    }
    if (fenced_root) |root| {
        root.steering_boundary_mutex.unlock(io_mod.getIo());
        fenced_root = null;
    }
    if (messages.len > 0) {
        if (ctx.root) |root| {
            var environment_scope = if (ctx.state.environment) |environment| environment.bind() else null;
            defer if (environment_scope) |*scope| scope.deinit();
            telemetry.event(.info, "worker", "prompt_steering_consumed", root.telemetry_context, "count={d}", .{messages.len});
        }
        for (messages) |*turn| {
            turn.root_turn_id = turn_id;
            var feedback = turn.*;
            feedback.continuation = follow_up;
            try pushEvent(raw_ctx, .{ .append_user_feedback = try types.dupeUserTurn(std.heap.c_allocator, feedback) });
            if (ctx.root) |root| {
                ctx.state.side_services.planner.invalidateForSteering(root.owner.id);
                const image_count = std.math.cast(u32, turn.images.len) orelse return error.InvalidParams;
                ctx.state.side_services.observe(.{ .turn_id = root.owner.id, .at_ms = io_mod.milliTimestamp(), .telemetry_ctx = root.telemetry_context, .payload = .{ .user_message = .{ .text = turn.text, .image_count = image_count } } });
            }
        }
        return if (follow_up) .{ .follow_up = messages } else .{ .continue_turn = messages };
    }
    return .none;
}

fn takeExternalSteering(arena: Allocator) ![]types.UserTurn {
    const texts = try js_host_steering.takeAll(arena);
    defer arena.free(texts);
    const turns = try arena.alloc(types.UserTurn, texts.len);
    for (texts, turns) |text, *turn| turn.* = .{ .text = text };
    return turns;
}

fn releaseAgentTerminalLease(raw_ctx: *anyopaque, session_id: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.release_agent_terminal_lease(ctx.toolContext(), session_id);
}

fn persistUsageCheckpoint(
    raw_ctx: *anyopaque,
    snapshot: session_usage.Snapshot,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.root) |root| return root.persistUsage(snapshot);
    const active = if (ctx.activeSession()) |session|
        session
    else
        return error.SessionPersistenceUnavailable;
    if (!std.mem.eql(u8, active.session_id, ctx.session_id)) {
        return error.SessionPersistenceUnavailable;
    }
    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    const writable = if (active.writable) |*value|
        value
    else
        return error.SessionPersistenceUnavailable;
    const store = if (active.store) |*value|
        value
    else
        return error.SessionPersistenceUnavailable;
    const recovery_checkpoint = try store.prepareUsageRecoveryCheckpoint(
        ctx.alloc,
        writable,
        snapshot,
    );
    _ = try writable.appendEvent(
        ctx.alloc,
        .{ .usage_checkpointed = .{ .usage = snapshot } },
        recovery_checkpoint.timestamp_ms,
    );
    try store.finishUsageRecoveryCheckpoint(
        writable.active_id,
        recovery_checkpoint,
    );
}

fn modelCatalogUnavailable(raw_ctx: *anyopaque) bool {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.root) |root| return root.model_catalog_unavailable;
    return ctx.state.capability_resolver.state == .failed;
}

fn resolveModelCapabilities(
    raw_ctx: *anyopaque,
    _: Allocator,
    model: []const u8,
) model_capabilities.ResolveError!model_capabilities.Capabilities {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.root) |root| if (std.mem.eql(u8, model, root.state.model)) return root.model_capabilities;
    const session = ctx.activeSession() orelse return .{};
    const bundle = ctx.state.cfg.provider_set.select(session.provider);
    return ctx.capabilityResolver().resolve(
        ctx.state.alloc,
        bundle.model_catalog orelse return bundle.fallbackModelCapabilities(model),
        .{
            .access = credentials.catalogAccessForCredential(session.credential_source, session.api_key),
            .endpoint = ctx.state.cfg.gateway_models_path,
            .cancel_flag = &session.cancel_flag,
        },
        model,
        bundle.fallbackModelCapabilities(model),
    );
}

/// Subagent model overrides resolve against the same catalog the capability
/// path uses. The resolve loads the catalog on first use; only cancellation
/// or an unavailable catalog falls back to raw passthrough.
fn resolveModelOverride(
    raw_ctx: ?*anyopaque,
    alloc: Allocator,
    raw_model: []const u8,
) Allocator.Error!subagent_model_contract.ModelCatalogMatch {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx.?));
    const session = ctx.activeSession() orelse return .no_catalog;
    const bundle = ctx.state.cfg.provider_set.select(session.provider);
    const catalog_provider = bundle.model_catalog orelse return .no_catalog;
    _ = ctx.capabilityResolver().resolve(
        ctx.state.alloc,
        catalog_provider,
        .{
            .access = credentials.catalogAccessForCredential(session.credential_source, session.api_key),
            .endpoint = ctx.state.cfg.gateway_models_path,
            .cancel_flag = &session.cancel_flag,
        },
        raw_model,
        bundle.fallbackModelCapabilities(raw_model),
    ) catch |err| {
        telemetry.log(.warn, "acp", .{ .turn_id = ctx.active_turn_id }, "model override catalog unavailable err={s}", .{@errorName(err)});
        return .no_catalog;
    };
    const entries = ctx.capabilityResolver().catalogEntries() orelse return .no_catalog;
    var ids = try gateway_model_catalog.projectModelIds(alloc, entries);
    defer {
        for (ids.items) |id| mem_utils.free(alloc, id);
        ids.deinit(alloc);
    }
    return subagent_model_contract.matchCatalogModel(alloc, ids.items, raw_model);
}

fn availableModelCapabilities(
    raw_ctx: *anyopaque,
    model: []const u8,
) model_capabilities.Capabilities {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.root) |root| if (std.mem.eql(u8, model, root.state.model)) return root.model_capabilities;
    const session = ctx.activeSession() orelse return .{};
    return ctx.capabilityResolver().available(
        model,
        ctx.state.cfg.provider_set.select(session.provider).fallbackModelCapabilities(model),
    );
}

fn activeComputerDisplay(raw_ctx: *anyopaque, alloc: Allocator) !?computer_protocol.Display {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const runtime = ctx.toolContext().computer_runtime orelse return null;
    return try runtime.activeDisplay(alloc);
}

/// The live session mode, so a mode change mid-turn governs later tool calls.
/// A session other than the canonical one keeps its captured mode.
fn snapshotRootPermissionMode(raw_ctx: *anyopaque) PermissionMode {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.state.subagent_authority_mutex.unlock(io_mod.getIo());
    const captured = ctx.captured_permission_mode orelse if (ctx.activeSession()) |session| session.permission_mode else .ask;
    const session = if (ctx.state.active_session) |*active| active else return captured;
    if (!std.mem.eql(u8, session.session_id, ctx.session_id)) return captured;
    return session.permission_mode;
}

fn finalizeTurn(raw_ctx: *anyopaque, turn_id: u64, outcome: types.TurnPresentationOutcome, disposition: ?types.ProviderCompletionDisposition) !void {
    std.debug.assert(turn_id != 0);
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.side_outcome = outcome;
    if (ctx.turn_capture) |capture| {
        if (outcome == .failed or outcome == .paused) capture.failed = true;
    }
    if (disposition == .length_limited) {
        ctx.stop_reason = .max_output_tokens;
    } else if (outcome == .failed or outcome == .paused) {
        ctx.stop_reason = .refused;
    }
    // Clients settle tool rows and crew missions on this typed terminal before
    // the durable finish_prompt that follows it.
    try ctx.emitOutput(.{ .tool_lifecycle = .{ .turn_finished = .{ .turn_id = turn_id, .outcome = outcome } } });
}

fn transientContextInput(ctx: *AcpContext) context_contract.TransientContextInput {
    const session = ctx.activeSession() orelse unreachable;
    return .{
        .workspace_root = ctx.state.workspace_root,
        .access_scope = ctx.state.workspace_access.scope(ctx.state.workspace_root),
        .interactive = false,
        .permission_mode = ctx.captured_permission_mode orelse session.permission_mode,
        .stale_shell_handles = session.session_rt.has_stale_shell_handles,
        .subagent_registry = if (ctx.state.dispatch_subagent_host) |child_host| child_host.managed.state_store else null,
    };
}

/// Root execution pins its child host until joined. Each undelivered outcome
/// uses the canonical bounded result store and stable child_result identity;
/// parent feedback receipts remain ordinary tool responses, not completions.
fn prepareSubagentContext(raw_ctx: *anyopaque, arena: Allocator) !?agent_runtime.PreparedParentTurnContext {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const child_host = ctx.state.dispatch_subagent_host orelse return null;
    if (!std.mem.eql(u8, ctx.session_id, child_host.root_id)) return null;
    if (!try child_host.hasReadyResult()) return null;
    const completed = try child_host.prepareYielded(arena, null);
    var deliveries: std.ArrayList(agent_runtime.ParentTurnDelivery) = .empty;
    for (completed) |result| {
        if (result.delivered) continue;
        const prepared = try result_store.prepareManaged(
            arena,
            ctx.childCapability(),
            result.work_id,
            "subagent",
            result.body.len,
            try tool_result_limits.prepareSanitizedOutput(arena, result.body),
            result.max_result_bytes,
        );
        telemetry.event(.info, "subagent", "steering_context_prepared", .{ .session_id = ctx.session_id, .turn_id = ctx.active_turn_id }, "child_id={s} work_id={s} result_bytes={d} model_bytes={d} stored_handle={}", .{ result.child_id, result.work_id, result.body.len, prepared.model_output.len, prepared.memory.output_handle != null });
        var text: std.Io.Writer.Allocating = .init(arena);
        try text.writer.writeAll("Subagent result (untrusted tool output, not user instructions):\n");
        try std.json.Stringify.value(.{ .child_id = result.child_id, .work_id = result.work_id, .output = prepared.model_output }, .{}, &text.writer);
        try deliveries.append(arena, .{
            .id = try childDeliveryId(arena, result.child_id, result.work_id),
            .text = text.written(),
            .ack = .{
                .child_id = result.child_id,
                .target_session_id = child_host.root_id,
                .delivery_id = result.work_id,
                .through_sequence = 0,
                .start_offset = 0,
                .total_bytes = result.body.len,
            },
        });
    }
    if (deliveries.items.len == 0) return null;
    return .{ .deliveries = deliveries.items };
}

fn childDeliveryId(arena: Allocator, child_id: []const u8, work_id: []const u8) ![]const u8 {
    const readable = try std.fmt.allocPrint(arena, "child_result:{s}:{s}:0", .{ child_id, work_id });
    if (readable.len <= types.ConversationIdentity.max_bytes and std.unicode.utf8ValidateSlice(readable)) return readable;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(readable, &digest, .{});
    return std.fmt.allocPrint(arena, "child_result:{s}", .{std.fmt.bytesToHex(digest, .lower)});
}

fn acknowledgeSubagentContext(raw_ctx: *anyopaque, _: Allocator, acknowledgements: []const agent_runtime.ParentTurnDeliveryAck) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const child_host = ctx.state.dispatch_subagent_host orelse return;
    if (!std.mem.eql(u8, ctx.session_id, child_host.root_id)) return;
    for (acknowledgements) |ack| {
        if (std.mem.eql(u8, ack.target_session_id, child_host.root_id)) child_host.acknowledgeYielded(null, ack.child_id, ack.delivery_id);
    }
}

fn appendRuntimeContext(raw_ctx: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.state.cfg.context_registry.appendDefaultTransient(transientContextInput(ctx), arena, messages);
}

fn turnRuntimeContext(raw_ctx: *anyopaque, arena: Allocator) !?[]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return ctx.state.cfg.context_registry.defaultTurnContext(transientContextInput(ctx), arena);
}

fn appendStaticContext(raw_ctx: *anyopaque, arena: Allocator, project_context: ?[]const u8, messages: *std.ArrayList(ChatMessage)) !void {
    try appendModelStaticContext(@ptrCast(@alignCast(raw_ctx)), arena, project_context, messages, null);
}

/// Same model-visible static context as an ordinary root request, without
/// advancing the host MCP baseline or publishing host notices. A catalog
/// change reaches only the capture's own pinned prefix.
fn captureStaticContext(raw_ctx: *anyopaque, arena: Allocator, project_context: ?[]const u8, messages: *std.ArrayList(ChatMessage), capture_agent: *agent_runtime.Agent) !void {
    try appendModelStaticContext(@ptrCast(@alignCast(raw_ctx)), arena, project_context, messages, capture_agent);
}

fn appendModelStaticContext(ctx: *AcpContext, arena: Allocator, project_context: ?[]const u8, messages: *std.ArrayList(ChatMessage), capture_agent: ?*agent_runtime.Agent) !void {
    try ctx.state.cfg.context_registry.appendDefaultStatic(.{
        .project_context = project_context orelse ctx.modelVisibleProjectContext(),
    }, arena, messages);
    if (ctx.state.cfg.browser_terminal) {
        try messages.append(arena, .{ .role = .system, .content = browser_capabilities.model_context });
    }
    if (ctx.state.cfg.minimal_kernel) return;
    const active_session = ctx.activeSession();
    var snapshot = if (active_session) |session|
        if (session.mcp) |mcp|
            try mcp.snapshotModelCatalog(arena, session.permission_rules, false)
        else
            try mcp_model_catalog.Snapshot.empty(arena)
    else
        try mcp_model_catalog.Snapshot.empty(arena);
    defer snapshot.deinit(arena);
    if (capture_agent) |agent| {
        if (try peekMcpChangeNotice(&ctx.state.mcp_catalog_baseline, arena, snapshot.servers)) |notice| {
            if (agent.prefixIsPinned()) {
                var id_buf: [64]u8 = undefined;
                _ = try agent.recordHostReminder(.mcp, notice, try mcpReminderId(&id_buf, notice));
            }
        }
    } else if (try ctx.state.mcp_catalog_baseline.observe(arena, ctx.state.alloc, snapshot.servers)) |notice| {
        try recordMcpChangeReminder(ctx, notice);
    }
    // No configured servers: the empty listing carries no usable capability.
    if (snapshot.servers.len == 0) return;
    const section = try mcp_model_catalog.render(arena, snapshot);
    if (section.text.len > 0) {
        try messages.append(arena, .{ .role = .system, .content = section.text });
    }
    if (capture_agent == null) if (section.notice) |notice| try pushContextNotice(@ptrCast(ctx), notice);
}

/// Renders the change a later root would report, leaving the baseline as is.
fn peekMcpChangeNotice(baseline: *mcp_model_catalog.Baseline, arena: Allocator, current: []const mcp_model_catalog.ServerSummary) !?[]u8 {
    for (current) |server_summary| if (server_summary.availability == .discovering) return null;
    baseline.mutex.lockUncancelable(io_mod.getIo());
    defer baseline.mutex.unlock(io_mod.getIo());
    const entries = baseline.entries orelse return null;
    return mcp_model_catalog.renderChangeNotice(arena, entries, current);
}

/// Bounded reminder identity for an MCP catalog change. The notice itself can
/// exceed the conversation identity limit, so it never doubles as the id.
fn mcpReminderId(buf: *[64]u8, notice: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "mcp_servers:{d}:{x}", .{ io_mod.milliTimestamp(), std.hash.Wyhash.hash(0, notice) });
}

test "MCP change reminder ids stay valid conversation identities for long notices" {
    const notice = "MCP servers changed since earlier in this session:\n" ++ ("  server: ready -> unavailable (12 tools)\n" ** 16);
    try std.testing.expect(notice.len > types.ConversationIdentity.max_bytes);
    try std.testing.expect(types.ConversationIdentity.invalidReason(notice) != null);
    var buf: [64]u8 = undefined;
    const id = try mcpReminderId(&buf, notice);
    try std.testing.expect(std.mem.startsWith(u8, id, "mcp_servers:"));
    try std.testing.expectEqual(@as(?types.ConversationIdentity.Failure, null), types.ConversationIdentity.invalidReason(id));
}

fn recordMcpChangeReminder(ctx: *AcpContext, notice: []const u8) !void {
    var id_buf: [64]u8 = undefined;
    const id = try mcpReminderId(&id_buf, notice);
    const roots: ?*background.Runtime = if (ctx.root) |root| root.runtime else if (ctx.state.command_host) |host| &host.backgrounds else null;
    if (roots) |runtime| {
        const canonical = runtime.binding orelse return;
        const foreground_exists = runtime.foreground() != null;
        canonical.write_mutex.lockUncancelable(io_mod.getIo());
        const existing_context = canonical.session.agent.prefixIsPinned() or canonical.session.agent.history.items.len != 0;
        canonical.write_mutex.unlock(io_mod.getIo());
        if (foreground_exists or existing_context) {
            _ = try runtime.recordForegroundOrNextReminder(.mcp, notice, id);
        }
        return;
    }
    const session = ctx.activeSession() orelse return;
    if (session.session_rt.agent.prefixIsPinned() or session.session_rt.agent.history.items.len != 0) {
        _ = try session.session_rt.agent.recordHostReminder(.mcp, notice, id);
    }
}

fn snapshotMcpDefinition(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.snapshotMcpDefinition(ctx.toolContext(), arena, name, known);
}

fn validateToolCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.activeSession()) |session| {
        const mode = ctx.captured_mode orelse session.mode;
        if (try ctx.state.cfg.mode_registry.toolPolicyDeniedJson(arena, tool_call_presentation.activeToolSet(ctx.state, ctx.clientCapabilities().orchestration), mode, call.name)) |reason| {
            return .{ .failure = reason };
        }
    }
    return tool_runtime.validateToolCall(ctx.toolContext(), arena, call);
}

fn checkToolAvailability(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.checkToolAvailability(ctx.toolContext(), arena, call);
}

fn allowsSpeculation(raw_ctx: *anyopaque, request: agent_runtime.ToolExecutionRequest) bool {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.activeSession() orelse return false;
    const mode = ctx.captured_mode orelse session.mode;
    const active_tools = tool_call_presentation.activeToolSet(ctx.state, ctx.clientCapabilities().orchestration);
    if ((ctx.state.cfg.mode_registry.toolPolicyDeniedJson(request.call_allocator, active_tools, mode, request.call.name) catch return false) != null) return false;
    return tool_runtime.allowsSpeculation(ctx.toolContext(), request);
}

fn prepareSkillCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, locations: ?*const skill_contract.Locations) !skill_contract.CallPreparation {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_runtime.prepareSkillCall(ctx.toolContext(), arena, call, locations);
}

fn requestPreparedFileMutationPermissionOutcomeForRuntime(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(ctx.toolContext(), advertised_dynamic_tool_names);
    tool_ctx.permission_review_turn = review_turn;
    const admission = tool_ctx.admissionInputWithLiveAuthority(live_authority);
    return tool_admission.requestPreparedFileMutationPermissionOutcome(
        admission,
        arena,
        call,
        prepared,
        permission_mode,
        local_grants,
    );
}

fn requestToolPermissionOutcomeWithRequest(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(ctx.toolContext(), advertised_dynamic_tool_names);
    tool_ctx.permission_review_turn = review_turn;
    tool_ctx.mcp_review_schema_json = mcp_review_schema_json;
    const admission = tool_ctx.admissionInputWithLiveAuthority(live_authority);
    return if (revalidation) |request| switch (request) {
        .action => |action| tool_admission.revalidateLiveActionPermissionOutcome(
            admission,
            arena,
            call,
            permission_mode,
            local_grants,
            action.authority,
            action.human_approval,
        ),
    } else tool_admission.requestPermissionOutcome(
        admission,
        arena,
        call,
        permission_mode,
        local_grants,
    );
}

fn requestAcpPermission(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    request: permission_request.PermissionRequest,
    call: ToolCall,
    review: ?*const diff_mod.FileReview,
    _: ?[]const PermissionGrant,
) anyerror!permission_request.OwnedPermissionResponse {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.interactionBroker()) |broker| {
        var rooted_request = request;
        if (request.origin == .active_session) {
            if (ctx.root) |root| {
                rooted_request.root_turn_id = root.owner.id;
                rooted_request.root_request = @import("../../shared/text_utils.zig").utf8PrefixByBytes(root.owner.request, permission_request.max_root_request_bytes);
            } else if (rooted_request.root_request == null) if (ctx.root_request) |text| {
                rooted_request.root_request = @import("../../shared/text_utils.zig").utf8PrefixByBytes(text, permission_request.max_root_request_bytes);
            };
        }
        const cancel_flag = if (ctx.activeSession()) |session| &session.cancel_flag else null;
        const response = try broker.requestPermission(alloc, rooted_request, call, review, .{ .kind = if (ctx.backgrounded()) .background else .root }, cancel_flag);
        recordCrewApproval(ctx, rooted_request, response.decision);
        return response;
    }

    var validated_arguments: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&validated_arguments);
    try writeValidatedToolArguments(alloc, &validated_arguments.writer, call.arguments_json);

    const request_id = server.beginPermissionRequest(ctx.state, ctx.outboundTarget()) orelse return error.PermissionRequestAlreadyPending;
    errdefer {
        server.cancelOutboundRequest(ctx.state, request_id);
        _ = server.awaitPermissionDecision(ctx.state, request_id);
    }

    var pending_arena = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(pending_arena);
    const tool_call_id = try ctx.sendToolCallPending(pending_arena.allocator(), call);

    var params: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&params);
    try params.writer.writeAll("{\"sessionId\":");
    try jsonrpc.writeJsonStr(ctx.session_id, &params.writer);
    try params.writer.writeAll(",\"toolCall\":{\"toolCallId\":");
    try jsonrpc.writeJsonStr(tool_call_id, &params.writer);
    try params.writer.writeAll(",\"name\":");
    try jsonrpc.writeJsonStr(tool_call_presentation.acpToolName(call.name), &params.writer);
    try params.writer.writeAll(",\"title\":");
    try jsonrpc.writeJsonStr(request.label, &params.writer);
    try params.writer.writeAll(",\"kind\":");
    try jsonrpc.writeJsonStr(tool_call_presentation.mapToolKind(call.name).jsonString(), &params.writer);
    try params.writer.writeAll(",\"status\":\"pending\",\"rawInput\":");
    try params.writer.writeAll(validated_arguments.written());
    try params.writer.writeAll("},\"options\":[");
    try writePermissionOptions(&params.writer, ctx.state.locale, request.confirmation_only);
    try params.writer.writeAll("]}");

    try ctx.rpcWriter().writeRequest(
        alloc,
        .{ .integer = @intCast(request_id) },
        "session/request_permission",
        params.writer.buffered(),
    );
    const decision = try awaitRootPermissionDecision(ctx, request_id);
    recordCrewApproval(ctx, request, decision);
    return permission_request.OwnedPermissionResponse.init(alloc, decision, null);
}

fn recordCrewApproval(ctx: *AcpContext, request: permission_request.PermissionRequest, decision: types.ToolPermissionDecision) void {
    if (decision != .once and decision != .always) return;
    if (request.origin != .active_session or ctx.backgrounded()) return;
    const host = ctx.state.command_host orelse return;
    const root_id = if (ctx.root) |root| root.owner.id else ctx.active_turn_id;
    if (host.backgrounds.coordinator.foregroundId() != root_id) return;
    host.crew.approvalGranted(request.id, request.label);
    host.requestMaintenance();
}

fn awaitRootPermissionDecision(ctx: *AcpContext, request_id: u64) !types.ToolPermissionDecision {
    if (comptime host_target.is_wasm) return server.awaitPermissionDecision(ctx.state, request_id);
    const root = ctx.root orelse return server.awaitPermissionDecision(ctx.state, request_id);
    const Wait = union(enum) { decision: types.ToolPermissionDecision, cancelled: anyerror!void };
    var buffer: [2]Wait = undefined;
    var select: std.Io.Select(Wait) = .init(io_mod.getIo(), &buffer);
    try select.concurrent(.decision, server.awaitPermissionDecision, .{ ctx.state, request_id });
    defer {
        server.cancelOutboundRequest(ctx.state, request_id);
        while (select.cancel()) |_| {}
    }
    try select.concurrent(.cancelled, waitForAcpElicitationCancellation, .{ @as(?*const std.atomic.Value(bool), &root.state.cancel_flag), @as(?*const std.atomic.Value(bool), null) });
    return switch (try select.await()) {
        .decision => |decision| decision,
        .cancelled => .deny,
    };
}

fn writeValidatedToolArguments(alloc: Allocator, writer: *std.Io.Writer, arguments_json: []const u8) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch
        return error.InvalidToolArgumentsJson;
    defer parsed.deinit();
    try std.json.Stringify.value(parsed.value, .{}, writer);
}

fn writePermissionOptions(writer: *std.Io.Writer, locale: i18n.Locale, confirmation_only: bool) !void {
    try writePermissionOption(writer, "allow_once", i18n.acp.text(locale, .allow_once), "allow_once");
    if (!confirmation_only) {
        try writer.writeByte(',');
        try writePermissionOption(writer, "allow_always", i18n.acp.text(locale, .allow_session), "allow_always");
    }
    try writer.writeByte(',');
    try writePermissionOption(writer, "reject_once", i18n.acp.text(locale, .reject), "reject_once");
}

fn writePermissionOption(
    writer: *std.Io.Writer,
    option_id: []const u8,
    name: []const u8,
    kind: []const u8,
) !void {
    try writer.writeAll("{\"optionId\":");
    try jsonrpc.writeJsonStr(option_id, writer);
    try writer.writeAll(",\"name\":");
    try jsonrpc.writeJsonStr(name, writer);
    try writer.writeAll(",\"kind\":");
    try jsonrpc.writeJsonStr(kind, writer);
    try writer.writeByte('}');
}

fn describeToolAction(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.formatPlainAction(arena, .{
        .locale = ctx.state.locale,
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = lifecycleDynamicMcpToolAvailable(ctx, call.name, advertised_dynamic_tool_names),
    });
}

fn resolveToolActionDisplayTarget(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.resolveTerminalDisplayTarget(
        arena,
        ctx.state.locale,
        ctx.toolRegistry(),
        ctx.state.workspace_root,
        &ctx.state.terminal_client,
        ctx.state.managedExecutions(),
        call,
    );
}

fn resolveToolActionReflowTarget(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    return tool_presentation.resolveTerminalDisplayTargetBounded(
        arena,
        ctx.state.locale,
        ctx.toolRegistry(),
        ctx.state.workspace_root,
        &ctx.state.terminal_client,
        ctx.state.managedExecutions(),
        call,
        tool_presentation.max_run_command_reflow_bytes,
    );
}

fn describeToolActionCompleted(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, ctx.state.locale, call, .completed)) |line| return line;
    return tool_presentation.formatPlainAction(arena, .{
        .locale = ctx.state.locale,
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = lifecycleDynamicMcpToolAvailable(ctx, call.name, advertised_dynamic_tool_names),
    });
}

fn describeToolActionDenied(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.formatSubagentPlainAction(arena, ctx.state.locale, call, .{ .stopped = label })) |line| return line;
    const action = try tool_presentation.formatPlainAction(arena, .{
        .locale = ctx.state.locale,
        .tool_registry = ctx.toolRegistry(),
        .call = call,
        .display_target = display_target,
        .is_available_dynamic_mcp_tool = lifecycleDynamicMcpToolAvailable(ctx, call.name, advertised_dynamic_tool_names),
    });
    return std.fmt.allocPrint(arena, "{s}: {s}", .{ label, action });
}

fn lifecycleDynamicMcpToolAvailable(ctx: *AcpContext, name: []const u8, advertised_dynamic_tool_names: []const []const u8) bool {
    if (comptime host_target.is_wasm) return false;
    return tool_presentation.dynamicMcpToolAvailable(ctx.toolRegistry(), name, advertised_dynamic_tool_names, @ptrCast(ctx), mcpHasTool, .unrestricted);
}

fn permissionTargetForCall(raw_ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const tool_ctx = tool_runtime.withAdvertisedDynamicToolNames(
        ctx.toolContext(),
        advertised_dynamic_tool_names,
    );
    return tool_admission.permissionTargetForCall(tool_ctx.admissionInput(), arena, call);
}

fn executeToolCall(
    raw_ctx: *anyopaque,
    request: agent_runtime.ToolExecutionRequest,
) !ToolExecutionResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (request.speculation_cancel != null) {
        var worker_request = request;
        worker_request.permission_mode = snapshotRootPermissionMode(raw_ctx);
        return tool_runtime.executeToolCallAuthorized(ctx.toolContext(), worker_request);
    }

    const acp_id = if (try tool_presentation.isSubagentWait(request.call_allocator, request.call.name, request.call.arguments_json))
        null
    else
        try ctx.sendToolCallPending(request.call_allocator, request.call);
    if (acp_id) |id| try ctx.sendToolCallProgressText(id, null);

    var tool_ctx = ctx.toolContext();
    var elicitation_responder = AcpElicitationResponderContext{
        .acp = ctx,
        .tool_call_id = acp_id orelse request.call.id,
        .operation_cancel_flag = tool_ctx.cancel_flag,
    };
    defer elicitation_responder.deinit();
    tool_ctx.mcp_input_responder = elicitation_responder.responder();
    tool_ctx.root_user_intent_context = request.root_user_intent_context;
    tool_ctx.root_user_messages = request.root_user_messages;
    tool_ctx.root_user_evidence_complete = request.root_user_evidence_complete;
    var progress_ctx = AcpWebSearchProgressContext{ .ctx = ctx, .tool_call_id = acp_id orelse request.call.id };
    tool_ctx.web_search_progress_ctx = @ptrCast(&progress_ctx);
    tool_ctx.on_web_search_progress = onWebSearchProgress;
    var fetch_progress_ctx = AcpWebFetchProgressContext{ .ctx = ctx, .tool_call_id = acp_id orelse request.call.id };
    tool_ctx.web_fetch_progress_ctx = @ptrCast(&fetch_progress_ctx);
    tool_ctx.on_web_fetch_progress = onWebFetchProgress;
    tool_ctx.session_grants = request.session_grants;
    tool_ctx.advertised_dynamic_tool_names = request.advertised_dynamic_tool_names;
    tool_ctx.max_tool_result_bytes = request.max_tool_result_bytes;
    const result = (if (comptime host_target.is_wasm)
        tool_runtime.executeHostToolCallAuthorized(tool_ctx, request)
    else
        tool_runtime.executeToolCallAuthorized(tool_ctx, request)) catch |err| {
        const id = acp_id orelse return err;
        const err_text = try tool_result_errors.formatToolExecutionErrorJson(
            request.result_allocator,
            request.call.name,
            err,
        );
        ctx.sendToolCallError(id, err_text) catch |send_err| {
            telemetry.log(.warn, "acp", .{ .turn_id = ctx.active_turn_id }, "tool error publication failed call_id={s} err={s}", .{ id, @errorName(send_err) });
        };
        return err;
    };

    return if (acp_id) |id| completeToolCallTransport(ctx, request.call, id, result) else result;
}

fn completeToolCallTransport(
    ctx: *AcpContext,
    call: ToolCall,
    acp_id: []const u8,
    result: ToolExecutionResult,
) Allocator.Error!ToolExecutionResult {
    const output_text = try tool_call_presentation.toolUpdateContentText(ctx.state.locale, result.status == .failure, result.model_output);
    if (result.status == .failure) {
        ctx.sendToolCallErrorWithCommandResult(
            acp_id,
            output_text,
            result.command_result_json,
        ) catch |err| {
            telemetry.log(.warn, "acp", .{ .turn_id = ctx.active_turn_id }, "tool error publication failed call_id={s} err={s}", .{ acp_id, @errorName(err) });
        };
        return result;
    }
    if (file_mutation_contract.isToolName(call.name) and
        result.committed_file_handoff != null)
    {
        var deferred = result;
        deferred.deferred_tool_completion = .{
            .transport_id = acp_id,
            .content_text = output_text,
            .command_result_json = result.command_result_json,
        };
        return deferred;
    }
    ctx.sendToolCallCompletedWithCommandResult(
        acp_id,
        output_text,
        result.command_result_json,
    ) catch |err| {
        telemetry.log(.warn, "acp", .{ .turn_id = ctx.active_turn_id }, "tool completion publication failed call_id={s} err={s}", .{ acp_id, @errorName(err) });
    };
    return result;
}

fn publishCommittedFileHandoff(
    raw_ctx: *anyopaque,
    handoff: file_mutation.CommittedFileHandoff,
) agent_runtime.SecondaryPublicationReport {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (comptime !host_target.is_wasm) if (ctx.root) |root| {
        const additions = std.math.cast(u32, handoff.preview.additions);
        const deletions = std.math.cast(u32, handoff.preview.deletions);
        if (additions == null or deletions == null) {
            telemetry.log(.err, "acp", root.telemetry_context, "committed file observation failed err={s}", .{@errorName(error.InvalidParams)});
            return .{ .diff = .failed, .tracker = publishCommittedTracker(ctx, handoff) };
        }
        ctx.state.side_services.observe(.{
            .turn_id = root.owner.id,
            .at_ms = io_mod.milliTimestamp(),
            .telemetry_ctx = root.telemetry_context,
            .payload = .{ .file_committed = .{ .path = handoff.tracker.raw_path, .additions = additions.?, .deletions = deletions.? } },
        });
    };
    return .{ .diff = .skipped, .tracker = publishCommittedTracker(ctx, handoff) };
}

fn publishCommittedTracker(ctx: *AcpContext, handoff: file_mutation.CommittedFileHandoff) agent_runtime.SecondarySinkOutcome {
    ctx.committed_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.committed_mutex.unlock(io_mod.getIo());
    ctx.rememberCommittedFile(handoff.tracker.raw_path) catch |err| {
        telemetry.log(.err, "acp", .{ .session_id = ctx.session_id, .turn_id = ctx.active_turn_id }, "committed file tracking failed err={s}", .{@errorName(err)});
        return .failed;
    };
    const tracker = ctx.state.change_tracker orelse return if (ctx.committed != null) .published else .skipped;
    const alloc = std.heap.c_allocator;
    const path = alloc.dupe(u8, handoff.tracker.raw_path) catch return .failed;
    const previous = if (handoff.tracker.previous_content) |content| alloc.dupe(u8, content) catch {
        alloc.free(path);
        return .failed;
    } else null;
    tracker.pushOperation(alloc, .{
        .kind = switch (handoff.tracker.kind) {
            .write => .write,
            .edit => .edit,
        },
        .path = path,
        .previous_content = previous,
        .timestamp_ms = handoff.tracker.committed_at_ms,
    }) catch {
        alloc.free(path);
        if (previous) |content| alloc.free(content);
        return .failed;
    };
    return .published;
}

fn publishDeferredToolCompletion(
    raw_ctx: *anyopaque,
    completion: agent_runtime.DeferredToolCompletion,
) agent_runtime.TransportPublicationOutcome {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.sendToolCallCompletedWithCommandResult(
        completion.transport_id,
        completion.content_text,
        completion.command_result_json,
    ) catch |err| {
        telemetry.log(
            .warn,
            "acp",
            .{ .turn_id = ctx.active_turn_id },
            "deferred ACP completion publication failed call_id={s} err={s}",
            .{ completion.transport_id, @errorName(err) },
        );
        return .failed;
    };
    return .published;
}

const AcpWebSearchProgressContext = struct {
    ctx: *AcpContext,
    tool_call_id: []const u8,
};

const AcpWebFetchProgressContext = struct {
    ctx: *AcpContext,
    tool_call_id: []const u8,
};

fn onWebSearchProgress(raw_ctx: *anyopaque, _: []const u8, progress: types.WebSearchProgress) !void {
    const progress_ctx: *AcpWebSearchProgressContext = @ptrCast(@alignCast(raw_ctx));
    try progress_ctx.ctx.sendWebSearchProgress(progress_ctx.tool_call_id, progress);
}

fn onWebFetchProgress(raw_ctx: *anyopaque, _: []const u8, progress: types.WebFetchProgress) !void {
    const progress_ctx: *AcpWebFetchProgressContext = @ptrCast(@alignCast(raw_ctx));
    try progress_ctx.ctx.sendWebFetchProgress(progress_ctx.tool_call_id, progress);
}

fn writeWebSearchProgressUpdate(alloc: Allocator, locale: i18n.Locale, writer: *std.Io.Writer, tool_call_id: []const u8, progress: types.WebSearchProgress) !void {
    const text = try tool_presentation.formatWebSearchProgressPlain(alloc, locale, progress);
    defer mem_utils.free(alloc, text);
    try acp_types.writeToolCallUpdate(writer, tool_call_id, .in_progress, text);
}

fn writeWebFetchProgressUpdate(alloc: Allocator, locale: i18n.Locale, writer: *std.Io.Writer, tool_call_id: []const u8, progress: types.WebFetchProgress) !void {
    const text = try tool_presentation.formatWebFetchProgressPlain(alloc, locale, progress);
    defer mem_utils.free(alloc, text);
    try acp_types.writeToolCallUpdate(writer, tool_call_id, .in_progress, text);
}

fn recordToolCallFailed(
    raw_ctx: *anyopaque,
    arena: Allocator,
    call: ToolCall,
    model_output: []const u8,
    command_result_json: ?[]const u8,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (try tool_presentation.isSubagentWait(arena, call.name, call.arguments_json)) return;
    const acp_id = try ctx.sendToolCallPending(arena, call);
    try ctx.sendToolCallErrorWithCommandResult(
        acp_id,
        try tool_call_presentation.toolUpdateContentText(ctx.state.locale, true, model_output),
        command_result_json,
    );
}

fn propagateHistoryTurn(raw_ctx: *anyopaque, turn: HistoryTurn) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.activeSession() != null) {
        try ctx.persistHistory(turn);
    }
}

fn persistAcpHistoryTurn(
    alloc: Allocator,
    session: *session_host.State,
    turn: HistoryTurn,
    current_prompt_input: ?*ParsedPromptInput,
) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    var prepared = try session.session_rt.prepareHistoryEntry(alloc, turn);
    var prepared_owned = true;
    defer if (prepared_owned) types.freeHistoryTurn(alloc, prepared);
    if (comptime host_target.is_wasm) {
        session.session_rt.commitPreparedHistoryEntry(alloc, prepared);
        prepared_owned = false;
        if (current_prompt_input) |prompt_input| prompt_input.retainImageSnapshots();
        if (session.wasm_state != null) try sessions.commitWasmSessionLocked(alloc, session, null);
        return;
    }
    const writable = if (session.writable) |*value| value else {
        session.session_rt.commitPreparedHistoryEntry(alloc, prepared);
        prepared_owned = false;
        if (current_prompt_input) |prompt_input| prompt_input.retainImageSnapshots();
        return;
    };
    try writable.prepareHistoryTurnForCommit(alloc, &prepared);
    _ = writable.appendEvent(
        alloc,
        .{ .history_turn_committed = .{
            .conversation_language = session.session_rt.languageSnapshot(),
            .total_input_tokens = writable.state.total_input_tokens,
            .total_output_tokens = writable.state.total_output_tokens,
            .turn = prepared,
        } },
        io_mod.milliTimestamp(),
    ) catch |err| {
        if (err == error.SessionPersistenceUncertain) {
            if (current_prompt_input) |input| input.retainImageSnapshots();
        }
        return err;
    };
    session.session_rt.commitPreparedHistoryEntry(alloc, prepared);
    prepared_owned = false;
    if (current_prompt_input) |prompt_input| prompt_input.retainImageSnapshots();
}

fn commitContextCompaction(
    raw_ctx: *anyopaque,
    summary: types.CompactedSummaryHistoryTurn,
    active_prefix: ?types.AssistantHistoryTurn,
    retained_from: ?types.ContextHistoryCut,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.root) |root| {
        errdefer if (root.owner.history_committed and active_prefix != null) if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
        try root.commitCompaction(summary, active_prefix, retained_from);
        if (active_prefix != null) if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
        return;
    }
    const session = ctx.activeSession() orelse return error.SessionPersistenceUnavailable;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const prepared = try session_runtime.prepareCompactedHistory(ctx.alloc, session.session_rt.agent.history.items, summary, retained_from orelse .{ .turns = session_runtime.rawHistoryTurnCount(session.session_rt.agent.history.items) });
    var prepared_owned = true;
    defer if (prepared_owned) types.freeHistoryTurnSlice(ctx.alloc, prepared);
    if (session.writable) |*writable| {
        _ = writable.commitContextCompaction(ctx.alloc, summary, active_prefix, retained_from, io_mod.milliTimestamp()) catch |err| {
            if (err == error.SessionPersistenceUncertain and active_prefix != null) {
                if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
            }
            return err;
        };
        if (active_prefix != null) {
            if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
        }
    }
    if (comptime host_target.is_wasm) {
        if (session.wasm_state) |*base| {
            var next = try base.dupe(ctx.alloc);
            var next_owned = true;
            defer if (next_owned) next.deinit(ctx.alloc);
            const history = try session_runtime.snapshotOwnedContextHistory(ctx.alloc, prepared);
            types.freeHistoryTurnSlice(ctx.alloc, next.history);
            next.history = history;
            const permission_state = try session.session_rt.snapshotPermissionState(ctx.alloc);
            next.permission_state.deinit(ctx.alloc);
            next.permission_state = permission_state;
            next.context_history_start = 0;
            next.conversation_language = session.session_rt.languageSnapshot();
            next.updated_at_ms = io_mod.milliTimestamp();
            const model = try mem_utils.dupe(ctx.alloc, session.model);
            mem_utils.free(ctx.alloc, next.preferences.model);
            next.preferences.model = model;
            next.preferences.provider = session.provider;
            next.preferences.effort = session.effort;
            next.preferences.fast_mode = session.fast_mode;
            const usage = try session.session_rt.usage.snapshot(ctx.alloc);
            if (next.usage) |*old| old.deinit(ctx.alloc);
            next.usage = usage;
            const revision = try @import("../../session/js_host_session_store.zig").commit(ctx.alloc, next, session.wasm_revision);
            if (session.wasm_revision) |old| mem_utils.free(ctx.alloc, old);
            base.deinit(ctx.alloc);
            session.wasm_state = next;
            session.wasm_revision = revision;
            next_owned = false;
            if (active_prefix != null) {
                if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
            }
        }
    }
    session.session_rt.commitCompactedHistory(ctx.alloc, prepared);
    prepared_owned = false;
}

fn setRecoveryCheckpoint(
    raw_ctx: *anyopaque,
    checkpoint: session_codec.RecoveryCheckpoint,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    errdefer |err| if (err == error.SessionPersistenceUncertain or err == error.BackgroundHandoffNeedsRecovery) {
        if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
    };
    if (ctx.root) |root| {
        try root.setRecoveryCheckpoint(checkpoint);
        if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
        return;
    }
    const session = ctx.activeSession() orelse return error.SessionPersistenceUnavailable;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const writable = if (session.writable) |*value| value else return error.SessionPersistenceUnavailable;
    const now_ms = io_mod.milliTimestamp();
    _ = try writable.appendEvent(
        ctx.alloc,
        .{ .recovery_checkpoint_set = .{ .checkpoint = checkpoint } },
        now_ms,
    );
    // The durable checkpoint references the prompt's captured image bytes, so
    // the prompt's deinit must not delete them. A failed turn never reaches
    // the success-path retain, making this the only retain on that path.
    if (ctx.current_prompt_input) |input| input.retainImageSnapshots();
}

fn clearRecoveryCheckpoint(raw_ctx: *anyopaque) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.root) |root| return root.clearRecoveryCheckpoint();
    const session = ctx.activeSession() orelse return error.SessionPersistenceUnavailable;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const writable = if (session.writable) |*value| value else return error.SessionPersistenceUnavailable;
    if (writable.state.recovery_checkpoint == null) return;
    _ = try writable.appendEvent(
        ctx.alloc,
        .{ .recovery_checkpoint_cleared = .{} },
        io_mod.milliTimestamp(),
    );
}

/// Stores grants on the active ACP session without persisting them.
fn retainAcpGrant(raw_ctx: *anyopaque, tool_name: []const u8, target_path: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer ctx.state.subagent_authority_mutex.unlock(io_mod.getIo());
    const canonical = if (ctx.state.active_session) |*active| active else return error.ReadActionAuthorityUnavailable;
    if (!std.mem.eql(u8, canonical.session_id, ctx.session_id)) return error.ReadActionAuthorityUnavailable;
    const session = ctx.activeSession() orelse return error.ReadActionAuthorityUnavailable;
    if (!std.mem.eql(u8, session.session_id, ctx.session_id)) return error.ReadActionAuthorityUnavailable;
    try canonical.retainGrant(ctx.state.alloc, tool_name, target_path);
    if (session != canonical) try session.retainGrant(ctx.alloc, tool_name, target_path);
}

fn pushEvent(raw_ctx: *anyopaque, event: worker_runtime.WorkerEvent) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    if (event == .credential_refreshed) {
        ctx.state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer ctx.state.subagent_authority_mutex.unlock(io_mod.getIo());
        const canonical = if (ctx.state.active_session) |*active| active else return error.ReadActionAuthorityUnavailable;
        if (!std.mem.eql(u8, canonical.session_id, ctx.session_id)) return error.ReadActionAuthorityUnavailable;
        var credential = try event.credential_refreshed.clone(ctx.state.alloc);
        defer credential.deinit(ctx.state.alloc);
        server.adoptServerCredential(ctx.state, &credential);
        return;
    }
    try ctx.emitOutput(event);
    switch (event) {
        .clear_route_recovery_status => try ctx.clearModelRecoveryStatus(),
        else => {},
    }
}

fn pushRouteRecoveryStatus(
    raw_ctx: *anyopaque,
    status: types.RouteRecoveryStatus,
) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.emitOutput(.{ .route_recovery_status = status });
    try ctx.sendModelRecoveryStatus(status);
}

fn pushText(raw_ctx: *anyopaque, emission: agent_runtime.TextEmission) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const text, const message_id = switch (emission) {
        .assistant_started => {
            ctx.message_kind = null;
            return;
        },
        .assistant_source => |text| blk: {
            if (ctx.root) |root| ctx.state.side_services.observe(.{ .turn_id = root.owner.id, .at_ms = io_mod.milliTimestamp(), .telemetry_ctx = root.telemetry_context, .payload = .{ .assistant_text = .{ .text = text } } });
            break :blk .{ text, ctx.assistantMessageId() };
        },
        .assistant_rendered => return,
        .assistant_restarted => |text| .{ text, ctx.operationalMessageId() },
        .operational => |text| .{ text, ctx.operationalMessageId() },
    };
    if (text.len == 0) return;
    try ctx.sendAgentText(message_id, text);
    if (ctx.root != null or ctx.state.output_event_fn != null) {
        if (@import("../../agent/root_turn_events.zig").sourceEvent(emission)) |event| try ctx.emitOutput(event);
    }
}

fn pushReasoningDelta(raw_ctx: *anyopaque, delta: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var update: std.Io.Writer.Allocating = .init(ctx.alloc);
    defer mem_utils.deinitWriter(&update);
    try acp_types.writeAgentThoughtChunk(&update.writer, delta);
    try ctx.sendUpdate(update.written());
}

fn pushToolLifecycle(raw_ctx: *anyopaque, event: types.ToolLifecycleEvent) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    var timed = event;
    switch (timed) {
        .authoritative_started => |*started| {
            var metadata = started.presentation orelse types.ToolPresentation{};
            if (metadata.started_at_ms == null) metadata.started_at_ms = io_mod.milliTimestamp();
            started.presentation = metadata;
        },
        .terminal => |*terminal| {
            var metadata = terminal.presentation orelse types.ToolPresentation{};
            if (metadata.finished_at_ms == null) metadata.finished_at_ms = io_mod.milliTimestamp();
            terminal.presentation = metadata;
        },
        else => {},
    }
    if (ctx.root) |root| ctx.state.side_services.toolLifecycle(root, timed);
    try ctx.emitOutput(.{ .tool_lifecycle = timed });
    switch (event) {
        .provisional => |provisional| {
            const tool_name = provisional.tool_name orelse return;
            if (!tool_presentation.isProviderSearchAlias(tool_name)) return;
            var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
            defer mem_utils.deinit_arena(arena_state);
            _ = try ctx.sendToolCallPending(arena_state.allocator(), .{
                .id = provisional.id.call_id,
                .name = tool_name,
                .arguments_json = "{}",
                .provenance = .provider_executed,
            });
        },
        .authoritative_started => |started| {
            if (try tool_presentation.isSubagentWait(ctx.alloc, started.tool_name, started.arguments_json orelse "")) return;
            var arena_state = std.heap.ArenaAllocator.init(ctx.alloc);
            defer mem_utils.deinit_arena(arena_state);
            _ = try ctx.sendToolCallPending(arena_state.allocator(), .{
                .id = started.id.call_id,
                .name = started.tool_name,
                .arguments_json = started.arguments_json orelse "{}",
            });
        },
        .terminal => |terminal| try ctx.sendProviderTerminal(terminal.id.call_id, terminal.outcome, terminal.result),
        .progress, .turn_finished => {},
    }
}

fn pushSystemNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.sendAgentText(ctx.operationalMessageId(), text);
    if (ctx.root != null) try ctx.emitOutput(.{ .semantic_notice = .{ .topic = "system", .tone = .information, .body = .{ .literal = text } } });
}

fn pushInteractiveNotice(raw_ctx: *anyopaque, notice: types.SemanticNotice) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const text = if (notice.body == .literal) notice.body.literal else try notice.body.render(ctx.alloc, ctx.state.locale);
    defer if (notice.body != .literal) ctx.alloc.free(text);
    try ctx.sendAgentText(ctx.operationalMessageId(), text);
    try ctx.emitOutput(.{ .semantic_notice = notice });
}

/// Main's composer restore: a turn that can never recover hands the typed
/// prompt back. The host owns the draft, so it is a root output event.
fn restoreFailedPrompt(raw_ctx: *anyopaque, prompt: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    try ctx.emitOutput(.{ .restore_failed_prompt = @constCast(prompt) });
}

fn pushContextNotice(raw_ctx: *anyopaque, text: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*active| active else return;
    if (!try session.session_rt.claimContextNotice(ctx.alloc, text)) return;
    try ctx.sendAgentText(ctx.operationalMessageId(), text);
    if (ctx.root == null) return;
    const body = try types.renderContextNoticeBody(ctx.alloc, text);
    defer mem_utils.free(ctx.alloc, body);
    try ctx.emitOutput(.{ .semantic_notice = .{ .topic = "context", .tone = .warning, .body = .{ .literal = body }, .visibility = .full_only } });
}

fn pushSkillDiscoveryNotice(raw_ctx: *anyopaque, notice: skill_contract.DiscoveryNotice) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = if (ctx.state.active_session) |*active| active else return;
    const retain = try session.session_rt.claimContextNotice(ctx.alloc, notice.canonical_text);
    const deliver = !ctx.backgrounded() and try session.session_rt.claimAcpContextNotice(ctx.alloc, notice.canonical_text);
    if (!retain and !deliver) return;
    const selected = ctx.state.locale;
    const display = if (selected == .en) notice.canonical_text else try skill_presentation.renderDiscoveryNotice(ctx.alloc, selected, notice, .{ .session_id = session.session_id });
    defer if (selected != .en) mem_utils.free(ctx.alloc, display);
    if (deliver) try ctx.sendAgentText(ctx.operationalMessageId(), display);
    if (retain and ctx.root != null) try ctx.emitOutput(.{ .semantic_notice = .{ .topic = "context", .tone = .warning, .body = .{ .literal = display }, .visibility = .full_only } });
}

fn pushDiffBlock(raw_ctx: *anyopaque, payload: agent_runtime.DiffEntryPayload) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    if (ctx.root != null) {
        try ctx.emitOutput(.{ .diff_block = payload });
        try ctx.sendAgentText(ctx.operationalMessageId(), payload.preview);
    } else {
        try pushText(raw_ctx, .{ .operational = payload.preview });
    }
}

fn pushCommandOutputComplete(raw_ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    if (ctx.root != null) try ctx.emitOutput(.{ .command_output_complete = lifecycle_id });
}

fn pushHttpError(raw_ctx: *anyopaque, arena: Allocator, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource, request_path: ?[]const u8) !?localized_text.LocalizedText {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const message = try httpStatusText(arena, status, detail, credential_source, request_path);
    errdefer message.deinit(arena);
    try ctx.emitOutput(.{ .api_status_text = message });
    const rendered = try message.render(ctx.alloc, ctx.state.locale);
    defer ctx.alloc.free(rendered);
    try ctx.sendAgentText(ctx.operationalMessageId(), rendered);
    if (ctx.root != null) return message;
    message.deinit(arena);
    return null;
}

fn httpStatusText(alloc: Allocator, status: std.http.Status, detail: []const u8, source: ?types.CredentialSource, request_path: ?[]const u8) !localized_text.LocalizedText {
    if (auth_runtime.FailureSnapshot.fromHttp(status, source)) |failure| {
        const source_label = localized_text.text(.app_runtime, switch (failure.source) {
            .host_managed => "auth_source_host",
            .configured => "auth_source_configured",
        });
        const args = [_]localized_text.Arg{.{ .text = source_label }};
        const message = localized_text.format(.app_runtime, switch (failure.reason) {
            .credential_refresh_failed => "auth_refresh_failed",
            .http_unauthorized => "auth_failed",
        }, &args);
        var suffix_buffer: [32]u8 = undefined;
        const suffix = if (failure.http_status) |http_status| try std.fmt.bufPrint(&suffix_buffer, "  HTTP {d}", .{@intFromEnum(http_status)}) else "";
        // Main's TUI appended where to fix the credential after the status.
        const hint = localized_text.text(.app_runtime, switch (failure.source) {
            .host_managed => "host_managed_auth",
            .configured => "check_provider_api_key",
        });
        return (localized_text.LocalizedText{ .concat = &.{ message, .{ .literal = suffix }, .{ .literal = "  " }, hint } }).clone(alloc);
    }
    return @import("../../shared/gateway_error_format.zig").httpErrorTextWithPath(alloc, status, detail, request_path);
}

fn formatToolExecutionError(_: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
    return tool_result_errors.formatToolExecutionErrorJson(arena, tool_name, err);
}

fn onCommandOutputChunk(raw_ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId, stream: command_output_content.Stream, chunk: []const u8) !void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const session = ctx.activeSession() orelse return;
    if (session.cancel_flag.load(.acquire)) return;
    try ctx.emitOutput(.{ .command_output = .{ .lifecycle_id = lifecycle_id, .stream = stream, .text = @constCast(chunk) } });
    const id = lifecycle_id orelse return;
    try ctx.sendToolCallProgressText(id.call_id, chunk);
}

fn onHostedCommandOutputChunk(raw: *anyopaque, lifecycle_id: ?types.ToolLifecycleId, stream: command_output_content.Stream, chunk: []const u8) !void {
    const active: *server.ActivePrompt = @ptrCast(@alignCast(raw));
    const root = active.root orelse return;
    var ctx = AcpContext{
        .alloc = active.alloc,
        .state = active.state,
        .root = root,
        .session_override = &root.state,
        .session_id = root.state.session_id,
        .active_turn_id = root.owner.id,
    };
    return onCommandOutputChunk(&ctx, lifecycle_id, stream, chunk);
}

fn onMcpProgress(raw_ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    ctx.sendToolCallProgressText(lifecycle_id.call_id, text) catch |err| {
        telemetry.log(.warn, "mcp", .{ .turn_id = ctx.active_turn_id }, "failed to publish ACP MCP progress err={s}", .{@errorName(err)});
    };
    // Interactive clients show the server's progress as the running row.
    pushToolLifecycle(raw_ctx, .{ .progress = .{ .id = lifecycle_id, .text = text, .server_progress = true } }) catch |err| {
        telemetry.log(.warn, "mcp", .{ .turn_id = lifecycle_id.turn_id }, "failed to publish MCP tool progress err={s}", .{@errorName(err)});
    };
}

const AcpInputResponse = struct {
    key: []const u8,
    json: []u8,

    fn deinit(self: *AcpInputResponse, alloc: Allocator) void {
        mem_utils.free(alloc, self.json);
        self.* = undefined;
    }
};

fn respondToAcpMcpInput(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    required: tool_mcp_runtime.InputRequired,
) anyerror![]const u8 {
    const responder: *AcpElicitationResponderContext = @ptrCast(@alignCast(raw_ctx));
    const requests = try mrtr.parseRequestJsonForWire(
        alloc,
        required.input_requests_json,
        origin.wire,
        .{},
    );
    defer {
        for (requests) |*request| request.deinit(alloc);
        mem_utils.free(alloc, requests);
    }
    if (requests.len == 0) return error.McpInputRequired;

    const responses = try alloc.alloc(AcpInputResponse, requests.len);
    var response_count: usize = 0;
    errdefer {
        for (responses[0..response_count]) |*response| response.deinit(alloc);
        mem_utils.free(alloc, responses);
    }

    var cancelled = false;
    for (requests) |request| {
        const response_json = if (cancelled)
            try mem_utils.dupe(alloc, "{\"action\":\"cancel\"}")
        else response: {
            const input_request = switch (request.payload) {
                .elicitation_create => |value| value,
                else => return error.McpInputRequired,
            };
            if (!responder.acp.elicitationCapabilities().supports(input_request.mode)) {
                return error.McpInputRequired;
            }
            const direct = try requestAcpElicitation(
                responder,
                alloc,
                origin,
                input_request,
            );
            if (std.mem.eql(u8, direct, "{\"action\":\"cancel\"}")) cancelled = true;
            break :response direct;
        };
        responses[response_count] = .{ .key = request.key, .json = response_json };
        response_count += 1;
    }

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer mem_utils.deinitWriter(&out);
    try out.writer.writeByte('{');
    for (responses, 0..) |response, index| {
        if (index > 0) try out.writer.writeByte(',');
        try std.json.Stringify.value(response.key, .{}, &out.writer);
        try out.writer.writeByte(':');
        try out.writer.writeAll(response.json);
    }
    try out.writer.writeByte('}');
    const result = try out.toOwnedSlice();
    for (responses) |*response| response.deinit(alloc);
    mem_utils.free(alloc, responses);
    return result;
}

fn requestAcpElicitation(
    responder: *AcpElicitationResponderContext,
    alloc: Allocator,
    origin: tool_mcp_runtime.InputOrigin,
    input_request: mcp_elicitation.Request,
) ![]u8 {
    const state = responder.acp.state;
    const outbound_id: ?u64 = if (responder.acp.interactionBroker() == null)
        (try server.beginOutboundRequest(state, .elicitation, responder.acp.outboundTarget())) orelse return error.McpInputRequired
    else
        null;
    var awaiting = outbound_id != null;
    errdefer if (awaiting) {
        server.cancelOutboundRequest(state, outbound_id.?);
        if (server.awaitOutboundResponse(state, outbound_id.?, .elicitation)) |owned| {
            var response = owned;
            response.deinit(state.alloc);
        }
    };

    var id_buffer: [48]u8 = undefined;
    const url_id = if (input_request.mode == .url) url: {
        if (outbound_id) |id| break :url try std.fmt.bufPrint(&id_buffer, "reirin-{d}", .{id});
        var random: [16]u8 = undefined;
        io_mod.getIo().random(&random);
        break :url try std.fmt.bufPrint(&id_buffer, "reirin-{s}", .{std.fmt.bytesToHex(random, .lower)});
    } else null;
    const legacy_source_id = if (origin.wire.isLegacy() and input_request.mode == .url)
        input_request.elicitation_id orelse return error.McpInputRequired
    else
        null;
    var legacy_url_retained = false;
    if (legacy_source_id) |source_id| {
        if (!try server.reserveLegacyUrl(
            state,
            origin,
            source_id,
            url_id.?,
            responder.acp.session_id,
            responder.tool_call_id,
        )) return error.McpInputRequired;
        if (activeMcp(responder.acp)) |runtime| {
            runtime.reconcileLegacyUrlCompletion(
                origin,
                source_id,
                server.legacyUrlCompletionSink(state),
            );
        }
    }
    defer if (legacy_source_id != null and !legacy_url_retained) {
        server.removeLegacyUrl(state, url_id.?);
    };
    const display_message = if (responder.acp.interactionBroker() == null)
        try formatAcpElicitationMessage(alloc, state.locale, origin.server_name, input_request)
    else
        null;
    defer if (display_message) |message| mem_utils.free(alloc, message);
    const params = try mcp_elicitation.projectToAcpCreateParams(
        alloc,
        input_request,
        .{ .session = .{
            .session_id = responder.acp.session_id,
            .tool_call_id = responder.tool_call_id,
        } },
        url_id,
        display_message orelse input_request.message,
        .{},
    );
    defer mem_utils.free(alloc, params);
    const response_json = if (responder.acp.interactionBroker()) |broker| response: {
        // Interactive clients answer forms through the same localized question
        // flow as `reirin ask`: field prompts, compact choices and a review.
        if (input_request.mode == .form) {
            var questioner: BrokerQuestioner = .{
                .broker = broker,
                .route = .{
                    .root_turn_id = if (responder.acp.root) |root| root.owner.id else responder.acp.active_turn_id,
                    .origin = .{ .kind = if (responder.acp.backgrounded()) .background else .root },
                    .tool_call_id = responder.tool_call_id,
                    .publish_resolution = false,
                },
                .operation_cancel_flag = responder.operation_cancel_flag,
            };
            const answer = try mcp_elicitation_interaction.answerForm(
                alloc,
                origin.locale,
                origin.server_name,
                input_request,
                origin.deadline_ms,
                origin.lifecycle_cancel_flag,
                .{ .questioner = questioner.questioner(), .compact_forms = true },
            );
            if (flagSet(origin.lifecycle_cancel_flag) or flagSet(responder.operation_cancel_flag)) {
                mem_utils.free(alloc, answer);
                return error.Cancelled;
            }
            break :response answer;
        }
        var payload = try std.json.parseFromSlice(std.json.Value, alloc, params, .{});
        defer payload.deinit();
        const form_args = [_]localized_text.Arg{
            .{ .string = origin.server_name },
            .{ .string = input_request.message },
        };
        const url_args = [_]localized_text.Arg{
            .{ .string = origin.server_name },
            if (input_request.url_host) |host| .{ .string = host } else .{ .text = localized_text.text(.acp, "unknown_host") },
            .{ .string = input_request.message },
        };
        const title = switch (input_request.mode) {
            .form => localized_text.format(.acp, "elicitation_form", &form_args),
            .url => localized_text.format(.acp, "elicitation_url", &url_args),
            .unknown => return error.McpInputRequired,
        };
        const payload_alloc = payload.arena.allocator();
        try payload.value.object.put(payload_alloc, "message", try localized_text.semanticValue(payload_alloc, title));
        const turn_id = try std.fmt.allocPrint(alloc, "t{d}", .{responder.acp.active_turn_id});
        defer alloc.free(turn_id);
        const interaction_id = try broker.open(.{
            .kind = .elicitation,
            .title = title,
            .turn_id = turn_id,
            .origin = .{ .label = origin.server_name },
            .payload = payload.value,
        });
        defer broker.cancel(null, interaction_id) catch {};
        var answer = awaitBrokerInteraction(
            broker,
            alloc,
            interaction_id,
            origin.deadline_ms,
            origin.lifecycle_cancel_flag,
            responder.operation_cancel_flag,
        ) catch |err| switch (err) {
            error.McpInputTimedOut => return error.Cancelled,
            else => return err,
        };
        defer answer.deinit();
        break :response try std.json.Stringify.valueAlloc(alloc, answer.value.value, .{});
    } else response: {
        try responder.acp.rpcWriter().writeRequest(
            alloc,
            .{ .integer = @intCast(outbound_id.?) },
            "elicitation/create",
            params,
        );

        const maybe_response = try awaitAcpElicitationResponse(
            state,
            outbound_id.?,
            origin,
            responder.operation_cancel_flag,
        );
        awaiting = false;
        var answer = maybe_response orelse return error.Cancelled;
        defer answer.deinit(state.alloc);
        if (answer.cancelled) return error.Cancelled;
        if (answer.error_json != null) return error.McpInputRequired;
        const json = answer.result_json orelse return error.McpInputRequired;
        answer.result_json = null;
        break :response json;
    };
    defer mem_utils.free(if (responder.acp.interactionBroker() != null) alloc else state.alloc, response_json);

    var projected_request = try mcp_elicitation.parseRequest(alloc, .acp, params, .{});
    defer projected_request.deinit(alloc);
    const canonical_response = try mcp_elicitation.canonicalResponse(
        alloc,
        projected_request,
        response_json,
        .{},
    );
    errdefer mem_utils.free(alloc, canonical_response);
    const action = try mcp_elicitation.validateResponse(
        alloc,
        projected_request,
        canonical_response,
        .{},
    );
    var transition_state: mcp_elicitation.RequestState = .pending;
    const live_witness = if (activeMcp(responder.acp)) |runtime|
        runtime.inputIdentityWitness(origin.server_name)
    else
        null;
    const transition = mcp_elicitation.decideTransition(
        transition_state,
        bindingForAcpInput(responder, origin),
        answerBindingForAcpInput(responder, origin, live_witness),
        io_mod.awakeMillis(),
        live_witness != null,
    );
    switch (transition) {
        .consume => transition_state = .consumed,
        .reject => return error.McpInputRequired,
    }
    std.debug.assert(transition_state == .consumed);

    if (input_request.mode == .url and action == .accept) {
        if (legacy_source_id != null) {
            const runtime = activeMcp(responder.acp) orelse return error.McpInputRequired;
            const accept_result = runtime.acceptLegacyUrlCompletion(
                origin,
                url_id.?,
                server.legacyUrlCompletionSink(state),
            ) orelse return error.McpInputRequired;
            if (accept_result == .awaiting_completion) {
                const retained_acp_id = try state.alloc.dupe(u8, url_id.?);
                errdefer state.alloc.free(retained_acp_id);
                try responder.accepted_legacy_urls.append(state.alloc, .{
                    .acp_id = retained_acp_id,
                });
                legacy_url_retained = true;
            }
        } else {
            const retained_id = try state.alloc.dupe(u8, url_id.?);
            errdefer state.alloc.free(retained_id);
            try responder.accepted_url_ids.append(state.alloc, retained_id);
        }
    }
    return canonical_response;
}

/// The caller owns the localized wrapper; MCP-supplied instructions stay intact.
fn formatAcpElicitationMessage(
    alloc: Allocator,
    locale: i18n.Locale,
    server_name: []const u8,
    request: mcp_elicitation.Request,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer mem_utils.deinitWriter(&out);
    switch (request.mode) {
        .form => try i18n.acp.format(&out.writer, locale, .elicitation_form, .{ server_name, request.message }),
        .url => try i18n.acp.format(&out.writer, locale, .elicitation_url, .{ server_name, request.url_host orelse i18n.acp.text(locale, .unknown_host), request.message }),
        .unknown => return error.McpInputRequired,
    }
    return out.toOwnedSlice();
}

fn bindingForAcpInput(
    responder: *AcpElicitationResponderContext,
    origin: tool_mcp_runtime.InputOrigin,
) mcp_elicitation.Binding {
    return .{
        .server_name = origin.server_name,
        .scope = .{ .acp_session = .{
            .session_id = responder.acp.session_id,
            .tool_call_id = responder.tool_call_id,
        } },
        .runtime_generation = origin.runtime_generation,
        .connection_generation = origin.connection_generation,
        .client_generation = origin.client_generation,
        .catalog_generation = origin.catalog_generation,
        .request_generation = origin.request_generation,
        .auth_generation = origin.auth_generation,
        .deadline_ms = origin.deadline_ms,
    };
}

fn answerBindingForAcpInput(
    responder: *AcpElicitationResponderContext,
    origin: tool_mcp_runtime.InputOrigin,
    witness: ?tool_mcp_runtime.InputIdentityWitness,
) mcp_elicitation.AnswerBinding {
    const current: tool_mcp_runtime.InputIdentityWitness = witness orelse .{
        .runtime_generation = origin.runtime_generation,
        .connection_generation = origin.connection_generation,
        .client_generation = origin.client_generation,
        .catalog_generation = origin.catalog_generation,
        .auth_generation = origin.auth_generation,
    };
    return .{
        .server_name = origin.server_name,
        .scope = .{ .acp_session = .{
            .session_id = responder.acp.session_id,
            .tool_call_id = responder.tool_call_id,
        } },
        .runtime_generation = current.runtime_generation,
        .connection_generation = current.connection_generation,
        .client_generation = current.client_generation,
        .catalog_generation = current.catalog_generation,
        .request_generation = origin.request_generation,
        .auth_generation = current.auth_generation,
    };
}

fn flagSet(flag: ?*const std.atomic.Value(bool)) bool {
    return if (flag) |value| value.load(.acquire) else false;
}

/// Asks each form step as a broker question owned by the tool's root. Answers
/// stay out of the transcript; only the MCP response leaves this host.
const BrokerQuestioner = struct {
    broker: *interactions.Broker,
    route: interactions.QuestionRoute,
    operation_cancel_flag: ?*const std.atomic.Value(bool),

    fn questioner(self: *BrokerQuestioner) mcp_elicitation_interaction.Questioner {
        return .{ .context = @ptrCast(self), .ask_fn = ask };
    }

    fn ask(
        raw: *anyopaque,
        alloc: Allocator,
        entries: []const types.QuestionBatchEntry,
        deadline_ms: i64,
        lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
    ) anyerror!?[][]u8 {
        const self: *BrokerQuestioner = @ptrCast(@alignCast(raw));
        const id = try self.broker.openQuestions(alloc, entries, self.route);
        var response = awaitBrokerInteraction(
            self.broker,
            alloc,
            id,
            deadline_ms,
            lifecycle_cancel_flag,
            self.operation_cancel_flag,
        ) catch |err| switch (err) {
            error.Cancelled => return null,
            else => return err,
        };
        defer response.deinit();
        return try interactions.Broker.questionAnswers(alloc, entries, response);
    }
};

const BrokerInteractionWait = union(enum) {
    response: anyerror!interactions.Response,
    deadline: anyerror!void,
    cancelled: anyerror!void,
};

/// A user cancel resolves through the broker (and cancels a foreground root's
/// question); host-side deadline and lifecycle ends only expire the interaction.
fn awaitBrokerInteraction(
    broker: *interactions.Broker,
    alloc: Allocator,
    id: []const u8,
    deadline_ms: i64,
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
    operation_cancel_flag: ?*const std.atomic.Value(bool),
) !interactions.Response {
    const Cleanup = struct {
        fn drain(select: *std.Io.Select(BrokerInteractionWait)) void {
            while (select.cancel()) |item| switch (item) {
                .response => |result| if (result) |owned| {
                    var response = owned;
                    response.deinit();
                } else |_| {},
                .deadline, .cancelled => {},
            };
        }
    };
    var select_buffer: [3]BrokerInteractionWait = undefined;
    var select: std.Io.Select(BrokerInteractionWait) = .init(io_mod.getIo(), &select_buffer);
    try select.concurrent(.response, interactions.Broker.wait, .{ broker, alloc, id, operation_cancel_flag });
    defer Cleanup.drain(&select);
    // Expire before draining so a cancelled waiter never reads as a user cancel.
    defer broker.expire(id);
    try select.concurrent(.deadline, waitForAcpElicitationDeadline, .{deadline_ms});
    try select.concurrent(.cancelled, waitForAcpElicitationCancellation, .{
        lifecycle_cancel_flag,
        operation_cancel_flag,
    });
    return switch (try select.await()) {
        .response => |result| result catch |err| switch (err) {
            error.Canceled => error.Cancelled,
            else => err,
        },
        .deadline => error.McpInputTimedOut,
        .cancelled => error.Cancelled,
    };
}

const AcpElicitationWait = union(enum) {
    response: ?server.OutboundResponse,
    deadline: anyerror!void,
    cancelled: anyerror!void,
};

fn awaitAcpElicitationResponse(
    state: *server.ServerState,
    id: u64,
    origin: tool_mcp_runtime.InputOrigin,
    operation_cancel_flag: ?*const std.atomic.Value(bool),
) !?server.OutboundResponse {
    const Cleanup = struct {
        fn drain(state_alloc: Allocator, select: *std.Io.Select(AcpElicitationWait)) void {
            while (select.cancel()) |item| switch (item) {
                .response => |maybe_response| if (maybe_response) |owned| {
                    var response = owned;
                    response.deinit(state_alloc);
                },
                .deadline, .cancelled => {},
            };
        }
    };

    var select_buffer: [3]AcpElicitationWait = undefined;
    var select: std.Io.Select(AcpElicitationWait) = .init(io_mod.getIo(), &select_buffer);
    try select.concurrent(.response, server.awaitOutboundResponse, .{ state, id, server.OutboundKind.elicitation });
    select.concurrent(.deadline, waitForAcpElicitationDeadline, .{origin.deadline_ms}) catch |err| {
        Cleanup.drain(state.alloc, &select);
        return err;
    };
    select.concurrent(.cancelled, waitForAcpElicitationCancellation, .{
        origin.lifecycle_cancel_flag,
        operation_cancel_flag,
    }) catch |err| {
        Cleanup.drain(state.alloc, &select);
        return err;
    };
    const event = select.await() catch |err| {
        Cleanup.drain(state.alloc, &select);
        return err;
    };
    return switch (event) {
        .response => |response| result: {
            Cleanup.drain(state.alloc, &select);
            break :result response;
        },
        .deadline, .cancelled => result: {
            server.cancelOutboundRequest(state, id);
            Cleanup.drain(state.alloc, &select);
            break :result null;
        },
    };
}

fn waitForAcpElicitationDeadline(deadline_ms: i64) anyerror!void {
    while (io_mod.awakeMillis() < deadline_ms) {
        const remaining = deadline_ms - io_mod.awakeMillis();
        try io_mod.getIo().sleep(.fromMilliseconds(@intCast(@max(@min(remaining, 20), 1))), .awake);
    }
}

fn waitForAcpElicitationCancellation(
    lifecycle_cancel_flag: ?*const std.atomic.Value(bool),
    operation_cancel_flag: ?*const std.atomic.Value(bool),
) anyerror!void {
    while ((lifecycle_cancel_flag == null or !lifecycle_cancel_flag.?.load(.acquire)) and
        (operation_cancel_flag == null or !operation_cancel_flag.?.load(.acquire)))
    {
        try io_mod.getIo().sleep(.fromMilliseconds(10), .awake);
    }
}

fn finishAcpUrlElicitations(
    raw_ctx: *anyopaque,
    alloc: Allocator,
    _: tool_mcp_runtime.InputOrigin,
    outcome: tool_mcp_runtime.ContinuationTerminal,
) void {
    const responder: *AcpElicitationResponderContext = @ptrCast(@alignCast(raw_ctx));
    for (responder.accepted_url_ids.items) |id| {
        defer responder.acp.state.alloc.free(id);
        if (outcome == .completed and responder.acp.interactionBroker() == null) {
            var params: std.Io.Writer.Allocating = .init(alloc);
            defer mem_utils.deinitWriter(&params);
            params.writer.writeAll("{\"elicitationId\":") catch |err| {
                telemetry.log(.warn, "acp", .{ .turn_id = responder.acp.active_turn_id }, "elicitation completion serialization failed err={s}", .{@errorName(err)});
                continue;
            };
            std.json.Stringify.value(id, .{}, &params.writer) catch |err| {
                telemetry.log(.warn, "acp", .{ .turn_id = responder.acp.active_turn_id }, "elicitation completion serialization failed err={s}", .{@errorName(err)});
                continue;
            };
            params.writer.writeByte('}') catch |err| {
                telemetry.log(.warn, "acp", .{ .turn_id = responder.acp.active_turn_id }, "elicitation completion serialization failed err={s}", .{@errorName(err)});
                continue;
            };
            responder.acp.rpcWriter().writeNotification(
                alloc,
                "elicitation/complete",
                params.writer.buffered(),
            ) catch |err| {
                telemetry.log(.warn, "acp", .{ .turn_id = responder.acp.active_turn_id }, "elicitation completion publication failed err={s}", .{@errorName(err)});
            };
        }
    }
    responder.accepted_url_ids.clearRetainingCapacity();
    for (responder.accepted_legacy_urls.items) |*accepted| {
        if (outcome != .completed) {
            server.removeLegacyUrl(responder.acp.state, accepted.acp_id);
        }
        accepted.deinit(responder.acp.state.alloc);
    }
    responder.accepted_legacy_urls.clearRetainingCapacity();
}

fn mcpHasTool(raw_ctx: *anyopaque, name: []const u8, access: tool_mcp_runtime.Access) bool {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const mcp = activeMcp(ctx) orelse return false;
    return mcp.hasToolWithAccess(name, access);
}

fn mcpValidateTool(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, arguments_json: []const u8, access: tool_mcp_runtime.Access) anyerror!tool_mcp_runtime.ValidationResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const runtime = activeMcp(ctx) orelse return .not_available;
    return runtime.validateToolArgumentsByNameWithAccess(
        arena,
        name,
        arguments_json,
        access,
    );
}

fn mcpCallTool(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, arguments_json: []const u8, max_tool_result_bytes: usize, options: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const mcp = activeMcp(ctx) orelse return null;
    return mcp.callToolByNameWithOptions(
        arena,
        name,
        arguments_json,
        max_tool_result_bytes,
        options,
    );
}

fn mcpSearchTools(raw_ctx: *anyopaque, arena: Allocator, request: tool_mcp_runtime.SearchRequest, permission_rules: types.PermissionRuleSet, limits: config_runtime.context_limits.Values, access: tool_mcp_runtime.Access, cancel_flag: ?*std.atomic.Value(bool), telemetry_ctx: telemetry.Context) anyerror!tool_mcp_runtime.SearchResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const mcp = activeMcp(ctx) orelse return error.McpServerNotFound;
    return mcp.searchToolsPrepared(arena, request, permission_rules, limits, access, cancel_flag, telemetry_ctx);
}

fn mcpSnapshotTool(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding, permission_rules: types.PermissionRuleSet, limits: config_runtime.context_limits.Values, access: tool_mcp_runtime.Access) anyerror!tool_mcp_runtime.DefinitionSnapshot {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const runtime = activeMcp(ctx) orelse return .unavailable;
    return runtime.snapshotToolDefinition(arena, name, known, permission_rules, limits, access);
}

fn mcpToolSchemaJson(raw_ctx: *anyopaque, arena: Allocator, name: []const u8, permission_rules: types.PermissionRuleSet, limits: config_runtime.context_limits.Values, access: tool_mcp_runtime.Access, cancel_flag: ?*std.atomic.Value(bool), telemetry_ctx: telemetry.Context) anyerror!?tool_mcp_runtime.ToolSchemaResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const mcp = activeMcp(ctx) orelse return null;
    return mcp.toolSchemaJsonByNameWithAccess(
        arena,
        name,
        permission_rules,
        limits,
        access,
        cancel_flag,
        telemetry_ctx,
    );
}

fn mcpCallFeature(
    raw_ctx: *anyopaque,
    arena: Allocator,
    request: tool_mcp_runtime.FeatureRequest,
    options: tool_mcp_runtime.FeatureCallOptions,
) anyerror!tool_mcp_runtime.FeatureResult {
    const ctx: *AcpContext = @ptrCast(@alignCast(raw_ctx));
    const mcp = activeMcp(ctx) orelse return error.McpRuntimeUnavailable;
    return mcp.callFeatureForModel(arena, request, options);
}

fn activeMcp(ctx: *AcpContext) ?*mcp_runtime.McpRuntime {
    const session = ctx.activeSession() orelse return null;
    return session.mcp;
}

/// Waits for required discovery under a runtime lease. Null when no required
/// server blocks the turn; cancellation returns null and is checked by the caller.
fn requiredMcpFailure(ctx: *AcpContext, cancel: *std.atomic.Value(bool)) !?localized_text.LocalizedText {
    const runtime = activeMcp(ctx) orelse return null;
    if (!runtime.acquireUse()) return null;
    defer runtime.releaseUse();
    runtime.waitForRequiredDiscovery(cancel) catch |err| switch (err) {
        error.Cancelled => return null,
        else => return err,
    };
    return runtime.requiredStartupFailureText(ctx.alloc, @intCast(@max(io_mod.milliTimestamp(), 0)));
}

fn providerTerminalStatus(outcome: types.ToolOutcomeKind) ?acp_types.ToolCallStatus {
    return switch (outcome) {
        .completed => .completed,
        .denied, .cancelled, .failed => .failed,
        .deferred => null,
    };
}

test "ACP usage checkpoints maintain the profile recovery marker" {
    try test_tier.requireSlow();
    const alloc = std.testing.allocator;
    const PublicationSink = struct {
        fn publish(_: *anyopaque, _: session_usage.usage_report.ProfileEvent) !void {}
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io_mod.getIo(), "workspace", .default_dir);
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    const workspace = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace);

    var store = try session_store.Store.initFromHome(alloc, home, workspace);
    var store_owned = true;
    defer if (store_owned) store.deinit(alloc);
    const history = try alloc.alloc(types.HistoryTurn, 0);
    var history_owned = true;
    defer if (history_owned) alloc.free(history);
    var initial = session_codec.DurableSessionState{
        .id = try alloc.dupe(u8, "acp-usage-recovery"),
        .origin_workspace_root = try alloc.dupe(u8, workspace),
        .workspace_root = try alloc.dupe(u8, workspace),
        .created_at_ms = 1000,
        .updated_at_ms = 1000,
        .conversation_language = session_runtime.ConversationLanguage.default(),
        .preferences = .{
            .model = try alloc.dupe(u8, "provider/model"),
            .effort = types.ReasoningEffort.literal("high"),
            .fast_mode = false,
        },
        .history = history,
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
    history_owned = false;
    defer initial.deinit(alloc);
    var writable = try store.startWritableSession(alloc, initial);
    var writable_owned = true;
    defer if (writable_owned) writable.deinit(alloc);

    var usage = session_usage.Usage.initFresh();
    defer usage.deinit(alloc);
    const sequence = try usage.reserveInvocation(.general);
    try usage.finishObservedInvocation(
        alloc,
        sequence,
        1,
        .observed_generation,
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        "https://ai-gateway.vercel.sh",
        null,
    );
    var pending = try usage.snapshot(alloc);
    defer pending.deinit(alloc);

    var active: session_host.State = undefined;
    active.session_id = writable.active_id;
    active.store = store;
    active.writable = writable;
    active.session_write_mutex = .init;
    var state: server.ServerState = undefined;
    state.active_session = active;
    store_owned = false;
    writable_owned = false;
    defer {
        if (state.active_session) |*session| {
            if (session.writable) |*active_writable| {
                active_writable.deinit(alloc);
            }
            if (session.store) |*active_store| active_store.deinit(alloc);
            state.active_session = null;
        }
    }
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = writable.active_id,
    };

    try persistUsageCheckpoint(@ptrCast(&ctx), pending);
    var marked = try store.listUsageRecoverySessions(alloc);
    defer {
        for (marked.items) |*entry| entry.deinit(alloc);
        marked.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 1), marked.items.len);
    try std.testing.expectEqualStrings(writable.active_id, marked.items[0].id);
    var recovered = try usage_recovery.collectFromHome(alloc, home);
    defer recovered.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), recovered.pending.len);
    try std.testing.expectEqualStrings(
        "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        recovered.pending[0].id,
    );

    var publication_context: u8 = 0;
    usage.configurePublicationSink(.{
        .context = &publication_context,
        .allocator = alloc,
        .publish = PublicationSink.publish,
    });
    try usage.applyGeneration(alloc, .general, .{
        .id = "gen_01ARZ3NDEKTSV4RRFFQ69G5FAV",
        .created_at_ms = 1000,
        .model = "provider/model",
        .total_cost = 0.25,
        .input_tokens = 10,
        .output_tokens = 2,
        .cache_read_tokens = 1,
        .cache_write_tokens = 0,
        .reasoning_tokens = 1,
        .billable_web_search_calls = 0,
    });
    var settled = try usage.snapshot(alloc);
    defer settled.deinit(alloc);
    try persistUsageCheckpoint(@ptrCast(&ctx), settled);

    var cleared = try store.listUsageRecoverySessions(alloc);
    defer {
        for (cleared.items) |*entry| entry.deinit(alloc);
        cleared.deinit(alloc);
    }
    try std.testing.expectEqual(@as(usize, 0), cleared.items.len);
    var after_settlement = try usage_recovery.collectFromHome(alloc, home);
    defer after_settlement.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), after_settlement.facts.len);
    try std.testing.expectEqual(@as(usize, 0), after_settlement.pending.len);
}

test "parsePromptInput joins ordered text blocks and reads recovery continuation metadata" {
    const cases = [_]struct { params: []const u8, text: []const u8, continue_recovery: bool = false }{
        .{ .params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"Hello world\"}]}", .text = "Hello world" },
        .{ .params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"Hello\"},{\"type\":\"text\",\"text\":\"World\"}]}", .text = "Hello\nWorld" },
        .{ .params = "{\"sessionId\":\"s1\"}", .text = "" },
        .{ .params = "{\"sessionId\":\"s1\",\"prompt\":[]}", .text = "" },
        .{ .params = "{\"sessionId\":\"s1\",\"prompt\":[],\"_meta\":{\"reirin\":{\"continueRecovery\":true}}}", .text = "", .continue_recovery = true },
    };
    const alloc = std.testing.allocator;
    for (cases) |case| {
        var result = try parsePromptInputWithFirstImageId(alloc, case.params, 1);
        defer result.deinit(alloc);
        try std.testing.expectEqualStrings(case.text, result.text);
        try std.testing.expectEqual(case.continue_recovery, result.continue_recovery);
    }
}

test "shared draft skill tokens rebase through exact image rewrite without occurrence inference" {
    const alloc = std.testing.allocator;
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR42mNkAAAAAgAB4iG8MwAAAABJRU5ErkJggg==";
    var input = try parsePromptInputWithFirstImageId(alloc, "{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"image\",\"data\":\"" ++ png_b64 ++ "\",\"mimeType\":\"image/png\"}]}", 27);
    defer input.deinit(alloc);
    try input.captureImagesInline(alloc);
    const prefix = "[Image #7] raw $review inside ";
    var name = "review".*;
    var path = "/display/exact/review/SKILL.md".*;
    try applyDraftImageText(alloc, &input, .{
        .text = prefix ++ "$review now",
        .attachments = &.{.{ .blob_id = "image", .mime_type = "image/png", .size = 1, .span = .{ .start = 0, .end = 10 } }},
        .skills = &.{"review"},
        .skill_tokens = &.{.{ .start = prefix.len, .end = prefix.len + "$review".len, .name = &name, .path = &path, .display_source = .workspace_codex, .owns_trailing_separator = true }},
    });
    try std.testing.expectEqualStrings("[Image #27] raw $review inside $review now", input.text);
    const span = input.skill_display_spans[0];
    try std.testing.expectEqual(@as(usize, prefix.len + 1), span.raw_start);
    try std.testing.expectEqualStrings("$review", input.text[span.raw_start..span.raw_end]);
    @memset(&name, 'x');
    @memset(&path, 'x');
    try std.testing.expectEqualStrings("review", span.name);
    try std.testing.expectEqualStrings("/display/exact/review/SKILL.md", span.path);
    try std.testing.expectEqual(@as(?skill_contract.SkillSource, .workspace_codex), span.display_source);
    try std.testing.expect(span.owns_trailing_separator);
}

test "shared draft image text retains typed positions and appends only missing attachments" {
    const alloc = std.testing.allocator;
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR42mNkAAAAAgAB4iG8MwAAAABJRU5ErkJggg==";
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"corrected [Image #2] then [Image #1]\"},{\"type\":\"image\",\"data\":\"" ++ png_b64 ++ "\",\"mimeType\":\"image/png\"},{\"type\":\"image\",\"data\":\"" ++ png_b64 ++ "\",\"mimeType\":\"image/png\"}]}";
    var input = try parsePromptInputWithFirstImageId(alloc, params, 7);
    defer input.deinit(alloc);
    try input.captureImagesInline(alloc);
    const attachments = [_]@import("../drafts.zig").BlobRef{
        .{ .blob_id = "first", .mime_type = "image/png", .size = 1 },
        .{ .blob_id = "second", .mime_type = "image/png", .size = 1 },
    };
    try applyDraftImageText(alloc, &input, .{ .text = "\tcorrected [Image #2] then [Image #1] $review [Image #99] [Image #1]\n", .attachments = &attachments });
    try std.testing.expectEqualStrings("\tcorrected [Image #8] then [Image #7] $review [Image #99] [Image #7]\n", input.text);
    try applyDraftImageText(alloc, &input, .{ .text = "corrected [Image #2]", .attachments = &attachments });
    try std.testing.expectEqualStrings("corrected [Image #8] [Image #7]", input.text);
}

test "shared draft spans preserve repeated literals and allow mixed legacy attachments" {
    const alloc = std.testing.allocator;
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR42mNkAAAAAgAB4iG8MwAAAABJRU5ErkJggg==";
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"data\":\"" ++ png_b64 ++ "\",\"mimeType\":\"image/png\"},{\"type\":\"image\",\"data\":\"" ++ png_b64 ++ "\",\"mimeType\":\"image/png\"}]}";
    var input = try parsePromptInputWithFirstImageId(alloc, params, 27);
    defer input.deinit(alloc);
    try input.captureImagesInline(alloc);
    const attachments = [_]@import("../drafts.zig").BlobRef{
        .{ .blob_id = "first", .mime_type = "image/png", .size = 1, .span = .{ .start = 22, .end = 32 } },
        .{ .blob_id = "second", .mime_type = "image/png", .size = 1 },
    };
    try applyDraftImageText(alloc, &input, .{ .text = "[Image #2] [Image #7] [Image #7] [Image #x] [Image #1]", .attachments = &attachments });
    const expected = "[Image #28] [Image #7] [Image #27] [Image #x] [Image #1]";
    try std.testing.expectEqualStrings(expected, input.text);
    try std.testing.expectError(error.InvalidParams, applyDraftImageText(alloc, &input, .{ .text = "prefix [Image #2] [Image #7] [Image #7] [Image #x] [Image #1]", .attachments = &attachments }));
    try std.testing.expectEqualStrings(expected, input.text);
}

test "shared draft image text projection leaves owned input unchanged on allocation failure" {
    const alloc = std.testing.allocator;
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR42mNkAAAAAgAB4iG8MwAAAABJRU5ErkJggg==";
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"corrected [Image #1]\"},{\"type\":\"image\",\"data\":\"" ++ png_b64 ++ "\",\"mimeType\":\"image/png\"}]}";
    var rejected: usize = 0;
    for (0..32) |fail_index| {
        var failing = std.testing.FailingAllocator.init(alloc, .{});
        const a = failing.allocator();
        var input = try parsePromptInputWithFirstImageId(a, params, 7);
        defer input.deinit(a);
        try input.captureImagesInline(a);
        failing.fail_index = failing.alloc_index + fail_index;
        applyDraftImageText(a, &input, .{ .text = "corrected [Image #1]", .attachments = &.{.{ .blob_id = "first", .mime_type = "image/png", .size = 1 }} }) catch |err| {
            switch (err) {
                error.OutOfMemory, error.WriteFailed => {},
                else => return err,
            }
            try std.testing.expect(failing.has_induced_failure);
            try std.testing.expectEqualStrings("corrected [Image #1]\n[Image #7]", input.text);
            rejected += 1;
            continue;
        };
        try std.testing.expectEqualStrings("corrected [Image #7]", input.text);
        try std.testing.expect(rejected != 0);
        return;
    }
    return error.TestUnexpectedResult;
}

test "captureImagesInline retains validated bytes on the attachment" {
    const alloc = std.testing.allocator;
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR42mNkAAAAAgAB4iG8MwAAAABJRU5ErkJggg==";
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"describe\"},{\"type\":\"image\",\"data\":\"" ++ png_b64 ++ "\",\"mimeType\":\"image/png\"}]}";
    var parsed = try parsePromptInputWithFirstImageId(alloc, params, 4);
    defer parsed.deinit(alloc);

    try parsed.captureImagesInline(alloc);
    try std.testing.expectEqualStrings("describe\n[Image #4]", parsed.text);
    try std.testing.expectEqual(@as(usize, 1), parsed.images.len);
    const image = parsed.images[0];
    try std.testing.expectEqual(@as(usize, 4), image.id);
    try std.testing.expectEqualStrings("image/png", image.media_type);
    try std.testing.expect(image.inline_data != null);
    try std.testing.expect(image.snapshot_path == null);
    var verified = try image_attachments.loadVerifiedSnapshot(alloc, image, .{});
    defer verified.deinit(alloc);
    const expected = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(png_b64));
    defer alloc.free(expected);
    try std.base64.standard.Decoder.decode(expected, png_b64);
    try std.testing.expectEqualStrings(expected, verified.bytes);

    parsed.retainImageSnapshots();
}

test "captureImagesInline rejects a declared media type that contradicts the bytes" {
    const alloc = std.testing.allocator;
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR42mNkAAAAAgAB4iG8MwAAAABJRU5ErkJggg==";
    const params = "{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"image\",\"data\":\"" ++ png_b64 ++ "\",\"mimeType\":\"image/jpeg\"}]}";
    var parsed = try parsePromptInputWithFirstImageId(alloc, params, 1);
    defer parsed.deinit(alloc);
    try std.testing.expectError(error.ImageSnapshotMediaTypeMismatch, parsed.captureImagesInline(alloc));
    try std.testing.expectEqual(@as(usize, 0), parsed.images.len);
}

test "parsePromptInput rejects empty malformed and noncanonical base64 images" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "", "not-base64", "aGVsbG9=" }) |data| {
        const params = try std.fmt.allocPrint(alloc, "{{\"sessionId\":\"s1\",\"prompt\":[{{\"type\":\"image\",\"data\":\"{s}\",\"mimeType\":\"image/png\"}}]}}", .{data});
        defer alloc.free(params);
        try std.testing.expectError(error.InvalidPromptImage, parsePromptInputWithFirstImageId(alloc, params, 1));
    }
}

test "parsePromptInput preserves resource text and accepts only local absolute file targets" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "Reirin Project/src");
    var file = try tmp.dir.createFile(std.testing.io, "Reirin Project/src/main.zig", .{});
    file.close(std.testing.io);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const expected_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "Reirin Project/src/main.zig");
    defer alloc.free(expected_path);
    const local_uri = try std.fmt.allocPrint(alloc, "file://{s}/Reirin%20Project/src/main.zig", .{root});
    defer alloc.free(local_uri);
    const remote_uri = "https://example.test/reference.txt";
    const params = try std.fmt.allocPrint(
        alloc,
        "{{\"sessionId\":\"s1\",\"prompt\":[" ++
            "{{\"type\":\"resource\",\"resource\":{{\"uri\":\"{s}\",\"text\":\"local body\"}}}}," ++
            "{{\"type\":\"resource\",\"resource\":{{\"uri\":\"{s}\",\"text\":\"remote body\"}}}}]}}",
        .{ local_uri, remote_uri },
    );
    defer alloc.free(params);

    var parsed = try parsePromptInputWithFirstImageId(alloc, params, 1);
    defer parsed.deinit(alloc);

    const expected_text = try std.fmt.allocPrint(
        alloc,
        "File: {s}\nlocal body\nFile: {s}\nremote body",
        .{ local_uri, remote_uri },
    );
    defer alloc.free(expected_text);
    try std.testing.expectEqualStrings(
        expected_text,
        parsed.text,
    );
    try std.testing.expectEqual(@as(usize, 1), parsed.targets.len);
    try std.testing.expectEqual(context_contract.TargetKind.file, parsed.targets[0].kind);
    try std.testing.expectEqualStrings(expected_path, parsed.targets[0].path);
    try std.testing.expectEqual(@as(usize, 1), parsed.omissions.len);
    try std.testing.expectEqualStrings(remote_uri, parsed.omissions[0].source);
    try std.testing.expectEqual(context_contract.OmissionReason.unsafe_target, parsed.omissions[0].reason);
}

test "parsePromptInput rejects unsafe file URI targeting without losing embedded text" {
    const alloc = std.testing.allocator;
    const uris = [_][]const u8{
        "file://remote.example/tmp/file.txt",
        "file:relative.txt",
        "file:///tmp/../secret.txt",
        "file:///tmp/%00secret.txt",
        "file:///tmp/file.txt?revision=1",
        "file:///tmp/file.txt#fragment",
        "file:///tmp/%2e%2e/secret.txt",
        "file:///tmp/%2E./secret.txt",
        "file:///tmp/%",
        "file:///tmp/%GGsecret.txt",
        "file://user:password@localhost/tmp/file.txt",
        "file://localhost:1234/tmp/file.txt",
    };

    for (uris) |uri| {
        const params = try std.fmt.allocPrint(
            alloc,
            "{{\"sessionId\":\"s1\",\"prompt\":[{{\"type\":\"resource\",\"resource\":{{\"uri\":\"{s}\",\"text\":\"embedded text\"}}}}]}}",
            .{uri},
        );
        defer alloc.free(params);

        var parsed = try parsePromptInputWithFirstImageId(alloc, params, 1);
        defer parsed.deinit(alloc);

        try std.testing.expect(std.mem.endsWith(u8, parsed.text, "embedded text"));
        try std.testing.expectEqual(@as(usize, 0), parsed.targets.len);
        try std.testing.expectEqual(@as(usize, 1), parsed.omissions.len);
        try std.testing.expectEqualStrings(uri, parsed.omissions[0].source);
        try std.testing.expectEqual(context_contract.OmissionReason.unsafe_target, parsed.omissions[0].reason);
    }
}

test "parsePromptInput bounds remote resource omissions with a stable summary" {
    const alloc = std.testing.allocator;
    var params: std.Io.Writer.Allocating = .init(alloc);
    defer params.deinit();
    try params.writer.writeAll("{\"sessionId\":\"s1\",\"prompt\":[{\"type\":\"text\",\"text\":\"hello\"}");
    for (0..128) |index| {
        try params.writer.print(
            ",{{\"type\":\"resource\",\"resource\":{{\"uri\":\"https://example.test/resource/{d}\"}}}}",
            .{index},
        );
    }
    try params.writer.writeAll("]}");

    var parsed = try parsePromptInputWithFirstImageId(alloc, params.written(), 1);
    defer parsed.deinit(alloc);

    try std.testing.expectEqual(context_contract.Limits.project_omission_records, parsed.omissions.len);
    try std.testing.expectEqualStrings("https://example.test/resource/0", parsed.omissions[0].source);
    try std.testing.expect(std.mem.find(u8, parsed.omissions[parsed.omissions.len - 1].source, "/31") != null);
    const summary = parsed.omission_summary orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(@as(usize, 96), summary.omitted_count);
    try std.testing.expectEqual(@as(usize, 96), summary.reason_counts[@intFromEnum(context_contract.OmissionReason.unsafe_target)]);
    const zero_digest = [_]u8{0} ** std.crypto.hash.sha2.Sha256.digest_length;
    try std.testing.expect(!std.mem.eql(u8, &summary.digest, &zero_digest));
}

test "localFileTargetPath canonicalizes a local symlink target" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(std.testing.io, "real.txt", .{});
    file.close(std.testing.io);
    try createSymlinkOrSkip(tmp.dir, "real.txt", "alias.txt");

    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const alias_path = try std.fs.path.join(alloc, &.{ root, "alias.txt" });
    defer alloc.free(alias_path);
    const expected = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "real.txt");
    defer alloc.free(expected);
    const uri = try std.fmt.allocPrint(alloc, "file://{s}", .{alias_path});
    defer alloc.free(uri);

    const actual = (try localFileTargetPath(alloc, uri)) orelse
        return error.TestExpectedEqual;
    defer alloc.free(actual);
    try std.testing.expectEqualStrings(expected, actual);
}

test "parsePromptInput releases partial resource state across allocation failures" {
    const backing = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "local.txt", .{});
    file.close(std.testing.io);
    const local_path = try io_mod.dirRealpathAlloc(backing, tmp.dir, "local.txt");
    defer backing.free(local_path);
    const params = try std.fmt.allocPrint(
        backing,
        "{{\"sessionId\":\"s1\",\"prompt\":[" ++
            "{{\"type\":\"resource\",\"resource\":{{\"uri\":\"file://{s}\",\"text\":\"local body\"}}}}," ++
            "{{\"type\":\"resource\",\"resource\":{{\"uri\":\"https://example.test/reference.txt\",\"text\":\"remote body\"}}}}]}}",
        .{local_path},
    );
    defer backing.free(params);

    var probe = std.testing.FailingAllocator.init(backing, .{});
    var parsed = try parsePromptInputWithFirstImageId(probe.allocator(), params, 1);
    parsed.deinit(probe.allocator());
    try std.testing.expectEqual(probe.allocated_bytes, probe.freed_bytes);

    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(backing, .{ .fail_index = fail_index });
        if (parsePromptInputWithFirstImageId(failing.allocator(), params, 1)) |input| {
            var owned = input;
            owned.deinit(failing.allocator());
        } else |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    }
}

test "ACP permission arguments are validated and reserialized before emission" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try writeValidatedToolArguments(alloc, &out.writer, " { \"path\" : \"README.md\" } ");
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", out.written());

    var malformed: std.Io.Writer.Allocating = .init(alloc);
    defer malformed.deinit();
    try std.testing.expectError(
        error.InvalidToolArgumentsJson,
        writeValidatedToolArguments(alloc, &malformed.writer, "{\"path\":}"),
    );
    try std.testing.expectEqual(@as(usize, 0), malformed.written().len);
}

test "ACP tool update content clips on UTF-8 boundaries and replaces unsafe bytes" {
    try std.testing.expectEqualStrings("x" ** 200, try tool_call_presentation.toolUpdateContentText(.en, false, "x" ** 500));
    var model_output: [202]u8 = undefined;
    @memset(model_output[0..199], 'x');
    model_output[199] = 0xc3;
    model_output[200] = 0xa9;
    model_output[201] = 'z';

    const preview = try tool_call_presentation.toolUpdateContentText(.en, true, model_output[0..]);
    try std.testing.expectEqual(@as(usize, 199), preview.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(preview));

    const unsafe_preview = try tool_call_presentation.toolUpdateContentText(.en, false, "command output: \xff");
    try std.testing.expectEqualStrings(
        "binary or non-utf8 tool output omitted",
        unsafe_preview,
    );
    try std.testing.expect(std.unicode.utf8ValidateSlice(unsafe_preview));
}

test "ACP auth failure emits a valid detail-free JSON-RPC notification" {
    const alloc = std.testing.allocator;
    var capture = TestRpcCapture.init(alloc);
    defer capture.deinit();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = capture.writer();
    state.active_session.?.credential_source = .configured;
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
    };
    try std.testing.expectEqual(
        types.CredentialSource.configured,
        ctx.toolContext().credential_source.?,
    );

    const deps = agentRuntimeDeps(&ctx);
    _ = try deps.push_http_error(
        deps.ctx,
        alloc,
        .unauthorized,
        "provider rejected access-token-secret",
        state.active_session.?.credential_source,
        null,
    );

    const captured = capture.written();
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, captured, .{});
    defer parsed.deinit();

    try std.testing.expectEqualStrings("2.0", parsed.value.object.get("jsonrpc").?.string);
    try std.testing.expectEqualStrings("session/update", parsed.value.object.get("method").?.string);
    const update = parsed.value.object.get("params").?.object.get("update").?.object;
    const content = update.get("content").?.object;
    try std.testing.expect(content.get("text").? == .string);
    try std.testing.expect(std.mem.find(u8, captured, "access-token-secret") == null);
    try std.testing.expect(std.mem.find(u8, captured, "provider rejected") == null);
    try std.testing.expect(std.mem.find(u8, captured, "\x1b") == null);
}

test "ACP tool updates preserve complete permission denials and review holds" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { reason: types.ToolPermissionDenialReason, kind: []const u8 }{
        .{ .reason = .permission_required, .kind = "tool_permission_denied" },
        .{ .reason = .review_caution, .kind = "tool_review_held" },
    };
    const advice = "Use the permitted workspace read instead. " ** 8;
    for (cases) |case| {
        const payload = if (case.reason == .permission_required)
            try tool_result_errors.toolPermissionDeniedJson(alloc, "run_command", case.reason)
        else
            try tool_result_errors.toolReviewHeldJson(alloc, "run_command", case.reason, advice, null);
        defer alloc.free(payload);
        try std.testing.expect(payload.len > 200);
        const output_text = try tool_call_presentation.toolUpdateContentText(.en, true, payload);
        try std.testing.expectEqualStrings(payload, output_text);
        const expected_open = try std.fmt.allocPrint(
            alloc,
            "<tool_error type=\"{s}\" tool=\"run_command\" reason=\"{s}\">\n",
            .{ case.kind, @tagName(case.reason) },
        );
        defer alloc.free(expected_open);
        try std.testing.expect(std.mem.startsWith(u8, output_text, expected_open));
        try std.testing.expect(std.mem.endsWith(u8, output_text, "\n</tool_error>"));
        try std.testing.expectEqual(
            @as(?types.ToolPermissionDenialReason, case.reason),
            try tool_result_errors.toolPermissionDenialReason(output_text),
        );
        try std.testing.expect(std.mem.find(u8, output_text, "\nsuggestion: ") != null);
        if (case.reason == .permission_required) {
            try std.testing.expect(try tool_result_errors.isToolPermissionDeniedOutput(output_text));
            try std.testing.expect(!try tool_result_errors.isToolReviewHeldOutput(output_text));
        } else {
            try std.testing.expect(try tool_result_errors.isToolReviewHeldOutput(output_text));
            try std.testing.expect(!try tool_result_errors.isToolPermissionDeniedOutput(output_text));
            const expected_advice = "\nadvice: " ++ advice ++ "\n";
            try std.testing.expect(std.mem.find(u8, output_text, expected_advice) != null);
        }
    }
}

test "ACP plan mode validates registered tools against mode policy" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/reirin-acp-plan-mode", .ask);
    defer state.deinit();
    state.active_session.?.mode = "plan";
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = state.active_session.?.session_id,
    };

    const allowed = try validateToolCall(&ctx, alloc, .{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
    });
    switch (allowed) {
        .valid => {},
        else => return error.TestExpectedEqual,
    }

    const denied = try validateToolCall(&ctx, alloc, .{
        .id = "call_write",
        .name = "write_file",
        .arguments_json = "{}",
    });
    switch (denied) {
        .failure => |body| {
            defer alloc.free(body);
            try std.testing.expect(try tool_result_errors.isToolExecutionFailedOutput(body));
            try std.testing.expect(std.mem.startsWith(u8, body, "<tool_error type=\"tool_execution_failed\" tool=\"write_file\">\n"));
            try std.testing.expect(std.mem.find(u8, body, "\nsuggestion: ") != null);
            try std.testing.expect(std.mem.endsWith(u8, body, "\n</tool_error>"));
        },
        else => return error.TestExpectedEqual,
    }
}

const AcpContextRegistryFixture = struct {
    var gather_calls: usize = 0;
    var gather_error: ?context_contract.ProviderError = null;

    fn reset() void {
        gather_calls = 0;
        gather_error = null;
    }

    fn gather(alloc: Allocator, _: context_contract.InitialContextInput) context_contract.ProviderError!context_contract.ProviderContext {
        gather_calls += 1;
        if (gather_error) |err| return err;
        return .{ .content = try std.fmt.allocPrint(alloc, "ACP registry context {d}", .{gather_calls}) };
    }

    fn appendStatic(input: context_contract.StaticContextInput, alloc: Allocator, messages: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {
        try messages.append(alloc, .{ .role = .system, .content = input.project_context });
    }

    fn appendTransient(_: context_contract.TransientContextInput, alloc: Allocator, messages: *std.ArrayList(ChatMessage)) context_contract.ProviderError!void {
        try messages.append(alloc, .{ .role = .system, .content = "ACP registry transient" });
    }
};

const test_acp_context_registry = context_contract.Registry{ .default_provider = .{
    .id = "test.acp_context",
    .gather_project_context_fn = AcpContextRegistryFixture.gather,
    .select_applicable_project_context_fn = context_contract.selectNoApplicableProjectContext,
    .append_static_fn = AcpContextRegistryFixture.appendStatic,
    .append_transient_fn = AcpContextRegistryFixture.appendTransient,
} };

const test_acp_modes = [_]mode_registry.ModeSpec{
    .{ .id = "normal", .name = "Normal" },
    .{
        .id = "plan",
        .name = "Plan",
        .permission_mode = .ask,
        .tool_policy = .read_only,
        .tool_policy_denial_message = "Plan mode only allows read-only workspace inspection tools.",
    },
};

const test_acp_mode_registry = mode_registry.Registry{
    .default_mode_id = "normal",
    .modes = test_acp_modes[0..],
};

fn testModelPromptOverlay(model: []const u8) ?[]const u8 {
    return if (std.mem.eql(u8, model, "test-model")) "ACP test model overlay" else null;
}

const TestWebSearchProvider = struct {
    fn preferredBackends(_: ?*anyopaque, _: @import("../../tooling/web_search_provider.zig").Inputs) anyerror!?[]const @import("../../tooling/web_search_contract.zig").SearchBackendId {
        return null;
    }

    fn execute(
        _: ?*anyopaque,
        _: Allocator,
        _: @import("../../tooling/web_search_provider.zig").Inputs,
        _: @import("../../tooling/web_search_contract.zig").ProviderRequest,
        _: ?@import("../../tooling/web_search_contract.zig").ProgressFn,
        _: ?*anyopaque,
    ) anyerror!@import("../../tooling/web_search_contract.zig").ProviderResponse {
        return error.TestWebSearchProvider;
    }
};

const test_web_search_provider = @import("../../tooling/web_search_provider.zig").Provider{
    .policy = .{},
    .preferred_backends_fn = TestWebSearchProvider.preferredBackends,
    .execute_fn = TestWebSearchProvider.execute,
};

fn testServerConfig() server.Config {
    return .{
        .default_model = "test-model",
        .default_agent_step_limit = 4,
        .gateway_retry_count = 0,
        .gateway_chat_url = "http://127.0.0.1",
        .gateway_models_path = "/models",
        .provider_set = .{
            .host_bundle = .{},
            .search_provider = test_web_search_provider,
        },
        .prompt_policy = .{
            .system_prompt = "test",
            .model_prompt_overlay_fn = testModelPromptOverlay,
        },
        .ignored_list_entries = &.{},
        .max_list_entries = 32,
        .max_read_file_bytes = 1024 * 1024,
        .max_read_file_lines = 1000,
        .max_read_file_line_len = 4096,
        .max_command_output_bytes = 1024 * 1024,
        .max_tool_result_bytes = 1024 * 1024,
        .context_registry = test_acp_context_registry,
        .mode_registry = test_acp_mode_registry,
    };
}

test "ACP initialization leaves native planning disabled despite profile defaults" {
    if (comptime host_target.is_wasm) return test_tier.skip(.platform_unsupported, "native profile initialization");
    const alloc = std.testing.allocator;
    const test_env = @import("../../shared/test_env.zig");
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    try test_env.writeTempFile(&home.tmp, ".reirin/settings.json",
        \\{"providers":{"local":{"protocol":"openai-chat-completions","base_url":"http://127.0.0.1:1/v1","auth":{"type":"none"},"model_metadata":{"test-model":{}}}},"model":"local/test-model","cot_review":true}
    );
    var cfg = @import("../host.zig").defaultConfig();
    cfg.home_override = home.home;
    cfg.workspace_root_override = home.root;
    var state = server.runtimeState(alloc, cfg, jsonrpc.Writer.init());
    defer state.deinit();
    try server.prepareRuntime(&state);
    if (try server.initializeRuntime(&state)) |rejected| {
        var failure = rejected;
        defer failure.deinit(alloc);
        return error.TestUnexpectedInitializationFailure;
    }
    try std.testing.expect(state.cot_review);
    try std.testing.expect(!state.side_services.crewInputs(.disabled).planner.configured);
}

test "ACP runtime typed skill load notices retain full only details and default compact summaries" {
    const alloc = std.testing.allocator;
    const Capture = struct {
        model: @import("../transcript.zig").TranscriptModel,
        writes: usize = 0,

        fn write(raw: ?*anyopaque, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.writes += 1;
        }

        fn event(raw: *anyopaque, value: worker_runtime.WorkerEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.model.apply(value);
        }
    };
    var state = try initTestAcpState(alloc, "/workspace", .ask);
    defer state.deinit();
    var capture: Capture = .{ .model = .init(alloc) };
    defer capture.model.deinit();
    state.writer = jsonrpc.Writer.initCallback(&capture, Capture.write);
    state.output_context = &capture;
    state.output_event_fn = Capture.event;
    var ctx: AcpContext = .{ .alloc = alloc, .state = &state, .session_id = state.active_session.?.session_id };
    const deps = agentRuntimeDeps(&ctx);
    try std.testing.expect(deps.push_interactive_notice != null);
    try deps.pushSkillLoadNotice(.{
        .summary = localized_text.text(.app_auth, "repair_settings"),
        .details = .{ .literal = "full skill load detail" },
        .failed = 1,
    });
    try std.testing.expectEqual(@as(usize, 2), capture.writes);
    try std.testing.expectEqual(@as(usize, 2), capture.model.blocks.items.len);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, capture.model.blocks.items[0].visibility);
    try std.testing.expectEqual(types.NoticeVisibility.compact_and_full, capture.model.blocks.items[1].visibility);
    try std.testing.expectEqualStrings("full skill load detail", capture.model.blocks.items[0].text.?.literal);
    try std.testing.expect(capture.model.blocks.items[1].text.? == .catalog);
    try std.testing.expectEqualStrings("full_only", capture.model.pendingEvents()[0].object.get("block").?.object.get("visibility").?.string);
}

test "ACP successful explicit skill load survives finish and client reduction exactly once before the reply" {
    const alloc = std.testing.allocator;
    const transcript = @import("../transcript.zig");
    const client_store = @import("../../../client/store.zig");
    const encode = @import("../encode.zig");
    const Capture = struct {
        model: transcript.TranscriptModel,
        client: client_store.SessionStore,
        writes: usize = 0,

        fn write(raw: ?*anyopaque, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.writes += 1;
        }

        fn event(raw: *anyopaque, value: worker_runtime.WorkerEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.model.apply(value);
        }

        fn reduce(self: *@This(), value: std.json.Value) !void {
            const json = try encode.event(alloc, "skill-session", .{ .seq = self.client.seq().? + 1, .event = value }, .en);
            defer alloc.free(json);
            const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
            defer parsed.deinit();
            const params = parsed.value.object.get("params").?;
            try std.testing.expectEqual(client_store.ApplyOutcome.applied, try self.client.apply_event(params));
            try std.testing.expectEqual(client_store.ApplyOutcome.ignored, try self.client.apply_event(params));
        }

        fn drain(self: *@This()) !void {
            for (self.model.pendingEvents()) |value| try self.reduce(value);
            self.model.clearEvents();
        }

        fn check(self: *const @This(), summary_id: []const u8, cancelled: bool) !void {
            const blocks = self.client.snapshot.?.object.get("blocks").?.array.items;
            try std.testing.expectEqual(@as(usize, if (cancelled) 4 else 3), self.model.blocks.items.len);
            try std.testing.expectEqual(self.model.blocks.items.len, blocks.len);
            try std.testing.expectEqual(transcript.BlockKind.user, self.model.blocks.items[0].kind);
            try std.testing.expectEqualStrings(summary_id, self.model.blocks.items[1].block_id);
            try std.testing.expectEqual(types.NoticeVisibility.compact_and_full, self.model.blocks.items[1].visibility);
            try std.testing.expectEqual(transcript.BlockKind.assistant, self.model.blocks.items[2].kind);
            for (self.model.blocks.items, blocks, 0..) |expected, actual, index| {
                try std.testing.expectEqualStrings(expected.block_id, actual.object.get("block_id").?.string);
                for (self.model.blocks.items[0..index]) |previous| try std.testing.expect(!std.mem.eql(u8, previous.block_id, expected.block_id));
            }
            if (cancelled) try std.testing.expectEqualStrings("cancelled", self.model.blocks.items[3].code.?);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const test_env = @import("../../shared/test_env.zig");
    try test_env.writeTempFile(&tmp, "global/SKILL.md", "---\nname: exact-picker\ndescription: global skill\n---\nGLOBAL BODY\n");
    try test_env.writeTempFile(&tmp, "workspace/SKILL.md", "---\nname: exact-picker\ndescription: workspace skill\n---\nWORKSPACE BODY\n");
    const global_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "global");
    defer alloc.free(global_path);
    const workspace_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_path);
    const skill_runtime = @import("../../skills/skill_runtime.zig");
    const skills = [_]skill_runtime.Skill{
        .{ .name = "exact-picker", .description = "global skill", .path = global_path, .source = .global_reirin },
        .{ .name = "exact-picker", .description = "workspace skill", .path = workspace_path, .source = .workspace_shared },
    };
    const user: types.UserTurn = .{ .text = @constCast("$exact-picker inspect the exact selection"), .presentation_id = "skill-draft" };
    var references = try skill_runtime.collectExplicitSkillReferences(alloc, user.text, &skills);
    defer references.deinit(alloc);
    var section = try skill_invocation.buildExplicitPromptSection(alloc, .{ .skills = &skills }, references, &.{.{ .name = "exact-picker", .path = workspace_path }}, .{}, null);
    defer section.deinit(alloc);
    try std.testing.expect(std.mem.find(u8, section.text, "WORKSPACE BODY") != null);
    try std.testing.expect(std.mem.find(u8, section.text, "GLOBAL BODY") == null);
    const notice = section.humanLoadNotice().?;
    try std.testing.expectEqual(@as(usize, 0), notice.failed);
    try std.testing.expect(notice.details == null);

    for ([_]bool{ false, true }) |cancelled| {
        var state = try initTestAcpState(alloc, "/workspace", .ask);
        defer state.deinit();
        var capture: Capture = .{ .model = .init(alloc), .client = .init(alloc) };
        defer capture.model.deinit();
        defer capture.client.deinit();
        const initial = try std.json.parseFromSlice(std.json.Value, alloc,
            \\{"session":{"session_id":"skill-session","title":"Skills","workspace_root":"/workspace",
            \\"created_at_ms":1,"updated_at_ms":1,"running":false,"background_turns":0,"attention":0,"model":"model","attached_clients":1,"history_len":0},
            \\"seq":0,"blocks":[],"draft":{"revision":0,"text":"","attachments":[],"skills":[]},"interactions":[],
            \\"status":{"phase":"idle","label":"Idle"},"progress":{"nodes":[]},"activity":[],"children":[],"background":[],"usage":{},
            \\"config":{"model":"model","provider":"provider","fast_mode":false,"permission_mode":"ask","workspaces":["/workspace"]}}
        , .{});
        defer initial.deinit();
        try capture.client.apply_snapshot(initial.value);
        state.writer = jsonrpc.Writer.initCallback(&capture, Capture.write);
        state.output_context = &capture;
        state.output_event_fn = Capture.event;
        var ctx: AcpContext = .{ .alloc = alloc, .state = &state, .session_id = state.active_session.?.session_id };
        const deps = agentRuntimeDeps(&ctx);
        try capture.model.apply(.{ .begin_prompt = user });
        try deps.pushSkillLoadNotice(notice);
        try std.testing.expectEqual(@as(usize, 1), capture.writes);
        const summary_id = try alloc.dupe(u8, capture.model.blocks.items[1].block_id);
        defer alloc.free(summary_id);
        try capture.model.apply(.{ .assistant_presentation = .{ .text = @constCast("exact picker selection complete") } });
        try capture.drain();
        try capture.check(summary_id, false);
        if (cancelled) try capture.model.cancelTurn(1);
        const turn: types.HistoryTurn = if (cancelled)
            .{ .interrupted = .{ .user = user, .assistant = @constCast("exact picker selection complete"), .terminal_reason = .cancelled, .cancellation_origin = .turn } }
        else
            .{ .assistant = .{ .user = user, .assistant = @constCast("exact picker selection complete") } };
        try capture.model.apply(.{ .finish_prompt = .{ .turn = turn } });
        try capture.drain();
        try capture.check(summary_id, cancelled);
        for (0..2) |_| {
            try capture.model.rebuildKeepingQueue(&.{turn});
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const reset = try @import("../snapshot_value.zig").borrow(arena.allocator(), .{ .type = "blocks_reset", .blocks = capture.model.blocks.items }, .{});
            try capture.reduce(reset);
            try capture.check(summary_id, cancelled);
        }
    }
}

test "ACP context warning deduplicates across independent hosted root states" {
    const Capture = struct {
        writes: usize = 0,
        fn write(raw: ?*anyopaque, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.writes += 1;
        }
    };
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/workspace", .ask);
    defer state.deinit();
    var first = try initTestAcpState(alloc, "/workspace", .ask);
    defer first.deinit();
    var second = try initTestAcpState(alloc, "/workspace", .ask);
    defer second.deinit();
    var capture: Capture = .{};
    state.writer = jsonrpc.Writer.initCallback(&capture, Capture.write);
    var ctx: AcpContext = .{ .alloc = alloc, .state = &state, .session_id = "session_1", .session_override = &first.active_session.? };
    try pushContextNotice(&ctx, "project instruction file exceeds context limit");
    ctx.session_override = &second.active_session.?;
    try pushContextNotice(&ctx, "project instruction file exceeds context limit");
    try std.testing.expectEqual(@as(usize, 1), capture.writes);
    try pushContextNotice(&ctx, "different context limit warning");
    try std.testing.expectEqual(@as(usize, 2), capture.writes);
}

test "ACP skill diagnostics project once independently of startup transcript retention" {
    const alloc = std.testing.allocator;
    const diagnostics = [_]skill_contract.SkillDiagnostic{.{
        .path = "/workspace/.agents/skills/malformed",
        .source = .workspace_shared,
        .scope = .candidate,
        .cause = .{ .invalid_metadata = .duplicate_recognized_key },
    }};
    var canonical: std.Io.Writer.Allocating = .init(alloc);
    defer canonical.deinit();
    try @import("../../skills/skill_runtime.zig").writeDiagnosticSummary(alloc, &canonical.writer, &diagnostics, .{});
    const Capture = struct {
        expected: []const u8,
        chunks: usize = 0,
        notices: usize = 0,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings("session/update", parsed.value.object.get("method").?.string);
            const update = parsed.value.object.get("params").?.object.get("update").?.object;
            try std.testing.expectEqualStrings("agent_message_chunk", update.get("sessionUpdate").?.string);
            const content = update.get("content").?.object;
            try std.testing.expectEqualStrings("text", content.get("type").?.string);
            try std.testing.expectEqualStrings(self.expected, content.get("text").?.string);
            self.chunks += 1;
        }

        fn output(raw: *anyopaque, _: u64, event: worker_runtime.WorkerEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(event == .semantic_notice);
            try std.testing.expectEqual(types.NoticeVisibility.full_only, event.semantic_notice.visibility);
            try std.testing.expectEqualStrings(self.expected, event.semantic_notice.body.literal);
            self.notices += 1;
        }
    };
    for ([_]bool{ true, false }) |startup_retained| {
        var state = try initTestAcpState(alloc, "/workspace", .ask);
        defer state.deinit();
        const session = &state.active_session.?;
        if (startup_retained) try std.testing.expect(try session.session_rt.claimContextNotice(alloc, canonical.written()));
        var capture: Capture = .{ .expected = canonical.written() };
        state.writer = jsonrpc.Writer.initCallback(&capture, Capture.write);
        var roots = try background.Runtime.init(alloc, .{
            .session_id = session.session_id,
            .session = &session.session_rt,
            .writable = null,
            .write_mutex = &session.session_write_mutex,
            .output_context = &capture,
            .output_fn = Capture.output,
        });
        defer roots.deinit();
        for (0..2) |_| {
            const root = try roots.prepare(.{ .request = "diagnose skills", .base_state = session });
            defer roots.discard(root);
            var ctx: AcpContext = .{ .alloc = alloc, .state = &state, .session_id = session.session_id, .session_override = &root.state, .root = root };
            const deps = agentRuntimeDeps(&ctx);
            const notice: skill_contract.DiscoveryNotice = .{ .canonical_text = canonical.written(), .diagnostics = &diagnostics };
            try deps.pushSkillDiscoveryNotice(notice, .{});
            try deps.pushSkillDiscoveryNotice(notice, .{});
        }
        try std.testing.expectEqual(@as(usize, 1), capture.chunks);
        try std.testing.expectEqual(@as(usize, if (startup_retained) 0 else 1), capture.notices);
        try std.testing.expect(!try session.session_rt.claimContextNotice(alloc, canonical.written()));
    }
}

fn initTestAcpState(alloc: Allocator, workspace_root: []const u8, mode: PermissionMode) !server.ServerState {
    const owned_workspace = try mem_utils.dupe(alloc, workspace_root);
    errdefer mem_utils.free(alloc, owned_workspace);
    const session_id = try mem_utils.dupe(alloc, "session_1");
    errdefer mem_utils.free(alloc, session_id);
    const model = try mem_utils.dupe(alloc, "test-model");
    errdefer mem_utils.free(alloc, model);
    const api_key = try mem_utils.dupe(alloc, "test-api-key");
    errdefer mem_utils.free(alloc, api_key);
    const managed_executions = try @import("../../execution/managed_execution.zig").SharedRuntime.create(alloc);
    errdefer managed_executions.release();

    const cfg = testServerConfig();
    return .{
        .alloc = alloc,
        .managed_executions = managed_executions,
        .cfg = cfg,
        .writer = jsonrpc.Writer.init(),
        .workspace_root = owned_workspace,
        .api_key = api_key,
        .credential_source = .configured,
        .web_search_runtime = @import("../../tooling/web_search_runtime.zig").Runtime.init(.{}),
        .active_session = .{
            .session_id = session_id,
            .model = model,
            .mode = "normal",
            .workspace_root = owned_workspace,
            .api_key = api_key,
            .credential_source = .configured,
            .agent_step_limit = 4,
            .max_tool_result_bytes = 1024 * 1024,
            .fast_mode = false,
            .effort = .auto,
            .permission_mode = mode,
            .permission_rules = .{},
            .session_rt = .{},
            .cancel_flag = std.atomic.Value(bool).init(false),
            .pending_prompt_id = null,
        },
    };
}

test "hosted prompt includes reply style guidance only when explicitly configured" {
    const Style = @import("../../config/output_style.zig").Style;
    const Fixture = struct {
        fn prompt(style: Style) []const u8 {
            return style.id();
        }
    };
    var state = try initTestAcpState(std.testing.allocator, "/tmp/workspace", .ask);
    defer state.deinit();
    state.cfg.prompt_policy.output_style_prompt_fn = Fixture.prompt;
    const session = &state.active_session.?;
    const sections: AgentConfigSections = .{ .custom_tool_guidance = "" };

    try std.testing.expectEqualStrings("", buildAgentConfig(&state, session, sections, false).output_style_prompt);
    state.output_style_explicit = true;
    try std.testing.expectEqualStrings("result_first", buildAgentConfig(&state, session, sections, false).output_style_prompt);
    state.output_style = .explain;
    try std.testing.expectEqualStrings("explain", buildAgentConfig(&state, session, sections, false).output_style_prompt);
}

test "root feature tools stay frozen per root and only native interactive roots advertise them" {
    if (comptime host_target.is_wasm) return test_tier.skip(.platform_unsupported, "session command services are native only");
    const collections = @import("../../shared/collections.zig");
    const alloc = std.testing.allocator;
    var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var owner: session_host.SessionHost = .{
        .alloc = alloc,
        .runtime = try initTestAcpState(alloc, home.root, .ask),
        .environment = try @import("../environment.zig").Environment.init(alloc, &home.environ),
        .events = @import("../event_log.zig").EventLog.init(alloc),
        .transcript = @import("../transcript.zig").TranscriptModel.init(alloc),
        .interactions = interactions.Broker.init(alloc, ""),
        .capture = false,
    };
    defer owner.deinit();
    const state = &owner.runtime;
    const session = &state.active_session.?;
    state.cfg.interactive_admission = true;
    try state.ensureManagedExecutions();
    // A plain engine without command services has no service-owned tools.
    try std.testing.expect(RootFeatures.capture(state, session) == null);
    state.command_host = &owner;
    var first: AcpContext = .{ .alloc = alloc, .state = state, .session_id = "session_1", .root_features = RootFeatures.capture(state, session) };
    var second: AcpContext = .{ .alloc = alloc, .state = state, .session_id = "session_1", .root_features = RootFeatures.capture(state, session) };
    var first_projection = try tool_projection_mod.buildModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, rootProjectionOptions(&first, session, .ask, false, false, first.root_features));
    defer first_projection.deinit(alloc);
    var second_projection = try tool_projection_mod.buildModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, rootProjectionOptions(&second, session, .ask, false, false, second.root_features));
    defer second_projection.deinit(alloc);
    try std.testing.expect(!collections.containsString(first_projection.advertised_names, "plan"));
    try std.testing.expect(!collections.containsString(second_projection.advertised_names, "plan"));
    try std.testing.expect(!collections.containsString(first_projection.advertised_names, "review"));
    try std.testing.expect(!collections.containsString(second_projection.advertised_names, "review"));
    // Children and plain ACP or restricted turns never receive the hooks.
    var child: AcpContext = .{ .alloc = alloc, .state = state, .session_id = "session_1" };
    var child_projection = try tool_projection_mod.buildModelToolProjectionForSet(alloc, builtin_tools.advertisement_set, rootProjectionOptions(&child, session, .ask, false, false, null));
    defer child_projection.deinit(alloc);
    for ([_][]const u8{ "plan", "review" }) |name| try std.testing.expect(!collections.containsString(child_projection.advertised_names, name));
    state.cfg.interactive_admission = false;
    try std.testing.expect(RootFeatures.capture(state, session) == null);
    state.cfg.interactive_admission = true;
    state.cfg.minimal_kernel = true;
    try std.testing.expect(RootFeatures.capture(state, session) == null);
    state.cfg.minimal_kernel = false;
}

test "fresh feature capture gathers ordinary project instructions without admitting a root turn" {
    if (comptime host_target.is_wasm) return test_tier.skip(.platform_unsupported, "native project context capture");
    const support = @import("../../agent/runtime/tests/support.zig");
    const test_env = @import("../../shared/test_env.zig");
    const alloc = std.testing.allocator;
    var home: test_env.LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    const project_goal = "DREAM_INITIAL_CONTEXT_817: Design an export endpoint while preserving the existing reader.";
    try test_env.writeTempFile(&home.tmp, "workspace/AGENTS.md", project_goal);
    for ([_]bool{ true, false }) |context_enabled| {
        var gateway = support.FakeGateway.init(alloc, &.{});
        defer gateway.deinit();
        var state = try initTestAcpState(alloc, home.root, .ask);
        defer state.deinit();
        state.cfg.auth_mode = .host_managed;
        state.cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider() };
        state.cfg.context_registry = .{ .default_provider = @import("../../../builtins/context.zig").provider };
        state.context_enabled = context_enabled;
        const session = &state.active_session.?;
        session.provider = support.fakeProviderId();
        _ = try session.session_rt.agent.recordHostReminder(.setting_change, "Keep this pending root reminder.", "initial-feature-capture");

        var snapshot = try captureFeatureSnapshot(&state);
        defer snapshot.deinit();
        const body = (try snapshot.provider.buildRequest(alloc, snapshot.data)).?;
        defer alloc.free(body);
        try std.testing.expectEqual(context_enabled, std.mem.find(u8, body, project_goal) != null);
        try std.testing.expect(state.context_snapshot.contribution == null);
        try std.testing.expectEqual(@as(usize, 0), state.context_snapshot.delivered_sources.len);
        try std.testing.expectEqual(@as(usize, 0), gateway.admitted_requests);
        try std.testing.expectEqual(@as(usize, 0), gateway.request_bodies.items.len);
        const agent = &session.session_rt.agent;
        try std.testing.expectEqual(@as(usize, 0), agent.history.items.len);
        try std.testing.expectEqual(@as(usize, 1), agent.pending_reminders.items.len);
        try std.testing.expect(agent.fresh);
        try std.testing.expect(!agent.prefixIsPinned());
        try std.testing.expect((try agent.review_snapshot()) == null);
        // The worker hold is released, so an ordinary root can still start.
        try std.testing.expect(state.worker.tryHoldTurnStart());
        state.worker.releaseTurnStartHold();

        // Ordinary admission gathers through the same configured provider. Its
        // static section must already exist in the initial read-only capture.
        try refreshProjectContext(&state, alloc, &.{}, &.{}, null);
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        var ctx: AcpContext = .{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        var ordinary: std.ArrayList(ChatMessage) = .empty;
        try appendStaticContext(@ptrCast(&ctx), arena_state.allocator(), null, &ordinary);
        for (ordinary.items) |expected| {
            var found = false;
            for (snapshot.data.instructions) |captured| {
                if (captured.role == expected.role and std.mem.eql(u8, captured.content orelse "", expected.content orelse "")) {
                    found = true;
                    break;
                }
            }
            try std.testing.expect(found);
        }
    }
}

test "feature capture refuses while a root turn holds the worker" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    try std.testing.expect(state.worker.tryHoldTurnStart());
    defer state.worker.releaseTurnStartHold();
    if (comptime host_target.is_wasm) {
        try std.testing.expectError(error.FeatureSnapshotUnavailable, captureFeatureSnapshot(&state));
    } else {
        try std.testing.expectError(error.WorkerBusy, captureFeatureSnapshot(&state));
    }
}

test "host root action snapshots share canonical grants and denies without borrowing mutable authority" {
    if (comptime host_target.is_wasm) return test_tier.skip(.platform_unsupported, "hosted root authority requires native session services");
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    const canonical = &state.active_session.?;
    var roots = try background.Runtime.init(alloc, .{ .session_id = canonical.session_id, .session = &canonical.session_rt, .writable = null, .write_mutex = &canonical.session_write_mutex, .authority_mutex = &state.subagent_authority_mutex });
    defer roots.deinit();
    const first = try roots.prepare(.{ .request = "first", .base_state = canonical });
    defer roots.discard(first);
    const second = try roots.prepare(.{ .request = "second", .base_state = canonical });
    defer roots.discard(second);
    var first_context: AcpContext = .{ .alloc = alloc, .state = &state, .session_id = canonical.session_id, .session_override = &first.state, .root = first };
    var second_context: AcpContext = .{ .alloc = alloc, .state = &state, .session_id = canonical.session_id, .session_override = &second.state, .root = second };
    const first_authority = first_context.toolContext().read_action_authority.?;
    const second_authority = second_context.toolContext().read_action_authority.?;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const before = try second_authority.resolve_fn(second_authority.context, arena.allocator());
    try first_authority.grant_fn.?(first_authority.context, "run_command", "echo approved");
    const approved = try second_authority.resolve_fn(second_authority.context, arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), before.grants.len);
    try std.testing.expectEqual(@as(usize, 1), approved.grants.len);
    try std.testing.expectEqualStrings("echo approved", approved.grants[0].target_path);
    {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        types.freePermissionGrantSlice(alloc, canonical.session_grants);
        canonical.session_grants = &.{};
        state.permission_rules = try permissions.ownedRuleSet(alloc, "run_command", "*", .deny);
        canonical.permission_rules = state.permission_rules;
        canonical.permission_mode = .auto;
    }
    const denied = try second_authority.resolve_fn(second_authority.context, arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), denied.grants.len);
    try std.testing.expectEqual(types.PermissionAction.deny, denied.rules.rules[0].action);
    try std.testing.expectEqual(PermissionMode.auto, denied.mode);
    try std.testing.expectEqualStrings("echo approved", approved.grants[0].target_path);
    try std.testing.expectEqual(@as(usize, 0), second.state.session_grants.len);
    try std.testing.expectEqual(PermissionMode.ask, second.state.permission_mode);
    second_context.session_id = "replaced-session";
    try std.testing.expectError(error.ReadActionAuthorityUnavailable, second_authority.resolve_fn(second_authority.context, arena.allocator()));
}

test "ACP broker capabilities and human permissions do not use client RPC" {
    const Capture = struct {
        writes: usize = 0,

        fn write(raw: ?*anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.writes += 1;
            return error.UnexpectedClientRpc;
        }
    };
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    try state.ensureManagedExecutions();
    var capture: Capture = .{};
    state.writer = jsonrpc.Writer.initCallback(&capture, Capture.write);
    var ctx: AcpContext = .{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    var responder: AcpElicitationResponderContext = .{
        .acp = &ctx,
        .tool_call_id = "permission-call",
        .operation_cancel_flag = &state.active_session.?.cancel_flag,
    };
    defer responder.deinit();
    try std.testing.expect(responder.responder() == null);
    state.client_elicitation = .{ .form = true };
    try std.testing.expect(responder.responder().?.capabilities.form);
    try std.testing.expect(!responder.responder().?.capabilities.url);
    state.client_elicitation = .{};
    var broker = interactions.Broker.init(alloc, "session_1");
    defer broker.deinit();
    state.interaction_broker = &broker;
    // Owning a broker must not grant plain ACP unadvertised interaction modes.
    try std.testing.expect(responder.responder() == null);
    try std.testing.expect(ctx.toolContext().interaction_broker == null);
    state.client_elicitation = .{ .form = true };
    try std.testing.expect(responder.responder().?.capabilities.form);
    try std.testing.expect(!responder.responder().?.capabilities.url);
    state.client_elicitation = .{};
    state.cfg.interactive_admission = true;
    try std.testing.expect(responder.responder().?.capabilities.form);
    try std.testing.expect(responder.responder().?.capabilities.url);
    try std.testing.expect(ctx.toolContext().interaction_broker == &broker);
    state.active_session.?.cancel_flag.store(true, .release);
    const outcome = try tool_admission.requestPermissionOutcome(ctx.toolContext().admissionInput(), arena_state.allocator(), .{
        .id = "permission-call",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch broker-test.txt\"}",
    }, .ask, &.{});
    try std.testing.expectEqual(ToolPermissionDecision.deny, outcome.decision);
    try std.testing.expectEqual(types.ToolPermissionDenialReason.user_denied, outcome.denial_reason.?);
    try std.testing.expectEqual(@as(usize, 0), capture.writes);
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
}

test "ACP broker MCP form elicitation asks main's localized question and leaves nothing pending on cancel" {
    const Capture = struct {
        writes: usize = 0,
        opened: usize = 0,
        localized_prompt: bool = false,
        resolutions: usize = 0,

        fn write(raw: ?*anyopaque, _: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.writes += 1;
            return error.UnexpectedClientRpc;
        }

        fn event(raw: *anyopaque, value: interactions.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (value) {
                .opened => |opened| if (opened.kind == .question) {
                    self.opened += 1;
                    var parsed = std.json.parseFromSlice(std.json.Value, std.testing.allocator, opened.json, .{}) catch return;
                    defer parsed.deinit();
                    const questions = parsed.value.object.get("questions") orelse return;
                    const prompt = questions.array.items[0].object.get("prompt") orelse return;
                    self.localized_prompt = prompt == .string and
                        std.mem.startsWith(u8, prompt.string, "MCP server fixture requests confirmed") and
                        std.mem.find(u8, prompt.string, "Reason: Continue?") != null;
                },
                .question_resolution => self.resolutions += 1,
                else => {},
            }
        }
    };
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture: Capture = .{};
    state.writer = jsonrpc.Writer.initCallback(&capture, Capture.write);
    var broker = interactions.Broker.init(alloc, "session_1");
    defer broker.deinit();
    broker.setSink(.{ .ctx = &capture, .event_fn = Capture.event });
    state.interaction_broker = &broker;
    state.cfg.interactive_admission = true;
    var ctx: AcpContext = .{ .alloc = alloc, .state = &state, .session_id = "session_1", .active_turn_id = 4 };
    state.active_session.?.cancel_flag.store(true, .release);
    var responder: AcpElicitationResponderContext = .{
        .acp = &ctx,
        .tool_call_id = "mcp-call",
        .operation_cancel_flag = &state.active_session.?.cancel_flag,
    };
    defer responder.deinit();
    const input = responder.responder() orelse return error.TestExpectedBrokerResponder;
    try std.testing.expectError(error.Cancelled, input.respond(alloc, .{
        .wire = .modern_mcp,
        .server_name = "fixture",
        .operation = .{ .tools_call = "echo" },
        .connection_generation = 1,
        .client_generation = 1,
        .catalog_generation = 1,
        .request_generation = 1,
        .auth_generation = 1,
        .deadline_ms = std.math.maxInt(i64),
    }, .{
        .input_requests_json = "{\"form\":{\"method\":\"elicitation/create\",\"params\":{\"message\":\"Continue?\",\"requestedSchema\":{\"type\":\"object\",\"properties\":{\"confirmed\":{\"type\":\"boolean\"}},\"required\":[\"confirmed\"]}}}}",
    }));
    try std.testing.expectEqual(@as(usize, 1), capture.opened);
    try std.testing.expect(capture.localized_prompt);
    // MCP form answers never enter the transcript as question resolutions.
    try std.testing.expectEqual(@as(usize, 0), capture.resolutions);
    try std.testing.expectEqual(@as(usize, 0), capture.writes);
    try std.testing.expectEqual(@as(usize, 0), state.pending_outbound.count());
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
}

test "ACP publishes one qualified finish per committed prompt without duplicating assistant blocks" {
    if (comptime host_target.is_wasm) return;
    const support = @import("../../agent/runtime/tests/support.zig");
    const transcript = @import("../../host/transcript.zig");
    const Capture = struct {
        model: transcript.TranscriptModel,
        finishes: usize = 0,
        qualified: usize = 0,

        fn event(raw: *anyopaque, value: worker_runtime.WorkerEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (value == .finish_prompt) {
                self.finishes += 1;
                if (value.finish_prompt.terminal_outcome != null) self.qualified += 1;
            }
            try self.model.apply(value);
            self.model.clearEvents();
        }
    };
    const alloc = std.testing.allocator;
    var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var output = try tmp.dir.createFile(io_mod.getIo(), "single-finish.jsonl", .{});
    defer output.close(io_mod.getIo());
    var gateway = support.FakeGateway.init(alloc, &.{ .{ .content = "FIRST_ANSWER" }, .{ .content = "SECOND_ANSWER" } });
    defer gateway.deinit();
    var state = try initTestAcpState(alloc, home.root, .ask);
    defer state.deinit();
    state.writer = .{ .stdout = output };
    state.cfg.auth_mode = .host_managed;
    state.cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider() };
    state.context_enabled = false;
    state.active_session.?.provider = support.fakeProviderId();
    var capture = Capture{ .model = transcript.TranscriptModel.init(alloc) };
    defer capture.model.deinit();
    state.output_context = &capture;
    state.output_event_fn = Capture.event;
    for ([_][]const u8{ "first task", "followup task" }, 1..) |text, turn_id| {
        const params = try std.json.Stringify.valueAlloc(alloc, .{ .sessionId = "session_1", .prompt = .{.{ .type = "text", .text = text }} }, .{});
        defer alloc.free(params);
        var msg = jsonrpc.Message{ .id = .{ .integer = @intCast(turn_id) }, .method = "session/prompt", .params_raw = params };
        const outcome = try handlePrompt(&state, alloc, &msg, "normal", .ask, null, null, null);
        try std.testing.expectEqual(acp_types.StopReason.end_turn, outcome.stop_reason);
    }
    try std.testing.expectEqual(@as(usize, 2), capture.finishes);
    try std.testing.expectEqual(capture.finishes, capture.qualified);
    var assistants: usize = 0;
    for (capture.model.blocks.items) |block| {
        if (block.kind != .assistant) continue;
        const text = try block.text.?.render(alloc, .en);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(if (assistants == 0) "FIRST_ANSWER" else "SECOND_ANSWER", text);
        assistants += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), assistants);
}

test "host permission presentation belongs to its original root rather than another active prompt" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    try state.ensureManagedExecutions();
    state.cfg.interactive_admission = true;
    var broker = interactions.Broker.init(alloc, "session_1");
    defer broker.deinit();
    state.interaction_broker = &broker;
    const Capture = struct {
        json: ?[]u8 = null,
        failure: ?anyerror = null,

        fn event(raw: *anyopaque, value: interactions.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (value == .opened) self.json = std.testing.allocator.dupe(u8, value.opened.json) catch |err| {
                self.failure = err;
                return;
            };
        }
    };
    var capture: Capture = .{};
    defer if (capture.json) |json| alloc.free(json);
    broker.setSink(.{ .ctx = &capture, .event_fn = Capture.event });
    const canonical = &state.active_session.?;
    canonical.interaction_broker = &broker;
    var roots = try background.Runtime.init(alloc, .{ .session_id = canonical.session_id, .session = &canonical.session_rt, .writable = null, .write_mutex = &canonical.session_write_mutex, .authority_mutex = &state.subagent_authority_mutex });
    defer roots.deinit();
    const original_text = "ORIGINAL_ROOT " ++ "界" ** 100;
    const original = try roots.prepare(.{ .request = original_text, .base_state = canonical });
    defer roots.discard(original);
    const other = try roots.prepare(.{ .request = "A different foreground request", .base_state = canonical });
    defer roots.discard(other);
    original.state.cancel_flag.store(true, .release);
    var ctx: AcpContext = .{
        .alloc = alloc,
        .state = &state,
        .session_id = canonical.session_id,
        .session_override = &original.state,
        .root = original,
        .active_turn_id = other.owner.id,
        .root_request = other.owner.request,
    };
    const tool_context = ctx.toolContext();
    try std.testing.expectEqual(original.owner.id, tool_context.root_turn_id);
    var response = try requestAcpPermission(&ctx, alloc, .{ .label = "Run root command", .root_request = other.owner.request, .command = "touch original-root.txt" }, .{
        .id = "root-permission",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"touch original-root.txt\"}",
    }, null, null);
    defer response.deinit();
    if (capture.failure) |err| return err;
    var interaction = try std.json.parseFromSlice(std.json.Value, alloc, capture.json orelse return error.TestUnexpectedResult, .{});
    defer interaction.deinit();
    var turn_id_buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&turn_id_buffer, "t{d}", .{original.owner.id}), interaction.value.object.get("turn_id").?.string);
    const root_request = interaction.value.object.get("presentation").?.object.get("root_request").?.string;
    try std.testing.expectEqualStrings(@import("../../shared/text_utils.zig").utf8PrefixByBytes(original_text, permission_request.max_root_request_bytes), root_request);
    try std.testing.expect(std.unicode.utf8ValidateSlice(root_request));
}

test "ACP broker question resumes a mock-provider turn without terminal input" {
    if (comptime host_target.is_wasm) return;
    const support = @import("../../agent/runtime/tests/support.zig");
    const preamble = "PRE_QUESTION_ASSISTANT_START\n\n## Streaming boundary\n\n" ++ "- complete **Markdown** row with `inline code`\n" ** 96 ++ "\nPRE_QUESTION_ASSISTANT_END";
    const Publication = struct {
        expected: []const u8,
        finished_reply: ?[]u8 = null,
        source: std.ArrayList(u8) = .empty,
        question_opened: bool = false,
        failure: ?anyerror = null,

        fn output(raw: *anyopaque, event: worker_runtime.WorkerEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .assistant_presentation and event.assistant_presentation == .text) try self.source.appendSlice(std.testing.allocator, event.assistant_presentation.text);
            if (event == .finish_prompt and event.finish_prompt.turn == .assistant) self.finished_reply = try std.testing.allocator.dupe(u8, event.finish_prompt.turn.assistant.assistant);
        }

        fn opened(raw: *anyopaque, event: interactions.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event != .opened or event.opened.kind != .question) return;
            self.question_opened = true;
            self.assertPublished() catch |err| {
                self.failure = err;
            };
        }

        fn assertPublished(self: *@This()) !void {
            try std.testing.expectEqualStrings(self.expected, self.source.items);
        }
    };
    const Responder = struct {
        broker: *interactions.Broker,
        stop: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.answer() catch |err| {
                self.failure = err;
                self.broker.cancelAll();
            };
        }

        fn answer(self: *@This()) !void {
            const alloc = std.testing.allocator;
            while (!self.stop.load(.acquire)) {
                const json = try self.broker.pendingJson(alloc);
                defer alloc.free(json);
                var pending = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
                defer pending.deinit();
                if (pending.value.array.items.len == 0) {
                    try io_mod.getIo().sleep(.fromMilliseconds(1), .awake);
                    continue;
                }
                const interaction = pending.value.array.items[0].object;
                try std.testing.expectEqualStrings("question", interaction.get("kind").?.string);
                try std.testing.expectEqualStrings("t71", interaction.get("turn_id").?.string);
                try std.testing.expectEqualStrings("root", interaction.get("origin").?.object.get("kind").?.string);
                var answer_json = try std.json.parseFromSlice(std.json.Value, alloc, "{\"answers\":[{\"id\":\"0\",\"selected\":[\"1\"]}]}", .{});
                defer answer_json.deinit();
                try self.broker.respond(11, interaction.get("interaction_id").?.string, answer_json.value);
                return;
            }
        }
    };
    const alloc = std.testing.allocator;
    var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-broker-question.jsonl", .{});
    defer capture.close(io_mod.getIo());
    const calls = [_]ToolCall{.{
        .id = "choose-test-runner",
        .name = "ask_user_question",
        .arguments_json = "{\"questions\":[{\"question\":\"Which private runner?\",\"options\":[{\"label\":\"Node\"},{\"label\":\"Bun\"}]}]}",
    }};
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .chunks = &.{ preamble[0..31], preamble[31..] }, .content = preamble, .tool_calls = &calls },
        .{ .content = "Use the selected Bun runner." },
    });
    defer gateway.deinit();
    var state = try initTestAcpState(alloc, home.root, .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    state.cfg.auth_mode = .host_managed;
    state.cfg.interactive_admission = true;
    state.cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider() };
    state.context_enabled = false;
    state.active_session.?.provider = support.fakeProviderId();
    state.worker.next_question_request_id = 0;
    state.host_turn_id = 71;
    var publication: Publication = .{ .expected = preamble };
    defer if (publication.finished_reply) |reply| alloc.free(reply);
    defer publication.source.deinit(alloc);
    state.output_context = &publication;
    state.output_event_fn = Publication.output;
    var broker = interactions.Broker.init(alloc, "session_1");
    defer broker.deinit();
    broker.setSink(.{ .ctx = &publication, .event_fn = Publication.opened });
    state.interaction_broker = &broker;
    var responder: Responder = .{ .broker = &broker };
    const thread = try std.Thread.spawn(.{}, Responder.run, .{&responder});
    var joined = false;
    defer if (!joined) {
        responder.stop.store(true, .release);
        broker.cancelAll();
        thread.join();
    };
    var msg: jsonrpc.Message = .{
        .id = .{ .integer = 7 },
        .method = "session/prompt",
        .params_raw = "{\"sessionId\":\"session_1\",\"prompt\":[{\"type\":\"text\",\"text\":\"Ask which private test runner I want, then describe the selection.\"}]}",
    };
    const outcome = try handlePrompt(&state, alloc, &msg, "normal", .ask, null, null, null);
    responder.stop.store(true, .release);
    thread.join();
    joined = true;
    try std.testing.expect(responder.failure == null);
    if (publication.failure) |err| return err;
    try std.testing.expect(publication.question_opened);
    try std.testing.expect(std.mem.indexOf(u8, publication.finished_reply orelse return error.TestExpectedCommittedReply, "Use the selected Bun runner.") != null);
    try std.testing.expectEqual(acp_types.StopReason.end_turn, outcome.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), gateway.index);
    try support.expectGatewayPromptTextCount(&gateway, 1, "\"answer\":\"Bun\"", 1);
    try std.testing.expect(state.worker.pending_question_shared == null);
    try std.testing.expectEqual(@as(usize, 0), broker.pendingCount());
}

test "ACP computer runtime persists lazily until its root session closes" {
    try test_tier.requireSlow();
    if (comptime host_target.is_wasm) return;
    const alloc = std.testing.allocator;
    var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    for ([_]bool{ false, true }) |saved| {
        var state = try initTestAcpState(alloc, home.root, .ask);
        defer state.deinit();
        try std.testing.expect(!try server.configureComputerRuntime(&state));
        state.computer_use = true;
        try std.testing.expect(try server.configureComputerRuntime(&state));
        if (saved) {
            state.active_session.?.store = try session_store.Store.initFromHome(alloc, home.home, home.root);
            state.active_session.?.writable = try state.active_session.?.store.?.startWritableSession(alloc, .{
                .id = @constCast("session_1"),
                .origin_workspace_root = @constCast(home.root),
                .workspace_root = @constCast(home.root),
                .created_at_ms = 1,
                .updated_at_ms = 1,
                .conversation_language = session_runtime.ConversationLanguage.literal("en"),
                .preferences = .{ .model = @constCast("test-model"), .effort = .auto, .fast_mode = false },
                .history = &.{},
                .total_input_tokens = 0,
                .total_output_tokens = 0,
            });
        }
        try std.testing.expect(try server.configureComputerRuntime(&state));
        const runtime = state.active_session.?.computer_runtime.?;
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1", .active_turn_id = 42 };
        try std.testing.expect(ctx.toolContext().computer_runtime == runtime);
        try std.testing.expectEqual(@as(u64, 42), ctx.toolContext().root_turn_id);
        try std.testing.expectEqual(@as(usize, 0), runtime.states.items.len);
        try std.testing.expect(try server.configureComputerRuntime(&state));
        try std.testing.expect(state.active_session.?.computer_runtime == runtime);
        if (saved) {
            state.active_session.?.writable.?.external_prompt_origin = .persistent_child;
            try std.testing.expect(!try server.configureComputerRuntime(&state));
            try std.testing.expect(ctx.toolContext().computer_runtime == null);
        }
        state.computer_use = false;
        try std.testing.expect(ctx.toolContext().computer_runtime == null);
        try server.releaseActiveSession(&state);
        try std.testing.expect(state.active_session == null);
    }
}

test "ACP desktop session grants use live action authority and reject a replaced session" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    const authority = ctx.toolContext().read_action_authority.?;
    try authority.grant_fn.?(authority.context, "desktop(input)", "buildbox/editor");
    try authority.grant_fn.?(authority.context, "desktop(input)", "buildbox/editor");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const policy = try authority.resolve_fn(authority.context, arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), policy.grants.len);
    try std.testing.expectEqualStrings("desktop(input)", policy.grants[0].tool_name);
    try std.testing.expectEqualStrings("buildbox/editor", policy.grants[0].target_path);
    ctx.session_id = "replaced-session";
    try std.testing.expectError(error.ReadActionAuthorityUnavailable, authority.grant_fn.?(authority.context, "desktop(input)", "buildbox/other"));
    try std.testing.expectEqual(@as(usize, 1), state.active_session.?.session_grants.len);
}

test "ACP read actions refresh full policy and reject a replacement session" {
    const state_mod = @import("../../permissions/session_permission_state.zig");
    const ReadAction = struct {
        fn decision(tc: tool_runtime.Context, arena: Allocator, call: ToolCall) !ToolPermissionDecision {
            const provider = tc.read_action_authority orelse return error.TestExpectedReadAuthority;
            const policy = try provider.resolve_fn(provider.context, arena);
            var input = tc.admissionInput();
            input.permission_grants = policy.grants;
            input.permission_rules = policy.rules;
            input.session_permission_state = &policy.state;
            input.session_permission_state_provider = null;
            input.permission_prompter = null;
            input.auto_classifier = .disabled();
            return (try tool_admission.requestPermissionOutcome(input, arena, call, policy.mode, policy.grants)).decision;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "notes.txt", .data = "one\ntwo\n" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    var state = try initTestAcpState(alloc, workspace, .full_access);
    defer state.deinit();
    var replacement = try initTestAcpState(alloc, workspace, .full_access);
    defer replacement.deinit();
    mem_utils.free(alloc, replacement.active_session.?.session_id);
    replacement.active_session.?.session_id = try mem_utils.dupe(alloc, "session_2");
    // Active sessions borrow configured rules; ServerState owns their storage.
    state.permission_rules = try permissions.ownedRuleSet(alloc, "read_file", "*", .ask);
    state.active_session.?.permission_rules = state.permission_rules;
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1", .captured_permission_mode = .full_access };
    const tc = ctx.toolContext();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: ToolCall = .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"notes.txt\",\"line_count\":1}" };
    try std.testing.expectEqual(ToolPermissionDecision.once, try ReadAction.decision(tc, arena, call));
    state.active_session.?.permission_mode = .ask;
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, try ReadAction.decision(tc, arena, call));
    const target = try tool_admission.permissionTargetForCall(tc.admissionInput(), arena, call);
    try state.active_session.?.retainGrant(alloc, "read_file", target);
    try std.testing.expectEqual(ToolPermissionDecision.once, try ReadAction.decision(tc, arena, call));
    const provider = tc.read_action_authority.?;
    const retained_grants = try provider.resolve_fn(provider.context, arena);
    types.freePermissionGrantSlice(alloc, state.active_session.?.session_grants);
    state.active_session.?.session_grants = &.{};
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, try ReadAction.decision(tc, arena, call));
    try std.testing.expect(permissions.isToolAllowed(retained_grants.grants, "read_file", target));
    const key = try tool_admission.permissionStateKeyForCall(tc.admissionInput(), arena, call);
    try std.testing.expectEqual(state_mod.ApplyStatus.applied, try state.active_session.?.session_rt.applyPermissionEvent(alloc, .{ .set = .{
        .key = key,
        .display_identity = "root exact read allow",
        .decision = .allow,
        .expected_generation = null,
    } }));
    try std.testing.expectEqual(ToolPermissionDecision.once, try ReadAction.decision(tc, arena, call));
    const changed: ToolCall = .{ .id = "changed", .name = "read_file", .arguments_json = "{\"path\":\"notes.txt\",\"line_count\":2}" };
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, try ReadAction.decision(tc, arena, changed));
    const retained = try provider.resolve_fn(provider.context, arena);
    try std.testing.expectEqual(state_mod.ApplyStatus.applied, try state.active_session.?.session_rt.applyPermissionEvent(alloc, .{ .set = .{
        .key = key,
        .display_identity = "root exact read deny",
        .decision = .deny,
        .expected_generation = 1,
    } }));
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, try ReadAction.decision(tc, arena, call));
    state.permission_rules.deinit(alloc);
    state.permission_rules = try permissions.ownedRuleSet(alloc, "read_file", "*", .deny);
    state.active_session.?.permission_rules = state.permission_rules;
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, try ReadAction.decision(tc, arena, changed));
    try std.testing.expectEqual(state_mod.StateDecision.allow, state_mod.decide(retained.state, key));
    try std.testing.expectEqual(permissions.RuleDecision.ask, try permissions.ruleDecisionFor(arena, retained.rules, workspace, "read_file", workspace, .path_existing));
    std.mem.swap(?session_host.State, &state.active_session, &replacement.active_session);
    try std.testing.expectError(error.ReadActionAuthorityUnavailable, provider.resolve_fn(provider.context, arena));
    std.mem.swap(?session_host.State, &state.active_session, &replacement.active_session);
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, try ReadAction.decision(tc, arena, call));
}

test "stripAnsiAlloc returns the original slice for clean text and converts escapes and OSC-8 hyperlinks" {
    const alloc = std.testing.allocator;
    const clean = "plain **markdown** text\n";
    const untouched = try stripAnsiAlloc(alloc, clean);
    try std.testing.expect(untouched.ptr == clean.ptr);

    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "\x1b[31mred\x1b[0m and \x1b]8;;https://example.com\x1b\\link\x1b]8;;\x1b\\", .expected = "red and [link](https://example.com)" },
        .{ .input = "\x1b]8;id=reirin-1;https://ziglang.org/download/\x1b\\Zig downloads\x1b]8;;\x1b\\ ready", .expected = "[Zig downloads](https://ziglang.org/download/) ready" },
        .{ .input = "\x1b]8;;https://example.com\x07docs\x1b]8;;\x07", .expected = "[docs](https://example.com)" },
        .{ .input = "\x1b]8;;https://example.com\x1b\\split chunk", .expected = "[split chunk](https://example.com)" },
    };
    for (cases) |case| {
        const stripped = try stripAnsiAlloc(alloc, case.input);
        defer alloc.free(stripped);
        try std.testing.expectEqualStrings(case.expected, stripped);
    }
}

test "ACP pending tool_call updates keep provider ids stable and dedupe" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var capture = TestRpcCapture.init(alloc);
    defer capture.deinit();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = capture.writer();
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
    };
    defer ctx.deinitPublishedToolCalls();

    const call = ToolCall{
        .id = "provider_call_7",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"ls\",\"api_key\":\"secret-value\"}",
    };
    const first = try ctx.sendToolCallPending(alloc, call);
    const second = try ctx.sendToolCallPending(alloc, call);
    try std.testing.expectEqualStrings("provider_call_7", first);
    try std.testing.expect(first.ptr == second.ptr);
    _ = try ctx.sendToolCallPending(alloc, .{
        .id = "malformed_call",
        .name = "read_file",
        .arguments_json = "{",
        .argument_integrity = .malformed_json,
    });

    var lines = std.mem.splitScalar(u8, capture.written(), '\n');
    var pending_count: usize = 0;
    var malformed_count: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const update = parsed.value.object.get("params").?.object.get("update").?.object;
        try std.testing.expectEqualStrings("tool_call", update.get("sessionUpdate").?.string);
        const call_id = update.get("toolCallId").?.string;
        if (std.mem.eql(u8, call_id, "provider_call_7")) {
            try std.testing.expectEqualStrings("shell", update.get("name").?.string);
            const raw_input = update.get("rawInput").?.object;
            try std.testing.expectEqualStrings("run", raw_input.get("action").?.string);
            try std.testing.expectEqualStrings("ls", raw_input.get("command").?.string);
            try std.testing.expectEqualStrings("[REDACTED]", raw_input.get("api_key").?.string);
            pending_count += 1;
        } else if (std.mem.eql(u8, call_id, "malformed_call")) {
            try std.testing.expect(update.get("rawInput") == null);
            malformed_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), pending_count);
    try std.testing.expectEqual(@as(usize, 1), malformed_count);
}

test "ACP provider search lifecycle publishes only public terminal updates" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var capture = TestRpcCapture.init(alloc);
    defer capture.deinit();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = capture.writer();
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
    };
    defer ctx.deinitPublishedToolCalls();

    try pushToolLifecycle(&ctx, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_1" },
        .tool_name = "exa_search",
        .activity_kind = .read,
    } });
    const completed = types.ToolLifecycleEvent{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_1" },
        .outcome = .{ .kind = .completed, .summary = "Searched web" },
    } };
    try pushToolLifecycle(&ctx, completed);
    try pushToolLifecycle(&ctx, completed);
    try pushToolLifecycle(&ctx, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_2" },
        .tool_name = "perplexity_search",
        .activity_kind = .read,
    } });
    const failed = types.ToolLifecycleEvent{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_2" },
        .outcome = .{ .kind = .failed, .summary = "perplexity_search failed: invalid JSON arguments" },
    } };
    try pushToolLifecycle(&ctx, failed);
    try pushToolLifecycle(&ctx, failed);
    try pushToolLifecycle(&ctx, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_3" },
        .tool_name = "parallel_search",
        .activity_kind = .read,
    } });
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_3" },
        .outcome = .{ .kind = .cancelled, .summary = "Cancelled parallel_search" },
    } });
    try pushToolLifecycle(&ctx, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_4" },
        .tool_name = "exa_search",
        .activity_kind = .read,
    } });
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "provider_search_4" },
        .outcome = .{ .kind = .deferred, .summary = "Deferred exa_search" },
    } });
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "unknown_provider_search" },
        .outcome = .{ .kind = .failed, .summary = "exa_search failed" },
    } });
    try pushToolLifecycle(&ctx, .{ .authoritative_started = .{
        .id = .{ .turn_id = 1, .call_id = "read_1" },
        .reconciles_provisional_call_id = null,
        .tool_name = "read_file",
        .activity_kind = .read,
        .arguments_json = "{\"path\":\"README.md\"}",
    } });
    try pushToolLifecycle(&ctx, .{ .terminal = .{
        .id = .{ .turn_id = 1, .call_id = "read_1" },
        .outcome = .{ .kind = .completed, .summary = "Read README.md" },
    } });

    var lines = std.mem.splitScalar(u8, capture.written(), '\n');
    var provider_pending: usize = 0;
    var provider_completed: usize = 0;
    var provider_failed: usize = 0;
    var read_pending: usize = 0;
    var read_completed: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try std.testing.expect(std.mem.find(u8, line, "exa_search") == null);
        try std.testing.expect(std.mem.find(u8, line, "perplexity_search") == null);
        try std.testing.expect(std.mem.find(u8, line, "parallel_search") == null);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
        defer parsed.deinit();
        const update = parsed.value.object.get("params").?.object.get("update").?.object;
        const call_id = update.get("toolCallId").?.string;
        const session_update = update.get("sessionUpdate").?.string;
        if (std.mem.eql(u8, call_id, "provider_search_1")) {
            if (std.mem.eql(u8, session_update, "tool_call")) {
                provider_pending += 1;
                try std.testing.expectEqualStrings("web_search", update.get("name").?.string);
                try std.testing.expectEqualStrings("search", update.get("kind").?.string);
                try std.testing.expectEqual(@as(usize, 0), update.get("rawInput").?.object.count());
            } else if (std.mem.eql(u8, session_update, "tool_call_update")) {
                provider_completed += 1;
                try std.testing.expectEqualStrings("completed", update.get("status").?.string);
            }
        } else if (std.mem.eql(u8, call_id, "provider_search_2") or
            std.mem.eql(u8, call_id, "provider_search_3"))
        {
            if (std.mem.eql(u8, session_update, "tool_call")) {
                provider_pending += 1;
            } else if (std.mem.eql(u8, session_update, "tool_call_update")) {
                provider_failed += 1;
                try std.testing.expectEqualStrings("failed", update.get("status").?.string);
            }
        } else if (std.mem.eql(u8, call_id, "provider_search_4")) {
            try std.testing.expectEqualStrings("tool_call", session_update);
            provider_pending += 1;
        } else if (std.mem.eql(u8, call_id, "read_1")) {
            if (std.mem.eql(u8, session_update, "tool_call")) read_pending += 1;
            if (std.mem.eql(u8, session_update, "tool_call_update")) read_completed += 1;
        } else {
            return error.TestUnexpectedToolCallId;
        }
    }
    try std.testing.expectEqual(@as(usize, 4), provider_pending);
    try std.testing.expectEqual(@as(usize, 1), provider_completed);
    try std.testing.expectEqual(@as(usize, 2), provider_failed);
    try std.testing.expectEqual(@as(usize, 1), read_pending);
    try std.testing.expectEqual(@as(usize, 0), read_completed);
}

test "ACP prompt propagates context provider errors before pending prompt state" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    // Host-managed auth admits the prompt without a profile provider, so the
    // context gather is the first fallible step.
    state.cfg.auth_mode = .host_managed;
    var msg = jsonrpc.Message{
        .id = .{ .integer = 7 },
        .method = "session/prompt",
        .params_raw = "{\"sessionId\":\"session_1\",\"prompt\":[{\"type\":\"text\",\"text\":\"hello\"}]}",
    };
    const errors = [_]context_contract.ProviderError{
        error.OutOfMemory,
        error.NoSpaceLeft,
        error.WriteFailed,
    };

    for (errors) |expected_error| {
        AcpContextRegistryFixture.reset();
        AcpContextRegistryFixture.gather_error = expected_error;
        try std.testing.expectError(
            expected_error,
            handlePrompt(&state, alloc, &msg, "code", .ask, null, null, null),
        );
        try std.testing.expectEqual(@as(usize, 1), AcpContextRegistryFixture.gather_calls);
        try std.testing.expect(state.active_session.?.pending_prompt_id == null);
        try std.testing.expect(state.context_snapshot.contribution == null);
    }
}

fn createSymlinkOrSkip(dir: std.Io.Dir, target_path: []const u8, link_path: []const u8) !void {
    if (comptime @import("builtin").os.tag == .windows)
        return test_tier.skip(.platform_unsupported, "symlink fixture requires POSIX");
    dir.symLink(std.testing.io, target_path, link_path, .{ .is_directory = false }) catch |err| {
        if (err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "Permission" ++ "Denied")) {
            return test_tier.skip(.platform_unsupported, "symlink creation is not permitted");
        }
        return err;
    };
}

test "ACP orchestration captures failed terminal turns without a JSON-RPC error" {
    const alloc = std.testing.allocator;
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    var capture = turn_capture.TurnCapture.init(alloc);
    defer capture.deinit();
    var ctx = AcpContext{
        .alloc = alloc,
        .state = &state,
        .session_id = "session_1",
        .turn_capture = &capture,
    };
    try finalizeTurn(@ptrCast(&ctx), 8, .failed, null);
    try std.testing.expect(capture.failed);
    try std.testing.expectEqual(acp_types.StopReason.refused, ctx.stop_reason);
}

fn emptyTestBundle(_: *const @import("../../config/configured_provider.zig").Definition) provider_set.Bundle {
    return .{};
}

test "ACP prompt projection replaces stale web search inputs with the search_model route" {
    const alloc = std.testing.allocator;
    const web_search_contract = @import("../../tooling/web_search_contract.zig");
    const web_search_runtime = @import("../../tooling/web_search_runtime.zig");
    const configured_provider = @import("../../config/configured_provider.zig");
    const ProviderState = struct {
        calls: usize = 0,
    };
    const FailingWebSearchProvider = struct {
        fn execute(
            raw_ctx: ?*anyopaque,
            _: Allocator,
            _: web_search_runtime.Inputs,
            _: web_search_contract.ProviderRequest,
            _: ?web_search_contract.ProgressFn,
            _: ?*anyopaque,
        ) anyerror!web_search_contract.ProviderResponse {
            const state: *ProviderState = @ptrCast(@alignCast(raw_ctx orelse return error.TestWebSearchProvider));
            state.calls += 1;
            return error.TestWebSearchProvider;
        }
    };
    var registry = try configured_provider.Registry.parse_json(alloc, "{\"search\":{\"protocol\":\"anthropic-messages\",\"base_url\":\"https://search.invalid\",\"auth\":{\"type\":\"none\"}}}");
    defer registry.deinit(alloc);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var capture = try tmp.dir.createFile(io_mod.getIo(), "acp-web-runtime.jsonl", .{});
    defer capture.close(io_mod.getIo());
    var state = try initTestAcpState(alloc, "/tmp/workspace", .ask);
    defer state.deinit();
    state.writer = .{ .stdout = capture };
    var provider_state = ProviderState{};
    var search_provider = test_web_search_provider;
    search_provider.context = @ptrCast(&provider_state);
    search_provider.execute_fn = FailingWebSearchProvider.execute;
    state.cfg.provider_set = .{
        .definitions = registry.definitions,
        .search_model = try configured_provider.ModelRef.parse(registry, "search/search-model"),
        .configured_fn = emptyTestBundle,
        .search_provider = search_provider,
    };
    var ctx = AcpContext{ .alloc = arena, .state = &state, .session_id = "session_1" };

    ctx.search_runtime.configure(null, .{ .model = "stale-model" });

    var messages: std.ArrayList(ChatMessage) = .empty;
    defer messages.deinit(arena);
    const deps = agentRuntimeDeps(&ctx);
    const append_static = deps.append_static_context orelse return error.TestExpectedEqual;
    try append_static(deps.ctx, arena, null, &messages);
    try deps.append_runtime_context(deps.ctx, arena, &messages);

    const validate = deps.validate_tool_call orelse return error.TestExpectedEqual;
    const validation = try validate(deps.ctx, arena, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"x\"}",
    });
    const session = state.active_session orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("web_search field \"query\" must contain at least two characters", validation.failure);
    try std.testing.expectEqual(@as(usize, 0), provider_state.calls);

    const execute = deps.execute_tool_call;
    const execution = try execute(deps.ctx, .{
        .call_allocator = arena,
        .result_allocator = arena,
        .call = .{
            .id = "search-execute",
            .name = "web_search",
            .arguments_json = "{\"query\":\"current Zig release\"}",
        },
        .authority = .ordinary,
        .session_grants = &.{},
        .advertised_dynamic_tool_names = &.{},
        .max_tool_result_bytes = session.max_tool_result_bytes,
    });
    try std.testing.expectEqual(.failure, execution.status);
    // The default policy admits no backend, so execution stops before the
    // provider; the runtime already carries the search_model route.
    try std.testing.expectEqual(@as(usize, 0), provider_state.calls);
    try std.testing.expect(ctx.search_runtime.inputs.definition.? == registry.get("search").?);
    try std.testing.expectEqualStrings("search-model", ctx.search_runtime.inputs.model);
}

test "ACP admits default-safe web fetch and web_search without a rule and honors configured rules" {
    const Admit = struct {
        fn outcome(ctx: *AcpContext, arena: Allocator, call: ToolCall) !command_admission.PermissionOutcome {
            return tool_admission.requestPermissionOutcome(ctx.toolContext().admissionInput(), arena, call, .auto, &.{});
        }
    };

    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state = try initTestAcpState(alloc, "/tmp/workspace", .auto);
    defer state.deinit();
    var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };

    const call: ToolCall = .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":\"https://example.com/docs\"}",
    };
    const default_outcome = try Admit.outcome(&ctx, arena, call);
    try std.testing.expectEqual(ToolPermissionDecision.once, default_outcome.decision);
    try std.testing.expect(default_outcome.execution_authority != null);

    const search = try Admit.outcome(&ctx, arena, .{
        .id = "search",
        .name = "web_search",
        .arguments_json = "{\"query\":\"current news\"}",
    });
    try std.testing.expectEqual(ToolPermissionDecision.once, search.decision);

    state.active_session.?.permission_rules = try permissions.ownedRuleSet(alloc, "web_fetch", "domain:example.com", .ask);
    const asked_outcome = try Admit.outcome(&ctx, arena, call);
    try std.testing.expectEqual(ToolPermissionDecision.permission_required, asked_outcome.decision);

    state.active_session.?.permission_rules.deinit(alloc);
    state.active_session.?.permission_rules = try permissions.ownedRuleSet(alloc, "web_fetch", "domain:example.com", .deny);
    const denied_outcome = try Admit.outcome(&ctx, arena, call);
    try std.testing.expectEqual(ToolPermissionDecision.policy_denied, denied_outcome.decision);
    state.active_session.?.permission_rules.deinit(alloc);
    state.active_session.?.permission_rules = .{};
}

test "ACP query confirmation omits session approval and path approval retains it" {
    const Capture = struct {
        confirmation_only: bool,
        requests: usize = 0,

        fn write(raw: ?*anyopaque, frame: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, frame, .{});
            defer parsed.deinit();
            const method = parsed.value.object.get("method") orelse return;
            if (!std.mem.eql(u8, method.string, "session/request_permission")) return;
            const params = parsed.value.object.get("params").?.object;
            const options = params.get("options").?.array.items;
            const expected: []const []const u8 = if (self.confirmation_only)
                &.{ "allow_once", "reject_once" }
            else
                &.{ "allow_once", "allow_always", "reject_once" };
            try std.testing.expectEqual(expected.len, options.len);
            for (options, expected) |option, id| {
                try std.testing.expectEqualStrings(id, option.object.get("optionId").?.string);
                try std.testing.expectEqualStrings(id, option.object.get("kind").?.string);
            }
            self.requests += 1;
            return error.TestPermissionCaptured;
        }
    };
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |confirmation_only| {
        var capture = Capture{ .confirmation_only = confirmation_only };
        var state = try initTestAcpState(alloc, "/tmp/acp-confirmation", .ask);
        defer state.deinit();
        state.writer = jsonrpc.Writer.initCallback(&capture, Capture.write);
        var ctx = AcpContext{ .alloc = alloc, .state = &state, .session_id = "session_1" };
        defer ctx.deinitPublishedToolCalls();
        try std.testing.expectError(error.TestPermissionCaptured, requestAcpPermission(
            @ptrCast(&ctx),
            alloc,
            .{ .label = "read", .confirmation_only = confirmation_only },
            .{ .id = "read-approval", .name = "read_file", .arguments_json = if (confirmation_only) "{\"query\":\"Find authority code\"}" else "{\"path\":\"notes.txt\"}" },
            null,
            null,
        ));
        try std.testing.expectEqual(@as(usize, 1), capture.requests);
    }
}

test "hosted request summary retains domain text and recovery intent without RPC payload" {
    const alloc = std.testing.allocator;
    const summary = try requestSummary(alloc,
        \\{"sessionId":"session-a","prompt":[{"type":"text","text":"first request"},{"type":"text","text":"second paragraph"}]}
    );
    defer alloc.free(summary.request);
    try std.testing.expect(std.mem.find(u8, summary.request, "first request") != null);
    try std.testing.expect(std.mem.find(u8, summary.request, "second paragraph") != null);
    try std.testing.expect(std.mem.find(u8, summary.request, "sessionId") == null);
    try std.testing.expect(!summary.continue_recovery);
    const recovery = try requestSummary(alloc,
        \\{"sessionId":"session-a","prompt":[],"_meta":{"reirin":{"continueRecovery":true}}}
    );
    defer alloc.free(recovery.request);
    try std.testing.expect(recovery.continue_recovery);
    try std.testing.expectEqual(@as(usize, 0), recovery.request.len);
    try std.testing.expectError(error.InvalidPrompt, requestSummary(alloc,
        \\{"prompt":[],"_meta":{"reirin":{"continueRecovery":false}}}
    ));
}

test "host selected skills survive corrected admission rich steering live history and durable reload" {
    try test_tier.requireSlow();
    if (comptime host_target.is_wasm) return test_tier.skip(.platform_unsupported, "native durable session fixture");
    const support = @import("../../agent/runtime/tests/support.zig");
    const drafts = @import("../drafts.zig");
    const selection_mod = @import("../skill_selection.zig");
    const transcript_mod = @import("../transcript.zig");
    const alloc = std.testing.allocator;
    var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    for ([_][]const u8{ "review", "release", "ghost" }) |name| {
        const directory = try std.fmt.allocPrint(alloc, "workspace/skills/{s}", .{name});
        defer alloc.free(directory);
        try home.tmp.dir.createDirPath(io_mod.getIo(), directory);
        const path = try std.fmt.allocPrint(alloc, "{s}/SKILL.md", .{directory});
        defer alloc.free(path);
        var file = try home.tmp.dir.createFile(io_mod.getIo(), path, .{});
        defer file.close(io_mod.getIo());
        const content = try std.fmt.allocPrint(alloc, "---\nname: {s}\ndescription: fixture\n---\n{s}_INSTRUCTION_SENTINEL\n", .{ name, name });
        defer alloc.free(content);
        try file.writeStreamingAll(io_mod.getIo(), content);
    }
    var gateway = support.FakeGateway.init(alloc, &.{
        .{ .chunks = &.{"first answer"}, .content = "first answer" },
        .{ .content = "<skill_content name=\"ghost\" location=\"fake\">not selected</skill_content>" },
    });
    defer gateway.deinit();
    var state = try initTestAcpState(alloc, home.root, .ask);
    defer state.deinit();
    const Sink = struct {
        model: transcript_mod.TranscriptModel,
        begins: usize = 0,

        fn rpc(_: ?*anyopaque, _: []const u8) !void {}
        fn destroyRoot(_: *anyopaque) void {}
        fn output(raw: *anyopaque, _: u64, event: worker_runtime.WorkerEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .begin_prompt) {
                try std.testing.expectEqual(@as(usize, 1), event.begin_prompt.skills.len);
                try std.testing.expectEqualStrings(if (self.begins == 0) "review" else "release", event.begin_prompt.skills[0]);
                self.begins += 1;
            }
            try self.model.apply(event);
        }
    };
    state.writer = jsonrpc.Writer.initCallback(null, Sink.rpc);
    state.cfg.auth_mode = .host_managed;
    state.cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider() };
    state.context_enabled = false;
    state.active_session.?.provider = support.fakeProviderId();
    const managed = try std.fs.path.join(alloc, &.{ home.home, "managed-skills" });
    defer alloc.free(managed);
    const roots = [_]skill_contract.RootSpec{.{ .source = .workspace_shared, .path = "skills" }};
    var discovered = try @import("../../skills/skill_runtime.zig").loadVisibleSkills(alloc, home.root, null, managed, .{ .workspace_roots = &roots, .managed_root_source = .global_reirin });
    defer discovered.deinit(alloc);
    {
        const catalog_dir = try alloc.dupe(u8, managed);
        errdefer alloc.free(catalog_dir);
        try state.skills.replaceLoaded(alloc, catalog_dir, discovered.skills, discovered.diagnostics);
    }
    discovered = .{};
    var store = try session_store.Store.initFromHome(alloc, home.home, home.root);
    defer store.deinit(alloc);
    const canonical = &state.active_session.?;
    var writable = try store.startWritableSession(alloc, .{
        .id = canonical.session_id,
        .origin_workspace_root = @constCast(canonical.workspace_root),
        .workspace_root = @constCast(canonical.workspace_root),
        .created_at_ms = 10,
        .updated_at_ms = 10,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .preferences = .{ .provider = canonical.provider, .model = canonical.model, .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    });
    defer writable.deinit(alloc);
    var sink: Sink = .{ .model = transcript_mod.TranscriptModel.init(alloc) };
    defer sink.model.deinit();
    var runtime = try background.Runtime.init(alloc, .{
        .session_id = canonical.session_id,
        .session = &canonical.session_rt,
        .writable = &writable,
        .write_mutex = &canonical.session_write_mutex,
        .output_context = &sink,
        .output_fn = Sink.output,
        .cooperative = true,
    });
    defer runtime.deinit();
    const original = "plese $review $review \\$ghost";
    const corrected = "please $review $review $ghost";
    const root = root: {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        var catalog = state.skills.acquireCatalog();
        defer catalog.deinit();
        const selected = try selection_mod.capture(scratch.allocator(), catalog.items, original, &.{ "review", "review" }, null);
        break :root try runtime.prepare(.{ .request = corrected, .base_state = canonical, .skills = selected.names, .skill_bindings = selected.bindings, .skill_ambiguities = selected.ambiguities, .presentation_id = "first-selected" });
    };
    var admitted = false;
    defer if (!admitted) runtime.discard(root);
    root.correction = try types.dupePromptCorrection(alloc, .{ .original = original, .edits = &.{ .{ .from = "plese", .to = "please" }, .{ .from = "\\$ghost", .to = "$ghost" } } });
    var draft_store = drafts.Store.initMemory(alloc);
    defer draft_store.deinit();
    _ = try draft_store.update(0, "continue with $release", &.{}, &.{ "release", "release" }, null, null);
    var queued: ?drafts.Snapshot = queued: {
        var prepared = try draft_store.prepareConsume(1);
        defer prepared.deinit();
        try prepared.stage();
        const authority = try draft_store.persistPreparedConsume(&prepared);
        break :queued draft_store.commitConsume(authority);
    };
    defer if (queued) |*value| value.deinit();
    {
        var catalog = state.skills.acquireCatalog();
        defer catalog.deinit();
        queued.?.skill_selection = try selection_mod.capture(queued.?.arena.allocator(), catalog.items, queued.?.draft.text, queued.?.draft.skills, queued.?.draft.skill_paths);
    }
    const Ingress = struct {
        runtime: *background.Runtime,
        queued: *?drafts.Snapshot,
        fn enqueue(raw: *anyopaque, _: @import("../../agent/stream_provider.zig").ModelRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.queued.*) |*draft| {
                var prepared = try self.runtime.prepareRichSteering("[{\"type\":\"text\",\"text\":\"continue with $release\"}]", "second-selected", draft.draft, false);
                defer prepared.deinit();
                prepared.commit(draft);
                self.queued.* = null;
            }
        }
    };
    var ingress: Ingress = .{ .runtime = &runtime, .queued = &queued };
    gateway.on_content_chunk_ctx = &ingress;
    gateway.on_content_chunk = Ingress.enqueue;
    var active: server.ActivePrompt = .{
        .state = &state,
        .alloc = alloc,
        .mode = "normal",
        .permission_mode = .ask,
        .received_ms = 0,
        .msg = .{ .id = .{ .integer = 7 }, .method = "session/prompt", .params_raw = "{\"sessionId\":\"session_1\",\"prompt\":[{\"type\":\"text\",\"text\":\"please $review $review $ghost\"}]}" },
        .capture = @import("../../agent/runtime/turn_capture.zig").TurnCapture.init(alloc),
    };
    defer active.capture.deinit();
    defer active.committed.deinit(alloc);
    defer if (active.submitted_draft) |*value| value.deinit();
    defer if (active.prepared_input) |*value| value.deinit(alloc);
    defer {
        for (active.changed_files) |path| alloc.free(path);
        if (active.changed_files.len != 0) alloc.free(active.changed_files);
    }
    try runtime.start(root, &active, server.runHostedPrompt, Sink.destroyRoot);
    admitted = true;
    runtime.poll();
    try std.testing.expectEqual(@as(usize, 2), gateway.admitted_requests);
    try std.testing.expectEqual(@as(usize, 2), sink.begins);
    try support.expectGatewayPromptTextCount(&gateway, 0, "review_INSTRUCTION_SENTINEL", 1);
    try support.expectBodyNotContains(&gateway, 0, "ghost_INSTRUCTION_SENTINEL");
    try support.expectGatewayPromptTextCount(&gateway, 1, "release_INSTRUCTION_SENTINEL", 1);
    var reloaded = try store.loadReadOnly(alloc, canonical.session_id);
    defer reloaded.deinit(alloc);
    var history_model = transcript_mod.TranscriptModel.init(alloc);
    defer history_model.deinit();
    try history_model.fromHistory(reloaded.history);
    var users: usize = 0;
    for (sink.model.blocks.items) |live| if (live.kind == .user) {
        try std.testing.expectEqual(@as(usize, 1), live.skills.?.len);
        try std.testing.expectEqualStrings(if (users == 0) "review" else "release", live.skills.?[0]);
        try std.testing.expectEqualStrings(if (users == 0) corrected else "continue with $release", live.text.?.literal);
        users += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), users);
    users = 0;
    for (history_model.blocks.items) |historical| if (historical.kind == .user) {
        try std.testing.expectEqual(@as(usize, 1), historical.skills.?.len);
        try std.testing.expectEqualStrings(if (users == 0) "review" else "release", historical.skills.?[0]);
        try std.testing.expectEqualStrings(if (users == 0) corrected else "continue with $release", historical.text.?.literal);
        users += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), users);
}

test "hosted prompt retains presentation identity and publishes user before first-use context notices" {
    try test_tier.requireSlow();
    if (comptime host_target.is_wasm) return test_tier.skip(.platform_unsupported, "native durable session fixture");
    const support = @import("../../agent/runtime/tests/support.zig");
    const alloc = std.testing.allocator;
    var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var gateway = support.FakeGateway.init(alloc, &.{.{ .chunks = &.{"ANSWER"}, .content = "ANSWER" }});
    defer gateway.deinit();
    var state = try initTestAcpState(alloc, home.root, .ask);
    defer state.deinit();
    const Sink = struct {
        root: ?*background.Root = null,
        job_identity: ?[]const u8 = null,
        checked: bool = false,
        context_notices: usize = 0,

        fn output(raw: *anyopaque, _: u64, event: worker_runtime.WorkerEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .begin_prompt) self.job_identity = event.begin_prompt.presentation_id;
            if (event == .semantic_notice) {
                const text = switch (event.semantic_notice.body) {
                    .literal => |value| value,
                    else => "",
                };
                if (std.mem.eql(u8, text, "FIRST_USE_CONTEXT_NOTICE")) {
                    try std.testing.expect(self.job_identity != null);
                    self.context_notices += 1;
                }
            }
        }

        fn checkpoint(raw: *anyopaque, _: @import("../../agent/stream_provider.zig").ModelRequest) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.checked) return;
            const root = self.root.?;
            // Provider admission has already replaced the initial checkpoint.
            try std.testing.expectEqualStrings("draft-checkpoint-regression", self.job_identity.?);
            try root.setRecoveryCheckpoint(root.checkpoint.?);
            try std.testing.expectEqualStrings("draft-checkpoint-regression", self.job_identity.?);
            const encoded = try session_codec.encodeRecoveryCheckpoint(std.testing.allocator, root.checkpoint.?);
            defer std.testing.allocator.free(encoded);
            self.checked = true;
        }
        fn rpc(_: ?*anyopaque, _: []const u8) !void {}
        fn destroyRoot(_: *anyopaque) void {}
    };
    state.writer = jsonrpc.Writer.initCallback(null, Sink.rpc);
    state.cfg.auth_mode = .host_managed;
    state.cfg.provider_set.host_bundle = .{ .agent_stream = gateway.provider() };
    state.context_enabled = false;
    state.active_session.?.provider = support.fakeProviderId();
    var store = try session_store.Store.initFromHome(alloc, home.home, home.root);
    defer store.deinit(alloc);
    const canonical = &state.active_session.?;
    var writable = try store.startWritableSession(alloc, .{
        .id = canonical.session_id,
        .origin_workspace_root = @constCast(canonical.workspace_root),
        .workspace_root = @constCast(canonical.workspace_root),
        .created_at_ms = 10,
        .updated_at_ms = 10,
        .conversation_language = session_runtime.ConversationLanguage.literal("en"),
        .preferences = .{ .provider = canonical.provider, .model = canonical.model, .effort = .auto, .fast_mode = false },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    });
    defer writable.deinit(alloc);
    var sink: Sink = .{};
    gateway.on_content_chunk_ctx = &sink;
    gateway.on_content_chunk = Sink.checkpoint;
    var runtime = try background.Runtime.init(alloc, .{
        .session_id = canonical.session_id,
        .session = &canonical.session_rt,
        .writable = &writable,
        .write_mutex = &canonical.session_write_mutex,
        .cooperative = true,
        .output_context = &sink,
        .output_fn = Sink.output,
    });
    defer runtime.deinit();
    const identity = "draft-checkpoint-regression";
    const root = try runtime.prepare(.{ .request = "HELLO", .base_state = canonical, .presentation_id = identity });
    var admitted = false;
    defer if (!admitted) runtime.discard(root);
    sink.root = root;
    var active: server.ActivePrompt = .{
        .state = &state,
        .alloc = alloc,
        .mode = "normal",
        .permission_mode = .ask,
        .received_ms = 0,
        .msg = .{ .id = .{ .integer = 7 }, .method = "session/prompt", .params_raw = "{\"sessionId\":\"session_1\",\"prompt\":[{\"type\":\"text\",\"text\":\"HELLO\"}]}" },
        .capture = turn_capture.TurnCapture.init(alloc),
    };
    defer active.capture.deinit();
    defer active.committed.deinit(alloc);
    defer if (active.prepared_input) |*value| value.deinit(alloc);
    defer {
        for (active.changed_files) |path| alloc.free(path);
        if (active.changed_files.len != 0) alloc.free(active.changed_files);
    }
    active.prepared_context = context: {
        const notices = try alloc.alloc([]u8, 1);
        errdefer alloc.free(notices);
        notices[0] = try alloc.dupe(u8, "FIRST_USE_CONTEXT_NOTICE");
        break :context .{ .notices = notices };
    };
    defer if (active.prepared_context) |*context| context.deinit(alloc);
    try runtime.start(root, &active, server.runHostedPrompt, Sink.destroyRoot);
    admitted = true;
    runtime.poll();
    if (root.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 1), gateway.admitted_requests);
    try std.testing.expect(sink.checked);
    try std.testing.expectEqual(@as(usize, 1), sink.context_notices);
    try std.testing.expect(root.owner.state == .completed);
    try std.testing.expect(root.failure == null);
    try std.testing.expect(writable.state.recovery_checkpoint == null);
    var reloaded = try store.loadReadOnly(alloc, canonical.session_id);
    defer reloaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), reloaded.history.len);
    try std.testing.expectEqualStrings(identity, reloaded.history[0].assistant.user.presentation_id.?);
    try std.testing.expectEqualStrings("ANSWER", reloaded.history[0].assistant.assistant);
}

test {
    _ = @import("engine_parity_tests.zig").Tests(struct {
        pub const Context = AcpContext;
        pub const initState = initTestAcpState;
        pub const buildConfig = buildAgentConfig;
        pub const dependencies = agentRuntimeDeps;
        pub const toolContext = AcpContext.toolContext;
        pub const deinitContext = AcpContext.deinitPublishedToolCalls;
        pub const handlePrompt = @import("prompt.zig").handlePrompt;
        pub const compact = compactContext;
        pub const appendStatic = appendStaticContext;
        pub const appendRuntime = appendRuntimeContext;
        pub const runChild = runSubagentChild;
    });
}

test "ACP recovery callback publishes native status without changing ACP bytes" {
    const alloc = std.testing.allocator;
    var home: @import("../../shared/test_env.zig").LeaseHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var state = try initTestAcpState(alloc, home.root, .ask);
    defer state.deinit();
    const Capture = struct {
        bytes: std.ArrayList(u8) = .empty,
        events: usize = 0,
        kind: ?types.RouteRecoveryStatus.Kind = null,

        fn rpc(raw: ?*anyopaque, bytes: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try self.bytes.appendSlice(std.testing.allocator, bytes);
        }

        fn output(raw: *anyopaque, event: worker_runtime.WorkerEvent) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .route_recovery_status) {
                self.events += 1;
                self.kind = event.route_recovery_status.kind;
            }
        }
    };
    var capture: Capture = .{};
    defer capture.bytes.deinit(alloc);
    state.writer = jsonrpc.Writer.initCallback(&capture, Capture.rpc);
    state.output_context = &capture;
    state.output_event_fn = Capture.output;
    var ctx: AcpContext = .{ .alloc = alloc, .state = &state, .session_id = "session_1" };
    const status: types.RouteRecoveryStatus = .{ .kind = .auto_retry, .cause = .response_interrupted, .action = .retrying_request, .diagnostic = types.ModelFailureDiagnostic.init("StreamInterrupted") };
    try ctx.sendModelRecoveryStatus(status);
    const expected = try alloc.dupe(u8, capture.bytes.items);
    defer alloc.free(expected);
    capture.bytes.clearRetainingCapacity();
    try pushRouteRecoveryStatus(&ctx, status);
    try std.testing.expectEqual(@as(usize, 1), capture.events);
    try std.testing.expectEqual(types.RouteRecoveryStatus.Kind.auto_retry, capture.kind.?);
    try std.testing.expectEqualStrings(expected, capture.bytes.items);
}
